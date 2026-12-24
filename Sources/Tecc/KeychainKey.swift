import AppKit
import Security
import TeccCore

/// Keeps the key for one AI service in the login keychain.
///
/// "Accessible when unlocked, on this device only" cannot be set there: macOS
/// has that only in the data protection keychain, which needs a signature that
/// this app does not have. The login keychain is not synced, and is locked
/// when the user logs out.
struct LoginKeychain: KeyStore {
    let provider: ModelProvider

    private var account: String {
        switch provider {
        case .anthropic: "Anthropic API key"
        case .google: "Gemini API key"
        }
    }

    private var item: [CFString: Any] { [
        kSecClass: kSecClassGenericPassword,
        kSecAttrService: "local.tecc.app",
        kSecAttrAccount: account,
    ] }

    /// Does not read the key itself, so macOS does not ask the user.
    func hasKey() -> Bool {
        SecItemCopyMatching(item as CFDictionary, nil) == errSecSuccess
    }

    /// macOS can ask the user here, so not on the main thread.
    func read() throws(KeyStoreError) -> String? {
        var query = item
        query[kSecReturnData] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw KeyStoreError(status: status) }
        return String(data: data, encoding: .utf8)
    }

    func save(_ key: String) throws(KeyStoreError) {
        let value: [CFString: Any] = [kSecValueData: Data(key.utf8)]
        var status = SecItemUpdate(item as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(item.merging(value) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeyStoreError(status: status) }
    }

    func remove() throws(KeyStoreError) {
        let status = SecItemDelete(item as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeyStoreError(status: status) }
    }
}

/// Where the user chooses the AI, and pastes or removes its key.
final class KeyView: NSStackView {
    private let store: (ModelProvider) -> any KeyStore
    private var form: KeyForm
    private let models = NSPopUpButton()
    private let label = NSTextField(wrappingLabelWithString: "")
    private let field = NSSecureTextField(string: "")
    private let status = NSTextField(wrappingLabelWithString: "")

    init(store: @escaping (ModelProvider) -> any KeyStore) {
        self.store = store
        form = KeyForm(store: store(ComputerModelChoice.inUse.provider))
        super.init(frame: .zero)
        models.addItems(withTitles: ComputerModelChoice.allCases.map(\.title))
        models.setAccessibilityLabel("AI model")
        (models.target, models.action) = (self, #selector(modelChosen))
        field.placeholderString = "Paste the key"
        let save = NSButton(title: "Save", target: self, action: #selector(saveClicked))
        let remove = NSButton(title: "Remove", target: self, action: #selector(removeClicked))
        for view in [models, label, field, NSStackView(views: [save, remove]), status] { addArrangedSubview(view) }
        orientation = .vertical
        alignment = .leading
        spacing = 10
        label.preferredMaxLayoutWidth = 380
        status.preferredMaxLayoutWidth = 380
        field.widthAnchor.constraint(equalToConstant: 380).isActive = true
        refresh()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func refresh() {
        let model = ComputerModelChoice.inUse
        models.selectItem(at: ComputerModelChoice.allCases.firstIndex(of: model) ?? 0)
        form = KeyForm(store: store(model.provider))
        label.stringValue = switch model.provider {
        case .anthropic: """
            Anthropic API key. Images of your screen go to Anthropic while Tecc works, and Anthropic can keep them \
            for up to 30 days. The account needs its own credit.
            """
        case .google: """
            Gemini API key. It has to be from a paid tier: on the free tier, Google uses what you share, \
            such as images of your screen, to improve its products.
            """
        }
        field.setAccessibilityLabel("\(model.provider.assistant) API key")
        status.stringValue = form.status
    }

    /// Counts from the next request on.
    @objc private func modelChosen() {
        UserDefaults.standard.set(ComputerModelChoice.allCases[models.indexOfSelectedItem].rawValue, forKey: "model")
        clear()
        refresh()
    }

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
