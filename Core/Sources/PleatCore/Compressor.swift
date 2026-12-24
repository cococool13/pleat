import CPleat
import Darwin

public enum Compressor {
    /// Each thread takes about 60 KB. One file gets few, and folders of many files, which
    /// take memory anyway, get more.
    static func threads(for items: Int) -> Int { min(CPU.count, 7 + items / 1024) }

    /// Creates `folder/name.zip` from `items` and returns its path. Names are numbered,
    /// never replaced.
    public static func compress(_ items: [String], to folder: String? = nil, job: Job = Job()) throws -> String {
        let items = items.map(absolute)
        guard let first = items.first else { throw PleatError.nothingToCompress }
        let folder = folder ?? parent(first).flatMap { $0.isEmpty ? nil : $0 } ?? "/"
        let name = items.count == 1 ? lastComponent(first) + ".zip" : "Archive.zip"
        let sources = try Sources(items)
        guard sources.count > 0 else { throw PleatError.nothingToCompress }

        let template = strdup(folder + "/.pleat-XXXXXX")!
        defer { free(template) }
        let fd = mkstemp(template)
        guard fd >= 0 else { throw PleatError.errno("Writing to \(lastComponent(folder))") }
        let partial = String(cString: template)
        var published = false
        defer {
            close(fd)
            if !published { unlink(partial) }
        }
        try ZipWriter(fd: fd, partial, sources, job).run()
        fchmod(fd, 0o644)
        let result = try Staging.move(partial, to: folder, named: name)
        published = true
        return result
    }
}

/// A file, folder or link to put in the archive, and then its record there. A folder of a
/// million files needs a million of these, so they are small: the path is only the last
/// part of the name and the number of the folder it is in.
private struct Source: BitwiseCopyable {
    enum Kind: UInt8 { case file, folder, link, metadata }

    /// The most sources there can be. A `parent` from here on is none.
    static let top: UInt32 = 1 << 31

    var size: UInt64, modified: Int
    var packed: UInt64 = 0, offset: UInt64 = 0
    var name: Int
    var crc: UInt32 = 0
    /// The number of the folder it is in. For one of the items to compress, which one, counted
    /// down from the highest number.
    var parent: UInt32
    var nameCount: UInt16, mode: mode_t
    var method: UInt8 = 0
    private var rawKind: Kind.RawValue

    var kind: Kind { Kind(rawValue: rawKind)! }

    init(kind: Kind, name: Int, nameCount: Int, parent: UInt32, size: UInt64 = 0, mode: mode_t, modified: Int) {
        (self.name, self.nameCount, self.parent) = (name, UInt16(nameCount), parent)
        (self.size, self.mode, self.modified, rawKind) = (size, mode, modified, kind.rawValue)
    }
}

/// Everything to compress, in the order of the archive's directory: folders before what
/// is in them, and names sorted.
private final class Sources: @unchecked Sendable {
    private let list = Pile<Source>(), names = Pile<CChar>(), children = Pile<Int>()
    /// The folders the items to compress are in, without a slash at the end.
    private let places: [String]
    private(set) var bytes: UInt64 = 0

    var count: Int { list.count }
    subscript(_ index: Int) -> Source { list[index] }

    func pointer(_ index: Int) -> UnsafeMutablePointer<Source> { list.pointer(index) }

    init(_ items: [String]) throws {
        places = items.map { parent($0) ?? "" }
        let path = Path()
        for (index, item) in items.enumerated() {
            path.cut(to: 0)
            try path.append(places[index])
            let name = lastComponent(item)
            guard !name.isEmpty else { throw PleatError.cannotOpen("/") }
            var device: dev_t?
            try add(names.append(Array(name.utf8CString)), at: path, in: .max - UInt32(index), &device)
        }
    }

    /// Adds the item called `name` in the folder at `path`, with everything in it.
    private func add(_ name: Int, at path: Path, in parent: UInt32, _ device: inout dev_t?) throws {
        let place = path.count
        defer { path.cut(to: place) }
        try path.append("/")
        try path.append(names.pointer(name))
        func fail() -> PleatError { .cannotOpen(lastComponent(path.string)) }

        var info = stat()
        guard lstat(path.text, &info) == 0 else { throw fail() }
        let kind: Source.Kind
        switch info.st_mode & S_IFMT {
        case S_IFREG: kind = .file
        case S_IFDIR: kind = .folder
        case S_IFLNK: kind = .link
        default: return // Sockets and pipes hold no data.
        }
        let index = UInt32(count), nameCount = path.count - place - 1
        guard index < Source.top else { throw PleatError.system("Compressing", ENOMEM) }
        try list.append(Source(
            kind: kind, name: name, nameCount: nameCount, parent: parent, size: kind == .file ? UInt64(info.st_size) : 0,
            mode: info.st_mode, modified: info.st_mtimespec.tv_sec
        ))
        if kind == .file { bytes += UInt64(info.st_size) }
        if kind != .link, Self.hasMetadata(path.text) {
            try list.append(Source(
                kind: .metadata, name: name, nameCount: nameCount, parent: index, mode: S_IFREG | 0o644, modified: info.st_mtimespec.tv_sec
            ))
        }
        guard kind == .folder, info.st_dev == device ?? info.st_dev else { return }
        device = info.st_dev

        // The names of what is in this folder, on top of those of the folders around it.
        let first = children.count
        defer { children.removeLast(children.count - first) }
        guard let folder = opendir(path.text) else { throw fail() }
        do {
            defer { closedir(folder) }
            while let item = readdir(folder) {
                let name = nameOf(item)
                if strcmp(name, ".") == 0 || strcmp(name, "..") == 0 || strcmp(name, ".DS_Store") == 0 { continue }
                try children.append(names.append(UnsafeBufferPointer(start: name, count: strlen(name) + 1)))
            }
        }
        let last = children.count
        if first == last { return }
        qsort_r(children.pointer(first), last - first, MemoryLayout<Int>.stride, names.pointer(0)) { names, a, b in
            let names = names!.assumingMemoryBound(to: CChar.self)
            return strcmp(names + a!.load(as: Int.self), names + b!.load(as: Int.self))
        }
        for child in first ..< last { try add(children[child], at: path, in: index, &device) }
    }

    /// Appends the path in the archive.
    func appendPath(_ index: Int, to path: Path) throws {
        let source = list[index]
        if source.kind == .metadata {
            try path.append("__MACOSX/")
            try appendPath(Int(source.parent), to: path)
            path.cut(to: path.count - Int(source.nameCount))
            try path.append("._")
        } else if source.parent < Source.top {
            try appendPath(Int(source.parent), to: path)
            try path.append("/")
        }
        try path.append(names.pointer(source.name))
    }

    func path(_ index: Int) -> String {
        let path = Path()
        try? appendPath(index, to: path)
        return path.string
    }

    /// Sets the path on disk. For metadata, that of the item it belongs to.
    func locate(_ index: Int, _ path: Path) throws {
        let owner = list[index].kind == .metadata ? Int(list[index].parent) : index
        var top = owner
        while list[top].parent < Source.top { top = Int(list[top].parent) }
        path.cut(to: 0)
        try path.append(places[Int(UInt32.max - list[top].parent)])
        try path.append("/")
        try appendPath(owner, to: path)
    }

    /// Finder tags, custom icons, resource forks and script signatures travel in the
    /// "__MACOSX/._name" form that macOS and other Mac tools read back.
    private static func hasMetadata(_ path: UnsafePointer<CChar>) -> Bool {
        withUnsafeTemporaryAllocation(of: CChar.self, capacity: 2048) { names in
            let length = listxattr(path, names.baseAddress, names.count, XATTR_NOFOLLOW)
            var at = 0
            while at < length {
                let name = names.baseAddress! + at
                if strcmp(name, "com.apple.ResourceFork") == 0 || strcmp(name, "com.apple.FinderInfo") == 0
                    || strncmp(name, "com.apple.cs.", 13) == 0
                    || strncmp(name, "com.apple.metadata:_kMDItemUserTags", 35) == 0 { return true }
                at += strlen(name) + 1
            }
            return false
        }
    }
}

/// Writes a ZIP. Small files are compressed one per thread, larger ones one after another
/// on all threads, and the rest needs no compression. Everything gets its place in a
/// fixed order, so the same input always gives the same archive.
private final class ZipWriter: @unchecked Sendable {
    private let fd: Int32, partial: String, sources: Sources, job: Job
    private let lock = Lock()
    private var position: UInt64 = 0
    /// Where `next` and the callbacks of the large files are.
    private var cursor = 0
    private let path = Path()
    /// For headers. While large files are compressed, only inside `lock`.
    private let scratch = Bytes(capacity: 32 << 10), scratchPath = Path()

    init(fd: Int32, _ partial: String, _ sources: Sources, _ job: Job) {
        (self.fd, self.partial, self.sources, self.job) = (fd, partial, sources, job)
    }

    func run() throws {
        job.expect(sources.bytes)
        try writeSmall()
        try writeLarge()
        try writeRest()
        try writeDirectory()
    }

    private func open(_ index: Int, _ path: Path) throws -> (Int32, stat) {
        try sources.locate(index, path)
        let file = Darwin.open(path.text, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard file >= 0 else { throw PleatError.cannotOpen(sources.path(index)) }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(file)
            throw PleatError.changed(sources.path(index))
        }
        return (file, info)
    }

    // MARK: Small files

    private static func isSmall(_ source: Source) -> Bool {
        source.kind == .file && source.size > 0 && source.size <= UInt64(PL_SMALL)
    }

    /// Each thread takes a few neighbors, compresses them and writes them in one go, in turn.
    private func writeSmall() throws {
        var files = 0
        for index in 0 ..< sources.count where Self.isSmall(sources[index]) { files += 1 }
        if files == 0 { return }
        nonisolated(unsafe) var claimed = 0, turn = 0, next = 0
        onThreads(min(CPU.count, 4 + files / 512)) { [self] _ in
            defer { lock.withLock { lock.wakeAll() } }
            guard let encoder = pl_small_new() else { return job.fail(.system("Compressing", ENOMEM)) }
            defer { pl_small_free(encoder) }
            let out = Bytes(capacity: 128 << 10), path = Path()
            let input = UnsafeMutableRawBufferPointer.allocate(byteCount: Int(PL_SMALL) + 1, alignment: 16384)
            defer { input.deallocate() }
            while !job.isStopped {
                let (batch, range) = lock.withLock {
                    let start = next
                    var files = 0, bytes: UInt64 = 0
                    while next < sources.count, files < 32, bytes < 32 << 10 {
                        if Self.isSmall(sources[next]) {
                            files += 1
                            bytes += sources[next].size
                        }
                        next += 1
                    }
                    claimed += 1
                    return (claimed - 1, start ..< next)
                }
                if range.isEmpty { return }
                out.count = 0
                var bytes: UInt64 = 0
                let ok = job.run {
                    for index in range where Self.isSmall(sources[index]) {
                        try compressSmall(index, path, input, encoder, out)
                        bytes += sources[index].size
                    }
                }
                guard ok else { return }
                let start = lock.withLock { () -> UInt64? in
                    while turn != batch, !job.isStopped { lock.wait() }
                    guard turn == batch else { return nil }
                    turn += 1
                    position += UInt64(out.count)
                    lock.wakeAll()
                    return position - UInt64(out.count)
                }
                guard let start else { return }
                for index in range where Self.isSmall(sources[index]) { sources.pointer(index).pointee.offset += start }
                job.run { try writeAll(fd, out.filled, at: Int64(start)) }
                job.advance(bytes)
            }
        }
        try job.check()
    }

    private func compressSmall(
        _ index: Int, _ path: Path, _ input: UnsafeMutableRawBufferPointer, _ encoder: OpaquePointer, _ out: Bytes
    ) throws {
        let (file, _) = try open(index, path)
        defer { close(file) }
        let source = sources.pointer(index)
        var count = 0
        while count < input.count {
            let n = read(file, input.baseAddress! + count, input.count - count)
            if n < 0, errno == EINTR { continue }
            guard n >= 0 else { throw PleatError.cannotOpen(sources.path(index)) }
            if n == 0 { break }
            count += n
        }
        guard count == source.pointee.size else { throw PleatError.changed(sources.path(index)) }
        // Leave room for the header, then see whether compressing pays.
        let header = out.count
        try setName(index, path)
        source.pointee.offset = UInt64(header)
        source.pointee.crc = pl_crc32(0, input.baseAddress, count)
        let data = try out.reserve(30 + path.count + 9 + count, extra: 30 + path.count + 9)
        let packed = pl_deflate_small(
            encoder, input.baseAddress!.assumingMemoryBound(to: UInt8.self), count, data.assumingMemoryBound(to: UInt8.self), count
        )
        if packed > 0, packed < count {
            source.pointee.method = 8
            source.pointee.packed = UInt64(packed)
        } else {
            source.pointee.packed = UInt64(count)
            data.copyMemory(from: input.baseAddress!, byteCount: count)
        }
        out.localHeader(source.pointee, path)
        out.count += Int(source.pointee.packed)
    }

    // MARK: Large files

    private func writeLarge() throws {
        var calls = pl_callbacks()
        calls.next = { context, slot in
            let zip = Unmanaged<ZipWriter>.fromOpaque(context!).takeUnretainedValue()
            var found: Int32 = 0
            return zip.job.run { found = try zip.nextLarge(slot!) } ? found : -1
        }
        calls.done = { context, slot, start, packed, crc in
            let zip = Unmanaged<ZipWriter>.fromOpaque(context!).takeUnretainedValue()
            return zip.job.run { try zip.finishLarge(slot!.pointee, start, packed, crc) } ? 0 : 1
        }
        calls.drop = { _, slot in close(slot!.pointee.fd) }
        calls.progress = { context, bytes in
            let job = Unmanaged<ZipWriter>.fromOpaque(context!).takeUnretainedValue().job
            job.advance(bytes)
            return job.isStopped ? 1 : 0
        }
        cursor = 0
        skipToLarge()
        if cursor == sources.count { return }
        var error: Int32 = 0
        let status = pl_deflate_files(
            &calls, Unmanaged.passUnretained(self).toOpaque(), fd, &position, 
            Int32(Compressor.threads(for: sources.count)), sources.count < 16384 ? 1 : 4, &error
        )
        try job.check()
        switch status {
        case PL_OK: break
        case PL_WRITE: throw error == ENOSPC ? PleatError.diskFull : .system("Writing", error)
        case PL_READ: throw PleatError.system("Reading", error)
        default: throw PleatError.system("Compressing", ENOMEM)
        }
    }

    private func skipToLarge() {
        while cursor < sources.count, sources[cursor].kind != .file || sources[cursor].size <= UInt64(PL_SMALL) { cursor += 1 }
    }

    private func nextLarge(_ slot: UnsafeMutablePointer<pl_source>) throws -> Int32 {
        skipToLarge()
        guard cursor < sources.count else { return 0 }
        let (file, info) = try open(cursor, path)
        guard UInt64(info.st_size) == sources[cursor].size else {
            close(file)
            throw PleatError.changed(sources.path(cursor))
        }
        do {
            try setName(cursor, path)
            let lead = 30 + path.count + (sources[cursor].mayNeedZIP64 ? 29 : 9)
            slot.pointee = pl_source(
                fd: file, size: sources[cursor].size, lead: UInt32(lead), info: UnsafeMutableRawPointer(bitPattern: cursor + 1)
            )
        } catch {
            close(file)
            throw error
        }
        cursor += 1
        return 1
    }

    private func finishLarge(_ slot: pl_source, _ start: UInt64, _ packed: UInt64, _ crc: UInt32) throws {
        let index = Int(bitPattern: slot.info) - 1, source = sources.pointer(index)
        var info = stat()
        let ok = fstat(slot.fd, &info)
        close(slot.fd)
        guard ok == 0, UInt64(info.st_size) == slot.size, info.st_mtimespec.tv_sec == source.pointee.modified else {
            throw PleatError.changed(sources.path(index))
        }
        (source.pointee.method, source.pointee.crc, source.pointee.packed, source.pointee.offset) = (8, crc, packed, start)
        try lock.withLock {
            scratch.count = 0
            try setName(index, scratchPath)
            scratch.localHeader(source.pointee, scratchPath)
            try writeAll(fd, scratch.filled, at: Int64(start))
        }
    }

    // MARK: Folders, empty files, links and metadata

    private func writeRest() throws {
        scratch.count = 0
        for index in 0 ..< sources.count {
            let source = sources.pointer(index)
            guard source.pointee.kind != .file || source.pointee.size == 0 else { continue }
            if scratch.count > scratch.capacity / 2 { try flush() }
            try job.check()
            switch source.pointee.kind {
            case .file, .folder:
                source.pointee.offset = position + UInt64(scratch.count)
                try setName(index, path)
                scratch.localHeader(source.pointee, path)
            case .link:
                try sources.locate(index, path)
                try withUnsafeTemporaryAllocation(byteCount: Int(PATH_MAX), alignment: 1) { target in
                    let count = readlink(path.text, target.baseAddress!.assumingMemoryBound(to: CChar.self), target.count)
                    guard count > 0 else { throw PleatError.cannotOpen(sources.path(index)) }
                    try store(index, UnsafeRawBufferPointer(rebasing: target[..<count]))
                }
            case .metadata:
                let packed = partial + "-metadata"
                defer { unlink(packed) }
                // Metadata that can't be read is left out as an empty file.
                try sources.locate(index, path)
                copyfile(path.text, packed, nil, copyfile_flags_t(COPYFILE_PACK | COPYFILE_XATTR | COPYFILE_NOFOLLOW))
                if let file = try? MappedFile(packed) {
                    try store(index, file.bytes)
                } else {
                    try store(index, UnsafeRawBufferPointer(start: nil, count: 0))
                }
            }
        }
        try flush()
    }

    private func flush() throws {
        try writeAll(fd, scratch.filled, at: Int64(position))
        position += UInt64(scratch.count)
        scratch.count = 0
    }

    private func store(_ index: Int, _ data: UnsafeRawBufferPointer) throws {
        let source = sources.pointer(index)
        guard data.count < UInt32.max else { throw PleatError.system("Compressing", EFBIG) }
        (source.pointee.size, source.pointee.packed) = (UInt64(data.count), UInt64(data.count))
        source.pointee.crc = pl_crc32(0, data.baseAddress, data.count)
        source.pointee.offset = position + UInt64(scratch.count)
        try setName(index, path)
        scratch.localHeader(source.pointee, path)
        try flush()
        try writeAll(fd, data, at: Int64(position))
        position += UInt64(data.count)
    }

    // MARK: Directory

    /// The name to write: composed, as other systems expect, and with a slash after folders.
    private func setName(_ index: Int, _ path: Path) throws {
        path.cut(to: 0)
        try sources.appendPath(index, to: path)
        if !path.isASCII, let composed = take(pl_compose(path.text)) {
            path.cut(to: 0)
            try path.append(composed)
        }
        if sources[index].kind == .folder { try path.append("/") }
    }

    private func writeDirectory() throws {
        let start = position
        for index in 0 ..< sources.count {
            if scratch.count > scratch.capacity / 2 { try flush() }
            try setName(index, path)
            scratch.directoryRecord(sources[index], path)
        }
        let size = position + UInt64(scratch.count) - start, count = UInt64(sources.count)
        if count >= 0xFFFF || start >= zip64 || size >= zip64 {
            scratch.u32(0x0606_4B50)
            scratch.u64(44)
            scratch.u16(3 << 8 | 45)
            scratch.u16(45)
            scratch.u32(0)
            scratch.u32(0)
            scratch.u64(count)
            scratch.u64(count)
            scratch.u64(size)
            scratch.u64(start)
            scratch.u32(0x0706_4B50)
            scratch.u32(0)
            scratch.u64(start + size)
            scratch.u32(1)
        }
        scratch.u32(0x0605_4B50)
        scratch.u16(0)
        scratch.u16(0)
        scratch.u16(UInt16(min(count, 0xFFFF)))
        scratch.u16(UInt16(min(count, 0xFFFF)))
        scratch.u32(UInt32(min(size, zip64)))
        scratch.u32(UInt32(min(start, zip64)))
        scratch.u16(0)
        try flush()
    }
}

private let zip64 = UInt64(UInt32.max)

private extension Source {
    /// Large files get ZIP64 fields up front when the compressed size could need them.
    var mayNeedZIP64: Bool { size > 0xF000_0000 }
}

/// A fixed piece of memory that headers are put together in.
private final class Bytes: @unchecked Sendable {
    private let base: UnsafeMutableRawPointer
    let capacity: Int
    var count = 0

    init(capacity: Int) {
        self.capacity = capacity
        base = .allocate(byteCount: capacity, alignment: 16384)
    }

    deinit { base.deallocate() }

    var filled: UnsafeRawBufferPointer { UnsafeRawBufferPointer(start: base, count: count) }

    /// Makes sure `size` more bytes fit and returns the place `extra` bytes from here.
    func reserve(_ size: Int, extra: Int) throws -> UnsafeMutableRawPointer {
        guard count + size <= capacity else { throw PleatError.system("Compressing", ENOBUFS) }
        return base + count + extra
    }

    func u16(_ value: UInt16) { append(value) }
    func u32(_ value: UInt32) { append(value) }
    func u64(_ value: UInt64) { append(value) }

    private func append(_ value: some FixedWidthInteger & BitwiseCopyable) {
        base.storeBytes(of: value.littleEndian, toByteOffset: count, as: type(of: value))
        count += MemoryLayout.size(ofValue: value)
    }

    private func append(_ path: Path) {
        memcpy(base + count, path.text, path.count)
        count += path.count
    }

    private func time(_ seconds: Int) {
        u16(0x5455)
        u16(5)
        base.storeBytes(of: 1, toByteOffset: count, as: UInt8.self)
        count += 1
        u32(UInt32(bitPattern: Int32(clamping: seconds)))
    }

    func localHeader(_ source: Source, _ name: Path) {
        let wide = source.mayNeedZIP64
        u32(0x0403_4B50)
        u16(wide ? 45 : 20)
        u16(0x800)
        u16(UInt16(source.method))
        u32(pl_to_dos(Int64(source.modified)))
        u32(source.crc)
        u32(wide ? .max : UInt32(source.packed))
        u32(wide ? .max : UInt32(source.size))
        u16(UInt16(name.count))
        u16(wide ? 29 : 9)
        append(name)
        time(source.modified)
        if wide {
            u16(1)
            u16(16)
            u64(source.size)
            u64(source.packed)
        }
    }

    func directoryRecord(_ source: Source, _ name: Path) {
        let values = (source.size, source.packed, source.offset)
        let wide = (values.0 >= zip64 ? 1 : 0) + (values.1 >= zip64 ? 1 : 0) + (values.2 >= zip64 ? 1 : 0)
        u32(0x0201_4B50)
        u16(3 << 8 | 45)
        u16(wide == 0 ? 20 : 45)
        u16(0x800)
        u16(UInt16(source.method))
        u32(pl_to_dos(Int64(source.modified)))
        u32(source.crc)
        u32(UInt32(min(source.packed, zip64)))
        u32(UInt32(min(source.size, zip64)))
        u16(UInt16(name.count))
        u16(UInt16(9 + (wide == 0 ? 0 : 4 + 8 * wide)))
        u16(0)
        u16(0)
        u16(0)
        u32(UInt32(source.mode) << 16 | (source.kind == .folder ? 0x10 : 0))
        u32(UInt32(min(source.offset, zip64)))
        append(name)
        time(source.modified)
        if wide > 0 {
            u16(1)
            u16(UInt16(8 * wide))
            if values.0 >= zip64 { u64(values.0) }
            if values.1 >= zip64 { u64(values.1) }
            if values.2 >= zip64 { u64(values.2) }
        }
    }
}
