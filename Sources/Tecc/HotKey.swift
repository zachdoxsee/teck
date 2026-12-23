import Carbon.HIToolbox

/// Option-Space, everywhere on the Mac. Needs no access from the user.
@MainActor
final class HotKey {
    private let action: () -> Void
    private var handler: EventHandlerRef?
    private var key: EventHotKeyRef?

    init(action: @escaping () -> Void) { self.action = action }

    /// False if another app has it.
    func register() -> Bool {
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, _, context in
            guard let context else { return OSStatus(eventNotHandledErr) }
            let address = UInt(bitPattern: context)
            // Carbon calls this on the main thread.
            MainActor.assumeIsolated {
                Unmanaged<HotKey>.fromOpaque(UnsafeRawPointer(bitPattern: address)!).takeUnretainedValue().action()
            }
            return noErr
        }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &handler)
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
