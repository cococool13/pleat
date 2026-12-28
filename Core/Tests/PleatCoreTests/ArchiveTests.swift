import CPleat
import Foundation
@testable import PleatCore
import Testing

// The engine takes and returns paths. URLs are handier here.
private extension Compressor {
    static func compress(_ items: [URL], to folder: URL? = nil, job: Job = Job()) throws -> URL {
        try URL(fileURLWithPath: compress(items.map(\.path), to: folder?.path, job: job))
    }
}

private extension Extractor {
    static func extract(_ archive: URL, to folder: URL, password: String? = nil, job: Job = Job()) throws -> URL {
        try URL(fileURLWithPath: extract(archive.path, to: folder.path, password: password, job: job))
    }
}

/// A scratch folder that removes itself.
final class Scratch {
    let url: URL
    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("pleat-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    func file(_ path: String, _ data: Data) throws -> URL {
        let file = url.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file)
        return file
    }

    func folder(_ path: String) throws -> URL {
        let folder = url.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    func names(_ path: String = "") throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: url.appendingPathComponent(path).path).sorted()
    }

    @discardableResult
    func shell(_ command: String) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-c", command]
        process.currentDirectoryURL = url
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }
}

/// Builds small ZIPs by hand, including ones no honest tool would write.
struct HandmadeZip {
    var body = Data(), directory = Data(), count = 0

    mutating func add(_ name: [UInt8], _ content: Data, mode: UInt16 = 0o100644, crc: UInt32? = nil, size: UInt32? = nil,
                      method: UInt16 = 0, flags: UInt16 = 0x800)
    {
        let sum = crc ?? content.withUnsafeBytes { pl_crc32(0, $0.baseAddress, $0.count) }
        let offset = UInt32(body.count)
        var shared = Data()
        shared.put(flags, method, UInt32(0x5A21_0000), sum)
        shared.put(UInt32(content.count), size ?? UInt32(content.count), UInt16(name.count), UInt16(0))
        body.put(UInt32(0x0403_4B50), UInt16(20))
        body += shared + name + content
        directory.put(UInt32(0x0201_4B50), UInt16(3 << 8 | 20), UInt16(20))
        directory += shared
        directory.put(UInt16(0), UInt16(0), UInt16(0))
        directory.put(UInt32(mode) << 16, offset)
        directory += name
        count += 1
    }

    mutating func add(_ name: String, _ content: String, mode: UInt16 = 0o100644) {
        add(Array(name.utf8), Data(content.utf8), mode: mode)
    }

    var data: Data {
        var out = body + directory
        out.put(UInt32(0x0605_4B50), UInt32(0), UInt16(count), UInt16(count))
        out.put(UInt32(directory.count), UInt32(body.count), UInt16(0))
        return out
    }
}

extension Data {
    /// Appends little-endian integers.
    mutating func put(_ values: any FixedWidthInteger...) {
        func one(_ value: some FixedWidthInteger) { Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) } }
        for value in values { one(value) }
    }
}

@Suite struct ArchiveTests {
    let scratch: Scratch
    init() throws { scratch = try Scratch() }

    /// A folder with the things archivers tend to lose.
    private func tree() throws -> URL {
        let root = try scratch.folder("in/Tree")
        _ = try scratch.file("in/Tree/notes.txt", Data("hello".utf8))
        _ = try scratch.file("in/Tree/empty", Data())
        _ = try scratch.file("in/Tree/big.bin", Data(Sample.mixed.make(9_300_000, seed: 1)))
        _ = try scratch.file("in/Tree/exactly 1 MB", Data(Sample.words.make(1 << 20, seed: 2)))
        _ = try scratch.file("in/Tree/just over", Data(Sample.words.make(1 << 20 + 1, seed: 3)))
        try scratch.shell("""
        cd in/Tree && mkdir 'été' && echo 'ünïcode' > 'été/日本語 📦.txt' && mkdir hollow locked && echo x > locked/a && chmod 555 locked && printf '#!/bin/sh' > run && chmod 755 run
        chmod 400 empty; ln -s notes.txt link; ln -s ../nowhere broken; touch -t 202001020304.05 notes.txt
        xattr -w com.apple.metadata:_kMDItemUserTags '("Red\\n6")' notes.txt; touch .DS_Store
        for i in {1..300}; do echo $i > hollow/$i; done; touch -t 201901010000 hollow
        """)
        return root
    }

    /// Path, kind, permissions, content or link target, and each file's modification time.
    private func fingerprint(_ folder: String, seconds: Int = 1) throws -> [String] {
        let root = scratch.url.appendingPathComponent(folder).path
        return try FileManager.default.subpathsOfDirectory(atPath: root).filter { !$0.hasSuffix(".DS_Store") }.map { path in
            let full = root + "/" + path
            var info = stat()
            lstat(full, &info)
            let name = path.precomposedStringWithCanonicalMapping
            switch info.st_mode & S_IFMT {
            case S_IFLNK: return try "\(name) -> \(FileManager.default.destinationOfSymbolicLink(atPath: full))"
            case S_IFDIR: return "\(name)/ \(info.st_mode & 0o777)"
            default:
                let data = try Data(contentsOf: URL(fileURLWithPath: full))
                let sum = data.withUnsafeBytes { pl_crc32(0, $0.baseAddress, $0.count) }
                return "\(name) \(info.st_mode & 0o777) \(data.count) \(sum) \(info.st_mtimespec.tv_sec / seconds)"
            }
        }.sorted()
    }

    private func expectSame(_ a: String, _ b: String, seconds: Int = 1, _ location: SourceLocation = #_sourceLocation) throws {
        let (a, b) = try (fingerprint(a, seconds: seconds), fingerprint(b, seconds: seconds))
        #expect(a.count > 300, sourceLocation: location)
        #expect(Set(a).subtracting(b).sorted() == Set(b).subtracting(a).sorted(), sourceLocation: location)
    }

    @Test func roundTripKeepsEverything() throws {
        let zip = try Compressor.compress([tree()], to: scratch.folder("zip"))
        #expect(zip.lastPathComponent == "Tree.zip")
        let result = try Extractor.extract(zip, to: scratch.folder("out"))
        #expect(result.lastPathComponent == "Tree")
        try expectSame("in/Tree", "out/Tree")
        #expect(try scratch.shell("xattr out/Tree/notes.txt | grep -q _kMDItemUserTags") == 0)
        #expect(try scratch.shell("test $(stat -f %Sp out/Tree/locked) = dr-xr-xr-x") == 0)
        #expect(try scratch.shell("test $(stat -f %m out/Tree/hollow) = $(stat -f %m in/Tree/hollow)") == 0)
        #expect(try scratch.names("out") == ["Tree"])
        try scratch.shell("chmod -R u+w in out")
    }

    @Test func otherToolsReadOurZips() throws {
        _ = try Compressor.compress([tree()], to: scratch.folder("zip"))
        #expect(try scratch.shell("unzip -tq zip/Tree.zip") == 0)
        #expect(try scratch.shell("mkdir d && ditto -xk zip/Tree.zip d") == 0)
        // ditto only reads the ZIP's own clock, which ticks every two seconds.
        try expectSame("in/Tree", "d/Tree", seconds: 2)
        #expect(try scratch.shell("mkdir t && tar xf zip/Tree.zip -C t && cmp t/Tree/big.bin in/Tree/big.bin") == 0)
        try scratch.shell("chmod -R u+w in d t")
    }

    /// Every size that takes another way through the compressor.
    @Test func packsAllSizes() throws {
        for (index, count) in [1, 3, 4095, 4096, 4097, 32767, 32768, 32769, 65537, 262_143, 262_145, 1 << 20, 1 << 20 + 1, 5_000_000].enumerated() {
            for sample in Sample.allCases { _ = try scratch.file("in/S/\(sample) \(count)", Data(sample.make(count, seed: UInt64(index)))) }
        }
        let zip = try Compressor.compress([scratch.url.appendingPathComponent("in/S")], to: scratch.url)
        #expect(try scratch.shell("unzip -tq S.zip") == 0)
        _ = try Extractor.extract(zip, to: scratch.folder("out"))
        #expect(try scratch.shell("diff -r in/S out/S") == 0)
    }

    @Test func sameInputSameArchive() throws {
        let root = try tree()
        let a = try Compressor.compress([root], to: scratch.folder("a")), b = try Compressor.compress([root], to: scratch.folder("b"))
        #expect(try Data(contentsOf: a) == Data(contentsOf: b))
        try scratch.shell("chmod -R u+w in")
    }

    @Test(arguments: [
        ("zip", "ditto -ck --keepParent in/Tree x.zip"), ("tar", "tar cf x.tar -C in Tree"), ("tar.gz", "tar czf x.tar.gz -C in Tree"),
        ("tar.bz2", "tar cjf x.tar.bz2 -C in Tree"), ("tar.xz", "tar cJf x.tar.xz -C in Tree"), ("7z", "tar -c --format 7zip -f x.7z -C in Tree"),
    ])
    func readsOtherToolsArchives(_ kind: String, _ command: String) throws {
        _ = try tree()
        #expect(try scratch.shell(command) == 0)
        let result = try Extractor.extract(scratch.url.appendingPathComponent("x." + kind), to: scratch.folder("out"))
        #expect(result.lastPathComponent == "Tree")
        try expectSame("in/Tree", "out/Tree")
        try scratch.shell("chmod -R u+w in out")
    }

    @Test func unpacksSingleCompressedFiles() throws {
        let data = Data(Sample.words.make(5_000_000, seed: 5))
        _ = try scratch.file("log.txt", data)
        try scratch.shell("gzip -k log.txt; bzip2 -k log.txt; xz -k log.txt || python3 -c 'import lzma;open(\"log.txt.xz\",\"wb\").write(lzma.compress(open(\"log.txt\",\"rb\").read()))'")
        for kind in ["gz", "bz2", "xz"] {
            let out = try Extractor.extract(scratch.url.appendingPathComponent("log.txt." + kind), to: scratch.folder(kind))
            #expect(out.lastPathComponent == "log.txt")
            #expect(try Data(contentsOf: out) == data)
        }
    }

    // MARK: Hostile archives

    @Test(arguments: ["../evil", "a/../../evil", "a/b/../../../evil", ".."])
    func refusesToEscape(_ path: String) throws {
        var zip = HandmadeZip()
        zip.add("fine", "ok")
        zip.add(path, "evil")
        let archive = try scratch.file("in/bad.zip", zip.data)
        #expect(throws: PleatError.unsafePath(path)) { try Extractor.extract(archive, to: scratch.folder("out")) }
        #expect(try scratch.names("out").isEmpty)
        #expect(try scratch.names() == ["in", "out"])
    }

    @Test func absolutePathsStayInside() throws {
        var zip = HandmadeZip()
        zip.add("/tmp/pleat-absolute", "x")
        let out = try Extractor.extract(scratch.file("abs.zip", zip.data), to: scratch.folder("out"))
        #expect(out.lastPathComponent == "tmp")
        #expect(!FileManager.default.fileExists(atPath: "/tmp/pleat-absolute"))
    }

    @Test func neverWritesThroughALink() throws {
        let outside = try scratch.folder("outside")
        var zip = HandmadeZip()
        zip.add("dir", outside.path, mode: 0o120777)
        zip.add("dir/evil", "evil")
        zip.add("dir2", outside.path, mode: 0o120777)
        zip.add(Array("dir2/".utf8), Data(), mode: 0o040777)
        _ = try? Extractor.extract(scratch.file("link.zip", zip.data), to: scratch.folder("out"))
        #expect(try scratch.names("outside").isEmpty)

        try scratch.shell("mkdir w; cd w; ln -s ../outside d; tar cf ../t.tar d; rm d; mkdir d; echo evil > d/evil; tar rf ../t.tar d/evil; gzip -k ../t.tar")
        for name in ["t.tar", "t.tar.gz"] {
            _ = try? Extractor.extract(scratch.url.appendingPathComponent(name), to: scratch.folder("out-" + name))
            #expect(try scratch.names("outside").isEmpty)
        }
    }

    @Test func rejectsDamage() throws {
        var wrongSum = HandmadeZip()
        wrongSum.add(Array("a".utf8), Data("abc".utf8), crc: 1)
        #expect(throws: PleatError.damaged("a")) { try Extractor.extract(scratch.file("sum.zip", wrongSum.data), to: scratch.folder("out")) }
        var bomb = HandmadeZip()
        bomb.add(Array("a".utf8), Data("abc".utf8), size: .max - 1, method: 8)
        #expect(throws: PleatError.damaged("a")) { try Extractor.extract(scratch.file("bomb.zip", bomb.data), to: scratch.folder("out")) }
        #expect(throws: PleatError.notAnArchive) { try Extractor.extract(scratch.file("x.zip", Data("hello".utf8)), to: scratch.folder("out")) }
        #expect(throws: PleatError.self) { try Extractor.extract(scratch.file("e.zip", Data()), to: scratch.folder("out")) }
        #expect(try scratch.names("out").isEmpty)
    }

    /// Every truncation and many bit flips of a real archive: an error or a result, never
    /// a crash, and nothing left behind on an error.
    @Test func survivesFuzzedDirectories() throws {
        _ = try scratch.file("in/F/a.txt", Data(Sample.words.make(3000, seed: 1)))
        _ = try scratch.file("in/F/b/c.txt", Data("hi".utf8))
        let zip = try Data(contentsOf: Compressor.compress([scratch.url.appendingPathComponent("in/F")], to: scratch.url))
        var random = Seeded(state: 99)
        for round in 0 ..< 600 {
            var bytes = zip
            if round < 100 { bytes = bytes.prefix(bytes.count * round / 100) }
            else { for _ in 0 ..< Int.random(in: 1 ... 6, using: &random) {
                bytes[Int.random(in: max(0, bytes.count - 400) ..< bytes.count, using: &random)] = .random(in: 0 ... 255, using: &random)
            } }
            let out = try scratch.folder("fz"), archive = try scratch.file("fz.zip", bytes)
            if (try? Extractor.extract(archive, to: out)) == nil {
                let left = try scratch.names("fz")
                #expect(left == [], "round \(round): \(left)")
            }
            try scratch.shell("chmod -R u+rwx fz; rm -rf fz")
        }
    }

    // MARK: Names, passwords, places

    @Test func keepsFilesWhoseNamesCollide() throws {
        var zip = HandmadeZip()
        zip.add("d/File.txt", "one")
        zip.add("d/file.txt", "two")
        _ = try Extractor.extract(scratch.file("case.zip", zip.data), to: scratch.folder("out"))
        #expect(try scratch.names("out/d").count == 2)
    }

    @Test func readsLegacyNames() throws {
        var zip = HandmadeZip()
        for name in ["日本語の文書.txt", "写真フォルダ.txt", "東京の天気.txt"] {
            zip.add(Array(name.data(using: .shiftJIS)!), Data("x".utf8), flags: 0)
        }
        let out = try Extractor.extract(scratch.file("sjis.zip", zip.data), to: scratch.folder("out"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path).contains("日本語の文書.txt"))
    }

    @Test func asksForPasswords() throws {
        _ = try scratch.file("s/secret.txt", Data("classified".utf8))
        #expect(try scratch.shell("zip -qr -P hunter2 s.zip s") == 0)
        let archive = scratch.url.appendingPathComponent("s.zip")
        #expect(throws: PleatError.needsPassword) { try Extractor.extract(archive, to: scratch.folder("out")) }
        #expect(throws: PleatError.wrongPassword) { try Extractor.extract(archive, to: scratch.folder("out"), password: "nope") }
        let out = try Extractor.extract(archive, to: scratch.folder("out"), password: "hunter2")
        #expect(try String(contentsOf: out.appendingPathComponent("secret.txt"), encoding: .utf8) == "classified")
    }

    @Test func saysWhenAPasswordCannotHelp() throws {
        // `7zz a -phunter2 enc.7z s.txt`, where s.txt holds "hello".
        let archive = try scratch.file("enc.7z", Data(base64Encoded: "N3q8ryccAARaRDQ6EAAAAAAAAABiAAAAAAAAAGLHldexF7WBWtVsDUXunzxGozkEAQQGAAEJEAAHCwEAAiQG8QcBElMP/VBWEqUs23Zf+K2/tzzkeCEhAQABAAwKBgAICgEgMDo2AAAFARkBABENAHMALgB0AHgAdAAAABQKAQAEbgQsapPdARUGAQAggKSBAAA=")!)
        #expect(throws: PleatError.lockedFormat) { try Extractor.extract(archive, to: scratch.folder("out")) }
        #expect(throws: PleatError.lockedFormat) { try Extractor.extract(archive, to: scratch.folder("out"), password: "hunter2") }
        #expect(try scratch.names("out") == [])
    }

    @Test func neverReplacesAnything() throws {
        _ = try scratch.file("a.txt", Data("1".utf8))
        let file = scratch.url.appendingPathComponent("a.txt")
        #expect(try Compressor.compress([file]).lastPathComponent == "a.txt.zip")
        #expect(try Compressor.compress([file]).lastPathComponent == "a.txt 2.zip")
        #expect(try Extractor.extract(scratch.url.appendingPathComponent("a.txt.zip"), to: scratch.url).lastPathComponent == "a 2.txt")
    }

    /// macOS only moves a folder its owner can write to.
    @Test(arguments: ["t.tar", "t.tgz", "t.zip"])
    func unpacksAReadOnlyTopFolder(_ name: String) throws {
        try scratch.shell("mkdir -p Top/in; echo hi > Top/a; echo hi > Top/in/b; touch -t 202001020304 Top/in Top; chmod 555 Top/in Top")
        try scratch.shell("tar cf t.tar Top; tar czf t.tgz Top; zip -qry t.zip Top")
        for expected in ["Top", "Top 2"] {
            let result = try Extractor.extract(scratch.url.appendingPathComponent(name), to: scratch.folder("out"))
            #expect(result.lastPathComponent == expected)
            #expect(try scratch.shell("test \"$(stat -f '%Sp %m' 'out/\(expected)')\" = \"$(stat -f '%Sp %m' Top)\"") == 0)
            #expect(try scratch.shell("diff -r Top 'out/\(expected)'") == 0)
        }
        #expect(try scratch.names("out") == ["Top", "Top 2"])
        try scratch.shell("chmod -R u+w Top out")
    }

    @Test func keepsQuarantine() throws {
        var zip = HandmadeZip()
        zip.add("run", "x", mode: 0o100755)
        let archive = try scratch.file("q.zip", zip.data)
        try scratch.shell("xattr -w com.apple.quarantine '0083;00000000;Safari;' q.zip")
        let out = try Extractor.extract(archive, to: scratch.folder("out"))
        #expect(getxattr(out.path, "com.apple.quarantine", nil, 0, 0, 0) > 0)
    }

    @Test func cancellingLeavesNothing() throws {
        let root = try scratch.folder("in/C")
        _ = try scratch.file("in/C/big", Data(Sample.words.make(30_000_000, seed: 8)))
        let zip = try Compressor.compress([root], to: scratch.url)
        for delay in [0.0, 0.002, 0.01] {
            let job = Job()
            DispatchQueue.global().asyncAfter(deadline: .now() + delay) { job.cancel() }
            _ = try? Extractor.extract(zip, to: scratch.folder("x\(delay)"), job: job)
            #expect(try scratch.names("x\(delay)").filter { $0.hasPrefix(".") }.isEmpty)
            let second = Job()
            DispatchQueue.global().asyncAfter(deadline: .now() + delay) { second.cancel() }
            _ = try? Compressor.compress([root], to: scratch.folder("c\(delay)"), job: second)
            #expect(try scratch.names("c\(delay)").filter { $0.hasPrefix(".") }.isEmpty)
        }
    }

    /// So many files get more threads and memory, so this also covers larger files on that path.
    @Test func handlesMoreThan65535Files() throws {
        try scratch.shell("mkdir -p in/M && cd in/M && python3 -c 'for i in range(66000): open(str(i),\"w\").close()'")
        for (index, count) in [32769, 40001, 65537, 270_001, 1 << 20, 3_000_001].enumerated() {
            for sample in Sample.allCases {
                _ = try scratch.file("in/M/\(sample) \(count)", Data(sample.make(count, seed: UInt64(index))))
                _ = try scratch.file("in/M/z\(sample) \(count)", Data(Sample.words.make(70001, seed: 1) + sample.make(count, seed: 9)))
            }
        }
        let folder = scratch.url.appendingPathComponent("in/M")
        let zip = try Compressor.compress([folder], to: scratch.url), again = try Compressor.compress([folder], to: scratch.folder("b"))
        #expect(try Data(contentsOf: zip) == Data(contentsOf: again))
        #expect(try scratch.shell("unzip -tq M.zip") == 0)
        _ = try Extractor.extract(zip, to: scratch.folder("out"))
        #expect(try scratch.shell("diff -r in/M out/M") == 0)
    }
}
