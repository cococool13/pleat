import AppKit
import PleatCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private lazy var window = MainWindow(start: { [weak self] in self?.start($0) })
    private var openedFiles = false

    func applicationWillFinishLaunching(_: Notification) {
        NSApp.mainMenu = Menu.make()
        NSApp.servicesProvider = self
    }

    func applicationDidFinishLaunching(_: Notification) {
        if !openedFiles { window.show() }
    }

    /// Finder double-click, "Open With", or a drop on the Dock icon.
    func application(_: NSApplication, open urls: [URL]) {
        openedFiles = true
        start(urls)
    }

    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows visible: Bool) -> Bool {
        if !visible { window.show() }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool { !window.isBusy }

    func applicationShouldTerminate(_: NSApplication) -> NSApplication.TerminateReply {
        // Cancelling removes the unfinished files, so let that happen first.
        guard window.isBusy else { return .terminateNow }
        window.cancel { NSApp.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }

    /// The "Compress with Pleat" service in Finder's context menu.
    @objc func compress(_ pasteboard: NSPasteboard, userData _: String, error _: AutoreleasingUnsafeMutablePointer<NSString>) {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        openedFiles = true
        window.run([.compress(urls)])
    }

    private func start(_ urls: [URL]) {
        window.run(Work.plan(urls))
    }

    @objc func openDocument(_: Any?) { window.choose() }

    @objc func showUpdates(_: Any?) {
        NSWorkspace.shared.open(URL(string: "https://github.com/cococool13/pleat/releases/latest")!)
    }
}

enum Work {
    case extract(URL)
    case compress([URL])

    /// Archives are unpacked. Anything else, or a mix, is packed into one ZIP.
    static func plan(_ urls: [URL]) -> [Work] {
        if urls.isEmpty { return [] }
        return urls.allSatisfy(isArchive) ? urls.map(Work.extract) : [.compress(urls)]
    }

    private static let extensions: Set = [
        "zip", "gz", "tgz", "tar", "bz2", "tbz", "tbz2", "xz", "txz", "lzma", "z", "7z", "rar", "cab", "lha", "lzh", "cpio", "xar",
    ]

    static func isArchive(_ url: URL) -> Bool {
        !url.hasDirectoryPath && extensions.contains(url.pathExtension.lowercased())
    }

    var name: String {
        switch self {
        case let .extract(url): url.lastPathComponent
        case let .compress(urls): urls.count == 1 ? urls[0].lastPathComponent : "\(urls.count) items"
        }
    }

    var undoName: String {
        switch self {
        case .extract: "Extract"
        case .compress: "Compress"
        }
    }

    func run(password: String?, job: Job) throws -> URL {
        switch self {
        case let .extract(url): try URL(fileURLWithPath: Extractor.extract(
            url.path, to: url.deletingLastPathComponent().path, password: password, job: job
        ))
        case let .compress(urls): try URL(fileURLWithPath: Compressor.compress(urls.map(\.path), job: job))
        }
    }
}
