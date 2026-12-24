import CPleat
import Foundation
import Testing
import zlib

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
    guard let data else { return 0 }
    let out = Unmanaged<Collected>.fromOpaque(context!).takeUnretainedValue()
    return out.lock.withLock {
        if offset != out.last { out.inOrder = false }
        out.last = offset + UInt64(count)
        guard Int(offset) + count <= out.bytes.count else { return 1 }
        _ = out.bytes.withUnsafeMutableBytes { memcpy($0.baseAddress! + Int(offset), data, count) }
        return 0
    }
}

/// Raw DEFLATE from the system's zlib, with the stream flushed after every `piece` bytes.
func deflate(_ data: [UInt8], level: Int32, piece: Int = .max) -> [UInt8] {
    var stream = z_stream()
    deflateInit2_(&stream, level, Z_DEFLATED, -15, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
    defer { deflateEnd(&stream) }
    var input = data, at = 0
    var out = [UInt8](repeating: 0, count: Int(deflateBound(&stream, uLong(data.count))) + 64 + data.count / min(piece, 1 << 20) * 16)
    let room = out.count
    let size = input.withUnsafeMutableBufferPointer { input in
        out.withUnsafeMutableBufferPointer { out in
            stream.next_out = out.baseAddress
            stream.avail_out = uInt(room)
            repeat {
                let count = min(piece, input.count - at)
                stream.next_in = input.baseAddress.map { $0 + at }
                stream.avail_in = uInt(count)
                at += count
                zlib.deflate(&stream, at == input.count ? Z_FINISH : Z_SYNC_FLUSH)
            } while at < input.count
            return room - Int(stream.avail_out)
        }
    }
    return Array(out[..<size])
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
    _ packed: [UInt8], _ format: pl_format, size: Int, threads: Int32 = 8
) -> (status: pl_status, result: pl_inflated, out: Collected) {
    let out = Collected(size)
    var result = pl_inflated()
    let status = packed.withUnsafeBufferPointer { packed in
        var file = pl_file(bytes: packed.baseAddress, size: UInt64(packed.count), fd: -1, passed: 0, asked: 0)
        return pl_inflate(
            &file, packed.baseAddress, packed.count, format, threads, collect, Unmanaged.passUnretained(out).toOpaque(), &result
        )
    }
    return (status, result, out)
}

private func inflateSmall(_ packed: [UInt8], size: Int) -> (status: pl_status, result: pl_inflated, out: Collected) {
    let out = Collected(size), decoder = pl_decoder_new()
    defer { pl_decoder_free(decoder) }
    var result = pl_inflated()
    let status = pl_inflate_small(decoder, packed, packed.count, collect, Unmanaged.passUnretained(out).toOpaque(), &result)
    return (status, result, out)
}

@Suite struct InflateTests {
    @Test func checksumsLikeZlib() {
        let data = Sample.noise.make(70_000, seed: 1)
        for count in Array(0 ... 1100) + [4096, 49152, 65537] {
            let start = count % 67
            data.withUnsafeBufferPointer {
                let ours = pl_crc32(UInt32(count), $0.baseAddress! + start, count)
                #expect(ours == UInt32(crc32(uLong(count), $0.baseAddress! + start, uInt(count))))
            }
        }
    }

    @Test(arguments: Sample.allCases, [Int32(1), 6, 9])
    func matchesTheOriginal(_ sample: Sample, _ level: Int32) {
        for (round, count) in [0, 1, 40000, 3_000_000, 14_000_000].enumerated() {
            let data = sample.make(count, seed: UInt64(round) + 7)
            let packed = deflate(data, level: level, piece: round.isMultiple(of: 2) ? .max : 1 << 20)
            let runs = [1, 2, 8].map { inflate(packed, PL_RAW, size: count, threads: $0) } + [inflateSmall(packed, size: count)]
            for (status, result, out) in runs {
                #expect(status == PL_OK)
                #expect(result.length == UInt64(count))
                #expect(result.crc == pl_crc32(0, data, count))
                #expect(out.bytes == data)
            }
        }
    }

    @Test func splitsOneStreamAcrossThreads() {
        let data = Sample.words.make(20_000_000, seed: 3)
        let (status, result, _) = inflate(deflate(data, level: 6), PL_RAW, size: data.count)
        #expect(status == PL_OK)
        #expect(result.adopted > result.slices * 8 / 10)
    }

    @Test func readsGzipMembersInOrder() {
        var random = Seeded(state: 11), packed: [UInt8] = [], data: [UInt8] = []
        for index in 0 ..< 60 {
            let part = Sample.mixed.make(Int.random(in: 0 ... 500_000, using: &random), seed: random.next())
            data += part
            packed += gzipMember(part, level: [1, 6, 9][index % 3], name: index.isMultiple(of: 2) ? "a" : nil)
        }
        for padding in [0, 700] {
            for threads in [Int32(1), 8] {
                let (status, result, out) = inflate(
                    packed + [UInt8](repeating: 0, count: padding), PL_GZIP, size: data.count, threads: threads
                )
                #expect(status == PL_OK)
                #expect(result.length == UInt64(data.count))
                #expect(threads > 1 || out.inOrder)
                #expect(out.bytes == data)
            }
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
            for threads in [Int32(1), 4] {
                let (status, result, out) = inflate(packed, PL_GZIP, size: data.count + (8 << 20), threads: threads)
                if status == PL_OK { #expect(result.length == UInt64(data.count) && out.bytes.prefix(data.count).elementsEqual(data)) }
            }
            _ = inflateSmall(Array(packed.dropFirst(10)), size: data.count + (8 << 20))
        }
    }

    @Test(arguments: Sample.allCases)
    func packsSmallFiles(_ sample: Sample) {
        let encoder = pl_small_new()
        defer { pl_small_free(encoder) }
        var random = Seeded(state: 21)
        for round in 0 ..< 300 {
            let count = round < 40 ? round + 1 : round == 40 ? Int(PL_SMALL) : Int.random(in: 1 ... Int(PL_SMALL), using: &random)
            let data = sample.make(count, seed: UInt64(round))
            var packed = [UInt8](repeating: 0, count: count + 100)
            let size = pl_deflate_small(encoder, data, count, &packed, packed.count)
            #expect(size > 0 && inflateSmall(Array(packed[..<size]), size: count).out.bytes == data)
            // Without enough room it says so and stays inside.
            var short = [UInt8](repeating: 7, count: size + 8)
            #expect(pl_deflate_small(encoder, data, count, &short, size - 1) == 0)
            #expect(short[(size - 1)...].allSatisfy { $0 == 7 })
        }
    }

    /// Against the system's own conversion, which takes more memory.
    @Test func knowsTheTimeZone() {
        var random = Seeded(state: 5)
        for _ in 0 ..< 100_000 {
            var time = Int.random(in: 400_000_000 ..< 4_200_000_000, using: &random) & ~1, parts = tm()
            localtime_r(&time, &parts)
            let date = UInt32(parts.tm_year - 80) << 9 | UInt32(parts.tm_mon + 1) << 5 | UInt32(parts.tm_mday)
            let clock = UInt32(parts.tm_hour) << 11 | UInt32(parts.tm_min) << 5 | UInt32(parts.tm_sec / 2)
            let dos = pl_to_dos(Int64(time))
            #expect(dos == date << 16 | clock)
            // An hour that happens twice can come back as either.
            #expect([0, 3600].contains(abs(pl_from_dos(dos) - Int64(time))))
        }
    }
}
