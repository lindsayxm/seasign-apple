import AuthenticationServices
import CryptoKit
import Foundation
import Security
import SwiftUI

/// A secret from Sign in with Apple (the identity token or the
/// authorization code), held only for the request that carries it. It
/// prints, reflects and debug-prints as `<redacted>`, like `SessionToken`.
struct AppleSecret: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// Read only where a request body or header is built.
    let text: String

    /// Nil for anything empty or outside printable ASCII (Apple's tokens and
    /// codes are both printable ASCII).
    init?(_ text: String) {
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty, bytes.count <= 8192, bytes.allSatisfy({ (0x21...0x7E).contains($0) }) else { return nil }
        self.text = text
    }

    /// From the `Data` AuthenticationServices hands back.
    init?(_ data: Data?) {
        guard let data, let text = String(data: data, encoding: .utf8) else { return nil }
        self.init(text)
    }

    var description: String { "<redacted>" }
    var debugDescription: String { "<redacted>" }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// What one Sign in with Apple request gives back. Never stored: the
/// identity token goes to the API's sign-in route once (the server takes
/// each token once, task 226), the code to the account deletion route.
struct AppleCredential: Sendable, Equatable {
    /// Apple's stable, opaque ID for this person and this team (the
    /// credential's `user`), kept to ask Apple whether the sign-in still
    /// stands (`AppleSignInProvider.credentialState`).
    var userID: String
    var identityToken: AppleSecret?
    var authorizationCode: AppleSecret?
}

/// Why a Sign in with Apple request gave no credential.
enum AppleSignInFailure: Error, Equatable {
    /// The person closed the sheet: nothing is said, nothing changes.
    case cancelled
    /// Anything else (no Apple Account on the phone, a network problem,
    /// an answer without the token that was asked for).
    case failed
}

/// Apple's answer about a stored Apple user ID.
enum AppleCredentialState: Equatable, Sendable {
    case authorized
    /// The person stopped using Sign in with Apple with Seasign (Settings >
    /// Apple Account > Sign in with Apple), or it was never set up.
    case revoked
    /// Apple could not say, or said something else (transferred).
    case unknown
}

/// Sign in with Apple, behind a protocol so the account flow can be tested
/// with a fake sheet: AuthenticationServices cannot run in unit tests.
@MainActor
protocol AppleSignInProvider: AnyObject {
    /// Shows Apple's sheet. `nonceHash` goes into the request (it comes back
    /// inside the identity token); the raw nonce stays on the phone until it
    /// is sent to the API with the token. Asks for the email only when
    /// `wantsEmail`.
    func requestCredential(nonceHash: String, wantsEmail: Bool) async throws(AppleSignInFailure) -> AppleCredential
    /// Asks Apple whether `userID`'s sign-in still stands.
    func credentialState(userID: String) async -> AppleCredentialState
}

/// The nonce for one sign-in: 32 random bytes as hex. The request to Apple
/// carries `hashed` (lowercase SHA-256 hex of `raw`), and the API gets
/// `raw`, which Better Auth checks against the token's nonce claim
/// (`exact-or-sha256`: the claim must equal `raw` or its SHA-256 hex).
struct SignInNonce: Sendable, CustomStringConvertible, CustomReflectable {
    let raw: String
    var hashed: String { Self.sha256Hex(raw) }

    /// A new random nonce; nil only if the system has no randomness to give.
    init?() {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        raw = bytes.map { String(format: "%02x", $0) }.joined()
    }

    init(raw: String) {
        self.raw = raw
    }

    static func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    var description: String { "<redacted>" }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// The live sheet: `ASAuthorizationController` with one Apple ID request.
@MainActor
final class SystemAppleSignIn: NSObject, AppleSignInProvider {
    /// The request running now, if any; a second one waits for nothing and fails.
    private var running: Delegate?

    func requestCredential(nonceHash: String, wantsEmail: Bool) async throws(AppleSignInFailure) -> AppleCredential {
        guard running == nil else { throw .failed }
        let request = ASAuthorizationAppleIDProvider().createRequest()
        request.requestedScopes = wantsEmail ? [.email] : []
        request.nonce = nonceHash
        let controller = ASAuthorizationController(authorizationRequests: [request])
        let delegate = Delegate()
        running = delegate
        controller.delegate = delegate
        controller.presentationContextProvider = delegate
        let result: Result<AppleCredential, AppleSignInFailure> = await withCheckedContinuation { continuation in
            delegate.finish = { continuation.resume(returning: $0) }
            controller.performRequests()
        }
        running = nil
        return try result.get()
    }

    func credentialState(userID: String) async -> AppleCredentialState {
        do {
            switch try await ASAuthorizationAppleIDProvider().credentialState(forUserID: userID) {
            case .authorized: return .authorized
            case .revoked, .notFound:
                #if targetEnvironment(simulator)
                // The Simulator is not a trusted device: Apple answered
                // "revoked" there right after a real sign-in
                // (AKAuthenticationError -7084, seen on one simulator,
                // 2026-12-02), which signed the person out at once. So in
                // Simulator builds revoked and not-found both count as
                // unknown, and a real revocation goes unnoticed there (the
                // sign-out itself is tested with the fake provider).
                // Never compiled into a device build.
                return .unknown
                #else
                return .revoked
                #endif
            default: return .unknown
            }
        } catch {
            return .unknown
        }
    }

    /// Hands the controller's answer to the waiting call once.
    @MainActor
    private final class Delegate: NSObject, ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
        var finish: ((Result<AppleCredential, AppleSignInFailure>) -> Void)?

        private func end(_ result: Result<AppleCredential, AppleSignInFailure>) {
            finish?(result)
            finish = nil
        }

        func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
            guard let credential = authorization.credential as? ASAuthorizationAppleIDCredential else {
                end(.failure(.failed))
                return
            }
            end(.success(AppleCredential(
                userID: credential.user,
                identityToken: AppleSecret(credential.identityToken),
                authorizationCode: AppleSecret(credential.authorizationCode)
            )))
        }

        func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: any Error) {
            // The error itself is dropped: only whether the person cancelled matters.
            let cancelled = (error as? ASAuthorizationError)?.code == .canceled
            end(.failure(cancelled ? .cancelled : .failed))
        }

        @MainActor
        func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let active = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
            return active?.keyWindow ?? active?.windows.first ?? ASPresentationAnchor()
        }
    }
}

/// Where the Apple user ID of the signed-in person is kept: the Keychain,
/// this device only, next to the session token. Not a secret, but it names
/// the person to Apple, so it is kept the same way.
protocol AppleUserStore: Sendable {
    func read() -> String?
    func save(_ userID: String)
    func delete()
}

struct KeychainAppleUserStore: AppleUserStore {
    var service = "seasign.apple-user"
    var account = "default"

    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
    }

    func read() -> String? {
        var request = query
        request[kSecReturnData as String] = kCFBooleanTrue
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, let text = String(data: data, encoding: .utf8), !text.isEmpty
        else { return nil }
        return text
    }

    func save(_ userID: String) {
        let data = Data(userID.utf8)
        let update: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        if SecItemUpdate(query as CFDictionary, update as CFDictionary) == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(add as CFDictionary, nil)
        }
    }

    func delete() {
        SecItemDelete(query as CFDictionary)
    }
}

/// Apple's own Sign in with Apple button (`ASAuthorizationAppleIDButton`,
/// "Continue with Apple", white on the HUD's dark ground, as the HIG asks
/// for dark backgrounds). A tap only calls `action`; the request itself is
/// made by `AccountModel` through its `AppleSignInProvider`.
struct AppleSignInButton: UIViewRepresentable {
    var action: () -> Void

    func makeUIView(context: Context) -> ASAuthorizationAppleIDButton {
        let button = ASAuthorizationAppleIDButton(authorizationButtonType: .continue, authorizationButtonStyle: .white)
        button.cornerRadius = 0
        button.addTarget(context.coordinator, action: #selector(Coordinator.tapped), for: .touchUpInside)
        return button
    }

    func updateUIView(_ uiView: ASAuthorizationAppleIDButton, context: Context) {
        context.coordinator.action = action
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(action: action)
    }

    final class Coordinator: NSObject {
        var action: () -> Void
        init(action: @escaping () -> Void) { self.action = action }
        @objc func tapped() { action() }
    }
}

#if DEBUG
/// DEBUG and tests: a Sign in with Apple sheet that never shows. Answers
/// with what it is told and records every request.
@MainActor
final class FakeAppleSignIn: AppleSignInProvider {
    /// What the next requests answer, in order; the last one repeats.
    var answers: [Result<AppleCredential, AppleSignInFailure>]
    var state: AppleCredentialState = .authorized
    private(set) var requests: [(nonceHash: String, wantsEmail: Bool)] = []
    private(set) var stateChecks = 0
    /// While true, `credentialState` waits until `releaseStateChecks()`
    /// (task 239's review), so a test can see what runs before Apple answers.
    var holdsStateChecks = false
    private var heldStateChecks: [CheckedContinuation<Void, Never>] = []

    init(_ answers: [Result<AppleCredential, AppleSignInFailure>] = [.failure(.cancelled)]) {
        self.answers = answers
    }

    func requestCredential(nonceHash: String, wantsEmail: Bool) async throws(AppleSignInFailure) -> AppleCredential {
        requests.append((nonceHash, wantsEmail))
        let answer = answers.count > 1 ? answers.removeFirst() : (answers.first ?? .failure(.failed))
        return try answer.get()
    }

    func credentialState(userID: String) async -> AppleCredentialState {
        stateChecks += 1
        if holdsStateChecks {
            await withCheckedContinuation { heldStateChecks.append($0) }
        }
        return state
    }

    /// Lets every held `credentialState` answer, and holds no more.
    func releaseStateChecks() {
        holdsStateChecks = false
        let waiting = heldStateChecks
        heldStateChecks = []
        for continuation in waiting { continuation.resume() }
    }
}

extension AppleCredential {
    /// An obviously fake credential numbered `n`, so tests can tell tokens apart.
    static func sample(_ n: Int = 1) -> AppleCredential {
        AppleCredential(
            userID: "000000.sample-apple-user.0000",
            identityToken: AppleSecret("fake-identity-token-\(n)"),
            authorizationCode: AppleSecret("fake/auth+code=\(n)")
        )
    }
}
#endif
