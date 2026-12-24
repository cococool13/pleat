import AppKit
import PleatCore

if let status = CommandLineTool.run(CommandLine.arguments) { exit(status) }

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
