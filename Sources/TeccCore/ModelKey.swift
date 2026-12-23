import Foundation

/// Only a number, so that an error can never hold the key.
public struct KeyStoreError: Error, Equatable {
    public let status: Int32
    public init(status: Int32) { self.status = status }
}

/// Where the key for the model is kept.
public protocol KeyStore: Sendable {
    func hasKey() -> Bool
    func read() throws(KeyStoreError) -> String?
    func save(_ key: String) throws(KeyStoreError)
    func remove() throws(KeyStoreError)
}

/// What the Save and Remove buttons do. The messages never hold the key.
public struct KeyForm: Sendable {
    private let store: any KeyStore

    public init(store: any KeyStore) { self.store = store }

    public var status: String { store.hasKey() ? "A key is stored." : "No key is stored." }

    public func save(_ input: String) -> String {
        let key = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return "Paste a key first." }
        guard key.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else {
            return "That is not a key: a key has only letters, digits and signs, without spaces."
        }
        do {
            try store.save(key)
            return "The key is stored."
        } catch {
            return "The keychain did not store the key (error \(error.status))."
        }
    }

    public func remove() -> String {
        do {
            try store.remove()
            return "The key is removed."
        } catch {
            return "The keychain did not remove the key (error \(error.status))."
        }
    }
}

extension KeyStoreError: LocalizedError {
    public var errorDescription: String? { "The keychain did not give the key (error \(status))." }
}
