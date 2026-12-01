import Foundation
import Security

/// The person's own LLM API key, held only for as long as one request needs
/// it (task 258; the hard rule, `plans/2026-12-01-free-app-own-ai-key.md`:
/// Seasign never pays for AI).
///
/// It prints, reflects and debug-prints as `<redacted>`, so a key that ends
/// up in a string interpolation, a `dump`, a test failure or a debugger
/// summary shows nothing. It is not `Codable` and is never stored anywhere
/// but the Keychain: not in SwiftData, not in `UserDefaults`, never synced.
struct APIKey: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// The key itself. Read only where the request header is set and where
    /// the Keychain item is written.
    let secret: String

    /// A key typed or pasted in Settings, trimmed, if it has the shape the
    /// API accepts: 16 to 512 printable ASCII characters with no spaces.
    init?(typed: String) {
        let trimmed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValid(trimmed) else { return nil }
        secret = trimmed
    }

    static let minLength = 16
    static let maxLength = 512

    static func isValid(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        return (minLength...maxLength).contains(bytes.count)
            && bytes.allSatisfy { (0x21...0x7E).contains($0) }
    }

    var description: String { "<redacted>" }
    var debugDescription: String { "<redacted>" }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// Where the keys live: one per provider. The app uses `KeychainKeyStore`;
/// tests and the DEBUG samples use an in-memory one, so they never touch
/// the real Keychain.
protocol APIKeyStore: Sendable {
    /// The key stored for `provider`, or nil when none is stored. Throws
    /// when the store cannot be read.
    func read(_ provider: AIKeyProvider) throws -> APIKey?
    /// Replaces the key stored for `provider`.
    func save(_ key: APIKey, for provider: AIKeyProvider) throws
    /// Removes the key for `provider`; removing when none is stored is not
    /// an error.
    func delete(_ provider: AIKeyProvider) throws
}

/// Each provider's key as one generic password in this app's Keychain, as
/// the builds before 2026-11-27 kept the one key: under the service
/// `seasign.llm-api-key`, readable after the phone's first unlock, never
/// synchronised through iCloud and never moved to another device by a
/// backup (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`). Needs no
/// entitlement.
///
/// The account is the provider's name (`anthropic`, `openai`), never
/// `default`, the account of the old single key that `LegacyLLMKey` removes
/// once, so that removal can never match a key stored now.
struct KeychainKeyStore: APIKeyStore {
    static let service = "seasign.llm-api-key"

    var service = KeychainKeyStore.service

    static func account(_ provider: AIKeyProvider) -> String {
        provider.rawValue
    }

    private func query(_ provider: AIKeyProvider) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: Self.account(provider),
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
    }

    func read(_ provider: AIKeyProvider) throws -> APIKey? {
        var request = query(provider)
        request[kSecReturnData as String] = kCFBooleanTrue
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainFailure(status: status) }
        guard let data = result as? Data, let text = String(data: data, encoding: .utf8) else {
            throw KeychainFailure(status: errSecDecode)
        }
        // Something stored that is not a key reads as unreadable, not as no key.
        guard let key = APIKey(typed: text) else { throw KeychainFailure(status: errSecDecode) }
        return key
    }

    func save(_ key: APIKey, for provider: AIKeyProvider) throws {
        let data = Data(key.secret.utf8)
        let update: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(query(provider) as CFDictionary, update as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw KeychainFailure(status: status) }
        var add = query(provider)
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let added = SecItemAdd(add as CFDictionary, nil)
        guard added == errSecSuccess else { throw KeychainFailure(status: added) }
    }

    func delete(_ provider: AIKeyProvider) throws {
        let status = SecItemDelete(query(provider) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainFailure(status: status)
        }
    }

    /// How the stored item is kept, for the tests: its accessibility and
    /// whether it is synchronisable. Looked up with synchronisable "any", so
    /// an item synchronised through iCloud would be found and reported too;
    /// nil when nothing is stored. Never returns the key.
    func storedAttributes(_ provider: AIKeyProvider) throws -> (accessible: String?, synchronizable: Bool)? {
        let request: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: Self.account(provider),
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecReturnAttributes as String: kCFBooleanTrue as Any,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainFailure(status: status) }
        guard let items = result as? [[String: Any]], items.count == 1, let item = items.first else {
            throw KeychainFailure(status: errSecDecode)
        }
        let synchronizable = (item[kSecAttrSynchronizable as String] as? NSNumber)?.boolValue ?? false
        return (item[kSecAttrAccessible as String] as? String, synchronizable)
    }
}

#if DEBUG
/// A key store in memory, for tests and the DEBUG samples. It reflects and
/// prints as nothing, like `APIKey`.
final class InMemoryKeyStore: APIKeyStore, CustomStringConvertible, CustomReflectable, @unchecked Sendable {
    private let lock = NSLock()
    private var keys: [AIKeyProvider: APIKey] = [:]
    private var failure: KeychainFailure?

    init(_ keys: [AIKeyProvider: APIKey] = [:]) {
        self.keys = keys
    }

    /// Makes every call throw, standing in for a Keychain that will not answer.
    func setFailure(_ failure: KeychainFailure?) {
        lock.withLock { self.failure = failure }
    }

    /// Whether a key is stored for `provider`, read without the failure, for
    /// the tests. Never the key.
    func holds(_ provider: AIKeyProvider) -> Bool {
        lock.withLock { keys[provider] != nil }
    }

    func read(_ provider: AIKeyProvider) throws -> APIKey? {
        try lock.withLock {
            if let failure { throw failure }
            return keys[provider]
        }
    }

    func save(_ key: APIKey, for provider: AIKeyProvider) throws {
        try lock.withLock {
            if let failure { throw failure }
            keys[provider] = key
        }
    }

    func delete(_ provider: AIKeyProvider) throws {
        try lock.withLock {
            if let failure { throw failure }
            keys[provider] = nil
        }
    }

    var description: String { "InMemoryKeyStore" }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}
#endif
