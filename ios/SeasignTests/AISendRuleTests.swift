import Foundation
import Security
import SwiftData
import Testing

@testable import Seasign

/// THE HARD RULE on the phone (task 258, `plans/2026-12-01-free-app-own-ai-key.md`:
/// Seasign never pays for AI): a `POST /v1/discover` request is sent only
/// when this phone is signed in, a provider is chosen here, that
/// provider's key is in the Keychain, and the person confirmed that
/// provider once on this phone. Each condition is pinned here at every
/// level that checks it: the pure rule (`AIRule.maySend`), the gate
/// (`SearchGate`) and the model (`AISearchModel`), so removing any one
/// check fails a test.
@Suite @MainActor struct AISendRuleTests {
    private let stub = DiscoverStub()
    private let feedStub = FeedStub()

    // MARK: The pure rule

    /// Only all four together say yes.
    @Test func theRuleNeedsAllFour() {
        for session in [SessionStatus.present, .absent, .unknown] {
            for provider in [AIKeyProvider?.none, .anthropic, .openai] {
                for key in [KeyStatus.saved, .missing, .unknown] {
                    for confirmed in [false, true] {
                        let expected = session == .present && provider != nil && key == .saved && confirmed
                        #expect(AIRule.maySend(session: session, provider: provider, key: key, confirmed: confirmed) == expected)
                    }
                }
            }
        }
    }

    // MARK: The gate

    private func gate(
        session: SessionStatus = .present,
        provider: AIKeyProvider? = .anthropic,
        key: KeyStatus = .saved,
        confirmed: Bool = true
    ) -> SearchGate {
        SearchGate(
            session: session, provider: provider, key: key, confirmed: confirmed,
            mode: .aiSearch, interests: ["tide pools"], cap: 3, usedToday: 0, lastSentAt: nil
        )
    }

    /// Each missing condition stops both triggers.
    @Test func theGateNeedsAllFour() {
        let now = Date()
        for trigger in [SearchGate.Trigger.automatic, .manual] {
            #expect(gate().decide(trigger, now: now) == .send)
            #expect(gate(session: .absent).decide(trigger, now: now) == .notAllowed)
            #expect(gate(session: .unknown).decide(trigger, now: now) == .notAllowed)
            #expect(gate(provider: nil).decide(trigger, now: now) == .notAllowed)
            #expect(gate(key: .missing).decide(trigger, now: now) == .notAllowed)
            #expect(gate(key: .unknown).decide(trigger, now: now) == .notAllowed)
            #expect(gate(confirmed: false).decide(trigger, now: now) == .notAllowed)
        }
    }

    // MARK: The model

    /// A model over stores as an earlier run left them: Let AI Search on,
    /// interests set, the provider, the key, the confirmation and the
    /// session each present unless told otherwise.
    private func model(
        session: SessionToken? = .sample,
        provider: AIKeyProvider? = .anthropic,
        key: Bool = true,
        confirmed: Bool = true
    ) throws -> (AISearchModel, FeedModel, InMemoryKeyStore, InMemorySessionTokenStore) {
        let context = try inMemoryContext()
        let row = SkyStore(context: context).settings()
        row.aiModeRaw = AIMode.aiSearch.rawValue
        row.aiInterestsText = "tide pools"
        row.aiProviderRaw = provider?.rawValue
        row.aiConfirmedProvidersRaw = confirmed ? provider?.rawValue : nil
        try context.save()
        let feed = FeedModel(api: stubbedFeedAPI(feedStub), context: context)
        var stored: [AIKeyProvider: APIKey] = [:]
        if key {
            // A key under each provider, so only the condition under test
            // can hold the request back.
            for each in AIKeyProvider.allCases { stored[each] = APIKey(typed: fakeKey) }
        }
        let keys = InMemoryKeyStore(stored)
        let tokens = InMemorySessionTokenStore(session)
        let ai = AISearchModel(
            api: stubbedDiscoverAPI(stub, session: InMemorySessionTokenStore(.sample)),
            context: context,
            keyStore: keys,
            sessionStore: tokens,
            feed: feed
        )
        // The scene is active, so the automatic path is really tried.
        ai.setAppActive(true)
        return (ai, feed, keys, tokens)
    }

    private func tryEveryPath(_ ai: AISearchModel) async {
        await ai.refreshIfDue()
        await ai.searchNow()
        await ai.refreshIfDue()
    }

    /// The control: all hold, and a request is sent, with the key.
    @Test func allFourSend() async throws {
        let (ai, feed, _, _) = try model()
        #expect(ai.isActive)
        #expect(ai.canSearchNow)
        await ai.searchNow()
        #expect(stub.count == 1)
        #expect(stub.requests.first.flatMap(llmKeyHeader) == fakeKey)
        #expect(feed.showsAI)
    }

    @Test func signedOutSendsNothingAndAsksToSignIn() async throws {
        let (ai, feed, _, _) = try model(session: nil)
        await tryEveryPath(ai)
        #expect(stub.count == 0)
        #expect(!ai.isActive && !ai.canSearchNow && !feed.showsAI)
        #expect(ai.precondition == .signInNeeded)
        #expect(ai.precondition.message == "AI search needs you to sign in.")
        #expect(ai.setUpHereLine == nil)
        // The stored choice is kept for when the person signs in.
        #expect(ai.mode == .aiSearch)
        #expect(ai.shownMode == .myList)
    }

    /// A session token that cannot be read now sends nothing either.
    @Test func anUnreadableSessionSendsNothing() async throws {
        let (ai, _, _, tokens) = try model()
        tokens.setFailure(KeychainFailure(status: errSecInteractionNotAllowed))
        await tryEveryPath(ai)
        #expect(stub.count == 0)
        #expect(ai.precondition == .sessionUnreadable)
        tokens.setFailure(nil)
        ai.refreshSessionStatus()
        await ai.searchNow()
        #expect(stub.count == 1)
    }

    /// A sign-out since launch is caught by the read before the send.
    @Test func aSignOutSinceLaunchIsCaughtBeforeTheSend() async throws {
        let (ai, _, _, tokens) = try model()
        #expect(ai.isActive)
        try tokens.delete()
        await tryEveryPath(ai)
        #expect(stub.count == 0)
        #expect(ai.sessionStatus == .absent)
    }

    @Test func noProviderSendsNothing() async throws {
        let (ai, feed, _, _) = try model(provider: nil)
        await tryEveryPath(ai)
        #expect(stub.count == 0)
        #expect(!ai.isActive && !ai.canSearchNow && !feed.showsAI)
        #expect(ai.precondition == .needsProvider)
    }

    @Test func noKeySendsNothing() async throws {
        let (ai, feed, _, _) = try model(key: false)
        await tryEveryPath(ai)
        #expect(stub.count == 0)
        #expect(!ai.isActive && !ai.canSearchNow && !feed.showsAI)
        #expect(ai.precondition == .needsKey)
    }

    /// A key removed from the Keychain since launch (another path than the
    /// model's own) is caught by the read before the send.
    @Test func aKeyRemovedSinceLaunchIsCaughtBeforeTheSend() async throws {
        let (ai, _, keys, _) = try model()
        #expect(ai.isActive)
        try keys.delete(.anthropic)
        await tryEveryPath(ai)
        #expect(stub.count == 0)
        #expect(ai.keyStatus == .missing)
    }

    @Test func notConfirmedSendsNothing() async throws {
        let (ai, feed, _, _) = try model(confirmed: false)
        await tryEveryPath(ai)
        #expect(stub.count == 0)
        #expect(!ai.isActive && !ai.canSearchNow && !feed.showsAI)
        #expect(!ai.setMode(.aiSearch))
    }

    /// The confirmation is per provider: Anthropic's does not let a search
    /// go to OpenAI.
    @Test func aConfirmationForTheOtherProviderSendsNothing() async throws {
        let (ai, _, _, _) = try model(provider: .anthropic)
        ai.setProvider(.openai)
        #expect(!ai.confirmed)
        await tryEveryPath(ai)
        #expect(stub.count == 0)
    }

    /// The app's own stores start empty in a fresh test host: no key under
    /// either provider is found by the default store's service.
    @Test func theAppsOwnKeyStoreIsTheKeychainOne() throws {
        let context = try inMemoryContext()
        let ai = AISearchModel(context: context, feed: FeedModel(context: context))
        #expect(!ai.isDebugFrozenInMemory)
        #expect(ai.provider == nil)
        #expect(!ai.isActive)
    }
}
