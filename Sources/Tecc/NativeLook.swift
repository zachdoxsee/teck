import AppKit
import ApplicationServices
import TeccCore

/// Reads from macOS what a click or a key would reach. Changes nothing, except
/// that it asks Electron apps to describe their windows.
struct NativeLook: ScreenReader {
    let excluded: ExcludedApps

    init(excluded: ExcludedApps) { self.excluded = excluded }

    func read(at point: CGPoint?) async throws -> ScreenState {
        let found = if let point { try await click(at: point) } else { try await keyboard() }
        return found ?? ScreenState(stateID: "", bundleID: "", appName: "", windowTitle: "", controls: [], isComplete: false)
    }

    func typingApp() async -> String? {
        // A wrong guess only means that nothing is typed before another look.
        let owner = try? await Self.keyboardOwner()
        guard let pid = owner ?? NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
        let id = Self.bundleID(pid)
        if !excluded.contains(id), pid != getpid() {
            // Electron apps say nothing about their windows until asked. Early,
            // because the first look may still find an empty window.
            AXUIElementSetAttributeValue(Self.app(pid), "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }
        return id.isEmpty ? nil : id
    }

    // MARK: - At a point

    private func click(at point: CGPoint) async throws -> ScreenState? {
        let windows = Self.windows(at: point)
        // The menu bar is no app's window; its menus are the front app's.
        if windows.contains(where: { $0.isSystem && $0.layer == CGWindowLevelForKey(.mainMenuWindow) }),
           let front = NSWorkspace.shared.frontmostApplication?.processIdentifier {
            if excluded.contains(Self.bundleID(front)) { return Self.empty(front) }
            if let state = try await Self.hit(front, at: point, title: "") { return state }
        }
        for window in windows where !window.isSystem {
            // Tecc's own bar, card and pointer make way for the click.
            if window.pid == getpid(), window.layer > 0 { continue }
            if excluded.contains(Self.bundleID(window.pid)) { return Self.empty(window.pid) }
            if let state = try await Self.hit(window.pid, at: point, title: window.title) { return state }
            // Layers above hold large empty windows, such as the Dock's, which
            // let clicks through. An app's window does not.
            if window.layer == 0 { return Self.empty(window.pid, title: window.title) }
        }
        return nil
    }

    private struct Window {
        let pid: pid_t, layer: CGWindowLevel, title: String, isSystem: Bool
    }

    /// Front to back.
    private static func windows(at point: CGPoint) -> [Window] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[CFString: Any]] ?? []
        return list.compactMap { info in
            guard let bounds = info[kCGWindowBounds] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds), frame.contains(point),
                  (info[kCGWindowAlpha] as? Double ?? 1) > 0, let pid = info[kCGWindowOwnerPID] as? pid_t
            else { return nil }
            return Window(
                pid: pid, layer: info[kCGWindowLayer] as? CGWindowLevel ?? 0,
                title: info[kCGWindowName] as? String ?? "",
                isSystem: info[kCGWindowOwnerName] as? String == "Window Server"
            )
        }
    }

    /// Nil if the app has nothing there. Throws if it does not answer in time.
    private static func hit(_ pid: pid_t, at point: CGPoint, title: String) async throws -> ScreenState? {
        try await onItsThread(pid) {
            let budget = Budget(), app = Self.app(pid)
            var found: AXUIElement?
            budget.ask { AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &found) }
            guard let found else { return try budget.nothing() }
            let target = Node(found, budget)
            guard target.role != kAXApplicationRole, target.frame?.contains(point) == true else {
                return try budget.nothing()
            }
            var outer: [Node] = []
            // A picture or text can be pressed too, but means the button around it.
            while outer.count < 12, let last = Optional(outer.last ?? target),
                  !last.isPressable || ["AXImage", "AXStaticText"].contains(last.role),
                  let parent = last.node(kAXParentAttribute), !parent.isWindow, parent.role != kAXApplicationRole {
                outer.append(parent)
            }
            // "Paste" in a menu or a toolbar acts on the selected control.
            let focus = Node(app, budget).node(kAXFocusedUIElementAttribute)
            return try state(
                pid, title: target.windowTitle ?? title, first: outer.reversed(), target: target, focus: focus,
                isComplete: !target.isWindow && !["AXWebArea", "AXScrollArea", "AXUnknown"].contains(target.role)
            )
        }
    }

    // MARK: - Where the keyboard is

    /// Throws when macOS does not say in time: another app than the front one can
    /// have the keyboard, such as Spotlight.
    private static func keyboardOwner() async throws -> pid_t? {
        let budget = Budget(), system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, Budget.patience)
        var pid: pid_t = 0
        if let app = Node(system, budget).element(kAXFocusedApplicationAttribute),
           AXUIElementGetPid(app, &pid) == .success, pid != 0 { return pid }
        _ = try budget.nothing()
        return NSWorkspace.shared.frontmostApplication?.processIdentifier
    }

    private func keyboard() async throws -> ScreenState? {
        guard let pid = try await Self.keyboardOwner() else { return nil }
        if excluded.contains(Self.bundleID(pid)) { return Self.empty(pid) }
        return try await Self.onItsThread(pid) {
            let budget = Budget(), app = Node(Self.app(pid), budget)
            let focus = app.node(kAXFocusedUIElementAttribute)
            // Some apps name the window under a sheet as the focused one. Return
            // goes to the sheet that the selected control is on.
            let window = focus?.sheet ?? app.node(kAXFocusedWindowAttribute)
            let title = (window ?? focus)?.windowTitle ?? ""
            let standard = window?.node(kAXDefaultButtonAttribute)
            var first = [window].compactMap { $0 }.filter { ["sheet", "dialog"].contains($0.roleName) }
            // Return can press it with nothing selected, too.
            guard let target = focus ?? standard else {
                return try budget.nothing() ?? Self.empty(pid, title: title)
            }
            first += [standard].compactMap { $0 }.filter { $0 != target }
            return try Self.state(
                pid, title: title, first: first, target: target, focus: focus, standard: standard,
                isComplete: focus?.isWindow == false
            )
        }
    }

    // MARK: - Describing

    /// - Parameters:
    ///   - first: what else counts, parents before children.
    ///   - target: goes last.
    ///   - standard: the button that Return presses.
    private static func state(
        _ pid: pid_t, title: String, first: [Node], target: Node, focus: Node?, standard: Node? = nil, isComplete: Bool
    ) throws -> ScreenState {
        var nodes = first
        func add(_ node: Node) { if node != target, !nodes.contains(node) { nodes.append(node) } }
        // What is inside says what a button, link or area without a name does.
        for node in first + [target] where node.isPressable && node.name.isEmpty { node.inside.forEach(add) }
        if let focus { add(focus) }
        nodes.append(target)
        let controls = nodes.enumerated().map { $1.control(ref: "n\($0)", isFocused: $1 == focus, isDefault: $1 == standard) }
        // A missing button would not show.
        if target.budget.isSpent { throw Incomplete() }
        return ScreenState(
            stateID: "", bundleID: bundleID(pid), appName: name(pid), windowTitle: title, controls: controls,
            isComplete: isComplete
        )
    }

    struct Incomplete: Error {}

    private static func empty(_ pid: pid_t, title: String = "") -> ScreenState {
        ScreenState(
            stateID: "", bundleID: bundleID(pid), appName: name(pid), windowTitle: title, controls: [], isComplete: false
        )
    }

    private static func bundleID(_ pid: pid_t) -> String {
        NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
    }

    private static func name(_ pid: pid_t) -> String {
        NSRunningApplication(processIdentifier: pid)?.localizedName ?? ""
    }

    private static func app(_ pid: pid_t) -> AXUIElement {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, Budget.patience)
        return app
    }

    /// Questions about Tecc's own windows are answered by AppKit on the calling
    /// thread, so they have to come from the main one. Any other app could hold
    /// that up.
    private static func onItsThread(
        _ pid: pid_t, _ read: @Sendable () throws -> ScreenState?
    ) async throws -> ScreenState? {
        if pid == getpid() { return try await MainActor.run { try read() } }
        return try await elsewhere(read)
    }

    @concurrent private static func elsewhere(_ read: @Sendable () throws -> ScreenState?) async throws -> ScreenState? {
        try read()
    }
}

/// How long one read may take in all. After that, or when an app does not
/// answer, nothing more is asked.
private final class Budget {
    static let patience: Float = 0.25
    private let start = ContinuousClock.now
    private var hasAnswer = false, isSilent = false
    private var time: Duration { ContinuousClock.now - start }
    var isSpent: Bool { isSilent || time > .seconds(1) }
    /// What is inside a large area may take only a part of it.
    var isHalfSpent: Bool { isSilent || time > .milliseconds(500) }

    /// Asks an app something. False if that brought nothing.
    @discardableResult func ask(_ question: () -> AXError) -> Bool {
        guard !isSpent else { return false }
        let before = time, error = question()
        if error == .cannotComplete {
            // An app that cannot be asked at all says so at once. It would never
            // answer, so that must not count as one that is only slow.
            if hasAnswer || time - before > .seconds(Double(Self.patience) / 2) { isSilent = true }
        } else {
            hasAnswer = true
        }
        return error == .success
    }

    /// Nil, but only if the app really had the time to say so.
    func nothing() throws -> ScreenState? {
        if isSpent { throw NativeLook.Incomplete() }
        return nil
    }
}

/// One element, with the questions Tecc asks about it.
private struct Node: Equatable {
    /// What most questions are about, asked for in one go because each one takes
    /// a trip to the app, and only once.
    private final class Facts {
        var values: [String: CFTypeRef]?
        var canPress: Bool?
    }
    private static let common = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute,
        kAXHelpAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXEnabledAttribute,
    ]

    let element: AXUIElement
    let budget: Budget
    private let facts = Facts()

    init(_ element: AXUIElement, _ budget: Budget) {
        AXUIElementSetMessagingTimeout(element, Budget.patience)
        self.element = element
        self.budget = budget
    }

    var role: String { text(kAXRoleAttribute) }
    var subrole: String { text(kAXSubroleAttribute) }

    static func == (one: Node, other: Node) -> Bool { CFEqual(one.element, other.element) }

    var isWindow: Bool { [kAXWindowRole, kAXSheetRole, "AXDialog"].contains(role) }

    /// The title of the window it is in. A sheet belongs to the window it is on.
    var windowTitle: String? {
        var node = isWindow ? self : self.node(kAXWindowAttribute)
        for _ in 0..<4 {
            guard let window = node else { return nil }
            let title = window.text(kAXTitleAttribute)
            if window.role == kAXWindowRole, !title.isEmpty { return title }
            node = window.node(kAXParentAttribute)
        }
        return nil
    }

    /// The sheet or dialog it is on, if any.
    var sheet: Node? {
        var top = isWindow ? self : node(kAXTopLevelUIElementAttribute)
        if top == nil {
            var outer = node(kAXParentAttribute)
            for _ in 0..<20 {
                guard let next = outer, !next.isWindow else { break }
                outer = next.node(kAXParentAttribute)
            }
            top = outer
        }
        return top.flatMap { ["sheet", "dialog"].contains($0.roleName) ? $0 : nil }
    }

    /// What it holds, parents first. Only the nearest, so that a large area on a
    /// web page does not take all of the time.
    var inside: [Node] {
        var found: [Node] = [], level = children
        for _ in 0..<4 where !level.isEmpty {
            var next: [Node] = []
            for node in level {
                guard found.count < 30, !budget.isHalfSpent else { return found }
                found.append(node)
                next += node.children
            }
            level = next
        }
        return found
    }

    private var children: [Node] {
        (value(kAXChildrenAttribute) as? [AXUIElement] ?? []).prefix(30).map { Node($0, budget) }
    }

    var isPressable: Bool { role == kAXButtonRole || role == "AXLink" || (!isWindow && canPress) }

    private var canPress: Bool {
        if let known = facts.canPress { return known }
        var names: CFArray?
        budget.ask { AXUIElementCopyActionNames(element, &names) }
        let canPress = (names as? [String])?.contains(kAXPressAction) ?? false
        facts.canPress = canPress
        return canPress
    }

    var frame: CGRect? {
        var origin = CGPoint.zero, size = CGSize.zero
        guard let position = value(kAXPositionAttribute), CFGetTypeID(position) == AXValueGetTypeID(),
              let extent = value(kAXSizeAttribute), CFGetTypeID(extent) == AXValueGetTypeID(),
              AXValueGetValue(position as! AXValue, .cgPoint, &origin),
              AXValueGetValue(extent as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }

    /// What the control is called. Never what the user wrote in a field, and
    /// never a name taken from a picture inside it.
    var name: String {
        let title = text(kAXTitleAttribute)
        if !title.isEmpty { return title }
        let closing = [kAXCloseButtonSubrole, kAXMinimizeButtonSubrole, kAXZoomButtonSubrole, "AXFullScreenButton"]
        if closing.contains(subrole) { return "Window button" }
        if role == kAXStaticTextRole { return text(kAXValueAttribute) }
        for attribute in [kAXDescriptionAttribute, kAXPlaceholderValueAttribute] {
            let text = self.text(attribute)
            if !text.isEmpty { return text }
        }
        if let label = node(kAXTitleUIElementAttribute) {
            let text = label.text(kAXValueAttribute)
            if !text.isEmpty { return text }
        }
        return text(kAXHelpAttribute)
    }

    func control(ref: String, isFocused: Bool, isDefault: Bool) -> Control {
        var actions: Set<String> = canPress ? ["press"] : []
        let takesText = ["AXTextField", "AXTextArea", "AXComboBox", "AXWebArea"].contains(role)
        if takesText, isSettable(kAXValueAttribute) || isSettable(kAXSelectedTextAttribute) { actions.insert("set_text") }
        return Control(
            ref: ref, role: roleName, name: String(name.prefix(300)), actions: actions,
            bounds: frame, protected: [role, subrole].contains(kAXSecureTextFieldSubrole),
            enabled: value(kAXEnabledAttribute) as? Bool ?? true, focused: isFocused, isDefault: isDefault
        )
    }

    func element(_ attribute: String) -> AXUIElement? {
        guard let found = value(attribute), CFGetTypeID(found) == AXUIElementGetTypeID() else { return nil }
        return (found as! AXUIElement)
    }

    func node(_ attribute: String) -> Node? { element(attribute).map { Node($0, budget) } }

    private func value(_ attribute: String) -> CFTypeRef? {
        if Self.common.contains(attribute) { return commonValues[attribute] }
        var found: CFTypeRef?
        return budget.ask { AXUIElementCopyAttributeValue(element, attribute as CFString, &found) } ? found : nil
    }

    private var commonValues: [String: CFTypeRef] {
        if let known = facts.values { return known }
        var list: CFArray?
        budget.ask { AXUIElementCopyMultipleAttributeValues(element, Self.common as CFArray, [], &list) }
        var values: [String: CFTypeRef] = [:]
        // Where there is no value, an error stands in its place.
        for (attribute, value) in zip(Self.common, list as? [CFTypeRef] ?? []) {
            var error = AXError.success
            if CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetValue(value as! AXValue, .axError, &error) {
                if error == .cannotComplete { budget.ask { error } }
            } else {
                values[attribute] = value
            }
        }
        facts.values = values
        return values
    }

    private func text(_ attribute: String) -> String { value(attribute) as? String ?? "" }

    private func isSettable(_ attribute: String) -> Bool {
        var answer = DarwinBoolean(false)
        return budget.ask { AXUIElementIsAttributeSettable(element, attribute as CFString, &answer) } && answer.boolValue
    }

    /// The names `RiskPolicy` knows, which are those of the NOCA controller.
    var roleName: String {
        switch subrole {
        case "AXDialog", "AXSystemDialog": return "dialog"
        case "AXSwitch", "AXToggle": return "switch"
        case "AXTabButton": return "tab"
        default: break
        }
        return switch role {
        case "AXTextField", kAXSecureTextFieldSubrole: "textbox"
        case "AXTextArea": "textarea"
        case "AXStaticText": "text"
        case "AXCheckBox": "checkbox"
        case "AXMenuBarItem": "menu_item"
        case "AXPopUpButton", "AXComboBox": "combobox"
        case "AXOutline": "tree"
        case "AXDisclosureTriangle": "tree_item"
        case "AXTabGroup": "tab_list"
        case "AXScrollBar": "scrollbar"
        case "AXIncrementor": "spinbutton"
        case "AXProgressIndicator": "progressbar"
        default: Self.snakeCase(role)
        }
    }

    /// "AXMenuButton" becomes "menu_button".
    private static func snakeCase(_ role: String) -> String {
        let name = role.hasPrefix("AX") ? role.dropFirst(2) : role[...]
        let parts = name.map { $0.isUppercase ? "_" + $0.lowercased() : String($0) }
        return name.isEmpty ? "unknown" : String(parts.joined().drop { $0 == "_" })
    }
}
