import AppKit
import TeccCore

/// `Tecc --self-test`: works Tecc's own test window through the real
/// controller and prints which kinds of action arrived.
///
/// It only acts while its window is in front, and stops at the first problem.
@MainActor
final class SelfTest: NSObject, NSApplicationDelegate {
    private struct Problem: Error {
        let text: String
        init(_ text: String) { self.text = text }
    }

    private nonisolated static let timeLimit = 60.0
    private static let title = "Tecc Self-Test"
    private static let pressName = "Press Here"

    private let controller = ControllerProcess()
    private let pressButton = NSButton(title: pressName, target: nil, action: nil)
    private let clickButton = NSButton(title: "Click Here", target: nil, action: nil)
    private let field = NSTextField(string: "")
    private let scrollView = NSTextView.scrollableTextView()
    private var window: NSWindow?
    private var presses = 0, clicks = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        // On another thread, so that it also ends a test that hangs. The
        // controller stops by itself once the app has gone.
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.timeLimit) {
            Self.report("stopped: it took longer than \(Int(Self.timeLimit)) seconds")
            _exit(1)
        }
        Task {
            var results: [String] = []
            var passed = false
            do {
                try await prepare()
                let client = try await controller.start()
                for (name, step) in steps {
                    do {
                        try await step(client)
                        results.append("\(name) ok")
                    } catch {
                        results.append("\(name) failed: \(Self.describe(error))")
                        throw error
                    }
                }
                passed = true
            } catch {
                if results.isEmpty { results.append("stopped: \(Self.describe(error))") }
            }
            controller.stopBeforeQuitting()
            Self.report(results.joined(separator: ", "))
            exit(passed ? 0 : 1)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.stopBeforeQuitting()
    }

    private var steps: [(String, (NOCAClient) async throws -> Void)] {
        [("press", press), ("type", type), ("click", click), ("scroll", scroll)]
    }

    // MARK: - Steps

    private func press(_ client: NOCAClient) async throws {
        try await act(client, until: { self.presses == 1 }) { state in
            let buttons = state.controls.filter { $0.name == Self.pressName && $0.actions.contains("press") }
            guard buttons.count == 1 else { throw Problem("the button was not found in the window") }
            return .press(ref: buttons[0].ref)
        }
    }

    private func type(_ client: NOCAClient) async throws {
        guard window?.makeFirstResponder(field) == true else { throw Problem("the field did not take the keyboard") }
        try await act(client, until: { self.field.currentEditor()?.string == "hello" }) { _ in .type("hello") }
    }

    private func click(_ client: NOCAClient) async throws {
        try await act(client, until: { self.clicks == 1 }) { _ in .click(try self.center(of: self.clickButton)) }
    }

    private func scroll(_ client: NOCAClient) async throws {
        let start = scrollView.contentView.bounds.minY
        try await act(client, until: { self.scrollView.contentView.bounds.minY > start }) { _ in
            .scroll(at: try self.center(of: self.scrollView), direction: .down, amount: 3)
        }
    }

    /// Looks, acts once, and waits for the window to show the effect.
    private func act(
        _ client: NOCAClient, until happened: () -> Bool, choose: (ScreenState) throws -> MacAction
    ) async throws {
        try checkInFront()
        let state = try await client.look()
        guard state.bundleID == Bundle.main.bundleIdentifier, state.windowTitle == Self.title else {
            throw Problem("the controller saw another window")
        }
        let action = try choose(state)
        try checkInFront()
        switch await client.perform(action, in: state) {
        case .done: break
        case .refused(let reason): throw Problem("refused, \(reason)")
        case .unknown: throw Problem("it is not known whether it happened")
        }
        guard try await wait(for: happened) else { throw Problem("nothing changed in the window") }
    }

    // MARK: - The window

    private func prepare() async throws {
        let missing = Permissions.current().missing
        guard missing.isEmpty else { throw Problem("Tecc is missing access: \(missing.joined(separator: ", "))") }

        pressButton.target = self
        pressButton.action = #selector(countPress)
        clickButton.target = self
        clickButton.action = #selector(countClick)
        (scrollView.documentView as? NSTextView)?.string = (1...200).map { "Line \($0)" }.joined(separator: "\n")
        (scrollView.documentView as? NSTextView)?.isEditable = false

        let stack = NSStackView(views: [pressButton, field, clickButton, scrollView])
        stack.orientation = .vertical
        stack.spacing = 16
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        field.widthAnchor.constraint(equalToConstant: 280).isActive = true
        scrollView.widthAnchor.constraint(equalToConstant: 280).isActive = true
        scrollView.heightAnchor.constraint(equalToConstant: 160).isActive = true

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 340), styleMask: [.titled],
            backing: .buffered, defer: false
        )
        window.title = Self.title
        window.isReleasedWhenClosed = false
        window.contentView = stack
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.window = window
        NSApp.activate()
        _ = try await wait(for: { self.isInFront })
        try checkInFront()
    }

    @objc private func countPress() { presses += 1 }
    @objc private func countClick() { clicks += 1 }

    private var isInFront: Bool { NSApp.isActive && window?.isKeyWindow == true }

    private func checkInFront() throws {
        guard isInFront else { throw Problem("Tecc's window is not in front") }
    }

    /// The middle of a view, measured as the controller does: from the top
    /// left corner of the main screen.
    private func center(of view: NSView) throws -> CGPoint {
        guard let window, let mainScreen = NSScreen.screens.first else { throw Problem("there is no window") }
        let frame = window.convertToScreen(view.convert(view.bounds, to: nil))
        return CGPoint(x: frame.midX, y: mainScreen.frame.maxY - frame.midY)
    }

    private func wait(for condition: () -> Bool) async throws -> Bool {
        for _ in 0..<60 {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    // MARK: - Reporting

    private static func describe(_ error: any Error) -> String {
        (error as? Problem)?.text ?? error.localizedDescription
    }

    private nonisolated static func report(_ line: String) {
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
    }
}
