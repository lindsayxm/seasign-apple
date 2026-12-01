import Foundation
import SwiftData
import Testing

@testable import Seasign

// Task 247: the AI mode and the interests sync as two more settings
// (`aiMode`, `aiInterests`; the API side is task 244), and THE HARD RULE
// holds: a pulled `ai_search` only sets the stored choice. It never starts a
// search, never gives the one-time confirmation (not synced), and never
// brings the provider or the key (this phone's own since task 258), nor
// loosens the session check. Each phone below is a `SyncTestPhone`
// over `SyncFakeServer`, with a real `AISearchModel` on its store wired by
// the app's own `SeasignApp.wireSync`; `stub.count` is every
// `POST /v1/discover` that phone sent.

private func ms(_ date: Date) -> Int { SyncTime.ms(date) }

/// A phone with its AI search model, as the app wires them.
@MainActor
private final class AIPhone {
    let phone: SyncTestPhone
    let ai: AISearchModel
    let feed: FeedModel
    let stub = DiscoverStub()
    let keys: InMemoryKeyStore
    let harness: AccountHarness

    /// `providerChosen`: Anthropic chosen on this phone. `confirmed`: its
    /// one-time confirmation already stored on this phone (set in the store,
    /// so a phone that could not confirm today, a signed-out one, is tested
    /// at its most permissive). `hasKey`: a fake Anthropic key in this
    /// phone's (in-memory) Keychain. `signedIn`: a session token is stored.
    init(
        server: SyncFakeServer, clock: SyncTestClock, signedIn: Bool = true, confirmed: Bool = false,
        providerChosen: Bool = true, hasKey: Bool = true
    ) throws {
        phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        if providerChosen {
            phone.settings().aiProviderRaw = AIKeyProvider.anthropic.rawValue
        }
        if confirmed {
            phone.settings().aiConfirmedProvidersRaw = AIKeyProvider.anthropic.rawValue
        }
        try phone.context.save()
        keys = InMemoryKeyStore(hasKey ? [.anthropic: APIKey(typed: fakeKey)!] : [:])
        feed = FeedModel(api: stubbedFeedAPI(FeedStub()), context: phone.context, now: { clock.now })
        ai = AISearchModel(
            api: stubbedDiscoverAPI(stub),
            context: phone.context,
            keyStore: keys,
            sessionStore: InMemorySessionTokenStore(signedIn ? .sample : nil),
            feed: feed,
            now: { clock.now },
            zone: { TimeZone(identifier: "UTC")! }
        )
        // The scene is active, so the automatic path is really tried.
        ai.setAppActive(true)
        harness = AccountHarness(token: SessionToken("ai-sync-session-not-real-\(UUID().uuidString.prefix(8))"))
        SeasignApp.wireSync(phone.engine, account: harness.account, models: SeasignApp.SyncedModels(
            today: TodayModel(context: phone.context),
            lists: ListsModel(context: phone.context),
            events: EventsModel(context: phone.context, timeZone: { TimeZone(identifier: "UTC")! }),
            feed: feed,
            saved: SavedModel(context: phone.context),
            ai: ai
        ))
    }

    func sync() async { await phone.sync() }
    var settings: Settings { phone.settings() }
    func mark(_ key: SyncSettingKey) -> SyncMark? { phone.marks().first { $0.table == SyncMark.settingsTable && $0.rowID == key.rawValue } }
}

/// 8000 UTF-16 units: the interests' cap.
private let atCap = String(repeating: "a, ", count: 2666) + "ab"

@Suite(.serialized) @MainActor struct SyncAISettingsTests {
    let server = SyncFakeServer()
    let clock = SyncTestClock()

    private func serverValue(_ key: String) -> String? { server.setting(key)?.value as? String }
    private func pushedSettings() -> [[String: Any]] { server.pushes("/v1/sync/settings").compactMap(\.json) }

    // MARK: Both ways, per key

    @Test func bothKeysSyncBothWaysAndReachTheModel() async throws {
        let first = try AIPhone(server: server, clock: clock, confirmed: true)
        first.ai.setInterests("tide pools, lake ice")
        #expect(first.ai.setMode(.aiSearch))
        #expect(first.settings.aiInterestsChangedAt == clock.now)
        #expect(first.settings.aiModeChangedAt == clock.now)
        await first.sync()
        #expect(serverValue("aiInterests") == "tide pools, lake ice")
        #expect(serverValue("aiMode") == "ai_search")
        #expect(server.setting("aiMode")?.updatedAt == first.settings.aiModeChangedAt.map(ms))

        let second = try AIPhone(server: server, clock: clock, confirmed: true)
        #expect(second.ai.mode == .myList)
        await second.sync()
        #expect(second.settings.aiModeRaw == "ai_search")
        #expect(second.settings.aiInterestsText == "tide pools, lake ice")
        // The model on screen follows at once (`SyncChanges.ai`).
        #expect(second.ai.mode == .aiSearch)
        #expect(second.ai.interestsText == "tide pools, lake ice")
        // Taking them sent no search (the positive control is below).
        #expect(second.stub.count == 0)

        // The second phone changes the interests later: they reach the first.
        clock.advance(60)
        second.ai.setInterests("comets")
        await second.sync()
        await first.sync()
        #expect(first.ai.interestsText == "comets")
        #expect(first.ai.mode == .aiSearch)
        // And back: the first turns AI search off.
        clock.advance(60)
        #expect(first.ai.setMode(.myList))
        await first.sync()
        await second.sync()
        #expect(second.ai.mode == .myList)
        #expect(second.settings.aiModeRaw == "my_list")
        #expect(second.ai.interestsText == "comets")
        #expect(first.stub.count == 0 && second.stub.count == 0)
    }

    @Test func eachKeyKeepsItsOwnLaterChange() async throws {
        let first = try AIPhone(server: server, clock: clock, confirmed: true)
        let second = try AIPhone(server: server, clock: clock, confirmed: true)
        first.ai.setInterests("tide pools")
        await first.sync()
        await second.sync()
        #expect(second.ai.interestsText == "tide pools")

        // Offline: the first turns AI on, then the second changes the
        // interests, then the first changes them too (latest), then the
        // second turns AI off (latest).
        clock.advance(10)
        #expect(first.ai.setMode(.aiSearch))
        clock.advance(10)
        second.ai.setInterests("comets")
        clock.advance(10)
        first.ai.setInterests("lake ice")
        clock.advance(10)
        #expect(second.ai.setMode(.aiSearch))
        #expect(second.ai.setMode(.myList))
        // The second pushes first: its interests are older than the first's.
        await second.sync()
        await first.sync()
        await second.sync()
        #expect(serverValue("aiInterests") == "lake ice")
        #expect(serverValue("aiMode") == "my_list")
        for phone in [first, second] {
            #expect(phone.ai.interestsText == "lake ice")
            #expect(phone.ai.mode == .myList)
        }
        // An older change than the server's is stale and never overwrites it.
        let stale = try AIPhone(server: server, clock: clock, confirmed: true)
        stale.settings.aiInterestsText = "very old"
        stale.settings.aiInterestsChangedAt = clock.now.addingTimeInterval(-3600)
        try stale.phone.context.save()
        await stale.sync()
        #expect(serverValue("aiInterests") == "lake ice")
        #expect(stale.settings.aiInterestsText == "lake ice")
    }

    @Test func aFreshPhonesDefaultsNeverWin() async throws {
        let fresh = try AIPhone(server: server, clock: clock)
        await fresh.sync()
        // A fresh install pushes its defaults at the starter time, except
        // empty interests, which it never pushes (task 241 item (h); was
        // "" at the starter time).
        #expect(serverValue("aiMode") == "my_list")
        #expect(serverValue("aiInterests") == nil)

        let chosen = try AIPhone(server: server, clock: clock, confirmed: true)
        chosen.ai.setInterests("tide pools")
        #expect(chosen.ai.setMode(.aiSearch))
        await chosen.sync()
        #expect(serverValue("aiInterests") == "tide pools")
        await fresh.sync()
        #expect(fresh.settings.aiInterestsText == "tide pools")
        #expect(fresh.settings.aiModeRaw == "ai_search")
    }

    @Test func theSettersStampAndLaunchRulesDoNot() throws {
        let phone = try AIPhone(server: server, clock: clock, confirmed: true)
        phone.ai.setInterests("tide pools")
        #expect(phone.settings.aiInterestsChangedAt == clock.now)
        #expect(phone.settings.aiModeChangedAt == nil)
        clock.advance(5)
        #expect(phone.ai.setMode(.aiSearch))
        #expect(phone.settings.aiModeChangedAt == clock.now)
        // No interest left: the person's change takes AI off, stamped too.
        clock.advance(5)
        phone.ai.setInterests(" , ")
        #expect(phone.settings.aiModeRaw == "my_list")
        #expect(phone.settings.aiModeChangedAt == clock.now)
        #expect(phone.settings.aiInterestsChangedAt == clock.now)
        // A launch reading Let AI Search with no interest writes Use My List
        // without a change time: not the person's change.
        let before = phone.settings.aiModeChangedAt
        phone.settings.aiModeRaw = "ai_search"
        try phone.phone.context.save()
        let relaunched = AISearchModel(context: phone.phone.context, keyStore: phone.keys, sessionStore: InMemorySessionTokenStore(.sample), feed: phone.feed, now: { clock.now })
        #expect(relaunched.mode == .myList)
        #expect(phone.settings.aiModeRaw == "my_list")
        #expect(phone.settings.aiModeChangedAt == before)
    }

    // MARK: Text

    @Test func theTypedTextIsKeptAndOnlyACleanCopyTravels() async throws {
        let first = try AIPhone(server: server, clock: clock)
        // A zero-width space the server's rule refuses, and a line break it allows.
        let typed = "tide\u{200B} pools,\nlake ice"
        first.ai.setInterests(typed)
        await first.sync()
        #expect(serverValue("aiInterests") == "tide pools,\nlake ice")
        // The echo of its own push leaves the person's text as typed.
        await first.sync()
        clock.advance(120)
        await first.sync()
        #expect(first.settings.aiInterestsText == typed)
        #expect(first.ai.interestsText == typed)
        // A second phone gets the cleaned copy.
        let second = try AIPhone(server: server, clock: clock)
        await second.sync()
        #expect(second.settings.aiInterestsText == "tide pools,\nlake ice")
    }

    @Test func interestsOverTheCapAreHeldNeverCutAndTold() async throws {
        let phone = try AIPhone(server: server, clock: clock)
        phone.ai.setInterests("tide pools")
        await phone.sync()
        #expect(serverValue("aiInterests") == "tide pools")

        clock.advance(60)
        let long = atCap + "c"
        #expect(long.utf16.count == 8001)
        phone.ai.setInterests(long)
        SkyStore(context: phone.phone.context).setZip("10001", now: clock.now)
        server.clearRequests()
        await phone.sync()
        // Held: not sent, not cut, and told; the zip still went.
        #expect(serverValue("aiInterests") == "tide pools")
        #expect(serverValue("zip") == "10001")
        #expect(pushedSettings().allSatisfy { $0["aiInterests"] == nil })
        #expect(phone.settings.aiInterestsText == long)
        #expect(phone.ai.interestsText == long)
        #expect(phone.mark(.aiInterests)?.hold == .tooLong)
        #expect(phone.phone.engine.interestsTooLong)
        // Not sent again while unchanged, and the server's older text is
        // not taken over it.
        server.clearRequests()
        clock.advance(120)
        await phone.sync()
        #expect(pushedSettings().isEmpty)
        #expect(phone.settings.aiInterestsText == long)

        // 8001 units whose cleaned copy is 8000 travel (only the copy is cleaned).
        clock.advance(60)
        let hidden = atCap + "\u{200B}"
        phone.ai.setInterests(hidden)
        await phone.sync()
        #expect(serverValue("aiInterests") == atCap)
        #expect(phone.settings.aiInterestsText == hidden)
        #expect(!phone.phone.engine.interestsTooLong)
    }

    // MARK: The server cannot read or store the interests

    @Test func interestsTheServerCannotReadAreKeptAndNotPushedForIt() async throws {
        let phone = try AIPhone(server: server, clock: clock)
        phone.ai.setInterests("tide pools")
        await phone.sync()
        let markBefore = phone.mark(.aiInterests)?.serverUpdatedAt
        #expect(markBefore != nil)

        server.interestsKeyMissing = true
        server.clearRequests()
        clock.advance(120)
        await phone.sync()
        #expect(phone.settings.aiInterestsText == "tide pools")
        #expect(phone.mark(.aiInterests)?.serverUpdatedAt == markBefore)
        #expect(phone.mark(.aiInterests)?.hold == nil)
        #expect(pushedSettings().allSatisfy { $0["aiInterests"] == nil })
        #expect(!phone.phone.engine.hasLocalChanges())
        // A second phone that never synced them keeps its own.
        let second = try AIPhone(server: server, clock: clock)
        second.ai.setInterests("comets")
        server.interestsKeyMissing = true
        await second.sync()
        #expect(second.settings.aiInterestsText == "comets")
    }

    @Test func aServerThatCannotStoreTheInterestsStillTakesTheRest() async throws {
        let phone = try AIPhone(server: server, clock: clock)
        await phone.sync()
        server.interestsKeyMissing = true
        clock.advance(60)
        phone.ai.setInterests("tide pools")
        SkyStore(context: phone.phone.context).setZip("10001", now: clock.now)
        _ = phone.phone.addItem("Buy milk")
        await phone.sync()
        // The 503 was for the interests: the zip and the list item went.
        #expect(serverValue("zip") == "10001")
        #expect(server.live(.listItems).values.contains { $0.values["title"] as? String == "Buy milk" })
        // The fresh phone's empty interests at the starter time were never
        // pushed (task 241 item (h)).
        #expect(serverValue("aiInterests") == nil)
        // Still waiting, on their own wait: the engine does not back off
        // the rest (task 241 item (h); was retryAt != nil).
        #expect(phone.phone.engine.interestsRetryAt != nil)
        #expect(phone.phone.engine.retryAt == nil)
        #expect(phone.settings.aiInterestsText == "tide pools")

        server.interestsKeyMissing = false
        clock.advance(3600)
        await phone.sync()
        #expect(serverValue("aiInterests") == "tide pools")
        #expect(!phone.phone.engine.hasLocalChanges())
    }

    /// Task 241 item (h), the review's probe rvKeyMissingThrottlesAllSyncForAFreshPhone:
    /// a fresh phone (empty interests at the starter time) and a server
    /// with no key for them. The empty interests are never pushed, nothing
    /// backs off, and a list item goes at once.
    @Test func aFreshPhoneWithTheInterestsKeyMissingSendsTheRestAtOnce() async throws {
        server.interestsKeyMissing = true
        let phone = try AIPhone(server: server, clock: clock)
        await phone.sync()
        #expect(phone.phone.engine.retryAt == nil)
        _ = phone.phone.addItem("Buy milk")
        await phone.sync()
        #expect(server.live(.listItems).values.contains { $0.values["title"] as? String == "Buy milk" })
        #expect(pushedSettings().allSatisfy { $0["aiInterests"] == nil })
        #expect(!phone.phone.engine.hasLocalChanges())
    }

    /// Item (h): interests the server cannot store wait on their own,
    /// doubling, and hold nothing else back; once the key is back they go.
    @Test func interestsTheServerCannotStoreWaitAloneAndHoldNothingBack() async throws {
        let phone = try AIPhone(server: server, clock: clock)
        await phone.sync()
        server.interestsKeyMissing = true
        clock.advance(60)
        phone.ai.setInterests("tide pools")
        await phone.sync()
        #expect(phone.phone.engine.retryAt == nil)
        #expect(phone.phone.engine.interestsRetryAt != nil)
        _ = phone.phone.addItem("Buy milk")
        await phone.sync()
        #expect(server.live(.listItems).values.contains { $0.values["title"] as? String == "Buy milk" })
        server.clearRequests()
        for _ in 0..<10 {
            clock.advance(120)
            await phone.sync()
        }
        let tries = pushedSettings().filter { $0["aiInterests"] != nil }.count
        #expect(tries >= 1 && tries <= 6, "tries: \(tries)")
        #expect(phone.phone.engine.retryAt == nil)
        server.interestsKeyMissing = false
        clock.advance(3600)
        await phone.sync()
        #expect(serverValue("aiInterests") == "tide pools")
        #expect(phone.phone.engine.interestsRetryAt == nil)
        #expect(!phone.phone.engine.hasLocalChanges())
    }

    /// Item (g), the review's probe rvUpgradeOrderStaleStoreAfterANewerEdit:
    /// a store from before 247 with interests chosen long ago, opened after
    /// another phone set newer ones. The stamp (starter + 1 ms) beats a
    /// fresh phone's defaults but never that real edit.
    @Test func aChoiceStampedAtTheUpgradeNeverBeatsANewerEditElsewhere() async throws {
        let a = try AIPhone(server: server, clock: clock, confirmed: true)
        a.ai.setInterests("comets")
        await a.sync()
        #expect(serverValue("aiInterests") == "comets")
        let files = try TemporaryStore()
        defer { files.remove() }
        do {
            let user: [any PersistentModel.Type] = SeasignSchema.userModels.map {
                ObjectIdentifier($0) == ObjectIdentifier(Settings.self) ? Task247BeforeSchema.Settings.self : $0
            }
            let old = try ModelContainer(
                for: Schema(user + SeasignSchema.cacheModels),
                configurations: [
                    ModelConfiguration("user", schema: Schema(user), url: files.files.user),
                    ModelConfiguration("cache", schema: Schema(SeasignSchema.cacheModels), url: files.files.cache),
                ]
            )
            let context = ModelContext(old)
            let settings = Task247BeforeSchema.Settings(zip: "10001")
            settings.aiInterestsText = "tide pools (old)"
            context.insert(settings)
            context.insert(StoreMigration(name: SyncRekey.onceName, doneAt: clock.now))
            try context.save()
        }
        clock.advance(3600)
        let opened = try StarterContent.open(files.files, now: clock.now)
        let b = try SyncTestPhone(server: server, clock: clock, seeded: false, store: opened.container)
        await b.sync()
        await a.sync()
        #expect(serverValue("aiInterests") == "comets", "the stale pre-247 text overwrote the newer edit")
        #expect(b.settings().aiInterestsText == "comets")
    }

    /// A 400 to a push carrying the interests: the rest goes again without
    /// them; when it is taken, the 400 was theirs and they are held (not
    /// resent until changed), the person's text kept.
    @Test func aRefusedPushHoldsTheInterestsOnlyWhenTheRestWentWithoutThem() async throws {
        let phone = try AIPhone(server: server, clock: clock)
        phone.ai.setInterests("tide pools")
        await phone.sync()
        clock.advance(60)
        phone.ai.setInterests("comets")
        SkyStore(context: phone.phone.context).setZip("10001", now: clock.now)
        server.failNext(400, path: "/v1/sync/settings")
        await phone.sync()
        #expect(serverValue("zip") == "10001")
        #expect(serverValue("aiInterests") == "tide pools")
        #expect(phone.mark(.aiInterests)?.hold == .refused)
        #expect(phone.settings.aiInterestsText == "comets")
        server.clearRequests()
        clock.advance(120)
        await phone.sync()
        #expect(pushedSettings().allSatisfy { $0["aiInterests"] == nil })
        #expect(phone.settings.aiInterestsText == "comets")
        // A change releases the hold.
        clock.advance(60)
        phone.ai.setInterests("comets, lake ice")
        await phone.sync()
        #expect(serverValue("aiInterests") == "comets, lake ice")
    }

    /// A 400, then a 503 for the rest: nothing proves the interests were at
    /// fault, so they are not held and go next time.
    @Test func aRefusedPushWhoseRetryFailsHoldsNothing() async throws {
        let phone = try AIPhone(server: server, clock: clock)
        phone.ai.setInterests("tide pools")
        await phone.sync()
        clock.advance(60)
        phone.ai.setInterests("comets")
        SkyStore(context: phone.phone.context).setZip("10001", now: clock.now)
        server.failNext(400, path: "/v1/sync/settings")
        server.failNext(503, path: "/v1/sync/settings")
        await phone.sync()
        #expect(phone.mark(.aiInterests)?.hold == nil)
        #expect(phone.mark(.zip)?.hold == nil)
        #expect(phone.phone.engine.hasLocalChanges())
        clock.advance(3600)
        await phone.sync()
        #expect(serverValue("aiInterests") == "comets")
        #expect(serverValue("zip") == "10001")
    }

    // MARK: Let AI Search before the interests

    /// The other path to Use My List: Let AI Search is held here with
    /// interests, then the account's interests are cleared at a later time
    /// while its mode stays Let AI Search. The model reads Use My List, the
    /// mode keeps the server's time, and nothing is pushed over the account.
    @Test func interestsClearedElsewhereReadAsMyListAndAreNeverPushedBack() async throws {
        server.writeSetting("aiInterests", "tide pools", updatedAt: ms(clock.now))
        server.writeSetting("aiMode", "ai_search", updatedAt: ms(clock.now))
        let modeTime = server.setting("aiMode")?.updatedAt
        let phone = try AIPhone(server: server, clock: clock, confirmed: true)
        await phone.sync()
        #expect(phone.ai.mode == .aiSearch)
        clock.advance(60)
        server.writeSetting("aiInterests", "", updatedAt: ms(clock.now))
        await phone.sync()
        await phone.sync()
        #expect(phone.ai.mode == .myList)
        #expect(!phone.ai.isActive)
        #expect(phone.settings.aiModeChangedAt.map(ms) == modeTime)
        #expect(serverValue("aiMode") == "ai_search")
        #expect(server.setting("aiMode")?.updatedAt == modeTime)
        #expect(pushedSettings().allSatisfy { (($0["aiMode"] as? [String: Any])?["updatedAt"] as? Int ?? SyncTime.starter) == SyncTime.starter })
        #expect(phone.stub.count == 0)
    }

    @Test func aPulledAISearchWithNoInterestReadsAsMyListAndIsNeverPushedBack() async throws {
        // Another phone's choice reached the server, but not (yet) its
        // interests.
        server.writeSetting("aiMode", "ai_search", updatedAt: ms(clock.now))
        let phone = try AIPhone(server: server, clock: clock, confirmed: true)
        await phone.sync()
        // nil is Use My List.
        #expect((phone.settings.aiModeRaw ?? "my_list") == "my_list")
        #expect(phone.ai.mode == .myList)
        #expect(phone.settings.aiModeChangedAt.map(ms) == server.setting("aiMode")?.updatedAt)
        #expect(serverValue("aiMode") == "ai_search")
        await phone.sync()
        #expect(serverValue("aiMode") == "ai_search")
        // Only the fresh default ever went up, at the starter time: the
        // reading as Use My List is never pushed with a time of its own.
        #expect(pushedSettings().allSatisfy { (($0["aiMode"] as? [String: Any])?["updatedAt"] as? Int ?? SyncTime.starter) == SyncTime.starter })

        // The interests arrive later: the account's choice applies.
        clock.advance(60)
        server.writeSetting("aiInterests", "tide pools", updatedAt: ms(clock.now))
        await phone.sync()
        #expect(phone.settings.aiInterestsText == "tide pools")
        #expect(phone.settings.aiModeRaw == "ai_search")
        #expect(phone.ai.mode == .aiSearch)
        #expect(serverValue("aiMode") == "ai_search")
        // Taking it sent nothing.
        #expect(phone.stub.count == 0)
    }

    @Test func modeAndInterestsPulledTogetherApplyTheInterestsFirst() async throws {
        server.writeSetting("aiInterests", "tide pools", updatedAt: ms(clock.now))
        server.writeSetting("aiMode", "ai_search", updatedAt: ms(clock.now))
        let phone = try AIPhone(server: server, clock: clock, confirmed: true)
        await phone.sync()
        #expect(phone.settings.aiModeRaw == "ai_search")
        #expect(phone.ai.mode == .aiSearch)
        #expect(phone.ai.interestsText == "tide pools")
    }

    // MARK: THE HARD RULE

    /// A phone whose AI search has no session that pulls `ai_search` and
    /// interests sends no search: not during the sync, not on an automatic
    /// refresh, not on Search now. Confirmed in the store (most permissive).
    @Test func aPhoneWithoutASessionThatPullsAISearchSendsNoSearch() async throws {
        server.writeSetting("aiInterests", "tide pools", updatedAt: ms(clock.now))
        server.writeSetting("aiMode", "ai_search", updatedAt: ms(clock.now))
        let phone = try AIPhone(server: server, clock: clock, signedIn: false, confirmed: true)
        await phone.sync()
        #expect(phone.settings.aiModeRaw == "ai_search")
        #expect(phone.ai.mode == .aiSearch)
        #expect(phone.stub.count == 0)
        #expect(!phone.ai.isActive)
        #expect(phone.ai.shownMode == .myList)
        #expect(!phone.feed.showsAI)
        #expect(!phone.ai.canSearchNow)
        await phone.ai.refreshIfDue()
        await phone.ai.searchNow()
        await phone.sync()
        await phone.ai.refreshIfDue()
        #expect(phone.stub.count == 0)
        // The pill cannot move either.
        #expect(!phone.ai.setMode(.aiSearch))
    }

    /// Signed in, interests pulled, but this phone never confirmed:
    /// it behaves exactly as an unconfirmed phone with Let AI Search stored.
    /// The pill shows Use My List, AI-found items stay hidden, Search now is
    /// off, nothing is sent; moving the pill asks the confirmation.
    @Test func anUnconfirmedPhoneThatPullsAISearchSendsNothingAndStillAsks() async throws {
        server.writeSetting("aiInterests", "tide pools", updatedAt: ms(clock.now))
        server.writeSetting("aiMode", "ai_search", updatedAt: ms(clock.now))
        let phone = try AIPhone(server: server, clock: clock, confirmed: false)
        await phone.sync()
        #expect(phone.settings.aiModeRaw == "ai_search")
        #expect(phone.settings.aiConfirmedProvidersRaw == nil)
        #expect(phone.ai.mode == .aiSearch)
        #expect(!phone.ai.confirmed)
        #expect(phone.ai.precondition == .ready)
        #expect(phone.ai.precondition.message == nil)
        #expect(phone.ai.shownMode == .myList)
        #expect(!phone.ai.isActive)
        #expect(!phone.feed.showsAI)
        #expect(phone.ai.asksConfirmationToTurnOn)
        #expect(!phone.ai.canSearchNow)
        await phone.ai.refreshIfDue()
        await phone.ai.searchNow()
        #expect(phone.stub.count == 0)
        // Moving the pill is refused until the person confirms on this phone.
        #expect(!phone.ai.setMode(.aiSearch))
        #expect(phone.stub.count == 0)
        // The confirmation itself never travels.
        #expect(server.requests.allSatisfy { !String(decoding: $0.body, as: UTF8.self).contains("aiSharingConfirmed") })
    }

    /// The positive control: the same pull on a confirmed, signed-in phone
    /// sends nothing by itself, and the next automatic refresh sends
    /// one search, so the counts above can catch a search.
    @Test func aConfirmedAIPhoneSearchesOnlyWhenTheAppAsks() async throws {
        server.writeSetting("aiInterests", "tide pools", updatedAt: ms(clock.now))
        server.writeSetting("aiMode", "ai_search", updatedAt: ms(clock.now))
        let phone = try AIPhone(server: server, clock: clock, confirmed: true)
        await phone.sync()
        #expect(phone.stub.count == 0)
        #expect(phone.ai.isActive)
        await phone.ai.refreshIfDue()
        #expect(phone.stub.count == 1)
    }

    /// Task 258: a signed-in phone that pulls Let AI Search but has no
    /// provider chosen, or no key for it, sends nothing, shows Use My List
    /// and says what to do here; the stored choice is not written back.
    @Test(arguments: [false, true])
    func aPhoneWithoutItsOwnProviderOrKeySendsNothingAndSaysWhatToDo(providerChosen: Bool) async throws {
        server.writeSetting("aiInterests", "tide pools", updatedAt: ms(clock.now))
        server.writeSetting("aiMode", "ai_search", updatedAt: ms(clock.now))
        let modeTime = server.setting("aiMode")?.updatedAt
        let phone = try AIPhone(server: server, clock: clock, confirmed: true, providerChosen: providerChosen, hasKey: false)
        await phone.sync()
        #expect(phone.ai.mode == .aiSearch)
        #expect(phone.ai.shownMode == .myList)
        #expect(!phone.ai.isActive)
        #expect(!phone.feed.showsAI)
        #expect(!phone.ai.canSearchNow)
        #expect(phone.ai.setUpHereLine == (providerChosen ? AISetUpHereNotice.addKey : AISetUpHereNotice.chooseProvider))
        await phone.ai.refreshIfDue()
        await phone.ai.searchNow()
        // A tap on Use My List, already shown, writes nothing.
        #expect(phone.ai.setMode(.myList))
        await phone.sync()
        #expect(phone.stub.count == 0)
        #expect(phone.settings.aiModeRaw == "ai_search")
        #expect(serverValue("aiMode") == "ai_search")
        #expect(server.setting("aiMode")?.updatedAt == modeTime)
    }

    /// The key and the provider never travel: choosing a provider and saving
    /// a key push nothing, and no sync request holds either.
    @Test func theKeyAndTheProviderNeverSync() async throws {
        let phone = try AIPhone(server: server, clock: clock, confirmed: true, providerChosen: false, hasKey: false)
        phone.ai.setInterests("tide pools")
        await phone.sync()
        let before = server.requests.count
        phone.ai.setProvider(.openai)
        try phone.ai.saveKey(fakeKey)
        #expect(phone.keys.holds(.openai))
        _ = phone.ai.confirmSharing(for: .openai)
        // Positive control: the person's change of mode after the
        // confirmation was pushed, so the bodies below are real pushes.
        phone.ai.setMode(.myList)
        await phone.sync()
        #expect(server.requests.count > before)
        #expect(pushedSettings().contains { ($0["aiMode"] as? [String: Any])?["value"] as? String == "my_list" })
        for request in server.requests {
            let body = String(decoding: request.body, as: UTF8.self)
            #expect(!body.contains(fakeKey))
            #expect(!body.contains("aiProvider"))
            #expect(!body.contains("openai"))
            #expect(!body.contains("aiConfirmedProviders"))
            #expect(!request.query.contains(fakeKey))
            #expect(!request.path.contains(fakeKey))
        }
    }

    // MARK: Transport

    @Test func pagesAndSettingsCarryTheNewFields() async throws {
        server.epoch = "1796000000000"
        let api = SeasignAPI(serverURL: URL(string: "https://sync.test")!, transport: server, keyNeedsHTTPS: true, session: InMemorySessionTokenStore(SessionToken(SyncFakeServer.token)))
        let reset = try await api.pull(.listItems, cursor: "999").get()
        #expect(reset.reset && reset.resetReason == "restored" && reset.epoch == "1796000000000")
        let page = try await api.pull(.listItems, cursor: "0").get()
        #expect(!page.reset && page.resetReason == nil && page.epoch == "1796000000000")
        server.writeSetting("aiInterests", "tide pools", updatedAt: ms(clock.now))
        server.interestsKeyMissing = true
        let settings = try await api.pullSettings().get()
        #expect(settings.epoch == "1796000000000")
        #expect(settings.unreadable == [.aiInterests])
        #expect(settings.settings[.aiInterests] == nil)
    }

    // MARK: Store migration

    /// The store as it was before task 247 (`Settings` without the two change
    /// times; the task 237 one-time migration already done), on real files:
    /// it opens with everything kept, and a mode and interests chosen before
    /// they synced are stamped once, at the migration, so a new phone's
    /// defaults never win over them.
    @Test func aStoreFromBefore247OpensAndStampsChosenAISettingsOnce() async throws {
        let files = try TemporaryStore()
        defer { files.remove() }
        let then = Date(timeIntervalSince1970: 1_795_000_000)
        do {
            let user: [any PersistentModel.Type] = SeasignSchema.userModels.map {
                ObjectIdentifier($0) == ObjectIdentifier(Settings.self) ? Task247BeforeSchema.Settings.self : $0
            }
            let old = try ModelContainer(
                for: Schema(user + SeasignSchema.cacheModels),
                configurations: [
                    ModelConfiguration("user", schema: Schema(user), url: files.files.user),
                    ModelConfiguration("cache", schema: Schema(SeasignSchema.cacheModels), url: files.files.cache),
                ]
            )
            let context = ModelContext(old)
            let settings = Task247BeforeSchema.Settings(zip: "10001")
            settings.aiModeRaw = "ai_search"
            settings.aiInterestsText = "tide pools"
            settings.aiSharingConfirmed = true
            settings.zipChangedAt = then
            context.insert(settings)
            context.insert(StoreMigration(name: SyncRekey.onceName, doneAt: then))
            try context.save()
        }
        let now = clock.now
        do {
            let opened = try StarterContent.open(files.files, now: now)
            let settings = try #require(try ModelContext(opened.container).fetch(FetchDescriptor<Settings>()).first)
            #expect(settings.zip == "10001" && settings.zipChangedAt == then)
            #expect(settings.aiModeRaw == "ai_search" && settings.aiInterestsText == "tide pools" && settings.aiSharingConfirmed == true)
            // Task 241 item (g): starter + 1 ms (was `now`), so a fresh
            // phone's defaults lose but a real edit elsewhere wins.
            #expect(settings.aiModeChangedAt == SyncTime.date(SyncTime.starter + 1))
            #expect(settings.aiInterestsChangedAt == SyncTime.date(SyncTime.starter + 1))
        }
        // Once: a later launch stamps nothing again.
        let reopened = try StarterContent.open(files.files, now: now.addingTimeInterval(3600))
        let context = ModelContext(reopened.container)
        let settings = try #require(try context.fetch(FetchDescriptor<Settings>()).first)
        #expect(settings.aiModeChangedAt == SyncTime.date(SyncTime.starter + 1))
        #expect(settings.aiInterestsChangedAt == SyncTime.date(SyncTime.starter + 1))
        #expect(try context.fetch(FetchDescriptor<StoreMigration>()).map(\.name).sorted() == [SyncRekey.onceName, SyncRekey.aiOnceName].sorted())

        // A fresh phone's defaults pushed first do not win over them.
        let fresh = try AIPhone(server: server, clock: clock)
        await fresh.sync()
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false, store: reopened.container)
        await phone.sync()
        #expect(serverValue("aiInterests") == "tide pools")
        #expect(serverValue("aiMode") == "ai_search")
        #expect(phone.settings().aiInterestsText == "tide pools")
    }

    /// Defaults (Use My List, no interests) keep the starter time.
    @Test func defaultAISettingsAreNotStamped() throws {
        let files = try TemporaryStore()
        defer { files.remove() }
        do {
            let opened = try StarterContent.open(files.files, now: clock.now)
            let context = ModelContext(opened.container)
            let settings = SkyStore(context: context).settings()
            settings.aiModeRaw = "my_list"
            settings.aiInterestsText = ""
            try context.save()
            // Undo the done mark, as a store from before 247 would have none.
            for row in try context.fetch(FetchDescriptor<StoreMigration>()) where row.name == SyncRekey.aiOnceName { context.delete(row) }
            try context.save()
        }
        let opened = try StarterContent.open(files.files, now: clock.now.addingTimeInterval(60))
        let settings = try #require(try ModelContext(opened.container).fetch(FetchDescriptor<Settings>()).first)
        #expect(settings.aiModeChangedAt == nil)
        #expect(settings.aiInterestsChangedAt == nil)
    }
}

/// `Settings` as the store held it before task 247 (`aiModeChangedAt` and
/// `aiInterestsChangedAt` not there yet).
enum Task247BeforeSchema {
    @Model
    final class Settings {
        var zip: String?
        var aiModeRaw: String?
        var aiProviderRaw: String?
        var aiInterestsText: String?
        var aiDailyCap: Int?
        var aiLastSentAt: Date?
        var aiKeyRefused: Bool?
        var aiLastProblemRaw: String?
        var voiceIdentifier: String?
        var hudHue: Double?
        var hudLightness: Double?
        var aiSharingConfirmed: Bool?
        var aiNextSearchAt: Date?
        var aiServerRefusalRaw: String?
        var aiInvalidRequestHold: Bool?
        var zipChangedAt: Date?
        var hudHueChangedAt: Date?
        var hudLightnessChangedAt: Date?

        init(zip: String? = nil) {
            self.zip = zip
        }
    }
}
