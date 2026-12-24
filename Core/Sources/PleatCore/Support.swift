import CPleat
import Darwin
import Foundation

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

/// Shared by the worker threads of one job: progress, cancellation and the first error.
public final class Job: @unchecked Sendable {
    private let lock = NSLock()
    private var done: UInt64 = 0
    private var expected: UInt64 = 0
    private var failure: PleatError?
    private var stopped = false

    public init() {}

    public func cancel() { fail(.cancelled) }

    public var fraction: Double {
        lock.withLock { expected == 0 ? 0 : min(1, Double(done) / Double(expected)) }
    }

    func expect(_ bytes: UInt64) { lock.withLock { expected = bytes } }
    func advance(_ bytes: UInt64) { lock.withLock { done &+= bytes } }
    func reach(_ bytes: UInt64) { lock.withLock { done = bytes } }

    func fail(_ error: PleatError) {
        lock.withLock {
            if failure == nil { failure = error }
            stopped = true
        }
    }

    var isStopped: Bool { lock.withLock { stopped } }
    func check() throws { if let error = lock.withLock({ failure }) { throw error } }

    /// Runs `body` and records what it throws. Returns whether it finished.
    @discardableResult
    func run(_ body: () throws -> Void) -> Bool {
        do {
            try body()
            return true
        } catch let error as PleatError {
            fail(error)
        } catch {
            fail(.system(error.localizedDescription, EIO))
        }
        return false
    }
}

enum CPU {
    static let count = max(1, ProcessInfo.processInfo.activeProcessorCount)
}

/// Runs `body` on `count` threads (the caller is one of them) and waits for all.
func onThreads(_ count: Int, _ body: @escaping @Sendable (Int) -> Void) {
    let group = DispatchGroup()
    for index in 1 ..< max(count, 1) {
        group.enter()
        let thread = Thread {
            body(index)
            group.leave()
        }
        thread.qualityOfService = .userInitiated
        thread.stackSize = 1 << 20
        thread.start()
    }
    body(0)
    group.wait()
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    /// Claims the next range of indices below `limit`, as long as `take` says.
    func claim(below limit: Int, _ take: (Int) -> Int) -> Range<Int>? {
        lock.withLock {
            guard value < limit else { return nil }
            let start = value
            value = take(start)
            return start ..< value
        }
    }
}

/// A read-only file mapping. Reads past a failing disk return zeros, which the
/// checksums catch, instead of crashing.
final class MappedFile: @unchecked Sendable {
    let bytes: UnsafeRawBufferPointer

    init(_ url: URL) throws {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw PleatError.cannotOpen(url.lastPathComponent) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw PleatError.cannotOpen(url.lastPathComponent)
        }
        let size = Int(info.st_size)
        guard size > 0 else { throw PleatError.notAnArchive }
        guard let map = mmap(nil, size, PROT_READ, MAP_PRIVATE | MAP_RESILIENT_MEDIA, fd, 0),
              map != MAP_FAILED
        else { throw PleatError.errno("Reading \(url.lastPathComponent)") }
        bytes = UnsafeRawBufferPointer(start: map, count: size)
    }

    deinit { munmap(UnsafeMutableRawPointer(mutating: bytes.baseAddress!), bytes.count) }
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
