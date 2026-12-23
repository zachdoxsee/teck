import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let requestButton = NSButton(title: "Request Access", target: nil, action: nil)
    private var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        requestButton.target = self
        requestButton.action = #selector(requestAccess)

        let stack = NSStackView(views: [statusLabel, requestButton])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 180),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Tecc"
        window.isReleasedWhenClosed = false
        window.contentView = stack
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.window = window

        refresh()
        NSApp.activate()
    }

    // Access is usually granted in System Settings, so re-check on return.
    func applicationDidBecomeActive(_ notification: Notification) {
        refresh()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    @objc private func requestAccess() {
        Permissions.requestMissing()
        refresh()
    }

    private func refresh() {
        let missing = Permissions.current().missing
        statusLabel.stringValue = missing.isEmpty
            ? "Tecc has all the access it needs."
            : "Tecc is missing access:\n" + missing.map { "• \($0)" }.joined(separator: "\n")
        requestButton.isHidden = missing.isEmpty
    }
}

/// The menu bar with Quit, so that Command-Q works.
@MainActor
func makeMainMenu() -> NSMenu {
    let appMenu = NSMenu()
    appMenu.addItem(withTitle: "Quit Tecc", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    let appItem = NSMenuItem()
    appItem.submenu = appMenu
    let menu = NSMenu()
    menu.addItem(appItem)
    return menu
}

let app = NSApplication.shared
let delegate: any NSApplicationDelegate = CommandLine.arguments.contains("--self-test") ? SelfTest() : AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.mainMenu = makeMainMenu()
app.run()
