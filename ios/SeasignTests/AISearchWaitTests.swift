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

/// A session store whose `delete` fails while reads keep answering the
/// token, standing in for a Keychain that will not delete (task 238 item
/// 5). `InMemorySessionTokenStore.setFailure` would break reads too, so a
/// test with it would pass whatever the model did.
private final class UndeletableSessionStore: SessionTokenStore, @unchecked Sendable {
    private let lock = NSLock()
    private var token: SessionToken?
    var deleteFails = true
    private(set) var deletes = 0

    init(_ token: SessionToken?) { self.token = token }

    func read() throws -> SessionToken? { lock.withLock { token } }
    func save(_ token: SessionToken) throws { lock.withLock { self.token = token } }
    func delete() throws {
        try lock.withLock {
            deletes += 1
            if deleteFails { throw KeychainFailure(status: errSecInteractionNotAllowed) }
            token = nil
        }
    }
}

@MainActor
private final class EndedCounter {
    var value = 0
}

/// A subscription whose `access` and whose fresh read can disagree, to pin
/// that a search goes by the fresh read (`refresh()`'s answer), never by
/// `access` (task 238 item 3).
@MainActor
private final class SplitSubscription: SubscriptionSource {
    var access: SubscriptionAccess
    var fresh: SubscriptionAccess
    let hasAnswered = true
    private(set) var reads = 0
    /// Runs inside each read, before it returns.
    var duringRead: (@MainActor () -> Void)?

    init(access: SubscriptionStanding, fresh: SubscriptionStanding) {
        self.access = SubscriptionAccess(standing: access, isSignedIn: false)
        self.fresh = SubscriptionAccess(standing: fresh, isSignedIn: false)
    }

    func refresh() async -> SubscriptionAccess {
        reads += 1
        duringRead?()
        return fresh
    }

    func whenJudged(_ handler: @escaping @MainActor (SubscriptionAccess) -> Void) {}
}

/// Task 238: the phone asks for AI search at most once per UTC day by
/// itself and remembers that across relaunches; it keeps the server's 403
/// across relaunches until the next UTC day after the refused request, a
/// 200, an answered read that is not Subscribed on the AI tier (free,
/// lapsed, the 2.99 tier), a new sign-in or a link answered active on the
/// AI tier (task 239), and its problem line goes with it;
/// it waits, growing, after "try later" failures and stops after a 400
/// until the interests change; it never searches by itself while the scene
/// is not active (a background launch for a push); and a 401 whose token
/// will not delete stops the sends. `stub.count` is every discover request
/// that reached the transport.
@Suite @MainActor struct AISearchWaitTests {
    private let clock = WaitClock()
    private let stub = DiscoverStub()
    private let feedStub = FeedStub()

    /// The same store, Keychain and subscription a relaunch would find.
    private struct Launch {
        var context: ModelContext
        var tokens: any SessionTokenStore
        var subscription: any SubscriptionSource
    }

    /// AI search on: subscribed on the AI tier, signed in, confirmed,
    /// interests set, stored as an earlier run left them.
    private func firstLaunch(
        tokens: any SessionTokenStore = InMemorySessionTokenStore(.sample),
        subscription: any SubscriptionSource = TestSubscription(.ai)
    ) throws -> Launch {
        let context = try inMemoryContext()
        let row = SkyStore(context: context).settings()
        row.aiModeRaw = AIMode.aiSearch.rawValue
        row.aiInterestsText = "tide pools, new telescopes"
        row.aiSharingConfirmed = true
        try context.save()
        return Launch(context: context, tokens: tokens, subscription: subscription)
    }

    /// A model on `launch`, as the app makes one at each launch; the scene
    /// is active unless told otherwise.
    private func open(_ launch: Launch, active: Bool = true) -> (AISearchModel, FeedModel) {
        let clock = clock
        let feed = FeedModel(api: stubbedFeedAPI(feedStub), context: launch.context, now: { clock.now })
        let ai = AISearchModel(
            api: stubbedDiscoverAPI(stub, session: launch.tokens),
            context: launch.context,
            sessionStore: launch.tokens,
            feed: feed,
            subscription: launch.subscription,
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

    // MARK: Once per UTC day, across relaunches

    /// After a 200, two relaunches on the same UTC day send nothing (the
    /// reviewer measured three requests); after UTC midnight one goes.
    @Test(arguments: [false, true])
    func relaunchesOnTheSameUTCDaySendNothing(kept: Bool) async throws {
        let launch = try firstLaunch()
        if kept { stub.answer(.ok, discoverJSONKept) }
        let (first, _) = open(launch)
        await trigger(first)
        #expect(stub.count == 1)
        #expect(try settings(launch.context).aiNextSearchAt == instant("2026-11-16T00:00:00Z"))

        clock.advance(10 * 60)
        let (second, _) = open(launch)
        #expect(second.nextSearchAt == instant("2026-11-16T00:00:00Z"))
        await trigger(second, times: 3)
        clock.advance(30 * 60)
        let (third, _) = open(launch)
        await trigger(third, times: 3)
        #expect(stub.count == 1)
        // Nothing from before the relaunch is shown as a new result.
        #expect(third.lastSearch == nil)
        #expect(third.resultLine == nil)

        // 00:00 UTC: a new day, one request.
        clock.now = instant("2026-11-16T00:00:01Z")
        let (fourth, _) = open(launch)
        #expect(fourth.nextSearchAt == nil)
        await trigger(fourth, times: 3)
        #expect(stub.count == 2)
    }

    /// The server's daily limit and a timed-out search are kept the same way
    /// (a first daily limit as the short wait for a kept result, task 246).
    @Test func theServersWaitsSurviveARelaunch() async throws {
        let launch = try firstLaunch()
        stub.answer(.init(code: 429), discoverErrorJSON("daily_limit_reached"), retryAfter: "3300")
        let (first, _) = open(launch)
        await first.searchNow()
        let (second, _) = open(launch)
        #expect(second.nextSearchAt == clock.now.addingTimeInterval(15 * 60))
        await trigger(second, times: 3)
        #expect(stub.count == 1)
        // Search now may always try; the server decides.
        stub.answer(.init(code: 504), discoverErrorJSON("timeout"))
        await second.searchNow()
        #expect(stub.count == 2)
        let (third, _) = open(launch)
        #expect(third.nextSearchAt == instant("2026-11-16T00:00:00Z"))
        await trigger(third, times: 3)
        #expect(stub.count == 2)
    }

    /// No answer shortens the day's wait: a Search now that meets the
    /// network limit (60 s) after the day's result leaves it at midnight.
    @Test func noAnswerShortensTheDaysWait() async throws {
        let launch = try firstLaunch()
        let (ai, _) = open(launch)
        await trigger(ai)
        stub.answer(.init(code: 429), discoverErrorJSON("rate_limited"), retryAfter: "60")
        await ai.searchNow()
        #expect(ai.nextSearchAt == instant("2026-11-16T00:00:00Z"))
        stub.answer(.init(code: 503), discoverErrorJSON("search_unavailable"))
        await ai.searchNow()
        #expect(ai.nextSearchAt == instant("2026-11-16T00:00:00Z"))
        #expect(ai.automaticNotBefore == instant("2026-11-16T00:00:00Z"))
        clock.advance(20 * 60)
        await trigger(ai, times: 3)
        #expect(stub.count == 3)
    }

    /// A stored wait in the past, or further ahead than any the server
    /// gives (the clock was changed), is not believed.
    @Test func anUnbelievableStoredWaitIsIgnored() async throws {
        let launch = try firstLaunch()
        try settings(launch.context).aiNextSearchAt = clock.now.addingTimeInterval(AISearchModel.longestStoredWait + 60)
        try launch.context.save()
        let (far, _) = open(launch)
        #expect(far.nextSearchAt == nil)
        try settings(launch.context).aiNextSearchAt = clock.now.addingTimeInterval(-60)
        try launch.context.save()
        let (past, _) = open(launch)
        #expect(past.nextSearchAt == nil)
        try settings(launch.context).aiNextSearchAt = clock.now.addingTimeInterval(AISearchModel.longestStoredWait)
        try launch.context.save()
        let (longest, _) = open(launch)
        #expect(longest.nextSearchAt == clock.now.addingTimeInterval(AISearchModel.longestStoredWait))
    }

    // MARK: The 403, across relaunches

    /// After a 403 a relaunch the same UTC day sends nothing by itself and
    /// AI does not show as on (the reviewer saw a relaunch send again). The
    /// refusal lasts until the next UTC day after the refused request (task
    /// 238 rework: a 30-day probe stayed locked out): then one automatic
    /// attempt a day asks the server again, and the server decides. The
    /// person's Search now may always try, and a 200 clears it.
    @Test(arguments: [("subscription_required", AISearchProblem.subscriptionRequired), ("ai_plan_required", .aiPlanRequired)])
    func a403SurvivesARelaunchUntilTheNextUTCDay(code: String, problem: AISearchProblem) async throws {
        let launch = try firstLaunch()
        let (first, _) = open(launch)
        await trigger(first)
        stub.answer(.init(code: 403), discoverErrorJSON(code))
        await first.searchNow()
        #expect(first.serverRefusal == problem)
        #expect(first.serverRefusalUntil == instant("2026-11-16T00:00:00Z"))
        #expect(try settings(launch.context).aiServerRefusalRaw == problem.rawValue + "|1794787200")

        clock.advance(10 * 60)
        let (second, feed) = open(launch)
        #expect(second.serverRefusal == problem)
        #expect(!second.isActive)
        #expect(!feed.showsAI)
        #expect(second.problem == problem)
        await trigger(second, times: 3)
        #expect(stub.count == 2)

        // The next UTC day: the refusal and its line are gone, and one
        // automatic attempt asks again; refused again, it waits a day more.
        clock.now = instant("2026-11-16T00:00:05Z")
        let (third, _) = open(launch)
        #expect(third.serverRefusal == nil)
        #expect(third.problem == nil)
        await trigger(third, times: 3)
        #expect(stub.count == 3)
        #expect(third.serverRefusal == problem)
        #expect(third.serverRefusalUntil == instant("2026-11-17T00:00:00Z"))
        // In the same run, the day after: one more attempt.
        clock.now = instant("2026-11-17T00:00:05Z")
        await trigger(third, times: 3)
        #expect(stub.count == 4)

        stub.answer(.ok, discoverJSONThreeItems)
        await third.searchNow()
        #expect(stub.count == 5)
        #expect(third.serverRefusal == nil)
        #expect(third.isActive)
        #expect(try settings(launch.context).aiServerRefusalRaw == nil)
        let (fourth, _) = open(launch)
        #expect(fourth.serverRefusal == nil)
        #expect(fourth.isActive)
    }

    /// The expiry only removes a reason not to send: on the 2.99 tier, or
    /// signed out, the next day's attempt still sends nothing.
    @Test func theExpiryNeverSendsByItself() async throws {
        let base = TestSubscription(.ai)
        let launch = try firstLaunch(subscription: base)
        let (first, _) = open(launch)
        stub.answer(.init(code: 403), discoverErrorJSON("ai_plan_required"))
        await first.searchNow()
        #expect(stub.count == 1)
        base.set(.base)
        clock.now = instant("2026-11-16T00:00:05Z")
        let (second, _) = open(launch)
        #expect(second.serverRefusal == nil)
        await trigger(second, times: 3)
        #expect(stub.count == 1)
    }

    /// A refusal kept by an earlier build (no day with it) is not kept past
    /// the launch that reads it.
    @Test func aRefusalWithoutItsDayLapsesAtLaunch() async throws {
        let launch = try firstLaunch()
        try settings(launch.context).aiServerRefusalRaw = AISearchProblem.subscriptionRequired.rawValue
        try launch.context.save()
        let (ai, _) = open(launch)
        #expect(ai.serverRefusal == nil)
        await trigger(ai)
        #expect(stub.count == 1)
    }

    /// A stored refusal day further ahead than a day and a margin
    /// (`AISearchModel.longestStoredWait`) is not believed (task 240): the
    /// 403 came while the clock ran ahead, or the value is not a time. It
    /// lapses at launch like a refusal without its day, and one automatic
    /// attempt asks the server again; the server decides.
    @Test(arguments: ["inf", "-inf", "nan", "1e300", "far"])
    func anUnbelievableRefusalDayLapsesAtLaunch(day: String) async throws {
        let launch = try firstLaunch()
        let stored = day == "far"
            ? String(Int(clock.now.addingTimeInterval(AISearchModel.longestStoredWait + 60).timeIntervalSince1970))
            : day
        try settings(launch.context).aiServerRefusalRaw = AISearchProblem.subscriptionRequired.rawValue + "|" + stored
        try launch.context.save()
        let (ai, feed) = open(launch)
        #expect(ai.serverRefusal == nil)
        #expect(ai.serverRefusalUntil == nil)
        #expect(try settings(launch.context).aiServerRefusalRaw == nil)
        #expect(ai.isActive)
        #expect(feed.showsAI)
        await trigger(ai, times: 3)
        #expect(stub.count == 1)
    }

    /// A day up to the margin ahead is kept: the next UTC day after a
    /// refused request is at most a day ahead of a clock that did not move.
    @Test func aBelievableRefusalDayIsKept() async throws {
        let launch = try firstLaunch()
        let longest = clock.now.addingTimeInterval(AISearchModel.longestStoredWait)
        try settings(launch.context).aiServerRefusalRaw = AISearchProblem.aiPlanRequired.rawValue + "|" + String(Int(longest.timeIntervalSince1970))
        try launch.context.save()
        let (ai, _) = open(launch)
        #expect(ai.serverRefusal == .aiPlanRequired)
        #expect(ai.serverRefusalUntil == longest)
        await trigger(ai, times: 3)
        #expect(stub.count == 0)
    }

    /// A 403 taken while the clock ran a year ahead, then the clock is put
    /// right in the same run: the refusal is not kept for a year; the next
    /// automatic attempt asks again.
    @Test func aRefusalTakenWithTheClockAYearAheadLapsesWhenTheClockIsPutRight() async throws {
        let launch = try firstLaunch()
        let (ai, _) = open(launch)
        let right = clock.now
        clock.advance(365 * 86_400)
        stub.answer(.init(code: 403), discoverErrorJSON("subscription_required"))
        await ai.searchNow()
        #expect(ai.serverRefusal == .subscriptionRequired)
        #expect(stub.count == 1)
        clock.now = right
        stub.answer(.ok, discoverJSONThreeItems)
        await trigger(ai, times: 3)
        #expect(stub.count == 2)
        #expect(ai.serverRefusal == nil)
        #expect(ai.isActive)
    }

    /// THE HARD RULE: the cap only removes a reason not to send. A lapsed
    /// phone whose far-future refusal day is dropped still sends nothing,
    /// automatic or Search now, in this run or after a relaunch: the fresh
    /// read before every search decides. `SplitSubscription` never calls
    /// back, so only the cap can drop the refusal here, and `access` says
    /// the AI tier while every fresh read says lapsed.
    @Test(arguments: ["inf", "1e300", "far"])
    func aLapsedPhoneSendsNothingAfterTheCapDropsAFarDay(day: String) async throws {
        let subscription = SplitSubscription(access: .ai, fresh: .lapsed)
        let launch = try firstLaunch(subscription: subscription)
        let stored = day == "far" ? String(Int(instant("2027-11-16T00:00:00Z").timeIntervalSince1970)) : day
        try settings(launch.context).aiServerRefusalRaw = AISearchProblem.subscriptionRequired.rawValue + "|" + stored
        try launch.context.save()
        let (ai, _) = open(launch)
        #expect(ai.serverRefusal == nil)
        stub.answer(.ok, discoverJSONThreeItems)
        await trigger(ai, times: 3)
        await ai.searchNow()
        #expect(subscription.reads == 4)
        #expect(stub.count == 0)
        let (relaunched, _) = open(launch)
        await trigger(relaunched, times: 2)
        await relaunched.searchNow()
        #expect(subscription.reads == 7)
        #expect(stub.count == 0)

        // Lapsed in `access` too: AI is not on and nothing AI-found shows.
        let lapsed = try firstLaunch(subscription: TestSubscription(.lapsed))
        try settings(lapsed.context).aiServerRefusalRaw = AISearchProblem.subscriptionRequired.rawValue + "|" + stored
        try lapsed.context.save()
        let (off, feed) = open(lapsed)
        #expect(off.serverRefusal == nil)
        #expect(!off.isActive)
        #expect(!feed.showsAI)
        await trigger(off, times: 2)
        await off.searchNow()
        #expect(stub.count == 0)
        #expect(!off.isActive)
        #expect(!feed.showsAI)
    }

    /// A request sent before UTC midnight and answered after it counts for
    /// the day it was sent (task 238 rework): the new day's search is not
    /// skipped. A 504, a 502 and a 500 count the same way (task 246).
    @Test(arguments: [nil, (504, "timeout"), (502, "provider_error"), (500, "internal_error")] as [(Int, String)?])
    func theDayIsTheDayTheRequestWasSent(failure: (Int, String)?) async throws {
        let launch = try firstLaunch()
        let (ai, _) = open(launch)
        if let failure { stub.answer(.init(code: failure.0), discoverErrorJSON(failure.1)) }
        clock.now = instant("2026-11-15T23:59:58Z")
        stub.hold(true)
        let search = Task { await ai.refreshIfDue() }
        var turns = 0
        while stub.waitingCount == 0, turns < 400 {
            try await Task.sleep(for: .milliseconds(5))
            turns += 1
        }
        #expect(stub.waitingCount == 1)
        clock.now = instant("2026-11-16T00:00:03Z")
        stub.hold(false)
        stub.release()
        await search.value
        #expect(ai.nextSearchAt == instant("2026-11-16T00:00:00Z"))
        stub.answer(.ok, discoverJSONThreeItems)
        await trigger(ai)
        #expect(stub.count == 2)
    }

    /// A renewal is not locked out by an old refusal: a read that says
    /// lapsed clears it (AI stays off by the hard rule), and the renewal
    /// that follows has AI on again. A first read after a relaunch that
    /// says the AI tier (from Unknown) clears nothing, since the 403 came
    /// while the phone already said so.
    @Test func aLapseClearsTheRefusalButAFirstReadOnTheAITierDoesNot() async throws {
        let store = ScriptedSubscriptionStore(FixedSubscriptionStore.reading(for: .ai))
        let subscription = SubscriptionModel(store: store)
        await subscription.refresh()
        let launch = try firstLaunch(subscription: subscription)
        let (first, _) = open(launch)
        stub.answer(.init(code: 403), discoverErrorJSON("subscription_required"))
        await first.searchNow()
        #expect(first.serverRefusal == .subscriptionRequired)

        // A relaunch: a new subscription model, Unknown, then its first read
        // says the AI tier. The refusal stays.
        let relaunched = SubscriptionModel(store: store)
        let (second, feed) = open(Launch(context: launch.context, tokens: launch.tokens, subscription: relaunched))
        await relaunched.refresh()
        #expect(relaunched.access.tier == .ai)
        #expect(second.serverRefusal == .subscriptionRequired)
        #expect(!second.isActive)
        await relaunched.refresh()
        #expect(second.serverRefusal == .subscriptionRequired)
        await trigger(second, times: 2)
        #expect(stub.count == 1)

        // Lapsed: the refusal goes, and AI stays off by the hard rule.
        store.reading = FixedSubscriptionStore.reading(for: .lapsed)
        await relaunched.refresh()
        #expect(second.serverRefusal == nil)
        #expect(try settings(launch.context).aiServerRefusalRaw == nil)
        #expect(!second.isActive)
        await trigger(second, times: 2)
        #expect(stub.count == 1)
        // Renewed.
        store.reading = FixedSubscriptionStore.reading(for: .ai)
        await relaunched.refresh()
        #expect(second.isActive)
        #expect(feed.showsAI)
        stub.answer(.ok, discoverJSONThreeItems)
        await trigger(second)
        #expect(stub.count == 2)
    }

    /// The lapse seen in one run, the renewal while the app was closed: the
    /// next launch's first read says the AI tier and AI is on.
    @Test func aRenewalAcrossARelaunchIsNotLockedOut() async throws {
        let store = ScriptedSubscriptionStore(FixedSubscriptionStore.reading(for: .ai))
        let subscription = SubscriptionModel(store: store)
        await subscription.refresh()
        let launch = try firstLaunch(subscription: subscription)
        let (first, _) = open(launch)
        stub.answer(.init(code: 403), discoverErrorJSON("subscription_required"))
        await first.searchNow()
        #expect(first.problem == .subscriptionRequired)
        store.reading = FixedSubscriptionStore.reading(for: .lapsed)
        await subscription.refresh()
        #expect(first.serverRefusal == nil)
        // The line goes with the refusal (task 238 rework).
        #expect(first.problem == nil)

        store.reading = FixedSubscriptionStore.reading(for: .ai)
        let relaunched = SubscriptionModel(store: store)
        let (second, feed) = open(Launch(context: launch.context, tokens: launch.tokens, subscription: relaunched))
        await relaunched.refresh()
        #expect(second.serverRefusal == nil)
        #expect(second.problem == nil)
        #expect(try settings(launch.context).aiLastProblemRaw == nil)
        #expect(second.isActive)
        #expect(feed.showsAI)
        stub.answer(.ok, discoverJSONThreeItems)
        await trigger(second)
        #expect(stub.count == 2)
    }

    /// The 2.99 tier clears an `ai_plan_required` refusal the same way, so
    /// the upgrade that follows has AI on; Unknown (a failed read) does not
    /// count.
    @Test func theBaseTierClearsTheRefusalButAFailedReadDoesNot() async throws {
        let store = ScriptedSubscriptionStore(FixedSubscriptionStore.reading(for: .ai))
        let subscription = SubscriptionModel(store: store)
        await subscription.refresh()
        let launch = try firstLaunch(subscription: subscription)
        let (ai, _) = open(launch)
        stub.answer(.init(code: 403), discoverErrorJSON("ai_plan_required"))
        await ai.searchNow()
        store.reading = .failed
        await subscription.refresh()
        store.reading = FixedSubscriptionStore.reading(for: .ai)
        await subscription.refresh()
        #expect(ai.serverRefusal == .aiPlanRequired)
        store.reading = FixedSubscriptionStore.reading(for: .base)
        await subscription.refresh()
        #expect(ai.serverRefusal == nil)
        #expect(!ai.isActive)
        store.reading = FixedSubscriptionStore.reading(for: .ai)
        await subscription.refresh()
        #expect(ai.isActive)
    }

    // MARK: "Try later"

    /// The waits: 15 minutes, doubling, at most 6 hours.
    @Test func theWaitGrowsToSixHours() {
        let minutes = (1...8).map { AISearchModel.retryWait(afterFailures: $0) / 60 }
        #expect(minutes == [15, 30, 60, 120, 240, 360, 360, 360])
        #expect(AISearchModel.retryWait(afterFailures: 0) == 15 * 60)
        #expect(AISearchModel.retryWait(afterFailures: 1_000) == 6 * 3600)
    }

    /// 503 and no network: never a lapse, and five automatic triggers
    /// inside the wait send nothing (the reviewer saw five). The wait grows
    /// with each failure in a row and a success ends it. (500 and 502 left
    /// this list in task 246: they hold until the next UTC day, below.)
    @Test(arguments: [
        (HTTPResponse.Status(code: 503), "entitlement_unavailable"),
        (.init(code: 503), "search_unavailable"),
        (.init(code: 599), "network"),
    ])
    func tryLaterFailuresWaitAndTheWaitGrows(status: HTTPResponse.Status, code: String) async throws {
        let launch = try firstLaunch()
        let (ai, feed) = open(launch)
        func fail() {
            if code == "network" { stub.fail(with: URLError(.notConnectedToInternet)) } else { stub.answer(status, discoverErrorJSON(code)) }
        }
        fail()
        await trigger(ai)
        #expect(stub.count == 1)
        #expect(ai.serverRefusal == nil)
        #expect(ai.isActive)
        #expect(feed.showsAI)
        #expect(ai.problem?.message.contains("subscription") == false)
        #expect(ai.retryAt == clock.now.addingTimeInterval(15 * 60))
        await trigger(ai, times: 5)
        clock.advance(14 * 60)
        await trigger(ai, times: 5)
        #expect(stub.count == 1)

        clock.advance(60)
        await trigger(ai)
        #expect(stub.count == 2)
        #expect(ai.retryAt == clock.now.addingTimeInterval(30 * 60))
        clock.advance(29 * 60)
        await trigger(ai, times: 5)
        #expect(stub.count == 2)
        clock.advance(60)
        await trigger(ai)
        #expect(stub.count == 3)
        #expect(ai.retryAt == clock.now.addingTimeInterval(60 * 60))

        // Search now does not wait; a success ends the wait and resets it.
        stub.answer(.ok, discoverJSONThreeItems)
        await ai.searchNow()
        #expect(stub.count == 4)
        #expect(ai.retryAt == nil)
        #expect(ai.failuresInARow == 0)
        #expect(ai.problem == nil)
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

    // MARK: A search that used the day, and a kept result (task 246)

    /// Since task 243 a 502, a 504 and a 500 after the reservation leave the
    /// day used on the server. The phone sends no automatic search again
    /// that UTC day, not after a wait and not after a relaunch (it used to
    /// retry a 502 or 500 after 15 minutes, and at once after a relaunch).
    /// Search now still asks; the server's 429 that follows is shown and
    /// does not start a wait for a kept result. The next UTC day, one goes.
    @Test(arguments: [
        (HTTPResponse.Status(code: 502), "provider_error", AISearchProblem.providerError),
        (.init(code: 504), "timeout", .timeout),
        (.init(code: 500), "internal_error", .internalError),
    ])
    func aSearchThatUsedTheDayIsNotRetriedThatDay(status: HTTPResponse.Status, code: String, problem: AISearchProblem) async throws {
        clock.now = instant("2026-11-15T09:00:00Z")
        let midnight = instant("2026-11-16T00:00:00Z")
        let launch = try firstLaunch()
        let (ai, feed) = open(launch)
        stub.answer(status, discoverErrorJSON(code))
        await trigger(ai)
        #expect(stub.count == 1)
        #expect(ai.problem == problem)
        #expect(ai.problem?.message.contains("today's search") == true)
        #expect(ai.nextSearchAt == midnight)
        #expect(ai.retryAt == nil)
        #expect(ai.serverRefusal == nil)
        #expect(ai.isActive)
        #expect(feed.showsAI)
        #expect(try settings(launch.context).aiNextSearchAt == midnight)
        // Every wait the old "try later" rule used, and more, then relaunches.
        for minutes in [15, 30, 60, 120, 240, 360] {
            clock.advance(TimeInterval(minutes * 60))
            await trigger(ai, times: 2)
        }
        #expect(stub.count == 1)
        let (again, _) = open(launch)
        #expect(again.nextSearchAt == midnight)
        await trigger(again, times: 3)
        #expect(stub.count == 1)

        // Search now asks; the server says the day is used. No wait for a
        // kept result starts: the phone knows how the day's search went.
        #expect(again.canSearchNow)
        stub.answer(.init(code: 429), discoverErrorJSON("daily_limit_reached"), retryAfter: String(Int(midnight.timeIntervalSince(clock.now))))
        await again.searchNow()
        #expect(stub.count == 2)
        #expect(again.problem == .dailyLimitReached)
        #expect(again.nextSearchAt == midnight)
        #expect(again.nextSearchLine == "The next search can run after " + midnight.formatted(date: .omitted, time: .shortened) + ".")
        clock.advance(60 * 60)
        let (later, _) = open(launch)
        await trigger(later, times: 3)
        #expect(stub.count == 2)

        // The next UTC day: one new search.
        clock.now = midnight
        stub.answer(.ok, discoverJSONThreeItems)
        let (tomorrow, _) = open(launch)
        await trigger(tomorrow, times: 3)
        #expect(stub.count == 3)
        #expect(tomorrow.problem == nil)
    }

    /// A search whose answer was lost (the network dropped) may still finish
    /// on the server, which then answers it as kept. A 429 that comes while
    /// it runs does not end the day on the phone: after 15 minutes the next
    /// open (here a relaunch) asks again and gets the kept result, which is
    /// shown. A relaunch inside the 15 minutes sends nothing.
    @Test func aDailyLimitWhileTheDaysSearchMayStillFinishAsksAgainForTheKeptResult() async throws {
        clock.now = instant("2026-11-15T09:00:00Z")
        let midnight = instant("2026-11-16T00:00:00Z")
        let launch = try firstLaunch()
        let (ai, _) = open(launch)
        stub.fail(with: URLError(.networkConnectionLost))
        await trigger(ai)
        #expect(ai.problem == .unavailable)
        clock.advance(15 * 60)
        stub.answer(.init(code: 429), discoverErrorJSON("daily_limit_reached"), retryAfter: String(Int(midnight.timeIntervalSince(clock.now))))
        await trigger(ai)
        #expect(stub.count == 2)
        #expect(ai.problem == .dailyLimitReached)
        #expect(ai.nextSearchAt == clock.now.addingTimeInterval(15 * 60))
        #expect(ai.nextSearchLine == "The next search can run after " + midnight.formatted(date: .omitted, time: .shortened) + ".")

        clock.advance(10 * 60)
        let (soon, _) = open(launch)
        await trigger(soon, times: 3)
        #expect(stub.count == 2)

        clock.advance(5 * 60)
        stub.answer(.ok, discoverJSONKept)
        let (next, feed) = open(launch)
        await trigger(next)
        #expect(stub.count == 3)
        #expect(next.problem == nil)
        #expect(next.lastSearch?.kept == true)
        #expect(next.resultLine == "Today's AI search was already done. It found 3 articles.")
        #expect(feed.entries.contains { $0.isAI })
        #expect(next.nextSearchAt == midnight)
        let (after, _) = open(launch)
        await trigger(after, times: 3)
        #expect(stub.count == 3)
    }

    /// The wait for a kept result is bounded: one more automatic request
    /// per UTC day. A Search now inside the 15 minutes does not end it (the
    /// day's search may still be running then); a 429 to the request after
    /// the 15 minutes does, across relaunches, until the next UTC day.
    @Test func theWaitForAKeptResultAsksOnce() async throws {
        clock.now = instant("2026-11-15T09:00:00Z")
        let midnight = instant("2026-11-16T00:00:00Z")
        let launch = try firstLaunch()
        let (ai, _) = open(launch)
        func daily() {
            stub.answer(.init(code: 429), discoverErrorJSON("daily_limit_reached"), retryAfter: String(Int(midnight.timeIntervalSince(clock.now))))
        }
        daily()
        await trigger(ai)
        #expect(ai.nextSearchAt == instant("2026-11-15T09:15:00Z"))
        clock.advance(60)
        daily()
        await ai.searchNow()
        #expect(stub.count == 2)
        #expect(ai.nextSearchAt == instant("2026-11-15T09:16:00Z"))
        clock.advance(15 * 60)
        daily()
        await trigger(ai)
        #expect(stub.count == 3)
        #expect(ai.nextSearchAt == midnight)
        for hours in [1, 3, 6, 12] {
            clock.now = instant("2026-11-15T09:16:00Z").addingTimeInterval(TimeInterval(hours * 3600))
            let (relaunched, _) = open(launch)
            await trigger(relaunched, times: 2)
        }
        #expect(stub.count == 3)
        clock.now = midnight
        stub.answer(.ok, discoverJSONThreeItems)
        let (tomorrow, _) = open(launch)
        await trigger(tomorrow)
        #expect(stub.count == 4)
    }

    /// The pure rule behind it.
    @Test func whenAKeptResultMayCome() {
        let sent = instant("2026-11-15T09:00:00Z")
        // Nothing known about the day: no wait, or yesterday's (midnight).
        #expect(AISearchModel.keptMayCome(sentAt: sent, nextSearchAt: nil, problem: nil))
        #expect(AISearchModel.keptMayCome(sentAt: sent, nextSearchAt: instant("2026-11-15T00:00:00Z"), problem: .dailyLimitReached))
        #expect(AISearchModel.keptMayCome(sentAt: sent, nextSearchAt: instant("2026-11-15T00:00:01Z"), problem: .dailyLimitReached))
        // A network limit's wait today says nothing about the day's search.
        #expect(AISearchModel.keptMayCome(sentAt: sent, nextSearchAt: instant("2026-11-15T08:59:00Z"), problem: .limitedByServer))
        // The day is held: a result, or a 502, 504 or 500.
        for problem in [nil, AISearchProblem.providerError, .timeout, .internalError, .dailyLimitReached] {
            #expect(!AISearchModel.keptMayCome(sentAt: sent, nextSearchAt: instant("2026-11-16T00:00:00Z"), problem: problem))
        }
        // Still inside the short wait: may come; after it: not.
        #expect(AISearchModel.keptMayCome(sentAt: sent, nextSearchAt: instant("2026-11-15T09:10:00Z").addingTimeInterval(60), problem: .dailyLimitReached))
        #expect(!AISearchModel.keptMayCome(sentAt: sent, nextSearchAt: instant("2026-11-15T08:45:00Z"), problem: .dailyLimitReached))
    }

    /// THE HARD RULE holds while a kept result is awaited: once the fresh
    /// read says lapsed, the request for it is not sent, and AI is off.
    @Test func waitingForAKeptResultNeverSendsOnALapse() async throws {
        clock.now = instant("2026-11-15T09:00:00Z")
        let subscription = SplitSubscription(access: .ai, fresh: .ai)
        let launch = try firstLaunch(subscription: subscription)
        let (ai, _) = open(launch)
        stub.answer(.init(code: 429), discoverErrorJSON("daily_limit_reached"), retryAfter: "54000")
        await trigger(ai)
        #expect(stub.count == 1)
        subscription.fresh = SubscriptionAccess(standing: .lapsed, isSignedIn: false)
        clock.advance(15 * 60)
        stub.answer(.ok, discoverJSONKept)
        await trigger(ai, times: 3)
        await ai.searchNow()
        #expect(subscription.reads == 5)
        #expect(stub.count == 1)
        let (relaunched, _) = open(launch)
        await trigger(relaunched)
        #expect(stub.count == 1)
    }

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
    /// automatic trigger sends nothing and does not even read the
    /// subscription; once the scene is active it sends.
    @Test func aBackgroundLaunchTriggersNothing() async throws {
        let subscription = TestSubscription(.ai)
        let launch = try firstLaunch(subscription: subscription)
        let (ai, _) = open(launch, active: false)
        #expect(!ai.isAppActive)
        await trigger(ai, times: 3)
        #expect(stub.count == 0)
        #expect(subscription.reads == 0)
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
            context: try inMemoryContext(), sessionStore: InMemorySessionTokenStore(.sample),
            feed: FeedModel(context: try inMemoryContext()), subscription: TestSubscription(.ai)
        )
        #expect(!fresh.isAppActive)
    }

    /// The scene leaves the foreground while the search reads the
    /// subscription: the automatic search is not sent.
    @Test func leavingTheForegroundDuringTheReadSendsNothing() async throws {
        let subscription = SplitSubscription(access: .ai, fresh: .ai)
        let launch = try firstLaunch(subscription: subscription)
        let (ai, _) = open(launch)
        subscription.duringRead = { [weak ai] in ai?.setAppActive(false) }
        await trigger(ai)
        #expect(subscription.reads == 1)
        #expect(stub.count == 0)
    }

    // MARK: Item 3

    /// The guard in `SeasignAPI.discover` on its own (task 238 item 3).
    /// `SessionBearer` also refuses a request with no token, so a plain
    /// "no token, nothing sent" test passes without the guard. Here the
    /// server is plain http and `keyNeedsHTTPS` is on: the guard is the
    /// only check that answers `signedOut` (without it, the https check
    /// answers `unavailable` first), so removing it fails this test.
    @Test func theDiscoverGuardAloneAnswersSignedOut() async throws {
        let http = URL(string: "http://example.test")!
        let signedOut = SeasignAPI(serverURL: http, transport: stub, keyNeedsHTTPS: true, session: InMemorySessionTokenStore())
        await #expect(throws: SeasignAPI.DiscoverFailure.signedOut) {
            _ = try await signedOut.discover(interests: ["tide pools"], timezone: "UTC")
        }
        // The control: with a token the same server is refused by the https
        // check, as `unavailable`.
        let signedIn = SeasignAPI(serverURL: http, transport: stub, keyNeedsHTTPS: true, session: InMemorySessionTokenStore(.sample))
        await #expect(throws: SeasignAPI.DiscoverFailure.unavailable) {
            _ = try await signedIn.discover(interests: ["tide pools"], timezone: "UTC")
        }
        #expect(stub.count == 0)
    }

    /// The search goes by `refresh()`'s answer, not by `access`: `access`
    /// saying the AI tier while the fresh read says lapsed sends nothing,
    /// by either path...
    @Test func aFreshReadSayingLapsedStopsTheSendWhateverAccessSays() async throws {
        let subscription = SplitSubscription(access: .ai, fresh: .lapsed)
        let launch = try firstLaunch(subscription: subscription)
        let (ai, _) = open(launch)
        #expect(ai.isActive)
        await trigger(ai)
        await ai.searchNow()
        #expect(subscription.reads == 2)
        #expect(stub.count == 0)
    }

    /// ...and `access` saying lapsed while the fresh read says the AI tier
    /// sends (the read made just now is the one that decides).
    @Test func aFreshReadSayingTheAITierSendsWhateverAccessSays() async throws {
        let subscription = SplitSubscription(access: .lapsed, fresh: .ai)
        let launch = try firstLaunch(subscription: subscription)
        let (ai, _) = open(launch)
        #expect(!ai.isActive)
        await ai.searchNow()
        #expect(subscription.reads == 1)
        #expect(stub.count == 1)
    }

    // MARK: Item 4

    /// The confirmation shows only when AI search could turn on straight
    /// after it: never with no interest, never while the toggle is locked,
    /// never once given.
    @Test func theConfirmationNeedsAnInterest() throws {
        let context = try inMemoryContext()
        let feed = FeedModel(context: context)
        let ai = AISearchModel(context: context, sessionStore: InMemorySessionTokenStore(.sample), feed: feed, subscription: TestSubscription(.ai))
        #expect(ai.needsConfirmation)
        #expect(ai.precondition == .needsInterests)
        #expect(!ai.asksConfirmationToTurnOn)
        ai.setInterests(" , ")
        #expect(!ai.asksConfirmationToTurnOn)
        ai.setInterests("tide pools")
        #expect(ai.asksConfirmationToTurnOn)
        ai.setInterests("")
        #expect(!ai.asksConfirmationToTurnOn)
        ai.setInterests("tide pools")
        #expect(ai.confirmSharing())
        #expect(!ai.asksConfirmationToTurnOn)

        for standing in [SubscriptionStanding.free, .base, .lapsed, .unknown] {
            let locked = AISearchModel(
                context: try inMemoryContext(), sessionStore: InMemorySessionTokenStore(.sample),
                feed: FeedModel(context: try inMemoryContext()), subscription: TestSubscription(standing)
            )
            locked.setInterests("tide pools")
            #expect(!locked.asksConfirmationToTurnOn, "\(standing)")
        }
        let signedOut = AISearchModel(
            context: try inMemoryContext(), sessionStore: InMemorySessionTokenStore(nil),
            feed: FeedModel(context: try inMemoryContext()), subscription: TestSubscription(.ai)
        )
        signedOut.setInterests("tide pools")
        #expect(!signedOut.asksConfirmationToTurnOn)
    }

    // MARK: Item 5

    /// A 401 whose token the Keychain will not delete: it counts as signed
    /// out, so nothing more is sent by any trigger, even days later or after
    /// the Keychain is read again. Once the Keychain reads empty (a sign-out
    /// that worked), a new sign-in's token sends again.
    @Test func a401WhoseTokenWillNotDeleteSendsNothingMore() async throws {
        let tokens = UndeletableSessionStore(.sample)
        let launch = try firstLaunch(tokens: tokens)
        let (ai, _) = open(launch)
        let ended = EndedCounter()
        ai.sessionEnded = { ended.value += 1 }
        stub.answer(.init(code: 401), discoverErrorJSON("unauthorized"))
        await ai.searchNow()
        #expect(stub.count == 1)
        #expect(ended.value == 1)
        #expect(tokens.deletes == 1)
        #expect(try tokens.read() != nil)
        #expect(ai.sessionStatus == .absent)
        #expect(!ai.isActive)
        #expect(!ai.canSearchNow)
        for _ in 0..<3 {
            ai.refreshSessionStatus()
            clock.advance(86_400)
            await trigger(ai, times: 3)
            await ai.searchNow()
        }
        #expect(stub.count == 1)
        #expect(ai.sessionStatus == .absent)

        tokens.deleteFails = false
        try tokens.delete()
        ai.refreshSessionStatus()
        #expect(!ai.sessionRefused)
        try tokens.save(.sample)
        ai.refreshSessionStatus()
        #expect(ai.sessionStatus == .present)
        stub.answer(.ok, discoverJSONThreeItems)
        await ai.searchNow()
        #expect(stub.count == 2)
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
