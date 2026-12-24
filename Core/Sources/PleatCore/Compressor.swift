import CPleat
import Darwin

public enum Compressor {
    /// Creates `folder/name.zip` from `items` and returns its path. Names are numbered,
    /// never replaced.
    public static func compress(_ items: [String], to folder: String? = nil, job: Job = Job()) throws -> String {
        let items = items.map(absolute)
        guard let first = items.first else { throw PleatError.nothingToCompress }
        let folder = folder ?? parent(first).flatMap { $0.isEmpty ? nil : $0 } ?? "/"
        let name = items.count == 1 ? lastComponent(first) + ".zip" : "Archive.zip"
        // One piece of memory for everything needed until the end, since each kind of size
        // takes a page or more of its own from malloc.
        let room = Bytes(capacity: 48 << 10), paths = 2 * Path.capacity
        let path = Path(in: room.base), other = Path(in: room.base + Path.capacity)
        let scratch = Bytes(in: room.base + paths, capacity: room.capacity - paths)
        let sources = try Sources(items, path, UnsafeMutableRawBufferPointer(start: scratch.base, count: scratch.capacity))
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
        try ZipWriter(fd: fd, partial, sources, job, path, other, scratch).run()
        withExtendedLifetime(room) {}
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
    var hasMetadata = false
    private var rawKind: Kind.RawValue

    var kind: Kind { Kind(rawValue: rawKind)! }

    init(kind: Kind, name: Int, nameCount: Int, parent: UInt32, size: UInt64 = 0, mode: mode_t, modified: Int) {
        (self.name, self.nameCount, self.parent) = (name, UInt16(nameCount), parent)
        (self.size, self.mode, self.modified, rawKind) = (size, mode, modified, kind.rawValue)
    }
}

/// Everything to compress, in the order of the archive's directory: what is in a folder sorted
/// by name, then the same for each folder in it, and Mac metadata last.
private final class Sources: @unchecked Sendable {
    private let list = Pile<Source>(), names = Pile<CChar>()
    /// The folders the items to compress are in, without a slash at the end.
    private let places: [String]
    private(set) var bytes: UInt64 = 0

    var count: Int { list.count }
    subscript(_ index: Int) -> Source { list[index] }

    func pointer(_ index: Int) -> UnsafeMutablePointer<Source> { list.pointer(index) }

    /// Needs `room` only while it looks through folders.
    init(_ items: [String], _ path: Path, _ room: UnsafeMutableRawBufferPointer) throws {
        places = items.map { parent($0) ?? "" }
        for (index, item) in items.enumerated() {
            let name = lastComponent(item)
            guard !name.isEmpty else { throw PleatError.cannotOpen("/") }
            var info = stat()
            guard lstat(item, &info) == 0 else { throw PleatError.cannotOpen(name) }
            let start = try names.append(Array(name.utf8CString))
            try add(start, name.utf8.count, in: .max - UInt32(index), info.st_mode, UInt64(info.st_size), info.st_mtimespec.tv_sec)
        }
        for index in 0 ..< count where list[index].kind == .folder {
            try locate(index, path)
            var info = stat()
            guard lstat(path.text, &info) == 0 else { throw PleatError.cannotOpen(lastComponent(path.string)) }
            try addContents(of: index, at: path, info.st_dev, room)
        }
        try addMetadata(path)
    }

    private func add(_ name: Int, _ nameCount: Int, in parent: UInt32, _ mode: mode_t, _ size: UInt64, _ modified: Int) throws {
        let kind: Source.Kind
        switch mode & S_IFMT {
        case S_IFREG: kind = .file
        case S_IFDIR: kind = .folder
        case S_IFLNK: kind = .link
        default: return // Sockets and pipes hold no data.
        }
        guard count < Int(Source.top) else { throw PleatError.system("Compressing", ENOMEM) }
        try list.append(Source(
            kind: kind, name: name, nameCount: nameCount, parent: parent, size: kind == .file ? size : 0, mode: mode, modified: modified
        ))
        if kind == .file { bytes += size }
    }

    /// Adds what is in the folder at `path`, and in the folders in it. Asks for a folder's
    /// files all at once, which takes a third of the time of going through them.
    private func addContents(of folder: Int, at path: Path, _ device: dev_t, _ room: UnsafeMutableRawBufferPointer) throws {
        let first = count
        do {
            let fd = Darwin.open(path.text, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            guard fd >= 0 else { throw PleatError.cannotOpen(lastComponent(path.string)) }
            defer { close(fd) }
            var wanted = attrlist()
            wanted.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
            wanted.commonattr = attrgroup_t(ATTR_CMN_NAME) | attrgroup_t(ATTR_CMN_OBJTYPE) | attrgroup_t(ATTR_CMN_MODTIME)
                | attrgroup_t(ATTR_CMN_ACCESSMASK) | attrgroup_t(ATTR_CMN_ERROR) | attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
            wanted.fileattr = attrgroup_t(ATTR_FILE_DATALENGTH)
            while true {
                let found = getattrlistbulk(fd, &wanted, room.baseAddress!, room.count, 0)
                if found == 0 { break }
                guard found > 0 else { throw PleatError.cannotOpen(lastComponent(path.string)) }
                var record = UnsafeRawPointer(room.baseAddress!)
                for _ in 0 ..< found {
                    try addRecord(record, in: UInt32(folder))
                    record += Int(record.loadUnaligned(as: UInt32.self))
                }
            }
        }
        let last = count
        if first == last { return }
        qsort_r(list.pointer(first), last - first, MemoryLayout<Source>.stride, names.pointer(0)) { names, a, b in
            let names = names!.assumingMemoryBound(to: CChar.self)
            return strcmp(names + a!.load(as: Source.self).name, names + b!.load(as: Source.self).name)
        }
        let place = path.count
        for index in first ..< last where list[index].kind == .folder {
            try path.append("/")
            try path.append(names.pointer(list[index].name))
            // Other disks stay out.
            var info = stat()
            guard lstat(path.text, &info) == 0 else { throw PleatError.cannotOpen(lastComponent(path.string)) }
            if info.st_dev == device { try addContents(of: index, at: path, device, room) }
            path.cut(to: place)
        }
    }

    /// Adds a file from what getattrlistbulk says about it: the length of all that, which
    /// attributes there are, and those in the order of their numbers.
    private func addRecord(_ record: UnsafeRawPointer, in folder: UInt32) throws {
        var at = record + 4
        func next<T: BitwiseCopyable>(_ type: T.Type) -> T {
            defer { at += MemoryLayout<T>.size }
            return at.loadUnaligned(as: type)
        }
        let given = next(attribute_set_t.self)
        let failed = given.commonattr & attrgroup_t(ATTR_CMN_ERROR) != 0 && next(UInt32.self) != 0
        let start = at, reference = next(attrreference_t.self)
        let name = UnsafeBufferPointer(
            start: (start + Int(reference.attr_dataoffset)).assumingMemoryBound(to: CChar.self), count: Int(reference.attr_length)
        )
        guard !failed else { throw PleatError.cannotOpen(String(cString: name.baseAddress!)) }
        if strcmp(name.baseAddress!, ".DS_Store") == 0 { return }
        let type = next(UInt32.self), modified = next(timespec.self), access = next(UInt32.self)
        let size = given.fileattr & attrgroup_t(ATTR_FILE_DATALENGTH) == 0 ? 0 : next(UInt64.self)
        let kind = switch type {
        case VREG.rawValue: S_IFREG
        case VDIR.rawValue: S_IFDIR
        case VLNK.rawValue: S_IFLNK
        default: S_IFIFO
        }
        try add(names.append(name), name.count - 1, in: folder, kind | mode_t(access & 0o7777), size, modified.tv_sec)
    }

    /// Adds a record for the metadata of each file and folder that has some.
    private func addMetadata(_ path: Path) throws {
        let share = 256, items = count, job = Job(), lock = Lock()
        nonisolated(unsafe) var next = 0
        nonisolated(unsafe) let own = path
        onThreads(min(CPU.count, 1 + items / 2048)) { [self] number in
            job.run {
                let path = number == 0 ? own : Path()
                while true {
                    let start = lock.withLock {
                        next += share
                        return next - share
                    }
                    if start >= items { return }
                    for index in start ..< min(start + share, items) where list[index].kind != .link {
                        try locate(index, path)
                        list.pointer(index).pointee.hasMetadata = Self.hasMetadata(path)
                    }
                }
            }
        }
        try job.check()
        for index in 0 ..< items where list[index].hasMetadata {
            let owner = list[index]
            try list.append(Source(
                kind: .metadata, name: owner.name, nameCount: Int(owner.nameCount), parent: UInt32(index),
                mode: S_IFREG | 0o644, modified: owner.modified
            ))
        }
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
    private static func hasMetadata(_ path: Path) -> Bool {
        let names = path.spare, length = listxattr(path.text, names.baseAddress, names.count, XATTR_NOFOLLOW)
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

/// Writes a ZIP. Small files are compressed one per thread, larger ones one after another
/// on all threads, and the rest needs no compression. Everything gets its place in a
/// fixed order, so the same input always gives the same archive.
private final class ZipWriter: @unchecked Sendable {
    private let fd: Int32, partial: String, sources: Sources, job: Job
    private let lock = Lock()
    private var position: UInt64 = 0
    /// Where `next` and the callbacks of the large files are.
    private var cursor = 0
    private let path: Path
    /// For headers. While large files are compressed, only inside `lock`.
    private let scratch: Bytes, scratchPath: Path

    init(fd: Int32, _ partial: String, _ sources: Sources, _ job: Job, _ path: Path, _ scratchPath: Path, _ scratch: Bytes) {
        (self.fd, self.partial, self.sources, self.job) = (fd, partial, sources, job)
        (self.path, self.scratchPath, self.scratch) = (path, scratchPath, scratch)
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

    /// A few neighbors, compressed by one thread. They get their place in the archive when all
    /// before them have one, and until then the thread goes on with the next.
    private final class Batch: @unchecked Sendable {
        enum State { case free, busy, done }

        var state = State.free, range = 0 ..< 0, start: UInt64 = 0
        let out = Bytes(capacity: 128 << 10)
    }

    private func writeSmall() throws {
        var files = 0
        for index in 0 ..< sources.count where Self.isSmall(sources[index]) { files += 1 }
        if files == 0 { return }
        let threads = min(CPU.count, 4 + files / 512)
        let batches = (0 ..< threads + threads / 2).map { _ in Batch() }
        nonisolated(unsafe) var claimed = 0, turn = 0, next = 0
        onThreads(threads) { [self] _ in
            defer { lock.withLock { lock.wakeAll() } }
            guard let encoder = pl_small_new() else { return job.fail(.system("Compressing", ENOMEM)) }
            defer { pl_small_free(encoder) }
            let path = Path()
            let input = UnsafeMutableRawBufferPointer.allocate(byteCount: Int(PL_SMALL), alignment: 16384)
            defer { input.deallocate() }
            while !job.isStopped {
                let batch = lock.withLock { () -> Batch? in
                    while next < sources.count, batches[claimed % batches.count].state != .free, !job.isStopped { lock.wait() }
                    if next == sources.count || job.isStopped { return nil }
                    let batch = batches[claimed % batches.count], start = next
                    var files = 0, bytes: UInt64 = 0
                    while next < sources.count, files < 32, bytes < 32 << 10 {
                        if Self.isSmall(sources[next]) {
                            files += 1
                            bytes += sources[next].size
                        }
                        next += 1
                    }
                    claimed += 1
                    (batch.state, batch.range, batch.out.count) = (.busy, start ..< next, 0)
                    return batch
                }
                guard let batch else { return }
                let ok = job.run {
                    for index in batch.range where Self.isSmall(sources[index]) {
                        try compressSmall(index, path, input, encoder, batch.out)
                    }
                }
                guard ok else { return }
                // Places its own batch and those that waited for it, or leaves that to another thread.
                let ready = lock.withLock {
                    batch.state = .done
                    let first = turn
                    while turn < claimed, turn - first < batches.count, batches[turn % batches.count].state == .done {
                        let placed = batches[turn % batches.count]
                        placed.state = .busy
                        placed.start = position
                        position += UInt64(placed.out.count)
                        turn += 1
                    }
                    return first ..< turn
                }
                for number in ready {
                    let batch = batches[number % batches.count]
                    var bytes: UInt64 = 0
                    for index in batch.range where Self.isSmall(sources[index]) {
                        sources.pointer(index).pointee.offset += batch.start
                        bytes += sources[index].size
                    }
                    job.run { try writeAll(fd, batch.out.filled, at: Int64(batch.start)) }
                    job.advance(bytes)
                    lock.withLock {
                        batch.state = .free
                        lock.wakeAll()
                    }
                }
            }
        }
        try job.check()
    }

    private func compressSmall(
        _ index: Int, _ path: Path, _ input: UnsafeMutableRawBufferPointer, _ encoder: OpaquePointer, _ out: Bytes
    ) throws {
        let (file, info) = try open(index, path)
        defer { close(file) }
        let source = sources.pointer(index)
        guard UInt64(info.st_size) == source.pointee.size else { throw PleatError.changed(sources.path(index)) }
        var count = 0
        while count < source.pointee.size {
            let n = read(file, input.baseAddress! + count, Int(source.pointee.size) - count)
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
            Int32(min(UInt64(CPU.count), 1 + sources.bytes >> 16)), sources.count >= 16384, &error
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
    let base: UnsafeMutableRawPointer
    let capacity: Int
    var count = 0
    private let owned: Bool

    init(in memory: UnsafeMutableRawPointer, capacity: Int) { (base, self.capacity, owned) = (memory, capacity, false) }

    init(capacity: Int) {
        (self.capacity, owned) = (capacity, true)
        base = .allocate(byteCount: capacity, alignment: 16384)
    }

    deinit { if owned { base.deallocate() } }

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
