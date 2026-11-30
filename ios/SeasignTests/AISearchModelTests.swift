import Foundation
import HTTPTypes
import Security
import SwiftData
import Testing

@testable import Seasign

/// Writes that can be made to fail, standing in for a full disk.
@MainActor
private final class FailingWrites {
    struct Failure: Error {}
    var fail = false

    func commit(_ context: ModelContext) throws {
        if fail { throw Failure() }
        try context.save()
    }
}

/// A clock and time zone the tests can move.
private final class AIClock: @unchecked Sendable {
    private let lock = NSLock()
    /// 18:05 on Sunday 15 November 2026 in New York (23:05 UTC).
    private var value = instant("2026-11-15T23:05:00Z")
    private var zoneValue = TimeZone(identifier: "America/New_York")!
    var now: Date {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
    var zone: TimeZone {
        get { lock.withLock { zoneValue } }
        set { lock.withLock { zoneValue = newValue } }
    }
    func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
}

/// AI search on Seasign's own key (task 230): the toggle, the one-time
/// confirmation, the session, the server's answers (new, kept, the daily
/// limit, 401, 403, 429, 502, 503, 504) and blending. The hard rule's four
/// conditions each have their own tests in `AISendRuleTests`.
@Suite @MainActor struct AISearchModelTests {
    private let clock = AIClock()
    private let stub = DiscoverStub()
    private let feedStub = FeedStub()

    private struct Setup {
        var context: ModelContext
        var feed: FeedModel
        var ai: AISearchModel
        var session: InMemorySessionTokenStore
    }

    /// A model subscribed on the AI tier and signed in, with interests,
    /// confirmed and on unless told otherwise.
    private func setup(
        context: ModelContext? = nil,
        session: SessionToken? = .sample,
        interests: String = "tide pools, new telescopes",
        confirmed: Bool = true,
        on: Bool = true,
        writes: FailingWrites? = nil
    ) throws -> Setup {
        let context = try context ?? inMemoryContext()
        let clock = clock
        let feed = FeedModel(api: stubbedFeedAPI(feedStub), context: context, now: { clock.now })
        let tokens = InMemorySessionTokenStore(session)
        let ai = AISearchModel(
            api: stubbedDiscoverAPI(stub, session: tokens),
            context: context,
            sessionStore: tokens,
            feed: feed,
            subscription: TestSubscription(.ai),
            now: { clock.now },
            zone: { clock.zone },
            commit: { context in
                if let writes { try writes.commit(context) } else { try context.save() }
            }
        )
        // Today's scene is active, as in the app in the foreground.
        ai.setAppActive(true)
        ai.setInterests(interests)
        if confirmed { ai.confirmSharing() }
        if !on { ai.setMode(.myList) }
        return Setup(context: context, feed: feed, ai: ai, session: tokens)
    }

    private func settingsRow(_ context: ModelContext) throws -> Settings {
        try #require(try context.fetch(FetchDescriptor<Settings>()).first)
    }

    // MARK: My list

    /// With the toggle on Use My List no `/v1/discover` call is made, by any path.
    @Test func useMyListNeverCallsDiscover() async throws {
        let s = try setup(on: false)
        #expect(s.ai.mode == .myList)
        await s.ai.refreshIfDue()
        await s.ai.searchNow()
        clock.advance(2 * 86_400)
        await s.ai.refreshIfDue()
        await s.ai.searchNow()
        #expect(!s.ai.canSearchNow)
        #expect(stub.count == 0)

        // Switched on, then back off: nothing more is sent after that.
        #expect(s.ai.setMode(.aiSearch))
        await s.ai.searchNow()
        #expect(stub.count == 1)
        s.ai.setMode(.myList)
        clock.advance(2 * 86_400)
        await s.ai.refreshIfDue()
        await s.ai.searchNow()
        #expect(stub.count == 1)
    }

    @Test func theToggleNeedsAnInterest() throws {
        let s = try setup(interests: " , ", on: false)
        #expect(!s.ai.setMode(.aiSearch))
        #expect(s.ai.precondition == .needsInterests)
        #expect(!s.ai.precondition.locksToggle)
        #expect(s.ai.precondition.message == "Add at least one interest below to let AI search.")
        s.ai.setInterests("tide pools")
        #expect(s.ai.setMode(.aiSearch))
        #expect(s.ai.isActive)
    }

    @Test func settingsPersistInTheUserStore() throws {
        let context = try inMemoryContext()
        let first = try setup(context: context)
        let row = try settingsRow(context)
        #expect(row.aiModeRaw == "ai_search")
        #expect(row.aiInterestsText == "tide pools, new telescopes")
        #expect(row.aiSharingConfirmed == true)

        // Relaunch with the same store and Keychain: no question again.
        let clock = clock
        let again = AISearchModel(
            api: stubbedDiscoverAPI(stub, session: first.session), context: context, sessionStore: first.session,
            feed: first.feed, subscription: TestSubscription(.ai), now: { clock.now }, zone: { clock.zone }
        )
        again.setAppActive(true)
        #expect(again.mode == .aiSearch)
        #expect(again.confirmed)
        #expect(!again.needsConfirmation)
        #expect(again.sessionStatus == .present)
        #expect(again.isActive)
    }

    // MARK: The one-time confirmation

    /// The first turn-on needs the confirmation: until it is given the pill
    /// cannot move and nothing is stored; once given it is stored, AI search
    /// turns on, and it is never asked again.
    @Test func theFirstTurnOnNeedsTheConfirmation() async throws {
        let s = try setup(confirmed: false)
        #expect(s.ai.needsConfirmation)
        #expect(!s.ai.precondition.locksToggle)
        #expect(!s.ai.setMode(.aiSearch))
        #expect(s.ai.mode == .myList)
        #expect(s.ai.shownMode == .myList)
        #expect(try settingsRow(s.context).aiSharingConfirmed == nil)
        #expect(try settingsRow(s.context).aiModeRaw != "ai_search")
        await s.ai.searchNow()
        #expect(stub.count == 0)

        #expect(s.ai.confirmSharing())
        #expect(s.ai.confirmed)
        #expect(!s.ai.needsConfirmation)
        #expect(s.ai.mode == .aiSearch)
        #expect(s.ai.shownMode == .aiSearch)
        #expect(try settingsRow(s.context).aiSharingConfirmed == true)
        #expect(try settingsRow(s.context).aiModeRaw == "ai_search")
        // Off and on again: no second question.
        #expect(s.ai.setMode(.myList))
        #expect(s.ai.setMode(.aiSearch))
        await s.ai.searchNow()
        #expect(stub.count == 1)
    }

    /// Declining (the dialog's cancel calls nothing) leaves Use My List and
    /// stores nothing; the question comes again next time.
    @Test func decliningLeavesUseMyListAndStoresNothing() async throws {
        let s = try setup(confirmed: false)
        #expect(s.ai.needsConfirmation)
        #expect(s.ai.shownMode == .myList)
        #expect(try settingsRow(s.context).aiSharingConfirmed == nil)
        await s.ai.refreshIfDue()
        await s.ai.searchNow()
        #expect(stub.count == 0)
        #expect(s.ai.needsConfirmation)
    }

    /// A confirmation that cannot be written is not given: AI search stays off.
    @Test func aConfirmationThatCannotBeWrittenLeavesAIOff() async throws {
        let writes = FailingWrites()
        let s = try setup(confirmed: false, writes: writes)
        writes.fail = true
        #expect(!s.ai.confirmSharing())
        #expect(!s.ai.confirmed)
        #expect(s.ai.mode == .myList)
        writes.fail = false
        await s.ai.searchNow()
        #expect(stub.count == 0)
    }

    /// An install upgraded from a build with the person's own key may have
    /// Let AI Search stored and no confirmation: nothing is sent and the pill
    /// shows Use My List until they confirm.
    @Test func anUpgradedInstallWithAISearchStoredButNotConfirmedSendsNothing() async throws {
        let context = try inMemoryContext()
        let row = SkyStore(context: context).settings()
        row.aiModeRaw = AIMode.aiSearch.rawValue
        row.aiInterestsText = "tide pools"
        row.aiProviderRaw = "openai"
        row.aiDailyCap = 5
        row.aiLastProblemRaw = "invalid_key"
        try context.save()
        let s = try setup(context: context, interests: "tide pools", confirmed: false, on: true)
        #expect(s.ai.mode == .aiSearch)
        #expect(s.ai.shownMode == .myList)
        #expect(!s.ai.isActive)
        #expect(!s.feed.showsAI)
        // A problem stored by the old build reads as none.
        #expect(s.ai.problem == nil)
        await s.ai.refreshIfDue()
        await s.ai.searchNow()
        #expect(stub.count == 0)
        #expect(s.ai.confirmSharing())
        await s.ai.searchNow()
        #expect(stub.count == 1)
    }

    // MARK: The server's answers

    /// A new search: its items are shown and automatic searches wait for the
    /// next UTC day (the server would only answer the same result again).
    @Test func aNewSearchHoldsAutomaticSearchesUntilTheNextUTCDay() async throws {
        let s = try setup()
        await s.ai.refreshIfDue()
        #expect(stub.count == 1)
        #expect(s.ai.lastSearch == .init(at: clock.now, found: 3, kept: false))
        #expect(s.ai.resultLine == "The last search found 3 articles.")
        #expect(s.ai.nextSearchAt == instant("2026-11-16T00:00:00Z"))
        clock.advance(50 * 60)
        await s.ai.refreshIfDue()
        #expect(stub.count == 1)
        // Search now does not wait: the server decides.
        await s.ai.searchNow()
        #expect(stub.count == 2)
        clock.advance(11 * 60)
        await s.ai.refreshIfDue()
        #expect(stub.count == 3)
    }

    /// The kept answer: the day's search answered again. Its results are
    /// shown and Settings says so.
    @Test func aKeptAnswerShowsTheKeptResults() async throws {
        let s = try setup()
        stub.answer(.ok, discoverJSONKept)
        await s.ai.searchNow()
        #expect(s.ai.problem == nil)
        #expect(s.ai.lastSearch?.kept == true)
        #expect(s.ai.resultLine == "Today's AI search was already done. It found 3 articles.")
        #expect(s.feed.entries.filter(\.isAI).count == 2)
        #expect(s.feed.headlines(now: clock.now, timeZone: clock.zone).filter(\.isAI).count == 2)
        #expect(s.ai.nextSearchAt == instant("2026-11-16T00:00:00Z"))
    }

    /// 429 `daily_limit_reached`: the problem, and when the next search can
    /// run, from `Retry-After` (here 55 minutes, to the next UTC midnight).
    /// Nothing AI-found is hidden. With nothing known about the day's
    /// search, a kept result may still come (task 246): one more automatic
    /// request after 15 minutes asks for it; a second 429 then holds
    /// automatic searches until the server's wait, and the line stays.
    @Test func theDailyLimitShowsWhenTheNextSearchCanRun() async throws {
        let s = try setup()
        stub.answer(.init(code: 429), discoverErrorJSON("daily_limit_reached"), retryAfter: "3300")
        await s.ai.searchNow()
        #expect(s.ai.problem == .dailyLimitReached)
        #expect(s.ai.problem?.message == "Today's AI search has been used.")
        let next = clock.now.addingTimeInterval(3300)
        #expect(next == instant("2026-11-16T00:00:00Z"))
        let line = "The next search can run after " + next.formatted(date: .omitted, time: .shortened) + "."
        #expect(s.ai.nextSearchLine == line)
        #expect(s.ai.isActive)
        #expect(s.ai.nextSearchAt == clock.now.addingTimeInterval(15 * 60))
        clock.advance(14 * 60)
        await s.ai.refreshIfDue()
        #expect(stub.count == 1)
        #expect(s.ai.nextSearchLine == line)
        clock.advance(60)
        stub.answer(.init(code: 429), discoverErrorJSON("daily_limit_reached"), retryAfter: "2400")
        await s.ai.refreshIfDue()
        #expect(stub.count == 2)
        #expect(s.ai.nextSearchAt == next)
        #expect(s.ai.nextSearchLine == line)
        stub.answer(.ok, discoverJSONThreeItems)
        clock.advance(2000)
        await s.ai.refreshIfDue()
        #expect(stub.count == 2)
        clock.advance(400)
        await s.ai.refreshIfDue()
        #expect(stub.count == 3)
        #expect(s.ai.problem == nil)
        #expect(s.ai.nextSearchLine == nil)
    }

    /// A daily-limit delay is not cut to an hour like the network limit's
    /// (the second 429, once the short wait for a kept result is over).
    @Test func aLongDailyDelayIsKept() async throws {
        let s = try setup()
        stub.answer(.init(code: 429), discoverErrorJSON("daily_limit_reached"), retryAfter: "80000")
        await s.ai.searchNow()
        #expect(s.ai.nextSearchAt == clock.now.addingTimeInterval(15 * 60))
        clock.advance(15 * 60)
        await s.ai.refreshIfDue()
        #expect(stub.count == 2)
        #expect(s.ai.nextSearchAt == clock.now.addingTimeInterval(80_000))
    }

    /// Seasign's per-network limit (429 `rate_limited`): its own message, and
    /// automatic searches wait out its delay; Search now does not.
    @Test func ourRateLimitHoldsAutomaticSearchesOnly() async throws {
        let s = try setup()
        stub.answer(.init(code: 429), discoverErrorJSON("rate_limited"), retryAfter: "120")
        await s.ai.searchNow()
        #expect(s.ai.problem == .limitedByServer)
        #expect(s.ai.problem?.message == "Too many searches from this network. Try again in a minute.")
        #expect(s.ai.nextSearchAt == clock.now.addingTimeInterval(120))
        #expect(try settingsRow(s.context).aiLastProblemRaw == "server_rate_limited")
        #expect(s.ai.canSearchNow)
        stub.answer(.ok, discoverJSONThreeItems)
        clock.advance(90)
        await s.ai.refreshIfDue()
        #expect(stub.count == 1)
        await s.ai.searchNow()
        #expect(stub.count == 2)
    }

    /// The network limit's delay is kept within 1 to 3600 seconds.
    @Test func anOutlandishNetworkDelayIsClamped() async throws {
        let s = try setup()
        stub.answer(.init(code: 429), discoverErrorJSON("rate_limited"), retryAfter: "999999")
        await s.ai.searchNow()
        #expect(s.ai.nextSearchAt == clock.now.addingTimeInterval(3600))
    }

    /// 401: treated as signed out. The token is deleted, nothing more is
    /// sent by either path, the toggle shows Use My List and says sign-in is
    /// needed; the stored choice is kept for the next sign-in.
    @Test func a401SignsOut() async throws {
        let s = try setup()
        stub.answer(.init(code: 401), discoverErrorJSON("unauthorized"))
        await s.ai.searchNow()
        #expect(stub.count == 1)
        #expect(s.ai.problem == .sessionEnded)
        #expect(s.session.stored == nil)
        #expect(s.ai.sessionStatus == .absent)
        #expect(s.ai.precondition == .signInNeeded)
        #expect(s.ai.precondition.message == "AI search needs you to sign in.")
        #expect(s.ai.shownMode == .myList)
        #expect(!s.ai.isActive)
        #expect(!s.ai.canSearchNow)
        #expect(!s.ai.setMode(.aiSearch))
        #expect(s.ai.mode == .aiSearch)
        stub.answer(.ok, discoverJSONThreeItems)
        clock.advance(2 * 86_400)
        await s.ai.refreshIfDue()
        await s.ai.searchNow()
        #expect(stub.count == 1)

        // Signed in again (task 14 saves a token): back on by itself.
        try s.session.save(.sample)
        s.ai.refreshSessionStatus()
        #expect(s.ai.isActive)
        await s.ai.searchNow()
        #expect(stub.count == 2)
    }

    /// 403: the server refused AI for this account (a lapse or the plan
    /// without AI, as it sees it). AI is off on this phone: AI-found items
    /// are hidden and automatic searches stop; Search now can try again, and
    /// a search that succeeds turns AI back on.
    @Test(arguments: [("subscription_required", AISearchProblem.subscriptionRequired), ("ai_plan_required", .aiPlanRequired)])
    func a403TurnsAIOff(code: String, problem: AISearchProblem) async throws {
        let s = try setup()
        await s.ai.searchNow()
        #expect(s.feed.showsAI)
        stub.answer(.init(code: 403), discoverErrorJSON(code))
        await s.ai.searchNow()
        #expect(s.ai.problem == problem)
        #expect(s.ai.serverRefusal == problem)
        #expect(!s.ai.isActive)
        #expect(!s.feed.showsAI)
        #expect(!s.feed.entries.contains { $0.isAI })
        // The same UTC day (since the task 238 rework the refusal lapses at
        // the next one: `AISearchWaitTests`).
        clock.advance(30 * 60)
        await s.ai.refreshIfDue()
        #expect(stub.count == 2)
        // The person's choice is kept.
        #expect(s.ai.mode == .aiSearch)
        stub.answer(.ok, discoverJSONThreeItems)
        await s.ai.searchNow()
        #expect(stub.count == 3)
        #expect(s.ai.serverRefusal == nil)
        #expect(s.ai.isActive)
        #expect(s.feed.showsAI)
    }

    /// 503 (any of its codes), 502, 500 and 400 are never a lapse. AI stays
    /// on and AI-found items stay. Since task 238 the next automatic search
    /// does not go at once: it waits after a 503 (`AISearchWaitTests`), and
    /// after a 400 it waits for the interests to change. Since task 246 a
    /// 502 or 500 used the day (task 243): no automatic search until the
    /// next UTC day after the send.
    @Test(arguments: [
        (HTTPResponse.Status(code: 503), "entitlement_unavailable", AISearchProblem.serviceUnavailable),
        (.init(code: 503), "auth_unavailable", .serviceUnavailable),
        (.init(code: 503), "search_unavailable", .serviceUnavailable),
        (.init(code: 502), "provider_error", .providerError),
        (.init(code: 500), "internal_error", .internalError),
        (.init(code: 400), "invalid_request", .invalidRequest),
    ])
    func tryLaterAnswersAreNeverALapse(status: HTTPResponse.Status, code: String, problem: AISearchProblem) async throws {
        let s = try setup()
        await s.ai.searchNow()
        stub.answer(status, discoverErrorJSON(code))
        clock.advance(2 * 86_400)
        await s.ai.refreshIfDue()
        #expect(stub.count == 2)
        #expect(s.ai.problem == problem)
        #expect(s.ai.serverRefusal == nil)
        #expect(s.ai.isActive)
        #expect(s.feed.showsAI)
        #expect(s.ai.sessionStatus == .present)
        #expect(s.ai.problem?.message.contains("subscription") == false)
        await s.ai.refreshIfDue()
        #expect(stub.count == 2)
        switch problem {
        case .invalidRequest:
            #expect(s.ai.invalidRequestHold)
            #expect(s.ai.retryAt == nil)
        case .providerError, .internalError:
            #expect(s.ai.retryAt == nil)
            #expect(s.ai.nextSearchAt == instant("2026-11-18T00:00:00Z"))
        default:
            #expect(s.ai.retryAt == clock.now.addingTimeInterval(15 * 60))
        }
    }

    /// 504: the server counts a timed-out search as the day's, so automatic
    /// searches wait for the next UTC day.
    @Test func aTimeoutHoldsUntilTheNextUTCDay() async throws {
        let s = try setup()
        stub.answer(.init(code: 504), discoverErrorJSON("timeout"))
        await s.ai.searchNow()
        #expect(s.ai.problem == .timeout)
        #expect(s.ai.problem?.message == "The search took too long. It counts as today's search.")
        #expect(s.ai.nextSearchAt == instant("2026-11-16T00:00:00Z"))
    }

    @Test func aNetworkFailureIsUnavailable() async throws {
        let s = try setup()
        stub.fail(with: URLError(.timedOut))
        await s.ai.searchNow()
        #expect(s.ai.problem == .unavailable)
        #expect(s.ai.isActive)
        // Not the server's wait (it never answered), but the wait after a
        // "try later" failure (task 238).
        #expect(s.ai.nextSearchAt == nil)
        #expect(s.ai.retryAt == clock.now.addingTimeInterval(15 * 60))
    }

    // MARK: The session

    /// A Keychain that cannot be read now (before the first unlock) is not
    /// "signed out": nothing is sent and the stored choice stays; once it
    /// reads, AI search is back with nothing done by the person.
    @Test func anUnreadableSessionSendsNothingAndChangesNothing() async throws {
        let s = try setup()
        s.session.setFailure(KeychainFailure(status: errSecInteractionNotAllowed))
        await s.ai.searchNow()
        await s.ai.refreshIfDue()
        #expect(stub.count == 0)
        #expect(s.ai.sessionStatus == .unknown)
        #expect(s.ai.precondition == .sessionUnreadable)
        #expect(s.ai.mode == .aiSearch)
        #expect(try settingsRow(s.context).aiModeRaw == "ai_search")
        #expect(s.session.stored != nil)
        s.session.setFailure(nil)
        s.ai.refreshSessionStatus()
        #expect(s.ai.isActive)
        await s.ai.searchNow()
        #expect(stub.count == 1)
    }

    /// One search at a time: refreshes that race send once.
    @Test func racingSearchesAreSerialised() async throws {
        let s = try setup()
        stub.hold(true)
        let first = Task { await s.ai.searchNow() }
        let second = Task { await s.ai.refreshIfDue() }
        let third = Task { await s.ai.searchNow() }
        while stub.waitingCount == 0 { await Task.yield() }
        for _ in 0..<50 { await Task.yield() }
        stub.release()
        await first.value
        await second.value
        await third.value
        #expect(stub.count == 1)
    }

    @Test func theRequestCarriesTheSessionInterestsAndAnIANAZoneOnly() async throws {
        let s = try setup()
        clock.zone = TimeZone(secondsFromGMT: -5 * 3600)!
        await s.ai.searchNow()
        clock.zone = TimeZone(identifier: "America/Chicago")!
        await s.ai.searchNow()
        let bodies = stub.requests.compactMap { try? JSONSerialization.jsonObject(with: $0.body) as? [String: Any] }
        #expect(bodies.count == 2)
        #expect(bodies[0]["timezone"] == nil)
        #expect(bodies[1]["timezone"] as? String == "America/Chicago")
        #expect(bodies[1]["interests"] as? [String] == ["tide pools", "new telescopes"])
        // No key and no provider any more.
        #expect(Set(bodies[1].keys) == ["interests", "timezone"])
        for request in stub.requests {
            #expect(authorization(request) == "Bearer " + fakeSession)
            #expect(request.request.headerFields[HTTPField.Name("x-llm-key")!] == nil)
        }
    }

    // MARK: Blending

    @Test func foundItemsAreBlendedCleanedAndLabelled() async throws {
        let s = try setup()
        await s.ai.searchNow()
        // The http link is dropped; the undated item is dated when searched and first seen.
        let ai = s.feed.entries.filter(\.isAI)
        #expect(ai.map(\.title) == [
            "A small telescope caught a comet's tail splitting",
            "Tide pools are filling with warm-water visitors",
        ])
        let comet = ai[0]
        #expect(comet.published == instant("2026-11-15T23:00:00Z"))
        #expect(comet.dateSource == .firstSeen)
        #expect(comet.source == "sky.example.net")
        #expect(comet.siteID == nil)
        #expect(comet.category == "")
        #expect(comet.categoryChoice.label == "AI")
        #expect(comet.provider == .anthropic)
        let pools = ai[1]
        #expect(pools.interest == "tide pools")
        #expect(pools.categoryChoice == CategoryChoice(name: "tide pools", isAI: true))
        #expect(pools.dateSource == .published)
        #expect(s.ai.lastSearch?.found == 3)
        // Both are on Today.
        let today = s.feed.headlines(now: clock.now, timeZone: clock.zone)
        #expect(today.filter(\.isAI).count == 2)
    }

    @Test func aFollowedSitesItemWinsAndIsNotRelabelled() async throws {
        let s = try setup()
        // The site has the tide pools story already, spelled with www and a slash.
        feedStub.resolve("https://coast.example.org/", #"{"ok":true,"title":"Coast Notes","url":"https://coast.example.org/","mode":"links","linkCount":4}"#)
        feedStub.site("https://coast.example.org/", .items([
            StubItem(title: "Tide pools (site's title)", link: "https://www.coast.example.org/2026/tide-pool-visitors/", published: "2026-11-15T19:00:00Z"),
        ]))
        try await s.feed.add(address: "coast.example.org/", category: "Local")
        await s.ai.searchNow()
        let pools = s.feed.entries.filter { $0.title.hasPrefix("Tide pools") }
        #expect(pools.count == 1)
        #expect(pools.first?.isAI == false)
        #expect(pools.first?.title == "Tide pools (site's title)")
        #expect(pools.first?.category == "Local")
    }

    @Test func aSiteThatLaterHasTheAIFoundLinkTakesItOver() async throws {
        let s = try setup()
        await s.ai.searchNow()
        #expect(s.feed.entries.contains { $0.link == "https://coast.example.org/2026/tide-pool-visitors" && $0.isAI })
        feedStub.resolve("https://coast.example.org/", #"{"ok":true,"title":"Coast Notes","url":"https://coast.example.org/","mode":"links","linkCount":4}"#)
        feedStub.site("https://coast.example.org/", .items([
            StubItem(title: "Tide pools (site)", link: "https://coast.example.org/2026/tide-pool-visitors", published: "2026-11-15T19:00:00Z"),
            StubItem(title: "Comet (site)", link: "https://www.sky.example.net/comet-tail/", published: "2026-11-15T18:00:00Z"),
        ]))
        try await s.feed.add(address: "coast.example.org/", category: "Local")
        let rows = try s.context.fetch(FetchDescriptor<FeedItem>())
        #expect(rows.count == 2)
        #expect(rows.allSatisfy { $0.origin == .site })
        #expect(s.feed.entries.allSatisfy { !$0.isAI })
        // Searching again does not bring an AI copy back.
        await s.ai.searchNow()
        #expect(try s.context.fetch(FetchDescriptor<FeedItem>()).count == 2)
    }

    @Test func anUndatedItemKeepsItsFirstSeenDateAcrossSearches() async throws {
        let s = try setup()
        await s.ai.searchNow()
        stub.answer(.ok, discoverJSONThreeItems.replacingOccurrences(of: "2026-11-15T23:00:00Z", with: "2026-11-16T02:00:00Z"))
        clock.advance(3 * 3600)
        await s.ai.searchNow()
        let comet = try #require(s.feed.entries.first { $0.link == "https://sky.example.net/comet-tail" })
        #expect(comet.published == instant("2026-11-15T23:00:00Z"))
    }

    @Test func aiItemsArePrunedAfterSevenDaysButNotWithSites() async throws {
        let s = try setup()
        await s.ai.searchNow()
        #expect(s.feed.entries.filter(\.isAI).count == 2)
        // Pruning by followed sites (there are none) leaves them alone.
        await s.feed.refresh(force: true)
        #expect(s.feed.entries.filter(\.isAI).count == 2)
        clock.now = instant("2026-11-22T20:30:00Z")
        let relaunched = FeedModel(api: stubbedFeedAPI(feedStub), context: s.context, now: { [clock] in clock.now })
        relaunched.showsAI = true
        // The 20:00Z item is 7 days and 30 minutes old; the comet (23:00Z) is not yet.
        #expect(relaunched.entries.map(\.link) == ["https://sky.example.net/comet-tail"])
    }

    // MARK: Hiding

    @Test func useMyListHidesAIItemsAtOnceAndKeepsThemCached() async throws {
        let s = try setup()
        await s.ai.searchNow()
        #expect(s.feed.entries.contains { $0.isAI })
        s.ai.setMode(.myList)
        #expect(!s.feed.entries.contains { $0.isAI })
        #expect(!s.feed.headlines(now: clock.now, timeZone: clock.zone).contains { $0.isAI })
        #expect(HistoryList.visible(s.feed.entries, now: clock.now, query: ArticleQuery()).allSatisfy { !$0.isAI })
        #expect(try s.context.fetch(FetchDescriptor<FeedItem>()).count == 2)
        // Back on: shown again without another search.
        #expect(s.ai.setMode(.aiSearch))
        #expect(s.feed.entries.filter(\.isAI).count == 2)
        #expect(stub.count == 1)
    }

    @Test func removingEveryInterestHidesAIItemsAndTurnsAISearchOff() async throws {
        let s = try setup()
        await s.ai.searchNow()
        s.ai.setInterests(" ,, ")
        #expect(s.ai.mode == .myList)
        #expect(!s.feed.entries.contains { $0.isAI })
        await s.ai.searchNow()
        #expect(stub.count == 1)
    }

    @Test func aSavedAIItemStaysSavedAndLabelled() async throws {
        let s = try setup()
        await s.ai.searchNow()
        let saved = SavedModel(context: s.context, now: { [clock] in clock.now })
        let pools = try #require(s.feed.entries.first { $0.interest == "tide pools" })
        #expect(saved.save(ReadingItem(pools)))
        s.ai.setMode(.myList)
        let entry = try #require(saved.entries.first)
        #expect(entry.item.isAI)
        #expect(entry.item.interest == "tide pools")
        #expect(entry.item.provider == .anthropic)
        #expect(entry.item.category == "tide pools")
        #expect(saved.categories == [CategoryChoice(name: "tide pools", isAI: true)])
        // A relaunch reads the label back from the store.
        let again = SavedModel(context: s.context)
        #expect(again.entries.first?.item.isAI == true)
    }

    // MARK: Problems

    @Test func problemsShowInSettingsOnlyAndNeverBlankTheFeed() async throws {
        let s = try setup()
        feedStub.resolve("https://lakes.example.org/", resolveJSONLinks)
        feedStub.site("https://lakes.example.org/", .items([
            StubItem(title: "Lake story", link: "https://lakes.example.org/a", published: "2026-11-15T20:00:00Z"),
        ]))
        try await s.feed.add(address: "lakes.example.org/", category: "Local")
        stub.answer(.init(code: 502), discoverErrorJSON("provider_error"))
        await s.ai.searchNow()
        #expect(s.ai.problem == .providerError)
        #expect(s.feed.headlines(now: clock.now, timeZone: clock.zone).map(\.title) == ["Lake story"])
        // A good search clears it.
        stub.answer(.ok, discoverJSONThreeItems)
        await s.ai.searchNow()
        #expect(s.ai.problem == nil)
    }

    /// A slow search does not hold up the feed refresh from followed sites.
    @Test func aSlowSearchDoesNotDelayTheFeed() async throws {
        let s = try setup()
        feedStub.resolve("https://lakes.example.org/", resolveJSONLinks)
        feedStub.site("https://lakes.example.org/", .items([
            StubItem(title: "Lake story", link: "https://lakes.example.org/a", published: "2026-11-15T20:00:00Z"),
        ]))
        try await s.feed.add(address: "lakes.example.org/", category: "Local")
        stub.hold(true)
        let search = Task { await s.ai.refreshIfDue() }
        while stub.waitingCount == 0 { await Task.yield() }
        await s.feed.refresh(force: true)
        #expect(feedStub.feedRequests.count == 2)
        #expect(s.feed.entries.map(\.title) == ["Lake story"])
        stub.release()
        await search.value
    }

}

/// `-debugAI` never reaches the real Keychain, even when its samples cannot be built.
@Suite @MainActor struct DebugAIFallbackTests {
    private struct SampleFailure: Error {}

    @Test func aFailedFeedSampleStillUsesTheInMemorySession() throws {
        let context = try inMemoryContext()
        let feed = FeedModel(context: context)
        let saved = SavedModel(context: context)
        let samples = SeasignApp.debugSamples(
            feed: feed, saved: saved, subscription: TestSubscription(.ai), showFeed: true, showSaved: false, showAI: true,
            feedSample: { _ in throw SampleFailure() }
        )
        let ai = try #require(samples.ai)
        #expect(ai.isDebugFrozenInMemory)
        #expect(samples.feed === feed)
    }

    @Test func theWorkingSampleUsesTheInMemorySessionToo() throws {
        let context = try inMemoryContext()
        let samples = SeasignApp.debugSamples(
            feed: FeedModel(context: context), saved: SavedModel(context: context),
            subscription: TestSubscription(.ai), showFeed: true, showSaved: false, showAI: true
        )
        let ai = try #require(samples.ai)
        #expect(ai.isDebugFrozenInMemory)
        #expect(ai.isActive)
        #expect(ai.confirmed)
    }

    /// The fallback sends nothing, even signed in, confirmed and with Search now.
    @Test func theFallbackSendsNothing() async throws {
        let context = try inMemoryContext()
        let feed = FeedModel(context: context)
        let ai = AISearchModel.debugFallback(feed: feed, context: context, subscription: TestSubscription(.ai))
        #expect(ai.isDebugFrozenInMemory)
        #expect(ai.sessionStatus == .present)
        ai.setInterests("tide pools")
        #expect(ai.confirmSharing())
        await ai.searchNow()
        #expect(ai.lastSearch == nil)
        #expect(ai.problem == nil)
    }

    /// `-debugAIConfirmation YES`: the sample is not confirmed, on Use My
    /// List, and asks the AI section to show the confirmation.
    @Test func theConfirmationSampleAsksOnce() throws {
        let context = try inMemoryContext()
        let samples = SeasignApp.debugSamples(
            feed: FeedModel(context: context), saved: SavedModel(context: context),
            subscription: TestSubscription(.ai), showFeed: true, showSaved: false, showAI: true,
            aiAsksConfirmation: true
        )
        let ai = try #require(samples.ai)
        #expect(ai.isDebugFrozenInMemory)
        #expect(ai.debugShowsConfirmation)
        #expect(ai.needsConfirmation)
        #expect(ai.shownMode == .myList)
        #expect(!samples.feed.showsAI)
    }
}

/// Task 198: the DEBUG flags for the states nobody had seen keep to stores
/// held in memory.
@Suite @MainActor struct DebugStateFlagTests {
    @Test func aSavedProblemAloneUsesTheInMemorySavedStore() throws {
        let context = try inMemoryContext()
        let feed = FeedModel(context: context)
        let saved = SavedModel(context: context)
        let samples = SeasignApp.debugSamples(
            feed: feed, saved: saved, subscription: TestSubscription(.ai), showFeed: false, showSaved: false, showAI: false,
            savedProblem: .notesNotSaved
        )
        #expect(samples.saved !== saved)
        #expect(samples.saved.problem == .notesNotSaved)
        #expect(samples.saved.entries.isEmpty)
        #expect(samples.feed === feed && samples.ai == nil)
        #expect(SavedModel.Problem.debugNamed("notSaved") == .notSaved)
        #expect(SavedModel.Problem.debugNamed("nonsense") == nil)
        // No flag: the user's own models.
        let none = SeasignApp.debugSamples(feed: feed, saved: saved, subscription: TestSubscription(.ai), showFeed: false, showSaved: false, showAI: false)
        #expect(none.saved === saved && none.saved.problem == nil)
    }

    @Test func theFullNotesSampleIsAtTheLimit() throws {
        let saved = try SavedModel.sample(context: try inMemoryContext(), notesFull: true)
        #expect(saved.entries.contains { saved.notes(for: $0.id).count == SavedModel.notesLimit })
    }

    @Test func theListSampleHoldsBothListsInMemory() throws {
        let lists = try ListsModel.sample(context: try inMemoryContext())
        #expect(lists.items(.todo).count == 3 && lists.items(.get).count == 3)
        #expect(lists.items.filter(\.isDone).count == 2)
    }

    @Test func theNoZipTodayHasNoZip() throws {
        let today = try #require(SeasignApp.debugTodayWithoutZip())
        #expect(today.zip == nil && today.placeName == nil)
    }
}

/// The session token is in the Keychain (here, the in-memory fake) and in
/// the `Authorization` header, and nowhere else: not in the store files on
/// disk, not in UserDefaults, not in the request body, not in any
/// description of the model or its problems.
@Suite(.serialized) @MainActor struct AISessionLeakTests {
    @Test func theTokenIsNowhereButTheKeychainAndTheHeader() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "AISessionLeakTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = LocalStore.Files(
            user: directory.appending(path: "default.store"),
            cache: directory.appending(path: "SkyCache.store")
        )
        let stub = DiscoverStub()
        let clock = AIClock()
        do {
            let container = try LocalStore.open(files).container
            let context = container.mainContext
            let feed = FeedModel(api: stubbedFeedAPI(FeedStub()), context: context, now: { clock.now })
            let tokens = InMemorySessionTokenStore(.sample)
            let ai = AISearchModel(
                api: stubbedDiscoverAPI(stub, session: tokens), context: context, sessionStore: tokens,
                feed: feed, subscription: TestSubscription(.ai), now: { clock.now }, zone: { clock.zone }
            )
            ai.setInterests("tide pools")
            #expect(ai.confirmSharing())
            await ai.searchNow()
            // Every answer the API can give, so every problem path runs; the
            // body echoes the token, which must not travel any further.
            for (code, retryAfter, error) in [
                (400, nil, "invalid_request"), (403, nil, "subscription_required"), (403, nil, "ai_plan_required"),
                (429, "60", "rate_limited"), (429, "3600", "daily_limit_reached"), (500, nil, "internal_error"),
                (502, nil, "provider_error"), (503, nil, "search_unavailable"), (504, nil, "timeout"),
            ] as [(Int, String?, String)] {
                stub.answer(.init(code: code), #"{"error":"\#(error)","message":"\#(fakeSession)"}"#, retryAfter: retryAfter)
                await ai.searchNow()
                #expect(!String(describing: ai.problem as Any).contains(fakeSession))
                #expect(!(ai.problem?.message.contains(fakeSession) ?? false))
            }
            stub.fail(with: EchoingError(text: fakeSession))
            await ai.searchNow()
            let saved = SavedModel(context: context)
            for entry in feed.allEntries { saved.save(ReadingItem(entry)) }

            #expect(stub.requests.count == 11)
            #expect(stub.requests.allSatisfy { authorization($0) == "Bearer " + fakeSession })
            #expect(stub.requests.allSatisfy { !String(decoding: $0.body, as: UTF8.self).contains(fakeSession) })

            var dumped = ""
            dump(ai, to: &dumped, maxDepth: 6, maxItems: 5_000)
            // Positive control: the dump reaches what the model does hold.
            #expect(dumped.contains("tide pools"))
            #expect(dumped.contains("InMemorySessionTokenStore"))
            #expect(!dumped.contains(fakeSession))
            #expect(!String(describing: ai).contains(fakeSession))
            #expect(!String(reflecting: tokens).contains(fakeSession))
            #expect(String(describing: SessionToken.sample) == "<redacted>")
            #expect(String(reflecting: SessionToken.sample) == "<redacted>")

            // Every attribute of every row, read back through SwiftData.
            var rows = ""
            for settings in try context.fetch(FetchDescriptor<Settings>()) { dump(settings, to: &rows) }
            for item in try context.fetch(FetchDescriptor<FeedItem>()) { dump(item.entry, to: &rows) }
            for item in try context.fetch(FetchDescriptor<SavedItem>()) { dump(item.readingItem, to: &rows) }
            #expect(!rows.isEmpty)
            #expect(!rows.contains(fakeSession))
        }

        // The SQLite files themselves, with their side files.
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))
        #expect(names.contains("default.store"))
        let needle = Data(fakeSession.utf8)
        for name in names {
            let data = try Data(contentsOf: directory.appending(path: name))
            #expect(data.range(of: needle) == nil, "the token is in \(name)")
            #expect(data.range(of: fakeSession.data(using: .utf16LittleEndian)!) == nil, "the token is in \(name)")
        }

        // Nothing in UserDefaults.
        let defaults = UserDefaults.standard.dictionaryRepresentation()
        #expect(!String(describing: defaults).contains(fakeSession))
    }
}

/// The real Keychain, under services of the tests' own so the app's items
/// are never touched.
@Suite(.serialized) struct KeychainSessionTokenStoreTests {
    private let store = KeychainSessionTokenStore(service: "seasign.tests.session-token", account: "test")

    @Test func savesReadsReplacesAndDeletes() throws {
        defer { try? store.delete() }
        try store.delete()
        #expect(try store.read() == nil)
        try store.save(.sample)
        #expect(try store.read() == .sample)
        let other = try #require(SessionToken("test-session-not-real-1111"))
        try store.save(other)
        #expect(try store.read() == other)
        try store.delete()
        #expect(try store.read() == nil)
        // Deleting when there is nothing is fine.
        try store.delete()
    }

    @Test func theTokenNeverSharesTheGoogleTokensService() {
        #expect(KeychainSessionTokenStore().service == "seasign.session-token")
        #expect(KeychainSessionTokenStore().service != KeychainGoogleTokenStore().service)
        #expect(KeychainSessionTokenStore().service != LegacyLLMKey.service)
    }

    @Test func aTokenAHeaderCannotCarryIsRefused() {
        #expect(SessionToken("") == nil)
        #expect(SessionToken("has a space") == nil)
        #expect(SessionToken("line\nbreak") == nil)
        #expect(SessionToken("tökén") == nil)
        #expect(SessionToken("abc.DEF-123_~+/=") != nil)
    }
}

/// The LLM key earlier builds stored is deleted once, the first time this
/// build runs, and nothing else in the Keychain is touched.
@Suite(.serialized) struct LegacyLLMKeyTests {
    private let service = "seasign.tests.llm-api-key"
    private let neighbour = "seasign.tests.neighbour"

    private func put(_ value: String, service: String, account: String = "default") throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(add as CFDictionary, nil)
        try #require(status == errSecSuccess)
    }

    private func exists(service: String, account: String = "default") -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    private func remove(service: String, account: String = "default") {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }

    @Test func theOldKeyIsDeletedOnceAndNothingElse() throws {
        let defaults = try #require(UserDefaults(suiteName: "LegacyLLMKeyTests-\(UUID().uuidString)"))
        defer {
            remove(service: service)
            remove(service: service, account: "other")
            remove(service: neighbour)
        }
        try put("test-key-not-real-0000", service: service)
        try put("other-account-not-real", service: service, account: "other")
        try put("neighbour-not-real-0000", service: neighbour)

        #expect(LegacyLLMKey.removeOnce(defaults: defaults, service: service))
        #expect(!exists(service: service))
        #expect(defaults.bool(forKey: LegacyLLMKey.doneKey))
        // Another account under the same service, and another service, stay.
        #expect(exists(service: service, account: "other"))
        #expect(exists(service: neighbour))

        // Once only: a key that appears later is not looked for again.
        try put("test-key-not-real-1111", service: service)
        #expect(LegacyLLMKey.removeOnce(defaults: defaults, service: service))
        #expect(exists(service: service))
    }

    @Test func nothingStoredStillCountsAsDone() throws {
        let defaults = try #require(UserDefaults(suiteName: "LegacyLLMKeyTests-\(UUID().uuidString)"))
        remove(service: service)
        #expect(LegacyLLMKey.removeOnce(defaults: defaults, service: service))
        #expect(defaults.bool(forKey: LegacyLLMKey.doneKey))
    }

    /// The app's own query names the app's service and account.
    @Test func theAppDeletesTheOldServiceOnly() {
        #expect(LegacyLLMKey.service == "seasign.llm-api-key")
        #expect(LegacyLLMKey.account == "default")
    }
}
