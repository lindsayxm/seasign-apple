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
///   random nonce. `token_used` is never retried; a 500 is retried once with
///   the same token (task 236: the token is still unused); any other 401,
///   503, 429 and no answer stop with a note (a token whose answer was lost
///   is never sent again; task 239: a plain 401 is not retried, it gains
///   nothing and spends the 20-a-minute auth budget).
/// - The bearer is the sign-in's `set-auth-token`, kept only in the
///   Keychain store (`SessionTokenStore`); it never reaches a log, a
///   message or SwiftData. A token the Keychain will not delete is retired
///   (`RetiringSessionTokenStore`), so it is never sent again.
/// - After sign-in, after every purchase, upgrade or restore while signed
///   in, and when a subscription read that lands shows a current
///   transaction or product other than the one last linked (an upgrade in
///   Apple's Manage Subscription sheet; task 239), the purchase is linked
///   (`POST /v1/subscription/link`): one attempt per change. A link that
///   could not be made now (503, 500, 429, no answer) is owed and tried
///   again when the app opens, but not before its wait (15 minutes,
///   doubling to 6 hours; a 429's own wait if longer); Try again does not
///   wait. A 400, 409 or 422 settles it: not tried again for that purchase.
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
    /// Called after a new sign-in, and after a link whose answer says the
    /// subscription is active on the AI tier (task 239): AI search forgets
    /// a remembered 403 (`AISearchModel.forgetServerRefusal`). It turns
    /// nothing on: the hard rule's four checks and the server still decide
    /// every search.
    @ObservationIgnored var onAIRefusalMayBeStale: (@MainActor () -> Void)?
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
    /// Sync (task 237): a link answered 200, so a 403 pause on sync may be
    /// over (`SyncEngine.subscriptionLinked`). Nothing to do with AI.
    @ObservationIgnored var onSubscriptionLinked: (@MainActor () -> Void)?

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
    /// The clock the owed link's wait is judged against.
    @ObservationIgnored private let now: @Sendable () -> Date
    /// Set for the DEBUG samples: nothing is ever sent or shown by Apple.
    @ObservationIgnored private(set) var isFrozen = false
    /// The last unwatch started by an ended session, for tests to wait on.
    @ObservationIgnored private(set) var pushStop: Task<Void, Never>?
    /// The last link started because a subscription read showed a new
    /// purchase (task 239), for tests to wait on.
    @ObservationIgnored private(set) var changeLink: Task<Void, Never>?
    /// The purchase that link was for (memory only): the gate's
    /// `purchaseCompleted` for the same purchase then sends nothing more.
    @ObservationIgnored private var changeLinkKey: String?
    #if DEBUG
    /// DEBUG sample only (`-debugAccountDelete YES`): Settings shows the
    /// deletion confirmation as soon as the Subscription section appears.
    @ObservationIgnored var debugShowsDeletionConfirmation = false
    #endif

    static let linkOwedKey = "accountLinkOwed"
    /// When an owed link may be tried again on its own (a `Date`).
    static let linkRetryAtKey = "accountLinkRetryAt"
    /// Owed-link failures in a row.
    static let linkFailuresKey = "accountLinkFailures"
    /// The purchase whose link was last settled (answered 200, 409, 422 or
    /// 400, or not sendable): `PurchaseLink.linkKey`, its transaction ID and
    /// product ID. Never the purchase token.
    static let linkSettledKey = "accountLinkSettled"
    /// The purchase whose link was last attempted (`PurchaseLink.linkKey`).
    static let linkAttemptedKey = "accountLinkAttempted"

    static let firstLinkWait: TimeInterval = 15 * 60
    static let longestLinkWait: TimeInterval = 6 * 60 * 60

    /// The wait after `failures` owed-link failures in a row: 15 minutes,
    /// then 30, 1 hour, 2, 4, and 6 hours from then on.
    static func linkWait(afterFailures failures: Int) -> TimeInterval {
        let doublings = min(max(failures, 1) - 1, 10)
        return min(firstLinkWait * Double(1 << doublings), longestLinkWait)
    }

    /// `api` must read `store` (the app passes neither: both are the
    /// Keychain's).
    init(
        store: any SessionTokenStore = SessionTokenStores.app,
        appleUsers: any AppleUserStore = KeychainAppleUserStore(),
        auth: AuthClient = AuthClient(),
        api: SeasignAPI? = nil,
        apple: any AppleSignInProvider,
        subscription: any SubscriptionSource,
        purchaseLink: @escaping @MainActor () async -> PurchaseLink?,
        defaults: UserDefaults = .standard,
        retryDelay: Duration = .seconds(2),
        now: @escaping @Sendable () -> Date = { Date() }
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
        self.now = now
        linkOwed = defaults.bool(forKey: Self.linkOwedKey)
        readSession()
        subscription.whenJudged { [weak self] access in
            self?.subscriptionJudged(access)
        }
    }

    // MARK: Reading

    var isSignedIn: Bool { sessionStatus == .present }

    /// A sign-in or a link is under way (sync waits for it: before the link
    /// lands the server would answer 403).
    var isLinking: Bool { busy == .signingIn || busy == .linking }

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

    /// When an owed link may be tried again on its own; nil is now. A stored
    /// time is believed only while it is in the future and at most
    /// `longestLinkWait` ahead (task 239's review, as AI search's stored
    /// wait): a clock moved back cannot hold the retry off for long.
    var linkRetryAt: Date? {
        guard let stored = defaults.object(forKey: Self.linkRetryAtKey) as? Date else { return nil }
        let ahead = stored.timeIntervalSince(now())
        guard ahead > 0, ahead <= Self.longestLinkWait else { return nil }
        return stored
    }

    var linkFailuresInARow: Int {
        defaults.integer(forKey: Self.linkFailuresKey)
    }

    /// A link failed for now: owed, and not tried again on its own before
    /// the wait (at least `atLeast` seconds, a 429's `Retry-After`).
    private func linkFailed(atLeast seconds: TimeInterval = 0) {
        setLinkOwed(true)
        let failures = linkFailuresInARow + 1
        defaults.set(failures, forKey: Self.linkFailuresKey)
        let wait = max(Self.linkWait(afterFailures: failures), seconds)
        defaults.set(now().addingTimeInterval(wait), forKey: Self.linkRetryAtKey)
        note = .linkLater
    }

    /// The link for `key` has its answer (or cannot be sent): not owed, and
    /// not tried again for that purchase.
    private func linkSettled(_ key: String?) {
        setLinkOwed(false)
        resetLinkWait()
        if let key { defaults.set(key, forKey: Self.linkSettledKey) }
    }

    private func resetLinkWait() {
        defaults.removeObject(forKey: Self.linkRetryAtKey)
        defaults.removeObject(forKey: Self.linkFailuresKey)
    }

    // MARK: After a purchase

    /// A purchase, an upgrade or a restore has just been confirmed
    /// Subscribed (`UpgradeModel`, never for a debug state). Signed in: the
    /// purchase is linked. Signed out: Sign in with Apple is offered, also
    /// after a deletion on this phone (task 239: the person has just paid
    /// again, so the notes of the old deletion go).
    func purchaseCompleted() async {
        guard !isFrozen else { return }
        if deletion != nil { deletion = nil }
        switch readSession() {
        case .present:
            // The read that confirmed this purchase may have started its
            // link (`subscriptionJudged`): it answers first, and if it was
            // for this purchase nothing more is sent (once is enough; a
            // failure there is owed and waits like any other).
            await changeLink?.value
            let link = await purchaseLink()
            if let key = link?.linkKey, key == changeLinkKey {
                changeLinkKey = nil
                return
            }
            setLinkOwed(true)
            guard busy == nil else {
                // A new purchase does not wait out an older failure's wait.
                resetLinkWait()
                return
            }
            busy = .linking
            await performLink(link)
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
            showsSetup = false
            setLinkOwed(true)
            sessionChanged()
            // A new session: a 403 remembered from before it may be stale.
            onAIRefusalMayBeStale?()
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

    /// Try again under a link that could not be made: does not wait.
    func linkNow() async {
        guard !isFrozen, busy == nil, readSession() == .present else { return }
        busy = .linking
        await performLink()
        busy = nil
    }

    /// An owed link, tried on its own (the app opening) only once its wait
    /// has passed.
    func linkIfDue() async {
        guard !isFrozen, linkOwed, readSession() == .present else { return }
        if let retryAt = linkRetryAt, now() < retryAt { return }
        await linkNow()
    }

    /// `POST /v1/subscription/link` with the current purchase (or `given`,
    /// read just before). Nothing is sent without a purchase or without its
    /// purchase token. What the server answers about the subscription never
    /// turns anything on; an answer that it is active on the AI tier only
    /// lets AI search forget a remembered 403.
    private func performLink(_ given: PurchaseLink? = nil) async {
        let found: PurchaseLink?
        if let given { found = given } else { found = await purchaseLink() }
        guard let link = found else {
            // No active purchase on this Apple Account: nothing to link.
            setLinkOwed(false)
            resetLinkWait()
            return
        }
        guard let token = link.appAccountToken else {
            // Bought outside the app: the server refuses it, so it is not sent.
            linkSettled(link.linkKey)
            note = .notLinkable
            return
        }
        defaults.set(link.linkKey, forKey: Self.linkAttemptedKey)
        let answer = await api.linkSubscription(transactionID: link.transactionID, appAccountToken: token)
        // The session may have ended meanwhile (Apple said the sign-in was
        // revoked): what this answer says is no longer this session's.
        guard answer == .sessionEnded || readSession() == .present else { return }
        switch answer {
        case .linked(let aiActive):
            linkSettled(link.linkKey)
            if note?.isAboutLinking == true { note = nil }
            if aiActive { onAIRefusalMayBeStale?() }
            onSubscriptionLinked?()
        case .alreadyLinked:
            linkSettled(link.linkKey)
            note = .alreadyLinked
        case .notLinkable, .invalidRequest:
            // The same request would be refused again (task 239: a 400 is
            // not retried on every foreground).
            linkSettled(link.linkKey)
            note = .notLinkable
        case .rateLimited(let seconds):
            linkFailed(atLeast: TimeInterval(seconds))
        case .unavailable:
            linkFailed()
        case .sessionEnded:
            sessionDidEnd()
        case .signedOut:
            readSession()
        }
    }

    /// After every subscription read that lands (task 239): signed in and
    /// Subscribed, a current purchase other than the one last linked (an
    /// upgrade made in Apple's Manage Subscription sheet never reaches
    /// `purchaseCompleted`; a renewal is a new transaction too) is linked,
    /// once per purchase. A failed attempt is then owed and waits like any
    /// other; a read meanwhile sends nothing more.
    private func subscriptionJudged(_ access: SubscriptionAccess) {
        guard !isFrozen, busy == nil, access.state == .subscribed, sessionStatus == .present else { return }
        changeLink = Task { [weak self] in await self?.linkIfPurchaseChanged() }
    }

    private func linkIfPurchaseChanged() async {
        guard let link = await purchaseLink() else { return }
        let key = link.linkKey
        guard key != defaults.string(forKey: Self.linkSettledKey),
              key != defaults.string(forKey: Self.linkAttemptedKey),
              busy == nil, readSession() == .present
        else { return }
        busy = .linking
        changeLinkKey = key
        setLinkOwed(true)
        await performLink(link)
        busy = nil
    }

    // MARK: The app opens

    /// The app came to the foreground: Apple is asked whether the sign-in
    /// still stands, then an owed link whose wait has passed is tried.
    /// Today runs the two apart (`ForegroundSteps`), with AI search between.
    func appBecameActive() async {
        await checkAppleSignIn()
        await linkIfDue()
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
        setLinkOwed(false)
        resetLinkWait()
        defaults.removeObject(forKey: Self.linkSettledKey)
        defaults.removeObject(forKey: Self.linkAttemptedKey)
        changeLinkKey = nil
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
        case .deleted(let revoked, let mayRenew):
            finishDeletion(DeletionResult(appleAccessRevoked: revoked, subscriptionMayRenew: mayRenew), deviceSent: device != nil)
        case .sessionEnded:
            if mayHaveDeleted {
                // After `deletion_unavailable` or a lost answer a 401 means
                // it is gone; what Apple and the subscription said is not
                // known, so both notes show.
                finishDeletion(DeletionResult(appleAccessRevoked: false, subscriptionMayRenew: true), deviceSent: device != nil)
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
    /// (`-debugAccount deleted`); `endedUnconfirmed`: signed out by a 401
    /// during a deletion whose outcome is not known (`-debugAccount
    /// endedUnconfirmed`, task 239).
    static func sample(
        signedIn: Bool,
        confirmingDeletion: Bool = false,
        showingSetup: Bool = false,
        deleted: Bool = false,
        endedUnconfirmed: Bool = false
    ) -> AccountModel {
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
    case alreadyLinked
    case notLinkable
    case linkLater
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
        case .alreadyLinked: AccountWords.alreadyLinked
        case .notLinkable: AccountWords.notLinkable
        case .linkLater: AccountWords.linkLater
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
    /// Task 239: the implementer's draft for the user to approve.
    static let signedOutDeletionUnconfirmed = "You've been signed out. We couldn't confirm that your account was deleted."
}

extension PurchaseLink {
    /// What the account remembers of a linked purchase (task 239): its
    /// transaction ID and product ID. Never the purchase token.
    var linkKey: String { "\(transactionID):\(productID)" }
}

/// What Today does when the scene becomes active (and at launch while it is
/// active), in this order (task 239): Apple is asked whether the sign-in
/// still stands, so a person who removed Sign in with Apple is signed out
/// before any search; then the Keychain is read again for AI search and its
/// automatic search runs, beside the owed link.
@MainActor
enum ForegroundSteps {
    static func run(account: AccountModel, ai: AISearchModel) async {
        await account.checkAppleSignIn()
        ai.refreshSessionStatus()
        async let search: Void = ai.refreshIfDue()
        async let link: Void = account.linkIfDue()
        _ = await (search, link)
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
