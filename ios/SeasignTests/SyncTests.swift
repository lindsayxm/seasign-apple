import Foundation
import SwiftData
import Testing

@testable import Seasign

// Task 237: sync on the phone. The engine runs over the real `SeasignAPI`
// (its middlewares included) against `SyncFakeServer`, a small in-memory
// server with the API's merge rule, cursor, reset and limits.

/// One clock for the phones in a test, advanced by every sleep the engine
/// asks for, so pacing and waits pass at once.
final class SyncTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_795_800_000)

    var now: Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
    func advance(_ duration: Duration) {
        let parts = duration.components
        advance(Double(parts.seconds) + Double(parts.attoseconds) / 1e18)
    }
}

/// A phone: its own store in memory, its own engine and defaults, signed in
/// with the fake server's token.
@MainActor
final class SyncTestPhone {
    let container: ModelContainer
    let context: ModelContext
    let engine: SyncEngine
    let defaults: UserDefaults
    let clock: SyncTestClock
    let session: InMemorySessionTokenStore
    let sleeps = SleepLog()
    var sessionEnded = 0
    var applied: [SyncChanges] = []

    init(server: SyncFakeServer, clock: SyncTestClock, seeded: Bool = true, observesSaves: Bool = false, defaults given: UserDefaults? = nil, store: ModelContainer? = nil) throws {
        self.clock = clock
        container = try store ?? SeasignSchema.inMemoryContainer()
        context = container.mainContext
        if seeded { StarterContent.seed(context, now: clock.now) }
        // In memory only: a suite per phone left hundreds of files in the
        // simulators' containers.
        defaults = given ?? MemoryDefaults()
        session = InMemorySessionTokenStore(SessionToken(SyncFakeServer.token))
        let api = SeasignAPI(serverURL: URL(string: "https://sync.test")!, transport: server, keyNeedsHTTPS: true, session: session)
        engine = SyncEngine(
            context: context,
            transport: api,
            defaults: defaults,
            now: { [clock] in clock.now },
            pushDelay: .milliseconds(10),
            sleep: { [clock, sleeps] duration in
                // A zero sleep moves no clock: counted, and after many in a
                // row the clock is moved so a spinning engine ends the test.
                if duration <= .zero {
                    if sleeps.zero() > 50 { clock.advance(1) }
                } else {
                    clock.advance(duration)
                }
            },
            observesSaves: observesSaves
        )
        engine.onSessionEnded = { [weak self] in self?.sessionEnded += 1 }
        engine.onApplied = { [weak self] in self?.applied.append($0) }
    }

    /// Allowed, in the foreground, and one cycle run to its end.
    func sync() async {
        clock.advance(10)
        engine.setPermit(.allowed)
        engine.setAppActive(true)
        engine.kick()
        await engine.idle()
    }

    var lists: ListsModel { ListsModel(context: context, now: { [clock] in clock.now }) }
    var saved: SavedModel { SavedModel(context: context, now: { [clock] in clock.now }) }

    func listTitles() -> [String] {
        ((try? context.fetch(FetchDescriptor<ListItem>())) ?? []).map(\.title).sorted()
    }

    func items() -> [ListItem] { (try? context.fetch(FetchDescriptor<ListItem>())) ?? [] }
    func sites() -> [Site] { (try? context.fetch(FetchDescriptor<Site>())) ?? [] }
    func savedItems() -> [SavedItem] { (try? context.fetch(FetchDescriptor<SavedItem>())) ?? [] }
    func links() -> [CalendarLink] { (try? context.fetch(FetchDescriptor<CalendarLink>())) ?? [] }
    func marks() -> [SyncMark] { (try? context.fetch(FetchDescriptor<SyncMark>())) ?? [] }
    func tombstones() -> [SyncTombstone] { (try? context.fetch(FetchDescriptor<SyncTombstone>())) ?? [] }
    func settings() -> Settings { SkyStore(context: context).settings() }

    func addItem(_ title: String, _ kind: ListKind = .todo) -> ListItem {
        lists.add(title, to: kind)!
    }

    func cursor(_ table: SyncTable) -> String? { defaults.string(forKey: SyncEngine.cursorKeyPrefix + table.rawValue) }
}

private func article(_ link: String, title: String = "A headline") -> ReadingItem {
    ReadingItem(link: link, title: title, source: "Example", published: Date(timeIntervalSince1970: 1_795_000_000), dateSource: .published, excerpt: nil, category: "Sci")
}

private func listRow(_ id: String, _ title: String, updatedAt: Int, kind: String = "do", done: Bool = false) -> [String: Any] {
    ["id": id, "updatedAt": updatedAt, "kind": kind, "title": title, "isDone": done, "createdAt": updatedAt]
}

private func ms(_ date: Date) -> Int { SyncTime.ms(date) }

// MARK: The pure rules

@Suite struct SyncRulesTests {
    @Test func idsMatchTheServers() {
        // api/src/lib/sync-ids.ts and its tests.
        #expect(SyncIDs.wire(SyncIDs.site(url: "https://news.ycombinator.com/")) == "33135569-f738-51e2-ad02-13d7d404c7da")
        #expect(SyncIDs.wire(SyncIDs.site(url: "https://www.wired.com/category/science/")) == "2a34b5b7-d298-5506-ba16-0e8c2ae5e55d")
        #expect(SyncIDs.wire(SyncIDs.site(url: "https://arstechnica.com/space/")) == "a0aed3e8-4a56-5709-a7ec-18e86bd84513")
        #expect(SyncIDs.v5("starter-list-item:do:Go outside") == SyncIDs.goOutside)
        #expect(SyncIDs.v5("starter-list-item:get:Concert tickets") == SyncIDs.concertTickets)
        #expect(SyncIDs.wire(SyncIDs.goOutside) == "bf5c04cb-06dd-55d8-9ea4-8d5a5d696974")
    }

    @Test func millisecondsRoundTrip() {
        for value in [SyncTime.starter, 1_795_900_000_123, 1_795_912_345_678, SyncTime.latest] {
            #expect(SyncTime.ms(SyncTime.date(value)) == value)
        }
        #expect(SyncTime.clamped(5) == SyncTime.starter)
        #expect(SyncTime.clamped(Int.max) == SyncTime.latest)
    }

    /// The API's own vectors (`api/test/sync.test.ts`, task 233; the
    /// direction marks LRM, RLM and ALM allowed since task 235, vectors from
    /// its log, applied here by task 241 item (e)).
    @Test func hiddenCharacterRuleMatchesTheAPIsVectors() {
        let hidden = ["\u{0085}", "\u{009b}", "\u{2028}", "\u{2029}", "\u{202e}", "\u{2066}", "\u{200b}", "\u{2060}", "\u{feff}", "\u{00ad}", "\u{E0041}", "\u{200d}", "\u{200c}"]
        for character in hidden {
            #expect(!SyncText.isClean("go \(character) outside"), "U+\(String(character.unicodeScalars.first!.value, radix: 16))")
            #expect(!SyncText.isClean("\(character)News"))
        }
        let kept = [
            "line one\nline two\r\n\tindented",
            "family \u{1F469}\u{200d}\u{1F469}\u{200d}\u{1F467} and a heart on fire \u{2764}\u{fe0f}\u{200d}\u{1F525}",
            "England \u{1F3F4}\u{E0067}\u{E0062}\u{E0065}\u{E006E}\u{E0067}\u{E007F}",
            "\u{0645}\u{06cc}\u{200c}\u{062e}\u{0648}\u{0627}\u{0647}\u{0645}",
            "Cr\u{00e8}me br\u{00fb}l\u{00e9}e, \u{6f22}\u{5b57}",
            "",
            "\u{0d28}\u{0d4d}\u{200d} \u{0d15}",
            "\u{0d28}\u{0d4d}\u{200d}",
            "\u{0645}\u{06cc}\u{200c} \u{0631}",
            "\u{0645}\u{06cc}\u{200c} \u{0631}\u{200c}",
            "\u{05e9}\u{05dc}\u{05d5}\u{05dd}\u{200f} world",
            "\u{200f}\u{05e2}\u{05d1}\u{05e8}\u{05d9}\u{05ea} (Hebrew)",
            "Rahaf\u{200e} \u{0645}\u{0639}",
            "\u{0661}\u{0662}\u{061c}/\u{0663}",
            "\u{200e}",
            "\u{200e}\u{200f}\u{061c}",
            "\u{0645}\u{06cc}\u{200c}\u{200f} \u{0631}",
        ]
        for text in kept { #expect(SyncText.isClean(text), "\(Array(text.unicodeScalars.map(\.value)))") }
        for text in ["\u{200d}news", "\u{200c}news", "news \u{200d}", "news\t\u{200c}", "news\u{200d}\u{200d}", "\u{0d28}\u{0d4d}\u{200d}\u{200d}", "\u{1F30A}\u{200d}", "\u{1F30A}\u{200d} ",
                     "\u{05e9}\u{05dc}\u{05d5}\u{05dd}\u{200f}\u{200d}", "\u{200e}\u{200c}news", "news\u{061c}\u{200d}\u{0628}"] {
            #expect(!SyncText.isClean(text), "\(Array(text.unicodeScalars.map(\.value)))")
        }
    }

    @Test func cleaningKeepsOrdinaryTextAndRemovesOnlyWhatIsRefused() {
        #expect(SyncText.clean("go \u{200b}outside\u{202e}") == "go outside")
        #expect(SyncText.clean("family \u{1F469}\u{200d}\u{1F467}") == "family \u{1F469}\u{200d}\u{1F467}")
        // A joiner left with nothing allowed before it goes too.
        #expect(SyncText.clean("\u{00ad}\u{200d}x") == "x")
        #expect(SyncText.clean("a\u{200b}\u{200d}b") == "a\u{200d}b")
        #expect(SyncText.isClean(SyncText.clean("\u{200d}\u{200d}\u{202e}\u{2028}tabs\tok")))
    }

    @Test func clippingCountsUTF16AndNeverSplitsACharacter() {
        let emoji = String(repeating: "\u{1F469}\u{200d}\u{1F469}\u{200d}\u{1F467}", count: 300)
        let clipped = SyncText.clip(emoji, maxUnits: 1000)
        #expect(clipped.utf16.count <= 1000)
        #expect(clipped.count == 1000 / 8)
        #expect(SyncText.isClean(clipped))
        #expect(SyncText.clip(String(repeating: "é", count: 3000), maxUnits: 1000).utf16.count == 1000)
        #expect(SyncText.clean("\u{200b}").isEmpty)
    }

    @Test func addressesPassOnlyAsTheServerTakesThem() {
        #expect(SyncAddress.isWebAddress("https://news.example.com/a"))
        #expect(SyncAddress.isWebAddress("HTTP://news.example.com/a"))
        #expect(!SyncAddress.isWebAddress("webcal://news.example.com/a"))
        #expect(SyncAddress.isCalendarAddress("webcal://p01-calendars.example.com/x"))
        for character in ["\u{0085}", "\u{200b}", "\u{200d}", "\u{202e}", "\u{2028}", "\u{feff}", "\u{00a0}", "\u{3000}", " "] {
            #expect(!SyncAddress.isWebAddress("https://news.example.com/a\(character)b"))
        }
        #expect(!SyncAddress.isWebAddress("https://" + String(repeating: "a", count: 2048)))
    }

    @Test func pushesStayUnderTheRowAndByteCaps() {
        let small = (0..<250).map { _ in SyncRow(id: UUID().uuidString, updatedAt: SyncTime.starter, fields: ["title": .text("x")]) }
        #expect(SyncEngine.batches(small).map(\.count) == [100, 100, 50])
        let notes = String(repeating: "\u{6f22}", count: 4000)
        let big = (0..<10).map { _ in SyncRow(id: UUID().uuidString, updatedAt: SyncTime.starter, fields: ["notes": .text(notes)]) }
        for batch in SyncEngine.batches(big) {
            #expect(batch.reduce(0) { $0 + SyncEngine.estimatedBytes($1) } <= SyncEngine.maxPushBytes)
        }
    }

    @Test func permitFollowsTheRealSubscriptionAndTheSession() {
        #expect(SyncPermit.from(state: .subscribed, session: .present) == .allowed)
        #expect(SyncPermit.from(state: .lapsed, session: .present) == .paused)
        #expect(SyncPermit.from(state: .free, session: .present) == .paused)
        #expect(SyncPermit.from(state: .subscribed, session: .absent) == .paused)
        #expect(SyncPermit.from(state: .unknown, session: .present) == .held)
        #expect(SyncPermit.from(state: .subscribed, session: .unknown) == .held)
    }

    @Test func aSyncRowNeverPrintsItsFields() {
        let row = SyncRow(id: "ABC", updatedAt: 1, fields: ["url": .text("https://secret.example.com/private.ics")])
        #expect(!String(describing: row).contains("secret"))
        #expect(!String(reflecting: row).contains("secret"))
        #expect(!"\(row)".contains("secret"))
    }
}

// MARK: The engine against the fake server

@Suite(.serialized) @MainActor struct SyncEngineTests {
    let server = SyncFakeServer()
    let clock = SyncTestClock()

    // First upload

    @Test func firstSignInUploadsEverythingOnThePhone() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock)
        _ = phone.addItem("Oat milk", .get)
        phone.saved.save(article("https://news.example.com/one"))
        #expect(FeedStore(context: phone.context).insert(Site(url: "https://lakes.example.com/", title: "Lakes", category: "Sci", mode: .links, feedUrl: nil, createdAt: clock.now)))
        _ = EventsStore(context: phone.context).insert(CalendarLink(name: "Family", url: "webcal://cal.example.com/family", createdAt: clock.now))
        SkyStore(context: phone.context).setHUDColour(hue: nil, lightness: 0.25, now: clock.now)

        await phone.sync()

        #expect(server.live(.listItems).count == 3)
        #expect(server.live(.sites).count == 4)
        #expect(server.live(.savedItems).count == 1)
        #expect(server.live(.calendarLinks).count == 1)
        // The three Listen starters (task 252).
        #expect(server.live(.listenLinks).count == 3)
        // A links-mode site goes with feedUrl null (`SyncExplicitNulls`).
        #expect(server.live(.sites)[SyncIDs.wire(SyncIDs.site(url: "https://lakes.example.com/"))]?.values["feedUrl"] is NSNull)
        // Starters carry the untouched time and fixed IDs.
        #expect(server.live(.listItems)[SyncIDs.wire(SyncIDs.goOutside)]?.updatedAt == SyncTime.starter)
        // Settings: the default zip as untouched, a colour never chosen as null.
        #expect(server.setting("zip")?.updatedAt == SyncTime.starter)
        #expect(server.setting("hudHue")?.value is NSNull)
        #expect(server.setting("hudLightness")?.value as? Double == 0.25)
        // Nothing was refused, and a second cycle sends no push.
        #expect(phone.marks().allSatisfy { $0.holdRaw == nil })
        server.clearRequests()
        await phone.sync()
        #expect(server.requests.allSatisfy { $0.method == .get })
        // Settings and five collections (Listen links since task 252).
        #expect(server.requests.count == 6)
    }

    // Two phones

    @Test func aSecondPhoneEndsWithTheUnionAndNoDuplicateStarters() async throws {
        let first = try SyncTestPhone(server: server, clock: clock)
        _ = first.addItem("Call the dentist")
        // The first phone ticks a starter off: a real change.
        let starter = try #require(first.items().first { $0.id == SyncIDs.goOutside })
        first.lists.toggle(starter)
        await first.sync()

        clock.advance(60)
        let second = try SyncTestPhone(server: server, clock: clock)
        _ = second.addItem("Book the ferry")
        await second.sync()

        #expect(second.listTitles() == ["Book the ferry", "Call the dentist", "Concert tickets", "Go outside"])
        #expect(second.items().first { $0.id == SyncIDs.goOutside }?.isDone == true)
        #expect(second.sites().count == 3)
        #expect(server.live(.listItems).count == 4)

        await first.sync()
        #expect(first.listTitles() == ["Book the ferry", "Call the dentist", "Concert tickets", "Go outside"])
    }

    @Test func aChangeOnOnePhoneReachesTheOtherAndTheLaterChangeWins() async throws {
        let first = try SyncTestPhone(server: server, clock: clock)
        let item = first.addItem("Return the books")
        await first.sync()
        let second = try SyncTestPhone(server: server, clock: clock, seeded: false)
        await second.sync()
        let copy = try #require(second.items().first { $0.id == item.id })

        // The second phone changes it, then the first changes it later while
        // the second has not synced: the first's (later) change wins on both.
        clock.advance(5)
        second.lists.toggle(copy)
        clock.advance(5)
        item.title = "Return the library books"
        item.updatedAt = clock.now
        try first.context.save()
        await first.sync()
        await second.sync()
        let after = try #require(second.items().first { $0.id == item.id })
        #expect(after.title == "Return the library books")
        #expect(after.isDone == false)
        await first.sync()
        #expect(first.items().first { $0.id == item.id }?.isDone == false)
    }

    @Test func anEchoOfThePhonesOwnPushChangesNothingAndAnEditDuringAPushGoesNextTime() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock)
        await phone.sync()
        let item = phone.addItem("Oat milk", .get)
        await phone.sync()
        let mark = try #require(phone.marks().first { $0.rowID == SyncIDs.wire(item.id) })
        #expect(mark.serverUpdatedAt == ms(item.updatedAt))
        // Edited after the push: still dirty, so it goes.
        item.isDone = true
        item.updatedAt = clock.now.addingTimeInterval(1)
        try phone.context.save()
        #expect(phone.engine.hasLocalChanges())
        await phone.sync()
        #expect(server.live(.listItems)[SyncIDs.wire(item.id)]?.values["isDone"] as? Bool == true)
        #expect(!phone.engine.hasLocalChanges())
    }

    // Deletions

    @Test func aDeletionOnOnePhoneRemovesTheRowOnTheOther() async throws {
        let first = try SyncTestPhone(server: server, clock: clock)
        let item = first.addItem("Oat milk", .get)
        first.saved.save(article("https://news.example.com/kept"))
        await first.sync()
        let second = try SyncTestPhone(server: server, clock: clock)
        await second.sync()
        #expect(second.items().contains { $0.id == item.id })

        clock.advance(5)
        first.lists.delete(item)
        let entry = try #require(first.saved.entries.first)
        first.saved.remove(entry.id)
        #expect(first.tombstones().count == 2)
        await first.sync()
        #expect(first.tombstones().isEmpty)
        #expect(server.stored(.listItems)[SyncIDs.wire(item.id)]?.deleted == true)

        await second.sync()
        #expect(!second.items().contains { $0.id == item.id })
        #expect(second.savedItems().isEmpty)
    }

    @Test func aStarterRemovedBeforeSignInStaysRemoved() async throws {
        let first = try SyncTestPhone(server: server, clock: clock)
        await first.sync()
        clock.advance(60)
        // Removed on a phone that was never signed in (Free): the fixed ID
        // leaves a tombstone, which wins over the first phone's untouched seed.
        let second = try SyncTestPhone(server: server, clock: clock)
        let starter = try #require(second.items().first { $0.id == SyncIDs.goOutside })
        second.lists.delete(starter)
        #expect(second.tombstones().count == 1)
        await second.sync()
        #expect(server.stored(.listItems)[SyncIDs.wire(SyncIDs.goOutside)]?.deleted == true)
        #expect(!second.items().contains { $0.id == SyncIDs.goOutside })
        await first.sync()
        #expect(!first.items().contains { $0.id == SyncIDs.goOutside })
        // A random-ID row never synced leaves no tombstone.
        let throwaway = second.addItem("Typo")
        second.lists.delete(throwaway)
        #expect(second.tombstones().isEmpty)
    }

    @Test func aRowChangedHereAfterADeletionElsewhereIsKeptAndWins() async throws {
        let first = try SyncTestPhone(server: server, clock: clock)
        let item = first.addItem("Concert")
        await first.sync()
        let second = try SyncTestPhone(server: server, clock: clock)
        await second.sync()
        // The second phone deletes it; then the first phone edits it later.
        clock.advance(5)
        let copy = try #require(second.items().first { $0.id == item.id })
        second.lists.delete(copy)
        await second.sync()
        clock.advance(5)
        item.title = "Concert on Friday"
        item.updatedAt = clock.now
        try first.context.save()
        await first.sync()
        #expect(first.items().contains { $0.id == item.id && $0.title == "Concert on Friday" })
        #expect(server.live(.listItems)[SyncIDs.wire(item.id)]?.values["title"] as? String == "Concert on Friday")
        // A deletion here as late as the server's change holds and goes.
        let laterDelete = try SyncTestPhone(server: server, clock: clock)
        await laterDelete.sync()
        let mine = try #require(laterDelete.items().first { $0.id == item.id })
        clock.advance(5)
        laterDelete.lists.delete(mine)
        await laterDelete.sync()
        #expect(server.stored(.listItems)[SyncIDs.wire(item.id)]?.deleted == true)
    }

    @Test func savingAgainAfterRemovingSendsOneLiveRow() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock)
        let model = phone.saved
        model.save(article("https://news.example.com/again"))
        await phone.sync()
        model.remove(try #require(model.entries.first).id)
        clock.advance(2)
        model.save(article("https://news.example.com/again"))
        #expect(phone.tombstones().isEmpty)
        await phone.sync()
        #expect(server.live(.savedItems).count == 1)
    }

    // Full pulls and reset

    @Test func aResetFullPullDropsRowsDeletedElsewhereButNeverUnsyncedOrChangedOnes() async throws {
        let first = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let doomed = first.addItem("Deleted elsewhere")
        let edited = first.addItem("Edited here")
        await first.sync()
        #expect(first.cursor(.listItems) != "0")

        // Another phone deletes "doomed" and then enough other rows that the
        // server drops its tombstone (the limit on kept deletions is 500).
        server.write(.listItems, ["id": SyncIDs.wire(doomed.id), "updatedAt": ms(clock.now) + 1000, "deleted": true])
        for _ in 0..<501 {
            server.write(.listItems, ["id": UUID().uuidString.lowercased(), "updatedAt": ms(clock.now) + 2000, "deleted": true])
        }
        #expect(server.stored(.listItems)[SyncIDs.wire(doomed.id)] == nil)

        // Meanwhile this phone added one and edited one without syncing.
        clock.advance(5)
        let fresh = first.addItem("Added offline")
        edited.title = "Edited here, offline"
        edited.updatedAt = clock.now
        try first.context.save()

        await first.sync()
        #expect(!first.items().contains { $0.id == doomed.id })
        #expect(first.items().contains { $0.id == fresh.id })
        #expect(first.items().contains { $0.id == edited.id && $0.title == "Edited here, offline" })
        #expect(server.live(.listItems)[SyncIDs.wire(fresh.id)] != nil)
        #expect(server.live(.listItems)[SyncIDs.wire(edited.id)]?.values["title"] as? String == "Edited here, offline")
    }

    @Test func aFullPullCutShortStartsAgainFromTheBeginning() async throws {
        for i in 0..<150 {
            server.write(.listItems, listRow(UUID().uuidString.lowercased(), "Item \(i)", updatedAt: ms(clock.now)))
        }
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        // The second page fails: nothing about the pull is stored.
        server.failNext(503, path: "/v1/sync/list-items", skipping: 1)
        await phone.sync()
        #expect(phone.items().count == 100)
        #expect(phone.cursor(.listItems) == nil || phone.cursor(.listItems) == "0")
        clock.advance(3600)
        await phone.sync()
        #expect(phone.items().count == 150)
        #expect(phone.cursor(.listItems) != "0")
    }

    @Test func aSyncedRowMissingFromAFirstPullAfterSignOutIsNotDropped() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock)
        let item = phone.addItem("Mine")
        await phone.sync()
        // Signed out, then a sign-in to an account not known to be the
        // same one: marks and cursors go, the rows stay.
        phone.engine.forget(.signedOut)
        phone.engine.forget(.signedIn(account: nil))
        #expect(phone.marks().isEmpty)
        #expect(phone.cursor(.listItems) == nil)
        #expect(phone.items().contains { $0.id == item.id })
        // Another account (nothing stored): the next sign-in uploads its
        // rows and drops nothing. With the old marks kept, the full pull
        // would have removed every row it did not return.
        server.wipeAccount()
        await phone.sync()
        #expect(phone.items().contains { $0.id == item.id })
        #expect(phone.items().count == 3)
        #expect(server.live(.listItems).count == 3)
    }

    // Limits

    @Test func aRowPastTheAccountsLimitStaysHereIsToldOnceAndIsNotResentUntilThereIsRoom() async throws {
        let cap = SyncTable.calendarLinks.serverCap
        for i in 0..<cap {
            server.write(.calendarLinks, ["id": UUID().uuidString.lowercased(), "updatedAt": ms(clock.now), "name": "Cal \(i)", "url": "https://cal.example.com/\(i).ics", "createdAt": ms(clock.now)])
        }
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        _ = EventsStore(context: phone.context).insert(CalendarLink(name: "Mine", url: "webcal://mine.example.com/x", createdAt: clock.now))
        await phone.sync()
        #expect(phone.links().count == cap + 1)
        #expect(phone.engine.limitNote == .calendarLinks)
        #expect(SyncWords.limitNote(.calendarLinks).contains("10"))
        phone.engine.dismissLimitNote()
        // Shown by the store only up to the phone's own limit.
        #expect(EventsStore(context: phone.context).links().count == cap)

        server.clearRequests()
        await phone.sync()
        #expect(server.pushes(SyncFakeServer.path(.calendarLinks)).isEmpty)
        #expect(phone.engine.limitNote == nil)

        // Room is made elsewhere: the next cycle pulls the deletion and the one after sends it.
        let someone = try #require(server.live(.calendarLinks).keys.first)
        server.write(.calendarLinks, ["id": someone, "updatedAt": ms(clock.now) + 5000, "deleted": true])
        await phone.sync()
        await phone.sync()
        #expect(server.live(.calendarLinks).count == cap)
        #expect(server.live(.calendarLinks).values.contains { $0.values["name"] as? String == "Mine" })
        #expect(phone.engine.limitNote == nil)
    }

    // Text before it is pushed

    /// Task 237 rework: the pushed copy is cleaned; the phone keeps the text
    /// as typed; text over a cap is held, never cut (more in
    /// `SyncReworkTests`).
    @Test func textIsCleanedInThePushedCopyAndNeverCutHere() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let long = String(repeating: "\u{1F30A}", count: 700) // 1400 UTF-16 units
        let typed = "Go\u{200b} outside \u{202e}now"
        let item = phone.addItem(typed)
        let item2 = phone.addItem(long)
        phone.saved.save(article("https://news.example.com/notes"))
        let saved = try #require(phone.savedItems().first)
        let notes = String(repeating: "\u{1F469}\u{200d}\u{1F467}", count: 1000) // 5000 units
        saved.notes = notes
        try phone.context.save()

        await phone.sync()
        #expect(server.pushes(SyncFakeServer.path(.listItems)).count == 1)
        #expect(item.title == typed)
        #expect(item2.title == long)
        #expect(saved.notes == notes)
        #expect(server.live(.listItems)[SyncIDs.wire(item.id)]?.values["title"] as? String == "Go outside now")
        #expect(server.live(.listItems)[SyncIDs.wire(item2.id)] == nil)
        #expect(server.live(.savedItems).isEmpty)
        #expect(phone.engine.heldTooLong == [.listItems: 1, .savedItems: 1])
        #expect(!phone.engine.hasLocalChanges())
    }

    @Test func aRowThatCannotBeMadeValidIsHeldNotSent() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let item = phone.addItem("x")
        item.title = "\u{200b}"
        try phone.context.save()
        _ = phone.addItem("Fine")
        await phone.sync()
        #expect(server.live(.listItems).count == 1)
        #expect(phone.marks().first { $0.rowID == SyncIDs.wire(item.id) }?.hold == .invalid)
        #expect(item.title == "\u{200b}")
    }

    // Failures

    /// One row the server refuses for a reason the phone does not check:
    /// the push is split until it stands alone; the others go.
    @Test func aRefusedRowIsIsolatedAndTheOthersGo() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let items = (0..<8).map { phone.addItem("Item \($0)") }
        let bad = items[5]
        server.refusedIDs = [SyncIDs.wire(bad.id)]
        await phone.sync()
        #expect(server.live(.listItems).count == 7)
        #expect(phone.marks().first { $0.rowID == SyncIDs.wire(bad.id) }?.hold == .refused)
        #expect(phone.marks().filter { $0.hold == .refused }.count == 1)
        #expect(server.pushes(SyncFakeServer.path(.listItems)).count <= 1 + 2 * 3)
    }

    /// Never more than 30 requests in any minute, however much there is to send.
    @Test func neverMoreThanThirtyRequestsAMinute() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let times = TimesBox()
        server.onRequest = { [clock] _, _ in times.add(clock.now) }
        let notes = String(repeating: "\u{6f22}", count: 3900)
        for i in 0..<80 {
            let item = SavedItem(ReadingItem(link: "https://news.example.com/\(i)", title: "T", source: "S", published: clock.now, dateSource: .published, excerpt: nil, category: "C"), notes: notes, savedAt: clock.now)
            phone.context.insert(item)
        }
        try phone.context.save()
        await phone.sync()
        #expect(server.live(.savedItems).count == 80)
        let all = times.all
        #expect(all.count > 30)
        for start in all {
            #expect(all.filter { $0 >= start && $0.timeIntervalSince(start) < 60 }.count <= SyncEngine.maxRequestsPerMinute)
        }
    }

    /// A change made here pushes and pulls only what changed (round 3: the
    /// push the server applied is followed by one more pull).
    @Test func aChangeHereSendsOnlyItsCollection() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock)
        await phone.sync()
        server.clearRequests()
        _ = phone.addItem("Oat milk", .get)
        clock.advance(10)
        phone.engine.kick(full: false)
        await phone.engine.idle()
        #expect(server.requests.map(\.path) == Array(repeating: SyncFakeServer.path(.listItems), count: 3))
        #expect(server.requests.map(\.method) == [.get, .post, .get])
    }

    /// The real save notification starts a push (the app's trigger).
    @Test func aSaveStartsAPushOnItsOwn() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, observesSaves: true)
        await phone.sync()
        server.clearRequests()
        _ = phone.addItem("Saved, then pushed")
        for _ in 0..<200 {
            if !server.pushes(SyncFakeServer.path(.listItems)).isEmpty { break }
            await Task.yield()
            await phone.engine.idle()
        }
        #expect(server.live(.listItems).values.contains { $0.values["title"] as? String == "Saved, then pushed" })
    }

    /// The limit note stays until it is seen, across a relaunch.
    @Test func theLimitNoteOutlivesARelaunchUntilSeen() async throws {
        for i in 0..<SyncTable.sites.serverCap {
            let url = "https://s\(i).example.com/"
            server.write(.sites, ["id": SyncIDs.wire(SyncIDs.site(url: url)), "updatedAt": ms(clock.now), "url": url, "title": "S", "category": "C", "mode": "links", "feedUrl": NSNull(), "createdAt": ms(clock.now)])
        }
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        #expect(FeedStore(context: phone.context).insert(Site(url: "https://mine.example.com/", title: "M", category: "C", mode: .links, feedUrl: nil, createdAt: clock.now)))
        await phone.sync()
        #expect(phone.engine.limitNote == .sites)
        let relaunched = try SyncTestPhone(server: server, clock: clock, seeded: false, defaults: phone.defaults)
        #expect(relaunched.engine.limitNote == .sites)
        relaunched.engine.dismissLimitNote()
        let again = try SyncTestPhone(server: server, clock: clock, seeded: false, defaults: phone.defaults)
        #expect(again.engine.limitNote == nil)
    }

    /// A phone whose clock runs ahead of the server's: the server keeps its
    /// own time, the phone takes it back, and the next cycle is quiet.
    @Test func aPhoneAheadOfTheServerSettlesAndGoesQuiet() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let item = phone.addItem("From the future")
        item.updatedAt = SyncTime.date(server.now + 3_600_000)
        try phone.context.save()
        await phone.sync()
        #expect(server.live(.listItems)[SyncIDs.wire(item.id)]?.updatedAt == server.now)
        #expect(!phone.engine.hasLocalChanges())
        // The echo comes with the next cycle's pull (collections pull first):
        // the phone takes the server's time and goes quiet.
        await phone.sync()
        #expect(SyncTime.ms(item.updatedAt) == server.now)
        server.clearRequests()
        clock.advance(120)
        await phone.sync()
        #expect(server.requests.allSatisfy { $0.method == .get })
    }

    @Test func a400IsNeverResentUnchanged() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let item = phone.addItem("Refused")
        // The push, after the pull that comes first.
        server.failNext(400, path: SyncFakeServer.path(.listItems), skipping: 1)
        await phone.sync()
        #expect(phone.marks().first { $0.rowID == SyncIDs.wire(item.id) }?.hold == .refused)
        clock.advance(3600)
        server.clearRequests()
        await phone.sync()
        #expect(server.pushes(SyncFakeServer.path(.listItems)).isEmpty)
        // Changed: sent again.
        phone.lists.toggle(item)
        await phone.sync()
        #expect(server.live(.listItems)[SyncIDs.wire(item.id)] != nil)
    }

    @Test func aLapsePausesAndARenewalResumes() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock)
        await phone.sync()
        let rowsBefore = server.live(.listItems).count

        // The server says the subscription lapsed: paused, no more requests.
        server.entitled = false
        _ = phone.addItem("While lapsed")
        await phone.sync()
        #expect(phone.engine.refusedUntil != nil)
        server.clearRequests()
        await phone.sync()
        await phone.sync()
        #expect(server.requests.isEmpty)
        // The phone's own read says lapsed too: paused.
        phone.engine.setPermit(.paused)
        phone.engine.kick()
        await phone.engine.idle()
        #expect(server.requests.isEmpty)
        // The server kept the rows.
        #expect(server.live(.listItems).count == rowsBefore)

        // The phone's own read going lapsed, then Subscribed, ends the pause too.
        phone.engine.setPermit(.allowed)
        #expect(phone.engine.refusedUntil == nil)
        phone.engine.setPermit(.paused)
        // Renewal: the read lands Subscribed and the purchase is linked.
        server.entitled = true
        phone.engine.setPermit(.allowed)
        phone.engine.subscriptionLinked()
        await phone.engine.idle()
        await phone.sync()
        #expect(server.live(.listItems).values.contains { $0.values["title"] as? String == "While lapsed" })
    }

    @Test func aRefusalWaitsAnHourWithoutALink() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock)
        server.entitled = false
        await phone.sync()
        server.entitled = true
        server.clearRequests()
        await phone.sync()
        #expect(server.requests.isEmpty)
        clock.advance(SyncEngine.refusalWait + 1)
        await phone.sync()
        #expect(!server.requests.isEmpty)
    }

    @Test func a401EndsTheSessionThroughTheAccount() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock)
        server.failNext(401)
        await phone.sync()
        #expect(phone.sessionEnded == 1)
    }

    @Test func noNetworkWaitsWithBackoffAndA429WaitsItsTime() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock)
        server.reachable = false
        await phone.sync()
        #expect(phone.engine.retryAt != nil)
        server.reachable = true
        server.clearRequests()
        phone.engine.kick()
        await phone.engine.idle()
        #expect(server.requests.isEmpty)
        clock.advance(SyncEngine.firstBackoff + 1)
        server.failNext(429, retryAfter: 120)
        await phone.sync()
        let wait = try #require(phone.engine.retryAt)
        #expect(wait.timeIntervalSince(clock.now) > 100)
    }

    @Test func calendarLinksUnavailableDoesNotStopTheRest() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock)
        server.calendarKeyMissing = true
        _ = EventsStore(context: phone.context).insert(CalendarLink(name: "Family", url: "https://cal.example.com/f.ics", createdAt: clock.now))
        await phone.sync()
        #expect(server.live(.listItems).count == 2)
        #expect(server.live(.sites).count == 3)
        #expect(server.live(.calendarLinks).isEmpty)
        #expect(phone.links().count == 1)
    }

    @Test func nothingIsSentWhilePausedHeldOrInTheBackground() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock)
        phone.engine.setPermit(.held)
        phone.engine.setAppActive(true)
        phone.engine.kick()
        await phone.engine.idle()
        phone.engine.setPermit(.paused)
        phone.engine.kick()
        await phone.engine.idle()
        phone.engine.setAppActive(false)
        phone.engine.setPermit(.allowed)
        phone.engine.kick()
        await phone.engine.idle()
        #expect(server.requests.isEmpty)
    }

    @Test func nothingStartsWhileAPurchaseIsBeingLinked() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock)
        var linking = true
        phone.engine.linkPending = { linking }
        await phone.sync()
        #expect(server.requests.isEmpty)
        linking = false
        phone.engine.subscriptionLinked()
        phone.engine.kick()
        await phone.engine.idle()
        #expect(!server.requests.isEmpty)
    }

    @Test func anAnswerAfterSignOutWritesNothing() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock)
        server.write(.listItems, listRow(UUID().uuidString.lowercased(), "From the account", updatedAt: ms(clock.now)))
        phone.engine.setPermit(.allowed)
        phone.engine.setAppActive(true)
        phone.engine.kick()
        // Signed out before the cycle's answers arrive.
        phone.engine.forget(.signedOut)
        phone.engine.setPermit(.paused)
        await phone.engine.idle()
        #expect(!phone.listTitles().contains("From the account"))
        #expect(phone.marks().isEmpty)
    }

    // Settings

    @Test func settingsMergePerKeyAndAFreshPhonesDefaultsNeverWin() async throws {
        let first = try SyncTestPhone(server: server, clock: clock)
        SkyStore(context: first.context).setZip("10001", now: clock.now)
        SkyStore(context: first.context).setHUDColour(hue: 200, lightness: nil, now: clock.now)
        await first.sync()
        #expect(server.setting("zip")?.value as? String == "10001")

        let second = try SyncTestPhone(server: server, clock: clock)
        #expect(second.settings().zip == SkyStore.defaultZip)
        await second.sync()
        #expect(second.settings().zip == "10001")
        #expect(second.settings().hudHue == 200)
        #expect(second.applied.contains { $0.zip })

        // The second phone resets the colour later: null reaches the first.
        clock.advance(5)
        SkyStore(context: second.context).setHUDColour(hue: nil, lightness: nil, now: clock.now)
        await second.sync()
        #expect(server.setting("hudHue")?.value is NSNull)
        await first.sync()
        #expect(first.settings().hudHue == nil)
        #expect(first.settings().zip == "10001")
        // Since task 247 the AI mode and the interests sync too
        // (`SyncAISettingsTests`); the one-time confirmation never does.
        #expect(server.requests.allSatisfy { !String(decoding: $0.body, as: UTF8.self).contains("aiSharingConfirmed") })
    }
}

// MARK: The app's wiring

@Suite(.serialized) @MainActor struct SyncWiringTests {
    let server = SyncFakeServer()
    let clock = SyncTestClock()

    private func models(_ context: ModelContext) -> SeasignApp.SyncedModels {
        SeasignApp.SyncedModels(
            today: TodayModel(context: context),
            lists: ListsModel(context: context),
            events: EventsModel(context: context, timeZone: { TimeZone(identifier: "UTC")! }),
            feed: FeedModel(context: context),
            saved: SavedModel(context: context)
        )
    }

    @Test func syncFollowsTheRealSubscriptionAndTheSessionAndKeepsGooglePushsHook() async throws {
        let harness = AccountHarness(.base, token: SessionToken("wiring-session-not-real-1111"))
        var googleSaw: [SessionStatus] = []
        harness.account.onSessionStatusChange = { googleSaw.append($0) }
        let phone = try SyncTestPhone(server: server, clock: clock)
        SeasignApp.wireSync(phone.engine, subscription: harness.subscription, account: harness.account, models: models(phone.context))
        #expect(phone.engine.permit == .allowed)

        // A read that lands lapsed pauses sync.
        harness.subscription.set(.lapsed)
        _ = await harness.subscription.refresh()
        #expect(phone.engine.permit == .paused)
        harness.subscription.set(.base)
        _ = await harness.subscription.refresh()
        #expect(phone.engine.permit == .allowed)

        // Sync's marks exist; signing out keeps them for this account (round
        // 3) and the rows, pauses sync, and Google push's own hook still
        // hears of it.
        await phone.sync()
        #expect(!phone.marks().isEmpty)
        let rows = phone.items().count
        await harness.account.signOut()
        #expect(googleSaw.contains(.absent))
        #expect(phone.engine.permit == .paused)
        #expect(!phone.marks().isEmpty)
        #expect(phone.cursor(.listItems) != nil)
        #expect(phone.items().count == rows)
    }

    @Test func a401OnASyncRequestEndsTheSession() async throws {
        let harness = AccountHarness(.ai, token: SessionToken("wiring-session-not-real-2222"))
        let phone = try SyncTestPhone(server: server, clock: clock)
        SeasignApp.wireSync(phone.engine, subscription: harness.subscription, account: harness.account, models: models(phone.context))
        server.failNext(401)
        await phone.sync()
        #expect(harness.account.sessionStatus == .absent)
        #expect(phone.engine.permit == .paused)
        #expect(harness.account.note == .sessionEnded)
    }

    /// Rows removed by a pull leave the models on screen before the engine
    /// sends its next request (SwiftData traps on reading a deleted row).
    @Test func noModelHoldsARemovedRowWhileTheCycleGoesOn() async throws {
        let harness = AccountHarness(.ai, token: SessionToken("wiring-session-not-real-4444"))
        let other = try SyncTestPhone(server: server, clock: clock)
        let item = other.addItem("Doomed item")
        #expect(FeedStore(context: other.context).insert(Site(url: "https://doomed.example.com/", title: "D", category: "C", mode: .links, feedUrl: nil, createdAt: clock.now)))
        _ = EventsStore(context: other.context).insert(CalendarLink(name: "Doomed", url: "https://cal.example.com/d.ics", createdAt: clock.now))
        await other.sync()

        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let shown = models(phone.context)
        SeasignApp.wireSync(phone.engine, subscription: harness.subscription, account: harness.account, models: shown)
        await phone.sync()
        #expect(shown.lists.items.contains { $0.id == item.id })
        #expect(shown.feed.sites.count == 4)
        #expect(shown.events.links.count == 1)

        clock.advance(5)
        other.lists.delete(item)
        let site = try #require(other.sites().first { $0.url == "https://doomed.example.com/" })
        #expect(FeedStore(context: other.context).delete(site))
        let link = try #require(other.links().first)
        #expect(EventsStore(context: other.context).delete(link))
        await other.sync()

        let held = HeldCheck()
        server.onRequest = { @MainActor _, _ in
            held.record(lists: shown.lists.items.contains { $0.isDeleted || $0.modelContext == nil },
                        sites: shown.feed.sites.contains { $0.isDeleted || $0.modelContext == nil },
                        links: shown.events.links.contains { $0.isDeleted || $0.modelContext == nil })
        }
        await phone.sync()
        server.onRequest = nil
        #expect(!held.sawDeleted)
        #expect(held.checks > 0)
        #expect(!shown.lists.items.contains { $0.id == item.id })
        #expect(shown.feed.sites.count == 3)
        #expect(shown.events.links.isEmpty)
    }

    @Test func pulledRowsReachTheModelsOnScreen() async throws {
        let harness = AccountHarness(.ai, token: SessionToken("wiring-session-not-real-3333"))
        let phone = try SyncTestPhone(server: server, clock: clock)
        let shown = models(phone.context)
        SeasignApp.wireSync(phone.engine, subscription: harness.subscription, account: harness.account, models: shown)
        server.write(.listItems, listRow(UUID().uuidString.lowercased(), "From another phone", updatedAt: ms(clock.now)))
        await phone.sync()
        #expect(shown.lists.items.contains { $0.title == "From another phone" })
    }

    @Test func atLaunchWithNoSessionNothingKnownAboutTheServerIsKept() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock)
        await phone.sync()
        #expect(!phone.marks().isEmpty)
        phone.engine.forgetIfSignedOut(.unknown)
        #expect(!phone.marks().isEmpty)
        phone.engine.forgetIfSignedOut(.absent)
        #expect(phone.marks().isEmpty)
        #expect(phone.cursor(.sites) == nil)
    }
}

/// `UserDefaults` held in memory: every read and write the sync engine and
/// these tests use is answered here, so nothing reaches a preferences file.
final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    init() {
        // Never written: every method used is overridden below.
        super.init(suiteName: "sync-tests-memory")!
    }

    override func object(forKey defaultName: String) -> Any? { lock.withLock { values[defaultName] } }
    override func string(forKey defaultName: String) -> String? { object(forKey: defaultName) as? String }
    override func bool(forKey defaultName: String) -> Bool { (object(forKey: defaultName) as? Bool) ?? false }
    override func integer(forKey defaultName: String) -> Int { (object(forKey: defaultName) as? Int) ?? 0 }
    override func set(_ value: Any?, forKey defaultName: String) { lock.withLock { values[defaultName] = value } }
    override func set(_ value: Bool, forKey defaultName: String) { set(value as Any?, forKey: defaultName) }
    override func set(_ value: Int, forKey defaultName: String) { set(value as Any?, forKey: defaultName) }
    override func removeObject(forKey defaultName: String) { lock.withLock { values[defaultName] = nil } }
}

/// The zero-length sleeps an engine asked for.
final class SleepLog: @unchecked Sendable {
    private let lock = NSLock()
    private var zeroCount = 0
    var zeros: Int { lock.withLock { zeroCount } }
    func zero() -> Int {
        lock.withLock {
            zeroCount += 1
            return zeroCount
        }
    }
}

final class TimesBox: @unchecked Sendable {
    private let lock = NSLock()
    private var times: [Date] = []
    func add(_ date: Date) { lock.withLock { times.append(date) } }
    var all: [Date] { lock.withLock { times } }
}

@MainActor
final class HeldCheck {
    private(set) var checks = 0
    private(set) var sawDeleted = false
    func record(lists: Bool, sites: Bool, links: Bool) {
        checks += 1
        if lists || sites || links { sawDeleted = true }
    }
}

/// The two keys the server needs present even when null, as they leave the
/// phone through the real URLSession (task 237): a links-mode site's
/// `feedUrl` and a setting's `value`.
@Suite(.serialized) struct SyncExplicitNullsOverURLSessionTests {
    @Test func feedUrlAndValueGoAsNull() async throws {
        let server = try await LocalHTTPServer(answering: .init(
            status: 200, reason: "OK", headers: [("Content-Type", "application/json")],
            body: Data(#"{"results":[]}"#.utf8)
        ))
        defer { server.stop() }
        let api = SeasignAPI(serverURL: server.url, keyNeedsHTTPS: false, session: InMemorySessionTokenStore(SessionToken(SyncFakeServer.token)))
        let url = "https://lakes.example.com/"
        _ = await api.push(.sites, rows: [SyncRow(id: SyncIDs.wire(SyncIDs.site(url: url)), updatedAt: SyncTime.starter, fields: [
            "url": .text(url), "title": .text("Lakes"), "category": .text("Sci"), "mode": .text("links"), "feedUrl": .null, "createdAt": .int(SyncTime.starter),
        ])])
        _ = await api.pushSettings([.hudHue: SyncSetting(value: .null, updatedAt: SyncTime.starter)])
        let requests = server.requests
        #expect(requests.count == 2)
        let site = try #require(try JSONSerialization.jsonObject(with: requests[0].body) as? [String: Any])
        let row = try #require((site["rows"] as? [[String: Any]])?.first)
        #expect(row["feedUrl"] is NSNull)
        #expect(requests[0].header("content-length") == String(requests[0].body.count))
        let settings = try #require(try JSONSerialization.jsonObject(with: requests[1].body) as? [String: Any])
        #expect((settings["hudHue"] as? [String: Any])?["value"] is NSNull)
        #expect(requests[1].header("authorization") == "Bearer " + SyncFakeServer.token)
    }
}
