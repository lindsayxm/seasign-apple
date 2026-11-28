import Foundation
import Security
import SwiftData
import Testing

@testable import Seasign

// Task 239: the follow-ups from task 14's review. Each suite names the item
// it pins; each test fails without its fix.

/// AI search and the account on one session store, as in the app.
@MainActor
private func accountAndAI(
    _ standing: SubscriptionStanding = .ai,
    token: SessionToken?,
    stub: AccountStub = AccountStub(),
    discover: DiscoverStub,
    wrap: ((InMemorySessionTokenStore, UserDefaults) -> any SessionTokenStore)? = nil,
    refusal: AISearchProblem? = nil
) throws -> (AccountHarness, AISearchModel) {
    let h = AccountHarness(standing, stub: stub, store: InMemorySessionTokenStore(token), wrap: wrap)
    let context = try inMemoryContext()
    let row = SkyStore(context: context).settings()
    row.aiModeRaw = AIMode.aiSearch.rawValue
    row.aiInterestsText = "tide pools"
    row.aiSharingConfirmed = true
    // Kept until tomorrow (the model runs on the real clock here).
    row.aiServerRefusalRaw = AISearchModel.refusalRaw(refusal, until: Date().addingTimeInterval(86_400))
    try context.save()
    let ai = AISearchModel(
        api: stubbedDiscoverAPI(discover, session: h.store),
        context: context,
        sessionStore: h.store,
        feed: FeedModel(api: stubbedFeedAPI(FeedStub()), context: context),
        subscription: TestSubscription(standing)
    )
    ai.setAppActive(true)
    h.account.onSessionChange = { [weak ai] in ai?.refreshSessionStatus() }
    h.account.onAIRefusalMayBeStale = { [weak ai] in ai?.forgetServerRefusal() }
    ai.sessionEnded = { [weak account = h.account] in account?.sessionDidEnd() }
    return (h, ai)
}

/// Waits (a bounded number of turns) until `condition` holds.
@MainActor
private func waitUntil(_ condition: () -> Bool) async {
    var turns = 0
    while !condition(), turns < 400 {
        try? await Task.sleep(for: .milliseconds(5))
        turns += 1
    }
}

// MARK: Item 1: "Your account was deleted" only when it was

@Suite @MainActor struct AccountDeletionProofTests {
    /// 503 `auth_unavailable` means nothing was deleted: a 401 on the retry
    /// is an ended session (an expired one, say), never a deletion.
    @Test func authUnavailableThenA401IsAnEndedSession() async {
        let stub = AccountStub()
        stub.answer(AccountStub.account, AccountStub.error(503, "auth_unavailable"), AccountStub.error(401, "unauthorized"))
        let h = AccountHarness(token: .sample, stub: stub)
        await h.account.deleteAccount()
        await h.account.pushStop?.value
        #expect(stub.requests(AccountStub.account).count == 2)
        #expect(h.account.deletion == nil)
        #expect(h.account.note == .sessionEnded)
        #expect(h.memory.stored == nil)
        #expect(h.google.forgets == 0)
        #expect(h.google.stops == 1)
    }

    /// `deletion_unavailable` or no answer at all, then a 401 on the retry:
    /// the account is gone.
    @Test(arguments: [AccountStub.error(503, "deletion_unavailable"), AccountStub.noAnswer])
    func mayHaveDeletedThenA401IsDeleted(_ first: AccountStub.Answer) async {
        let stub = AccountStub()
        stub.answer(AccountStub.account, first, AccountStub.error(401, "unauthorized"))
        let h = AccountHarness(token: .sample, stub: stub)
        await h.account.deleteAccount()
        #expect(stub.requests(AccountStub.account).count == 2)
        #expect(h.account.deletion == .init(appleAccessRevoked: false, subscriptionMayRenew: true))
        #expect(h.account.note == nil)
        #expect(h.memory.stored == nil)
    }

    /// A request that never reached the server (no connection, no host, TLS
    /// refused; task 239's review) is read as "not checked": a 401 on the
    /// retry is an ended session, never a deletion.
    @Test(arguments: [
        URLError.Code.notConnectedToInternet, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost,
        .dataNotAllowed, .internationalRoamingOff, .secureConnectionFailed,
        .serverCertificateHasBadDate, .serverCertificateUntrusted, .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
    ])
    func neverSentThenA401IsAnEndedSession(_ code: URLError.Code) async {
        let stub = AccountStub()
        stub.answer(AccountStub.account, AccountStub.Answer(status: 0, fails: true, failure: code), AccountStub.error(401, "unauthorized"))
        let h = AccountHarness(token: .sample, stub: stub)
        await h.account.deleteAccount()
        #expect(stub.requests(AccountStub.account).count == 2)
        #expect(h.account.deletion == nil)
        #expect(h.account.note == .sessionEnded)
        #expect(h.memory.stored == nil)
    }

    /// Never sent twice: nothing was deleted, so the note says try later
    /// (not "unconfirmed"), and the session stays.
    @Test func neverSentTwiceSaysTryLater() async {
        let stub = AccountStub()
        stub.answer(AccountStub.account, AccountStub.Answer(status: 0, fails: true, failure: .notConnectedToInternet))
        let h = AccountHarness(token: .sample, stub: stub)
        await h.account.deleteAccount()
        #expect(h.account.deletion == nil)
        #expect(h.account.note == .unavailable)
        #expect(h.memory.stored == .sample)
    }

    /// A time-out or a connection lost mid-way may have reached the server:
    /// still "unconfirmed", so a 401 on the retry means the account is gone.
    @Test(arguments: [URLError.Code.timedOut, .networkConnectionLost])
    func mayHaveArrivedThenA401IsDeleted(_ code: URLError.Code) async {
        let stub = AccountStub()
        stub.answer(AccountStub.account, AccountStub.Answer(status: 0, fails: true, failure: code), AccountStub.error(401, "unauthorized"))
        let h = AccountHarness(token: .sample, stub: stub)
        await h.account.deleteAccount()
        #expect(h.account.deletion == .init(appleAccessRevoked: false, subscriptionMayRenew: true))
        #expect(h.memory.stored == nil)
    }

    /// A 503 whose code cannot be read (an unknown code, a body that is not
    /// the API's): never "deleted". Alone it is unconfirmed; with a 401
    /// after it the session is over and the note says the deletion is not
    /// confirmed.
    @Test(arguments: [
        AccountStub.error(503, "something_else"),
        AccountStub.Answer(status: 503, json: "<html>Service Unavailable</html>"),
    ])
    func anUnreadable503IsNeverADeletion(_ first: AccountStub.Answer) async {
        let alone = AccountStub()
        alone.answer(AccountStub.account, first)
        let h1 = AccountHarness(token: .sample, stub: alone)
        await h1.account.deleteAccount()
        #expect(alone.requests(AccountStub.account).count == 2)
        #expect(h1.account.deletion == nil)
        #expect(h1.account.note == .deletionUnconfirmed)
        #expect(h1.memory.stored == .sample)

        let stub = AccountStub()
        stub.answer(AccountStub.account, first, AccountStub.error(401, "unauthorized"))
        let h = AccountHarness(token: .sample, stub: stub)
        await h.account.deleteAccount()
        #expect(h.account.deletion == nil)
        #expect(h.account.note == .signedOutDeletionUnconfirmed)
        #expect(h.memory.stored == nil)
    }

    /// `auth_unavailable` twice: nothing was deleted, so it does not say
    /// the deletion is unconfirmed; the session stays.
    @Test func authUnavailableTwiceSaysTryLater() async {
        let stub = AccountStub()
        stub.answer(AccountStub.account, AccountStub.error(503, "auth_unavailable"))
        let h = AccountHarness(token: .sample, stub: stub)
        await h.account.deleteAccount()
        #expect(stub.requests(AccountStub.account).count == 2)
        #expect(h.account.note == .unavailable)
        #expect(h.memory.stored == .sample)
        #expect(h.account.deletion == nil)
    }

    /// `deletion_unavailable`, then `auth_unavailable` on the retry: still
    /// in doubt, so unconfirmed (never "try later" as if nothing happened).
    @Test func doubtFromTheFirstAnswerStays() async {
        let stub = AccountStub()
        stub.answer(AccountStub.account, AccountStub.error(503, "deletion_unavailable"), AccountStub.error(503, "auth_unavailable"))
        let h = AccountHarness(token: .sample, stub: stub)
        await h.account.deleteAccount()
        #expect(h.account.note == .deletionUnconfirmed)
        #expect(h.memory.stored == .sample)
    }

    /// The doubt does not survive a relaunch: a new model on the same store
    /// and defaults reads a first 401 as an ended session.
    @Test func noDoubtAfterARelaunch() async {
        let stub = AccountStub()
        stub.answer(AccountStub.account, AccountStub.error(503, "deletion_unavailable"))
        let first = AccountHarness(token: .sample, stub: stub)
        await first.account.deleteAccount()
        #expect(first.account.note == .deletionUnconfirmed)

        stub.answer(AccountStub.account, AccountStub.error(401, "unauthorized"))
        let relaunched = AccountHarness(stub: stub, store: first.memory, defaults: first.defaults)
        await relaunched.account.deleteAccount()
        #expect(relaunched.account.deletion == nil)
        #expect(relaunched.account.note == .sessionEnded)
    }

    /// The API layer tells the three 503s apart.
    @Test func theAPIReadsTheCode() async {
        let cases: [(AccountStub.Answer, SeasignAPI.DeleteAnswer)] = [
            (AccountStub.error(503, "deletion_unavailable"), .unconfirmed),
            (AccountStub.error(503, "auth_unavailable"), .notChecked),
            (AccountStub.error(503, "something_else"), .unclear),
            (AccountStub.noAnswer, .noAnswer),
        ]
        for (answer, expected) in cases {
            let stub = AccountStub()
            stub.answer(AccountStub.account, answer)
            let api = SeasignAPI(serverURL: URL(string: "https://example.test")!, transport: stub, session: InMemorySessionTokenStore(.sample))
            let answer = await api.deleteAccount(appleCode: nil, deviceToken: nil, googleToken: nil)
            #expect(answer == expected)
        }
    }
}

// MARK: Item 2: a revoked Apple sign-in ends the session at once, before any search

@Suite @MainActor struct AccountRevokedCredentialTests {
    /// Revoked while a link is running: the token goes at once, not after
    /// the link (the old sign-out returned while busy).
    @Test func revokedWhileBusyEndsTheSessionAtOnce() async {
        let stub = AccountStub()
        stub.hold(AccountStub.link)
        let h = AccountHarness(token: .sample, stub: stub)
        h.appleUsers.save("000000.sample")
        let link = Task { await h.account.linkNow() }
        await waitUntil { stub.waitingCount == 1 }
        #expect(h.account.busy == .linking)

        h.apple.state = .revoked
        await h.account.checkAppleSignIn()
        #expect(h.memory.stored == nil)
        #expect(!h.account.isSignedIn)
        #expect(h.account.busy == .linking)
        #expect(stub.requests(AccountStub.signOut).count == 1)

        stub.release()
        await link.value
        // The link's answer no longer counts: nothing owed for a session that ended.
        #expect(!h.account.linkOwed)
        #expect(!h.account.isSignedIn)
    }

    /// Today's order: Apple first, then AI search. Revoked: no discover.
    /// Apple's answer is held (task 239's review), so a search started
    /// beside the check, before its answer, would be seen here.
    @Test func revokedSendsNoSearch() async throws {
        let discover = DiscoverStub()
        let (h, ai) = try accountAndAI(token: .sample, discover: discover)
        h.appleUsers.save("000000.sample")
        h.apple.state = .revoked
        h.apple.holdsStateChecks = true
        let run = Task { await ForegroundSteps.run(account: h.account, ai: ai) }
        while h.apple.stateChecks == 0 { await Task.yield() }
        // Everything started beside the check gets every chance to send.
        for _ in 0..<20 { await Task.yield() }
        try await Task.sleep(for: .milliseconds(200))
        #expect(discover.count == 0)
        h.apple.releaseStateChecks()
        await run.value
        #expect(h.apple.stateChecks == 1)
        #expect(h.memory.stored == nil)
        #expect(discover.count == 0)
    }

    /// Authorized: the same steps search (so the test above is about the order).
    @Test func authorizedSearches() async throws {
        let discover = DiscoverStub()
        let (h, ai) = try accountAndAI(token: .sample, discover: discover)
        h.appleUsers.save("000000.sample")
        await ForegroundSteps.run(account: h.account, ai: ai)
        #expect(discover.count == 1)
        #expect(h.memory.stored == .sample)
    }
}

// MARK: Item 3: no retry of a plain 401 at sign-in

@Suite @MainActor struct AccountSignInRetryTests {
    /// A 401 that is not `token_used`: one request, nothing stored, a note.
    @Test func aPlain401IsNotRetried() async {
        let stub = AccountStub()
        stub.answer(AccountStub.signIn, AccountStub.error(401, "unauthorized"), AccountStub.signedIn())
        let h = AccountHarness(stub: stub)
        await h.account.signIn()
        #expect(stub.requests(AccountStub.signIn).count == 1)
        #expect(h.memory.stored == nil)
        #expect(h.account.note == .signInRejected)
    }

    /// The 500 is still retried once with the same token.
    @Test func the500IsStillRetriedOnce() async {
        let stub = AccountStub()
        stub.answer(AccountStub.signIn, AccountStub.error(500, "internal_error"), AccountStub.signedIn())
        let h = AccountHarness(stub: stub)
        await h.account.signIn()
        let signIns = stub.requests(AccountStub.signIn)
        #expect(signIns.count == 2)
        #expect(signIns[0].body == signIns[1].body)
        #expect(h.memory.stored?.secret == AccountStub.bearer)
    }
}

// MARK: Item 4: an owed link backs off, and a 400 stops it

@Suite @MainActor struct AccountLinkBackoffTests {
    /// 500 again and again: tried on opening only after 15 minutes, then
    /// 30; Try again does not wait.
    @Test func a500BacksOff() async {
        let stub = AccountStub()
        stub.answer(AccountStub.link, AccountStub.error(500, "internal_error"))
        let h = AccountHarness(token: .sample, stub: stub)
        await h.account.purchaseCompleted()
        #expect(stub.requests(AccountStub.link).count == 1)
        #expect(h.account.linkOwed)

        await h.account.appBecameActive()
        h.clock.advance(14 * 60)
        await h.account.appBecameActive()
        #expect(stub.requests(AccountStub.link).count == 1)

        h.clock.advance(60)
        await h.account.appBecameActive()
        #expect(stub.requests(AccountStub.link).count == 2)
        #expect(h.account.linkFailuresInARow == 2)

        h.clock.advance(15 * 60)
        await h.account.appBecameActive()
        #expect(stub.requests(AccountStub.link).count == 2)
        h.clock.advance(15 * 60)
        await h.account.appBecameActive()
        #expect(stub.requests(AccountStub.link).count == 3)

        // Try again does not wait.
        await h.account.linkNow()
        #expect(stub.requests(AccountStub.link).count == 4)
        // The waits: 15 minutes doubling to 6 hours.
        #expect(AccountModel.linkWait(afterFailures: 1) == 15 * 60)
        #expect(AccountModel.linkWait(afterFailures: 3) == 60 * 60)
        #expect(AccountModel.linkWait(afterFailures: 40) == 6 * 60 * 60)
    }

    /// A 429's own wait is honoured when longer.
    @Test func a429WaitsItsRetryAfter() async {
        let stub = AccountStub()
        stub.answer(AccountStub.link, AccountStub.Answer(status: 429, json: #"{"error":"rate_limited","message":"x"}"#, headers: ["Retry-After": "3600"]))
        let h = AccountHarness(token: .sample, stub: stub)
        await h.account.purchaseCompleted()
        h.clock.advance(59 * 60)
        await h.account.appBecameActive()
        #expect(stub.requests(AccountStub.link).count == 1)
        h.clock.advance(60)
        await h.account.appBecameActive()
        #expect(stub.requests(AccountStub.link).count == 2)
    }

    /// A stored wait is believed only while it is in the future and at most
    /// 6 hours ahead (task 239's review): after the clock was moved back, a
    /// wait that now reads as days away does not hold the retry off.
    @Test func aStoredWaitTooFarAheadIsNotBelieved() async {
        let stub = AccountStub()
        stub.answer(AccountStub.link, AccountStub.error(500, "internal_error"))
        let h = AccountHarness(token: .sample, stub: stub)
        await h.account.purchaseCompleted()
        #expect(h.account.linkOwed)
        // A wait within the cap holds.
        h.defaults.set(h.clock.now.addingTimeInterval(60 * 60), forKey: AccountModel.linkRetryAtKey)
        await h.account.appBecameActive()
        #expect(stub.requests(AccountStub.link).count == 1)
        // The clock moved back three days: the stored wait is 3 days ahead.
        h.defaults.set(h.clock.now.addingTimeInterval(3 * 24 * 3600), forKey: AccountModel.linkRetryAtKey)
        #expect(h.account.linkRetryAt == nil)
        await h.account.appBecameActive()
        #expect(stub.requests(AccountStub.link).count == 2)
        // Exactly the longest wait ahead still holds.
        h.defaults.set(h.clock.now.addingTimeInterval(AccountModel.longestLinkWait), forKey: AccountModel.linkRetryAtKey)
        #expect(h.account.linkRetryAt != nil)
    }

    /// A 400: not owed, never tried again on opening.
    @Test func a400Stops() async {
        let stub = AccountStub()
        stub.answer(AccountStub.link, AccountStub.error(400, "invalid_request"))
        let h = AccountHarness(token: .sample, stub: stub)
        await h.account.purchaseCompleted()
        #expect(!h.account.linkOwed)
        #expect(h.account.note == .notLinkable)
        h.clock.advance(7 * 24 * 3600)
        await h.account.appBecameActive()
        #expect(stub.requests(AccountStub.link).count == 1)
    }
}

// MARK: Item 5: a new purchase after a deletion offers sign-in again

@Suite @MainActor struct AccountOfferAfterDeletionTests {
    @Test func aNewPurchaseOffersSignInAgain() async {
        let h = AccountHarness(token: .sample)
        await h.account.deleteAccount()
        #expect(h.account.deletion != nil)
        #expect(!h.account.offersSignIn)
        await h.account.purchaseCompleted()
        #expect(h.account.deletion == nil)
        #expect(h.account.offersSignIn)
        #expect(h.account.showsSetup)
    }
}

// MARK: Item 6: a token the Keychain will not delete is not sent again

@Suite @MainActor struct RetiringSessionTokenStoreTests {
    private func defaults() -> UserDefaults {
        UserDefaults(suiteName: "seasign.tests.retiring." + UUID().uuidString)!
    }

    @Test func anUndeletableTokenReadsAsNone() throws {
        let memory = InMemorySessionTokenStore(.sample)
        memory.setDeleteFailure(KeychainFailure(status: errSecNotAvailable))
        let d = defaults()
        let store = RetiringSessionTokenStore(inner: memory, defaults: d)
        try store.delete()
        #expect(memory.stored == .sample)
        #expect(try store.read() == nil)
        #expect(store.current() == nil)
        // A relaunch: the mark is kept, and it is a hash, not the token.
        #expect(try RetiringSessionTokenStore(inner: memory, defaults: d).read() == nil)
        let kept = try #require(d.string(forKey: RetiringSessionTokenStore.retiredHashKey))
        #expect(!kept.contains(SessionToken.sample.secret))
        // A new sign-in's token is read.
        let fresh = try #require(SessionToken("fresh-session-not-real-1111"))
        try store.save(fresh)
        #expect(try store.read() == fresh)
        #expect(d.string(forKey: RetiringSessionTokenStore.retiredHashKey) == nil)
    }

    /// Not even readable when the session ended: the next read that can see
    /// the token retires it.
    @Test func anUnreadableTokenIsRetiredWhenSeen() throws {
        let memory = InMemorySessionTokenStore(.sample)
        memory.setFailure(KeychainFailure(status: errSecInteractionNotAllowed))
        let store = RetiringSessionTokenStore(inner: memory, defaults: defaults())
        try store.delete()
        #expect(throws: KeychainFailure.self) { try store.read() }
        memory.setFailure(nil)
        memory.setDeleteFailure(KeychainFailure(status: errSecNotAvailable))
        #expect(try store.read() == nil)
        #expect(try store.read() == nil)
    }

    @Test func theAppUsesIt() {
        #expect(SessionTokenStores.app is RetiringSessionTokenStore)
    }

    /// A 401 from the link with an undeletable token: neither the account
    /// nor AI search sends with it again.
    @Test func after401NothingIsSentWithIt() async throws {
        let discover = DiscoverStub()
        let stub = AccountStub()
        stub.answer(AccountStub.link, AccountStub.error(401, "unauthorized"))
        let (h, ai) = try accountAndAI(token: .sample, stub: stub, discover: discover) { memory, defaults in
            memory.setDeleteFailure(KeychainFailure(status: errSecNotAvailable))
            return RetiringSessionTokenStore(inner: memory, defaults: defaults)
        }
        await h.account.linkNow()
        #expect(h.memory.stored == .sample)
        #expect(!h.account.isSignedIn)
        #expect(ai.sessionStatus == .absent)
        await ai.searchNow()
        await h.account.linkNow()
        await h.account.deleteAccount()
        #expect(discover.count == 0)
        #expect(stub.requests(AccountStub.link).count == 1)
        #expect(stub.requests(AccountStub.account).isEmpty)
    }

    /// Sign-out with an undeletable token: signed out, the server is told,
    /// and nothing is sent with it after.
    @Test func signOutWithAnUndeletableToken() async throws {
        let discover = DiscoverStub()
        let (h, ai) = try accountAndAI(token: .sample, discover: discover) { memory, defaults in
            memory.setDeleteFailure(KeychainFailure(status: errSecNotAvailable))
            return RetiringSessionTokenStore(inner: memory, defaults: defaults)
        }
        await h.account.signOut()
        #expect(!h.account.isSignedIn)
        #expect(h.account.note == nil)
        #expect(h.stub.requests(AccountStub.signOut).count == 1)
        await ai.searchNow()
        await h.account.linkNow()
        #expect(discover.count == 0)
        #expect(h.stub.requests(AccountStub.link).isEmpty)
    }
}

// MARK: Item 7: an upgrade in Apple's Manage Subscription sheet is linked

@Suite @MainActor struct AccountLinkOnChangeTests {
    private let upgraded = PurchaseLink(
        transactionID: 2_000_000_123_999_000,
        originalTransactionID: 2_000_000_000_000_001,
        productID: SubscriptionTier.ai.productID,
        appAccountToken: UUID(uuidString: "11111111-2222-4333-8444-555555555555")!
    )

    /// Linked once; a read showing the same purchase sends nothing; a read
    /// showing a new transaction or product links it, once.
    @Test func aNewPurchaseOnAReadIsLinkedOnce() async throws {
        let h = AccountHarness(.base, token: .sample)
        await h.account.purchaseCompleted()
        #expect(h.stub.requests(AccountStub.link).count == 1)

        await h.subscription.refresh()
        await h.account.changeLink?.value
        #expect(h.stub.requests(AccountStub.link).count == 1)

        h.purchase.link = upgraded
        h.subscription.set(.ai)
        await h.subscription.refresh()
        await h.account.changeLink?.value
        let links = h.stub.requests(AccountStub.link)
        #expect(links.count == 2)
        #expect(links.last?.json?["transactionId"] as? String == "2000000123999000")

        await h.subscription.refresh()
        await h.account.changeLink?.value
        #expect(h.stub.requests(AccountStub.link).count == 2)
        // What is remembered holds no purchase token.
        for value in h.defaults.dictionaryRepresentation().values {
            let text = "\(value)".lowercased()
            #expect(!text.contains("11111111-2222"))
            #expect(!text.contains("7d3c1f0a"))
        }
    }

    /// A change whose link fails is tried once, then waits like any owed link.
    @Test func aFailedChangeIsNotRetriedOnEveryRead() async {
        let stub = AccountStub()
        stub.answer(AccountStub.link, AccountStub.linked, AccountStub.error(503, "verification_unavailable"), AccountStub.linked)
        let h = AccountHarness(.base, token: .sample, stub: stub)
        await h.account.purchaseCompleted()
        h.purchase.link = upgraded
        for _ in 0..<3 {
            await h.subscription.refresh()
            await h.account.changeLink?.value
        }
        #expect(stub.requests(AccountStub.link).count == 2)
        #expect(h.account.linkOwed)
        h.clock.advance(AccountModel.firstLinkWait)
        await h.account.appBecameActive()
        #expect(stub.requests(AccountStub.link).count == 3)
        #expect(!h.account.linkOwed)
    }

    /// In the app the gate and the account read ONE subscription model:
    /// an upgrade bought in the app is seen by the confirming read and by
    /// `purchaseCompleted`, and is linked once, whether the read's link has
    /// answered before the purchase is handed over or is still running.
    @Test(arguments: [false, true])
    func anInAppUpgradeIsLinkedOnce(heldLink: Bool) async {
        let stub = AccountStub()
        let store = ScriptedSubscriptionStore(FixedSubscriptionStore.reading(for: .base))
        let real = SubscriptionModel(store: store)
        await real.refresh()
        let purchase = PurchaseBox(samplePurchaseLink)
        let defaults = UserDefaults(suiteName: "seasign.tests.account." + UUID().uuidString)!
        let server = URL(string: "https://example.test")!
        let tokens = InMemorySessionTokenStore(.sample)
        let account = AccountModel(
            store: tokens,
            appleUsers: InMemoryAppleUserStore(),
            auth: AuthClient(serverURL: server, transport: stub, needsHTTPS: true),
            api: SeasignAPI(serverURL: server, transport: stub, keyNeedsHTTPS: true, session: tokens),
            apple: FakeAppleSignIn(),
            subscription: real,
            purchaseLink: { purchase.read() },
            defaults: defaults,
            retryDelay: .zero
        )
        // The base purchase was linked earlier.
        await account.linkNow()
        #expect(stub.requests(AccountStub.link).count == 1)

        if heldLink { stub.hold(AccountStub.link) }
        let storefront = ScriptedStorefront()
        let upgraded = self.upgraded
        storefront.afterPurchase = {
            purchase.link = upgraded
            store.reading = FixedSubscriptionStore.reading(for: .ai)
        }
        let gate = UpgradeModel(subscription: real, storefront: storefront, confirmDelay: .zero)
        gate.afterPurchase = { await account.purchaseCompleted() }
        await gate.loadOffer()
        if heldLink {
            // The read's link is still waiting for its answer when the
            // purchase is handed over.
            let buying = Task { await gate.upgrade(to: .ai) { _, _ in .userCancelled } }
            await waitUntil { stub.waitingCount == 1 }
            #expect(stub.waitingCount == 1)
            stub.release()
            await buying.value
        } else {
            await account.changeLink?.value
            await gate.upgrade(to: .ai) { _, _ in .userCancelled }
        }
        await account.changeLink?.value
        #expect(storefront.purchases == 1)
        let links = stub.requests(AccountStub.link)
        #expect(links.count == 2)
        #expect(links.last?.json?["transactionId"] as? String == "2000000123999000")
        #expect(!account.linkOwed)
    }

    /// Signed out, or not Subscribed: a read links nothing.
    @Test func nothingWithoutASessionOrASubscription() async {
        let signedOut = AccountHarness(.ai)
        await signedOut.subscription.refresh()
        await signedOut.account.changeLink?.value
        #expect(signedOut.stub.requests.isEmpty)

        let lapsed = AccountHarness(.lapsed, token: .sample)
        await lapsed.subscription.refresh()
        await lapsed.account.changeLink?.value
        #expect(lapsed.stub.requests.isEmpty)
    }
}

// MARK: The lead's addition: a remembered AI 403 is forgotten after a sign-in or an AI-tier link

@Suite @MainActor struct AccountForgetsAIRefusalTests {
    /// The link after the sign-in fails here, so only the sign-in can have
    /// forgotten it.
    private func linkFails() -> AccountStub {
        let stub = AccountStub()
        stub.answer(AccountStub.link, AccountStub.error(503, "verification_unavailable"))
        return stub
    }

    @Test func aNewSignInForgetsIt() async throws {
        let discover = DiscoverStub()
        let (h, ai) = try accountAndAI(token: nil, stub: linkFails(), discover: discover, refusal: .aiPlanRequired)
        #expect(ai.serverRefusal == .aiPlanRequired)
        await h.account.signIn()
        #expect(ai.serverRefusal == nil)
        // The four checks still decide: it searches because all four hold.
        await ai.searchNow()
        #expect(discover.count == 1)
    }

    /// A link answered active on the AI tier forgets it; the 2.99 tier or
    /// an inactive one does not.
    @Test func onlyAnActiveAITierLinkForgetsIt() async throws {
        let answers: [(String, Bool)] = [
            (#"{"linked":true,"active":true,"tier":"ai","state":"active","expiresAt":null,"environment":"Sandbox"}"#, true),
            (#"{"linked":true,"active":true,"tier":"base","state":"active","expiresAt":null,"environment":"Sandbox"}"#, false),
            (#"{"linked":true,"active":false,"tier":"ai","state":"expired","expiresAt":null,"environment":"Sandbox"}"#, false),
        ]
        for (json, forgets) in answers {
            let stub = AccountStub()
            stub.answer(AccountStub.link, AccountStub.Answer(status: 200, json: json))
            let (h, ai) = try accountAndAI(token: .sample, stub: stub, discover: DiscoverStub(), refusal: .aiPlanRequired)
            await h.account.linkNow()
            #expect((ai.serverRefusal == nil) == forgets, "\(json)")
        }
    }

    /// Forgetting the refusal never lets the 2.99 tier search.
    @Test func theBaseTierStillSendsNothing() async throws {
        let discover = DiscoverStub()
        let (h, ai) = try accountAndAI(.base, token: nil, stub: linkFails(), discover: discover, refusal: .aiPlanRequired)
        await h.account.signIn()
        #expect(ai.serverRefusal == nil)
        await ai.searchNow()
        #expect(discover.count == 0)
    }
}
