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

/// AI search on the person's own key (task 258): the toggle, the provider,
/// the key, the one-time confirmation per provider, the cap and its
/// spacing, the API's answers, and blending. The hard rule's conditions
/// each have their own tests in `AISendRuleTests`.
@Suite @MainActor struct AISearchModelTests {
    private let clock = AIClock()
    private let stub = DiscoverStub()
    private let feedStub = FeedStub()

    private struct Setup {
        var context: ModelContext
        var feed: FeedModel
        var ai: AISearchModel
        var keys: InMemoryKeyStore
        var session: InMemorySessionTokenStore
    }

    private func model(
        _ context: ModelContext, keys: InMemoryKeyStore, session: InMemorySessionTokenStore, feed: FeedModel,
        writes: FailingWrites? = nil
    ) -> AISearchModel {
        let clock = clock
        let ai = AISearchModel(
            api: stubbedDiscoverAPI(stub, session: session),
            context: context,
            keyStore: keys,
            sessionStore: session,
            feed: feed,
            now: { clock.now },
            zone: { clock.zone },
            commit: { context in
                if let writes { try writes.commit(context) } else { try context.save() }
            }
        )
        // Today's scene is active, as in the app in the foreground.
        ai.setAppActive(true)
        return ai
    }

    /// A model signed in, with Anthropic chosen, its fake key stored,
    /// interests, confirmed and on unless told otherwise.
    private func setup(
        context: ModelContext? = nil,
        provider: AIKeyProvider? = .anthropic,
        key: String? = fakeKey,
        signedIn: Bool = true,
        interests: String = "tide pools, new telescopes",
        confirmed: Bool = true,
        on: Bool = true,
        writes: FailingWrites? = nil
    ) throws -> Setup {
        let context = try context ?? inMemoryContext()
        let feed = FeedModel(api: stubbedFeedAPI(feedStub), context: context, now: { [clock] in clock.now })
        var stored: [AIKeyProvider: APIKey] = [:]
        if let provider, let key { stored[provider] = APIKey(typed: key) }
        let keys = InMemoryKeyStore(stored)
        let session = InMemorySessionTokenStore(signedIn ? .sample : nil)
        let ai = model(context, keys: keys, session: session, feed: feed, writes: writes)
        if let provider { ai.setProvider(provider) }
        ai.setInterests(interests)
        if confirmed, let provider { ai.confirmSharing(for: provider) }
        if !on { ai.setMode(.myList) }
        return Setup(context: context, feed: feed, ai: ai, keys: keys, session: session)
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

    @Test func theToggleNeedsAKeyAndAnInterest() throws {
        let s = try setup(key: nil, interests: " , ", on: false)
        #expect(!s.ai.setMode(.aiSearch))
        #expect(s.ai.precondition == .needsKeyAndInterests)
        s.ai.setInterests("tide pools")
        #expect(s.ai.precondition == .needsKey)
        #expect(!s.ai.setMode(.aiSearch))
        try s.ai.saveKey(fakeKey)
        #expect(s.ai.precondition == .ready)
        #expect(s.ai.setMode(.aiSearch))
        #expect(s.ai.isActive)
    }

    /// The settings are kept in the user's store; the key is not.
    @Test func settingsPersistInTheUserStoreWithoutTheKey() throws {
        let context = try inMemoryContext()
        let first = try setup(context: context, provider: .openai)
        first.ai.setDailyCap(5)
        let row = try settingsRow(context)
        #expect(row.aiModeRaw == "ai_search")
        #expect(row.aiProviderRaw == "openai")
        #expect(row.aiConfirmedProvidersRaw == "openai")
        #expect(row.aiInterestsText == "tide pools, new telescopes")
        #expect(row.aiDailyCap == 5)
        var dumped = ""
        dump(row, to: &dumped)
        #expect(!dumped.contains(fakeKey))

        // Relaunch with the same store and Keychain: no question again.
        let again = model(context, keys: first.keys, session: first.session, feed: first.feed)
        #expect(again.mode == .aiSearch)
        #expect(again.provider == .openai)
        #expect(again.dailyCap == 5)
        #expect(again.confirmed)
        #expect(again.hasKey)
        #expect(again.isActive)
        // Without the key (a store restored to another phone): not active,
        // and the stored choice stays.
        let elsewhere = model(context, keys: InMemoryKeyStore(), session: first.session, feed: first.feed)
        #expect(!elsewhere.isActive)
        #expect(elsewhere.mode == .aiSearch)
        #expect(elsewhere.shownMode == .myList)
        #expect(elsewhere.setUpHereLine == AISetUpHereNotice.addKey)
    }

    // MARK: The provider

    /// A provider value stored by a build before 2026-11-27 that can no
    /// longer be chosen reads as no choice made: nothing is sent, the line
    /// asks for a provider, and the old value is not used for anything.
    @Test(arguments: ["gemini", "perplexity"])
    func anOldProviderValueIsNoChoice(stored: String) async throws {
        let context = try inMemoryContext()
        let row = SkyStore(context: context).settings()
        row.aiProviderRaw = stored
        row.aiModeRaw = AIMode.aiSearch.rawValue
        row.aiInterestsText = "tide pools"
        row.aiConfirmedProvidersRaw = "anthropic,openai,\(stored)"
        try context.save()
        // A key under each provider, so only the missing choice holds it back.
        let keys = InMemoryKeyStore([.anthropic: APIKey(typed: fakeKey)!, .openai: APIKey(typed: fakeKey)!])
        let feed = FeedModel(api: stubbedFeedAPI(feedStub), context: context, now: { [clock] in clock.now })
        let ai = model(context, keys: keys, session: InMemorySessionTokenStore(.sample), feed: feed)
        #expect(ai.provider == nil)
        #expect(ai.precondition == .needsProvider)
        #expect(ai.confirmedProviders == [.anthropic, .openai])
        #expect(!ai.isActive)
        #expect(ai.setUpHereLine == AISetUpHereNotice.chooseProvider)
        await ai.refreshIfDue()
        await ai.searchNow()
        #expect(stub.count == 0)
        // Choosing one is then a normal choice.
        ai.setProvider(.openai)
        #expect(ai.isActive)
        await ai.searchNow()
        #expect(stub.requests.first.flatMap(sentProvider) == "openai")
    }

    /// Each provider has its own key; choosing the other provider reads its
    /// key, and neither is lost.
    @Test func keysArePerProvider() throws {
        let s = try setup(provider: .anthropic)
        #expect(s.ai.hasKey)
        s.ai.setProvider(.openai)
        #expect(!s.ai.hasKey)
        #expect(s.ai.precondition == .needsKey)
        try s.ai.saveKey("other-fake-key-not-real-0000")
        #expect(s.keys.holds(.openai))
        s.ai.setProvider(.anthropic)
        #expect(s.ai.hasKey)
        try s.ai.removeKey()
        #expect(!s.keys.holds(.anthropic))
        #expect(s.keys.holds(.openai))
    }

    /// Choosing the other provider while AI search is on asks the
    /// confirmation for that provider; once given, searches go to it with
    /// its own key. Going back to the first asks nothing.
    @Test func choosingTheOtherProviderAsksAgain() async throws {
        let s = try setup(provider: .anthropic)
        #expect(s.ai.isActive)
        #expect(s.ai.asksConfirmationToSwitch(to: .openai))
        #expect(!s.ai.asksConfirmationToSwitch(to: .anthropic))
        // Declining stores nothing: the provider stays.
        #expect(s.ai.provider == .anthropic)
        #expect(s.ai.confirmSharing(for: .openai))
        #expect(s.ai.provider == .openai)
        #expect(s.ai.confirmedProviders == [.anthropic, .openai])
        #expect(try settingsRow(s.context).aiConfirmedProvidersRaw == "anthropic,openai")
        // No OpenAI key yet: nothing is sent, the stored choice stays.
        #expect(!s.ai.isActive)
        #expect(s.ai.mode == .aiSearch)
        #expect(s.ai.setUpHereLine == AISetUpHereNotice.addKey)
        await s.ai.searchNow()
        #expect(stub.count == 0)
        try s.ai.saveKey("openai-fake-key-not-real-00")
        #expect(s.ai.isActive)
        await s.ai.searchNow()
        let request = try #require(stub.requests.first)
        #expect(sentProvider(request) == "openai")
        #expect(llmKeyHeader(request) == "openai-fake-key-not-real-00")
        // Found by the provider that was asked.
        #expect(s.feed.entries.filter(\.isAI).allSatisfy { $0.provider == .openai })
        // Back to Anthropic: already confirmed, nothing asked.
        #expect(!s.ai.asksConfirmationToSwitch(to: .anthropic))
    }

    /// With AI search off, a provider is simply chosen; moving the pill
    /// then asks the confirmation for it.
    @Test func withAIOffAProviderIsChosenAndThePillAsks() throws {
        let s = try setup(provider: .anthropic, confirmed: false, on: false)
        #expect(!s.ai.asksConfirmationToSwitch(to: .openai))
        s.ai.setProvider(.openai)
        try s.ai.saveKey(fakeKey)
        #expect(s.ai.asksConfirmationToTurnOn)
        #expect(!s.ai.setMode(.aiSearch))
        #expect(s.ai.confirmSharing(for: .openai))
        #expect(s.ai.isActive)
        #expect(s.ai.confirmedProviders == [.openai])
    }

    // MARK: The one-time confirmation

    /// The first turn-on needs the confirmation: until it is given the pill
    /// cannot move and nothing is stored; once given it is stored, AI search
    /// turns on, and it is never asked again.
    @Test func theFirstTurnOnNeedsTheConfirmation() async throws {
        let s = try setup(confirmed: false)
        #expect(!s.ai.confirmed)
        #expect(s.ai.asksConfirmationToTurnOn)
        #expect(!s.ai.setMode(.aiSearch))
        #expect(s.ai.mode == .myList)
        #expect(s.ai.shownMode == .myList)
        #expect(try settingsRow(s.context).aiConfirmedProvidersRaw == nil)
        await s.ai.searchNow()
        #expect(stub.count == 0)
        #expect(s.ai.confirmSharing(for: .anthropic))
        #expect(s.ai.confirmed)
        #expect(s.ai.mode == .aiSearch)
        #expect(s.ai.isActive)
        #expect(!s.ai.asksConfirmationToTurnOn)
        await s.ai.searchNow()
        #expect(stub.count == 1)
    }

    /// The consent given on 2026-11-27 for Seasign's own key does not count
    /// for the person's own key.
    @Test func theOldConfirmationDoesNotCount() async throws {
        let context = try inMemoryContext()
        let row = SkyStore(context: context).settings()
        row.aiSharingConfirmed = true
        row.aiProviderRaw = "anthropic"
        row.aiModeRaw = AIMode.aiSearch.rawValue
        row.aiInterestsText = "tide pools"
        try context.save()
        let feed = FeedModel(api: stubbedFeedAPI(feedStub), context: context, now: { [clock] in clock.now })
        let ai = model(context, keys: InMemoryKeyStore([.anthropic: APIKey(typed: fakeKey)!]), session: InMemorySessionTokenStore(.sample), feed: feed)
        #expect(!ai.confirmed)
        #expect(!ai.isActive)
        #expect(ai.setUpHereLine == AISetUpHereNotice.confirm)
        await ai.refreshIfDue()
        await ai.searchNow()
        #expect(stub.count == 0)
    }

    @Test func aConfirmationThatCannotBeWrittenLeavesAIOff() async throws {
        let writes = FailingWrites()
        let s = try setup(confirmed: false, writes: writes)
        writes.fail = true
        #expect(!s.ai.confirmSharing(for: .anthropic))
        #expect(!s.ai.confirmed)
        #expect(!s.ai.isActive)
        await s.ai.searchNow()
        #expect(stub.count == 0)
    }

    /// Task 260 (from task 258's review): confirming another provider whose
    /// confirmation cannot be saved changes nothing, the provider included,
    /// in memory and in the store; searches still go to the first one.
    @Test func aConfirmationForAnotherProviderThatCannotBeWrittenKeepsTheProvider() async throws {
        let writes = FailingWrites()
        let s = try setup(provider: .anthropic, writes: writes)
        #expect(s.ai.isActive)
        #expect(s.ai.asksConfirmationToSwitch(to: .openai))
        writes.fail = true
        #expect(!s.ai.confirmSharing(for: .openai))
        #expect(s.ai.provider == .anthropic)
        #expect(s.ai.confirmedProviders == [.anthropic])
        #expect(s.ai.isActive)
        writes.fail = false
        let row = try settingsRow(s.context)
        #expect(row.aiProviderRaw == AIKeyProvider.anthropic.rawValue)
        #expect(row.aiConfirmedProvidersRaw == "anthropic")
        await s.ai.searchNow()
        let request = try #require(stub.requests.first)
        #expect(sentProvider(request) == "anthropic")
        // A save that works: both change together.
        #expect(s.ai.confirmSharing(for: .openai))
        #expect(s.ai.provider == .openai)
        #expect(try settingsRow(s.context).aiProviderRaw == AIKeyProvider.openai.rawValue)
        #expect(try settingsRow(s.context).aiConfirmedProvidersRaw == "anthropic,openai")
    }

    // MARK: The key

    @Test func aKeyOfTheWrongShapeIsNotSaved() throws {
        let s = try setup(key: nil)
        for bad in ["", "short", "has a space in it here", String(repeating: "k", count: 513), "tökén-not-ascii-00000"] {
            #expect(throws: AISearchModel.KeyProblem.invalidShape) { try s.ai.saveKey(bad) }
        }
        #expect(!s.keys.holds(.anthropic))
        // Spaces around a pasted key are trimmed.
        try s.ai.saveKey("  " + fakeKey + "\n")
        #expect(s.ai.hasKey)
        #expect(AISearchModel.KeyProblem.invalidShape.message == "That doesn't look like an API key. Keys are 16 to 512 characters with no spaces.")
    }

    /// Without a provider there is nowhere to save a key.
    @Test func noProviderNoKey() throws {
        let s = try setup(provider: nil, key: nil, confirmed: false, on: false)
        #expect(throws: AISearchModel.KeyProblem.notSaved) { try s.ai.saveKey(fakeKey) }
        #expect(!s.keys.holds(.anthropic) && !s.keys.holds(.openai))
    }

    /// Removing the key stops AI search here and hides AI-found items, but
    /// leaves the stored choice and its change time alone: the choice
    /// syncs, and the person's other phones keep theirs.
    @Test func removingTheKeyLeavesTheStoredChoiceAndItsTime() async throws {
        let s = try setup()
        await s.ai.searchNow()
        #expect(s.feed.entries.contains { $0.isAI })
        let row = try settingsRow(s.context)
        let changedAt = row.aiModeChangedAt
        clock.advance(60)
        try s.ai.removeKey()
        #expect(!s.ai.hasKey)
        #expect(!s.ai.isActive)
        #expect(!s.feed.showsAI)
        #expect(!s.feed.entries.contains { $0.isAI })
        #expect(s.ai.shownMode == .myList)
        #expect(s.ai.mode == .aiSearch)
        #expect(row.aiModeRaw == "ai_search")
        #expect(row.aiModeChangedAt == changedAt)
        // A tap on Use My List, already shown, writes nothing either.
        #expect(s.ai.setMode(.myList))
        #expect(row.aiModeRaw == "ai_search")
        #expect(row.aiModeChangedAt == changedAt)
        await s.ai.searchNow()
        await s.ai.refreshIfDue()
        #expect(stub.count == 1)
    }

    @Test func aKeyThatWillNotBeRemovedSaysSo() throws {
        let s = try setup()
        s.keys.setFailure(KeychainFailure(status: errSecInteractionNotAllowed))
        #expect(throws: AISearchModel.KeyProblem.notRemoved) { try s.ai.removeKey() }
        #expect(throws: AISearchModel.KeyProblem.notSaved) { try s.ai.saveKey(fakeKey) }
    }

    /// A Keychain that cannot be read now (before the first unlock) is not
    /// "no key": nothing is sent, the stored choice stays, the problem says
    /// so; once it reads, AI search is back.
    @Test func anUnreadableKeySendsNothingAndChangesNothing() async throws {
        let s = try setup()
        s.keys.setFailure(KeychainFailure(status: errSecInteractionNotAllowed))
        await s.ai.searchNow()
        await s.ai.refreshIfDue()
        #expect(stub.count == 0)
        #expect(s.ai.keyStatus == .unknown)
        #expect(s.ai.precondition == .keyUnreadable)
        #expect(s.ai.problem == .keyUnreadable)
        #expect(s.ai.mode == .aiSearch)
        #expect(try settingsRow(s.context).aiModeRaw == "ai_search")
        s.keys.setFailure(nil)
        s.ai.refreshKeyStatus()
        #expect(s.ai.problem == nil)
        #expect(s.ai.isActive)
        await s.ai.searchNow()
        #expect(stub.count == 1)
    }

    // MARK: The cap

    @Test func searchesStopAtTheCap() async throws {
        let s = try setup()
        s.ai.setDailyCap(2)
        await s.ai.searchNow()
        await s.ai.searchNow()
        #expect(s.ai.usedToday == 2)
        #expect(s.ai.capReached)
        #expect(!s.ai.canSearchNow)
        await s.ai.searchNow()
        await s.ai.refreshIfDue()
        #expect(stub.count == 2)
        #expect(s.ai.usageLine == "2 of 2 searches used today")
        // Raising the cap lets one more go.
        s.ai.setDailyCap(3)
        await s.ai.searchNow()
        #expect(stub.count == 3)
    }

    /// The search is counted when it is sent, before the answer.
    @Test func theSearchIsCountedWhenSent() async throws {
        let s = try setup()
        stub.hold(true)
        let search = Task { await s.ai.searchNow() }
        while stub.waitingCount == 0 { await Task.yield() }
        #expect(s.ai.usedToday == 1)
        #expect(try settingsRow(s.context).aiLastSentAt == clock.now)
        stub.release()
        await search.value
    }

    /// Answers that prove nothing was billed give the search back.
    @Test(arguments: [
        (400, "invalid_request", nil),
        (401, "invalid_key", nil),
        (429, "rate_limited", "60"),
    ] as [(Int, String, String?)])
    func answersThatBilledNothingAreGivenBack(status: Int, code: String, retryAfter: String?) async throws {
        let s = try setup()
        stub.answer(.init(code: status), discoverErrorJSON(code), retryAfter: retryAfter)
        await s.ai.searchNow()
        #expect(stub.count == 1)
        #expect(s.ai.usedToday == 0)
    }

    /// Everything else stays counted, the provider's own 429 among them.
    @Test(arguments: [
        (402, "quota_exceeded", nil),
        (429, "rate_limited", nil),
        (500, "internal_error", nil),
        (502, "provider_error", nil),
        (504, "timeout", nil),
    ] as [(Int, String, String?)])
    func otherFailuresStayCounted(status: Int, code: String, retryAfter: String?) async throws {
        let s = try setup()
        stub.answer(.init(code: status), discoverErrorJSON(code), retryAfter: retryAfter)
        await s.ai.searchNow()
        #expect(s.ai.usedToday == 1)
    }

    @Test func aNetworkFailureCounts() async throws {
        let s = try setup()
        stub.fail(with: URLError(.timedOut))
        await s.ai.searchNow()
        #expect(s.ai.problem == .unavailable)
        #expect(s.ai.usedToday == 1)
    }

    /// Automatic searches are spread through the day (24 h / cap), and the
    /// spacing is kept across a relaunch; Search now ignores it.
    @Test func automaticSearchesAreSpacedThroughTheDay() async throws {
        let s = try setup()
        await s.ai.refreshIfDue()
        #expect(stub.count == 1)
        clock.advance(8 * 3600 - 60)
        await s.ai.refreshIfDue()
        #expect(stub.count == 1)
        let relaunched = model(s.context, keys: s.keys, session: s.session, feed: s.feed)
        await relaunched.refreshIfDue()
        #expect(stub.count == 1)
        await relaunched.searchNow()
        #expect(stub.count == 2)
        clock.advance(8 * 3600)
        await relaunched.refreshIfDue()
        #expect(stub.count == 3)
    }

    /// The count starts again at local midnight in the zone given; a refund
    /// after midnight goes to the day charged.
    @Test func theCountFollowsTheLocalDay() async throws {
        let s = try setup()
        s.ai.setDailyCap(1)
        await s.ai.searchNow()
        #expect(s.ai.capReached)
        // 23:05 UTC is 18:05 in New York: six hours to its midnight.
        clock.advance(6 * 3600)
        #expect(!s.ai.capReached)
        await s.ai.searchNow()
        #expect(stub.count == 2)

        // A search charged before midnight and refused after it.
        s.ai.setDailyCap(5)
        clock.now = instant("2026-11-17T04:59:00Z")
        stub.hold(true)
        stub.answer(.init(code: 401), discoverErrorJSON("invalid_key"))
        let search = Task { await s.ai.searchNow() }
        while stub.waitingCount == 0 { await Task.yield() }
        clock.now = instant("2026-11-17T05:01:00Z")
        stub.release()
        await search.value
        #expect(s.ai.counts["2026-11-16"] == 1)
        #expect(s.ai.counts["2026-11-17"] == nil)
    }

    @Test func aCountThatCannotBeWrittenSendsNothing() async throws {
        let writes = FailingWrites()
        let s = try setup(writes: writes)
        writes.fail = true
        await s.ai.searchNow()
        #expect(stub.count == 0)
        #expect(s.ai.problem == .countNotSaved)
        #expect(s.ai.usedToday == 0)
    }

    // MARK: The answers

    /// 401 is the provider refusing the key: automatic searches stop until
    /// the key or provider changes, and the Seasign session is not touched.
    @Test func aRefusedKeyStopsAutomaticSearchesAndNeverEndsTheSession() async throws {
        let s = try setup()
        stub.answer(.init(code: 401), discoverErrorJSON("invalid_key"))
        await s.ai.searchNow()
        #expect(s.ai.problem == .invalidKey)
        #expect(s.ai.keyRefused)
        #expect(s.session.stored == .sample)
        #expect(s.ai.sessionStatus == .present)
        #expect(s.ai.hasKey)
        stub.answer(.ok, discoverJSONThreeItems)
        clock.advance(2 * 86_400)
        await s.ai.refreshIfDue()
        #expect(stub.count == 1)
        // Kept across a relaunch.
        let relaunched = model(s.context, keys: s.keys, session: s.session, feed: s.feed)
        await relaunched.refreshIfDue()
        #expect(stub.count == 1)
        // Search now still tries, and a success lifts the stop.
        await relaunched.searchNow()
        #expect(stub.count == 2)
        #expect(!relaunched.keyRefused)
        // A new key lifts the stop.
        stub.answer(.init(code: 401), discoverErrorJSON("invalid_key"))
        await relaunched.searchNow()
        #expect(relaunched.keyRefused)
        try relaunched.saveKey("replacement-fake-key-0000")
        #expect(!relaunched.keyRefused)
        #expect(relaunched.problem == nil)
        stub.answer(.ok, discoverJSONThreeItems)
        clock.advance(2 * 86_400)
        await relaunched.refreshIfDue()
        #expect(stub.count == 4)
    }

    /// A refusal of a key replaced while the search ran does not stop the
    /// new one.
    @Test func aRefusalOfAReplacedKeyDoesNotStopTheNewOne() async throws {
        let s = try setup()
        stub.hold(true)
        stub.answer(.init(code: 401), discoverErrorJSON("invalid_key"))
        let search = Task { await s.ai.searchNow() }
        while stub.waitingCount == 0 { await Task.yield() }
        try s.ai.saveKey("replacement-fake-key-0000")
        stub.release()
        await search.value
        #expect(!s.ai.keyRefused)
    }

    /// Our own rate limit holds automatic searches for its `Retry-After`,
    /// kept across a relaunch; Search now is not held.
    @Test func ourRateLimitHoldsAutomaticSearchesOnly() async throws {
        let s = try setup()
        s.ai.setDailyCap(20)
        stub.answer(.init(code: 429), discoverErrorJSON("rate_limited"), retryAfter: "3600")
        await s.ai.searchNow()
        #expect(s.ai.problem == .limitedByServer)
        #expect(s.ai.nextSearchAt == clock.now.addingTimeInterval(3600))
        #expect(try settingsRow(s.context).aiNextSearchAt == clock.now.addingTimeInterval(3600))
        stub.answer(.ok, discoverJSONThreeItems)
        clock.advance(3599)
        await s.ai.refreshIfDue()
        #expect(stub.count == 1)
        await s.ai.searchNow()
        #expect(stub.count == 2)
    }

    @Test func anOutlandishDelayIsClamped() async throws {
        let s = try setup()
        stub.answer(.init(code: 429), discoverErrorJSON("rate_limited"), retryAfter: "999999")
        await s.ai.searchNow()
        #expect(s.ai.nextSearchAt == clock.now.addingTimeInterval(3600))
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

    /// The request carries the key in its header, the provider, the
    /// interests and an IANA zone, and no session.
    @Test func theRequestCarriesTheKeyProviderInterestsAndAnIANAZoneOnly() async throws {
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
        #expect(bodies[1]["provider"] as? String == "anthropic")
        #expect(Set(bodies[1].keys) == ["provider", "interests", "timezone"])
        for request in stub.requests {
            #expect(authorization(request) == nil)
            #expect(llmKeyHeader(request) == fakeKey)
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

    @Test func aFailedFeedSampleStillUsesTheInMemoryStores() throws {
        let context = try inMemoryContext()
        let feed = FeedModel(context: context)
        let saved = SavedModel(context: context)
        let samples = SeasignApp.debugSamples(
            feed: feed, saved: saved, showFeed: true, showSaved: false, showAI: true,
            feedSample: { _ in throw SampleFailure() }
        )
        let ai = try #require(samples.ai)
        #expect(ai.isDebugFrozenInMemory)
        #expect(samples.feed === feed)
    }

    @Test func theWorkingSampleUsesTheInMemoryStoresToo() throws {
        let context = try inMemoryContext()
        let samples = SeasignApp.debugSamples(
            feed: FeedModel(context: context), saved: SavedModel(context: context),
            showFeed: true, showSaved: false, showAI: true
        )
        let ai = try #require(samples.ai)
        #expect(ai.isDebugFrozenInMemory)
        #expect(ai.isActive)
        #expect(ai.confirmed)
        #expect(ai.provider == .anthropic)
        #expect(ai.hasKey)
        #expect(ai.usedToday == 2)
    }

    /// The fallback sends nothing, even with a key, confirmed and with Search now.
    @Test func theFallbackSendsNothing() async throws {
        let context = try inMemoryContext()
        let feed = FeedModel(context: context)
        let ai = AISearchModel.debugFallback(feed: feed, context: context)
        #expect(ai.isDebugFrozenInMemory)
        #expect(ai.sessionStatus == .present)
        ai.setProvider(.anthropic)
        try ai.saveKey(fakeKey)
        ai.setInterests("tide pools")
        #expect(ai.confirmSharing(for: .anthropic))
        await ai.searchNow()
        #expect(ai.lastSearch == nil)
        #expect(ai.problem == nil)
        #expect(ai.usedToday == 0)
    }

    /// `-debugAIConfirmation YES`: the sample is not confirmed, on Use My
    /// List, and asks the AI section to show the confirmation.
    @Test func theConfirmationSampleAsksOnce() throws {
        let context = try inMemoryContext()
        let samples = SeasignApp.debugSamples(
            feed: FeedModel(context: context), saved: SavedModel(context: context),
            showFeed: true, showSaved: false, showAI: true,
            aiAsksConfirmation: true
        )
        let ai = try #require(samples.ai)
        #expect(ai.isDebugFrozenInMemory)
        #expect(ai.debugShowsConfirmation)
        #expect(ai.asksConfirmationToTurnOn)
        #expect(ai.shownMode == .myList)
        #expect(!samples.feed.showsAI)
    }

    /// `-debugAIFromOtherPhone YES`: Let AI Search stored, nothing of this
    /// phone's own, and the line asks for a provider and a key.
    @Test func theFromOtherPhoneSampleShowsTheSetUpLine() throws {
        let context = try inMemoryContext()
        let samples = SeasignApp.debugSamples(
            feed: FeedModel(context: context), saved: SavedModel(context: context),
            showFeed: true, showSaved: false, showAI: true,
            aiFromOtherPhone: true
        )
        let ai = try #require(samples.ai)
        #expect(ai.isDebugFrozenInMemory)
        #expect(ai.mode == .aiSearch)
        #expect(ai.provider == nil)
        #expect(!ai.isActive)
        #expect(ai.setUpHereLine == AISetUpHereNotice.chooseProvider)
    }

    /// `-debugAIKeyUnreadable YES`: the key cannot be read, as a locked
    /// Keychain.
    @Test func theUnreadableKeySampleSaysTheKeyCannotBeRead() throws {
        let context = try inMemoryContext()
        let samples = SeasignApp.debugSamples(
            feed: FeedModel(context: context), saved: SavedModel(context: context),
            showFeed: true, showSaved: false, showAI: true,
            aiKeyUnreadable: true
        )
        let ai = try #require(samples.ai)
        #expect(ai.isDebugFrozenInMemory)
        #expect(ai.keyStatus == .unknown)
        #expect(ai.problem == .keyUnreadable)
        #expect(ai.precondition.message == "AI search waits until your saved key can be read.")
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
            feed: feed, saved: saved, showFeed: false, showSaved: false, showAI: false,
            savedProblem: .notesNotSaved
        )
        #expect(samples.saved !== saved)
        #expect(samples.saved.problem == .notesNotSaved)
        #expect(samples.saved.entries.isEmpty)
        #expect(samples.feed === feed && samples.ai == nil)
        #expect(SavedModel.Problem.debugNamed("notSaved") == .notSaved)
        #expect(SavedModel.Problem.debugNamed("nonsense") == nil)
        // No flag: the user's own models.
        let none = SeasignApp.debugSamples(feed: feed, saved: saved, showFeed: false, showSaved: false, showAI: false)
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

/// THE HARD RULE's "never stored, logged, cached, synced or echoed" on the
/// phone: the key is in the Keychain (here, the in-memory fake) and in the
/// `X-LLM-Key` header, and nowhere else: not in the store files on disk,
/// not in UserDefaults, not in the request body, not in any description of
/// the model or its problems. The sync payload is checked in
/// `SyncAISettingsTests.theKeyAndTheProviderNeverSync`.
@Suite(.serialized) @MainActor struct AIKeyLeakTests {
    @Test func theKeyIsNowhereButTheKeychainAndTheHeader() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "AIKeyLeakTests-\(UUID().uuidString)")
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
            let keys = InMemoryKeyStore()
            let tokens = InMemorySessionTokenStore(.sample)
            let ai = AISearchModel(
                api: stubbedDiscoverAPI(stub, session: tokens), context: context, keyStore: keys, sessionStore: tokens,
                feed: feed, now: { clock.now }, zone: { clock.zone }
            )
            ai.setProvider(.anthropic)
            try ai.saveKey(fakeKey)
            ai.setInterests("tide pools")
            ai.setDailyCap(20)
            #expect(ai.confirmSharing(for: .anthropic))
            await ai.searchNow()
            // Every answer the API can give, so every problem path runs; the
            // body echoes the key, which must not travel any further.
            for (code, retryAfter, error) in [
                (400, nil, "invalid_request"), (401, nil, "invalid_key"), (402, nil, "quota_exceeded"),
                (429, "60", "rate_limited"), (429, nil, "rate_limited"), (500, nil, "internal_error"),
                (502, nil, "provider_error"), (504, nil, "timeout"),
            ] as [(Int, String?, String)] {
                stub.answer(.init(code: code), #"{"error":"\#(error)","message":"\#(fakeKey)"}"#, retryAfter: retryAfter)
                await ai.searchNow()
                #expect(!String(describing: ai.problem as Any).contains(fakeKey))
                #expect(!(ai.problem?.message.contains(fakeKey) ?? false))
            }
            stub.fail(with: EchoingError(text: fakeKey))
            await ai.searchNow()
            let saved = SavedModel(context: context)
            for entry in feed.allEntries { saved.save(ReadingItem(entry)) }

            #expect(stub.requests.count == 10)
            #expect(stub.requests.allSatisfy { llmKeyHeader($0) == fakeKey })
            #expect(stub.requests.allSatisfy { !String(decoding: $0.body, as: UTF8.self).contains(fakeKey) })

            var dumped = ""
            dump(ai, to: &dumped, maxDepth: 6, maxItems: 5_000)
            // Positive control: the dump reaches what the model does hold.
            #expect(dumped.contains("tide pools"))
            #expect(dumped.contains("InMemoryKeyStore"))
            #expect(!dumped.contains(fakeKey))
            #expect(!String(describing: ai).contains(fakeKey))
            // Task 260 (from task 258's review): the model is signed in, and
            // its session token is in none of it either.
            #expect(ai.sessionStatus == .present)
            #expect(tokens.stored?.secret == fakeSession)
            #expect(dumped.contains("sessionStore"))
            #expect(!dumped.contains(fakeSession))
            #expect(!String(describing: ai).contains(fakeSession))
            #expect(!String(reflecting: tokens).contains(fakeSession))
            #expect(!String(describing: ai.problem as Any).contains(fakeSession))
            #expect(!String(reflecting: keys).contains(fakeKey))
            let key = try #require(APIKey(typed: fakeKey))
            #expect(String(describing: key) == "<redacted>")
            #expect(String(reflecting: key) == "<redacted>")
            var keyDump = ""
            dump(key, to: &keyDump)
            #expect(!keyDump.contains(fakeKey))

            // Every attribute of every row, read back through SwiftData.
            var rows = ""
            for settings in try context.fetch(FetchDescriptor<Settings>()) { dump(settings, to: &rows) }
            for item in try context.fetch(FetchDescriptor<FeedItem>()) { dump(item.entry, to: &rows) }
            for item in try context.fetch(FetchDescriptor<SavedItem>()) { dump(item.readingItem, to: &rows) }
            for count in try context.fetch(FetchDescriptor<SearchCount>()) { dump(count, to: &rows) }
            #expect(!rows.isEmpty)
            #expect(!rows.contains(fakeKey))
        }

        // The SQLite files themselves, with their side files.
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))
        #expect(names.contains("default.store"))
        let needle = Data(fakeKey.utf8)
        for name in names {
            let data = try Data(contentsOf: directory.appending(path: name))
            #expect(data.range(of: needle) == nil, "the key is in \(name)")
            #expect(data.range(of: fakeKey.data(using: .utf16LittleEndian)!) == nil, "the key is in \(name)")
        }

        // Nothing in UserDefaults.
        let defaults = UserDefaults.standard.dictionaryRepresentation()
        #expect(!String(describing: defaults).contains(fakeKey))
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

/// Each provider's key in the real Keychain, under a service of the tests'
/// own so the app's items are never touched: one item per provider, this
/// device only, never synchronisable.
@Suite(.serialized) struct KeychainKeyStoreTests {
    private let store = KeychainKeyStore(service: "seasign.tests.llm-api-key")

    private func clean() {
        for provider in AIKeyProvider.allCases { try? store.delete(provider) }
    }

    @Test func savesReadsReplacesAndDeletesPerProvider() throws {
        clean()
        defer { clean() }
        #expect(try store.read(.anthropic) == nil)
        #expect(try store.read(.openai) == nil)
        let first = try #require(APIKey(typed: fakeKey))
        let second = try #require(APIKey(typed: "other-fake-key-not-real-0000"))
        try store.save(first, for: .anthropic)
        #expect(try store.read(.anthropic) == first)
        #expect(try store.read(.openai) == nil)
        try store.save(second, for: .openai)
        #expect(try store.read(.anthropic) == first)
        #expect(try store.read(.openai) == second)
        try store.save(second, for: .anthropic)
        #expect(try store.read(.anthropic) == second)
        try store.delete(.anthropic)
        #expect(try store.read(.anthropic) == nil)
        #expect(try store.read(.openai) == second)
        // Deleting when there is nothing is fine.
        try store.delete(.anthropic)
    }

    /// This device only, after the first unlock, not synchronisable: never
    /// in iCloud Keychain, never moved to another phone by a backup.
    @Test func eachKeyIsAThisDeviceOnlyItemThatNeverSynchronises() throws {
        clean()
        defer { clean() }
        for provider in AIKeyProvider.allCases {
            try store.save(try #require(APIKey(typed: fakeKey)), for: provider)
            let attributes = try #require(try store.storedAttributes(provider))
            #expect(attributes.accessible == (kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String))
            #expect(!attributes.synchronizable)
        }
    }

    /// The app's own names: the old service, one account per provider,
    /// never the old key's `default`, and not the session token's service.
    @Test func theAppsNames() {
        #expect(KeychainKeyStore().service == "seasign.llm-api-key")
        #expect(KeychainKeyStore.service == LegacyLLMKey.service)
        #expect(AIKeyProvider.allCases.map(KeychainKeyStore.account) == ["anthropic", "openai"])
        #expect(!AIKeyProvider.allCases.map(KeychainKeyStore.account).contains(LegacyLLMKey.account))
        #expect(KeychainKeyStore().service != KeychainSessionTokenStore().service)
        #expect(KeychainKeyStore().service != KeychainGoogleTokenStore().service)
    }

    /// Something stored that is not a key reads as unreadable, not as no key.
    @Test func somethingThatIsNotAKeyIsUnreadable() throws {
        clean()
        defer { clean() }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: store.service,
            kSecAttrAccount as String: "openai",
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            kSecValueData as String: Data("short".utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        try #require(SecItemAdd(query as CFDictionary, nil) == errSecSuccess)
        #expect(throws: KeychainFailure.self) { try store.read(.openai) }
    }
}

/// The single LLM key the builds before 2026-11-27 stored (account
/// `default`) is deleted once, and nothing else in the Keychain is touched:
/// not the keys stored per provider since task 258.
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

    /// A key the person adds now, under its provider's account, is never
    /// matched by the removal, whenever it runs: before the flag is set, on
    /// a phone whose Keychain could not be changed at the first launch.
    @Test func aKeyAddedNowIsNeverRemoved() throws {
        let defaults = try #require(UserDefaults(suiteName: "LegacyLLMKeyTests-\(UUID().uuidString)"))
        let store = KeychainKeyStore(service: service)
        defer {
            remove(service: service)
            for provider in AIKeyProvider.allCases { try? store.delete(provider) }
        }
        try put("test-key-not-real-0000", service: service)
        let key = try #require(APIKey(typed: fakeKey))
        for provider in AIKeyProvider.allCases { try store.save(key, for: provider) }

        #expect(LegacyLLMKey.removeOnce(defaults: defaults, service: service))
        #expect(!exists(service: service))
        for provider in AIKeyProvider.allCases {
            #expect(try store.read(provider) == key)
        }
        // Run again with the flag cleared, as on a fresh launch: still kept.
        defaults.removeObject(forKey: LegacyLLMKey.doneKey)
        #expect(LegacyLLMKey.removeOnce(defaults: defaults, service: service))
        for provider in AIKeyProvider.allCases {
            #expect(try store.read(provider) == key)
        }
    }

    /// The app's own query names the app's service and account.
    @Test func theAppDeletesTheOldServiceOnly() {
        #expect(LegacyLLMKey.service == "seasign.llm-api-key")
        #expect(LegacyLLMKey.account == "default")
    }
}
