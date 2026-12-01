import Foundation
import HTTPTypes
import Security
import SwiftData
import Testing

@testable import Seasign

/// A clock the tests can move.
private final class WaitClock: @unchecked Sendable {
    private let lock = NSLock()
    /// 18:05 on Sunday 15 November 2026 in New York (23:05 UTC).
    private var value = instant("2026-11-15T23:05:00Z")
    var now: Date {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
    func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
}

/// Task 238's waits, kept by task 258 beside the cap's spacing: after a
/// "try later" failure automatic searches wait 15 minutes, doubling with
/// each failure in a row up to 6 hours, kept across relaunches; Seasign's
/// `Retry-After` is kept too; after a 400 none is sent until the interests
/// change or a search succeeds; nothing is searched by itself while the
/// scene is not active (a background launch for a push). What only the
/// builds of 2026-11-27 to 2026-12-01 stored (a server refusal, a wait to
/// the next UTC day) is not believed. `stub.count` is every discover
/// request that reached the transport.
@Suite @MainActor struct AISearchWaitTests {
    private let clock = WaitClock()
    private let stub = DiscoverStub()
    private let feedStub = FeedStub()

    /// The same store and Keychain a relaunch would find.
    private struct Launch {
        var context: ModelContext
        var keys: InMemoryKeyStore
        var tokens: InMemorySessionTokenStore
    }

    /// AI search on: signed in, Anthropic chosen with its key, confirmed,
    /// interests set, a cap of 20 (spacing 72 minutes), stored as an
    /// earlier run left them.
    private func firstLaunch() throws -> Launch {
        let context = try inMemoryContext()
        let row = SkyStore(context: context).settings()
        row.aiModeRaw = AIMode.aiSearch.rawValue
        row.aiInterestsText = "tide pools, new telescopes"
        row.aiProviderRaw = "anthropic"
        row.aiConfirmedProvidersRaw = "anthropic"
        row.aiDailyCap = 20
        try context.save()
        return Launch(
            context: context,
            keys: InMemoryKeyStore([.anthropic: APIKey(typed: fakeKey)!]),
            tokens: InMemorySessionTokenStore(.sample)
        )
    }

    /// A model on `launch`, as the app makes one at each launch; the scene
    /// is active unless told otherwise.
    private func open(_ launch: Launch, active: Bool = true) -> (AISearchModel, FeedModel) {
        let clock = clock
        let feed = FeedModel(api: stubbedFeedAPI(feedStub), context: launch.context, now: { clock.now })
        let ai = AISearchModel(
            api: stubbedDiscoverAPI(stub, session: launch.tokens),
            context: launch.context,
            keyStore: launch.keys,
            sessionStore: launch.tokens,
            feed: feed,
            now: { clock.now },
            zone: { TimeZone(identifier: "America/New_York")! }
        )
        ai.setAppActive(active)
        return (ai, feed)
    }

    private func settings(_ context: ModelContext) throws -> Settings {
        try #require(try context.fetch(FetchDescriptor<Settings>()).first)
    }

    /// Automatic triggers, as Today sends them (launch, each return to the
    /// foreground).
    private func trigger(_ ai: AISearchModel, times: Int = 1) async {
        for _ in 0..<times { await ai.refreshIfDue() }
    }

    // MARK: "Try later"

    @Test func theWaitGrowsToSixHours() {
        let minutes = (1...8).map { AISearchModel.retryWait(afterFailures: $0) / 60 }
        #expect(minutes == [15, 30, 60, 120, 240, 360, 360, 360])
        #expect(AISearchModel.retryWait(afterFailures: 0) == 15 * 60)
        #expect(AISearchModel.retryWait(afterFailures: 1_000) == 6 * 3600)
    }

    /// No network: automatic triggers inside the wait send nothing, the
    /// wait grows with each failure in a row (past the cap's spacing), it is
    /// kept across a relaunch, and a success resets it.
    @Test func tryLaterFailuresWaitAndTheWaitGrows() async throws {
        let launch = try firstLaunch()
        let (ai, feed) = open(launch)
        stub.fail(with: URLError(.notConnectedToInternet))
        await trigger(ai)
        #expect(stub.count == 1)
        #expect(ai.isActive)
        #expect(feed.showsAI)
        // The spacing (72 minutes) is longer than the first wait.
        let spacing = DailyCap.spacing(cap: 20)
        #expect(ai.nextSearchAt == clock.now.addingTimeInterval(15 * 60))
        clock.advance(spacing)
        await trigger(ai)
        #expect(stub.count == 2)
        #expect(ai.nextSearchAt == clock.now.addingTimeInterval(30 * 60))
        clock.advance(spacing)
        await trigger(ai)
        #expect(stub.count == 3)
        #expect(ai.nextSearchAt == clock.now.addingTimeInterval(60 * 60))
        clock.advance(spacing)
        await trigger(ai)
        #expect(stub.count == 4)
        // Two hours now: longer than the spacing.
        let until = clock.now.addingTimeInterval(120 * 60)
        #expect(ai.nextSearchAt == until)
        #expect(try settings(launch.context).aiNextSearchAt == until)
        clock.advance(spacing)
        await trigger(ai, times: 3)
        #expect(stub.count == 4)
        // A relaunch keeps it.
        let (relaunched, _) = open(launch)
        #expect(relaunched.nextSearchAt == until)
        await trigger(relaunched, times: 3)
        #expect(stub.count == 4)
        clock.now = until
        await trigger(relaunched)
        #expect(stub.count == 5)

        // Search now does not wait; a success resets the count.
        stub.answer(.ok, discoverJSONThreeItems)
        await relaunched.searchNow()
        #expect(stub.count == 6)
        #expect(relaunched.failuresInARow == 0)
        #expect(relaunched.problem == nil)
    }

    /// Each "try later" answer starts the wait; the rest do not.
    @Test(arguments: [
        (402, "quota_exceeded", true),
        (429, "rate_limited", true),
        (500, "internal_error", true),
        (502, "provider_error", true),
        (504, "timeout", true),
        (400, "invalid_request", false),
        (401, "invalid_key", false),
    ] as [(Int, String, Bool)])
    func whichAnswersWait(status: Int, code: String, waits: Bool) async throws {
        let launch = try firstLaunch()
        let (ai, _) = open(launch)
        stub.answer(.init(code: status), discoverErrorJSON(code))
        await ai.searchNow()
        #expect((ai.nextSearchAt == clock.now.addingTimeInterval(15 * 60)) == waits)
        #expect((ai.nextSearchAt == nil) == !waits)
    }

    /// A failure of Search now holds the automatic searches too.
    @Test func aFailedSearchNowAlsoHoldsAutomaticSearches() async throws {
        let launch = try firstLaunch()
        let (ai, _) = open(launch)
        stub.answer(.init(code: 502), discoverErrorJSON("provider_error"))
        await ai.searchNow()
        await trigger(ai, times: 3)
        #expect(stub.count == 1)
        #expect(ai.canSearchNow)
        await ai.searchNow()
        #expect(stub.count == 2)
    }

    // MARK: What earlier builds stored

    /// A wait further ahead than this build ever stores (the builds of
    /// 2026-11-27 stored the next UTC day, up to 25 hours) is not believed;
    /// nor is a stored server refusal or an old problem.
    @Test func whatTheSubscriptionBuildsStoredIsNotBelieved() async throws {
        let launch = try firstLaunch()
        let row = try settings(launch.context)
        row.aiNextSearchAt = clock.now.addingTimeInterval(20 * 3600)
        row.aiServerRefusalRaw = "subscription_required|1795000000"
        row.aiLastProblemRaw = "daily_limit_reached"
        try launch.context.save()
        let (ai, _) = open(launch)
        #expect(ai.nextSearchAt == nil)
        #expect(ai.problem == nil)
        #expect(ai.isActive)
        await trigger(ai)
        #expect(stub.count == 1)
    }

    @Test func aBelievableStoredWaitIsKept() throws {
        let launch = try firstLaunch()
        let row = try settings(launch.context)
        row.aiNextSearchAt = clock.now.addingTimeInterval(5 * 3600)
        try launch.context.save()
        let (ai, _) = open(launch)
        #expect(ai.nextSearchAt == clock.now.addingTimeInterval(5 * 3600))
    }

    // MARK: A 400

    /// After a 400 no automatic search until the parsed interests change
    /// (a space or a repeated comma is no change), across a relaunch; Search
    /// now may still try.
    @Test func a400HoldsAutomaticSearchesUntilTheInterestsChange() async throws {
        let launch = try firstLaunch()
        let (first, _) = open(launch)
        stub.answer(.init(code: 400), discoverErrorJSON("invalid_request"))
        await trigger(first)
        #expect(first.invalidRequestHold)
        #expect(first.problem == .invalidRequest)
        clock.advance(2 * 86_400)
        await trigger(first, times: 3)
        #expect(stub.count == 1)

        let (second, _) = open(launch)
        #expect(second.invalidRequestHold)
        await trigger(second, times: 3)
        second.setInterests("tide pools,  new telescopes, ")
        await trigger(second, times: 3)
        #expect(stub.count == 1)
        await second.searchNow()
        #expect(stub.count == 2)

        stub.answer(.ok, discoverJSONThreeItems)
        second.setInterests("tide pools, lake ice")
        #expect(!second.invalidRequestHold)
        #expect(try settings(launch.context).aiInvalidRequestHold == nil)
        clock.advance(2 * 86_400)
        await trigger(second)
        #expect(stub.count == 3)
    }

    /// A 400 hold also ends with a search that succeeds.
    @Test func aSuccessEndsTheInvalidRequestHold() async throws {
        let launch = try firstLaunch()
        let (ai, _) = open(launch)
        stub.answer(.init(code: 400), discoverErrorJSON("invalid_request"))
        await ai.searchNow()
        stub.answer(.ok, discoverJSONThreeItems)
        await ai.searchNow()
        #expect(!ai.invalidRequestHold)
        #expect(try settings(launch.context).aiInvalidRequestHold == nil)
    }

    // MARK: The scene

    /// A background launch (a push): Today's scene is not active, so the
    /// automatic trigger sends nothing; once the scene is active it sends.
    @Test func aBackgroundLaunchTriggersNothing() async throws {
        let launch = try firstLaunch()
        let (ai, _) = open(launch, active: false)
        #expect(!ai.isAppActive)
        await trigger(ai, times: 3)
        #expect(stub.count == 0)
        ai.setAppActive(true)
        await trigger(ai)
        #expect(stub.count == 1)
        ai.setAppActive(false)
        clock.advance(2 * 86_400)
        await trigger(ai)
        #expect(stub.count == 1)
    }

    /// A model is not active until Today says so.
    @Test func aNewModelIsNotActive() throws {
        let (ai, _) = open(try firstLaunch(), active: false)
        #expect(!ai.isAppActive)
        let fresh = AISearchModel(
            context: try inMemoryContext(), keyStore: InMemoryKeyStore(), sessionStore: InMemorySessionTokenStore(.sample),
            feed: FeedModel(context: try inMemoryContext())
        )
        #expect(!fresh.isAppActive)
    }
}

/// Task 238: the session token's Keychain item, as Google's refresh token
/// is: readable after the first unlock, this device only, never
/// synchronised. The real Keychain, under a service of the tests' own.
@Suite(.serialized) struct SessionTokenKeychainAttributeTests {
    private let store = KeychainSessionTokenStore(service: "seasign.tests.session-token-attributes", account: "test")

    @Test func theTokenIsAThisDeviceOnlyItemThatNeverSynchronises() throws {
        defer { try? store.delete() }
        try store.delete()
        #expect(try store.storedAttributes() == nil)
        try store.save(.sample)
        let added = try #require(try store.storedAttributes())
        #expect(added.accessible == (kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String))
        #expect(!added.synchronizable)
        // Replacing it (the update path) keeps both.
        try store.save(try #require(SessionToken("test-session-not-real-2222")))
        let replaced = try #require(try store.storedAttributes())
        #expect(replaced.accessible == (kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String))
        #expect(!replaced.synchronizable)
    }
}
