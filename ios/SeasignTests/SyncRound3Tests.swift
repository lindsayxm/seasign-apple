import Foundation
import HTTPTypes
import SwiftData
import Testing

@testable import Seasign

// Task 237 rework round 3: the lead's rulings A to G, each from the
// reviewer's second-round probes, adjusted where a ruling settles what is
// expected (a deletion made while signed out now reaches the SAME account;
// a held note keeps its own text; partial restores stay a known limit).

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

/// The server's stored rows of a table, to write back after a wipe (a
/// restore, or another account's data coming back).
private func snapshot(_ server: SyncFakeServer, _ table: SyncTable) -> [[String: Any]] {
    server.stored(table).sorted { $0.value.revision < $1.value.revision }.map { id, row in
        var json: [String: Any] = ["id": id, "updatedAt": row.updatedAt]
        if row.deleted { json["deleted"] = true } else { for (key, value) in row.values { json[key] = value } }
        return json
    }
}

/// A Devanagari conjunct: one character, three UTF-16 units.
private let conjunct = "\u{0915}\u{094D}\u{0937}"

@Suite(.serialized) @MainActor struct SyncRound3Tests {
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

    // MARK: A. The notes editor never shortens what the person did not delete

    /// The reviewer's probe: a note already over the UTF-16 cap (typed
    /// under the old editor). Typing is refused, at the end or in the
    /// middle; deleting is taken; nothing is cut.
    @Test func editingANoteOverTheUnitCapKeepsItsTail() throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        phone.saved.save(reading("https://news.example.com/long-edit"))
        let row = try #require(phone.savedItems().first)
        let long = String(repeating: conjunct, count: 1800)
        row.notes = long
        try phone.context.save()
        let model = phone.saved
        let id = row.id
        #expect(model.notes(for: id) == long)
        #expect(model.editNotes(long + "!", for: id) == long)
        let middle = long.index(long.startIndex, offsetBy: 900)
        #expect(model.editNotes(String(long[..<middle]) + "x" + String(long[middle...]), for: id) == long)
        let shorter = String(long.dropLast(5))
        #expect(model.editNotes(shorter, for: id) == shorter)
        model.flushNotes()
        #expect(phone.savedItems().first?.notes == shorter)
    }

    /// A merged note over 2000 characters: typing refused, a deletion in
    /// the middle taken with the tail kept.
    @Test func editingAMergedNoteOverTheCharacterLimitKeepsItsTail() throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        phone.saved.save(reading("https://news.example.com/merged-edit"))
        let row = try #require(phone.savedItems().first)
        let merged = String(repeating: "a", count: 1500) + "\n\n" + String(repeating: "b", count: 1500)
        row.notes = merged
        try phone.context.save()
        let model = phone.saved
        #expect(model.editNotes(merged + "!", for: row.id) == merged)
        let cut = String(repeating: "a", count: 1400) + "\n\n" + String(repeating: "b", count: 1500)
        #expect(model.editNotes(cut, for: row.id) == cut)
    }

    /// Growth past the limit takes only the part of the new text that fits;
    /// the text already there stays whole, wherever the paste lands.
    @Test func aPastePastTheLimitNeverCutsTheTextAlreadyThere() throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        phone.saved.save(reading("https://news.example.com/paste"))
        let row = try #require(phone.savedItems().first)
        let old = String(repeating: "o", count: 1986) + "TAIL"
        row.notes = old
        try phone.context.save()
        let model = phone.saved
        let paste = String(repeating: "p", count: 30)
        #expect(model.editNotes(paste + old, for: row.id) == String(repeating: "p", count: 10) + old)
    }

    /// A field whose text grew in two places at once (a refused character
    /// still on screen, an undo): nothing between the two is taken as
    /// replaced; the note comes back whole.
    @Test func growthInTwoPlacesNeverCutsWhatLiesBetween() throws {
        let merged = String(repeating: "a", count: 1500) + "\n\n" + String(repeating: "b", count: 1500)
        var twice = Array(merged)
        twice.insert("y", at: 2900)
        twice.insert("x", at: 100)
        #expect(SavedModel.fittedNotes(String(twice), previous: merged) == merged)
        let full = String(repeating: "o", count: 1000) + String(repeating: "p", count: 1000)
        var both = Array(full)
        both.insert("y", at: 1900)
        both.insert("x", at: 100)
        #expect(SavedModel.fittedNotes(String(both), previous: full) == full)
        // A pure insertion still takes what fits.
        #expect(SavedModel.fittedNotes("xy" + String(repeating: "o", count: 1999), previous: String(repeating: "o", count: 1999)).count == 2000)
    }

    /// The counter counts by whichever cap binds and never goes below zero.
    @Test func theCounterCountsByTheCapThatBindsAndIsNeverNegative() {
        #expect(SavedModel.notesCounter("short") == nil)
        #expect(SavedModel.notesCounter(String(repeating: "a", count: 1900))?.text == "100 characters left")
        // 1300 conjuncts: 700 characters left, but only 100 UTF-16 units.
        #expect(SavedModel.notesCounter(String(repeating: conjunct, count: 1300))?.text == "100 characters left")
        #expect(SavedModel.notesCounter(String(repeating: conjunct, count: 1333))?.text == "1 character left")
        let unitsFull = SavedModel.notesCounter(String(repeating: conjunct, count: 1333) + "a")
        #expect(unitsFull?.text == "Notes are full")
        #expect(unitsFull?.warning == true)
        #expect(SavedModel.notesCounter(String(repeating: "a", count: 2000))?.text == "Notes are full (2,000 characters)")
        // Over a cap (a merged note, an old one): full, never negative.
        let merged = String(repeating: "a", count: 1500) + "\n\n" + String(repeating: "b", count: 1500)
        #expect(SavedModel.notesCounter(merged)?.text == "Notes are full (2,000 characters)")
        #expect(SavedModel.notesCounter(String(repeating: conjunct, count: 1500))?.text == "Notes are full")
    }

    // MARK: B. A held too-long note takes in no remote note versions

    /// The reviewer's probe: four edits elsewhere while this phone's note is
    /// held as too long. The note stays exactly as typed; the other fields
    /// follow the server; it stays held and counted, and syncs once short.
    /// Changed by the task 242 review (ruling 2): once short, it is merged
    /// with the latest remote version it met (never pushed over it), so the
    /// server gets both (was: "short now" alone, "remote version 3" gone).
    @Test func aHeldTooLongNoteKeepsItsOwnTextWhileOtherFieldsMerge() async throws {
        let link = "https://news.example.com/held-growth"
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        phone.saved.save(reading(link))
        await phone.sync()
        let row = try #require(phone.savedItems().first)
        let long = "LONG " + String(repeating: conjunct, count: 1500)
        row.notes = long
        row.updatedAt = clock.now
        try phone.context.save()
        await phone.sync()
        #expect(phone.engine.heldTooLong[.savedItems] == 1)
        for edit in 0..<4 {
            clock.advance(60)
            server.write(.savedItems, savedRow(link, notes: "remote version \(edit)", at: ms(clock.now), title: "Retitled \(edit)"))
            await phone.sync()
        }
        let after = try #require(phone.savedItems().first)
        #expect(after.notes == long)
        #expect(after.title == "Retitled 3")
        #expect(phone.engine.heldTooLong[.savedItems] == 1)
        #expect(server.live(.savedItems).values.first?.values["notes"] as? String == "remote version 3")

        clock.advance(60)
        after.notes = "short now"
        after.updatedAt = clock.now
        try phone.context.save()
        await phone.sync()
        #expect(phone.engine.heldTooLong[.savedItems] == nil)
        #expect(phone.savedItems().first?.notes == "remote version 3\n\nshort now")
        #expect(server.live(.savedItems).values.first?.values["notes"] as? String == "remote version 3\n\nshort now")
    }

    // MARK: D. A merge never appends what the other text already holds

    // Changed by the task 242 review (ruling 3): one text holds another
    // only when equal once cleaned or as whole paragraphs, never inside a
    // line or a word. Both tests below had this phone's text inside one of
    // the server's lines, and expected it absorbed; it is now appended
    // (repeated text, never a note gone as a note).

    /// This phone's notes (later, never synced, with a hidden character)
    /// are inside one of the server's lines: appended after this phone's.
    @Test func aFirstUploadAppendsNotesTheServersCopyHoldsOnlyInsideALine() async throws {
        let link = "https://news.example.com/contained-later-here"
        server.write(.savedItems, savedRow(link, notes: "first thought, then more", at: ms(clock.now) - 60_000))
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        phone.saved.save(reading(link))
        let row = try #require(phone.savedItems().first)
        row.notes = "first\u{200B} thought"
        row.updatedAt = clock.now
        try phone.context.save()
        await phone.sync()
        await phone.sync()
        #expect(phone.savedItems().first?.notes == "first\u{200B} thought\n\nfirst thought, then more")
        #expect(server.live(.savedItems).values.first?.values["notes"] as? String == "first thought\n\nfirst thought, then more")
    }

    /// The same as whole paragraphs: nothing appended.
    @Test func aFirstUploadDoesNotAppendNotesTheServersCopyHoldsAsAParagraph() async throws {
        let link = "https://news.example.com/contained-paragraph-here"
        server.write(.savedItems, savedRow(link, notes: "first thought\n\nthen more", at: ms(clock.now) - 60_000))
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        phone.saved.save(reading(link))
        let row = try #require(phone.savedItems().first)
        row.notes = "first\u{200B} thought"
        row.updatedAt = clock.now
        try phone.context.save()
        await phone.sync()
        await phone.sync()
        #expect(phone.savedItems().first?.notes == "first thought\n\nthen more")
        #expect(server.live(.savedItems).values.first?.values["notes"] as? String == "first thought\n\nthen more")
    }

    /// The server's copy is later and holds this phone's notes (which differ
    /// only by a hidden character) inside a line: appended after it.
    @Test func aFirstUploadAppendsNotesTheServersLaterCopyHoldsOnlyInsideALine() async throws {
        let link = "https://news.example.com/contained-later-there"
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        phone.saved.save(reading(link))
        let row = try #require(phone.savedItems().first)
        row.notes = "mine\u{200B}"
        row.updatedAt = clock.now
        try phone.context.save()
        server.write(.savedItems, savedRow(link, notes: "mine, and more", at: ms(clock.now) + 60_000))
        await phone.sync()
        await phone.sync()
        #expect(phone.savedItems().first?.notes == "mine, and more\n\nmine\u{200B}")
        #expect(server.live(.savedItems).values.first?.values["notes"] as? String == "mine, and more\n\nmine")
    }

    // MARK: E. A push that applied rows is followed by a pull

    /// The reviewer's cursor-lag probe, in a size the removal guard covers:
    /// a restore right after this phone's push. The cycle that pushed pulled
    /// again, so its cursor is past its own rows, the restore is seen as a
    /// reset, and the rows go up again.
    @Test func aRestoreRightAfterAPushStillGetsThePushedRowsBack() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        for i in 0..<20 { _ = phone.addItem("Old \(i)") }
        await phone.sync()
        await phone.sync()
        let restorePoint = snapshot(server, .listItems)
        clock.advance(3600)
        for i in 0..<6 { _ = phone.addItem("New \(i)") }
        server.clearRequests()
        await phone.sync()
        #expect(server.live(.listItems).count == 26)
        let listRequests = server.requests.filter { $0.path == SyncFakeServer.path(.listItems) }.map(\.method)
        #expect(listRequests == [.get, .post, .get], "\(listRequests)")

        server.wipeAccount()
        for row in restorePoint { server.write(.listItems, row) }
        for _ in 0..<3 {
            clock.advance(120)
            await phone.sync()
        }
        #expect(phone.items().count == 26)
        #expect(server.live(.listItems).count == 26)
        let second = try SyncTestPhone(server: server, clock: clock, seeded: false)
        await second.sync()
        #expect(second.items().count == 26)
    }

    // MARK: F. A full pull that returns nothing removes nothing

    /// The reviewer's probe: a restore to an empty server, a typical person
    /// (2 calendar links, 3 starter sites, 5 list items, 2 saved articles
    /// with notes). Nothing is removed; everything goes up again.
    @Test func anEmptyRestoreRemovesNothingForATypicalPerson() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock)
        _ = EventsStore(context: phone.context).insert(CalendarLink(name: "Family", url: "https://cal.example.com/family-secret.ics", createdAt: clock.now))
        _ = EventsStore(context: phone.context).insert(CalendarLink(name: "Work", url: "https://cal.example.com/work-secret.ics", createdAt: clock.now))
        for i in 0..<3 { _ = phone.addItem("Mine \(i)") }
        for i in 0..<2 { phone.saved.save(reading("https://news.example.com/a\(i)")) }
        for row in phone.savedItems() {
            row.notes = "my notes on \(row.link)"
            row.updatedAt = clock.now
        }
        try phone.context.save()
        await phone.sync()
        await phone.sync()
        server.wipeAccount()
        await phone.sync()
        await phone.sync()
        #expect(phone.links().count == 2)
        #expect(phone.sites().count == 3)
        #expect(phone.items().count == 5)
        #expect(phone.savedItems().count == 2)
        #expect(phone.savedItems().allSatisfy { $0.notes.hasPrefix("my notes on") })
        #expect(server.live(.calendarLinks).count == 2)
        #expect(server.live(.sites).count == 3)
        #expect(server.live(.listItems).count == 5)
        #expect(server.live(.savedItems).count == 2)
    }

    // MARK: G. The one-time starter re-key checks the seed time

    /// The reviewer's probe: before task 237 the person deleted the starter
    /// "Go outside" and typed a line of that title later; the account holds
    /// the starter's deletion. Their line is not taken for the starter.
    @Test func aPre237LineTypedLikeTheStarterIsNotTakenForIt() async throws {
        let files = try TemporaryStore()
        defer { files.remove() }
        try files.writePre237(zip: nil, hue: nil, starter: .goOutsideTypedLater)
        server.write(.listItems, ["id": SyncIDs.wire(SyncIDs.goOutside), "updatedAt": ms(clock.now), "deleted": true])
        let opened = try StarterContent.open(files.files, now: clock.now)
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false, store: opened.container)
        #expect(!phone.items().contains { $0.id == SyncIDs.goOutside })
        await phone.sync()
        await phone.sync()
        #expect(phone.listTitles().contains("Go outside"))
        #expect(server.live(.listItems).values.contains { $0.values["title"] as? String == "Go outside" })
    }

    /// With no starter site left to tell the seed time, nothing is re-keyed.
    @Test func withNoStarterSiteLeftTheStarterLineKeepsItsOwnID() throws {
        let files = try TemporaryStore()
        defer { files.remove() }
        try files.writePre237(zip: nil, hue: nil, starter: .seeded)
        do {
            let container = try ModelContainer(
                for: Schema([Task236Schema.Settings.self, ListItem.self, Task236Schema.CalendarLink.self, Task236Schema.Site.self, SavedItem.self, SearchCount.self, GoogleAccount.self, GoogleCalendarChoice.self]),
                configurations: [ModelConfiguration("user", schema: Schema([Task236Schema.Settings.self, ListItem.self, Task236Schema.CalendarLink.self, Task236Schema.Site.self, SavedItem.self, SearchCount.self, GoogleAccount.self, GoogleCalendarChoice.self]), url: files.files.user)]
            )
            let context = ModelContext(container)
            for site in try context.fetch(FetchDescriptor<Task236Schema.Site>()) { context.delete(site) }
            try context.save()
        }
        let opened = try StarterContent.open(files.files, now: clock.now)
        let lists = try ModelContext(opened.container).fetch(FetchDescriptor<ListItem>())
        #expect(lists.contains { $0.title == "Go outside" })
        #expect(!lists.contains { $0.id == SyncIDs.goOutside })
    }

    // MARK: C. A session end keeps what sync knows for the same account

    /// The reviewer's probe, through the account: deleted while signed out,
    /// signed in again to the SAME account. The deletion reaches the server
    /// and the article does not come back.
    @Test func aDeletionMadeWhileSignedOutReachesTheSameAccount() async throws {
        let harness = AccountHarness(.base, defaults: MemoryDefaults())
        harness.stub.answer(AccountStub.signIn, AccountStub.signedIn(user: "user-a"))
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        SeasignApp.wireSync(phone.engine, subscription: harness.subscription, account: harness.account, models: models(phone.context))
        await harness.account.signIn()
        #expect(harness.account.sessionStatus == .present)
        let link = "https://news.example.com/unsave-me"
        phone.saved.save(reading(link))
        await phone.sync()
        #expect(server.live(.savedItems).count == 1)

        await harness.account.signOut()
        #expect(harness.account.sessionStatus == .absent)
        phone.saved.remove(try #require(phone.saved.entries.first).id)
        await harness.account.signIn()
        #expect(harness.account.sessionStatus == .present)
        await phone.sync()
        await phone.sync()
        #expect(phone.savedItems().isEmpty, "the unsaved article came back")
        #expect(server.stored(.savedItems)[SyncIDs.wire(SyncIDs.saved(link: link))]?.deleted == true)
    }

    /// The reviewer's probe: signed out and in again to the same account
    /// four times, the notes rewritten on another phone between. This phone
    /// takes each rewrite; its old note is never appended again.
    @Test func notesAreNotAppendedAgainAtASignInToTheSameAccount() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        phone.engine.forget(.signedIn(account: "user-a"))
        phone.saved.save(reading("https://news.example.com/growth"))
        let row = try #require(phone.savedItems().first)
        row.notes = "mine\u{200B}"
        row.updatedAt = clock.now
        try phone.context.save()
        await phone.sync()
        await phone.sync()
        let other = try SyncTestPhone(server: server, clock: clock, seeded: false)
        await other.sync()
        for cycle in 0..<4 {
            phone.engine.forget(.signedOut)
            let theirs = try #require(other.savedItems().first)
            theirs.notes = "rewritten elsewhere \(cycle)"
            theirs.updatedAt = clock.now.addingTimeInterval(1)
            try other.context.save()
            await other.sync()
            phone.engine.forget(.signedIn(account: "user-a"))
            await phone.sync()
            await phone.sync()
            await other.sync()
        }
        #expect(phone.savedItems().first?.notes == "rewritten elsewhere 3")
        #expect(server.live(.savedItems).values.first?.values["notes"] as? String == "rewritten elsewhere 3")
    }

    /// Sign-out keeps the marks, the cursors and the deletions made after
    /// it; a sign-in to the same account finds them all.
    @Test func aSignInToTheSameAccountContinuesWithWhatWasKept() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        phone.engine.forget(.signedIn(account: "user-a"))
        let id = phone.addItem("Kept").id
        await phone.sync()
        await phone.sync()
        let marks = phone.marks().count
        let cursor = phone.cursor(.listItems)
        #expect(marks > 0)
        #expect(cursor != nil)
        phone.engine.forget(.signedOut)
        #expect(phone.marks().count == marks)
        #expect(phone.cursor(.listItems) == cursor)
        phone.lists.delete(try #require(phone.items().first { $0.id == id }))
        #expect(phone.tombstones().contains { $0.rowID == SyncIDs.wire(id) })
        phone.engine.forget(.signedIn(account: "user-a"))
        #expect(phone.tombstones().contains { $0.rowID == SyncIDs.wire(id) })
        #expect(phone.cursor(.listItems) == cursor)
        await phone.sync()
        #expect(server.stored(.listItems)[SyncIDs.wire(id)]?.deleted == true)
    }

    /// A sign-in to another account, or to one the answer did not name,
    /// wipes what was kept: no deletion or mark of A reaches it.
    @Test func aSignInToAnotherOrAnUnknownAccountWipesWhatWasKept() async throws {
        for next in ["user-b", nil] as [String?] {
            let server = SyncFakeServer()
            let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
            phone.engine.forget(.signedIn(account: "user-a"))
            let id = phone.addItem("A's").id
            await phone.sync()
            await phone.sync()
            phone.engine.forget(.signedOut)
            phone.lists.delete(try #require(phone.items().first { $0.id == id }))
            #expect(!phone.tombstones().isEmpty)
            phone.engine.forget(.signedIn(account: next))
            #expect(phone.tombstones().isEmpty)
            #expect(phone.marks().isEmpty)
            #expect(phone.cursor(.listItems) == nil)
        }
    }

    /// A, sign-out, B, sign-out, A again: A's kept state was wiped at B's
    /// sign-in, and B's at A's, so nothing stale is pushed to A.
    @Test func aThenBThenASendsNothingStaleToA() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        phone.engine.forget(.signedIn(account: "user-a"))
        let x = phone.addItem("X").id
        let y = phone.addItem("Y").id
        await phone.sync()
        await phone.sync()
        phone.engine.forget(.signedOut)
        phone.lists.delete(try #require(phone.items().first { $0.id == x }))
        let accountA = snapshot(server, .listItems)

        server.wipeAccount()
        phone.engine.forget(.signedIn(account: "user-b"))
        #expect(phone.tombstones().isEmpty)
        #expect(phone.marks().isEmpty)
        await phone.sync()
        await phone.sync()
        #expect(server.live(.listItems).count == 1)
        phone.engine.forget(.signedOut)
        phone.lists.delete(try #require(phone.items().first { $0.id == y }))
        #expect(!phone.tombstones().isEmpty)

        server.wipeAccount()
        for row in accountA { server.write(.listItems, row) }
        phone.engine.forget(.signedIn(account: "user-a"))
        #expect(phone.tombstones().isEmpty)
        #expect(phone.marks().isEmpty)
        server.clearRequests()
        await phone.sync()
        await phone.sync()
        let deletions = server.pushes(SyncFakeServer.path(.listItems)).flatMap { ($0.json?["rows"] as? [[String: Any]]) ?? [] }.filter { $0["deleted"] as? Bool == true }
        #expect(deletions.isEmpty)
        #expect(server.live(.listItems)[SyncIDs.wire(x)] != nil)
        #expect(server.live(.listItems)[SyncIDs.wire(y)] != nil)
    }

    /// A relaunch while signed out keeps what was kept for the account.
    @Test func aRelaunchWhileSignedOutKeepsWhatWasKept() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        phone.engine.forget(.signedIn(account: "user-a"))
        let id = phone.addItem("Kept").id
        await phone.sync()
        await phone.sync()
        phone.engine.forget(.signedOut)

        let relaunched = try SyncTestPhone(server: server, clock: clock, seeded: false, defaults: phone.defaults, store: phone.container)
        relaunched.engine.forgetIfSignedOut(.absent)
        #expect(!relaunched.marks().isEmpty)
        relaunched.lists.delete(try #require(relaunched.items().first { $0.id == id }))
        relaunched.engine.forget(.signedIn(account: "user-a"))
        await relaunched.sync()
        #expect(server.stored(.listItems)[SyncIDs.wire(id)]?.deleted == true)
    }

    /// Through the account: a 401 keeps; Sign in with Apple revoked and an
    /// account deletion wipe.
    @Test func a401KeepsWhileARevokeOrADeletionWipes() async throws {
        let harness = AccountHarness(.base, defaults: MemoryDefaults())
        harness.stub.answer(AccountStub.signIn, AccountStub.signedIn(user: "user-a"))
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        SeasignApp.wireSync(phone.engine, subscription: harness.subscription, account: harness.account, models: models(phone.context))
        await harness.account.signIn()
        _ = phone.addItem("Row")
        await phone.sync()
        await phone.sync()
        #expect(!phone.marks().isEmpty)

        harness.account.sessionDidEnd()
        #expect(!phone.marks().isEmpty, "a 401 wiped the marks")

        await harness.account.signIn()
        #expect(harness.account.sessionStatus == .present)
        #expect(!phone.marks().isEmpty)
        harness.apple.state = .revoked
        await harness.account.checkAppleSignIn()
        #expect(harness.account.sessionStatus == .absent)
        #expect(phone.marks().isEmpty)
        #expect(phone.cursor(.listItems) == nil)

        harness.apple.state = .authorized
        await harness.account.signIn()
        await phone.sync()
        #expect(!phone.marks().isEmpty)
        await harness.account.deleteAccount()
        #expect(harness.account.sessionStatus == .absent)
        #expect(phone.marks().isEmpty)
        #expect(phone.tombstones().isEmpty)
        #expect(phone.cursor(.listItems) == nil)
    }

    /// The store as 6972fbb left it (every model of today but `SyncOwner`),
    /// on real files: it opens with `SyncOwner` added, every row kept and no
    /// owner, so the first sign-in after the update wipes as for an unknown
    /// account, and the owner it names is saved and read back.
    @Test func aStoreFromBeforeOwnersOpensAndItsFirstSignInWipes() async throws {
        let files = try TemporaryStore()
        defer { files.remove() }
        let itemID = UUID()
        do {
            let user = SeasignSchema.userModels.filter { ObjectIdentifier($0) != ObjectIdentifier(SyncOwner.self) }
            #expect(user.count == SeasignSchema.userModels.count - 1)
            let old = try ModelContainer(
                for: Schema(user + SeasignSchema.cacheModels),
                configurations: [
                    ModelConfiguration("user", schema: Schema(user), url: files.files.user),
                    ModelConfiguration("cache", schema: Schema(SeasignSchema.cacheModels), url: files.files.cache),
                ]
            )
            let context = ModelContext(old)
            context.insert(ListItem(id: itemID, kind: .todo, title: "Before owners", createdAt: clock.now))
            let mark = SyncMark(table: SyncTable.listItems.rawValue, rowID: SyncIDs.wire(itemID))
            mark.serverUpdatedAt = ms(clock.now)
            context.insert(mark)
            context.insert(SyncTombstone(table: SyncTable.sites.rawValue, rowID: SyncIDs.wire(UUID()), deletedAt: ms(clock.now)))
            context.insert(StoreMigration(name: SyncRekey.onceName, doneAt: clock.now))
            try context.save()
        }
        let opened = try StarterContent.open(files.files, now: clock.now)
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false, store: opened.container)
        #expect(phone.items().contains { $0.id == itemID })
        #expect(phone.marks().count == 1)
        #expect(phone.tombstones().count == 1)
        #expect(try phone.context.fetchCount(FetchDescriptor<SyncOwner>()) == 0)
        phone.engine.forgetIfSignedOut(.present)
        phone.engine.forget(.signedIn(account: "user-a"))
        #expect(phone.marks().isEmpty)
        #expect(phone.tombstones().isEmpty)
        let reopened = try StarterContent.open(files.files, now: clock.now)
        #expect(try ModelContext(reopened.container).fetch(FetchDescriptor<SyncOwner>()).map(\.account) == ["user-a"])
    }

    /// The sign-in answer names the account (`user.id` in the body).
    @Test func theSignInAnswerNamesTheAccount() async throws {
        let stub = AccountStub()
        let auth = AuthClient(serverURL: URL(string: "https://example.test")!, transport: stub, needsHTTPS: true)
        let token = try #require(SessionToken(AccountStub.bearer))
        stub.answer(AccountStub.signIn, AccountStub.signedIn(user: "user-a"))
        #expect(await auth.signIn(identityToken: try #require(AppleSecret("fake-identity-token-1")), nonce: "n") == .signedIn(token, account: "user-a"))
        stub.answer(AccountStub.signIn, AccountStub.signedIn(user: nil))
        #expect(await auth.signIn(identityToken: try #require(AppleSecret("fake-identity-token-2")), nonce: "n") == .signedIn(token, account: nil))
    }
}
