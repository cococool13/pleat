import CArchive
import CPleat
import Darwin

/// Every format except plain ZIP. macOS's own libarchive walks the archive on one thread
/// and four others write the files. Gzip is decoded by Pleat before libarchive sees it.
final class StreamExtractor: @unchecked Sendable {
    private let archive: String, file: MappedFile, name: String
    private let isZip: Bool
    private let staging: Staging, password: String?, job: Job

    init(archive: String, file: MappedFile, isZip: Bool, name: String, staging: Staging, password: String?, job: Job) {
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

    private func gunzip(threads: Int, _ sink: pl_sink, _ context: UnsafeMutableRawPointer) -> pl_status {
        var result = pl_inflated()
        return pl_inflate(
            file.file, file.bytes.bindMemory(to: UInt8.self).baseAddress, file.bytes.count, PL_GZIP, Int32(threads), sink, context, &result
        )
    }

    private func runGzip() throws {
        let bytes = file.bytes
        let recorded = UInt64(bytes.u32(bytes.count - 4))
        // The trailer holds the size modulo 4 GB, so it is only a hint.
        job.expect(recorded >= UInt64(bytes.count) ? recorded : 0)
        guard isTar() else {
            return try staging.write(name, mode: 0, modified: nil) { fd in
                let output = Output(job)
                (output.fd, output.progress) = (fd, true)
                let status = withExtendedLifetime(output) {
                    gunzip(threads: Extractor.decoders, Output.sink, Unmanaged.passUnretained(output).toOpaque())
                }
                try job.check()
                guard status == PL_OK else { throw damaged(status, "") }
            }
        }

        let pipe = Pipe()
        let thread = Thread { [self] in
            pipe.finish(gunzip(threads: 1, { context, data, count, _ in
                Unmanaged<Pipe>.fromOpaque(context!).takeUnretainedValue().write(UnsafeRawBufferPointer(start: data, count: count))
            }, Unmanaged.passUnretained(pipe).toOpaque()))
        }
        let ok = job.run {
            let reader = archive_read_new()
            defer { archive_read_free(reader) }
            archive_read_support_format_tar(reader)
            archive_read_open(reader, Unmanaged.passUnretained(pipe).toOpaque(), nil, { _, context, buffer in
                Unmanaged<Pipe>.fromOpaque(context!).takeUnretainedValue().read(buffer!)
            }, nil)
            try unpack(reader, compressed: false)
        }
        // Decode the rest even after an early end, so the checksum is always verified.
        let status = pipe.drain(stop: !ok)
        thread.join()
        try job.check()
        guard status == PL_OK else { throw damaged(status, "") }
    }

    private func isTar() -> Bool {
        final class Head { var bytes: [UInt8] = [] }
        let head = Head()
        _ = withExtendedLifetime(head) {
            gunzip(threads: 1, { context, data, count, _ in
                Unmanaged<Head>.fromOpaque(context!).takeUnretainedValue().bytes += UnsafeBufferPointer(start: data, count: min(count, 512))
                return 1
            }, Unmanaged.passUnretained(head).toOpaque())
        }
        guard head.bytes.count == 512 else { return false }
        // A tar header's checksum counts its own field as spaces.
        let sum = head.bytes.enumerated().reduce(0) { $0 + (148 ..< 156 ~= $1.offset ? 32 : Int($1.element)) }
        let digits = head.bytes[148 ..< 156].drop { $0 == 32 }.prefix { 48 ..< 56 ~= $0 }
        return !digits.isEmpty && digits.reduce(0) { $0 * 8 + Int($1) - 48 } == sum
    }

    // MARK: Everything else

    private static let block = 256 << 10

    private func runLibarchive() throws {
        let reader = archive_read_new()
        defer { archive_read_free(reader) }
        archive_read_support_filter_all(reader)
        archive_read_support_format_all(reader)
        if let password { archive_read_add_passphrase(reader, password) }
        job.expect(UInt64(file.bytes.count))
        if archive_read_open_filename(reader, archive, Self.block) == ARCHIVE_OK {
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
        guard archive_read_open_filename(reader, archive, Self.block) == ARCHIVE_OK,
              archive_read_next_header(reader, &entry) == ARCHIVE_OK,
              archive_filter_code(reader, 0) != 0
        else { throw PleatError.notAnArchive }
        try stream(reader, to: name, mode: 0, modified: nil, compressed: true)
    }

    private func failure(_ reader: OpaquePointer?, _ path: String) -> PleatError {
        guard let detail = archive_error_string(reader) else { return .damaged(path) }
        func mentions(_ words: String...) -> Bool { words.contains { strcasestr(detail, $0) != nil } }
        if mentions("passphrase", "encrypt", "password") { return password == nil ? .needsPassword : .wrongPassword }
        return mentions("unsupported", "not supported") ? .unsupported(String(cString: detail)) : .damaged(path)
    }

    private func unpack(_ reader: OpaquePointer?, compressed: Bool, first: OpaquePointer? = nil) throws {
        let writers = WriterPool(staging: staging, job: job), later = Later(), path = Path()
        defer { writers.close() }
        var pending = first
        while !job.isStopped {
            var header = pending
            if pending == nil {
                let result = archive_read_next_header(reader, &header)
                if result == ARCHIVE_EOF { break }
                guard result == ARCHIVE_OK || result == ARCHIVE_WARN else { throw failure(reader, "") }
            }
            pending = nil
            guard let entry = header else { throw PleatError.damaged("") }
            if let name = archive_entry_pathname_utf8(entry) ?? archive_entry_pathname(entry) {
                try path.set(UnsafeRawBufferPointer(start: name, count: strlen(name)))
            } else {
                path.cut(to: 0)
            }
            let mode = archive_entry_perm(entry) & 0o777
            let modified = archive_entry_mtime_is_set(entry) == 0 ? nil
                : timespec(tv_sec: archive_entry_mtime(entry), tv_nsec: archive_entry_mtime_nsec(entry))
            if path.count == 0 { continue }
            if password == nil, archive_entry_is_encrypted(entry) != 0 { throw PleatError.needsPassword }

            if let target = archive_entry_hardlink_utf8(entry) ?? archive_entry_hardlink(entry) {
                try later.add(.hardLink, path, UnsafeRawBufferPointer(start: target, count: strlen(target)))
                continue
            }
            switch archive_entry_filetype(entry) {
            case S_IFDIR:
                try staging.makeFolder(path.text)
                try later.add(.folder, path, mode: mode, modified: modified)
                continue
            case S_IFLNK:
                guard let target = archive_entry_symlink_utf8(entry) ?? archive_entry_symlink(entry) else {
                    throw PleatError.damaged(path.string)
                }
                try later.add(.link, path, UnsafeRawBufferPointer(start: target, count: strlen(target)))
                continue
            case S_IFREG, 0: break
            default: continue // Devices and pipes have no place in a user's folder.
            }

            var length = 0
            if let metadata = archive_entry_mac_metadata(entry, &length), length > 0 {
                try later.add(.metadata, path, UnsafeRawBufferPointer(start: metadata, count: length))
            }
            // An archive that was appended to can hold a file twice. The last one counts.
            if writers.holds(path) || staging.exists(path.text) {
                try writers.flush()
                if staging.hasExactly(path.text) { unlinkat(staging.fd, path.text, 0) }
            }
            let size = archive_entry_size_is_set(entry) != 0 ? archive_entry_size(entry) : Int64.max
            if size <= WriterPool.largest {
                try collect(reader, path, Int(size), mode, modified, writers)
                if !compressed { job.advance(UInt64(size)) }
            } else {
                try stream(reader, to: path.text, mode: mode, modified: modified, compressed: compressed)
            }
            if compressed { job.reach(UInt64(max(0, archive_filter_bytes(reader, -1)))) }
        }
        try writers.flush()
        try job.check()
        try later.apply(to: staging)
    }

    private func blocks(_ reader: OpaquePointer?, _ path: UnsafePointer<CChar>, _ body: (UnsafeRawBufferPointer, Int64) throws -> Void) throws {
        while !job.isStopped {
            var pointer: UnsafeRawPointer?, count = 0, offset: Int64 = 0
            let result = archive_read_data_block(reader, &pointer, &count, &offset)
            if result == ARCHIVE_EOF { return }
            guard result == ARCHIVE_OK else { throw failure(reader, String(cString: path)) }
            if count > 0 { try body(UnsafeRawBufferPointer(start: pointer, count: count), offset) }
        }
    }

    private func collect(
        _ reader: OpaquePointer?, _ path: Path, _ size: Int, _ mode: mode_t, _ modified: timespec?, _ writers: WriterPool
    ) throws {
        let space = writers.space(size)
        if size > 0 { memset(space.baseAddress!, 0, size) }
        try blocks(reader, path.text) { data, offset in
            guard offset >= 0, let offset = Int(exactly: offset), offset <= size, data.count <= size - offset else {
                throw PleatError.damaged(path.string)
            }
            memcpy(space.baseAddress! + offset, data.baseAddress!, data.count)
        }
        try writers.add(path, size, mode, modified)
    }

    private func stream(
        _ reader: OpaquePointer?, to path: UnsafePointer<CChar>, mode: mode_t, modified: timespec?, compressed: Bool
    ) throws {
        try staging.write(path, mode: mode, modified: modified) { fd in
            var end: Int64 = 0
            try blocks(reader, path) { data, offset in
                try writeAll(fd, data, at: offset)
                end = max(end, offset + Int64(data.count))
                if compressed { job.reach(UInt64(max(0, archive_filter_bytes(reader, -1)))) } else { job.advance(UInt64(data.count)) }
            }
            // A sparse file may end in a hole.
            ftruncate(fd, end)
        }
    }
}

/// What has to wait until all files are written: metadata, links and the dates of folders.
/// Each item is a header, the part of its path that differs from the item before, and data.
private final class Later {
    enum Kind: UInt8 { case folder, metadata, hardLink, link }

    private struct Header: BitwiseCopyable {
        var seconds: Int, nanoseconds: Int32
        var dataCount: UInt32
        var shared: UInt16, rest: UInt16
        var mode: mode_t
        var dated: Bool
        var kind: Kind.RawValue
    }

    private let bytes = Pile<UInt8>()
    private let last = Path()

    func add(
        _ kind: Kind, _ path: Path, _ data: UnsafeRawBufferPointer = .init(start: nil, count: 0),
        mode: mode_t = 0, modified: timespec? = nil
    ) throws {
        guard data.count <= UInt32.max else { throw PleatError.damaged(path.string) }
        var shared = 0
        while shared < min(last.count, path.count), last.text[shared] == path.text[shared] { shared += 1 }
        let rest = UnsafeRawBufferPointer(rebasing: path.bytes[shared...])
        last.cut(to: shared)
        try last.append(rest)
        let header = Header(
            seconds: modified?.tv_sec ?? 0, nanoseconds: Int32(modified?.tv_nsec ?? 0), dataCount: UInt32(data.count),
            shared: UInt16(shared), rest: UInt16(rest.count), mode: mode, dated: modified != nil, kind: kind.rawValue
        )
        try withUnsafeBytes(of: header) { try append($0) }
        try append(rest)
        try append(data)
    }

    private func append(_ data: UnsafeRawBufferPointer) throws { _ = try bytes.append(data.bindMemory(to: UInt8.self)) }

    private func each(_ kind: Kind, _ body: (Header, Path, UnsafeRawBufferPointer) throws -> Void) throws {
        let path = Path()
        var at = 0
        func next(_ count: Int) -> UnsafeRawBufferPointer {
            at += count
            return UnsafeRawBufferPointer(start: bytes.pointer(at - count), count: count)
        }
        while at < bytes.count {
            let header = next(MemoryLayout<Header>.size).loadUnaligned(as: Header.self)
            path.cut(to: Int(header.shared))
            try path.append(next(Int(header.rest)))
            let data = next(Int(header.dataCount))
            if header.kind == kind.rawValue { try body(header, path, data) }
        }
    }

    func apply(to staging: Staging) throws {
        func text(_ data: UnsafeRawBufferPointer) -> String { String(decoding: data, as: UTF8.self) }
        try each(.metadata) { _, path, data in try staging.addMetadata(to: path.string) { try writeAll($0, data, at: 0) } }
        try each(.hardLink) { _, path, target in try staging.hardLink(path.string, to: text(target)) }
        try each(.link) { _, path, _ in try staging.makeParent(of: path.text) }
        try each(.link) { _, path, target in try staging.link(path.string, to: text(target)) }
        try each(.folder) { item, path, _ in
            let modified = timespec(tv_sec: item.seconds, tv_nsec: Int(item.nanoseconds))
            try staging.finishFolder(path.text, mode: item.mode, modified: item.dated ? modified : nil)
        }
    }
}

/// Takes decoded bytes from one thread to another through a ring.
private final class Pipe: @unchecked Sendable {
    private static let size = 128 << 10
    private let lock = Lock()
    private let ring = UnsafeMutableRawBufferPointer.allocate(byteCount: size, alignment: 16384)
    private var written = 0, read = 0, lent = 0
    private var draining = false, stopping = false
    private var status: pl_status?

    deinit { ring.deallocate() }

    func write(_ data: UnsafeRawBufferPointer) -> Int32 {
        var data = data
        while data.count > 0 {
            let (at, room, stop) = lock.withLock {
                while written - read == Self.size, !draining { lock.wait() }
                return (written % Self.size, draining ? -1 : Self.size - (written - read), stopping)
            }
            if room < 0 { return stop ? 1 : 0 }
            let count = min(data.count, room, Self.size - at)
            memcpy(ring.baseAddress! + at, data.baseAddress!, count)
            data = UnsafeRawBufferPointer(rebasing: data[count...])
            lock.withLock {
                written += count
                lock.wakeAll()
            }
        }
        return 0
    }

    /// Lends out the next bytes until the following call.
    func read(_ buffer: UnsafeMutablePointer<UnsafeRawPointer?>) -> Int {
        lock.withLock {
            if lent > 0 {
                read += lent
                lock.wakeAll()
            }
            while written == read, status == nil { lock.wait() }
            lent = min(written - read, Self.size - read % Self.size)
            buffer.pointee = UnsafeRawPointer(ring.baseAddress! + read % Self.size)
            return lent > 0 || status == PL_OK ? lent : -1
        }
    }

    func finish(_ result: pl_status) {
        lock.withLock {
            status = result
            lock.wakeAll()
        }
    }

    func drain(stop: Bool) -> pl_status {
        lock.withLock {
            draining = true
            stopping = stop
            lock.wakeAll()
            while status == nil { lock.wait() }
            return status!
        }
    }
}

/// Writes small files from a few threads while the archive is still being read.
private final class WriterPool: @unchecked Sendable {
    static let largest: Int64 = 64 << 10

    private struct File: BitwiseCopyable {
        var name: Int, start: Int, size: Int, mode: mode_t, modified: timespec?
    }

    /// Only the reading thread puts files in and takes them out again.
    private final class Batch {
        enum State { case idle, ready, busy }

        var state = State.idle
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: Int(largest), alignment: 16384)
        let names = Pile<CChar>(), files = Pile<File>()
        var used = 0
        deinit { buffer.deallocate() }
    }

    private let staging: Staging, job: Job
    private let lock = Lock()
    private let batches = (0 ..< Extractor.creators + 1).map { _ in Batch() }
    private var current: Batch?
    private var closed = false
    private var threads: [Thread] = []

    init(staging: Staging, job: Job) {
        self.staging = staging
        self.job = job
        for _ in 0 ..< Extractor.creators { threads.append(Thread { [self] in work() }) }
    }

    /// Whether a file of this name may still wait to be written.
    func holds(_ path: Path) -> Bool {
        for batch in batches {
            for index in 0 ..< batch.files.count where strcmp(batch.names.pointer(batch.files[index].name), path.text) == 0 {
                return true
            }
        }
        return false
    }

    private func batch(for size: Int) -> Batch {
        if let batch = current {
            if batch.used + size <= batch.buffer.count, batch.files.count < 32 { return batch }
            submit()
        }
        let batch = lock.withLock {
            while true {
                for batch in batches where batch.state == .idle { return batch }
                lock.wait()
            }
        }
        batch.files.removeLast(batch.files.count)
        batch.names.removeLast(batch.names.count)
        batch.used = 0
        current = batch
        return batch
    }

    func space(_ size: Int) -> UnsafeMutableRawBufferPointer {
        let batch = batch(for: size)
        return UnsafeMutableRawBufferPointer(rebasing: batch.buffer[batch.used ..< batch.used + size])
    }

    /// Hands over a file whose contents were put in `space`.
    func add(_ path: Path, _ size: Int, _ mode: mode_t, _ modified: timespec?) throws {
        let batch = current!
        let name = try batch.names.append(UnsafeBufferPointer(start: path.text, count: path.count + 1))
        try batch.files.append(File(name: name, start: batch.used, size: size, mode: mode, modified: modified))
        batch.used += size
    }

    private func submit() {
        guard let batch = current else { return }
        current = nil
        lock.withLock {
            batch.state = .ready
            lock.wakeAll()
        }
    }

    /// Waits until everything handed over so far is on disk.
    func flush() throws {
        submit()
        lock.withLock { while batches.contains(where: { $0.state != .idle }) { lock.wait() } }
        try job.check()
    }

    func close() {
        lock.withLock {
            closed = true
            lock.wakeAll()
        }
        for thread in threads { thread.join() }
    }

    private func work() {
        while true {
            let next = lock.withLock { () -> Batch? in
                while true {
                    for batch in batches where batch.state == .ready {
                        batch.state = .busy
                        return batch
                    }
                    if closed { return nil }
                    lock.wait()
                }
            }
            guard let batch = next else { return }
            job.run {
                for index in 0 ..< batch.files.count where !job.isStopped {
                    let file = batch.files[index]
                    let data = UnsafeRawBufferPointer(rebasing: batch.buffer[file.start ..< file.start + file.size])
                    try staging.write(batch.names.pointer(file.name), mode: file.mode, modified: file.modified) {
                        try writeAll($0, data, at: 0)
                    }
                }
            }
            lock.withLock {
                batch.state = .idle
                lock.wakeAll()
            }
        }
    }
}
