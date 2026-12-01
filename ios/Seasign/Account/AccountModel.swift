import Foundation
import Observation

/// When Sign in with Apple may be offered. Pure. Since task 257 (the app is
/// free, `plans/2026-12-01-free-app-own-ai-key.md`) accounts are free: it is
/// offered to anyone with no session on this phone (since task 260 on the
/// sign-in prompt, `AccountPromptView`, which every way into Settings shows
/// without a session), but not while the Keychain cannot be read (the
/// person may be signed in).
enum AccountRules {
    static func offersSignIn(session: SessionStatus) -> Bool {
        session == .absent
    }
}

/// What account deletion needs from the Google connection, and what the
/// account does to it when the session ends. `GoogleCalendarModel` in the app.
@MainActor
protocol AccountGoogleHooks: AnyObject {
    /// This phone's APNs device token, when the system has given one (only
    /// against a server that can push, and only while Google is connected).
    var accountDeviceToken: APNsDeviceToken? { get }
    /// A Google access token for stopping this phone's channels at Google,
    /// or nil (not connected, or none can be had now).
    func accountGoogleToken() async -> GoogleSecret?
    /// The session ended (401, sign-out): stop this phone's push channels
    /// (`POST /v1/google/unwatch`), the server cannot find them itself.
    func stopPushAfterSessionEnded() async
    /// The account was deleted with this phone's device token: the server
    /// deleted its channels, so forget them here without a request.
    func forgetPushAfterDeletion()
}

/// The person's Seasign account on this phone (task 14; free since task
/// 257): Sign in with Apple from Settings, signing out and deleting the
/// account. The one owner of the session token in the Keychain: every
/// sign-in, sign-out, deletion and ended session goes through here, and each
/// one tells AI search (`onSessionChange`), so AI stops at once when the
/// token goes. AI search runs on the person's own key (task 258); nothing
/// it hears from the server ends the session here.
///
/// Rules, all unit-tested:
/// - Sign in with Apple is offered only while `AccountRules.offersSignIn`
///   (no session on this phone), also after a deletion on this phone.
/// - Each attempt asks Apple for a new identity token and sends it with a
///   random nonce. `token_used` is never retried; a 500 is retried once with
///   the same token (task 236: the token is still unused); any other 401,
///   503, 429 and no answer stop with a note (a token whose answer was lost
///   is never sent again; task 239: a plain 401 is not retried, it gains
///   nothing and spends the 20-a-minute auth budget).
/// - The bearer is the sign-in's `set-auth-token`, kept only in the
///   Keychain store (`SessionTokenStore`); it never reaches a log, a
///   message or SwiftData. A token the Keychain will not delete is retired
///   (`RetiringSessionTokenStore`), so it is never sent again.
/// - Only a 401 ends the session; 503 anywhere keeps it.
/// - Apple saying the sign-in was revoked ends the session on this phone at
///   once, whatever else is running (task 239).
/// - Deletion asks Sign in with Apple once more for a fresh authorization
///   code and sends it with this phone's device token and Google token.
///   A 503 or no answer is tried once more with the same code. A 401 on
///   that retry means the account is gone only when the first answer was
///   503 `deletion_unavailable` or no answer at all (task 239): after
///   `auth_unavailable` nothing was deleted, so it is an ended session; a
///   503 whose code cannot be read is never read as a deletion. Nothing of
///   this outlives the tap.
@MainActor
@Observable
final class AccountModel {
    enum Busy: Equatable {
        case signingIn, signingOut, deleting
    }

    /// What the last deletion said, for the notes shown after it. (The
    /// server's answer also says whether a subscription may renew; since
    /// task 257 there are none, so it is not kept.)
    struct DeletionResult: Equatable {
        var appleAccessRevoked: Bool
    }

    /// What the Keychain last said about the session token.
    private(set) var sessionStatus: SessionStatus = .unknown
    private(set) var busy: Busy?
    /// A line about the last action.
    private(set) var note: AccountNote?
    /// Set by a finished deletion; kept while the app runs, until a new
    /// sign-in.
    private(set) var deletion: DeletionResult?

    /// Called after every change to the session (AI search reads the
    /// Keychain again: `AISearchModel.refreshSessionStatus`).
    @ObservationIgnored var onSessionChange: (@MainActor () -> Void)?
    /// Called whenever what the Keychain says about the session changes,
    /// however it was noticed (an action, the app becoming active, Settings
    /// opening): Google push's permit (task 238, `SeasignApp.wireGooglePush`).
    @ObservationIgnored var onSessionStatusChange: (@MainActor (SessionStatus) -> Void)?
    /// Sync (task 237): called when a session ends (sign-out or a 401:
    /// `.signedOut`, sync keeps its state for this account; Sign in with
    /// Apple revoked or account deletion: `.accountGone`, sync wipes it) and
    /// when a new one starts (`.signedIn` with the account's user ID from
    /// the sign-in answer, before the token is kept: a different or unknown
    /// account wipes it), before anything else hears of it
    /// (`SyncEngine.forget`). Local data stays. Nothing to do with AI.
    /// Returns false when sync's wipe did not save (task 237 rework round
    /// 4): a new session's token is then not kept.
    @ObservationIgnored var onSyncAccountChange: (@MainActor (SyncSessionChange) -> Bool)?

    @ObservationIgnored private let store: any SessionTokenStore
    @ObservationIgnored private let appleUsers: any AppleUserStore
    @ObservationIgnored private let auth: AuthClient
    @ObservationIgnored private let api: SeasignAPI
    @ObservationIgnored private let apple: any AppleSignInProvider
    @ObservationIgnored weak var google: (any AccountGoogleHooks)?
    /// The wait before deletion's one retry.
    @ObservationIgnored private let retryDelay: Duration
    /// Set for the DEBUG samples: nothing is ever sent or shown by Apple.
    @ObservationIgnored private(set) var isFrozen = false
    /// The last unwatch started by an ended session, for tests to wait on.
    @ObservationIgnored private(set) var pushStop: Task<Void, Never>?
    #if DEBUG
    /// DEBUG sample only (`-debugAccountDelete YES`): Settings shows the
    /// deletion confirmation as soon as the Account section appears.
    @ObservationIgnored var debugShowsDeletionConfirmation = false
    #endif

    /// `api` must read `store` (the app passes neither: both are the
    /// Keychain's).
    init(
        store: any SessionTokenStore = SessionTokenStores.app,
        appleUsers: any AppleUserStore = KeychainAppleUserStore(),
        auth: AuthClient = AuthClient(),
        api: SeasignAPI? = nil,
        apple: any AppleSignInProvider,
        retryDelay: Duration = .seconds(2)
    ) {
        self.store = store
        self.appleUsers = appleUsers
        self.auth = auth
        self.api = api ?? SeasignAPI(session: store)
        self.apple = apple
        self.retryDelay = retryDelay
        readSession()
    }

    // MARK: Reading

    var isSignedIn: Bool { sessionStatus == .present }

    /// Sign in with Apple in Settings' Account section
    /// (`AccountRules.offersSignIn`).
    var offersSignIn: Bool {
        AccountRules.offersSignIn(session: sessionStatus)
    }

    /// Whether Settings' Account section has anything under its header:
    /// the notes of a deletion, the signed-in rows, a note about an ended
    /// session, or the offer to sign in. Nothing while the Keychain cannot
    /// be read and nothing else is to say (task 257's review): the header
    /// is then hidden too.
    var sectionHasContent: Bool {
        deletion != nil || isSignedIn || note?.isAboutEndedSession == true || offersSignIn
    }

    /// Asks the Keychain again.
    func refreshSession() {
        readSession()
    }

    @discardableResult
    private func readSession() -> SessionStatus {
        let status: SessionStatus
        do {
            status = try store.read() == nil ? .absent : .present
        } catch {
            status = .unknown
        }
        if status != sessionStatus {
            sessionStatus = status
            onSessionStatusChange?(status)
        }
        return status
    }

    private func sessionChanged() {
        readSession()
        onSessionChange?()
    }

    // MARK: Sign in

    /// Sign in with Apple, then the API's sign-in.
    func signIn() async {
        guard !isFrozen, busy == nil else { return }
        busy = .signingIn
        note = nil
        defer { busy = nil }
        guard AccountRules.offersSignIn(session: readSession()) else { return }
        guard let nonce = SignInNonce() else {
            note = .appleFailed
            return
        }
        let credential: AppleCredential
        do {
            credential = try await apple.requestCredential(nonceHash: nonce.hashed, wantsEmail: true)
        } catch .cancelled {
            return
        } catch {
            note = .appleFailed
            return
        }
        guard let identityToken = credential.identityToken else {
            note = .appleFailed
            return
        }
        var answer = await auth.signIn(identityToken: identityToken, nonce: nonce.raw)
        if answer == .failed {
            // A 500 left the token unused (task 236): once more with the same
            // token, never more. A plain 401 is not retried (task 239).
            answer = await auth.signIn(identityToken: identityToken, nonce: nonce.raw)
        }
        switch answer {
        case .signedIn(let token, let account):
            // Sync hears of the account before the token is kept (task 237
            // rework round 3): what it kept for another account is wiped
            // first, so no stop in between leaves this session beside it.
            // A wipe that did not save (round 4) is a sign-in not saved:
            // another account's marks and deletions may still be there.
            let synced = onSyncAccountChange?(.signedIn(account: account)) ?? true
            let kept = synced && (try? store.save(token)) != nil
            guard kept else {
                // Not kept, so not usable: the server's session is ended.
                note = .notSaved
                await auth.signOut(token)
                readSession()
                return
            }
            appleUsers.save(credential.userID)
            // A new account: the notes of an earlier deletion go.
            deletion = nil
            sessionChanged()
        case .tokenUsed:
            note = .tokenUsed
        case .rejected, .failed:
            note = .signInRejected
        case .unavailable:
            note = .unavailable
        case .rateLimited:
            note = .tooManyTries
        case .noAnswer:
            note = .noAnswer
        }
    }

    // MARK: The app opens

    /// The app came to the foreground: Apple is asked whether the sign-in
    /// still stands (Today runs it through `ForegroundSteps`, before AI
    /// search).
    func appBecameActive() async {
        await checkAppleSignIn()
    }

    /// Asks Apple whether the sign-in still stands. Revoked (removed under
    /// Settings > Apple Account > Sign in with Apple) or not found: the
    /// token leaves the Keychain at once, even while another action runs
    /// (task 239), so nothing is sent with it from now on; then the server
    /// is told, best effort.
    func checkAppleSignIn() async {
        guard !isFrozen, readSession() == .present, let userID = appleUsers.read() else { return }
        guard await apple.credentialState(userID: userID) == .revoked, readSession() == .present else { return }
        let token = store.current()
        try? store.delete()
        forgetAccount(.accountGone)
        note = nil
        sessionChanged()
        stopPush()
        if let token, readSession() != .present { await auth.signOut(token) }
    }

    // MARK: Sign out and ended sessions

    /// Sign out: the token leaves the Keychain first, then the server is
    /// told (best effort). AI search stops at once.
    func signOut() async {
        guard !isFrozen, busy == nil else { return }
        busy = .signingOut
        note = nil
        defer { busy = nil }
        let token = store.current()
        do {
            try store.delete()
        } catch {
            note = .notSignedOut
            readSession()
            return
        }
        forgetAccount(.signedOut)
        sessionChanged()
        stopPush()
        if let token { await auth.signOut(token) }
    }

    /// A route answered 401 (this model's calls, and AI search's through
    /// the app's wiring): the session has ended. The token goes, AI stops
    /// and this phone's push channels are stopped.
    func sessionDidEnd() {
        guard !isFrozen else { return }
        try? store.delete()
        forgetAccount(.signedOut)
        note = .sessionEnded
        sessionChanged()
        stopPush()
    }

    /// `sync`: what sync is told. Sign-out and a 401 keep its state for this
    /// account (`.signedOut`); a revoke or a deletion wipes it (`.accountGone`).
    private func forgetAccount(_ sync: SyncSessionChange) {
        _ = onSyncAccountChange?(sync)
        appleUsers.delete()
    }

    private func stopPush() {
        guard let google else { return }
        pushStop = Task { await google.stopPushAfterSessionEnded() }
    }

    // MARK: Delete

    /// Deletes the account, after the person confirmed: a fresh
    /// authorization code from Sign in with Apple (a cancel stops here and
    /// deletes nothing; a sheet that fails does not block the deletion, the
    /// access is then not revoked and the note says how to remove it), then
    /// `DELETE /v1/account`.
    func deleteAccount() async {
        guard !isFrozen, busy == nil, readSession() == .present else { return }
        busy = .deleting
        note = nil
        defer { busy = nil }
        var code: AppleSecret?
        if let nonce = SignInNonce() {
            do {
                code = try await apple.requestCredential(nonceHash: nonce.hashed, wantsEmail: false).authorizationCode
            } catch .cancelled {
                return
            } catch {
                code = nil
            }
        }
        let device = google?.accountDeviceToken
        let googleToken = await google?.accountGoogleToken()
        // Both only for this tap (task 239): a later, separate tap starts
        // with neither, and nothing of them is kept.
        // The first answer was 503 `deletion_unavailable` or no answer: the
        // deletion may have gone through, so a 401 on the retry means it did.
        var mayHaveDeleted = false
        // Some answer left it unknown whether anything was deleted (a 503
        // whose code cannot be read, or the above): never "deleted" without
        // proof, and never "nothing happened" either.
        var inDoubt = false
        var answer = await api.deleteAccount(appleCode: code, deviceToken: device, googleToken: googleToken)
        switch answer {
        case .unconfirmed, .noAnswer:
            mayHaveDeleted = true
            inDoubt = true
        case .unclear:
            inDoubt = true
        default:
            break
        }
        if [.unconfirmed, .noAnswer, .notChecked, .unclear].contains(answer) {
            // Once more, with the same code (the server spends it only after
            // deleting). After `auth_unavailable` nothing was deleted; the
            // retry is only another try.
            try? await Task.sleep(for: retryDelay)
            answer = await api.deleteAccount(appleCode: code, deviceToken: device, googleToken: googleToken)
            if [.unconfirmed, .noAnswer, .unclear].contains(answer) { inDoubt = true }
        }
        switch answer {
        case .deleted(let revoked):
            finishDeletion(DeletionResult(appleAccessRevoked: revoked), deviceSent: device != nil)
        case .sessionEnded:
            if mayHaveDeleted {
                // After `deletion_unavailable` or a lost answer a 401 means
                // it is gone; what Apple said is not known, so its note shows.
                finishDeletion(DeletionResult(appleAccessRevoked: false), deviceSent: device != nil)
            } else {
                // The session ended (it may simply have expired). After a
                // 503 whose code was unreadable the deletion is not known.
                sessionDidEnd()
                if inDoubt { note = .signedOutDeletionUnconfirmed }
            }
        case .unconfirmed, .noAnswer, .unclear:
            note = .deletionUnconfirmed
        case .notChecked:
            note = inDoubt ? .deletionUnconfirmed : .unavailable
        case .rateLimited:
            note = inDoubt ? .deletionUnconfirmed : .tooManyTries
        case .failed:
            note = inDoubt ? .deletionUnconfirmed : .deletionFailed
        case .signedOut:
            readSession()
        }
    }

    private func finishDeletion(_ result: DeletionResult, deviceSent: Bool) {
        try? store.delete()
        forgetAccount(.accountGone)
        deletion = result
        note = nil
        sessionChanged()
        if deviceSent {
            google?.forgetPushAfterDeletion()
        } else {
            stopPush()
        }
    }

    // MARK: DEBUG

    #if DEBUG
    /// A frozen sample for screenshots (`-debugAccount signedIn|signedOut`):
    /// a fake session in memory (never the real Keychain) and a Sign in with
    /// Apple that never shows. Nothing is ever sent: every action returns at
    /// once. `deleted`: the notes after a deletion whose revocation failed
    /// (`-debugAccount deleted`); `endedUnconfirmed`: signed out by a 401
    /// during a deletion whose outcome is not known (`-debugAccount
    /// endedUnconfirmed`, task 239).
    static func sample(
        signedIn: Bool,
        confirmingDeletion: Bool = false,
        deleted: Bool = false,
        endedUnconfirmed: Bool = false
    ) -> AccountModel {
        let model = AccountModel(
            store: InMemorySessionTokenStore(signedIn ? .sample : nil),
            appleUsers: InMemoryAppleUserStore(),
            auth: AuthClient(serverURL: URL(string: "https://sample.invalid")!, needsHTTPS: true),
            api: SeasignAPI(serverURL: URL(string: "https://sample.invalid")!, session: InMemorySessionTokenStore()),
            apple: FakeAppleSignIn()
        )
        model.isFrozen = true
        model.debugShowsDeletionConfirmation = confirmingDeletion
        if deleted { model.deletion = DeletionResult(appleAccessRevoked: false) }
        if endedUnconfirmed { model.note = .signedOutDeletionUnconfirmed }
        return model
    }
    #endif
}

/// A line the account part of Settings shows after an action.
enum AccountNote: Equatable, Sendable {
    case appleFailed
    case tokenUsed
    case signInRejected
    case unavailable
    case tooManyTries
    case noAnswer
    case notSaved
    case sessionEnded
    case notSignedOut
    case deletionUnconfirmed
    case deletionFailed
    /// A 401 ended the session during a deletion whose outcome is not known
    /// (task 239).
    case signedOutDeletionUnconfirmed

    var text: String {
        switch self {
        case .appleFailed: AccountWords.appleFailed
        case .tokenUsed: AccountWords.tokenUsed
        case .signInRejected: AccountWords.signInRejected
        case .unavailable: AccountWords.unavailable
        case .tooManyTries: AccountWords.tooManyTries
        case .noAnswer: AccountWords.noAnswer
        case .notSaved: AccountWords.notSaved
        case .sessionEnded: AccountWords.sessionEnded
        case .notSignedOut: AccountWords.notSignedOut
        case .deletionUnconfirmed: AccountWords.deletionUnconfirmed
        case .deletionFailed: AccountWords.deletionFailed
        case .signedOutDeletionUnconfirmed: AccountWords.signedOutDeletionUnconfirmed
        }
    }

    /// Said once the person is signed out (shown even where the signed-in
    /// rows are gone).
    var isAboutEndedSession: Bool {
        self == .sessionEnded || self == .signedOutDeletionUnconfirmed
    }
}

/// Every string the account shows (task 14). Approved by the user on
/// 2026-11-30, and task 257's on 2026-12-01.
enum AccountWords {
    // The Account section of Settings (task 257)
    /// Approved by the user on 2026-12-01 (task 257): the section's title.
    static let sectionTitle = "Account"
    static let setupLine = "Your account keeps your settings on all your devices."
    static let signingIn = "Signing in"

    // Signed in
    static let signedIn = "Signed in with Apple."
    static let signOut = "Sign out"
    static let signingOut = "Signing out"
    static let deleteAccount = "Delete account"
    static let deleting = "Deleting"
    static let tryAgain = "Try again"

    // The deletion confirmation (an alert)
    static let confirmTitle = "Delete your account?"
    /// Approved by the user on 2026-12-01 (task 257), without the sentence
    /// about the subscription.
    static let confirmMessage = "This deletes your Seasign account and everything stored with it on Seasign's servers. What is on this iPhone stays. You'll confirm with Sign in with Apple."
    static let confirmDelete = "Delete account"
    static let confirmCancel = "Cancel"

    // After a deletion
    static let deleted = "Your account was deleted."
    static let appleAccessStillOn = "To stop using Sign in with Apple with Seasign, open Settings > Apple Account > Sign in with Apple, choose Seasign and remove it."

    // Notes
    static let appleFailed = "Sign in with Apple didn't finish. Try again."
    static let tokenUsed = "That sign-in was already used. Sign in with Apple again."
    static let signInRejected = "Seasign couldn't finish signing you in. Try again."
    static let unavailable = "Seasign accounts can't be reached right now. Try again later."
    static let tooManyTries = "Too many tries from this network. Try again in a minute."
    static let noAnswer = "Seasign couldn't be reached. Check your connection and try again."
    static let notSaved = "Your sign-in couldn't be saved on this iPhone. Try again."
    static let sessionEnded = "You've been signed out."
    static let notSignedOut = "You couldn't be signed out on this iPhone. Try again."
    static let deletionUnconfirmed = "We couldn't confirm that your account was deleted. Try again."
    static let deletionFailed = "Your account couldn't be deleted right now. Try again."
    /// Task 239; approved by the user on 2026-11-30.
    static let signedOutDeletionUnconfirmed = "You've been signed out. We couldn't confirm that your account was deleted."
}

/// What Today does when the scene becomes active (and at launch while it is
/// active), in this order (task 239): Apple is asked whether the sign-in
/// still stands, so a person who removed Sign in with Apple is signed out
/// before any search; then the Keychain is read again for AI search (the
/// session and the key) and its automatic search runs.
@MainActor
enum ForegroundSteps {
    static func run(account: AccountModel, ai: AISearchModel) async {
        await account.checkAppleSignIn()
        ai.refreshSessionStatus()
        ai.refreshKeyStatus()
        await ai.refreshIfDue()
    }
}

#if DEBUG
/// The Apple user ID in memory, for tests and the DEBUG samples.
final class InMemoryAppleUserStore: AppleUserStore, @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?

    init(_ value: String? = nil) {
        self.value = value
    }

    func read() -> String? { lock.withLock { value } }
    func save(_ userID: String) { lock.withLock { value = userID } }
    func delete() { lock.withLock { value = nil } }
}
#endif
