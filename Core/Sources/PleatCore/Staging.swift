import Darwin
import Foundation

/// The hidden folder an archive is unpacked into. It sits next to the final place, so
/// finishing is one rename and a cancelled or failed job leaves nothing behind.
///
/// Every path is opened relative to the folder with O_NOFOLLOW_ANY and links are created
/// last, so an archive cannot write through a link it brought along.
final class Staging: @unchecked Sendable {
    let url: URL
    let fd: Int32
    private let quarantine: [UInt8]?
    private let lock = NSLock()
    private var links: [(path: String, target: String, hard: Bool)] = []
    private var folders: [(path: String, mode: mode_t, modified: timespec?)] = []
    private var made: Set<String> = []
    private var sidecars: [(path: String, data: Data)] = []

    init(in folder: URL, quarantineOf archive: URL) throws {
        var template = Array((folder.path + "/.pleat-XXXXXX").utf8CString)
        guard mkdtemp(&template) != nil else { throw PleatError.errno("Writing to \(folder.lastPathComponent)") }
        url = URL(fileURLWithPath: String(decoding: template.dropLast().map(UInt8.init(bitPattern:)), as: UTF8.self))
        fd = open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw PleatError.errno("Writing to \(folder.lastPathComponent)") }
        fchmod(fd, 0o755)

        // Gatekeeper must see downloaded files as downloaded after they are unpacked.
        let length = getxattr(archive.path, "com.apple.quarantine", nil, 0, 0, 0)
        if length > 0 {
            var value = [UInt8](repeating: 0, count: length)
            quarantine = getxattr(archive.path, "com.apple.quarantine", &value, length, 0, 0) == length ? value : nil
        } else {
            quarantine = nil
        }
    }

    deinit { close(fd) }

    /// Removes everything, including what sits in folders the archive marked read-only.
    /// Not left to deinit: a worker thread that is just ending may hold the last reference.
    func discard() {
        guard let root = strdup(url.path) else { return }
        defer { free(root) }
        var roots: [UnsafeMutablePointer<CChar>?] = [root, nil]
        guard let walk = fts_open(&roots, FTS_PHYSICAL | FTS_NOCHDIR | FTS_NOSTAT, nil) else { return }
        defer { fts_close(walk) }
        while let item = fts_read(walk) {
            switch Int32(item.pointee.fts_info) {
            case FTS_D: chmod(item.pointee.fts_path, 0o700)
            case FTS_DP: rmdir(item.pointee.fts_path)
            default: unlink(item.pointee.fts_path)
            }
        }
    }

    /// A relative path without empty, "." or ".." parts. Throws on "..".
    static func clean(_ path: String) throws -> String {
        let utf8 = path.utf8
        var simple = !utf8.isEmpty, previous = UInt8(ascii: "/")
        for byte in utf8 {
            if byte == 0 { throw PleatError.unsafePath(path) }
            if previous == UInt8(ascii: "/"), byte == UInt8(ascii: "/") || byte == UInt8(ascii: ".") { simple = false }
            previous = byte
        }
        if simple, previous != UInt8(ascii: "/") { return path }
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).filter { $0 != "." }
        if parts.contains("..") { throw PleatError.unsafePath(path) }
        return parts.joined(separator: "/")
    }

    static func parent(_ path: String) -> String? {
        path.utf8.lastIndex(of: UInt8(ascii: "/")).map { String(path[..<$0]) }
    }

    // MARK: Folders

    func makeFolder(_ path: String) throws {
        if path.isEmpty || lock.withLock({ made.contains(path) }) { return }
        if let parent = Self.parent(path) { try makeFolder(parent) }
        if mkdirat(fd, path, 0o755) != 0, errno != EEXIST { throw PleatError.errno("Creating \(path)") }
        lock.withLock { _ = made.insert(path) }
    }

    func setFolder(_ path: String, mode: mode_t, modified: timespec?) {
        lock.withLock { folders.append((path, mode, modified)) }
    }

    // MARK: Files

    /// Creates a file. A name that is already taken (two names that differ only by case,
    /// say) gets a number, because replacing the first file would lose data.
    func create(_ path: String, mode: mode_t) throws -> Int32 {
        let permissions = mode == 0 ? 0o644 : (mode & 0o777) | 0o600
        let flags = O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW_ANY
        var name = path, attempt = 2
        while true {
            let file = openat(fd, name, flags, permissions)
            if file >= 0 { return file }
            switch errno {
            case EINTR: continue
            case ENOENT:
                guard let parent = Self.parent(path) else { throw PleatError.errno("Creating \(path)") }
                try makeFolder(parent)
            case EEXIST where attempt < 1000:
                name = Self.numbered(path, attempt)
                attempt += 1
            default: throw PleatError.errno("Creating \(path)")
            }
        }
    }

    static func numbered(_ path: String, _ number: Int, folder: Bool = false) -> String {
        if folder { return "\(path) \(number)" }
        let slash = path.lastIndex(of: "/").map { path.index(after: $0) } ?? path.startIndex
        let name = path[slash...]
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return "\(path) \(number)" }
        return "\(path[..<dot]) \(number)\(path[dot...])"
    }

    func finish(_ file: Int32, mode: mode_t, modified: timespec?) throws {
        if let quarantine { fsetxattr(file, "com.apple.quarantine", quarantine, quarantine.count, 0, 0) }
        if mode != 0, mode & 0o600 != 0o600 { fchmod(file, mode & 0o777) }
        if var modified {
            var list = attrlist()
            list.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
            list.commonattr = attrgroup_t(bitPattern: Int32(ATTR_CMN_MODTIME))
            fsetattrlist(file, &list, &modified, MemoryLayout<timespec>.size, 0)
        }
        guard close(file) == 0 else { throw PleatError.errno("Writing") }
    }

    func write(_ path: String, _ data: UnsafeRawBufferPointer, mode: mode_t, modified: timespec?) throws {
        let file = try create(path, mode: mode)
        do {
            try writeAll(file, data, at: 0)
        } catch {
            close(file)
            throw error
        }
        try finish(file, mode: mode, modified: modified)
    }

    func link(_ path: String, to target: String, hard: Bool = false) {
        lock.withLock { links.append((path, target, hard)) }
    }

    /// Mac metadata (Finder tags, resource forks) that travels as a separate AppleDouble file.
    func sidecar(for path: String, _ data: Data) {
        lock.withLock { sidecars.append((path, data)) }
    }

    // MARK: Finishing

    private func seal() throws {
        for item in sidecars { try apply(item.data, to: item.path) }
        for item in links where item.hard {
            let target = try Self.clean(item.target)
            if let parent = Self.parent(item.path) { try makeFolder(parent) }
            if linkat(fd, target, fd, item.path, 0) != 0 { throw PleatError.errno("Linking \(item.path)") }
        }
        for item in links where !item.hard {
            if let parent = Self.parent(item.path) { try makeFolder(parent) }
        }
        for item in links where !item.hard {
            if symlinkat(item.target, fd, item.path) != 0, errno != EEXIST {
                throw PleatError.errno("Linking \(item.path)")
            }
        }
        // Children first, so a read-only folder is locked after its contents are done.
        for item in folders.sorted(by: { $0.path > $1.path }) where !item.path.isEmpty {
            let folder = openat(fd, item.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
            guard folder >= 0 else { continue }
            // Whatever the archive says, its owner can open and look into the folder.
            try finish(folder, mode: item.mode == 0 ? 0 : item.mode | 0o500, modified: item.modified)
        }
    }

    private func apply(_ data: Data, to path: String) throws {
        let source = url.appendingPathComponent(".pleat-sidecar").path
        let target = url.appendingPathComponent(path).path
        defer { unlink(source) }
        guard FileManager.default.createFile(atPath: source, contents: data), access(target, F_OK) == 0 else { return }
        var before = stat()
        lstat(target, &before)
        // Metadata that can't be read is dropped. The file itself is intact.
        copyfile(source, target, nil, copyfile_flags_t(COPYFILE_UNPACK | COPYFILE_METADATA | COPYFILE_NOFOLLOW))
        chmod(target, before.st_mode & 0o777)
        var times = [before.st_atimespec, before.st_mtimespec]
        utimensat(AT_FDCWD, target, &times, AT_SYMLINK_NOFOLLOW)
        if let quarantine {
            setxattr(target, "com.apple.quarantine", quarantine, quarantine.count, 0, XATTR_NOFOLLOW)
        }
    }

    /// Moves the result into `folder` and returns where it landed: the archive's only
    /// top-level item under its own name, or everything in a folder named `name`.
    func publish(in folder: URL, named name: String) throws -> URL {
        try seal()
        let items = try FileManager.default.contentsOfDirectory(atPath: url.path)
        if items.count == 1 {
            let result = try Self.move(url.appendingPathComponent(items[0]), to: folder, named: items[0])
            rmdir(url.path)
            return result
        }
        return try Self.move(url, to: folder, named: name)
    }

    static func move(_ source: URL, to folder: URL, named name: String) throws -> URL {
        var info = stat()
        // "Tool.app 2" would no longer open, so apps are numbered like files.
        let isFolder = lstat(source.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR && !name.hasSuffix(".app")
        for attempt in 1 ..< 10000 {
            let target = folder.appendingPathComponent(
                attempt == 1 ? name : numbered(name, attempt, folder: isFolder))
            if renamex_np(source.path, target.path, UInt32(RENAME_EXCL)) == 0 { return target }
            guard errno == EEXIST || errno == ENOTEMPTY else {
                // Volumes without exclusive rename: check, then rename.
                if errno == ENOTSUP {
                    if access(target.path, F_OK) == 0 { continue }
                    if rename(source.path, target.path) == 0 { return target }
                }
                throw PleatError.errno("Moving \(name)")
            }
        }
        throw PleatError.system("Moving \(name)", EEXIST)
    }
}
