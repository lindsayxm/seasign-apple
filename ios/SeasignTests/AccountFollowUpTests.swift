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
    token: SessionToken?,
    stub: AccountStub = AccountStub(),
    discover: DiscoverStub,
    wrap: ((InMemorySessionTokenStore, UserDefaults) -> any SessionTokenStore)? = nil
) throws -> (AccountHarness, AISearchModel) {
    let h = AccountHarness(stub: stub, store: InMemorySessionTokenStore(token), wrap: wrap)
    let context = try inMemoryContext()
    let row = SkyStore(context: context).settings()
    row.aiModeRaw = AIMode.aiSearch.rawValue
    row.aiInterestsText = "tide pools"
    row.aiProviderRaw = AIKeyProvider.anthropic.rawValue
    row.aiConfirmedProvidersRaw = AIKeyProvider.anthropic.rawValue
    try context.save()
    let ai = AISearchModel(
        api: stubbedDiscoverAPI(discover, session: h.store),
        context: context,
        keyStore: InMemoryKeyStore([.anthropic: APIKey(typed: fakeKey)!]),
        sessionStore: h.store,
        feed: FeedModel(api: stubbedFeedAPI(FeedStub()), context: context)
    )
    ai.setAppActive(true)
    h.account.onSessionChange = { [weak ai] in ai?.refreshSessionStatus() }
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
        #expect(h.account.deletion == .init(appleAccessRevoked: false))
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
        #expect(h.account.deletion == .init(appleAccessRevoked: false))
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

/// The deletion's answer as the API sends it since task 256 (no
/// `subscriptionMayRenew`) decodes: Apple's revocation is read from the
/// body, not taken from the fallback for an unreadable 200.
@Suite @MainActor struct AccountDeletionAnswerTests {
    @Test(arguments: [true, false])
    func theNewAnswerDecodes(revoked: Bool) async {
        let stub = AccountStub()
        stub.answer(AccountStub.account, AccountStub.deleted(revoked: revoked))
        let api = SeasignAPI(serverURL: URL(string: "https://example.test")!, transport: stub, session: InMemorySessionTokenStore(.sample))
        let answer = await api.deleteAccount(appleCode: nil, deviceToken: nil, googleToken: nil)
        #expect(answer == .deleted(appleAccessRevoked: revoked))
    }

    /// The old shape still decodes too (an extra field is ignored).
    @Test func theOldAnswerStillDecodes() async {
        let stub = AccountStub()
        stub.answer(AccountStub.account, AccountStub.Answer(status: 200, json: #"{"deleted":true,"appleAccessRevoked":true,"subscriptionMayRenew":false}"#))
        let api = SeasignAPI(serverURL: URL(string: "https://example.test")!, transport: stub, session: InMemorySessionTokenStore(.sample))
        #expect(await api.deleteAccount(appleCode: nil, deviceToken: nil, googleToken: nil) == .deleted(appleAccessRevoked: true))
    }
}

// MARK: Item 2: a revoked Apple sign-in ends the session at once, before any search

@Suite @MainActor struct AccountRevokedCredentialTests {
    /// Revoked while another action is running (a deletion, since task 257
    /// removed the link): the token goes at once, not after it (the old
    /// sign-out returned while busy).
    @Test func revokedWhileBusyEndsTheSessionAtOnce() async {
        let stub = AccountStub()
        stub.hold(AccountStub.account)
        let h = AccountHarness(token: .sample, stub: stub)
        h.appleUsers.save("000000.sample")
        let deleting = Task { await h.account.deleteAccount() }
        await waitUntil { stub.waitingCount == 1 }
        #expect(h.account.busy == .deleting)

        h.apple.state = .revoked
        await h.account.checkAppleSignIn()
        #expect(h.memory.stored == nil)
        #expect(!h.account.isSignedIn)
        #expect(h.account.busy == .deleting)
        #expect(stub.requests(AccountStub.signOut).count == 1)

        stub.release()
        await deleting.value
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

// MARK: Item 5 (task 257): after a deletion, sign-in is offered again at once

@Suite @MainActor struct AccountOfferAfterDeletionTests {
    @Test func aDeletionOffersSignInAgain() async {
        let h = AccountHarness(token: .sample)
        await h.account.deleteAccount()
        #expect(h.account.deletion != nil)
        #expect(h.account.offersSignIn)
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

    /// A 401 from a session route (the delete route, since task 257 removed
    /// the link) with an undeletable token: neither the account nor AI
    /// search sends with it again.
    @Test func after401NothingIsSentWithIt() async throws {
        let discover = DiscoverStub()
        let stub = AccountStub()
        stub.answer(AccountStub.account, AccountStub.error(401, "unauthorized"))
        let (h, ai) = try accountAndAI(token: .sample, stub: stub, discover: discover) { memory, defaults in
            memory.setDeleteFailure(KeychainFailure(status: errSecNotAvailable))
            return RetiringSessionTokenStore(inner: memory, defaults: defaults)
        }
        await h.account.deleteAccount()
        #expect(h.memory.stored == .sample)
        #expect(!h.account.isSignedIn)
        #expect(ai.sessionStatus == .absent)
        await ai.searchNow()
        await h.account.deleteAccount()
        #expect(discover.count == 0)
        #expect(stub.requests(AccountStub.account).count == 1)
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
        await h.account.deleteAccount()
        #expect(discover.count == 0)
        #expect(h.stub.requests(AccountStub.account).isEmpty)
    }
}

// MARK: Task 258: AI search's key is not the account

@Suite @MainActor struct AccountAndAIKeyTests {
    /// The provider refusing the key (401 `invalid_key`) never ends the
    /// account's session: the token stays and the account stays signed in.
    @Test func aRefusedKeyNeverEndsTheSession() async throws {
        let discover = DiscoverStub()
        discover.answer(.init(code: 401), discoverErrorJSON("invalid_key"))
        let (h, ai) = try accountAndAI(token: .sample, discover: discover)
        #expect(h.account.isSignedIn)
        await ai.searchNow()
        #expect(discover.count == 1)
        #expect(ai.problem == .invalidKey)
        #expect(h.memory.stored == .sample)
        #expect(h.account.isSignedIn)
        #expect(ai.sessionStatus == .present)
        // Discover never carried the session.
        #expect(discover.requests.allSatisfy { authorization($0) == nil })
    }
}
