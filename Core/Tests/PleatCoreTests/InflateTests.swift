import CPleat
import Foundation
import Testing

/// A small deterministic generator, so a failure can be replayed.
struct Seeded: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

enum Sample: CaseIterable {
    case words, noise, zeros, mixed

    func make(_ count: Int, seed: UInt64) -> [UInt8] {
        var random = Seeded(state: seed)
        switch self {
        case .noise: return (0 ..< count).map { _ in UInt8.random(in: 0 ... 255, using: &random) }
        case .zeros: return [UInt8](repeating: 0, count: count)
        case .words:
            let words = (0 ..< 4000).map { _ in
                (0 ..< Int.random(in: 2 ... 9, using: &random)).map { _ in UInt8.random(in: 97 ... 122, using: &random) } + [32]
            }
            var out: [UInt8] = []
            while out.count < count { out += words[Int(pow(Double.random(in: 0 ..< 1, using: &random), 3) * 4000)] }
            return Array(out.prefix(count))
        case .mixed:
            var out: [UInt8] = []
            while out.count < count {
                let kind = [Sample.words, .noise, .zeros].randomElement(using: &random)!
                out += kind.make(Int.random(in: 1 ... 400_000, using: &random), seed: random.next())
            }
            return Array(out.prefix(count))
        }
    }
}

private final class Collected: @unchecked Sendable {
    var bytes: [UInt8]
    let lock = NSLock()
    var last: UInt64 = 0, inOrder = true
    init(_ count: Int) { bytes = [UInt8](repeating: 0xAA, count: count) }
}

private let collect: pl_sink = { context, data, count, offset in
    let out = Unmanaged<Collected>.fromOpaque(context!).takeUnretainedValue()
    return out.lock.withLock {
        if offset != out.last { out.inOrder = false }
        out.last = offset + UInt64(count)
        guard Int(offset) + count <= out.bytes.count else { return 1 }
        _ = out.bytes.withUnsafeMutableBytes { memcpy($0.baseAddress! + Int(offset), data!, count) }
        return 0
    }
}

func deflate(_ data: [UInt8], level: Int32, piece: Int = .max) -> [UInt8] {
    let encoder = pl_encoder_new(level)
    defer { pl_encoder_free(encoder) }
    var out: [UInt8] = [], at = 0
    repeat {
        let count = min(piece, data.count - at), last = at + count == data.count
        var buffer = [UInt8](repeating: 0, count: pl_deflate_bound(count))
        let size = data.withUnsafeBufferPointer {
            pl_deflate(encoder, $0.baseAddress.map { $0 + at }, count, min(at, 32768), last ? 1 : 0, &buffer, buffer.count)
        }
        precondition(size > 0)
        out += buffer[..<size]
        at += count
    } while at < data.count
    return out
}

func gzipMember(_ data: [UInt8], level: Int32, name: String? = nil) -> [UInt8] {
    var out: [UInt8] = [0x1F, 0x8B, 8, name == nil ? 0 : 8, 0, 0, 0, 0, 0, 3]
    if let name { out += Array(name.utf8) + [0] }
    out += deflate(data, level: level)
    withUnsafeBytes(of: pl_crc32(0, data, data.count).littleEndian) { out += $0 }
    withUnsafeBytes(of: UInt32(truncatingIfNeeded: data.count).littleEndian) { out += $0 }
    return out
}

private func inflate(
    _ packed: [UInt8], _ format: pl_format, size: Int, hint: Int, threads: Int32 = 8, ordered: Bool = false
) -> (pl_status, UInt64, UInt32, Collected, pl_stats) {
    let out = Collected(size)
    var length: UInt64 = 0, crc: UInt32 = 0, stats = pl_stats()
    let status = pl_inflate_parallel(
        packed, packed.count, format, threads, UInt64(hint), ordered ? 1 : 0, collect,
        Unmanaged.passUnretained(out).toOpaque(), &length, &crc, &stats
    )
    return (status, length, crc, out, stats)
}

@Suite struct InflateTests {
    @Test(arguments: Sample.allCases, [Int32(1), 6, 10])
    func matchesTheOriginal(_ sample: Sample, _ level: Int32) {
        for (round, count) in [0, 1, 40000, 3_000_000, 14_000_000].enumerated() {
            let data = sample.make(count, seed: UInt64(round) + 7)
            let packed = deflate(data, level: level, piece: round.isMultiple(of: 2) ? .max : 1 << 20)
            for hint in [count, 0] {
                let (status, length, crc, out, _) = inflate(packed, PL_RAW, size: count, hint: hint)
                #expect(status == PL_OK)
                #expect(length == UInt64(count))
                #expect(crc == pl_crc32(0, data, count))
                #expect(out.bytes == data)
            }
        }
    }

    @Test func splitsOneStreamAcrossThreads() {
        let data = Sample.words.make(20_000_000, seed: 3)
        let (status, _, _, _, stats) = inflate(deflate(data, level: 6), PL_RAW, size: data.count, hint: data.count)
        #expect(status == PL_OK)
        #expect(stats.adopted > stats.chunks * 8 / 10)
        #expect(stats.serial_bytes < UInt64(data.count) / 5)
    }

    @Test func readsGzipMembersInOrder() {
        var random = Seeded(state: 11), packed: [UInt8] = [], data: [UInt8] = []
        for index in 0 ..< 60 {
            let part = Sample.mixed.make(Int.random(in: 0 ... 500_000, using: &random), seed: random.next())
            data += part
            packed += gzipMember(part, level: [1, 6, 9][index % 3], name: index.isMultiple(of: 2) ? "a" : nil)
        }
        for padding in [0, 700] {
            let (status, length, _, out, _) = inflate(
                packed + [UInt8](repeating: 0, count: padding), PL_GZIP, size: data.count, hint: 0, ordered: true
            )
            #expect(status == PL_OK)
            #expect(length == UInt64(data.count))
            #expect(out.inOrder)
            #expect(out.bytes == data)
        }
    }

    /// Damaged input must never crash, hang or pass its checksum with different bytes.
    @Test(arguments: 0 ..< 12)
    func survivesDamage(_ seed: Int) {
        var random = Seeded(state: UInt64(seed) &* 977 + 5)
        let data = Sample.allCases[seed % 4].make(2_500_000, seed: UInt64(seed))
        let intact = gzipMember(data, level: [1, 6, 9][seed % 3])
        for round in 0 ..< 25 {
            var packed = intact
            switch round % 4 {
            case 0: packed.removeLast(Int.random(in: 1 ..< packed.count, using: &random))
            case 1:
                for _ in 0 ..< 200 { packed[Int.random(in: 10 ..< packed.count, using: &random)] = .random(in: 0 ... 255, using: &random) }
            case 2: packed[Int.random(in: 10 ..< packed.count, using: &random)] ^= 1 << UInt8.random(in: 0 ..< 8, using: &random)
            default:
                let at = Int.random(in: 10 ..< packed.count, using: &random)
                packed.replaceSubrange(at ..< min(packed.count, at + 3000), with: Sample.noise.make(3000, seed: random.next()))
            }
            let (status, length, _, out, _) = inflate(packed, PL_GZIP, size: data.count + (64 << 20), hint: 0, threads: 4)
            if status == PL_OK { #expect(length == UInt64(data.count) && out.bytes.prefix(data.count).elementsEqual(data)) }
        }
    }
}
