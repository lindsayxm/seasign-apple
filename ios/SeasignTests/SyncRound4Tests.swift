import Foundation
import HTTPTypes
import SwiftData
import Testing

@testable import Seasign

// Task 237 rework round 4: the lead's rulings 1 to 3, from the reviewer's
// third-round probes. (1) A wipe that did not save stops everything: no
// request for the new session, and the token is not kept. (2) Whether a
// saved article's notes are held is read from the row itself, and apply()
// leaves such a row held. (3) The notes editor trims added text only at
// whole characters (grapheme clusters).

private func ms(_ date: Date) -> Int { SyncTime.ms(date) }

private func reading(_ link: String) -> ReadingItem {
    ReadingItem(link: link, title: "A headline", source: "Example", published: Date(timeIntervalSince1970: 1_795_000_000), dateSource: .published, excerpt: nil, category: "Sci")
}

private func savedRow(_ link: String, notes: String, at time: Int, title: String = "A headline") -> [String: Any] {
    [
        "id": SyncIDs.wire(SyncIDs.saved(link: link)), "updatedAt": time, "link": link, "title": title, "source": "Example",
        "published": 1_795_000_000_000, "dateSource": "published", "excerpt": NSNull(), "category": "Sci", "notes": notes,
        "savedAt": time, "origin": "site", "interest": NSNull(),
    ]
}

private func siteRow(_ url: String, title: String, at time: Int) -> [String: Any] {
    ["id": SyncIDs.wire(SyncIDs.site(url: url)), "updatedAt": time, "url": url, "title": title, "category": "C", "mode": "links", "feedUrl": NSNull(), "createdAt": time]
}

private func deletionsPushed(_ server: SyncFakeServer) -> [String] {
    server.requests.filter { $0.method == .post }.flatMap { ($0.json?["rows"] as? [[String: Any]]) ?? [] }
        .filter { $0["deleted"] as? Bool == true }.compactMap { $0["id"] as? String }
}

@MainActor
private final class Counter { var value = 0 }

/// A Devanagari conjunct: one character, three UTF-16 units.
private let conjunct = "\u{0915}\u{094D}\u{0937}"
private let hn = "https://news.ycombinator.com/"
private let family = "\u{1F469}\u{200D}\u{1F469}\u{200D}\u{1F467}"

@Suite(.serialized) @MainActor struct SyncRound4Tests {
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

    // MARK: 1. A wipe that did not save stops everything

    /// Account A's state on real files: owner user-a, synced, then signed
    /// out with two pending deletions of deterministic-ID rows (the starter
    /// HN site and a saved article). Account B's server holds both rows.
    private func accountAOnDisk(_ files: TemporaryStore, serverB: SyncFakeServer, defaults: UserDefaults, link: String) async throws {
        let serverA = SyncFakeServer()
        let opened = try StarterContent.open(files.files, now: clock.now)
        let a = try SyncTestPhone(server: serverA, clock: clock, seeded: false, defaults: defaults, store: opened.container)
        a.engine.forget(.signedIn(account: "user-a"))
        a.saved.save(reading(link))
        await a.sync()
        await a.sync()
        #expect(serverA.live(.sites).count == 3)
        a.engine.forget(.signedOut)
        a.saved.remove(try #require(a.saved.entries.first).id)
        #expect(FeedStore(context: a.context).delete(try #require(a.sites().first { $0.url == hn }), now: clock.now))
        #expect(a.tombstones().count == 2)
        serverB.write(.sites, siteRow(hn, title: "B's HN", at: ms(clock.now) - 3_600_000))
        serverB.write(.savedItems, savedRow(link, notes: "B's own notes", at: ms(clock.now) - 3_600_000))
    }

    /// The same files opened by a store that can never save.
    private func readOnly(_ files: TemporaryStore) throws -> ModelContainer {
        try ModelContainer(
            for: Schema(SeasignSchema.models),
            configurations: [
                ModelConfiguration("user", schema: Schema(SeasignSchema.userModels), url: files.files.user, allowsSave: false),
                ModelConfiguration("cache", schema: Schema(SeasignSchema.cacheModels), url: files.files.cache, allowsSave: false),
            ]
        )
    }

    private func bIsIntact(_ serverB: SyncFakeServer) {
        #expect(deletionsPushed(serverB).isEmpty, "deletions pushed to B: \(deletionsPushed(serverB))")
        #expect(serverB.live(.sites)[SyncIDs.wire(SyncIDs.site(url: hn))] != nil, "B's HN deleted by A's deletion")
        #expect(serverB.live(.savedItems).count == 1, "B's article deleted by A's deletion")
    }

    /// The premise: a container opened with allowsSave false refuses a save.
    @Test func aStoreOpenedWithoutSavesRefusesASave() throws {
        let files = try TemporaryStore()
        defer { files.remove() }
        _ = try StarterContent.open(files.files, now: clock.now)
        // Kept for as long as its context is used.
        let store = try readOnly(files)
        let context = store.mainContext
        context.insert(SyncOwner(account: "x", since: clock.now))
        #expect(throws: (any Error).self) { try context.save() }
    }

    /// The reviewer's probe (probeWipeSaveFailureSendsAsDeletionsToB): a
    /// sign-in to B whose wipe can never save. Nothing at all is sent to B,
    /// however often it is tried, and what is on disk is still A's.
    @Test func aWipeThatNeverSavesSendsNothingToTheNextAccount() async throws {
        let files = try TemporaryStore()
        defer { files.remove() }
        let serverB = SyncFakeServer()
        let defaults = MemoryDefaults()
        try await accountAOnDisk(files, serverB: serverB, defaults: defaults, link: "https://news.example.com/shared")
        let store = try readOnly(files)
        let b = try SyncTestPhone(server: serverB, clock: clock, seeded: false, defaults: defaults, store: store)
        for _ in 0..<2 {
            #expect(!b.engine.forget(.signedIn(account: "user-b")))
            #expect(!b.context.hasChanges, "the failed wipe left changes pending")
            await b.sync()
            #expect(serverB.requests.isEmpty, "\(serverB.requests.count) requests sent to B after a wipe that did not save")
        }
        // On disk (never through b.context, which may show the unsaved
        // owner): still A's owner and A's deletions, so a relaunch and a
        // sign-in to B wipes them before anything goes.
        let fresh = ModelContext(store)
        #expect(try fresh.fetch(FetchDescriptor<SyncOwner>()).map(\.account) == ["user-a"])
        #expect(try fresh.fetchCount(FetchDescriptor<SyncTombstone>()) == 2)
        bIsIntact(serverB)
    }

    /// The same through the account: the token is not kept, the person is
    /// told the sign-in could not be saved, the server's session is ended,
    /// and nothing of sync or the link is sent.
    @Test func aWipeThatNeverSavesKeepsNoTokenThroughTheAccount() async throws {
        let files = try TemporaryStore()
        defer { files.remove() }
        let serverB = SyncFakeServer()
        let defaults = MemoryDefaults()
        try await accountAOnDisk(files, serverB: serverB, defaults: defaults, link: "https://news.example.com/shared-2")
        let b = try SyncTestPhone(server: serverB, clock: clock, seeded: false, defaults: defaults, store: try readOnly(files))
        let harness = AccountHarness(.base, defaults: MemoryDefaults())
        harness.stub.answer(AccountStub.signIn, AccountStub.signedIn(user: "user-b"))
        SeasignApp.wireSync(b.engine, subscription: harness.subscription, account: harness.account, models: models(b.context))
        await harness.account.signIn()
        #expect(harness.memory.stored == nil, "the token was kept after a wipe that did not save")
        #expect(harness.account.sessionStatus == .absent)
        #expect(harness.account.note == .notSaved)
        #expect(harness.stub.requests(AccountStub.signOut).count == 1)
        #expect(harness.stub.requests(AccountStub.link).isEmpty)
        await b.sync()
        #expect(serverB.requests.isEmpty, "\(serverB.requests.count) requests sent to B")
        bIsIntact(serverB)
    }

    /// A wipe whose save fails ONCE, through the account: the first sign-in
    /// to B keeps no token and sends nothing; the next one wipes, and then
    /// nothing of A reaches B.
    @Test func aWipeThatFailsOnceIsDoneAgainAtTheNextSignIn() async throws {
        let harness = AccountHarness(.base, apple: [.success(.sample(1)), .success(.sample(2)), .success(.sample(3))], defaults: MemoryDefaults())
        harness.stub.answer(AccountStub.signIn, AccountStub.signedIn(user: "user-a"))
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        SeasignApp.wireSync(phone.engine, subscription: harness.subscription, account: harness.account, models: models(phone.context))
        await harness.account.signIn()
        let link = "https://news.example.com/fails-once"
        phone.saved.save(reading(link))
        let item = phone.addItem("A's item").id
        await phone.sync()
        await phone.sync()
        #expect(server.live(.savedItems).count == 1)
        await harness.account.signOut()
        phone.saved.remove(try #require(phone.saved.entries.first).id)
        phone.lists.delete(try #require(phone.items().first { $0.id == item }))
        #expect(phone.tombstones().count == 2)

        // Account B: holds the article with its own notes.
        server.wipeAccount()
        server.write(.savedItems, savedRow(link, notes: "B's own notes", at: ms(clock.now) - 3_600_000))
        server.clearRequests()
        harness.stub.answer(AccountStub.signIn, AccountStub.signedIn(user: "user-b"))
        phone.engine.savesToFail = 1
        await harness.account.signIn()
        #expect(harness.memory.stored == nil, "the token was kept after a wipe that did not save")
        #expect(harness.account.note == .notSaved)
        await phone.sync()
        #expect(server.requests.isEmpty, "\(server.requests.count) requests sent after a wipe that did not save")
        // Nothing of the failed wipe is left pending: an ordinary save
        // after it never stores owner B beside A's deletions (a relaunch
        // would then continue them under B).
        #expect(!phone.context.hasChanges)
        _ = phone.addItem("After the failed wipe")
        let fresh = ModelContext(phone.container)
        #expect(try fresh.fetch(FetchDescriptor<SyncOwner>()).map(\.account) == ["user-a"])
        #expect(try fresh.fetchCount(FetchDescriptor<SyncTombstone>()) == 2)

        await harness.account.signIn()
        #expect(harness.memory.stored != nil)
        #expect(phone.tombstones().isEmpty)
        await phone.sync()
        await phone.sync()
        #expect(deletionsPushed(server).isEmpty, "deletions pushed to B: \(deletionsPushed(server))")
        #expect(server.live(.savedItems).values.first?.values["notes"] as? String == "B's own notes")
    }

    /// The wipe at a revoke or an account deletion fails once: no cycle
    /// runs after it, and a sign-in, even to the same account, wipes again
    /// before sync goes on.
    @Test func aWipeAtAccountGoneThatFailsStopsSyncUntilAWipeSaves() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        phone.engine.forget(.signedIn(account: "user-a"))
        _ = phone.addItem("Row")
        await phone.sync()
        await phone.sync()
        #expect(!phone.marks().isEmpty)
        phone.engine.savesToFail = 1
        phone.engine.forget(.accountGone)
        server.clearRequests()
        await phone.sync()
        #expect(server.requests.isEmpty, "\(server.requests.count) requests after a wipe that did not save")
        phone.engine.forget(.signedIn(account: "user-a"))
        #expect(phone.marks().isEmpty, "the sign-in did not wipe again")
        await phone.sync()
        #expect(!server.requests.isEmpty)
        #expect(!phone.marks().isEmpty)
    }

    // MARK: 2. A held note is read from the row itself

    private static func longNote() -> String { "LONG " + String(repeating: conjunct, count: 1500) }

    /// The reviewer's probe: the pull that applies a remote edit of the
    /// held article breaks on its next page (a 503), so push never holds
    /// the row again; a later remote edit follows.
    @Test func aHeldNoteSurvivesACycleBrokenAfterApply() async throws {
        let link = "https://news.example.com/held-broken"
        let other = "https://news.example.com/other"
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        phone.saved.save(reading(link))
        phone.saved.save(reading(other))
        await phone.sync()
        await phone.sync()
        let row = try #require(phone.savedItems().first { $0.link == link })
        let long = Self.longNote()
        row.notes = long
        row.updatedAt = clock.now
        try phone.context.save()
        await phone.sync()
        #expect(phone.engine.heldTooLong[.savedItems] == 1)
        clock.advance(60)
        server.write(.savedItems, savedRow(link, notes: "remote v0", at: ms(clock.now), title: "Retitled 0"))
        server.write(.savedItems, savedRow(other, notes: "other edit", at: ms(clock.now)))
        server.pageRows = 1
        server.failNext(503, path: SyncFakeServer.path(.savedItems), skipping: 1)
        await phone.sync()
        #expect(phone.savedItems().first { $0.link == link }?.notes == long, "after the broken cycle")
        #expect(phone.engine.heldTooLong[.savedItems] == 1, "the row is no longer held after the broken cycle")
        server.pageRows = nil
        clock.advance(3600)
        server.write(.savedItems, savedRow(link, notes: "remote v1", at: ms(clock.now), title: "Retitled 1"))
        await phone.sync()
        await phone.sync()
        let kept = phone.savedItems().first { $0.link == link }
        #expect(kept?.notes == long, "the held long note was replaced: \(String(kept?.notes.prefix(40) ?? ""))")
        #expect(kept?.title == "Retitled 1", "other fields still merge")
        #expect(phone.engine.heldTooLong[.savedItems] == 1)
    }

    /// The reviewer's probe: the same, broken by a sign-out between pull
    /// pages (marks kept) and a sign-in to the same account.
    @Test func aHeldNoteSurvivesASignOutBetweenPullPages() async throws {
        let link = "https://news.example.com/held-signout"
        let other = "https://news.example.com/other2"
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        phone.engine.forget(.signedIn(account: "user-a"))
        phone.saved.save(reading(link))
        phone.saved.save(reading(other))
        await phone.sync()
        await phone.sync()
        let row = try #require(phone.savedItems().first { $0.link == link })
        let long = Self.longNote()
        row.notes = long
        row.updatedAt = clock.now
        try phone.context.save()
        await phone.sync()
        clock.advance(60)
        server.write(.savedItems, savedRow(link, notes: "remote v0", at: ms(clock.now)))
        server.write(.savedItems, savedRow(other, notes: "other edit", at: ms(clock.now)))
        server.pageRows = 1
        let gets = Counter()
        server.onRequest = { @MainActor method, path in
            guard method == .get, path == SyncFakeServer.path(.savedItems) else { return }
            gets.value += 1
            if gets.value == 2 { phone.engine.forget(.signedOut) }
        }
        await phone.sync()
        server.onRequest = nil
        server.pageRows = nil
        clock.advance(3600)
        server.write(.savedItems, savedRow(link, notes: "remote v1", at: ms(clock.now)))
        phone.engine.forget(.signedIn(account: "user-a"))
        await phone.sync()
        await phone.sync()
        #expect(phone.savedItems().first { $0.link == link }?.notes == long, "the held long note was replaced")
        #expect(phone.engine.heldTooLong[.savedItems] == 1)
    }

    /// The reviewer's probe: the held note is edited while signed out and
    /// is still too long; another phone edits the notes after that; a
    /// sign-in to the same account. The long text never reached the server,
    /// so it is not replaced, even though last-writer-wins would replace it.
    @Test func aHeldNoteEditedWhileSignedOutSurvivesALaterRemoteEdit() async throws {
        let link = "https://news.example.com/held-edited"
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        phone.engine.forget(.signedIn(account: "user-a"))
        phone.saved.save(reading(link))
        await phone.sync()
        await phone.sync()
        let row = try #require(phone.savedItems().first)
        let long = Self.longNote()
        row.notes = long
        row.updatedAt = clock.now
        try phone.context.save()
        await phone.sync()
        #expect(phone.engine.heldTooLong[.savedItems] == 1)
        phone.engine.forget(.signedOut)
        clock.advance(60)
        let edited = String(long.dropLast(1))
        row.notes = edited
        row.updatedAt = clock.now
        try phone.context.save()
        clock.advance(60)
        server.write(.savedItems, savedRow(link, notes: "remote later", at: ms(clock.now)))
        phone.engine.forget(.signedIn(account: "user-a"))
        await phone.sync()
        await phone.sync()
        #expect(phone.savedItems().first?.notes == edited, "now: \(String(phone.savedItems().first?.notes.prefix(20) ?? ""))")
        #expect(phone.engine.heldTooLong[.savedItems] == 1)
    }

    // MARK: 3. The notes editor trims at whole characters

    /// One character in Swift's count, or the virama case proves nothing.
    @Test func theConjunctIsOneCharacter() {
        #expect(conjunct.count == 1)
        #expect(conjunct.utf16.count == 3)
    }

    /// The reviewer's probe: a flag inserted with one unit too few before
    /// old flags. A lone regional indicator would re-pair every old flag.
    @Test func aFlagCutAtTheCapNeverRepairsTheOldFlags() {
        let filler = String(repeating: conjunct, count: 1329) + "ab"
        let previous = filler + "\u{1F1FA}\u{1F1F8}\u{1F1EB}\u{1F1F7}"
        #expect(previous.utf16.count == 3997)
        let typed = filler + "\u{1F1E9}\u{1F1EA}" + "\u{1F1FA}\u{1F1F8}\u{1F1EB}\u{1F1F7}"
        let kept = SavedModel.fittedNotes(typed, previous: previous)
        #expect(Array(kept).suffix(2).map(String.init) == ["\u{1F1FA}\u{1F1F8}", "\u{1F1EB}\u{1F1F7}"])
        #expect(kept == previous)
    }

    /// The reviewer's probe: a family emoji pasted with 3 units left before
    /// an old emoji. A dangling joiner would swallow the old emoji.
    @Test func aFamilyCutAtTheCapNeverSwallowsTheOldEmoji() {
        let previous = String(repeating: conjunct, count: 1331) + "xx" + "\u{1F466}"
        #expect(previous.utf16.count == 3997)
        let typed = String(repeating: conjunct, count: 1331) + "xx" + family + "\u{1F466}"
        let kept = SavedModel.fittedNotes(typed, previous: previous)
        #expect(kept.last.map(String.init) == "\u{1F466}")
        #expect(kept.count >= previous.count)
        #expect(kept == previous)
    }

    /// The reviewer's probe: a conjunct pasted with 2 units left before an
    /// old consonant. A dangling virama would join the old letter.
    @Test func aConjunctCutAtTheCapNeverJoinsTheOldLetter() {
        let previous = String(repeating: conjunct, count: 1332) + "x" + "\u{0924}"
        #expect(previous.utf16.count == 3998)
        let typed = String(repeating: conjunct, count: 1332) + "x" + conjunct + "\u{0924}"
        let kept = SavedModel.fittedNotes(typed, previous: previous)
        #expect(kept.last.map(String.init) == "\u{0924}")
        #expect(kept == previous)
    }

    /// The reviewer's probe: a family typed at the end with 3 units left is
    /// taken whole or not at all.
    @Test func aFamilyAtTheEndIsTakenWholeOrNotAtAll() {
        let previous = String(repeating: conjunct, count: 1332) + "x"
        let kept = SavedModel.fittedNotes(previous + family, previous: previous)
        #expect(kept == previous || kept == previous + family, "partial family kept: \(kept.unicodeScalars.suffix(3).map { String($0.value, radix: 16) })")
    }

    /// A paste of whole characters is still trimmed to what fits, at a
    /// character boundary, and never joins the text after it.
    @Test func aPasteOfFlagsIsTrimmedToWholeFlags() {
        let filler = String(repeating: conjunct, count: 1329) + "ab"
        let previous = filler + "\u{1F1FA}\u{1F1F8}"
        #expect(previous.utf16.count == 3993)
        let pasted = "\u{1F1E9}\u{1F1EA}\u{1F1EB}\u{1F1F7}"
        let kept = SavedModel.fittedNotes(filler + pasted + "\u{1F1FA}\u{1F1F8}", previous: previous)
        #expect(kept == filler + "\u{1F1E9}\u{1F1EA}" + "\u{1F1FA}\u{1F1F8}")
        let families = String(repeating: "a", count: 1990) + family + family + "b"
        #expect(SavedModel.fittedNotes(families, previous: String(repeating: "a", count: 1990) + "b") == String(repeating: "a", count: 1990) + family + family + "b")
        // 21 units left: two families (16) fit, a third (8) does not.
        let deva = String(repeating: conjunct, count: 1326)
        #expect((deva + "b").utf16.count == 3979)
        let keptFamilies = SavedModel.fittedNotes(deva + family + family + family + "b", previous: deva + "b")
        #expect(keptFamilies == deva + family + family + "b")
    }
}
