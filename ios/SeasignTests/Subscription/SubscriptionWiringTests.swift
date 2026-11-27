import Foundation
import SwiftData
import Testing

@testable import Seasign

/// How the app wires the subscription (task 217). The production wiring
/// gives AI search the real StoreKit-backed model, starting Unknown, with
/// no default that says Subscribed; a DEBUG subscription state never
/// reaches AI search on the user's own store and Keychain.
@Suite @MainActor struct SubscriptionWiringTests {
    private let stub = DiscoverStub()

    /// AI search on `subscription`, signed in (a session token in memory: the
    /// stand-in for the real Keychain) with interests.
    private func aiSearch(on subscription: any SubscriptionSource, realStore: ScriptedSubscriptionStore) async throws -> AISearchModel {
        let context = try inMemoryContext()
        let feed = FeedModel(api: stubbedFeedAPI(FeedStub()), context: context)
        let ai = AISearchModel(
            api: stubbedDiscoverAPI(stub),
            context: context,
            sessionStore: InMemorySessionTokenStore(.sample),
            feed: feed,
            subscription: subscription,
            zone: { TimeZone(identifier: "America/New_York")! }
        )
        ai.setInterests("tide pools")
        // Active, so `refreshIfDue` really asks (task 238 review: on a model
        // never made active it returned at once and tested nothing).
        ai.setAppActive(true)
        return ai
    }

    @Test func theProductionWiringGivesAISearchTheRealModel() async throws {
        let store = ScriptedSubscriptionStore(.failed)
        let wiring = SeasignApp.subscriptionWiring(debugState: nil, showAI: false, realStore: store)
        #expect(wiring.ai === wiring.real)
        #expect(wiring.gate.subscription === wiring.real)
        #expect(wiring.gate.decision == .popup(.unknown))
        // The Release path's own function gives the same.
        let release = SeasignApp.productionSubscription(realStore: store, storefront: DebugStorefront())
        #expect(release.ai === release.real)
        #expect(release.gate.subscription === release.real)
        // Locked from the start: nothing has answered, and the state allows nothing.
        #expect(wiring.real.state == .unknown)
        #expect(!wiring.real.hasAnswered)
        #expect(!wiring.ai.hasAnswered)
        #expect(!wiring.ai.access.allowsPaidFeatures)
        // AI search reads the real store, and nothing says Subscribed for it.
        #expect(await wiring.ai.refresh().state == .unknown)
        #expect(store.reads == 1)
    }

    /// The task 216 hazard: a DEBUG subscription state without the AI
    /// sample must never decide AI search on the user's store and Keychain.
    /// AI search follows the real store whatever the debug state says.
    /// Every debug standing, the AI tier included (task 229): a debug `ai`
    /// never lets AI search send while the real store cannot be read, and a
    /// debug `base` never stops it once the real store says `ai`.
    @Test(arguments: SubscriptionStanding.allCases)
    func aDebugStateWithoutTheAISampleNeverReachesAISearch(_ debugState: SubscriptionStanding) async throws {
        let store = ScriptedSubscriptionStore(FixedSubscriptionStore.reading(for: .ai))
        let wiring = SeasignApp.subscriptionWiring(debugState: debugState, showAI: false, realStore: store)
        #expect(wiring.ai === wiring.real)
        // The debug state is the gate's alone.
        #expect(wiring.gate.standing == debugState)
        let ai = try await aiSearch(on: wiring.ai, realStore: store)
        await wiring.ai.refresh()
        #expect(ai.confirmSharing())

        // The real store can't be read (every phone until the product exists).
        store.reading = .failed
        await ai.searchNow()
        await ai.refreshIfDue()
        #expect(stub.count == 0)
        #expect(!ai.isActive)

        // Nor on the real 2.99 tier, whatever the debug state says.
        store.reading = FixedSubscriptionStore.reading(for: .base)
        await ai.searchNow()
        #expect(stub.count == 0)
        #expect(wiring.real.tier == .base)

        // And it is the real store that lets it through again, not the debug state.
        store.reading = FixedSubscriptionStore.reading(for: .ai)
        await ai.searchNow()
        #expect(stub.count == 1)
    }

    /// With `-debugAI` and `-debugSubscription base` the frozen sample is on
    /// the 2.99 tier: its toggle says the plan line (the screenshot of the
    /// AI section for a base subscriber).
    @Test func theAISampleFollowsADebugBaseTier() async throws {
        let store = ScriptedSubscriptionStore(.failed)
        let wiring = SeasignApp.subscriptionWiring(debugState: .base, showAI: true, realStore: store)
        #expect(wiring.ai !== wiring.real)
        let access = await wiring.ai.refresh()
        #expect(access.state == .subscribed)
        #expect(access.tier == .base)
        #expect(!AIRule.mayRun(access))
        #expect(wiring.gate.aiPlanUpsell != nil)
    }

    /// With `-debugAI` the frozen in-memory sample follows the debug state.
    @Test func theAISampleFollowsTheDebugState() async throws {
        let store = ScriptedSubscriptionStore(.failed)
        let wiring = SeasignApp.subscriptionWiring(debugState: .lapsed, showAI: true, realStore: store)
        #expect(wiring.ai !== wiring.real)
        #expect(await wiring.ai.refresh().state == .lapsed)
        #expect(store.reads == 0)
    }
}
