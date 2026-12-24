import Foundation

/// The app's own binary doubles as a command-line tool, which is also what the
/// benchmark runs.
public enum CommandLineTool {
    static let usage = """
    usage: Pleat extract <archive> [folder]
           Pleat compress <item>... [--to <folder>]
    """

    /// Returns nil when the arguments are not a command, so the app should start.
    public static func run(_ arguments: [String]) -> Int32? {
        var rest = Array(arguments.dropFirst())
        guard let command = rest.first, ["extract", "compress", "help", "--help", "-h"].contains(command) else { return nil }
        rest.removeFirst()
        do {
            switch command {
            case "extract" where rest.count == 1 || rest.count == 2:
                let archive = URL(fileURLWithPath: rest[0])
                let folder = rest.count == 2 ? URL(fileURLWithPath: rest[1]) : archive.deletingLastPathComponent()
                let password = ProcessInfo.processInfo.environment["PLEAT_PASSWORD"]
                print(try Extractor.extract(archive, to: folder, password: password).path)
            case "compress" where !rest.isEmpty:
                var folder: URL?
                if let flag = rest.firstIndex(of: "--to"), flag + 1 < rest.count {
                    folder = URL(fileURLWithPath: rest[flag + 1])
                    rest.removeSubrange(flag ... flag + 1)
                }
                print(try Compressor.compress(rest.map { URL(fileURLWithPath: $0) }, to: folder).path)
            case "extract", "compress":
                FileHandle.standardError.write(Data((usage + "\n").utf8))
                return 2
            default:
                print(usage)
            }
            return 0
        } catch {
            let text = (error as? PleatError)?.message ?? error.localizedDescription
            FileHandle.standardError.write(Data((text + "\n").utf8))
            return 1
        }
    }
}
