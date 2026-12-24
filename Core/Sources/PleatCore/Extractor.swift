import CPleat
import Darwin
import Foundation

public enum Extractor {
    /// Files up to this size are decoded in memory by one thread each. Larger ones are
    /// decoded one after another, each on every core.
    static let smallLimit: UInt64 = 8 << 20
    /// APFS creates files fastest from about four threads; more only wait on each other.
    static let creators = 4

    /// Unpacks `archive` into `folder` and returns the new file or folder.
    public static func extract(_ archive: URL, to folder: URL, password: String? = nil, job: Job = Job()) throws -> URL {
        let file = try MappedFile(archive)
        let staging = try Staging(in: folder, quarantineOf: archive)
        let name = baseName(archive.lastPathComponent)

        do {
            let zip = try ZipReader(file)
            if let zip, zip.entries.allSatisfy({ !$0.encrypted && [0, 8].contains($0.method) }) {
                try unzip(zip, into: staging, job: job)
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
        var stem = (name as NSString).deletingPathExtension
        if (stem as NSString).pathExtension.lowercased() == "tar" { stem = (stem as NSString).deletingPathExtension }
        return stem.isEmpty ? name : stem
    }

    private static func unzip(_ zip: ZipReader, into staging: Staging, job: Job) throws {
        var small: [(entry: ZipEntry, path: String)] = [], large: [(entry: ZipEntry, path: String)] = []
        small.reserveCapacity(zip.entries.count)
        var total: UInt64 = 0
        for entry in zip.entries {
            let path = try Staging.clean(entry.path)
            if path.isEmpty { continue }
            // Refuse impossible sizes before writing anything: DEFLATE tops out at 1032:1.
            if entry.size / 1040 > entry.packed { throw PleatError.damaged(entry.path) }
            total += entry.size
            switch entry.kind {
            case .directory:
                if path == "__MACOSX" || path.hasPrefix("__MACOSX/") { continue }
                staging.setFolder(path, mode: entry.mode, modified: entry.modified)
            case .file where entry.size > smallLimit: large.append((entry, path))
            default: small.append((entry, path))
            }
        }
        try checkSpace(total, staging)
        job.expect(total)
        let folders = Set(small.lazy.compactMap { Staging.parent($0.path) }.filter { !$0.hasPrefix("__MACOSX") })
        for folder in folders.sorted() { try staging.makeFolder(folder) }

        // Apple's command line tools put "._name" next to "name" instead of in __MACOSX.
        var owners = Set<String>()
        if small.contains(where: { $0.path.hasPrefix("._") || $0.path.contains("/._") }) {
            owners = try Set(zip.entries.map { try Staging.clean($0.path) })
        }
        let known = owners

        let items = small
        let threads = min(items.count, creators)
        let next = Counter()
        onThreads(threads) { _ in
            guard let decoder = pl_decoder_new() else { return job.fail(.system("Reading", ENOMEM)) }
            defer { pl_decoder_free(decoder) }
            var buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 20, alignment: 16384)
            defer { buffer.deallocate() }
            while !job.isStopped, let range = next.claim(below: items.count, { start in
                var end = start, bytes: UInt64 = 0
                while end < items.count, end - start < 16, bytes < 1 << 20 {
                    bytes += items[end].entry.size
                    end += 1
                }
                return end
            }) {
                job.run {
                    var written: UInt64 = 0
                    for index in range {
                        try unzipSmall(items[index].entry, items[index].path, zip, decoder, &buffer, staging, known)
                        written += items[index].entry.size
                    }
                    job.advance(written)
                }
            }
        }
        try job.check()
        for item in large { try unzipLarge(item.entry, item.path, zip, staging, job) }
        for item in zip.entries where item.kind == .directory && !item.path.hasPrefix("__MACOSX") {
            try staging.makeFolder(Staging.clean(item.path))
        }
    }

    private static func unzipSmall(
        _ entry: ZipEntry, _ path: String, _ zip: ZipReader, _ decoder: OpaquePointer,
        _ buffer: inout UnsafeMutableRawBufferPointer, _ staging: Staging, _ known: Set<String>
    ) throws {
        let packed = try zip.data(of: entry)
        let size = Int(entry.size)
        var content = packed
        if entry.method == 8 {
            if buffer.count < size {
                buffer.deallocate()
                buffer = .allocate(byteCount: size, alignment: 16384)
            }
            let out = UnsafeRawBufferPointer(rebasing: buffer[..<size])
            let status = pl_inflate(
                decoder, packed.bindMemory(to: UInt8.self).baseAddress, packed.count,
                buffer.bindMemory(to: UInt8.self).baseAddress, size
            )
            guard status == PL_OK else { throw PleatError.damaged(entry.path) }
            content = out
        }
        guard content.count == size, pl_crc32(0, content.baseAddress, size) == entry.crc else {
            throw PleatError.damaged(entry.path)
        }
        if entry.kind == .symlink {
            staging.link(path, to: String(decoding: content, as: UTF8.self))
        } else if let owner = sidecarOwner(path, content, known) {
            staging.sidecar(for: owner, Data(content))
        } else {
            try staging.write(path, content, mode: entry.mode, modified: entry.modified)
        }
    }

    /// "__MACOSX/a/._b", or "a/._b" beside a known "a/b", describes "a/b" when it holds
    /// AppleDouble data.
    static func sidecarOwner(_ path: String, _ content: UnsafeRawBufferPointer, _ known: Set<String>) -> String? {
        guard content.count >= 26, content.u32(0) == 0x0716_0500 else { return nil }
        let apart = path.hasPrefix("__MACOSX/")
        let rest = apart ? String(path.dropFirst("__MACOSX/".count)) : path
        let folder = Staging.parent(rest).map { $0 + "/" } ?? ""
        let name = rest.dropFirst(folder.count)
        guard name.hasPrefix("._") else { return nil }
        let owner = folder + name.dropFirst(2)
        return apart || known.contains(owner) ? owner : nil
    }

    private final class Output {
        let fd: Int32, job: Job
        init(_ fd: Int32, _ job: Job) { (self.fd, self.job) = (fd, job) }
    }

    private static func unzipLarge(
        _ entry: ZipEntry, _ path: String, _ zip: ZipReader, _ staging: Staging, _ job: Job
    ) throws {
        let packed = try zip.data(of: entry)
        let fd = try staging.create(path, mode: entry.mode)
        var open = true
        defer { if open { close(fd) } }
        // Setting the size first lets the threads write anywhere in the file.
        guard ftruncate(fd, off_t(entry.size)) == 0 else { throw PleatError.errno("Writing \(path)") }

        if entry.method == 0 {
            guard packed.count == Int(entry.size) else { throw PleatError.damaged(entry.path) }
            guard try copyLarge(packed, to: fd, job) == entry.crc else { throw PleatError.damaged(entry.path) }
        } else {
            let output = Output(fd, job)
            let sink: pl_sink = { context, data, count, offset in
                let output = Unmanaged<Output>.fromOpaque(context!).takeUnretainedValue()
                let ok = output.job.run {
                    try writeAll(output.fd, UnsafeRawBufferPointer(start: data, count: count), at: Int64(offset))
                    output.job.advance(UInt64(count))
                }
                return ok && !output.job.isStopped ? 0 : 1
            }
            let status = withExtendedLifetime(output) { () -> pl_status in
                let context = Unmanaged.passUnretained(output).toOpaque()
                let input = packed.bindMemory(to: UInt8.self).baseAddress
                var length: UInt64 = 0, crc: UInt32 = 0
                var status = pl_inflate_parallel(
                    input, packed.count, PL_RAW, Int32(CPU.count), entry.size, 0, sink, context, &length, &crc, nil
                )
                if status == PL_UNSUPPORTED {
                    status = pl_inflate_serial(input, packed.count, PL_RAW, sink, context, &length, &crc)
                }
                return status == PL_OK && (length != entry.size || crc != entry.crc) ? PL_CRC : status
            }
            try job.check()
            guard status == PL_OK else { throw damaged(status, entry.path) }
        }
        open = false
        try staging.finish(fd, mode: entry.mode, modified: entry.modified)
    }

    private static func copyLarge(_ data: UnsafeRawBufferPointer, to fd: Int32, _ job: Job) throws -> UInt32 {
        let piece = 4 << 20, count = (data.count + piece - 1) / piece
        nonisolated(unsafe) let source = data
        let sums = UnsafeMutableBufferPointer<UInt32>.allocate(capacity: count)
        defer { sums.deallocate() }
        nonisolated(unsafe) let results = sums
        let next = Counter()
        onThreads(min(count, creators)) { _ in
            while !job.isStopped, let range = next.claim(below: count, { $0 + 1 }) {
                job.run {
                    let at = range.lowerBound * piece
                    let part = UnsafeRawBufferPointer(rebasing: source[at ..< min(at + piece, source.count)])
                    results[range.lowerBound] = pl_crc32(0, part.baseAddress, part.count)
                    try writeAll(fd, part, at: Int64(at))
                    job.advance(UInt64(part.count))
                }
            }
        }
        try job.check()
        var crc = sums[0]
        for index in 1 ..< max(count, 1) {
            crc = pl_crc32_combine(crc, sums[index], UInt64(min(piece, data.count - index * piece)))
        }
        return crc
    }

    static func checkSpace(_ needed: UInt64, _ staging: Staging) throws {
        var info = statfs()
        guard fstatfs(staging.fd, &info) == 0 else { return }
        // Space macOS can free on demand does not show up here, so ask for the larger number.
        let important = try? staging.url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
        let free = max(UInt64(info.f_bavail) * UInt64(info.f_bsize), UInt64(max(0, important ?? 0)))
        if needed > free { throw PleatError.diskFull }
    }
}
