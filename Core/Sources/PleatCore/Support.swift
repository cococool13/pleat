import CPleat
import Darwin

// The engine stays clear of Foundation, which costs half a megabyte of memory to load. It
// also allocates nothing for each file: freed memory is not reused right away, so ten
// thousand short-lived strings take as much as long-lived ones.

public enum PleatError: Error, Equatable {
    case cannotOpen(String)
    case notAnArchive
    case unsupported(String)
    case damaged(String)
    case unsafePath(String)
    case needsPassword
    case wrongPassword
    case lockedFormat
    case diskFull
    case system(String, Int32)
    case nothingToCompress
    case changed(String)
    case cancelled

    static func errno(_ what: String) -> PleatError {
        let code = Darwin.errno
        return code == ENOSPC ? .diskFull : .system(what, code)
    }

    public var message: String {
        switch self {
        case let .cannotOpen(name): "“\(name)” can’t be opened."
        case .notAnArchive: "This isn’t an archive Pleat can read."
        case let .unsupported(detail): "This archive uses a feature Pleat can’t read (\(detail))."
        case let .damaged(name): name.isEmpty ? "The archive is damaged." : "The archive is damaged at “\(name)”."
        case let .unsafePath(path): "The archive tries to write outside its folder (“\(path)”)."
        case .needsPassword: "This archive needs a password."
        case .lockedFormat: "Pleat can only open passwords on ZIP archives."
        case .wrongPassword: "That password doesn’t open this archive."
        case .diskFull: "There isn’t enough free space on the disk."
        case let .system(what, code): "\(what): \(String(cString: strerror(code)))."
        case .nothingToCompress: "There’s nothing to compress."
        case let .changed(name): "“\(name)” changed while it was being compressed."
        case .cancelled: "Cancelled."
        }
    }
}

/// A mutex, and a way to wait for what it protects to change.
final class Lock: @unchecked Sendable {
    private let mutex = UnsafeMutablePointer<pthread_mutex_t>.allocate(capacity: 1)
    private let changed = UnsafeMutablePointer<pthread_cond_t>.allocate(capacity: 1)

    init() {
        pthread_mutex_init(mutex, nil)
        pthread_cond_init(changed, nil)
    }

    deinit {
        pthread_mutex_destroy(mutex)
        pthread_cond_destroy(changed)
        mutex.deallocate()
        changed.deallocate()
    }

    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        pthread_mutex_lock(mutex)
        defer { pthread_mutex_unlock(mutex) }
        return try body()
    }

    /// Both only inside `withLock`.
    func wait() { pthread_cond_wait(changed, mutex) }
    func wakeAll() { pthread_cond_broadcast(changed) }
}

/// Shared by the worker threads of one job: progress, cancellation and the first error.
public final class Job: @unchecked Sendable {
    private let lock = Lock()
    private var done: UInt64 = 0
    private var expected: UInt64 = 0
    private var failure: PleatError?

    public init() {}

    public func cancel() { fail(.cancelled) }

    public var fraction: Double {
        lock.withLock { expected == 0 ? 0 : min(1, Double(done) / Double(expected)) }
    }

    func expect(_ bytes: UInt64) { lock.withLock { expected = bytes } }
    func advance(_ bytes: UInt64) { lock.withLock { done &+= bytes } }
    func reach(_ bytes: UInt64) { lock.withLock { done = bytes } }

    func fail(_ error: PleatError) {
        lock.withLock { if failure == nil { failure = error } }
    }

    var isStopped: Bool { lock.withLock { failure != nil } }
    func check() throws { if let error = lock.withLock({ failure }) { throw error } }

    /// Runs `body` and records what it throws. Returns whether it finished.
    @discardableResult
    func run(_ body: () throws -> Void) -> Bool {
        do {
            try body()
            return true
        } catch {
            fail(error as? PleatError ?? .system("Working", EIO))
        }
        return false
    }
}

enum CPU {
    static let count = max(1, sysconf(_SC_NPROCESSORS_ONLN))
}

/// Runs `body` on `count` threads (the caller is one of them) and waits for all.
func onThreads(_ count: Int, _ body: @escaping @Sendable (Int) -> Void) {
    let threads = (1 ..< max(count, 1)).map { index in Thread { body(index) } }
    body(0)
    for thread in threads { thread.join() }
}

final class Thread {
    private var id: pthread_t?

    init(_ body: @escaping @Sendable () -> Void) {
        final class Box {
            let body: @Sendable () -> Void
            init(_ body: @escaping @Sendable () -> Void) { self.body = body }
        }
        let box = Unmanaged.passRetained(Box(body))
        let failed = pthread_create(&id, nil, { context in
            pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0)
            Unmanaged<Box>.fromOpaque(context).takeRetainedValue().body()
            return nil
        }, box.toOpaque())
        if failed != 0 { box.takeRetainedValue().body() }
    }

    func join() { if let id { pthread_join(id, nil) } }
}

/// A read-only file mapping. Where the disk fails or the file shrinks it reads as zeros,
/// which the checksums catch.
final class MappedFile: @unchecked Sendable {
    let bytes: UnsafeRawBufferPointer
    let file: UnsafeMutablePointer<pl_file>

    init(_ path: String) throws {
        let name = lastComponent(path)
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw PleatError.cannotOpen(name) }
        var info = stat()
        var map: UnsafeMutableRawPointer?
        do {
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw PleatError.cannotOpen(name) }
            guard info.st_size > 0 else { throw PleatError.notAnArchive }
            map = mmap(nil, Int(info.st_size), PROT_READ, MAP_PRIVATE | MAP_RESILIENT_MEDIA, fd, 0)
            guard map != MAP_FAILED else { throw PleatError.errno("Reading \(name)") }
        } catch {
            close(fd)
            throw error
        }
        bytes = UnsafeRawBufferPointer(start: map, count: Int(info.st_size))
        file = .allocate(capacity: 1)
        file.initialize(to: pl_file(
            bytes: bytes.bindMemory(to: UInt8.self).baseAddress, size: UInt64(info.st_size), fd: fd, passed: 0, asked: 0
        ))
    }

    /// Says that reading has come to `data`, so memory spent on what lies before it can go.
    func pass(_ data: UnsafeRawBufferPointer) {
        pl_pass(file, data.bindMemory(to: UInt8.self).baseAddress)
    }

    deinit {
        munmap(UnsafeMutableRawPointer(mutating: bytes.baseAddress!), bytes.count)
        close(file.pointee.fd)
        file.deallocate()
    }
}

/// A growing array whose elements several threads can write at once, each its own.
final class Pile<Element: BitwiseCopyable>: @unchecked Sendable {
    private var base: UnsafeMutablePointer<Element>?
    private var capacity = 0
    private(set) var count = 0

    deinit { free(base) }

    subscript(_ index: Int) -> Element { base![index] }

    @discardableResult
    func append(_ elements: [Element]) throws -> Int { try elements.withUnsafeBufferPointer { try append($0) } }

    func removeLast(_ number: Int) { count -= number }

    /// Good until something is added.
    func pointer(_ index: Int) -> UnsafeMutablePointer<Element> { base! + index }

    private func grow(by more: Int) throws {
        if count + more <= capacity { return }
        capacity = max(count + more, capacity * 2, 4)
        guard let bigger = realloc(base, capacity * MemoryLayout<Element>.stride) else { throw PleatError.system("Reading", ENOMEM) }
        base = bigger.bindMemory(to: Element.self, capacity: capacity)
    }

    func append(_ element: Element) throws {
        try grow(by: 1)
        (base! + count).initialize(to: element)
        count += 1
    }

    /// Returns where they start.
    @discardableResult
    func append(_ elements: UnsafeBufferPointer<Element>) throws -> Int {
        try grow(by: elements.count + 1)
        if let from = elements.baseAddress { (base! + count).initialize(from: from, count: elements.count) }
        count += elements.count
        return count - elements.count
    }
}

extension UnsafeRawBufferPointer {
    func u16(_ at: Int) -> Int { Int(UInt16(littleEndian: loadUnaligned(fromByteOffset: at, as: UInt16.self))) }
    func u32(_ at: Int) -> UInt32 { UInt32(littleEndian: loadUnaligned(fromByteOffset: at, as: UInt32.self)) }
    func u64(_ at: Int) -> UInt64 { UInt64(littleEndian: loadUnaligned(fromByteOffset: at, as: UInt64.self)) }

    func slice(_ at: Int, _ count: Int) -> UnsafeRawBufferPointer? {
        guard at >= 0, count >= 0, at <= self.count, count <= self.count - at else { return nil }
        return UnsafeRawBufferPointer(rebasing: self[at ..< at + count])
    }
}

func writeAll(_ fd: Int32, _ data: UnsafeRawBufferPointer, at offset: Int64) throws {
    var done = 0
    while done < data.count {
        let n = pwrite(fd, data.baseAddress! + done, min(data.count - done, 1 << 30), offset + Int64(done))
        if n < 0, errno == EINTR { continue }
        guard n > 0 else { throw PleatError.errno("Writing") }
        done += n
    }
}

func damaged(_ status: pl_status, _ name: String) -> PleatError {
    switch status {
    case PL_NOMEM: .system("Reading \(name)", ENOMEM)
    case PL_STOPPED: .cancelled
    default: .damaged(name)
    }
}

// MARK: Paths

/// A path in one fixed buffer, for going through many files.
final class Path {
    /// macOS opens nothing with a longer path than a quarter of this.
    static let capacity = 4096
    let text: UnsafeMutablePointer<CChar>
    private let owned: Bool
    private(set) var count = 0

    /// In `memory`, or on its own.
    init(in memory: UnsafeMutableRawPointer? = nil) {
        owned = memory == nil
        text = memory?.bindMemory(to: CChar.self, capacity: Self.capacity) ?? .allocate(capacity: Self.capacity)
        text[0] = 0
    }

    deinit { if owned { text.deallocate() } }

    /// Room for something else, as long as the path is one that opens.
    var spare: UnsafeMutableBufferPointer<CChar> { .init(start: text + Self.capacity / 2, count: Self.capacity / 2) }

    var bytes: UnsafeRawBufferPointer { UnsafeRawBufferPointer(start: text, count: count) }
    var string: String { String(cString: text) }
    var isASCII: Bool { bytes.allSatisfy { $0 < 0x80 } }

    func cut(to length: Int) {
        count = length
        text[length] = 0
    }

    func append(_ part: UnsafeRawBufferPointer) throws {
        guard count + part.count < Self.capacity else { throw PleatError.system("Naming \(string)", ENAMETOOLONG) }
        if let from = part.baseAddress { memcpy(text + count, from, part.count) }
        cut(to: count + part.count)
    }

    func append(_ part: UnsafePointer<CChar>) throws { try append(UnsafeRawBufferPointer(start: part, count: strlen(part))) }

    func startsWith(_ part: StaticString) -> Bool { strncmp(text, part.utf8Start, part.utf8CodeUnitCount) == 0 }

    /// Where the last part starts.
    var lastPart: Int { (bytes.lastIndex(of: UInt8(ascii: "/")) ?? -1) + 1 }

    /// Takes a name out of an archive as a relative path without empty, "." or ".." parts.
    /// Throws on "..".
    func set(_ name: UnsafeRawBufferPointer, separator: UInt8 = UInt8(ascii: "/")) throws {
        cut(to: 0)
        var start = 0
        while start < name.count {
            let end = name[start...].firstIndex(of: separator) ?? name.count
            let part = UnsafeRawBufferPointer(rebasing: name[start ..< end])
            start = end + 1
            if part.isEmpty || (part.count == 1 && part[0] == UInt8(ascii: ".")) { continue }
            if (part.count == 2 && part[0] == UInt8(ascii: ".") && part[1] == part[0]) || part.contains(0) {
                throw PleatError.unsafePath(String(decoding: name, as: UTF8.self))
            }
            if count > 0 { try append("/") }
            try append(part)
        }
        // The disk takes only valid names.
        if !isASCII, String(validating: bytes, as: UTF8.self) == nil {
            let repaired = string
            cut(to: 0)
            try append(repaired)
        }
    }
}

func parent(_ path: String) -> String? {
    path.utf8.lastIndex(of: UInt8(ascii: "/")).map { String(path[..<$0]) }
}

func lastComponent(_ path: String) -> String {
    path.utf8.lastIndex(of: UInt8(ascii: "/")).map { String(path[path.utf8.index(after: $0)...]) } ?? path
}

/// "notes.txt" → ("notes", ".txt"). A leading dot does not start an extension.
func splitExtension(_ name: String) -> (stem: String, ending: String) {
    guard let dot = name.utf8.lastIndex(of: UInt8(ascii: ".")), dot != name.startIndex else { return (name, "") }
    return (String(name[..<dot]), String(name[dot...]))
}

/// The full path, without empty, "." or ".." parts.
func absolute(_ path: String) -> String {
    var full = path
    if path.utf8.first != UInt8(ascii: "/"), let here = currentFolder() { full = here + "/" + path }
    var parts: [Substring] = []
    for part in full.split(separator: "/") where part != "." {
        if part == ".." { _ = parts.popLast() } else { parts.append(part) }
    }
    return "/" + parts.joined(separator: "/")
}

private func currentFolder() -> String? {
    withUnsafeTemporaryAllocation(of: CChar.self, capacity: Int(PATH_MAX)) { getcwd($0.baseAddress, $0.count).map { String(cString: $0) } }
}

/// Takes over a C string that has to be freed.
func take(_ text: UnsafeMutablePointer<CChar>?) -> String? {
    guard let text else { return nil }
    defer { free(text) }
    return String(cString: text)
}
