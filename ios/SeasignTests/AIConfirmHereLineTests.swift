import Foundation
import Security
import SwiftData
import Testing

@testable import Seasign

/// Task 254: the line on a phone that took Let AI Search from another phone
/// (task 247) but has not confirmed here. Text only: it shows in exactly that
/// state, never for a free, 2.99, lapsed, unknown, signed-out or unreadable
/// phone (which keep their own reason line), and enables nothing.
@Suite @MainActor struct AIConfirmHereLineTests {
    private let stub = DiscoverStub()
    private let feedStub = FeedStub()

    static let allPreconditions: [AIPrecondition] = [
        .ready, .needsInterests, .signInNeeded, .sessionUnreadable,
        .subscriptionNeeded, .subscriptionNotActive, .subscriptionUnchecked, .aiTierNeeded,
    ]

    // MARK: The pure rule

    /// Every precondition, crossed with the stored mode, confirmed or not and
    /// interests or none: the line comes back for one combination only.
    @Test func theLineShowsInExactlyOneState() {
        var shown: [(AIPrecondition, AIMode, Bool, Bool)] = []
        for precondition in Self.allPreconditions {
            for mode in [AIMode.myList, .aiSearch] {
                for confirmed in [false, true] {
                    for interests in [[], ["tide pools"]] as [[String]] {
                        let line = AIConfirmHereNotice.line(
                            storedMode: mode, interests: interests, confirmed: confirmed, precondition: precondition
                        )
                        if let line {
                            #expect(line == "Turn on Let AI Search on this iPhone to use it here.")
                            shown.append((precondition, mode, confirmed, !interests.isEmpty))
                        }
                    }
                }
            }
        }
        #expect(shown.count == 1)
        #expect(shown.first.map { $0.0 == .ready && $0.1 == .aiSearch && !$0.2 && $0.3 } == true)
    }

    /// Every precondition but `.ready` already has its own line, and the new
    /// one never shows beside it.
    @Test func everyOtherPreconditionKeepsItsOwnLine() {
        for precondition in Self.allPreconditions where precondition != .ready {
            #expect(precondition.message != nil)
            #expect(AIConfirmHereNotice.line(
                storedMode: .aiSearch, interests: ["tide pools"], confirmed: false, precondition: precondition
            ) == nil)
        }
    }

    // MARK: The model

    /// A phone whose store holds Let AI Search and interests, as a pull from
    /// another phone leaves it, and this phone's own confirmation as given.
    private func pulledPhone(
        _ standing: SubscriptionStanding,
        session: InMemorySessionTokenStore = InMemorySessionTokenStore(.sample),
        confirmed: Bool = false,
        context: ModelContext? = nil
    ) throws -> (ai: AISearchModel, feed: FeedModel, context: ModelContext) {
        let context = try context ?? inMemoryContext()
        let settings = SkyStore(context: context).settings()
        settings.aiModeRaw = AIMode.aiSearch.rawValue
        settings.aiInterestsText = "tide pools, new telescopes"
        settings.aiSharingConfirmed = confirmed ? true : nil
        try context.save()
        let feed = FeedModel(api: stubbedFeedAPI(feedStub), context: context)
        let ai = AISearchModel(
            api: stubbedDiscoverAPI(stub, session: session),
            context: context,
            sessionStore: session,
            feed: feed,
            subscription: TestSubscription(standing)
        )
        ai.setAppActive(true)
        return (ai, feed, context)
    }

    /// The AI tier, signed in, unconfirmed: the line shows, and nothing is
    /// on. Search now sends nothing; the pill still asks the confirmation.
    @Test func anUnconfirmedAITierPhoneShowsTheLineAndNothingRuns() async throws {
        let phone = try pulledPhone(.ai)
        let ai = phone.ai
        #expect(ai.mode == .aiSearch)
        #expect(ai.precondition == .ready)
        #expect(ai.precondition.message == nil)
        #expect(ai.confirmHereLine == AIConfirmHereNotice.line)
        #expect(!ai.isActive)
        #expect(ai.shownMode == .myList)
        #expect(!ai.canSearchNow)
        #expect(!phone.feed.showsAI)
        #expect(ai.asksConfirmationToTurnOn)
        #expect(!ai.setMode(.aiSearch))
        await ai.searchNow()
        await ai.refreshIfDue()
        #expect(stub.count == 0)
        #expect(ai.confirmHereLine == AIConfirmHereNotice.line)
        // Confirming here turns it on and the line goes.
        #expect(ai.confirmSharing())
        #expect(ai.isActive)
        #expect(ai.confirmHereLine == nil)
    }

    /// The same state reached by a pull while the app runs
    /// (`reloadFromStore`), not at launch.
    @Test func aPullWhileRunningShowsTheLine() throws {
        let context = try inMemoryContext()
        let feed = FeedModel(api: stubbedFeedAPI(feedStub), context: context)
        let session = InMemorySessionTokenStore(.sample)
        let ai = AISearchModel(
            api: stubbedDiscoverAPI(stub, session: session),
            context: context,
            sessionStore: session,
            feed: feed,
            subscription: TestSubscription(.ai)
        )
        #expect(ai.confirmHereLine == nil)
        let settings = SkyStore(context: context).settings()
        settings.aiInterestsText = "tide pools"
        settings.aiModeRaw = AIMode.aiSearch.rawValue
        try context.save()
        ai.reloadFromStore()
        #expect(ai.confirmHereLine == AIConfirmHereNotice.line)
        #expect(!ai.isActive && !feed.showsAI && !ai.canSearchNow)
        #expect(stub.count == 0)
    }

    /// Free, 2.99, lapsed and unknown phones: no line, their own reason
    /// line stays, nothing is sent.
    @Test(arguments: [SubscriptionStanding.free, .base, .lapsed, .unknown])
    func aPhoneWithoutTheAITierKeepsItsOwnLine(_ standing: SubscriptionStanding) async throws {
        let ai = try pulledPhone(standing).ai
        #expect(ai.confirmHereLine == nil)
        #expect(ai.precondition.message != nil)
        #expect(!ai.isActive && !ai.canSearchNow)
        await ai.searchNow()
        #expect(stub.count == 0)
    }

    /// Signed out, or a Keychain that cannot be read: no line, their own
    /// reason line stays.
    @Test func aSignedOutOrUnreadablePhoneKeepsItsOwnLine() throws {
        let signedOut = try pulledPhone(.ai, session: InMemorySessionTokenStore(nil)).ai
        #expect(signedOut.precondition == .signInNeeded)
        #expect(signedOut.confirmHereLine == nil)
        #expect(signedOut.precondition.message != nil)

        let unreadable = InMemorySessionTokenStore(.sample)
        unreadable.setFailure(KeychainFailure(status: errSecInteractionNotAllowed))
        let locked = try pulledPhone(.ai, session: unreadable).ai
        #expect(locked.precondition == .sessionUnreadable)
        #expect(locked.confirmHereLine == nil)
        #expect(locked.precondition.message != nil)
    }

    /// A confirmed phone, Use My List stored, or no interests: no line.
    @Test func otherStatesShowNoLine() throws {
        #expect(try pulledPhone(.ai, confirmed: true).ai.confirmHereLine == nil)

        let myList = try inMemoryContext()
        let settings = SkyStore(context: myList).settings()
        settings.aiModeRaw = AIMode.myList.rawValue
        settings.aiInterestsText = "tide pools"
        try myList.save()
        let session = InMemorySessionTokenStore(.sample)
        let onMyList = AISearchModel(
            api: stubbedDiscoverAPI(stub, session: session), context: myList, sessionStore: session,
            feed: FeedModel(api: stubbedFeedAPI(feedStub), context: myList), subscription: TestSubscription(.ai)
        )
        #expect(onMyList.confirmHereLine == nil)

        // Let AI Search pulled with no interest reads as Use My List (task 247).
        let phone = try pulledPhone(.ai)
        phone.ai.setInterests("")
        #expect(phone.ai.confirmHereLine == nil)
        #expect(phone.ai.precondition == .needsInterests)
    }

    /// `-debugAIFromOtherPhone YES`: the sample shows the line, is frozen in
    /// memory, asks no confirmation on its own and has AI off.
    @Test func theFromOtherPhoneSampleShowsTheLine() throws {
        let context = try inMemoryContext()
        let samples = SeasignApp.debugSamples(
            feed: FeedModel(context: context), saved: SavedModel(context: context),
            subscription: TestSubscription(.ai), showFeed: true, showSaved: false, showAI: true,
            aiFromOtherPhone: true
        )
        let ai = try #require(samples.ai)
        #expect(ai.isDebugFrozenInMemory)
        #expect(!ai.debugShowsConfirmation)
        #expect(ai.mode == .aiSearch)
        #expect(!ai.confirmed)
        #expect(ai.confirmHereLine == AIConfirmHereNotice.line)
        #expect(!ai.isActive && !samples.feed.showsAI)
    }
}
