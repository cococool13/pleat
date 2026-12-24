import Darwin

/// What `pleat` in Terminal does. The benchmark runs it too.
public enum CommandLineTool {
    static let usage = """
    usage: pleat extract <archive> [folder]
           pleat compress <item>... [--to <folder>]
    """

    public static func run(_ arguments: [String]) -> Int32 {
        var rest = Array(arguments.dropFirst())
        let command = rest.isEmpty ? "" : rest.removeFirst()
        do {
            switch command {
            case "extract" where rest.count == 1 || rest.count == 2:
                let archive = absolute(rest[0])
                let folder = rest.count == 2 ? absolute(rest[1]) : parent(archive) ?? "/"
                let password = getenv("PLEAT_PASSWORD").map { String(cString: $0) }
                print(try Extractor.extract(archive, to: folder, password: password))
            case "compress" where !rest.isEmpty:
                var folder: String?
                if let flag = rest.firstIndex(of: "--to"), flag + 1 < rest.count {
                    folder = absolute(rest[flag + 1])
                    rest.removeSubrange(flag ... flag + 1)
                }
                print(try Compressor.compress(rest, to: folder))
            case "help", "--help", "-h":
                print(usage)
            default:
                fputs(usage + "\n", stderr)
                return 2
            }
            return 0
        } catch {
            fputs(((error as? PleatError)?.message ?? "\(error)") + "\n", stderr)
            return 1
        }
    }
}
