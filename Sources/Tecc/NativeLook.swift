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
        guard let pid = await Self.keyboardOwner() else { return nil }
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

    /// Nil if the app has nothing there, or does not answer.
    private static func hit(_ pid: pid_t, at point: CGPoint, title: String) async throws -> ScreenState? {
        try await onItsThread(pid) {
            var found: AXUIElement?
            guard AXUIElementCopyElementAtPosition(app(pid), Float(point.x), Float(point.y), &found) == .success,
                  let found else { return nil }
            let budget = Budget(), target = Node(found, budget)
            guard target.role != kAXApplicationRole, target.frame?.contains(point) == true else { return nil }
            var outer: [Node] = []
            // A picture or text can be pressed too, but means the button around it.
            while outer.count < 12, let last = Optional(outer.last ?? target),
                  !last.isPressable || ["AXImage", "AXStaticText"].contains(last.role),
                  let parent = last.node(kAXParentAttribute), !parent.isWindow, parent.role != kAXApplicationRole {
                outer.append(parent)
            }
            // "Paste" in a menu or a toolbar acts on the selected control.
            let focus = Node(app(pid), budget).node(kAXFocusedUIElementAttribute)
            return try state(
                pid, title: target.windowTitle ?? title, first: outer.reversed(), target: target, focus: focus,
                isComplete: !target.isWindow && !["AXWebArea", "AXScrollArea", "AXUnknown"].contains(target.role)
            )
        }
    }

    // MARK: - Where the keyboard is

    private static func keyboardOwner() async -> pid_t? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, Budget.patience)
        var pid: pid_t = 0
        if let app = Node(system, Budget()).element(kAXFocusedApplicationAttribute),
           AXUIElementGetPid(app, &pid) == .success, pid != 0 { return pid }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier
    }

    private func keyboard() async throws -> ScreenState? {
        guard let pid = await Self.keyboardOwner() else { return nil }
        if excluded.contains(Self.bundleID(pid)) { return Self.empty(pid) }
        return try await Self.onItsThread(pid) {
            let app = Node(Self.app(pid), Budget())
            let window = app.node(kAXFocusedWindowAttribute)
            guard let focus = app.node(kAXFocusedUIElementAttribute) else {
                return Self.empty(pid, title: window?.windowTitle ?? "")
            }
            var first = [window].compactMap { $0 }.filter { ["sheet", "dialog"].contains($0.roleName) }
            let standard = window?.node(kAXDefaultButtonAttribute)
            first += [standard].compactMap { $0 }.filter { $0 != focus }
            return try Self.state(
                pid, title: (window ?? focus).windowTitle ?? "", first: first, target: focus, focus: focus, standard: standard,
                isComplete: !focus.isWindow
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
    private let end = ContinuousClock.now + .seconds(1)
    private var isSilent = false
    var isSpent: Bool { isSilent || ContinuousClock.now > end }
    func note(_ error: AXError) { if error == .cannotComplete { isSilent = true } }
}

/// One element, with the questions Tecc asks about it.
private struct Node: Equatable {
    let element: AXUIElement
    let budget: Budget
    let role, subrole: String

    init(_ element: AXUIElement, _ budget: Budget) {
        AXUIElementSetMessagingTimeout(element, Budget.patience)
        self.element = element
        self.budget = budget
        role = Self.value(element, kAXRoleAttribute, budget) as? String ?? ""
        subrole = Self.value(element, kAXSubroleAttribute, budget) as? String ?? ""
    }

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

    /// What it holds, parents first.
    var inside: [Node] {
        var found: [Node] = [], level = children
        for _ in 0..<6 where !level.isEmpty && found.count < 60 {
            found += level.prefix(60 - found.count)
            level = level.prefix(60).flatMap(\.children)
        }
        return found
    }

    private var children: [Node] {
        (value(kAXChildrenAttribute) as? [AXUIElement] ?? []).prefix(60).map { Node($0, budget) }
    }

    var isPressable: Bool { role == kAXButtonRole || role == "AXLink" || (!isWindow && canPress) }

    private var canPress: Bool {
        var names: CFArray?
        guard !budget.isSpent, AXUIElementCopyActionNames(element, &names) == .success else { return false }
        return (names as? [String])?.contains(kAXPressAction) ?? false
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

    private func value(_ attribute: String) -> CFTypeRef? { Self.value(element, attribute, budget) }

    private func text(_ attribute: String) -> String { value(attribute) as? String ?? "" }

    private func isSettable(_ attribute: String) -> Bool {
        var answer = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, attribute as CFString, &answer) == .success && answer.boolValue
    }

    private static func value(_ element: AXUIElement, _ attribute: String, _ budget: Budget) -> CFTypeRef? {
        guard !budget.isSpent else { return nil }
        var found: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &found)
        budget.note(error)
        return error == .success ? found : nil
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
