import AppKit
import PleatCore
import UniformTypeIdentifiers

/// The app's only window: a place to drop files that turns into the progress of the
/// current job. When Finder starts a job, it appears only if the job takes a moment.
@MainActor
final class MainWindow: NSObject, NSWindowDelegate {
    private enum State {
        case idle
        case working(name: String)
        case password(name: String, wrong: Bool)
        case failed(String)
    }

    private let start: ([URL]) -> Void
    private let window: NSWindow
    private let title = NSTextField(wrappingLabelWithString: "")
    private let progress = NSProgressIndicator()
    private let secret = NSSecureTextField()
    private let primary = NSButton()
    private let defaultApp = NSButton()

    private let undo = UndoManager()
    private var queue: [Work] = []
    /// Waiting for a password.
    private var pending: Work?
    private var current: (work: Work, job: Job)?
    private var timer: Timer?
    private var whenIdle: (() -> Void)?
    private var state = State.idle { didSet { render() } }
    /// Started by Finder: leave again when done instead of keeping a window around.
    private var quitsWhenDone = false

    var isBusy: Bool { current != nil }

    init(start: @escaping ([URL]) -> Void) {
        self.start = start
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 260), styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered, defer: true
        )
        super.init()
        window.title = "Pleat"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        window.setFrameAutosaveName("Main")

        title.alignment = .center
        title.font = .systemFont(ofSize: 17, weight: .medium)
        title.isSelectable = false
        title.maximumNumberOfLines = 3
        progress.isIndeterminate = false
        progress.maxValue = 1
        secret.placeholderString = "Password"
        secret.setAccessibilityLabel("Password")
        secret.target = self
        secret.action = #selector(act)
        primary.bezelStyle = .push
        primary.controlSize = .large
        primary.target = self
        primary.action = #selector(act)
        defaultApp.title = "Open Archives with Pleat"
        defaultApp.toolTip = "Makes Pleat the app that opens when you double-click an archive"
        defaultApp.bezelStyle = .push
        defaultApp.target = self
        defaultApp.action = #selector(becomeDefault)

        let stack = NSStackView(views: [title, progress, secret, primary, defaultApp])
        stack.orientation = .vertical
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        let drop = DropView { [weak self] in self?.start($0) }
        drop.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: drop.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: drop.centerYAnchor),
            stack.widthAnchor.constraint(equalToConstant: 340),
            title.widthAnchor.constraint(equalTo: stack.widthAnchor),
            progress.widthAnchor.constraint(equalToConstant: 260),
            secret.widthAnchor.constraint(equalToConstant: 260),
        ])
        window.contentView = drop
        render()
    }

    func show() {
        quitsWhenDone = false
        present()
    }

    private func present() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func choose() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        guard panel.runModal() == .OK else { return }
        start(panel.urls)
    }

    // MARK: Jobs

    func run(_ work: [Work]) {
        if !window.isVisible, current == nil { quitsWhenDone = true }
        queue += work
        if case .password = state { return }
        next()
    }

    func cancel(then done: @escaping () -> Void) {
        queue.removeAll()
        whenIdle = done
        current?.job.cancel()
    }

    private func next() {
        guard current == nil else { return }
        guard !queue.isEmpty else { return finishAll() }
        begin(queue.removeFirst(), password: nil)
    }

    private func begin(_ work: Work, password: String?) {
        let job = Job()
        current = (work, job)
        progress.doubleValue = 0
        state = .working(name: work.name)
        let started = Date()
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.progress.doubleValue = job.fraction
                // Most jobs are over before a window could be read.
                if !self.window.isVisible, Date().timeIntervalSince(started) > 0.6 { self.present() }
            }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try work.run(password: password, job: job) }
            DispatchQueue.main.async { self.finished(work, result, hadPassword: password != nil) }
        }
    }

    private func finished(_ work: Work, _ result: Result<URL, any Error>, hadPassword: Bool) {
        timer?.invalidate()
        current = nil
        if let whenIdle { return whenIdle() }
        switch result {
        case let .success(url):
            registerUndo(work, url)
            NSWorkspace.shared.activateFileViewerSelecting([url])
            state = .idle
            next()
        case let .failure(error):
            switch error as? PleatError {
            case .cancelled:
                state = .idle
                next()
            case .needsPassword, .wrongPassword:
                pending = work
                state = .password(name: work.name, wrong: hadPassword)
                present()
                window.makeFirstResponder(secret)
            default:
                state = .failed("\(work.name)\n" + ((error as? PleatError)?.message ?? error.localizedDescription))
                present()
            }
        }
    }

    func windowWillReturnUndoManager(_: NSWindow) -> UndoManager? { undo }

    private func finishAll() {
        if quitsWhenDone { NSApp.terminate(nil) }
    }

    private func registerUndo(_ work: Work, _ url: URL) {
        undo.registerUndo(withTarget: self) { _ in
            NSWorkspace.shared.recycle([url])
        }
        undo.setActionName(work.undoName)
    }

    // MARK: Actions

    @objc private func act() {
        switch state {
        case .idle: choose()
        case .working: current?.job.cancel()
        case .password:
            guard let work = pending, !secret.stringValue.isEmpty else { return }
            let password = secret.stringValue
            secret.stringValue = ""
            pending = nil
            begin(work, password: password)
        case .failed:
            state = .idle
            next()
        }
    }

    func windowShouldClose(_: NSWindow) -> Bool {
        queue.removeAll()
        pending = nil
        current?.job.cancel()
        if current == nil { state = .idle }
        return true
    }

    // MARK: Appearance

    private func render() {
        progress.isHidden = true
        secret.isHidden = true
        defaultApp.isHidden = true
        primary.keyEquivalent = "\r"
        title.lineBreakMode = .byWordWrapping
        switch state {
        case .idle:
            title.stringValue = "Drop files to compress or extract"
            primary.title = "Choose Files…"
            defaultApp.isHidden = isDefault
        case let .working(name):
            title.lineBreakMode = .byTruncatingMiddle
            title.stringValue = name
            progress.isHidden = false
            primary.title = "Cancel"
            primary.keyEquivalent = "\u{1b}"
        case let .password(name, wrong):
            title.stringValue = wrong ? "Wrong password for “\(name)”" : "Password for “\(name)”"
            secret.isHidden = false
            primary.title = "Extract"
        case let .failed(message):
            title.stringValue = message
            primary.title = "OK"
        }
    }

    // MARK: Default app

    private static let types = [
        "public.zip-archive", "org.gnu.gnu-zip-archive", "org.gnu.gnu-zip-tar-archive", "public.tar-archive",
        "public.bzip2-archive", "org.tukaani.xz-archive", "org.7-zip.7-zip-archive", "com.rarlab.rar-archive",
    ]

    private var isDefault: Bool {
        NSWorkspace.shared.urlForApplication(toOpen: .zip)?.standardizedFileURL == Bundle.main.bundleURL.standardizedFileURL
    }

    @objc private func becomeDefault() {
        Task {
            for type in Self.types.compactMap({ UTType($0) }) {
                try? await NSWorkspace.shared.setDefaultApplication(at: Bundle.main.bundleURL, toOpen: type)
            }
            render()
        }
    }
}

/// Accepts files anywhere in the window.
private final class DropView: NSView {
    private let drop: ([URL]) -> Void
    private var isTarget = false { didSet { needsDisplay = true } }

    init(drop: @escaping ([URL]) -> Void) {
        self.drop = drop
        super.init(frame: .zero)
        registerForDraggedTypes([.fileURL])
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    override func draw(_: NSRect) {
        guard isTarget else { return }
        NSColor.controlAccentColor.withAlphaComponent(0.15).setFill()
        bounds.fill()
    }

    private func urls(_ info: any NSDraggingInfo) -> [URL] {
        info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    override func draggingEntered(_ info: any NSDraggingInfo) -> NSDragOperation {
        isTarget = !urls(info).isEmpty
        return isTarget ? .copy : []
    }

    override func draggingExited(_: (any NSDraggingInfo)?) { isTarget = false }

    override func performDragOperation(_ info: any NSDraggingInfo) -> Bool {
        isTarget = false
        let files = urls(info)
        // Let Finder finish the drag before the work starts.
        DispatchQueue.main.async { [drop] in drop(files) }
        return !files.isEmpty
    }
}
