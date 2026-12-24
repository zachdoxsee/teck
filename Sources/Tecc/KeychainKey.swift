import AppKit
import Security
import TeccCore

/// Keeps the key for Gemini in the login keychain.
///
/// "Accessible when unlocked, on this device only" cannot be set there: macOS
/// has that only in the data protection keychain, which needs a signature that
/// this app does not have. The login keychain is not synced, and is locked
/// when the user logs out.
struct LoginKeychain: KeyStore {
    private static var item: [CFString: Any] { [
        kSecClass: kSecClassGenericPassword,
        kSecAttrService: "local.tecc.app",
        kSecAttrAccount: "Gemini API key",
    ] }

    /// Does not read the key itself, so macOS does not ask the user.
    func hasKey() -> Bool {
        SecItemCopyMatching(Self.item as CFDictionary, nil) == errSecSuccess
    }

    /// macOS can ask the user here, so not on the main thread.
    func read() throws(KeyStoreError) -> String? {
        var query = Self.item
        query[kSecReturnData] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw KeyStoreError(status: status) }
        return String(data: data, encoding: .utf8)
    }

    func save(_ key: String) throws(KeyStoreError) {
        let value: [CFString: Any] = [kSecValueData: Data(key.utf8)]
        var status = SecItemUpdate(Self.item as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(Self.item.merging(value) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeyStoreError(status: status) }
    }

    func remove() throws(KeyStoreError) {
        let status = SecItemDelete(Self.item as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeyStoreError(status: status) }
    }
}

/// Where the user pastes the key, or removes it.
final class KeyView: NSStackView {
    private let form: KeyForm
    private let field = NSSecureTextField(string: "")
    private let status = NSTextField(wrappingLabelWithString: "")

    init(store: any KeyStore) {
        form = KeyForm(store: store)
        super.init(frame: .zero)
        let label = NSTextField(wrappingLabelWithString: """
            Gemini API key. It has to be from a paid tier: on the free tier, Google uses what you share, \
            such as images of your screen, to improve its products.
            """)
        field.placeholderString = "Paste the key"
        field.setAccessibilityLabel("Gemini API key")
        let save = NSButton(title: "Save", target: self, action: #selector(saveClicked))
        let remove = NSButton(title: "Remove", target: self, action: #selector(removeClicked))
        for view in [label, field, NSStackView(views: [save, remove]), status] { addArrangedSubview(view) }
        orientation = .vertical
        alignment = .leading
        spacing = 10
        label.preferredMaxLayoutWidth = 380
        status.preferredMaxLayoutWidth = 380
        field.widthAnchor.constraint(equalToConstant: 380).isActive = true
        refresh()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func refresh() { status.stringValue = form.status }

    /// Forgets what was pasted.
    func clear() {
        field.stringValue = ""
        // Its undo would bring the key back.
        window?.makeFirstResponder(nil)
        window?.undoManager?.removeAllActions()
    }

    @objc private func saveClicked() {
        status.stringValue = form.save(field.stringValue)
        clear()
    }

    @objc private func removeClicked() {
        field.stringValue = ""
        status.stringValue = form.remove()
    }
}
