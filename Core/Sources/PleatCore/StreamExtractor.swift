import CArchive
import CPleat
import Darwin
import Foundation

/// Every format except plain ZIP. macOS's own libarchive walks the archive on one thread
/// and four others write the files. Gzip is decoded by Pleat, on every core, before
/// libarchive sees it.
final class StreamExtractor: @unchecked Sendable {
    private let archive: URL, file: MappedFile, name: String
    private let isZip: Bool
    private let staging: Staging, password: String?, job: Job

    init(archive: URL, file: MappedFile, isZip: Bool, name: String, staging: Staging, password: String?, job: Job) {
        self.archive = archive
        self.file = file
        self.isZip = isZip
        self.name = name
        self.staging = staging
        self.password = password
        self.job = job
    }

    func run() throws {
        let bytes = file.bytes
        if bytes.count >= 18, bytes[0] == 0x1F, bytes[1] == 0x8B {
            try runGzip()
        } else {
            do {
                try runLibarchive()
            } catch let error as PleatError where !isZip && [.needsPassword, .wrongPassword].contains(error) {
                // macOS's libarchive can't decrypt 7z or RAR, so asking would lead nowhere.
                throw PleatError.lockedFormat
            }
        }
    }

    // MARK: Gzip

    private var input: UnsafePointer<UInt8>? { file.bytes.bindMemory(to: UInt8.self).baseAddress }

    private func runGzip() throws {
        let bytes = file.bytes
        let recorded = UInt64(bytes.u32(bytes.count - 4))
        // The trailer holds the size modulo 4 GB, so it is only a hint.
        let hint = recorded >= UInt64(bytes.count) ? recorded : 0
        job.expect(hint)
        guard isTar() else { return try gunzip(hint) }

        let handoff = Handoff()
        let thread = Thread { [self] in
            let context = Unmanaged.passUnretained(handoff).toOpaque()
            let sink: pl_sink = { context, data, count, _ in
                Unmanaged<Handoff>.fromOpaque(context!).takeUnretainedValue().offer(data!, count)
            }
            var status = pl_inflate_parallel(
                input, file.bytes.count, PL_GZIP, Int32(CPU.count), hint, 1, sink, context, nil, nil, nil
            )
            // Streams with giant blocks. Nothing was handed on yet only if it failed at the start.
            if status == PL_UNSUPPORTED, !handoff.started {
                status = pl_inflate_serial(input, file.bytes.count, PL_GZIP, sink, context, nil, nil)
            }
            handoff.finish(status)
        }
        thread.qualityOfService = .userInitiated
        thread.start()

        let reader = archive_read_new()
        defer { archive_read_free(reader) }
        archive_read_support_format_tar(reader)
        archive_read_open(reader, Unmanaged.passUnretained(handoff).toOpaque(), nil, { _, context, buffer in
            Unmanaged<Handoff>.fromOpaque(context!).takeUnretainedValue().next(buffer!)
        }, nil)
        let ok = job.run { try unpack(reader, compressed: false) }
        // Read the rest even after an early end, so the checksum is always verified.
        let status = handoff.drain(stop: !ok)
        try job.check()
        guard status == PL_OK else { throw damaged(status, "") }
    }

    private func isTar() -> Bool {
        var head = Data()
        withUnsafeMutablePointer(to: &head) { head in
            _ = pl_inflate_serial(input, file.bytes.count, PL_GZIP, { context, data, count, _ in
                context!.assumingMemoryBound(to: Data.self).pointee.append(data!, count: min(count, 512))
                return 1
            }, head, nil, nil)
        }
        guard head.count == 512 else { return false }
        // A tar header's checksum counts its own field as spaces.
        let sum = head.enumerated().reduce(0) { $0 + (148 ..< 156 ~= $1.offset ? 32 : Int($1.element)) }
        let field = String(decoding: head[148 ..< 156], as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: " \0"))
        return Int(field, radix: 8) == sum
    }

    private final class Output {
        let fd: Int32, job: Job
        init(_ fd: Int32, _ job: Job) { (self.fd, self.job) = (fd, job) }
    }

    private func gunzip(_ hint: UInt64) throws {
        let fd = try staging.create(name, mode: 0)
        let output = Output(fd, job)
        let sink: pl_sink = { context, data, count, offset in
            let output = Unmanaged<Output>.fromOpaque(context!).takeUnretainedValue()
            let ok = output.job.run {
                try writeAll(output.fd, UnsafeRawBufferPointer(start: data, count: count), at: Int64(offset))
                output.job.advance(UInt64(count))
            }
            return ok && !output.job.isStopped ? 0 : 1
        }
        let status = withExtendedLifetime(output) {
            let context = Unmanaged.passUnretained(output).toOpaque()
            let status = pl_inflate_parallel(
                input, file.bytes.count, PL_GZIP, Int32(CPU.count), hint, 0, sink, context, nil, nil, nil
            )
            guard status == PL_UNSUPPORTED else { return status }
            return pl_inflate_serial(input, file.bytes.count, PL_GZIP, sink, context, nil, nil)
        }
        try staging.finish(fd, mode: 0, modified: nil)
        try job.check()
        guard status == PL_OK else { throw damaged(status, "") }
    }

    // MARK: Everything else

    private func runLibarchive() throws {
        let reader = archive_read_new()
        defer { archive_read_free(reader) }
        archive_read_support_filter_all(reader)
        archive_read_support_format_all(reader)
        if let password { archive_read_add_passphrase(reader, password) }
        job.expect(UInt64(file.bytes.count))
        if archive_read_open_filename(reader, archive.path, 1 << 20) == ARCHIVE_OK {
            var first: OpaquePointer?
            let result = archive_read_next_header(reader, &first)
            if result == ARCHIVE_OK || result == ARCHIVE_WARN {
                return try unpack(reader, compressed: true, first: first)
            }
            if result == ARCHIVE_EOF { throw PleatError.damaged("") }
            if archive_read_has_encrypted_entries(reader) == 1 { throw PleatError.needsPassword }
        }
        try runRaw()
    }

    /// A single compressed file, like notes.txt.xz.
    private func runRaw() throws {
        let reader = archive_read_new()
        defer { archive_read_free(reader) }
        archive_read_support_filter_all(reader)
        archive_read_support_format_raw(reader)
        var entry: OpaquePointer?
        guard archive_read_open_filename(reader, archive.path, 1 << 20) == ARCHIVE_OK,
              archive_read_next_header(reader, &entry) == ARCHIVE_OK,
              archive_filter_code(reader, 0) != 0
        else { throw PleatError.notAnArchive }
        try stream(reader, to: name, mode: 0, modified: nil, compressed: true)
    }

    private func failure(_ reader: OpaquePointer?, _ path: String) -> PleatError {
        let detail = archive_error_string(reader).map { String(cString: $0) } ?? ""
        let lower = detail.lowercased()
        if lower.contains("passphrase") || lower.contains("encrypt") || lower.contains("password") {
            return password == nil ? .needsPassword : .wrongPassword
        }
        if lower.contains("nsupported") || lower.contains("not supported") { return .unsupported(detail) }
        return .damaged(path)
    }

    private func unpack(_ reader: OpaquePointer?, compressed: Bool, first: OpaquePointer? = nil) throws {
        let writers = WriterPool(staging: staging, job: job)
        defer { writers.close() }
        var pending = first
        var seen = Set<String>()
        while !job.isStopped {
            var header = pending
            if pending == nil {
                let result = archive_read_next_header(reader, &header)
                if result == ARCHIVE_EOF { break }
                guard result == ARCHIVE_OK || result == ARCHIVE_WARN else { throw failure(reader, "") }
            }
            pending = nil
            guard let entry = header else { throw PleatError.damaged("") }
            let raw = text(archive_entry_pathname_utf8(entry)) ?? text(archive_entry_pathname(entry)) ?? ""
            let path = try Staging.clean(raw)
            let mode = archive_entry_perm(entry) & 0o777
            let modified = archive_entry_mtime_is_set(entry) == 0 ? nil
                : timespec(tv_sec: archive_entry_mtime(entry), tv_nsec: archive_entry_mtime_nsec(entry))
            if path.isEmpty { continue }
            if password == nil, archive_entry_is_encrypted(entry) != 0 { throw PleatError.needsPassword }

            if let target = text(archive_entry_hardlink_utf8(entry)) ?? text(archive_entry_hardlink(entry)) {
                staging.link(path, to: target, hard: true)
                continue
            }
            switch archive_entry_filetype(entry) {
            case S_IFDIR:
                try staging.makeFolder(path)
                staging.setFolder(path, mode: mode, modified: modified)
                continue
            case S_IFLNK:
                guard let target = text(archive_entry_symlink_utf8(entry)) ?? text(archive_entry_symlink(entry)) else {
                    throw PleatError.damaged(path)
                }
                staging.link(path, to: target)
                continue
            case S_IFREG, 0: break
            default: continue // Devices and pipes have no place in a user's folder.
            }

            var length = 0
            if let metadata = archive_entry_mac_metadata(entry, &length), length > 0 {
                staging.sidecar(for: path, Data(bytes: metadata, count: length))
            }
            // An archive that was appended to can hold a file twice. The last one counts.
            if !seen.insert(path).inserted {
                try writers.flush()
                unlinkat(staging.fd, path, 0)
            }
            let size = archive_entry_size_is_set(entry) != 0 ? archive_entry_size(entry) : Int64.max
            if size <= WriterPool.largest {
                try collect(reader, path, Int(size), mode, modified, writers)
            } else {
                try writers.flush()
                try stream(reader, to: path, mode: mode, modified: modified, compressed: compressed)
            }
            if compressed { job.reach(UInt64(max(0, archive_filter_bytes(reader, -1)))) }
        }
        try writers.flush()
        try job.check()
    }

    private func text(_ pointer: UnsafePointer<CChar>?) -> String? { pointer.map { String(cString: $0) } }

    private func blocks(_ reader: OpaquePointer?, _ path: String, _ body: (UnsafeRawBufferPointer, Int64) throws -> Void) throws {
        while !job.isStopped {
            var pointer: UnsafeRawPointer?, count = 0, offset: Int64 = 0
            let result = archive_read_data_block(reader, &pointer, &count, &offset)
            if result == ARCHIVE_EOF { return }
            guard result == ARCHIVE_OK else { throw failure(reader, path) }
            if count > 0 { try body(UnsafeRawBufferPointer(start: pointer, count: count), offset) }
        }
    }

    private func collect(
        _ reader: OpaquePointer?, _ path: String, _ size: Int, _ mode: mode_t, _ modified: timespec?, _ writers: WriterPool
    ) throws {
        let space = try writers.space(size)
        if size > 0 { memset(space.baseAddress!, 0, size) }
        try blocks(reader, path) { data, offset in
            guard offset >= 0, let offset = Int(exactly: offset), offset <= size, data.count <= size - offset else {
                throw PleatError.damaged(path)
            }
            memcpy(space.baseAddress! + offset, data.baseAddress!, data.count)
        }
        writers.add(path, size, mode, modified)
    }

    private func stream(
        _ reader: OpaquePointer?, to path: String, mode: mode_t, modified: timespec?, compressed: Bool
    ) throws {
        let fd = try staging.create(path, mode: mode)
        var open = true
        defer { if open { close(fd) } }
        var end: Int64 = 0
        try blocks(reader, path) { data, offset in
            try writeAll(fd, data, at: offset)
            end = max(end, offset + Int64(data.count))
            if compressed { job.reach(UInt64(max(0, archive_filter_bytes(reader, -1)))) } else { job.advance(UInt64(data.count)) }
        }
        // A sparse file may end in a hole.
        ftruncate(fd, end)
        open = false
        try staging.finish(fd, mode: mode, modified: modified)
    }
}

/// Passes decoded pieces from the decoder's threads to libarchive without copying.
/// `offer` returns only once the reader is done with the piece.
private final class Handoff: @unchecked Sendable {
    private let lock = NSCondition()
    private var piece: (UnsafePointer<UInt8>, Int)?
    private var taken = false, draining = false, stopping = false
    private var status: pl_status?
    private(set) var started = false

    func offer(_ data: UnsafePointer<UInt8>, _ count: Int) -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        started = true
        if draining { return stopping ? 1 : 0 }
        piece = (data, count)
        taken = false
        lock.broadcast()
        while piece != nil, !draining { lock.wait() }
        return stopping ? 1 : 0
    }

    func next(_ buffer: UnsafeMutablePointer<UnsafeRawPointer?>) -> Int {
        lock.lock()
        defer { lock.unlock() }
        if taken {
            piece = nil
            taken = false
            lock.broadcast()
        }
        while piece == nil, status == nil { lock.wait() }
        guard let piece else { return status == PL_OK ? 0 : -1 }
        taken = true
        buffer.pointee = UnsafeRawPointer(piece.0)
        return piece.1
    }

    func finish(_ result: pl_status) {
        lock.withLock {
            status = result
            lock.broadcast()
        }
    }

    func drain(stop: Bool) -> pl_status {
        lock.lock()
        defer { lock.unlock() }
        draining = true
        stopping = stop
        piece = nil
        lock.broadcast()
        while status == nil { lock.wait() }
        return status!
    }
}

/// Writes small files from a few threads while the archive is still being read.
private final class WriterPool: @unchecked Sendable {
    static let largest: Int64 = 4 << 20
    private static let batchBytes = 1 << 20

    private final class Batch {
        var buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: Int(largest) + batchBytes, alignment: 16384)
        var used = 0
        var files: [(path: String, start: Int, size: Int, mode: mode_t, modified: timespec?)] = []
        deinit { buffer.deallocate() }
    }

    private let staging: Staging, job: Job
    private let lock = NSCondition()
    private var idle: [Batch], ready: [Batch] = [], busy = 0, closed = false
    private var current: Batch?
    private let done = DispatchGroup()

    init(staging: Staging, job: Job) {
        self.staging = staging
        self.job = job
        idle = (0 ..< Extractor.creators * 2).map { _ in Batch() }
        for _ in 0 ..< Extractor.creators {
            done.enter()
            let thread = Thread { [self] in
                work()
                done.leave()
            }
            thread.qualityOfService = .userInitiated
            thread.start()
        }
    }

    func space(_ size: Int) throws -> UnsafeMutableRawBufferPointer {
        if let batch = current, batch.used + size > batch.buffer.count { submit() }
        if current == nil {
            lock.lock()
            while idle.isEmpty { lock.wait() }
            current = idle.removeLast()
            lock.unlock()
        }
        let batch = current!
        return UnsafeMutableRawBufferPointer(rebasing: batch.buffer[batch.used ..< batch.used + size])
    }

    func add(_ path: String, _ size: Int, _ mode: mode_t, _ modified: timespec?) {
        let batch = current!
        batch.files.append((path, batch.used, size, mode, modified))
        batch.used += size
        if batch.used >= Self.batchBytes || batch.files.count >= 64 { submit() }
    }

    private func submit() {
        guard let batch = current else { return }
        current = nil
        lock.withLock {
            ready.append(batch)
            lock.broadcast()
        }
    }

    /// Waits until everything handed over so far is on disk.
    func flush() throws {
        submit()
        lock.lock()
        while !ready.isEmpty || busy > 0 { lock.wait() }
        lock.unlock()
        try job.check()
    }

    func close() {
        lock.withLock {
            closed = true
            lock.broadcast()
        }
        done.wait()
    }

    private func work() {
        while true {
            lock.lock()
            while ready.isEmpty, !closed { lock.wait() }
            guard !ready.isEmpty else { return lock.unlock() }
            let batch = ready.removeFirst()
            busy += 1
            lock.unlock()
            if !job.isStopped {
                job.run {
                    for file in batch.files {
                        let data = UnsafeRawBufferPointer(rebasing: batch.buffer[file.start ..< file.start + file.size])
                        try staging.write(file.path, data, mode: file.mode, modified: file.modified)
                    }
                }
            }
            batch.files.removeAll(keepingCapacity: true)
            batch.used = 0
            lock.withLock {
                busy -= 1
                idle.append(batch)
                lock.broadcast()
            }
        }
    }
}
