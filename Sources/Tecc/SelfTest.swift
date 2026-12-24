import AppKit
import Synchronization
import TeccCore

/// `Tecc --self-test`: works Tecc's own test windows with real mouse and
/// keyboard events and prints which kinds of action arrived. Then a scripted model
/// does the same with whole requests, through the bar, the gate and the images
/// of the screen. These images do not leave the Mac.
///
/// It only acts while its window is in front, and stops at the first problem.
/// Leave the mouse alone meanwhile: Tecc gives way to it, as it should.
@MainActor
final class SelfTest: NSObject, NSApplicationDelegate, NSTextFieldDelegate {
    private struct Problem: Error {
        let text: String
        init(_ text: String) { self.text = text }
    }

    /// A target of its own, which knows where it was clicked.
    private final class Target: NSButton {
        private(set) var hit: CGPoint?

        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            let point = window.convertPoint(toScreen: event.locationInWindow)
            hit = Screens.flipped(CGRect(origin: point, size: .zero)).origin
        }
    }

    /// The model for the next request.
    private final class Script: Sendable { let model = Mutex<ScriptedModel?>(nil) }

    private nonisolated static let timeLimit = 120.0
    private nonisolated static let longestStop = 250.0
    private static let title = "Tecc Self-Test"
    private static let bundleID = Bundle.main.bundleIdentifier ?? ""
    private static let pressName = "Press Here"

    private let script = Script()
    private lazy var assistant = Assistant(.init(
        key: { "none" }, makeModel: { [script] _ in script.model.withLock { $0 } ?? ScriptedModel() }, worksOnTecc: true
    ))
    private let pressButton = NSButton(title: pressName, target: nil, action: nil)
    private let clickButton = NSButton(title: "Click Here", target: nil, action: nil)
    private let field = NSTextField(string: "")
    private let scrollView = NSTextView.scrollableTextView()
    private var window: NSWindow?
    private var presses = 0, clicks = 0
    private var skipped: [String] = []
    /// When the field changed, as system uptimes.
    private var changes: [TimeInterval] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        // On another thread, so that it also ends a test that hangs.
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.timeLimit) {
            Self.report("stopped: it took longer than \(Int(Self.timeLimit)) seconds")
            _exit(1)
        }
        Task {
            var results: [String] = []
            var passed = false
            do {
                try await prepare()
                // In the island around the camera, the bar would not have to move.
                assistant.bar.mayUseIsland = false
                let control = assistant.control
                for (name, step) in steps {
                    do {
                        try await step(control)
                        results.append(skipped.contains(name) ? "\(name) skipped" : "\(name) ok")
                    } catch {
                        results.append("\(name) failed: \(Self.describe(error))")
                        throw error
                    }
                }
                passed = true
            } catch {
                if results.isEmpty { results.append("stopped: \(Self.describe(error))") }
            }
            await assistant.quit()
            Self.report(results.joined(separator: ", "))
            exit(passed ? 0 : 1)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task {
            await assistant.quit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private var steps: [(String, (any MacControl) async throws -> Void)] {
        [
            ("press", press), ("type", type), ("click", click), ("scroll", scroll),
            ("click on the main display", { _ in try await self.clickOnDisplay(0) }),
            (Self.secondDisplay, { _ in try await self.clickOnDisplay(1) }),
            ("click under the bar", { _ in try await self.clickUnderBar() }),
            ("excluded window absent", { _ in try await self.leaveOutExcluded() }),
            ("quick stop", stop),
        ]
    }

    private static let secondDisplay = "click on the second display"

    // MARK: - Steps

    private func press(_ control: any MacControl) async throws {
        let point = try center(of: pressButton)
        // Also shows that Tecc reads the right names off the screen.
        let state = try await control.look(for: .click(point))
        guard let button = state.controls.last(where: { $0.actions.contains("press") }), button.name == Self.pressName else {
            let seen = state.controls.map { "\($0.role) “\($0.name)” \($0.actions.joined(separator: "/"))" }
            throw Problem("the button was not found in the window. Seen in “\(state.windowTitle)”: \(seen.joined(separator: ", "))")
        }
        try await act(control, .click(point)) { self.presses == 1 }
    }

    private func type(_ control: any MacControl) async throws {
        guard window?.makeFirstResponder(field) == true else { throw Problem("the field did not take the keyboard") }
        try await act(control, .type("hello")) { self.field.currentEditor()?.string == "hello" }
    }

    private func click(_ control: any MacControl) async throws {
        try await act(control, .click(try center(of: clickButton))) { self.clicks == 1 }
    }

    private func scroll(_ control: any MacControl) async throws {
        let start = scrollView.contentView.bounds.minY
        try await act(control, .scroll(at: try center(of: scrollView), direction: .down, amount: 300)) {
            self.scrollView.contentView.bounds.minY > start
        }
    }

    /// Looks, acts once, and waits for the window to show the effect.
    private func act(_ control: any MacControl, _ action: MacAction, until happened: () -> Bool) async throws {
        try checkInFront()
        let state = try await control.look(for: action)
        guard SelfTestChecks.isLook(state, atWindow: Self.title, of: Self.bundleID) else {
            throw Problem("the look was at another window")
        }
        try checkInFront()
        switch await control.perform(action, in: state) {
        case .done: break
        case .refused(let reason): throw Problem("refused, \(reason)")
        case .unknown: throw Problem("it is not known whether it happened")
        }
        guard try await wait(for: happened) else { throw Problem("nothing changed in the window") }
    }

    // MARK: - Whole requests

    private func clickOnDisplay(_ index: Int) async throws {
        let displays = Screens.displays()
        guard displays.indices.contains(index) else {
            skipped.append(Self.secondDisplay)
            return
        }
        let area = Screens.flipped(displays[index].frame)
        let (window, target) = makeTarget(around: CGPoint(x: area.midX + area.width / 5, y: area.midY + area.height / 5))
        defer { window.close() }
        try await request(target, in: window)
    }

    private func clickUnderBar() async throws {
        assistant.open()
        let bar = assistant.bar.frame
        let (window, target) = makeTarget(around: CGPoint(x: bar.midX, y: bar.midY))
        defer { window.close() }
        try await request(target, in: window)
        guard assistant.bar.frame != bar else { throw Problem("the bar did not move") }
    }

    /// Has the scripted model click the target, and checks where the click arrived.
    /// It also shows that Tecc does not give way to its own events.
    private func request(_ target: Target, in window: NSWindow) async throws {
        self.window?.orderOut(nil)
        // With its indicator, since images of the screen are taken.
        assistant.open()
        window.makeKeyAndOrderFront(nil)
        guard try await wait(for: { NSApp.isActive && window.isKeyWindow }) else { throw Problem("the target is not in front") }
        let center = Self.center(of: target, in: window)
        guard let display = ScreenGeometry.display(
            showing: Screens.flipped(window.frame), in: Screens.displays()
        )?.frame else { throw Problem("there is no display") }
        let click: ScriptedModel.Call = ("click", [
            "x": Int(((center.x - display.minX) / display.width * 1000).rounded()),
            "y": Int(((center.y - display.minY) / display.height * 1000).rounded()),
        ])
        let (control, title, bundleID) = (assistant.control, window.title, Self.bundleID)
        let model = ScriptedModel([click]) {
            guard let state = try? await control.look(for: nil) else { return false }
            return SelfTestChecks.isLook(state, atWindow: title, of: bundleID)
        }
        script.model.withLock { $0 = model }
        guard assistant.desk.send("Self-test") else { throw Problem("the request was not taken") }
        // The bar has given up the keyboard.
        window.makeKeyAndOrderFront(nil)
        await assistant.desk.waitForEnd(atMost: .seconds(25))
        if let problem = model.problem { throw Problem(problem) }
        switch assistant.latest {
        case .finished: break
        case .stopped(let reason): throw Problem("it was stopped (\(reason))")
        case .failed(let why): throw Problem(why)
        default: throw Problem("the request did not end")
        }
        guard !assistant.latch.isStopped else { throw Problem("Tecc's own events stopped it") }
        guard try await wait(for: { target.hit != nil }), let hit = target.hit else { throw Problem("no click arrived") }
        let distance = hypot(hit.x - center.x, hit.y - center.y)
        guard distance <= 4 else { throw Problem("the click was \(Int(distance.rounded())) points off") }
    }

    /// Tecc's own window stands in for one of an excluded app. It has to be in
    /// the image when Tecc is not excluded, or its absence would prove nothing.
    private func leaveOutExcluded() async throws {
        assistant.bar.hide()
        guard let area = NSScreen.screens.first?.visibleFrame else { throw Problem("there is no display") }
        let (window, target) = makeTarget(around: CGPoint(x: area.midX, y: area.midY))
        defer { window.close() }
        target.isHidden = true
        window.backgroundColor = NSColor(srgbRed: 1, green: 0, blue: 1, alpha: 1)
        window.makeKeyAndOrderFront(nil)
        guard try await wait(for: { NSApp.isActive && window.isKeyWindow }) else { throw Problem("the window is not in front") }
        try await Task.sleep(for: .milliseconds(300))
        let place = Self.center(of: target, in: window)
        let all = ActionGate.defaultExclusions
        guard try await isMagenta(at: place, excluding: all.subtracting(["local.tecc.app"])) else {
            throw Problem("the window was not in the image that should have it")
        }
        guard try await !isMagenta(at: place, excluding: all) else { throw Problem("the window was in the image") }
    }

    private func isMagenta(at place: CGPoint, excluding excluded: Set<String>) async throws -> Bool {
        guard case .shot(let shot) = await ScreenCapture(excluded: ExcludedApps(excluded)).capture(),
              let image = NSBitmapImageRep(data: shot.jpeg() ?? Data()) else { throw Problem("there was no image of the screen") }
        let frame = shot.display.frame
        guard let color = image.colorAt(
            x: Int((place.x - frame.minX) / frame.width * Double(image.pixelsWide)),
            y: Int((place.y - frame.minY) / frame.height * Double(image.pixelsHigh))
        )?.usingColorSpace(.sRGB) else { throw Problem("the image could not be read") }
        // Displays and JPEG change colours a little.
        return color.redComponent > 0.7 && color.greenComponent < 0.4 && color.blueComponent > 0.7
    }

    /// How long a long piece of typing goes on after a stop.
    private func stop(_ control: any MacControl) async throws {
        window?.makeKeyAndOrderFront(nil)
        guard try await wait(for: { self.isInFront }), window?.makeFirstResponder(field) == true else {
            throw Problem("the field did not take the keyboard")
        }
        let state = try await lookWhenReady(control)
        try checkInFront()
        let text = String(repeating: "stop test ", count: 500)
        changes = []
        assistant.latch.resumeByUser()
        let typing = Task.detached {
            let outcome = await control.perform(.type(text), in: state)
            return (outcome, ProcessInfo.processInfo.systemUptime)
        }
        guard try await wait(for: { !self.changes.isEmpty }) else {
            // Its answer says why. Stopped first, in case it is still going on.
            assistant.latch.stop(.button)
            throw Problem("nothing was typed: \(await typing.value.0)")
        }

        let stopped = ProcessInfo.processInfo.systemUptime
        assistant.latch.stop(.button)
        let (outcome, returned) = await typing.value
        // What was sent before the stop may still arrive.
        try await Task.sleep(for: .seconds(1))
        switch SelfTestChecks.stopResult(stopped: stopped, returned: returned, changes: changes, outcome: outcome) {
        case .invalid(let why): throw Problem(why)
        case .took(let milliseconds):
            Self.report("stop took \(Int(milliseconds.rounded())) ms")
            guard milliseconds <= Self.longestStop else { throw Problem("it took longer than \(Int(Self.longestStop)) ms") }
        }
    }

    /// A window that has just come back cannot be used at once. Types a word
    /// until it is not refused, and reports how long that took.
    private func lookWhenReady(_ control: any MacControl) async throws -> ScreenState {
        let start = ProcessInfo.processInfo.systemUptime
        var refusals = 0
        while true {
            try checkInFront()
            let state = try await control.look(for: nil)
            try checkInFront()
            let outcome = await control.perform(.type("ready"), in: state)
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            if outcome == .done {
                guard try await wait(for: { self.field.currentEditor()?.string.hasSuffix("ready") == true }) else {
                    throw Problem("the first word did not arrive")
                }
                Self.report("typing worked after \(Int((elapsed * 1000).rounded())) ms and \(refusals) refusals")
                return state
            }
            guard case .refused = outcome, elapsed < 3 else { throw Problem("nothing was typed: \(outcome)") }
            refusals += 1
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    func controlTextDidChange(_ notification: Notification) {
        changes.append(ProcessInfo.processInfo.systemUptime)
    }

    /// A small window with a target in its middle, there on the screen.
    private func makeTarget(around middle: CGPoint) -> (NSWindow, Target) {
        let target = Target(title: "Target", target: nil, action: nil)
        target.frame = NSRect(x: 100, y: 45, width: 100, height: 30)
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 120))
        content.addSubview(target)
        let window = NSWindow(contentRect: content.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.title = Self.title + " Target"
        window.isReleasedWhenClosed = false
        window.contentView = content
        window.setFrameOrigin(NSPoint(x: (middle.x - 150).rounded(), y: (middle.y - 60).rounded()))
        return (window, target)
    }

    // MARK: - The window

    private func prepare() async throws {
        let missing = Permissions.current().missingToStart
        guard missing.isEmpty else { throw Problem("Tecc is missing access: \(missing.joined(separator: ", "))") }

        field.delegate = self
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
        // The list of windows, which Tecc's looks go by, follows a little later.
        let place = try center(of: pressButton)
        guard try await wait(for: { Self.frontWindow(at: place) == window.windowNumber }) else {
            throw Problem("another window stays in front of Tecc's: \(Self.frontWindow(at: place).map(String.init) ?? "none")")
        }
    }

    private static func frontWindow(at place: CGPoint) -> Int? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[CFString: Any]] ?? []
        return list.first { info in
            guard info[kCGWindowLayer] as? Int == 0, let bounds = info[kCGWindowBounds] as? NSDictionary else { return false }
            return CGRect(dictionaryRepresentation: bounds)?.contains(place) == true
        }?[kCGWindowNumber] as? Int
    }

    @objc private func countPress() { presses += 1 }
    @objc private func countClick() { clicks += 1 }

    private var isInFront: Bool { NSApp.isActive && window?.isKeyWindow == true }

    private func checkInFront() throws {
        guard isInFront else { throw Problem("Tecc's window is not in front") }
    }

    /// The middle of a view, measured as macOS does for events: from the top
    /// left corner of the main screen.
    private func center(of view: NSView) throws -> CGPoint {
        guard let window else { throw Problem("there is no window") }
        return Self.center(of: view, in: window)
    }

    private static func center(of view: NSView, in window: NSWindow) -> CGPoint {
        let frame = Screens.flipped(window.convertToScreen(view.convert(view.bounds, to: nil)))
        return CGPoint(x: frame.midX, y: frame.midY)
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
