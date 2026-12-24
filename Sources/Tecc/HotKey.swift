import Carbon.HIToolbox

/// Option-Space, everywhere on the Mac. Needs no access from the user.
@MainActor
final class HotKey {
    /// Gets the time of the event, in seconds since the Mac started. It differs
    /// from now when the app was busy.
    typealias Action = (_ time: TimeInterval) -> Void

    private let onPress: Action
    private let onRelease: Action
    private var handler: EventHandlerRef?
    private var key: EventHotKeyRef?

    init(onPress: @escaping Action, onRelease: @escaping Action) {
        self.onPress = onPress
        self.onRelease = onRelease
    }

    /// For when it does not matter how long the key is held.
    convenience init(action: @escaping () -> Void) {
        self.init(onPress: { _ in action() }, onRelease: { _ in })
    }

    /// False if another app has it.
    func register() -> Bool {
        let types = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
        }
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            let address = UInt(bitPattern: context)
            let isPress = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            let time = GetEventTime(event)
            // Carbon calls this on the main thread.
            MainActor.assumeIsolated {
                let hotKey = Unmanaged<HotKey>.fromOpaque(UnsafeRawPointer(bitPattern: address)!).takeUnretainedValue()
                if isPress { hotKey.onPress(time) } else { hotKey.onRelease(time) }
            }
            return noErr
        }, types.count, types, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard status == noErr else { return false }
        let id = EventHotKeyID(signature: 0x5445_4343, id: 1)
        // Without "exclusive", macOS lets several apps have the same key and
        // reports nothing.
        return RegisterEventHotKey(
            UInt32(kVK_Space), UInt32(optionKey), id, GetApplicationEventTarget(),
            OptionBits(kEventHotKeyExclusive), &key
        ) == noErr
    }

    isolated deinit {
        if let key { UnregisterEventHotKey(key) }
        if let handler { RemoveEventHandler(handler) }
    }
}
