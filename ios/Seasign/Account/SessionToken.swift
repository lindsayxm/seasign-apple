import Foundation
import HTTPTypes
import OpenAPIRuntime
import Security

/// The Seasign session token from sign-in (Better Auth's bearer token), held
/// only for as long as one request needs it.
///
/// Like `GoogleSecret`, it prints, reflects and debug-prints as `<redacted>`,
/// so a token that ends up in an interpolation, a `dump`, a test failure or a
/// debugger summary shows nothing. It is not `Codable`: it is stored only in
/// the Keychain (`SessionTokenStore`).
struct SessionToken: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// The token itself. Read only where the `Authorization` header is set.
    let secret: String

    /// Nil for an empty token or one with characters a header cannot carry
    /// (anything outside printable ASCII, spaces included).
    init?(_ secret: String) {
        let bytes = Array(secret.utf8)
        guard !bytes.isEmpty, bytes.count <= 4096, bytes.allSatisfy({ (0x21...0x7E).contains($0) }) else { return nil }
        self.secret = secret
    }

    var description: String { "<redacted>" }
    var debugDescription: String { "<redacted>" }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// What is known about the session token in the Keychain (sign-in, task
/// 14). The token itself is never held here.
enum SessionStatus: Equatable, Sendable {
    /// A token is stored: signed in.
    case present
    /// The Keychain answered that no token is stored: signed out.
    case absent
    /// The Keychain could not be read (for one, before the phone's first
    /// unlock after a restart). Nothing is sent until it can be read.
    case unknown
}

/// Where the session token lives. The app uses `KeychainSessionTokenStore`;
/// tests and the DEBUG samples use an in-memory one, so they never touch the
/// real Keychain.
///
/// Empty until Sign in with Apple: `AccountModel` (task 14) saves the
/// sign-in's bearer here and is the one that removes it (sign-out, a 401,
/// account deletion). With no token the person counts as signed out: no
/// request that needs a session is sent (`SessionBearer`), and no AI search
/// (`AIRule`), though the token itself is never sent with one.
protocol SessionTokenStore: Sendable {
    /// The stored token, or nil when none is stored. Throws when the store
    /// cannot be read (for example before the phone's first unlock).
    func read() throws -> SessionToken?
    /// Replaces the stored token.
    func save(_ token: SessionToken) throws
    /// Removes the token; removing when none is stored is not an error.
    func delete() throws
}

extension SessionTokenStore {
    /// The token, or nil when none is stored or the store cannot be read now.
    /// A read that fails counts as signed out for this one request; nothing
    /// is deleted because of it.
    func current() -> SessionToken? {
        (try? read()) ?? nil
    }
}

/// The token as one generic password in this app's Keychain, like the Google
/// refresh token (`KeychainGoogleTokenStore`) but under its own service:
/// readable after the phone's first unlock, never synchronised through
/// iCloud and never moved to another device by a backup
/// (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`). Needs no entitlement.
struct KeychainSessionTokenStore: SessionTokenStore {
    var service = "seasign.session-token"
    var account = "default"

    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
    }

    func read() throws -> SessionToken? {
        var request = query
        request[kSecReturnData as String] = kCFBooleanTrue
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainFailure(status: status) }
        guard let data = result as? Data, let text = String(data: data, encoding: .utf8),
              let token = SessionToken(text)
        else { throw KeychainFailure(status: errSecDecode) }
        return token
    }

    func save(_ token: SessionToken) throws {
        let data = Data(token.secret.utf8)
        let update: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw KeychainFailure(status: status) }
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let added = SecItemAdd(add as CFDictionary, nil)
        guard added == errSecSuccess else { throw KeychainFailure(status: added) }
    }

    func delete() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainFailure(status: status)
        }
    }

    /// How the stored item is kept, for the tests (task 238): its
    /// accessibility and whether it is synchronisable. Looked up with
    /// synchronisable "any", so an item synchronised through iCloud would
    /// be found and reported too; nil when nothing is stored.
    func storedAttributes() throws -> (accessible: String?, synchronizable: Bool)? {
        let request: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecReturnAttributes as String: kCFBooleanTrue as Any,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainFailure(status: status) }
        guard let items = result as? [[String: Any]], items.count == 1, let item = items.first else {
            throw KeychainFailure(status: errSecDuplicateItem)
        }
        let synchronizable = (item[kSecAttrSynchronizable as String] as? NSNumber)?.boolValue ?? false
        return (item[kSecAttrAccessible as String] as? String, synchronizable)
    }
}

/// The store the app uses (task 239): the Keychain, behind
/// `RetiringSessionTokenStore`, so a token the Keychain will not delete is
/// never sent again. The account, AI search and `SeasignAPI` all default to
/// it; every instance reads the same Keychain item and the same mark.
enum SessionTokenStores {
    static var app: any SessionTokenStore {
        RetiringSessionTokenStore(inner: KeychainSessionTokenStore())
    }
}

/// A session token store whose `delete()` always takes the token out of use
/// (task 239). When the store under it refuses to delete, the token is
/// retired instead: a SHA-256 hash of it is kept in `UserDefaults` (never
/// the token), and every read that finds that token answers "none", so no
/// request carries it again, in this run or after a relaunch, from any
/// model. If the token cannot even be read to be hashed, the next read that
/// can see it retires it. A successful `save` (a new sign-in) or a read
/// that finds the store empty clears the mark.
final class RetiringSessionTokenStore: SessionTokenStore, CustomStringConvertible, CustomReflectable, @unchecked Sendable {
    static let retiredHashKey = "sessionTokenRetiredHash"
    static let retirePendingKey = "sessionTokenRetirePending"

    private let inner: any SessionTokenStore
    private let defaults: UserDefaults
    private let lock = NSLock()

    init(inner: any SessionTokenStore, defaults: UserDefaults = .standard) {
        self.inner = inner
        self.defaults = defaults
    }

    static func hash(_ token: SessionToken) -> String {
        SignInNonce.sha256Hex(token.secret)
    }

    func read() throws -> SessionToken? {
        try lock.withLock {
            guard let token = try inner.read() else {
                clearMarks()
                return nil
            }
            if defaults.string(forKey: Self.retiredHashKey) == Self.hash(token) { return nil }
            if defaults.bool(forKey: Self.retirePendingKey) {
                // A session ended while the token could not be read: this is
                // that token (no new one can have been saved since).
                defaults.removeObject(forKey: Self.retirePendingKey)
                do {
                    try inner.delete()
                } catch {
                    defaults.set(Self.hash(token), forKey: Self.retiredHashKey)
                }
                return nil
            }
            return token
        }
    }

    func save(_ token: SessionToken) throws {
        try lock.withLock {
            try inner.save(token)
            clearMarks()
        }
    }

    func delete() throws {
        try lock.withLock {
            do {
                try inner.delete()
                clearMarks()
            } catch {
                switch Result(catching: { try inner.read() }) {
                case .success(let token?):
                    defaults.set(Self.hash(token), forKey: Self.retiredHashKey)
                case .success(nil):
                    clearMarks()
                case .failure:
                    defaults.set(true, forKey: Self.retirePendingKey)
                }
            }
        }
    }

    private func clearMarks() {
        defaults.removeObject(forKey: Self.retiredHashKey)
        defaults.removeObject(forKey: Self.retirePendingKey)
    }

    var description: String { "RetiringSessionTokenStore" }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// Adds `Authorization: Bearer <session token>` to the requests that need a
/// session, and only to those (`operations`, the operations the spec marks
/// with `bearerAuth`). The token is read from `store` for each request, so a
/// sign-in or sign-out takes effect on the next one.
///
/// With no token (signed out, or the Keychain cannot be read now), a request
/// that needs one is not sent at all: `intercept` throws `SessionMissing`
/// before the transport. Nor is the token sent over plain http while
/// `needsHTTPS` is on (Release builds; see `SeasignAPI.keyNeedsHTTPSByDefault`).
struct SessionBearer: ClientMiddleware {
    /// Thrown in place of sending a request that needs a session.
    struct SessionMissing: Error, Equatable {}

    /// The operations of `openapi/openapi.json` with `security: bearerAuth`.
    /// A new route that needs a session is added here.
    static let operations: Set<String> = [
        "deleteAccount",
        "getSyncCalendarLinks", "postSyncCalendarLinks",
        "getSyncSites", "postSyncSites",
        "getSyncSavedItems", "postSyncSavedItems",
        "getSyncListItems", "postSyncListItems",
        "getSyncSettings", "postSyncSettings",
        "getSyncListenLinks", "postSyncListenLinks",
    ]

    let store: any SessionTokenStore
    let needsHTTPS: Bool

    func intercept(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String,
        next: @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        var request = request
        // Never forwarded from anywhere else: only this middleware sets it.
        request.headerFields[.authorization] = nil
        guard Self.operations.contains(operationID) else {
            return try await next(request, body, baseURL)
        }
        guard let token = store.current() else { throw SessionMissing() }
        guard !needsHTTPS || baseURL.scheme?.lowercased() == "https" else { throw SessionMissing() }
        request.headerFields[.authorization] = "Bearer " + token.secret
        return try await next(request, body, baseURL)
    }
}

#if DEBUG
/// A session token store in memory, for tests and the DEBUG samples. It
/// reflects and prints as nothing, like `SessionToken`.
final class InMemorySessionTokenStore: SessionTokenStore, CustomStringConvertible, CustomReflectable, @unchecked Sendable {
    private let lock = NSLock()
    private var token: SessionToken?
    private var failure: KeychainFailure?
    private var deleteFailure: KeychainFailure?

    init(_ token: SessionToken? = nil) {
        self.token = token
    }

    /// Makes every call throw, standing in for a Keychain that will not answer.
    func setFailure(_ failure: KeychainFailure?) {
        lock.withLock { self.failure = failure }
    }

    /// Makes only `delete` throw: a Keychain that reads and saves but will
    /// not remove the item (task 239).
    func setDeleteFailure(_ failure: KeychainFailure?) {
        lock.withLock { deleteFailure = failure }
    }

    /// What is stored, read without the failure, for the tests.
    var stored: SessionToken? {
        lock.withLock { token }
    }

    func read() throws -> SessionToken? {
        try lock.withLock {
            if let failure { throw failure }
            return token
        }
    }

    func save(_ token: SessionToken) throws {
        try lock.withLock {
            if let failure { throw failure }
            self.token = token
        }
    }

    func delete() throws {
        try lock.withLock {
            if let failure { throw failure }
            if let deleteFailure { throw deleteFailure }
            token = nil
        }
    }

    var description: String { "InMemorySessionTokenStore" }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

extension SessionToken {
    /// The obviously fake token the DEBUG samples and the tests use. Never sent
    /// anywhere by a sample.
    static let sample = SessionToken("test-session-not-real-0000")!
}
#endif
