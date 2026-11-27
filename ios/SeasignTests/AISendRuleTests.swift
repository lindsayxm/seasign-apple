import Foundation
import SwiftData
import Testing

@testable import Seasign

/// THE HARD RULE on the phone since task 230: a `POST /v1/discover` request
/// is sent only when the subscription is Subscribed, the tier is `ai`, a
/// session token exists, and the person has confirmed that interests go to
/// Anthropic. Each of the four is pinned here at every level that checks it:
/// the pure rule (`AIRule.maySend`), the gate (`SearchGate`) and the model
/// (`AISearchModel`), so removing any one check fails a test. The API's own
/// check and the middleware's are pinned in `DiscoverAPITests` and
/// `SessionBearerTests`; the subscription's own paths in
/// `AISubscriptionRuleTests`.
@Suite @MainActor struct AISendRuleTests {
    private let stub = DiscoverStub()
    private let feedStub = FeedStub()

    nonisolated static let standings: [SubscriptionStanding] = [.free, .base, .ai, .lapsed, .unknown]

    // MARK: The pure rule

    /// Only all four together say yes.
    @Test func theRuleNeedsAllFour() {
        for standing in Self.standings {
            for signedIn in [false, true] {
                for confirmed in [false, true] {
                    let access = SubscriptionAccess(standing: standing, isSignedIn: signedIn)
                    let expected = standing == .ai && signedIn && confirmed
                    #expect(
                        AIRule.maySend(subscription: access, signedIn: signedIn, confirmed: confirmed) == expected,
                        "\(standing) signedIn \(signedIn) confirmed \(confirmed)"
                    )
                }
            }
        }
    }

    // MARK: The gate

    private func gate(
        _ standing: SubscriptionStanding = .ai,
        session: SessionStatus = .present,
        confirmed: Bool = true
    ) -> SearchGate {
        SearchGate(
            subscription: SubscriptionAccess(standing: standing, isSignedIn: session == .present),
            session: session,
            confirmed: confirmed,
            mode: .aiSearch,
            interests: ["tide pools"],
            isSearching: false
        )
    }

    /// Each missing condition stops both triggers with its own decision.
    @Test func theGateNeedsAllFour() {
        let now = Date()
        for trigger in [SearchGate.Trigger.automatic, .manual] {
            #expect(gate().decide(trigger, now: now) == .send)
            #expect(gate(.base).decide(trigger, now: now) == .notSubscribed)
            #expect(gate(.lapsed).decide(trigger, now: now) == .notSubscribed)
            #expect(gate(.free).decide(trigger, now: now) == .notSubscribed)
            #expect(gate(.unknown).decide(trigger, now: now) == .notSubscribed)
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
        _ standing: SubscriptionStanding = .ai,
        session: SessionToken? = .sample,
        confirmed: Bool = true
    ) throws -> (AISearchModel, FeedModel, TestSubscription, InMemorySessionTokenStore) {
        let context = try inMemoryContext()
        // Stored as an earlier run left it: Let AI Search on, interests set,
        // confirmed or not. The subscription and session come from outside.
        let row = SkyStore(context: context).settings()
        row.aiModeRaw = AIMode.aiSearch.rawValue
        row.aiInterestsText = "tide pools"
        row.aiSharingConfirmed = confirmed ? true : nil
        try context.save()
        let feed = FeedModel(api: stubbedFeedAPI(feedStub), context: context)
        let subscription = TestSubscription(standing)
        let tokens = InMemorySessionTokenStore(session)
        let ai = AISearchModel(
            api: stubbedDiscoverAPI(stub, session: InMemorySessionTokenStore(.sample)),
            context: context,
            sessionStore: tokens,
            feed: feed,
            subscription: subscription
        )
        // The scene is active, so the automatic path is really tried.
        ai.setAppActive(true)
        return (ai, feed, subscription, tokens)
    }

    private func tryEveryPath(_ ai: AISearchModel) async {
        await ai.refreshIfDue()
        await ai.searchNow()
        await ai.refreshIfDue()
    }

    /// The control: all four hold, and a request is sent.
    @Test func allFourSend() async throws {
        let (ai, feed, _, _) = try model()
        #expect(ai.isActive)
        await ai.searchNow()
        #expect(stub.count == 1)
        #expect(feed.showsAI)
    }

    /// The control for the automatic path: all four hold and the scene is
    /// active, and Today's trigger sends (so the automatic half of every
    /// "nothing" below is a real test, task 238).
    @Test func allFourSendAutomatically() async throws {
        let (ai, _, _, _) = try model()
        await ai.refreshIfDue()
        #expect(stub.count == 1)
    }

    /// Not Subscribed on the AI tier (base, free, lapsed, unknown): nothing.
    @Test(arguments: [SubscriptionStanding.free, .base, .lapsed, .unknown])
    func notOnTheAITierSendsNothing(_ standing: SubscriptionStanding) async throws {
        let (ai, feed, _, _) = try model(standing)
        await tryEveryPath(ai)
        #expect(stub.count == 0)
        #expect(!ai.isActive)
        #expect(!feed.showsAI)
        #expect(!ai.canSearchNow)
    }

    /// Signed out (no session token): nothing, by any path, even though the
    /// API itself would carry a token. The stored choice is kept.
    @Test func signedOutSendsNothing() async throws {
        let (ai, feed, _, _) = try model(session: nil)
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
        let (ai, _, _, tokens) = try model()
        #expect(ai.sessionStatus == .present)
        try tokens.delete()
        await ai.searchNow()
        await ai.refreshIfDue()
        #expect(stub.count == 0)
        #expect(ai.sessionStatus == .absent)
    }

    /// Not confirmed: nothing, by any path, and the subscription is not even
    /// read for it. AI-found items are hidden; the pill shows Use My List.
    @Test func notConfirmedSendsNothing() async throws {
        let (ai, feed, subscription, _) = try model(confirmed: false)
        #expect(ai.mode == .aiSearch)
        let reads = subscription.reads
        await tryEveryPath(ai)
        #expect(stub.count == 0)
        #expect(subscription.reads == reads)
        #expect(!ai.isActive)
        #expect(!feed.showsAI)
        #expect(!ai.canSearchNow)
        #expect(ai.shownMode == .myList)
    }

    /// The production wiring with nothing signed in: the app's own
    /// `AISearchModel` reads the real Keychain store, which is empty until
    /// task 14, so even a subscriber on the AI tier who has confirmed sends
    /// nothing.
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
            feed: FeedModel(api: stubbedFeedAPI(feedStub), context: context),
            subscription: TestSubscription(.ai)
        )
        ai.setAppActive(true)
        await tryEveryPath(ai)
        #expect(stub.count == 0)
        #expect(ai.sessionStatus == .absent)
        // The app's default store is the Keychain under its own service.
        #expect(KeychainSessionTokenStore().service == "seasign.session-token")
    }
}
