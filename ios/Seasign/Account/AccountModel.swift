import Foundation
import Observation

/// When Sign in with Apple may be offered (task 14; plan
/// `plans/2026-11-24-account-and-subscription.md`, "The upgrade flow"). Pure.
///
/// Only to a person whose subscription is Subscribed (either tier) and who
/// has no session on this phone: never without a subscription, never
/// before a purchase (there is never an account without a subscription),
/// and not while the Keychain cannot be read (the person may be signed in).
enum AccountRules {
    static func offersSignIn(state: SubscriptionState, session: SessionStatus) -> Bool {
        state == .subscribed && session == .absent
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

/// The person's Seasign account on this phone (task 14): Sign in with Apple
/// after a purchase, linking the purchase to the account, signing out and
/// deleting the account. The one owner of the session token in the
/// Keychain: every sign-in, sign-out, deletion and ended session goes
/// through here, and each one tells AI search (`onSessionChange`), so AI
/// stops at once when the token goes (the hard rule needs a session).
///
/// Rules, all unit-tested:
/// - Sign in with Apple is offered only while `AccountRules.offersSignIn`,
///   and `signIn()` reads the subscription again before it shows Apple's
///   sheet: never without a subscription.
/// - Each attempt asks Apple for a new identity token and sends it with a
///   random nonce. `token_used` is never retried; a 500 (and a 401 that is
///   not `token_used`) is retried once with the same token; 503, 429 and no
///   answer stop with a note (a token whose answer was lost is never sent
///   again).
/// - The bearer is the sign-in's `set-auth-token`, kept only in the
///   Keychain store (`SessionTokenStore`); it never reaches a log, a
///   message or SwiftData.
/// - After sign-in, and after every purchase, upgrade or restore while
///   signed in, the purchase is linked (`POST /v1/subscription/link`). A
///   link that could not be made now (503, 429, no answer) is owed and
///   tried again when the app opens or on Try again.
/// - Only a 401 ends the session; 503 anywhere keeps it.
/// - Deletion asks Sign in with Apple once more for a fresh authorization
///   code and sends it with this phone's device token and Google token.
///   A 503 or no answer is tried once more with the same code; a 401 after
///   that means the account is gone.
@MainActor
@Observable
final class AccountModel {
    enum Busy: Equatable {
        case signingIn, linking, signingOut, deleting
    }

    /// What the last deletion said, for the notes shown after it.
    struct DeletionResult: Equatable {
        var appleAccessRevoked: Bool
        var subscriptionMayRenew: Bool
    }

    /// What the Keychain last said about the session token.
    private(set) var sessionStatus: SessionStatus = .unknown
    private(set) var busy: Busy?
    /// A line about the last action.
    private(set) var note: AccountNote?
    /// The sheet offered straight after a purchase (Settings presents it).
    var showsSetup = false
    /// Set by a finished deletion; kept while the app runs.
    private(set) var deletion: DeletionResult?
    /// The purchase still has to be linked to the account (kept in
    /// `UserDefaults`, which holds no secret: only that a link is owed).
    private(set) var linkOwed: Bool

    /// Called after every change to the session (AI search reads the
    /// Keychain again: `AISearchModel.refreshSessionStatus`).
    @ObservationIgnored var onSessionChange: (@MainActor () -> Void)?
    /// Called whenever what the Keychain says about the session changes,
    /// however it was noticed (an action, the app becoming active, Settings
    /// opening): Google push's permit (task 238, `SeasignApp.wireGooglePush`).
    @ObservationIgnored var onSessionStatusChange: (@MainActor (SessionStatus) -> Void)?

    @ObservationIgnored private let store: any SessionTokenStore
    @ObservationIgnored private let appleUsers: any AppleUserStore
    @ObservationIgnored private let auth: AuthClient
    @ObservationIgnored private let api: SeasignAPI
    @ObservationIgnored private let apple: any AppleSignInProvider
    /// The real subscription: what the offer and the sign-in go by.
    @ObservationIgnored private let subscription: any SubscriptionSource
    /// The current purchase's IDs and token (`StoreKitStorefront.currentPurchaseLink`).
    @ObservationIgnored private let purchaseLink: @MainActor () async -> PurchaseLink?
    @ObservationIgnored weak var google: (any AccountGoogleHooks)?
    @ObservationIgnored private let defaults: UserDefaults
    /// The wait before deletion's one retry.
    @ObservationIgnored private let retryDelay: Duration
    /// The last deletion attempt was not confirmed (503 or no answer): a
    /// 401 now means the account is gone. Memory only.
    @ObservationIgnored private(set) var deletionUnconfirmed = false
    /// Set for the DEBUG samples: nothing is ever sent or shown by Apple.
    @ObservationIgnored private(set) var isFrozen = false
    /// The last unwatch started by an ended session, for tests to wait on.
    @ObservationIgnored private(set) var pushStop: Task<Void, Never>?
    #if DEBUG
    /// DEBUG sample only (`-debugAccountDelete YES`): Settings shows the
    /// deletion confirmation as soon as the Subscription section appears.
    @ObservationIgnored var debugShowsDeletionConfirmation = false
    #endif

    static let linkOwedKey = "accountLinkOwed"

    /// `api` must read `store` (the app passes neither: both are the
    /// Keychain's).
    init(
        store: any SessionTokenStore = KeychainSessionTokenStore(),
        appleUsers: any AppleUserStore = KeychainAppleUserStore(),
        auth: AuthClient = AuthClient(),
        api: SeasignAPI? = nil,
        apple: any AppleSignInProvider,
        subscription: any SubscriptionSource,
        purchaseLink: @escaping @MainActor () async -> PurchaseLink?,
        defaults: UserDefaults = .standard,
        retryDelay: Duration = .seconds(2)
    ) {
        self.store = store
        self.appleUsers = appleUsers
        self.auth = auth
        self.api = api ?? SeasignAPI(session: store)
        self.apple = apple
        self.subscription = subscription
        self.purchaseLink = purchaseLink
        self.defaults = defaults
        self.retryDelay = retryDelay
        linkOwed = defaults.bool(forKey: Self.linkOwedKey)
        readSession()
    }

    // MARK: Reading

    var isSignedIn: Bool { sessionStatus == .present }

    /// The "Finish setting up your account" row and the sheet after a
    /// purchase: `AccountRules.offersSignIn` on the real subscription, and
    /// not straight after a deletion on this phone.
    var offersSignIn: Bool {
        deletion == nil && AccountRules.offersSignIn(state: subscription.access.state, session: sessionStatus)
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
        if status != .absent, showsSetup { showsSetup = false }
        return status
    }

    private func sessionChanged() {
        readSession()
        onSessionChange?()
    }

    private func setLinkOwed(_ owed: Bool) {
        linkOwed = owed
        defaults.set(owed, forKey: Self.linkOwedKey)
    }

    // MARK: After a purchase

    /// A purchase, an upgrade or a restore has just been confirmed
    /// Subscribed (`UpgradeModel`, never for a debug state). Signed in: the
    /// purchase is linked. Signed out: Sign in with Apple is offered.
    func purchaseCompleted() async {
        guard !isFrozen else { return }
        switch readSession() {
        case .present:
            setLinkOwed(true)
            guard busy == nil else { return }
            busy = .linking
            await performLink()
            busy = nil
        case .absent:
            if offersSignIn { showsSetup = true }
        case .unknown:
            break
        }
    }

    /// The sheet after a purchase was closed with Not now: the row in
    /// Settings stays.
    func notNow() {
        showsSetup = false
    }

    // MARK: Sign in

    /// Sign in with Apple, then the API's sign-in, then the link.
    func signIn() async {
        guard !isFrozen, busy == nil else { return }
        busy = .signingIn
        note = nil
        defer { busy = nil }
        // Never without a subscription: read again, whatever the row showed.
        let fresh = await subscription.refresh()
        guard deletion == nil, AccountRules.offersSignIn(state: fresh.state, session: readSession()) else { return }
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
        if answer == .failed || answer == .rejected {
            // The token is still unused after these two (task 236): once more
            // with the same token, never more.
            answer = await auth.signIn(identityToken: identityToken, nonce: nonce.raw)
        }
        switch answer {
        case .signedIn(let token):
            do {
                try store.save(token)
            } catch {
                // Not kept, so not usable: the server's session is ended.
                note = .notSaved
                await auth.signOut(token)
                readSession()
                return
            }
            appleUsers.save(credential.userID)
            deletionUnconfirmed = false
            showsSetup = false
            setLinkOwed(true)
            sessionChanged()
            await performLink()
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

    // MARK: Link

    /// Try again under a link that could not be made.
    func linkNow() async {
        guard !isFrozen, busy == nil, readSession() == .present else { return }
        busy = .linking
        await performLink()
        busy = nil
    }

    /// `POST /v1/subscription/link` with the current purchase. Nothing is
    /// sent without a purchase or without its purchase token. What the
    /// server answers about the subscription never turns anything on.
    private func performLink() async {
        guard let link = await purchaseLink() else {
            // No active purchase on this Apple Account: nothing to link.
            setLinkOwed(false)
            return
        }
        guard let token = link.appAccountToken else {
            // Bought outside the app: the server refuses it, so it is not sent.
            setLinkOwed(false)
            note = .notLinkable
            return
        }
        switch await api.linkSubscription(transactionID: link.transactionID, appAccountToken: token) {
        case .linked:
            setLinkOwed(false)
            if note?.isAboutLinking == true { note = nil }
        case .alreadyLinked:
            setLinkOwed(false)
            note = .alreadyLinked
        case .notLinkable:
            setLinkOwed(false)
            note = .notLinkable
        case .rateLimited, .unavailable:
            setLinkOwed(true)
            note = .linkLater
        case .sessionEnded:
            sessionDidEnd()
        case .signedOut:
            readSession()
        }
    }

    // MARK: The app opens

    /// The app came to the foreground: the Keychain is read again, Apple is
    /// asked whether the sign-in still stands, and an owed link is tried.
    func appBecameActive() async {
        guard !isFrozen else { return }
        guard readSession() == .present else { return }
        if let userID = appleUsers.read(), await apple.credentialState(userID: userID) == .revoked {
            // Removed under Settings > Apple Account > Sign in with Apple.
            await signOut()
            return
        }
        if linkOwed { await linkNow() }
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
        forgetAccount()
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
        forgetAccount()
        note = .sessionEnded
        sessionChanged()
        stopPush()
    }

    private func forgetAccount() {
        appleUsers.delete()
        setLinkOwed(false)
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
        var answer = await api.deleteAccount(appleCode: code, deviceToken: device, googleToken: googleToken)
        if answer == .unconfirmed || answer == .noAnswer {
            // It may have gone through with only the answer lost: once more,
            // with the same code (the server spends it only after deleting).
            deletionUnconfirmed = true
            try? await Task.sleep(for: retryDelay)
            answer = await api.deleteAccount(appleCode: code, deviceToken: device, googleToken: googleToken)
        }
        switch answer {
        case .deleted(let revoked, let mayRenew):
            finishDeletion(DeletionResult(appleAccessRevoked: revoked, subscriptionMayRenew: mayRenew), deviceSent: device != nil)
        case .sessionEnded:
            if deletionUnconfirmed {
                // After an unconfirmed attempt a 401 means it is gone; what
                // Apple and the subscription said is not known, so both
                // notes show.
                finishDeletion(DeletionResult(appleAccessRevoked: false, subscriptionMayRenew: true), deviceSent: device != nil)
            } else {
                sessionDidEnd()
            }
        case .unconfirmed, .noAnswer:
            deletionUnconfirmed = true
            note = .deletionUnconfirmed
        case .rateLimited:
            note = .tooManyTries
        case .failed:
            note = .deletionFailed
        case .signedOut:
            readSession()
        }
    }

    private func finishDeletion(_ result: DeletionResult, deviceSent: Bool) {
        try? store.delete()
        forgetAccount()
        deletionUnconfirmed = false
        deletion = result
        note = nil
        showsSetup = false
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
    /// a fake session in memory (never the real Keychain), a subscriber on
    /// the AI tier, and a Sign in with Apple that never shows. Nothing is
    /// ever sent: every action returns at once.
    /// `showingSetup`: the sheet offered after a purchase is open
    /// (`-debugAccount setupSheet`); `deleted`: the notes after a deletion
    /// whose revocation failed and whose subscription may renew
    /// (`-debugAccount deleted`).
    static func sample(signedIn: Bool, confirmingDeletion: Bool = false, showingSetup: Bool = false, deleted: Bool = false) -> AccountModel {
        let subscription = SubscriptionModel(store: FixedSubscriptionStore(standing: .ai))
        subscription.start()
        let model = AccountModel(
            store: InMemorySessionTokenStore(signedIn ? .sample : nil),
            appleUsers: InMemoryAppleUserStore(),
            auth: AuthClient(serverURL: URL(string: "https://sample.invalid")!, needsHTTPS: true),
            api: SeasignAPI(serverURL: URL(string: "https://sample.invalid")!, session: InMemorySessionTokenStore()),
            apple: FakeAppleSignIn(),
            subscription: subscription,
            purchaseLink: { nil },
            defaults: UserDefaults(suiteName: "seasign.debug-account") ?? .standard
        )
        model.isFrozen = true
        model.debugShowsDeletionConfirmation = confirmingDeletion
        if deleted { model.deletion = DeletionResult(appleAccessRevoked: false, subscriptionMayRenew: true) }
        model.showsSetup = showingSetup && !deleted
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
    case alreadyLinked
    case notLinkable
    case linkLater
    case sessionEnded
    case notSignedOut
    case deletionUnconfirmed
    case deletionFailed

    var text: String {
        switch self {
        case .appleFailed: AccountWords.appleFailed
        case .tokenUsed: AccountWords.tokenUsed
        case .signInRejected: AccountWords.signInRejected
        case .unavailable: AccountWords.unavailable
        case .tooManyTries: AccountWords.tooManyTries
        case .noAnswer: AccountWords.noAnswer
        case .notSaved: AccountWords.notSaved
        case .alreadyLinked: AccountWords.alreadyLinked
        case .notLinkable: AccountWords.notLinkable
        case .linkLater: AccountWords.linkLater
        case .sessionEnded: AccountWords.sessionEnded
        case .notSignedOut: AccountWords.notSignedOut
        case .deletionUnconfirmed: AccountWords.deletionUnconfirmed
        case .deletionFailed: AccountWords.deletionFailed
        }
    }

    /// Shown under the link's Try again.
    var offersLinkAgain: Bool { self == .linkLater }

    var isAboutLinking: Bool {
        switch self {
        case .alreadyLinked, .notLinkable, .linkLater: true
        default: false
        }
    }
}

/// Every string the account shows (task 14). The row's title is the plan's
/// own words; the rest is the implementer's draft for the user to approve.
enum AccountWords {
    // The row at the top of Settings, and the sheet after a purchase
    static let finishTitle = "Finish setting up your account"
    static let setupLine = "Your account keeps your settings on all your devices."
    static let notNow = "Not now"
    static let signingIn = "Signing in"

    // Signed in (the Subscription section)
    static let signedIn = "Signed in with Apple."
    static let signOut = "Sign out"
    static let signingOut = "Signing out"
    static let deleteAccount = "Delete account"
    static let deleting = "Deleting"
    static let tryAgain = "Try again"

    // The deletion confirmation (an alert)
    static let confirmTitle = "Delete your account?"
    static let confirmMessage = "This deletes your Seasign account and everything stored with it on Seasign's servers. What is on this iPhone stays. Deleting your account doesn't cancel your subscription. You'll confirm with Sign in with Apple."
    static let confirmDelete = "Delete account"
    static let confirmCancel = "Cancel"

    // After a deletion
    static let deleted = "Your account was deleted."
    static let appleAccessStillOn = "To stop using Sign in with Apple with Seasign, open Settings > Apple Account > Sign in with Apple, choose Seasign and remove it."
    static let subscriptionMayRenew = "Deleting your account doesn't cancel your subscription. To stop it renewing, use Manage subscription."

    // Notes
    static let appleFailed = "Sign in with Apple didn't finish. Try again."
    static let tokenUsed = "That sign-in was already used. Sign in with Apple again."
    static let signInRejected = "Seasign couldn't finish signing you in. Try again."
    static let unavailable = "Seasign accounts can't be reached right now. Try again later."
    static let tooManyTries = "Too many tries from this network. Try again in a minute."
    static let noAnswer = "Seasign couldn't be reached. Check your connection and try again."
    static let notSaved = "Your sign-in couldn't be saved on this iPhone. Try again."
    /// The brief's wording (task 14).
    static let alreadyLinked = "This subscription belongs to another Seasign account."
    static let notLinkable = "This purchase couldn't be linked to your account."
    static let linkLater = "Your subscription couldn't be linked to your account right now."
    static let sessionEnded = "You've been signed out."
    static let notSignedOut = "You couldn't be signed out on this iPhone. Try again."
    static let deletionUnconfirmed = "We couldn't confirm that your account was deleted. Try again."
    static let deletionFailed = "Your account couldn't be deleted right now. Try again."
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
