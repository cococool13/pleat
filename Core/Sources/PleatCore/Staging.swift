import CPleat
import Darwin

/// The hidden folder an archive is unpacked into. It sits next to the final place, so
/// finishing is one rename and a cancelled or failed job leaves nothing behind.
///
/// Every path is opened relative to the folder with O_NOFOLLOW_ANY and links are created
/// last, so an archive cannot write through a link it brought along.
final class Staging: @unchecked Sendable {
    let path: String
    let fd: Int32
    private let quarantine: [UInt8]?

    init(in folder: String, quarantineOf archive: String) throws {
        let template = strdup(folder + "/.pleat-XXXXXX")!
        defer { free(template) }
        guard mkdtemp(template) != nil else { throw PleatError.errno("Writing to \(lastComponent(folder))") }
        path = String(cString: template)
        fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw PleatError.errno("Writing to \(lastComponent(folder))") }
        fchmod(fd, 0o755)

        // Gatekeeper must see downloaded files as downloaded after they are unpacked.
        let length = getxattr(archive, "com.apple.quarantine", nil, 0, 0, 0)
        if length > 0 {
            var value = [UInt8](repeating: 0, count: length)
            quarantine = getxattr(archive, "com.apple.quarantine", &value, length, 0, 0) == length ? value : nil
        } else {
            quarantine = nil
        }
    }

    deinit { close(fd) }

    /// Removes everything, including what sits in folders the archive marked read-only.
    /// Not left to deinit: a worker thread that is just ending may hold the last reference.
    func discard() {
        guard let root = strdup(path) else { return }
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

    func checkSpace(_ needed: UInt64) throws {
        var info = statfs()
        guard fstatfs(fd, &info) == 0, needed > UInt64(info.f_bavail) * UInt64(info.f_bsize) else { return }
        // Space macOS can free on demand does not show up there, so ask again.
        if needed > pl_free_space(path) { throw PleatError.diskFull }
    }

    // MARK: Files

    /// Creates a file and the folders it sits in. A name that is already taken (two names
    /// that differ only by case, say) gets a number, because replacing the first file would
    /// lose data.
    func create(_ path: UnsafePointer<CChar>, mode: mode_t) throws -> Int32 {
        let permissions = mode == 0 ? 0o644 : (mode & 0o777) | 0o600
        let flags = O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC | O_NOFOLLOW_ANY
        var attempt = 1, madeFolder = false
        while true {
            let file = attempt == 1 ? openat(fd, path, flags, permissions)
                : openat(fd, Self.numbered(String(cString: path), attempt), flags, permissions)
            if file >= 0 { return file }
            switch errno {
            case EINTR: continue
            case ENOENT where !madeFolder:
                madeFolder = true
                try makeParent(of: path)
            case EEXIST where attempt < 1000: attempt += 1
            default: throw PleatError.errno("Creating \(String(cString: path))")
            }
        }
    }

    static func numbered(_ path: String, _ number: Int, folder: Bool = false) -> String {
        if folder { return "\(path) \(number)" }
        let name = lastComponent(path), (stem, ending) = splitExtension(name)
        return "\(path.dropLast(name.count))\(stem) \(number)\(ending)"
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

    /// Creates a file, lets `fill` write it and finishes it.
    func write(_ path: UnsafePointer<CChar>, mode: mode_t, modified: timespec?, _ fill: (Int32) throws -> Void) throws {
        let file = try create(path, mode: mode)
        do {
            try fill(file)
        } catch {
            close(file)
            throw error
        }
        try finish(file, mode: mode, modified: modified)
    }

    // MARK: Folders, metadata and links, in the order they have to happen

    func makeFolder(_ path: UnsafePointer<CChar>) throws {
        if path[0] == 0 || mkdirat(fd, path, 0o755) == 0 || errno == EEXIST { return }
        guard errno == ENOENT, strchr(path, 0x2F) != nil else { throw PleatError.errno("Creating \(String(cString: path))") }
        try makeParent(of: path)
        if mkdirat(fd, path, 0o755) != 0, errno != EEXIST { throw PleatError.errno("Creating \(String(cString: path))") }
    }

    func makeParent(of path: UnsafePointer<CChar>) throws {
        guard let slash = strrchr(path, 0x2F) else { return }
        let count = path.distance(to: slash)
        try withUnsafeTemporaryAllocation(of: CChar.self, capacity: count + 1) { above in
            memcpy(above.baseAddress!, path, count)
            above[count] = 0
            try makeFolder(above.baseAddress!)
        }
    }

    func exists(_ path: UnsafePointer<CChar>) -> Bool {
        var info = stat()
        return fstatat(fd, path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0
    }

    /// Whether an item has exactly this name. macOS also finds names that differ by case.
    func hasExactly(_ path: UnsafePointer<CChar>) -> Bool {
        var list = attrlist()
        list.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        list.commonattr = attrgroup_t(bitPattern: ATTR_CMN_FULLPATH)
        return withUnsafeTemporaryAllocation(byteCount: 2 * Int(PATH_MAX), alignment: 8) { buffer in
            guard getattrlistat(fd, path, &list, buffer.baseAddress!, buffer.count, UInt(FSOPT_NOFOLLOW)) == 0 else { return false }
            let start = 4 + Int(buffer.loadUnaligned(fromByteOffset: 4, as: Int32.self))
            let full = buffer.baseAddress!.advanced(by: start).assumingMemoryBound(to: CChar.self)
            let extra = strlen(full) - strlen(path)
            return extra > 0 && full[extra - 1] == CChar(UInt8(ascii: "/")) && strcmp(full + extra, path) == 0
        }
    }

    /// Mac metadata (Finder tags, resource forks) that travels as a separate AppleDouble
    /// file. `fill` writes that file, which is gone afterwards.
    func addMetadata(to item: String, _ fill: (Int32) throws -> Void) throws {
        let source = path + "-metadata", target = path + "/" + item
        let file = open(source, O_CREAT | O_TRUNC | O_WRONLY | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw PleatError.errno("Writing") }
        defer { unlink(source) }
        do {
            defer { close(file) }
            try fill(file)
        }
        var before = stat()
        guard lstat(target, &before) == 0 else { return }
        // Metadata that can't be read is dropped. The file itself is intact.
        copyfile(source, target, nil, copyfile_flags_t(COPYFILE_UNPACK | COPYFILE_METADATA | COPYFILE_NOFOLLOW))
        chmod(target, before.st_mode & 0o777)
        var times = [before.st_atimespec, before.st_mtimespec]
        utimensat(AT_FDCWD, target, &times, AT_SYMLINK_NOFOLLOW)
        if let quarantine {
            setxattr(target, "com.apple.quarantine", quarantine, quarantine.count, 0, XATTR_NOFOLLOW)
        }
    }

    /// Command line tools put a link's metadata next to it, as "._link". That got unpacked
    /// as a file while the link was not there. A link needs none.
    func dropMetadata(of link: String) {
        let name = lastComponent(link), path = "\(link.dropLast(name.count))._\(name)"
        let file = openat(fd, path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard file >= 0 else { return }
        defer { close(file) }
        var magic: UInt32 = 0
        if read(file, &magic, 4) == 4, magic.bigEndian == 0x0005_1607 { unlinkat(fd, path, 0) }
    }

    func hardLink(_ path: String, to target: String) throws {
        try makeParent(of: path)
        let source = Path()
        try Array(target.utf8).withUnsafeBytes { try source.set($0) }
        if linkat(fd, source.text, fd, path, 0) != 0 { throw PleatError.errno("Linking \(path)") }
    }

    /// Only after every folder is there, including the ones links sit in.
    func link(_ path: String, to target: String) throws {
        if symlinkat(target, fd, path) != 0, errno != EEXIST { throw PleatError.errno("Linking \(path)") }
    }

    /// Last of all, because adding something to a folder changes its date.
    func finishFolder(_ path: UnsafePointer<CChar>, mode: mode_t, modified: timespec?) throws {
        let folder = openat(fd, path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard folder >= 0 else { return }
        // Whatever the archive says, its owner can open and look into the folder.
        try finish(folder, mode: mode == 0 ? 0 : mode | 0o500, modified: modified)
    }

    // MARK: Publishing

    /// Moves the result into `folder` and returns where it landed: the archive's only
    /// top-level item under its own name, or everything in a folder named `name`.
    func publish(in folder: String, named name: String) throws -> String {
        guard let list = opendir(path) else { throw PleatError.errno("Reading \(name)") }
        var only: String?, count = 0
        while count < 2, let item = readdir(list) {
            let name = nameOf(item)
            if strcmp(name, ".") == 0 || strcmp(name, "..") == 0 { continue }
            only = String(cString: name)
            count += 1
        }
        closedir(list)
        guard count == 1, let only else { return try Self.move(path, to: folder, named: name) }
        let result = try Self.move(path + "/" + only, to: folder, named: only)
        rmdir(path)
        return result
    }

    static func move(_ source: String, to folder: String, named name: String) throws -> String {
        var info = stat()
        // "Tool.app 2" would no longer open, so apps are numbered like files.
        let isDirectory = lstat(source, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
        let isFolder = isDirectory && !name.hasSuffix(".app")
        // macOS only moves a folder its owner can write to, so a read-only one is locked again after.
        let isLocked = isDirectory && info.st_mode & S_IWUSR == 0
        if isLocked { chmod(source, info.st_mode & 0o7777 | S_IWUSR) }
        for attempt in 1 ..< 10000 {
            let target = folder + "/" + (attempt == 1 ? name : numbered(name, attempt, folder: isFolder))
            var moved = renamex_np(source, target, UInt32(RENAME_EXCL)) == 0
            // Volumes without exclusive rename: check, then rename.
            if !moved, errno == ENOTSUP {
                if access(target, F_OK) == 0 { continue }
                moved = rename(source, target) == 0
            }
            if moved {
                if isLocked { chmod(target, info.st_mode & 0o7777) }
                return target
            }
            guard errno == EEXIST || errno == ENOTEMPTY else { throw PleatError.errno("Moving \(name)") }
        }
        throw PleatError.system("Moving \(name)", EEXIST)
    }
}

func nameOf(_ item: UnsafePointer<dirent>) -> UnsafePointer<CChar> {
    // d_name is a C array, which Swift imports as a tuple.
    UnsafeRawPointer(item).advanced(by: MemoryLayout<dirent>.offset(of: \.d_name)!).assumingMemoryBound(to: CChar.self)
}
