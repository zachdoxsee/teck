import AppKit
import TeccCore

/// The app: its window with what Tecc needs, and the way to the bar.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let assistant = Assistant()
    private lazy var hotKey = HotKey(
        onPress: { [unowned self] in assistant.voice.press(at: $0) },
        onRelease: { [unowned self] in assistant.voice.release(at: $0) }
    )
    private lazy var setupView = SetupView(store: { LoginKeychain(provider: $0) }, speech: assistant.voice.speech)
    private var window: NSWindow?
    /// Only when Option-Space cannot be used.
    private var statusItem: NSStatusItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let hasHotKey = hotKey.register()
        if !hasHotKey { addStatusItem() }
        setupView.showHotKey(isWorking: hasHotKey)

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: setupView.fittingSize),
            styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false
        )
        window.title = "Tecc"
        window.isReleasedWhenClosed = false
        window.contentView = setupView
        window.delegate = self
        window.center()
        self.window = window
        showWindow()
        assistant.restoreMicrophone()
    }

    func windowWillClose(_ notification: Notification) { setupView.clearKey() }

    // Access is usually granted in System Settings, so re-check on return.
    func applicationDidBecomeActive(_ notification: Notification) { setupView.refresh() }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showWindow()
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task {
            await assistant.quit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func showWindow() {
        setupView.refresh()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    /// In the menu bar, so that using it leaves the front app in front.
    private func addStatusItem() {
        let menu = NSMenu()
        menu.addItem(withTitle: "Open Tecc's Bar", action: #selector(openBar), keyEquivalent: "").target = self
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "Tecc"
        item.menu = menu
        statusItem = item
    }

    @objc private func openBar() { assistant.open() }
}

/// The content of Tecc's window: access, the key and how to open the bar.
final class SetupView: NSStackView {
    private let access = NSTextField(wrappingLabelWithString: "")
    private let hotKey = NSTextField(wrappingLabelWithString: "")
    private let keyView: KeyView
    private let speechView: SpeechModelView
    private lazy var request = NSButton(title: "Request Access", target: self, action: #selector(requestAccess))

    init(store: @escaping (ModelProvider) -> any KeyStore, speech: SpeechModel) {
        speechView = SpeechModelView(speech: speech)
        keyView = KeyView(store: store)
        super.init(frame: .zero)
        for view in [hotKey, access, request, speechView, keyView] { addArrangedSubview(view) }
        orientation = .vertical
        alignment = .leading
        spacing = 16
        edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        for label in [access, hotKey] { label.preferredMaxLayoutWidth = 380 }
        widthAnchor.constraint(equalToConstant: 420).isActive = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func showHotKey(isWorking: Bool) {
        hotKey.stringValue = isWorking
            ? "Press Option-Space in any app and type what Tecc should do, or hold it and say it. The microphone button in the bar keeps listening without the key."
            : "Another app uses Option-Space. Open the bar with “Tecc” in the menu bar instead."
    }

    func refresh() {
        let status = Permissions.current()
        access.stringValue = if let help = status.help {
            "Tecc is missing access:\n" + status.missing.map { "• \($0)" }.joined(separator: "\n") + "\n\n" + help
        } else {
            "Tecc has all the access it needs."
        }
        request.isHidden = status.help == nil
        keyView.refresh()
        speechView.refresh()
    }

    func clearKey() { keyView.clear() }

    @objc private func requestAccess() {
        Permissions.requestMissing()
        refresh()
    }
}
