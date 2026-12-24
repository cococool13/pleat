import Foundation
import PleatCore

// pleat extract <archive> [folder]
// pleat compress <item>... [--to folder]
var arguments = Array(CommandLine.arguments.dropFirst())
func stop(_ text: String) -> Never {
    FileHandle.standardError.write(Data((text + "\n").utf8))
    exit(1)
}

let usage = "usage: pleat extract <archive> [folder]\n       pleat compress <item>... [--to <folder>]"
guard arguments.count >= 2 else { stop(usage) }
let command = arguments.removeFirst()
do {
    switch command {
    case "extract":
        let archive = URL(fileURLWithPath: arguments[0])
        let folder = arguments.count > 1 ? URL(fileURLWithPath: arguments[1]) : archive.deletingLastPathComponent()
        print(try Extractor.extract(archive, to: folder, password: ProcessInfo.processInfo.environment["PLEAT_PASSWORD"]).path)
    case "compress":
        var folder: URL?
        if let flag = arguments.firstIndex(of: "--to"), flag + 1 < arguments.count {
            folder = URL(fileURLWithPath: arguments[flag + 1])
            arguments.removeSubrange(flag ... flag + 1)
        }
        print(try Compressor.compress(arguments.map { URL(fileURLWithPath: $0) }, to: folder).path)
    default: stop(usage)
    }
} catch let error as PleatError {
    stop(error.message)
}
