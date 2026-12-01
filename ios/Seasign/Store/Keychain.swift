import Foundation
import Security

/// A Keychain call that failed. It carries the status code only.
struct KeychainFailure: Error, Equatable {
    var status: OSStatus
}

/// The one LLM API key the builds before 2026-11-27 kept in the Keychain
/// (service `seasign.llm-api-key`, account `default`), for whichever of four
/// providers was chosen then. The builds of 2026-11-27 ran AI search on
/// Seasign's own key and delete it once, the first time they run (the user
/// approved the deletion, `memory/decisions/2026-11-27-user-decisions.md`).
/// Since task 258 AI search is on the person's own key again, one key per
/// provider (`KeychainKeyStore`, same service, account `anthropic` or
/// `openai`), so this removal never matches a key stored now: its query
/// names the account `default`, which no provider uses. Nothing reads the
/// old key.
///
/// The query names the class, the service, the account and "not
/// synchronisable", so no other item (the Google refresh token, the session
/// token, a provider's key) can match it.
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
