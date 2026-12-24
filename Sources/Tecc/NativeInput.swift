import Carbon
import CoreGraphics
import Synchronization
import TeccCore

/// Gives mouse and keyboard events to macOS. They carry Tecc's process ID,
/// which is how `ControllerGroup` tells them from the user's.
final class NativeInput: InputPoster {
    /// @unchecked because Core Foundation types are not marked Sendable. It
    /// never changes once set up, and one action posts at a time.
    private struct Source: @unchecked Sendable { let source: CGEventSource? }

    private let source: Source
    private let layout = Mutex(KeyLayout())

    init() {
        // Private, so that a key the user holds down does not mix with Tecc's.
        let source = CGEventSource(stateID: .privateState)
        // Otherwise macOS drops the user's own input for a moment after each event.
        source?.localEventsSuppressionInterval = 0
        self.source = Source(source: source)
    }

    /// macOS only tells it on the main thread. Call it before each request,
    /// because the user can change it.
    @MainActor func readLayout() {
        var found = KeyLayout()
        if let input = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
           let property = TISGetInputSourceProperty(input, kTISPropertyUnicodeKeyLayoutData) {
            let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
            data.withUnsafeBytes { bytes in
                guard let layout = bytes.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return }
                found = KeyLayout(
                    plain: Self.keys(of: layout), shifted: Self.keys(of: layout, with: shiftKey),
                    withCommand: Self.keys(of: layout, with: cmdKey))
            }
        }
        layout.withLock { $0 = found }
    }

    /// The characters that the keys give while this modifier is held.
    private static func keys(of layout: UnsafePointer<UCKeyboardLayout>, with modifier: Int = 0) -> [String: CGKeyCode] {
        var keys: [String: CGKeyCode] = [:]
        for code in CGKeyCode(0)..<128 where !keypad.contains(code) {
            var dead: UInt32 = 0, count = 0
            var characters = [UniChar](repeating: 0, count: 4)
            let status = UCKeyTranslate(
                layout, code, UInt16(kUCKeyActionDown), UInt32(modifier >> 8), UInt32(LMGetKbdType()),
                OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, characters.count, &count, &characters
            )
            guard status == noErr, count > 0 else { continue }
            let text = String(decoding: characters.prefix(count), as: UTF16.self)
            if keys[text] == nil { keys[text] = code }
        }
        return keys
    }

    func needsShift(for key: String, isCommand: Bool) -> Bool? {
        Self.codes[key] != nil ? false : layout.withLock { $0.key(for: key, isCommand: isCommand)?.needsShift }
    }

    func isKeyboardProtected() async -> Bool { await MainActor.run { IsSecureEventInputEnabled() } }

    func post(_ event: InputEvent) {
        let source = source.source
        switch event {
        case .move(let point):
            post(CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left))
        case .drag(let point):
            post(CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: point, mouseButton: .left))
        case .button(let button, let isDown, let point, let clicks):
            let (type, which): (CGEventType, CGMouseButton) = switch button {
            case .left: (isDown ? .leftMouseDown : .leftMouseUp, .left)
            case .right: (isDown ? .rightMouseDown : .rightMouseUp, .right)
            case .middle: (isDown ? .otherMouseDown : .otherMouseUp, .center)
            }
            let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: which)
            event?.setIntegerValueField(.mouseEventClickState, value: Int64(clicks))
            post(event)
        case .text(let text):
            let characters = Array(text.utf16)
            for isDown in [true, false] {
                let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: isDown)
                event?.keyboardSetUnicodeString(stringLength: characters.count, unicodeString: characters)
                post(event)
            }
        case .key(let key, let isDown, let held):
            guard let code = code(of: key, isCommand: held.contains("cmd")) else { return }
            post(CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: isDown), held: held)
        case .scroll(let dx, let dy):
            post(CGEvent(
                scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: Int32(clamping: dy),
                wheel2: Int32(clamping: dx), wheel3: 0
            ))
        }
    }

    /// With exactly these modifiers, whatever else is held down.
    private func post(_ event: CGEvent?, held: Set<String> = []) {
        guard let event else { return }
        // Some keys, such as the arrows, bring marks of their own, which stay.
        var flags = event.flags.subtracting([.maskCommand, .maskControl, .maskAlternate, .maskShift, .maskAlphaShift])
        for (name, flag) in Self.modifiers where held.contains(name) { flags.insert(flag) }
        event.flags = flags
        event.post(tap: .cghidEventTap)
    }

    // MARK: - Keys

    private func code(of key: String, isCommand: Bool) -> CGKeyCode? {
        Self.codes[key] ?? layout.withLock { $0.key(for: key, isCommand: isCommand)?.code }
    }

    private static let modifiers: [(String, CGEventFlags)] = [
        ("cmd", .maskCommand), ("ctrl", .maskControl), ("option", .maskAlternate), ("shift", .maskShift),
        ("function", .maskSecondaryFn),
    ]
    /// These would only be found where the keyboard has them.
    private static let keypad: ClosedRange<CGKeyCode> = 65...92

    /// The keys that are in the same place on every keyboard, by the names
    /// that `RiskPolicy.normalise` gives.
    private static let codes: [String: CGKeyCode] = [
        "return": 36, "tab": 48, "space": 49, "delete": 51, "escape": 53, "esc": 53, "forward_delete": 117,
        "cmd": 55, "shift": 56, "option": 58, "ctrl": 59, "function": 63, "caps_lock": 57,
        "home": 115, "end": 119, "page_up": 116, "pageup": 116, "page_down": 121, "pagedown": 121,
        "left": 123, "right": 124, "down": 125, "up": 126,
        "arrow_left": 123, "arrow_right": 124, "arrow_down": 125, "arrow_up": 126,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100, "f9": 101, "f10": 109,
        "f11": 103, "f12": 111, "f13": 105, "f14": 107, "f15": 113, "f16": 106, "f17": 64, "f18": 79, "f19": 80, "f20": 90, "insert": 114, "help": 114,
    ]
}
