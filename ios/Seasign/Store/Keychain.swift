import Foundation
import Security

/// A Keychain call that failed. It carries the status code only.
struct KeychainFailure: Error, Equatable {
    var status: OSStatus
}

/// The LLM API key earlier builds kept in the Keychain (service
/// `seasign.llm-api-key`, account `default`). Since task 230 AI search runs on
/// Seasign's own key, so the person's key is deleted once, the first time
/// this build runs (the user approved the deletion,
/// `memory/decisions/2026-11-27-user-decisions.md`). Nothing reads it.
///
/// The query names the class, the service, the account and "not
/// synchronisable", so no other item (the Google refresh token, the session
/// token) can match it.
enum LegacyLLMKey {
    static let service = "seasign.llm-api-key"
    static let account = "default"
    /// Set in `UserDefaults` once the key is gone.
    static let doneKey = "legacyLLMKeyRemoved"

    /// Deletes the old key unless that was done before. The flag is set only
    /// when the Keychain answered that the item is gone (deleted now, or not
    /// there); a Keychain that cannot be changed now (before the phone's
    /// first unlock) is tried again on the next launch. Returns whether the
    /// key is known to be gone.
    @discardableResult
    static func removeOnce(
        defaults: UserDefaults = .standard,
        service: String = LegacyLLMKey.service,
        account: String = LegacyLLMKey.account
    ) -> Bool {
        if defaults.bool(forKey: doneKey) { return true }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { return false }
        defaults.set(true, forKey: doneKey)
        return true
    }
}
