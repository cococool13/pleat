import CPleat
import Darwin

public enum Extractor {
    /// Smaller files are decoded by one thread each. Larger ones are decoded one after
    /// another, each on several threads.
    static let smallLimit: UInt64 = 8 << 20
    /// APFS creates files fastest from about four threads; more only wait on each other.
    static let creators = 4
    /// Each takes 140 KB. Past this, more speed up little.
    static let decoders = min(CPU.count, 7)

    /// Unpacks `archive` into `folder` and returns the path of the new file or folder.
    public static func extract(_ archive: String, to folder: String, password: String? = nil, job: Job = Job()) throws -> String {
        let file = try MappedFile(archive)
        let staging = try Staging(in: folder, quarantineOf: archive)
        let name = baseName(lastComponent(archive))

        do {
            let zip = try ZipReader(file)
            if let zip, zip.allSatisfy({ !$0.encrypted && ($0.method == 0 || $0.method == 8) }) {
                try Unzipper(zip, staging, job).run()
            } else {
                try StreamExtractor(
                    archive: archive, file: file, isZip: zip != nil, name: name, staging: staging, password: password, job: job
                ).run()
            }
            try job.check()
            return try staging.publish(in: folder, named: name)
        } catch {
            staging.discard()
            throw error
        }
    }

    /// "photos.tar.gz" → "photos"
    static func baseName(_ name: String) -> String {
        var stem = splitExtension(name).stem
        let inner = splitExtension(stem)
        if inner.ending.lowercased() == ".tar" { stem = inner.stem }
        return stem.isEmpty ? name : stem
    }
}

/// Where decoded bytes go: into a file, up to `limit` bytes.
final class Output: @unchecked Sendable {
    private let job: Job
    var fd: Int32 = -1, limit: UInt64 = .max, progress = false

    init(_ job: Job) { self.job = job }

    static let sink: pl_sink = { context, data, count, offset in
        let output = Unmanaged<Output>.fromOpaque(context!).takeUnretainedValue()
        if let data { return output.take(UnsafeRawBufferPointer(start: data, count: count), offset) }
        pl_settle(output.fd, offset, UInt64(count))
        return 0
    }

    private func take(_ data: UnsafeRawBufferPointer, _ offset: UInt64) -> Int32 {
        if offset + UInt64(data.count) > limit || job.isStopped { return 1 }
        let ok = job.run { try writeAll(fd, data, at: Int64(offset)) }
        if progress { job.advance(UInt64(data.count)) }
        return ok ? 0 : 1
    }
}

/// What a thread needs to unpack one file after another.
private final class Worker {
    let path = Path(), output: Output, decoder: OpaquePointer

    init(_ job: Job) throws {
        guard let decoder = pl_decoder_new() else { throw PleatError.system("Reading", ENOMEM) }
        (self.decoder, output) = (decoder, Output(job))
    }

    deinit { pl_decoder_free(decoder) }
}

/// Unpacks a ZIP. It keeps nothing about the entries. Instead it goes through the
/// directory once for each thing that has to be done before the next.
private struct Unzipper: Sendable {
    private let zip: ZipReader, staging: Staging, job: Job

    init(_ zip: ZipReader, _ staging: Staging, _ job: Job) { (self.zip, self.staging, self.job) = (zip, staging, job) }

    func run() throws {
        let path = Path()
        var total: UInt64 = 0, files = 0, large = false, metadata = false, links = false, folders = false
        for entry in zip {
            try zip.getPath(of: entry, path)
            // Refuse impossible sizes before writing anything: DEFLATE tops out at 1032:1.
            if entry.size / 1040 > entry.packed { throw PleatError.damaged(zip.name(of: entry)) }
            total &+= entry.size
            switch entry.kind {
            case .directory: folders = true
            case .symlink: links = true
            case .file where Self.mayBeMetadata(entry): metadata = true
            case .file where entry.size > Extractor.smallLimit: large = true
            case .file: files += 1
            }
        }
        try staging.checkSpace(total)
        job.expect(total)

        try onEach(threads: min(files, Extractor.creators), where: {
            $0.kind == .file && $0.size <= Extractor.smallLimit && !Self.mayBeMetadata($0)
        }) { entry, worker in
            try staging.write(worker.path.text, mode: entry.mode, modified: entry.modified) { try unpack(entry, to: $0, worker) }
        }
        if large {
            for entry in zip where entry.kind == .file && entry.size > Extractor.smallLimit && !Self.mayBeMetadata(entry) {
                try zip.getPath(of: entry, path)
                if path.count > 0 { try unpackLarge(entry, path) }
            }
        }
        if folders { try eachFolder(path) { _ in try staging.makeFolder(path.text) } }
        if metadata {
            try onEach(threads: 1, where: { $0.kind == .file && Self.mayBeMetadata($0) }) { entry, worker in
                if let owner = try owner(of: entry, worker) {
                    try staging.addMetadata(to: owner) { try unpack(entry, to: $0, worker) }
                } else {
                    try staging.write(worker.path.text, mode: entry.mode, modified: entry.modified) { try unpack(entry, to: $0, worker) }
                }
            }
        }
        if links {
            try onEach(threads: 1, where: { $0.kind == .symlink }) { _, worker in try staging.makeParent(of: worker.path.text) }
            try onEach(threads: 1, where: { $0.kind == .symlink }) { entry, worker in
                let target = try head(of: entry, Int(PATH_MAX), worker)
                guard target.count == entry.size, pl_crc32(0, target, target.count) == entry.crc else {
                    throw PleatError.damaged(zip.name(of: entry))
                }
                try staging.link(worker.path.string, to: String(decoding: target, as: UTF8.self))
                staging.dropMetadata(of: worker.path.string)
            }
        }
        if folders { try eachFolder(path) { try staging.finishFolder(path.text, mode: $0.mode, modified: $0.modified) } }
    }

    private func eachFolder(_ path: Path, _ body: (ZipEntry) throws -> Void) throws {
        for entry in zip where entry.kind == .directory {
            try zip.getPath(of: entry, path)
            if path.count > 0, strcmp(path.text, "__MACOSX") != 0, !path.startsWith("__MACOSX/") { try body(entry) }
        }
    }

    /// Goes through the entries on several threads, in the order of the directory. `body`
    /// finds the entry's path in the worker.
    private func onEach(
        threads: Int, where wanted: @escaping @Sendable (ZipEntry) -> Bool,
        _ body: @escaping @Sendable (ZipEntry, Worker) throws -> Void
    ) throws {
        if threads == 0 { return }
        let lock = Lock()
        nonisolated(unsafe) var ahead = zip.makeIterator()
        onThreads(threads) { _ in
            job.run {
                let worker = try Worker(job)
                while !job.isStopped {
                    // Take a few neighbors at once: up to 16 files or 1 MB.
                    var count = 0
                    var entries = lock.withLock {
                        let start = ahead
                        var files = 0, bytes: UInt64 = 0
                        while files < 16, bytes < 1 << 20, let entry = ahead.next() {
                            count += 1
                            if wanted(entry) {
                                files += 1
                                bytes += entry.size
                            }
                        }
                        return start
                    }
                    if count == 0 { return }
                    var written: UInt64 = 0
                    for _ in 0 ..< count {
                        guard let entry = entries.next(), wanted(entry) else { continue }
                        try zip.getPath(of: entry, worker.path)
                        if worker.path.count == 0 { continue }
                        try body(entry, worker)
                        written += entry.size
                    }
                    job.advance(written)
                }
            }
        }
        try job.check()
    }

    // MARK: Contents

    private func unpack(_ entry: ZipEntry, to fd: Int32, _ worker: Worker) throws {
        let packed = try zip.data(of: entry)
        var result = pl_inflated(length: UInt64(packed.count), crc: 0, slices: 0, adopted: 0)
        zip.file.pass(packed)
        if entry.method == 0 {
            result.crc = pl_crc32(0, packed.baseAddress, packed.count)
            try writeAll(fd, packed, at: 0)
        } else {
            (worker.output.fd, worker.output.limit) = (fd, entry.size)
            let status = pl_inflate_small(
                worker.decoder, packed.bindMemory(to: UInt8.self).baseAddress, packed.count,
                Output.sink, Unmanaged.passUnretained(worker.output).toOpaque(), &result
            )
            try job.check()
            guard status == PL_OK else { throw PleatError.damaged(zip.name(of: entry)) }
        }
        guard result.length == entry.size, result.crc == entry.crc else { throw PleatError.damaged(zip.name(of: entry)) }
    }

    private func unpackLarge(_ entry: ZipEntry, _ path: Path) throws {
        let packed = try zip.data(of: entry)
        try staging.write(path.text, mode: entry.mode, modified: entry.modified) { fd in
            // Setting the size first lets the threads write anywhere in the file.
            guard ftruncate(fd, off_t(entry.size)) == 0 else { throw PleatError.errno("Writing \(path.string)") }
            var result = pl_inflated(length: UInt64(packed.count), crc: 0, slices: 0, adopted: 0)
            var status = PL_OK
            if entry.method == 0 {
                guard result.length == entry.size else { throw PleatError.damaged(zip.name(of: entry)) }
                result.crc = try copyLarge(packed, to: fd)
            } else {
                let output = Output(job)
                (output.fd, output.limit, output.progress) = (fd, entry.size, true)
                status = withExtendedLifetime(output) {
                    pl_inflate(
                        zip.file.file, packed.bindMemory(to: UInt8.self).baseAddress, packed.count, PL_RAW,
                        Int32(Extractor.decoders), Output.sink, Unmanaged.passUnretained(output).toOpaque(), &result
                    )
                }
            }
            try job.check()
            guard status != PL_NOMEM else { throw damaged(status, path.string) }
            guard status == PL_OK, result.length == entry.size, result.crc == entry.crc else {
                throw PleatError.damaged(zip.name(of: entry))
            }
        }
    }

    private func copyLarge(_ data: UnsafeRawBufferPointer, to fd: Int32) throws -> UInt32 {
        let piece = 1 << 20, count = (data.count + piece - 1) / piece
        let lock = Lock()
        nonisolated(unsafe) let source = data
        nonisolated(unsafe) var next = 0, joined = 0, sum: UInt32 = 0
        onThreads(min(count, Extractor.creators)) { _ in
            defer { lock.withLock { lock.wakeAll() } }
            while !job.isStopped {
                let index = lock.withLock {
                    next += 1
                    return next - 1
                }
                guard index < count else { return }
                let part = UnsafeRawBufferPointer(rebasing: source[index * piece ..< min((index + 1) * piece, source.count)])
                zip.file.pass(part)
                let crc = pl_crc32(0, part.baseAddress, part.count)
                if !job.run({ try writeAll(fd, part, at: Int64(index * piece)) }) { return }
                pl_settle(fd, UInt64(index * piece), UInt64(part.count))
                job.advance(UInt64(part.count))
                lock.withLock {
                    while joined < index, !job.isStopped { lock.wait() }
                    sum = pl_crc32_combine(sum, crc, UInt64(part.count))
                    joined += 1
                    lock.wakeAll()
                }
            }
        }
        try job.check()
        return sum
    }

    // MARK: Mac metadata

    /// Whether the last part of the name starts with "._".
    private static func mayBeMetadata(_ entry: ZipEntry) -> Bool {
        let name = entry.name
        var at = name.count
        while at > 0, name[at - 1] != UInt8(ascii: "/") { at -= 1 }
        return name.count - at > 2 && name[at] == UInt8(ascii: ".") && name[at + 1] == UInt8(ascii: "_")
    }

    /// "__MACOSX/a/._b", or Apple's command line tools' "a/._b" next to "a/b", describes
    /// "a/b" when it holds AppleDouble data.
    private func owner(of entry: ZipEntry, _ worker: Worker) throws -> String? {
        let start = try head(of: entry, 26, worker), path = worker.path.string
        guard start.count == 26, start.starts(with: [0, 5, 0x16, 7]) else { return nil }
        let apart = path.hasPrefix("__MACOSX/")
        let rest = apart ? String(path.dropFirst("__MACOSX/".count)) : path
        let name = lastComponent(rest)
        guard name.hasPrefix("._") else { return nil }
        let owner = String(rest.dropLast(name.count) + name.dropFirst(2))
        return apart || staging.exists(owner) ? owner : nil
    }

    /// The first `count` bytes of an entry.
    private func head(of entry: ZipEntry, _ count: Int, _ worker: Worker) throws -> [UInt8] {
        final class Head {
            var bytes: [UInt8] = [], count = 0
        }
        let packed = try zip.data(of: entry)
        if entry.method == 0 { return Array(packed.prefix(count)) }
        let head = Head()
        head.count = count
        var result = pl_inflated()
        let status = withExtendedLifetime(head) {
            pl_inflate_small(worker.decoder, packed.bindMemory(to: UInt8.self).baseAddress, packed.count, { context, data, count, _ in
                let head = Unmanaged<Head>.fromOpaque(context!).takeUnretainedValue()
                head.bytes += UnsafeBufferPointer(start: data, count: min(count, head.count - head.bytes.count))
                return head.bytes.count == head.count ? 1 : 0
            }, Unmanaged.passUnretained(head).toOpaque(), &result)
        }
        guard status == PL_OK || status == PL_STOPPED else { throw PleatError.damaged(zip.name(of: entry)) }
        return head.bytes
    }
}
