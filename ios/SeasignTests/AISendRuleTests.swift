import Foundation
import SwiftData
import Testing

@testable import Seasign

/// The send rule on the phone: a `POST /v1/discover` request is sent only
/// when a session token exists and the person has confirmed that interests
/// go to Anthropic. Since task 257 (the app is free) no subscription is
/// asked; task 258 moves AI search onto the person's own key. Each
/// condition is pinned here at every level that checks it: the pure rule
/// (`AIRule.maySend`), the gate (`SearchGate`) and the model
/// (`AISearchModel`), so removing any one check fails a test. The API's own
/// check and the middleware's are pinned in `DiscoverAPITests` and
/// `SessionBearerTests`.
@Suite @MainActor struct AISendRuleTests {
    private let stub = DiscoverStub()
    private let feedStub = FeedStub()

    // MARK: The pure rule

    /// Only both together say yes.
    @Test func theRuleNeedsBoth() {
        for signedIn in [false, true] {
            for confirmed in [false, true] {
                #expect(
                    AIRule.maySend(signedIn: signedIn, confirmed: confirmed) == (signedIn && confirmed),
                    "signedIn \(signedIn) confirmed \(confirmed)"
                )
            }
        }
    }

    // MARK: The gate

    private func gate(
        session: SessionStatus = .present,
        confirmed: Bool = true
    ) -> SearchGate {
        SearchGate(
            session: session,
            confirmed: confirmed,
            mode: .aiSearch,
            interests: ["tide pools"],
            isSearching: false
        )
    }

    /// Each missing condition stops both triggers with its own decision.
    @Test func theGateNeedsBoth() {
        let now = Date()
        for trigger in [SearchGate.Trigger.automatic, .manual] {
            #expect(gate().decide(trigger, now: now) == .send)
            #expect(gate(session: .absent).decide(trigger, now: now) == .signedOut)
            #expect(gate(session: .unknown).decide(trigger, now: now) == .signedOut)
            #expect(gate(confirmed: false).decide(trigger, now: now) == .notConfirmed)
        }
    }

    // MARK: The model

    /// A model whose own session store is `session`, over an API that is
    /// signed in whatever the model's store says, so only the model's own
    /// check can stop the request.
    private func model(
        session: SessionToken? = .sample,
        confirmed: Bool = true
    ) throws -> (AISearchModel, FeedModel, InMemorySessionTokenStore) {
        let context = try inMemoryContext()
        // Stored as an earlier run left it: Let AI Search on, interests set,
        // confirmed or not. The session comes from outside.
        let row = SkyStore(context: context).settings()
        row.aiModeRaw = AIMode.aiSearch.rawValue
        row.aiInterestsText = "tide pools"
        row.aiSharingConfirmed = confirmed ? true : nil
        try context.save()
        let feed = FeedModel(api: stubbedFeedAPI(feedStub), context: context)
        let tokens = InMemorySessionTokenStore(session)
        let ai = AISearchModel(
            api: stubbedDiscoverAPI(stub, session: InMemorySessionTokenStore(.sample)),
            context: context,
            sessionStore: tokens,
            feed: feed
        )
        // The scene is active, so the automatic path is really tried.
        ai.setAppActive(true)
        return (ai, feed, tokens)
    }

    private func tryEveryPath(_ ai: AISearchModel) async {
        await ai.refreshIfDue()
        await ai.searchNow()
        await ai.refreshIfDue()
    }

    /// The control: both hold, and a request is sent.
    @Test func bothSend() async throws {
        let (ai, feed, _) = try model()
        #expect(ai.isActive)
        await ai.searchNow()
        #expect(stub.count == 1)
        #expect(feed.showsAI)
    }

    /// The control for the automatic path: both hold and the scene is
    /// active, and Today's trigger sends (so the automatic half of every
    /// "nothing" below is a real test, task 238).
    @Test func bothSendAutomatically() async throws {
        let (ai, _, _) = try model()
        await ai.refreshIfDue()
        #expect(stub.count == 1)
    }

    /// Signed out (no session token): nothing, by any path, even though the
    /// API itself would carry a token. The stored choice is kept.
    @Test func signedOutSendsNothing() async throws {
        let (ai, feed, _) = try model(session: nil)
        #expect(ai.sessionStatus == .absent)
        #expect(ai.precondition == .signInNeeded)
        await tryEveryPath(ai)
        #expect(stub.count == 0)
        #expect(!ai.isActive)
        #expect(!feed.showsAI)
        #expect(!ai.canSearchNow)
        #expect(ai.shownMode == .myList)
        #expect(ai.mode == .aiSearch)
    }

    /// Signed out after launch (the token deleted since, by sign-out in task
    /// 14 or another path): the Keychain is asked again before the send, so
    /// nothing goes even though the model last saw a token.
    @Test func aSignOutSinceLaunchIsCaughtBeforeTheSend() async throws {
        let (ai, _, tokens) = try model()
        #expect(ai.sessionStatus == .present)
        try tokens.delete()
        await ai.searchNow()
        await ai.refreshIfDue()
        #expect(stub.count == 0)
        #expect(ai.sessionStatus == .absent)
    }

    /// Not confirmed: nothing, by any path. AI-found items are hidden; the
    /// pill shows Use My List.
    @Test func notConfirmedSendsNothing() async throws {
        let (ai, feed, _) = try model(confirmed: false)
        #expect(ai.mode == .aiSearch)
        await tryEveryPath(ai)
        #expect(stub.count == 0)
        #expect(!ai.isActive)
        #expect(!feed.showsAI)
        #expect(!ai.canSearchNow)
        #expect(ai.shownMode == .myList)
    }

    /// The production wiring with nothing signed in: the app's own
    /// `AISearchModel` reads the real Keychain store, which is empty until
    /// task 14, so even a person who has confirmed sends nothing.
    @Test func theAppsOwnSessionStoreStartsSignedOut() async throws {
        let store = KeychainSessionTokenStore(service: "seasign.tests.session-empty", account: "test")
        try store.delete()
        let context = try inMemoryContext()
        let row = SkyStore(context: context).settings()
        row.aiModeRaw = AIMode.aiSearch.rawValue
        row.aiInterestsText = "tide pools"
        row.aiSharingConfirmed = true
        try context.save()
        let ai = AISearchModel(
            api: SeasignAPI(serverURL: URL(string: "https://example.test")!, transport: stub, session: store),
            context: context,
            sessionStore: store,
            feed: FeedModel(api: stubbedFeedAPI(feedStub), context: context)
        )
        ai.setAppActive(true)
        await tryEveryPath(ai)
        #expect(stub.count == 0)
        #expect(ai.sessionStatus == .absent)
        // The app's default store is the Keychain under its own service.
        #expect(KeychainSessionTokenStore().service == "seasign.session-token")
    }
}
