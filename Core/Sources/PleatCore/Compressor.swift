import CPleat
import Darwin
import Foundation

public enum Compressor {
    /// The fastest encoder levels at which archives come out no larger than 7-Zip's
    /// (see bench/). Files under `smallFile` do not need the slow one, and neither does
    /// data whose first `probe` bytes shrink more than `repetitive` times or by under a tenth.
    static let level: Int32 = 10, smallLevel: Int32 = 7
    static let smallFile = 128 << 10, probe = 64 << 10, repetitive = 8
    static let piece = 1 << 20
    static let window = 32768

    /// Creates `folder/name.zip` from `items` and returns it. Names are numbered, never replaced.
    public static func compress(_ items: [URL], to folder: URL? = nil, job: Job = Job()) throws -> URL {
        guard let first = items.first else { throw PleatError.nothingToCompress }
        let folder = folder ?? first.deletingLastPathComponent()
        let name = items.count == 1 ? first.lastPathComponent + ".zip" : "Archive.zip"
        let sources = try items.flatMap { try Source.walk($0) }
        guard !sources.isEmpty else { throw PleatError.nothingToCompress }

        var template = Array((folder.path + "/.pleat-XXXXXX").utf8CString)
        let fd = mkstemp(&template)
        guard fd >= 0 else { throw PleatError.errno("Writing to \(folder.lastPathComponent)") }
        let partial = URL(fileURLWithPath: String(decoding: template.dropLast().map(UInt8.init(bitPattern:)), as: UTF8.self))
        var published = false
        defer {
            close(fd)
            if !published { unlink(partial.path) }
        }
        try ZipWriter(fd: fd, sources: sources, job: job).run()
        fchmod(fd, 0o644)
        let result = try Staging.move(partial, to: folder, named: name)
        published = true
        return result
    }
}

/// A file, folder or link to put in the archive.
struct Source {
    enum Kind { case file, folder, link(String), metadata(Data) }

    var url: String
    var path: String
    var kind: Kind
    var size: UInt64
    var mode: mode_t
    var modified: Int

    static func walk(_ root: URL) throws -> [Source] {
        let rootPath = root.standardizedFileURL.path
        let prefix = (rootPath as NSString).deletingLastPathComponent
        let drop = prefix == "/" ? 1 : prefix.utf8.count + 1
        var paths: [UnsafeMutablePointer<CChar>?] = [strdup(rootPath), nil]
        defer { free(paths[0]) }
        guard let tree = fts_open(&paths, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, { a, b in
            strcmp(nameOf(a!.pointee!), nameOf(b!.pointee!))
        }) else { throw PleatError.cannotOpen(root.lastPathComponent) }
        defer { fts_close(tree) }

        var found: [Source] = []
        while let node = fts_read(tree) {
            let info = Int32(node.pointee.fts_info)
            if info == FTS_DP { continue }
            let url = String(cString: node.pointee.fts_path)
            let path = String(url.utf8.dropFirst(drop)) ?? url
            if info == FTS_DNR || info == FTS_ERR || info == FTS_NS { throw PleatError.cannotOpen(path) }
            if strcmp(nameOf(node), ".DS_Store") == 0 { continue }
            let status = node.pointee.fts_statp.pointee
            var source = Source(
                url: url, path: path, kind: .file, size: 0, mode: status.st_mode, modified: status.st_mtimespec.tv_sec
            )
            switch status.st_mode & S_IFMT {
            case S_IFREG: source.size = UInt64(status.st_size)
            case S_IFDIR: source.kind = .folder
            case S_IFLNK:
                var target = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
                guard readlink(url, &target, Int(PATH_MAX)) > 0 else { throw PleatError.cannotOpen(path) }
                source.kind = .link(String(decoding: target.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self))
            default: continue // Sockets and pipes hold no data.
            }
            found.append(source)
            if let metadata = metadata(of: source) { found.append(metadata) }
        }
        return found
    }

    /// Finder tags, custom icons, resource forks and script signatures, in the
    /// "__MACOSX/._name" form that macOS and other Mac tools read back.
    private static func metadata(of source: Source) -> Source? {
        if case .link = source.kind { return nil }
        var names = [CChar](repeating: 0, count: 2048)
        let length = listxattr(source.url, &names, names.count, XATTR_NOFOLLOW)
        guard length > 0 else { return nil }
        let keep = names[..<length].split(separator: 0).contains { name in
            let name = String(decoding: name.map(UInt8.init(bitPattern:)), as: UTF8.self)
            return name == "com.apple.ResourceFork" || name == "com.apple.FinderInfo"
                || name.hasPrefix("com.apple.cs.") || name.hasPrefix("com.apple.metadata:_kMDItemUserTags")
        }
        guard keep else { return nil }
        let packed = NSTemporaryDirectory() + "pleat-" + UUID().uuidString
        defer { unlink(packed) }
        guard copyfile(source.url, packed, nil, copyfile_flags_t(COPYFILE_PACK | COPYFILE_XATTR | COPYFILE_NOFOLLOW)) == 0,
              let data = FileManager.default.contents(atPath: packed)
        else { return nil }
        let folder = Staging.parent(source.path).map { $0 + "/" } ?? ""
        return Source(
            url: source.url, path: "__MACOSX/\(folder)._\(source.path.dropFirst(folder.count))", kind: .metadata(data),
            size: UInt64(data.count), mode: S_IFREG | 0o644, modified: source.modified
        )
    }
}

private func nameOf(_ node: UnsafePointer<FTSENT>) -> UnsafePointer<CChar> {
    // fts_name is a C flexible array, which Swift imports as its first element.
    UnsafeRawPointer(node).advanced(by: MemoryLayout<FTSENT>.offset(of: \.fts_name)!).assumingMemoryBound(to: CChar.self)
}

/// Writes a ZIP on every core. Work is cut into jobs (a run of small files, or one piece
/// of a large file) that are compressed in any order and laid out in the original order,
/// so the same input always gives the same archive.
private final class ZipWriter: @unchecked Sendable {
    private enum Task {
        case files(Range<Int>)
        case piece(source: Int, offset: UInt64, size: Int, last: Bool)
    }

    private struct Record {
        var method: UInt16 = 0
        var crc: UInt32 = 0
        var packed: UInt64 = 0
        var size: UInt64 = 0
        var offset: UInt64 = 0
    }

    private let fd: Int32, sources: [Source], job: Job
    private var tasks: [Task] = []
    private var records: [Record]
    /// Compressed output on its way to its place in the file.
    private struct Finished {
        var output: UnsafeMutableRawBufferPointer
        var used: Int
        /// Leading bytes left for a large file's header, which its last piece writes.
        var blank: Int
        var records: [(Int, Record)]
        var start: UInt64 = 0
    }

    private static let ahead = 64
    private let turn = NSCondition()
    private var nextTask = 0, nextTurn = 0, position: UInt64 = 0
    private var waiting: [Int: Finished] = [:]
    private var idle: [UnsafeMutableRawBufferPointer] = []

    deinit {
        for buffer in idle + waiting.values.map(\.output) { buffer.deallocate() }
    }

    init(fd: Int32, sources: [Source], job: Job) {
        self.fd = fd
        self.sources = sources
        self.job = job
        records = Array(repeating: Record(), count: sources.count)
    }

    func run() throws {
        var start = 0, bytes = 0
        func flush(_ end: Int) {
            if start < end { tasks.append(.files(start ..< end)) }
            start = end
            bytes = 0
        }
        for (index, source) in sources.enumerated() {
            if source.size > UInt64(Compressor.piece) {
                flush(index)
                let count = (source.size + UInt64(Compressor.piece) - 1) / UInt64(Compressor.piece)
                for piece in 0 ..< count {
                    let offset = piece * UInt64(Compressor.piece)
                    tasks.append(.piece(
                        source: index, offset: offset, size: Int(min(UInt64(Compressor.piece), source.size - offset)),
                        last: piece == count - 1
                    ))
                }
                start = index + 1
            } else {
                bytes += Int(source.size)
                if bytes >= 256 << 10 || index - start >= 63 { flush(index + 1) }
            }
        }
        flush(sources.count)
        job.expect(sources.reduce(0) { $0 + $1.size })
        onThreads(min(CPU.count, tasks.count)) { [self] _ in Worker(self).work() }
        try job.check()
        try writeDirectory()
    }

    private final class Worker {
        let zip: ZipWriter
        let encoder = pl_encoder_new(Compressor.level)
        let smallEncoder = pl_encoder_new(Compressor.smallLevel)
        let input = UnsafeMutableRawBufferPointer.allocate(byteCount: Compressor.piece + Compressor.window + 1, alignment: 16384)
        var output = UnsafeMutableRawBufferPointer(start: nil, count: 0)
        var used = 0, blank = 0

        init(_ zip: ZipWriter) { self.zip = zip }

        deinit {
            pl_encoder_free(encoder)
            pl_encoder_free(smallEncoder)
            input.deallocate()
        }

        func work() {
            guard encoder != nil, smallEncoder != nil else { return zip.job.fail(.system("Compressing", ENOMEM)) }
            while let index = zip.claim() {
                (output, used, blank) = (zip.buffer(), 0, 0)
                var records: [(Int, Record)] = []
                let ok = zip.job.run {
                    switch zip.tasks[index] {
                    case let .files(range):
                        for source in range { records.append((source, try file(zip.sources[source]))) }
                    case let .piece(source, offset, size, last):
                        records = [(source, try piece(zip.sources[source], offset, size, last))]
                    }
                }
                guard ok else { return zip.recycle(output) }
                zip.deliver(index, Finished(output: output, used: used, blank: blank, records: records))
            }
        }

        private func reserve(_ count: Int) {
            guard used + count > output.count else { return }
            let bigger = UnsafeMutableRawBufferPointer.allocate(byteCount: (used + count) * 2, alignment: 16384)
            bigger.copyMemory(from: UnsafeRawBufferPointer(rebasing: output[..<used]))
            output.deallocate()
            output = bigger
        }

        private func append(_ bytes: [UInt8]) {
            reserve(bytes.count)
            bytes.withUnsafeBytes { UnsafeMutableRawBufferPointer(rebasing: output[used...]).copyMemory(from: $0) }
            used += bytes.count
        }

        private func deflate(_ at: Int, _ count: Int, dictionary: Int, last: Bool) throws -> Int {
            let bound = pl_deflate_bound(count)
            reserve(bound)
            let source = input.baseAddress!.assumingMemoryBound(to: UInt8.self) + at
            let target = output.baseAddress!.assumingMemoryBound(to: UInt8.self) + used
            var fast = dictionary == 0 && count < Compressor.smallFile
            if !fast, count > Compressor.probe {
                let sample = pl_deflate(smallEncoder, source, Compressor.probe, dictionary, 1, target, bound)
                fast = sample * Compressor.repetitive < Compressor.probe || sample * 10 > Compressor.probe * 9
            }
            let size = pl_deflate(fast ? smallEncoder : encoder, source, count, dictionary, last ? 1 : 0, target, bound)
            guard size > 0 else { throw PleatError.system("Compressing", ENOMEM) }
            return size
        }

        private func file(_ source: Source) throws -> Record {
            var count = 0
            switch source.kind {
            case .folder: break
            case let .link(target):
                input.copyBytes(from: target.utf8)
                count = target.utf8.count
            case let .metadata(data) where data.count <= input.count:
                input.copyBytes(from: data)
                count = data.count
            case .metadata: break // Larger than a piece, which no icon or tag is.
            case .file:
                let file = open(source.url, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
                guard file >= 0 else { throw PleatError.cannotOpen(source.path) }
                defer { close(file) }
                count = try zip.read(file, input, at: 0, source)
                guard count <= Compressor.piece else { throw PleatError.changed(source.path) }
            }
            var record = Record(crc: pl_crc32(0, input.baseAddress, count), packed: UInt64(count), size: UInt64(count))
            // Leave room for the header, then see whether compressing pays.
            let header = used, name = Array(zip.name(source).utf8)
            let length = 30 + name.count + 9
            record.offset = UInt64(header)
            append([UInt8](repeating: 0, count: length))
            if case .file = source.kind, count > 0 {
                let packed = try deflate(0, count, dictionary: 0, last: true)
                if packed < count {
                    record.method = 8
                    record.packed = UInt64(packed)
                    used += packed
                }
            }
            if record.method == 0 { append(Array(input[..<count])) }
            let bytes = ZipWriter.localHeader(source, name, record)
            UnsafeMutableRawBufferPointer(rebasing: output[header...]).copyBytes(from: bytes)
            return record
        }

        private func piece(_ source: Source, _ offset: UInt64, _ size: Int, _ last: Bool) throws -> Record {
            let file = open(source.url, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
            guard file >= 0 else { throw PleatError.cannotOpen(source.path) }
            defer { close(file) }
            let dictionary = offset == 0 ? 0 : Compressor.window
            let wanted = UnsafeMutableRawBufferPointer(rebasing: input[..<(dictionary + size + (last ? 1 : 0))])
            guard try zip.read(file, wanted, at: Int64(offset) - Int64(dictionary), source) == dictionary + size else {
                throw PleatError.changed(source.path)
            }
            var record = Record(method: 8, size: UInt64(size))
            record.crc = pl_crc32(0, input.baseAddress! + dictionary, size)
            if offset == 0 {
                blank = zip.largeHeader(source, Record()).count
                append([UInt8](repeating: 0, count: blank))
            }
            let packed = try deflate(dictionary, size, dictionary: dictionary, last: last)
            used += packed
            record.packed = UInt64(packed)
            return record
        }
    }

    private func claim() -> Int? {
        turn.lock()
        defer { turn.unlock() }
        // One slow piece must not stall the others, but bounds how far they get ahead.
        while nextTask < tasks.count, nextTask >= nextTurn + Self.ahead, !job.isStopped { turn.wait() }
        guard nextTask < tasks.count, !job.isStopped else {
            turn.broadcast()
            return nil
        }
        nextTask += 1
        return nextTask - 1
    }

    private func buffer() -> UnsafeMutableRawBufferPointer {
        turn.withLock { idle.popLast() } ?? .allocate(byteCount: Compressor.piece + (64 << 10), alignment: 16384)
    }

    private func recycle(_ buffer: UnsafeMutableRawBufferPointer) {
        turn.withLock {
            idle.append(buffer)
            turn.broadcast()
        }
    }

    /// Lays out everything whose turn has come and writes it.
    private func deliver(_ index: Int, _ finished: Finished) {
        var placed: [Finished] = []
        turn.withLock {
            waiting[index] = finished
            while var next = waiting.removeValue(forKey: nextTurn) {
                next.start = position
                position += UInt64(next.used)
                merge(nextTurn, next)
                nextTurn += 1
                placed.append(next)
            }
            turn.broadcast()
        }
        for item in placed {
            job.run {
                let bytes = UnsafeRawBufferPointer(rebasing: item.output[item.blank ..< item.used])
                try writeAll(fd, bytes, at: Int64(item.start) + Int64(item.blank))
                job.advance(item.records.reduce(0) { $0 + $1.1.size })
            }
            recycle(item.output)
        }
    }

    private func merge(_ index: Int, _ finished: Finished) {
        guard case let .piece(source, offset, _, last) = tasks[index] else {
            for (source, record) in finished.records {
                records[source] = record
                records[source].offset += finished.start
            }
            return
        }
        let piece = finished.records[0].1
        if offset == 0 {
            records[source] = piece
            records[source].offset = finished.start
        } else {
            records[source].crc = pl_crc32_combine(records[source].crc, piece.crc, piece.size)
            records[source].packed += piece.packed
            records[source].size += piece.size
        }
        guard last else { return }
        job.run {
            try largeHeader(sources[source], records[source]).withUnsafeBytes {
                try writeAll(fd, $0, at: Int64(records[source].offset))
            }
        }
    }

    private func read(_ file: Int32, _ buffer: UnsafeMutableRawBufferPointer, at offset: Int64, _ source: Source) throws -> Int {
        var done = 0
        while done < buffer.count {
            let n = pread(file, buffer.baseAddress! + done, buffer.count - done, offset + Int64(done))
            if n < 0, errno == EINTR { continue }
            guard n >= 0 else { throw PleatError.cannotOpen(source.path) }
            if n == 0 { break }
            done += n
        }
        return done
    }

    // MARK: Headers

    private static let zip64 = UInt64(UInt32.max)

    private func name(_ source: Source) -> String {
        let name = source.path.precomposedStringWithCanonicalMapping
        if case .folder = source.kind { return name + "/" }
        return name
    }

    private static func clock(_ seconds: Int) -> (time: UInt16, date: UInt16) {
        var value = seconds, parts = tm()
        localtime_r(&value, &parts)
        guard parts.tm_year >= 80 else { return (0, 0x21) }
        return (UInt16(parts.tm_hour << 11 | parts.tm_min << 5 | parts.tm_sec / 2),
                UInt16(min(parts.tm_year - 80, 127) << 9 | (parts.tm_mon + 1) << 5 | parts.tm_mday))
    }

    private static func localHeader(_ source: Source, _ name: [UInt8], _ record: Record, zip64: Bool = false) -> [UInt8] {
        let clock = clock(source.modified)
        var out = Bytes()
        out.u32(0x0403_4B50)
        out.u16(zip64 ? 45 : 20)
        out.u16(0x800)
        out.u16(record.method)
        out.u16(clock.time)
        out.u16(clock.date)
        out.u32(record.crc)
        out.u32(zip64 ? .max : UInt32(record.packed))
        out.u32(zip64 ? .max : UInt32(record.size))
        out.u16(UInt16(name.count))
        out.u16(zip64 ? 29 : 9)
        out.bytes += name
        out.time(source.modified)
        if zip64 {
            out.u16(1)
            out.u16(16)
            out.u64(record.size)
            out.u64(record.packed)
        }
        return out.bytes
    }

    /// Large files reserve ZIP64 fields up front when the compressed size could need them.
    private func largeHeader(_ source: Source, _ record: Record) -> [UInt8] {
        Self.localHeader(source, Array(name(source).utf8), record, zip64: source.size > 0xF000_0000)
    }

    private func writeDirectory() throws {
        var out = Bytes()
        let start = position
        for (source, record) in zip(sources, records) {
            let name = Array(name(source).utf8), clock = Self.clock(source.modified)
            guard name.count <= Int(UInt16.max) else { throw PleatError.system("Naming \(source.path)", ENAMETOOLONG) }
            var wide = Bytes()
            for value in [record.size, record.packed, record.offset] where value >= Self.zip64 { wide.u64(value) }
            out.u32(0x0201_4B50)
            out.u16(3 << 8 | 45)
            out.u16(wide.bytes.isEmpty ? 20 : 45)
            out.u16(0x800)
            out.u16(record.method)
            out.u16(clock.time)
            out.u16(clock.date)
            out.u32(record.crc)
            out.u32(UInt32(min(record.packed, Self.zip64)))
            out.u32(UInt32(min(record.size, Self.zip64)))
            out.u16(UInt16(name.count))
            out.u16(UInt16(9 + (wide.bytes.isEmpty ? 0 : 4 + wide.bytes.count)))
            out.u16(0)
            out.u16(0)
            out.u16(0)
            var attributes = UInt32(source.mode) << 16
            if case .folder = source.kind { attributes |= 0x10 }
            out.u32(attributes)
            out.u32(UInt32(min(record.offset, Self.zip64)))
            out.bytes += name
            out.time(source.modified)
            if !wide.bytes.isEmpty {
                out.u16(1)
                out.u16(UInt16(wide.bytes.count))
                out.bytes += wide.bytes
            }
        }
        let size = UInt64(out.bytes.count), count = UInt64(sources.count)
        if count >= 0xFFFF || start >= Self.zip64 || size >= Self.zip64 {
            out.u32(0x0606_4B50)
            out.u64(44)
            out.u16(3 << 8 | 45)
            out.u16(45)
            out.u32(0)
            out.u32(0)
            out.u64(count)
            out.u64(count)
            out.u64(size)
            out.u64(start)
            out.u32(0x0706_4B50)
            out.u32(0)
            out.u64(start + size)
            out.u32(1)
        }
        out.u32(0x0605_4B50)
        out.u16(0)
        out.u16(0)
        out.u16(UInt16(min(count, 0xFFFF)))
        out.u16(UInt16(min(count, 0xFFFF)))
        out.u32(UInt32(min(size, Self.zip64)))
        out.u32(UInt32(min(start, Self.zip64)))
        out.u16(0)
        try out.bytes.withUnsafeBytes { try writeAll(fd, $0, at: Int64(start)) }
    }

    private struct Bytes {
        var bytes: [UInt8] = []
        mutating func u16(_ value: UInt16) { append(value) }
        mutating func u32(_ value: UInt32) { append(value) }
        mutating func u64(_ value: UInt64) { append(value) }
        mutating func time(_ seconds: Int) {
            u16(0x5455)
            u16(5)
            bytes.append(1)
            u32(UInt32(bitPattern: Int32(clamping: seconds)))
        }

        private mutating func append(_ value: some FixedWidthInteger) {
            withUnsafeBytes(of: value.littleEndian) { bytes += $0 }
        }
    }
}
