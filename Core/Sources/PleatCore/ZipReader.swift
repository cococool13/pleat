import Darwin
import Foundation

/// One entry of a ZIP's central directory.
struct ZipEntry {
    enum Kind { case file, directory, symlink }

    var path: String
    var kind: Kind
    var method: Int
    var encrypted: Bool
    var crc: UInt32
    var packed: UInt64
    var size: UInt64
    var headerOffset: UInt64
    var mode: mode_t
    var modified: timespec
}

/// Parses the central directory, including ZIP64, archives with data before the first
/// entry, and names in legacy encodings.
struct ZipReader {
    let file: MappedFile
    let entries: [ZipEntry]
    private let base: Int

    private struct Raw {
        var name: UnsafeRawBufferPointer
        var utf8: Bool
        var fromDOS: Bool
        var entry: ZipEntry
    }

    /// Returns nil when the file has no ZIP directory.
    init?(_ file: MappedFile) throws {
        let data = file.bytes
        guard let end = Self.findEnd(data) else { return nil }

        var count = data.u16(end + 10)
        var directorySize = UInt64(data.u32(end + 12))
        var directoryOffset = UInt64(data.u32(end + 16))
        var directoryEnd = end
        if end >= 20, data.u32(end - 20) == 0x0706_4B50 {
            // The recorded offset is wrong when something was prepended, so also look
            // right before the locator, where the record normally sits.
            let recorded = data.u64(end - 12)
            for at in [Int(exactly: recorded) ?? -1, end - 20 - 56] {
                guard let record = data.slice(at, 56), record.u32(0) == 0x0606_4B50 else { continue }
                count = Int(clamping: record.u64(32))
                directorySize = record.u64(40)
                directoryOffset = record.u64(48)
                directoryEnd = at
                break
            }
        }
        guard let size = Int(exactly: directorySize), let offset = Int(exactly: directoryOffset),
              size <= directoryEnd
        else { throw PleatError.damaged("") }
        let start = directoryEnd - size
        guard start >= offset else { throw PleatError.damaged("") }
        // More than zero when the archive follows other data, as in a self-extractor.
        base = start - offset

        var raws: [Raw] = []
        raws.reserveCapacity(min(count, size / 46))
        var at = start
        while at + 46 <= directoryEnd, data.u32(at) == 0x0201_4B50 {
            let nameLength = data.u16(at + 28), extraLength = data.u16(at + 30), commentLength = data.u16(at + 32)
            guard let name = data.slice(at + 46, nameLength),
                  let extra = data.slice(at + 46 + nameLength, extraLength)
            else { throw PleatError.damaged("") }
            raws.append(Self.parse(data, at, name, extra))
            at += 46 + nameLength + extraLength + commentLength
        }
        // Writers without ZIP64 let the 16-bit count wrap, so compare it that way.
        guard raws.count & 0xFFFF == count & 0xFFFF else { throw PleatError.damaged("") }

        let legacy = raws.contains { !$0.utf8 } ? Self.guessEncoding(raws.filter { !$0.utf8 }.map(\.name)) : .utf8
        self.file = file
        entries = raws.map { raw in
            var entry = raw.entry
            entry.path = raw.utf8 ? String(decoding: raw.name, as: UTF8.self)
                : String(data: Data(raw.name), encoding: legacy) ?? String(decoding: raw.name, as: UTF8.self)
            if raw.fromDOS, !entry.path.contains("/"), entry.path.contains("\\") {
                entry.path = entry.path.replacingOccurrences(of: "\\", with: "/")
            }
            if entry.path.utf8.last == UInt8(ascii: "/") { entry.kind = .directory }
            return entry
        }
    }

    private static func findEnd(_ data: UnsafeRawBufferPointer) -> Int? {
        guard data.count >= 22 else { return nil }
        let lowest = max(0, data.count - 22 - 0xFFFF)
        var at = data.count - 22
        while at >= lowest {
            if data[at] == 0x50, data.u32(at) == 0x0605_4B50, at + 22 + data.u16(at + 20) <= data.count { return at }
            at -= 1
        }
        return nil
    }

    private static func parse(_ data: UnsafeRawBufferPointer, _ at: Int, _ name: UnsafeRawBufferPointer,
                              _ extra: UnsafeRawBufferPointer) -> Raw
    {
        let host = data[at + 5], flags = data.u16(at + 8)
        let attributes = data.u32(at + 38)
        let unixMode = host == 3 || host == 19 ? mode_t(attributes >> 16) : 0
        var entry = ZipEntry(
            path: "", kind: .file, method: data.u16(at + 10), encrypted: flags & 1 != 0,
            crc: data.u32(at + 16), packed: UInt64(data.u32(at + 20)), size: UInt64(data.u32(at + 24)),
            headerOffset: UInt64(data.u32(at + 42)), mode: unixMode & 0o777,
            modified: timespec()
        )
        if unixMode & S_IFMT == S_IFLNK { entry.kind = .symlink }
        if unixMode & S_IFMT == S_IFDIR || (host == 0 && attributes & 0x10 != 0) { entry.kind = .directory }

        var dated = false
        var utf8 = flags & 0x800 != 0 || String(validating: name, as: UTF8.self) != nil
        var p = 0
        while p + 4 <= extra.count {
            let id = extra.u16(p), length = extra.u16(p + 2)
            guard let field = extra.slice(p + 4, length) else { break }
            switch id {
            case 0x0001:
                var q = 0
                func next() -> UInt64? {
                    guard q + 8 <= field.count else { return nil }
                    defer { q += 8 }
                    return field.u64(q)
                }
                if entry.size == 0xFFFF_FFFF { entry.size = next() ?? entry.size }
                if entry.packed == 0xFFFF_FFFF { entry.packed = next() ?? entry.packed }
                if entry.headerOffset == 0xFFFF_FFFF { entry.headerOffset = next() ?? entry.headerOffset }
            case 0x5455 where field.count >= 5 && field[0] & 1 != 0:
                entry.modified = timespec(tv_sec: Int(Int32(bitPattern: field.u32(1))), tv_nsec: 0)
                dated = true
            case 0x5855 where field.count >= 8 && !dated:
                // What Apple's own tools write: access time, then modification time.
                entry.modified = timespec(tv_sec: Int(Int32(bitPattern: field.u32(4))), tv_nsec: 0)
                dated = true
            case 0x000A where field.count >= 32 && field.u16(4) == 1:
                // NTFS: 100 ns ticks since 1601.
                let ticks = field.u64(8)
                if ticks > 116_444_736_000_000_000 {
                    let unix = ticks - 116_444_736_000_000_000
                    entry.modified = timespec(tv_sec: Int(unix / 10_000_000), tv_nsec: Int(unix % 10_000_000) * 100)
                    dated = true
                }
            default: break
            }
            p += 4 + length
        }
        if !dated { entry.modified = dosTime(time: data.u16(at + 12), date: data.u16(at + 14)) }
        if name.isEmpty { utf8 = true }
        return Raw(name: name, utf8: utf8, fromDOS: host == 0, entry: entry)
    }

    private static func dosTime(time: Int, date: Int) -> timespec {
        var parts = tm()
        parts.tm_year = Int32(date >> 9) + 80
        parts.tm_mon = Int32((date >> 5) & 15) - 1
        parts.tm_mday = Int32(date & 31)
        parts.tm_hour = Int32(time >> 11)
        parts.tm_min = Int32((time >> 5) & 63)
        parts.tm_sec = Int32((time & 31) * 2)
        parts.tm_isdst = -1
        return timespec(tv_sec: mktime(&parts), tv_nsec: 0)
    }

    private static func guessEncoding(_ names: [UnsafeRawBufferPointer]) -> String.Encoding {
        var sample = Data()
        for name in names where sample.count < 65536 {
            sample.append(contentsOf: name)
            sample.append(10)
        }
        let dos = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.dosLatinUS.rawValue)))
        let candidates: [CFStringEncodings] = [.shiftJIS, .GB_18030_2000, .big5, .dosJapanese, .EUC_KR, .dosRussian]
        let suggested = candidates.map {
            NSNumber(value: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding($0.rawValue)))
        }
        var lossy: ObjCBool = false
        let found = NSString.stringEncoding(
            for: sample, encodingOptions: [.suggestedEncodingsKey: suggested, .allowLossyKey: false],
            convertedString: nil, usedLossyConversion: &lossy
        )
        return found == 0 ? dos : String.Encoding(rawValue: found)
    }

    /// The entry's compressed bytes, after checking its local header.
    func data(of entry: ZipEntry) throws -> UnsafeRawBufferPointer {
        let bytes = file.bytes
        guard let offset = Int(exactly: entry.headerOffset), offset <= bytes.count,
              let header = bytes.slice(base + offset, 30), header.u32(0) == 0x0403_4B50,
              let packed = Int(exactly: entry.packed),
              let data = bytes.slice(base + offset + 30 + header.u16(26) + header.u16(28), packed)
        else { throw PleatError.damaged(entry.path) }
        return data
    }
}
