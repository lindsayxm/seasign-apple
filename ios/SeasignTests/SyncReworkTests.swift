import Foundation
import HTTPTypes
import SwiftData
import Testing

@testable import Seasign

// Task 237 rework: each of the reviewer's probes as a test, over the real
// `SeasignAPI` and `SyncFakeServer`. Edits and deletions "during" a push or
// a pull are made from the fake server's `onRequest` hook, which runs on
// the main actor while the request is out, before its answer.

/// Fires once.
@MainActor
final class HookOnce {
    private(set) var fired = false
    func first() -> Bool {
        defer { fired = true }
        return !fired
    }
}

/// Counts requests from the hook.
final class RequestCount: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    @discardableResult
    func add(_ method: HTTPRequest.Method, _ path: String) -> Int {
        lock.withLock {
            let key = "\(method.rawValue) \(path)"
            counts[key, default: 0] += 1
            return counts[key]!
        }
    }
    func count(_ method: HTTPRequest.Method, _ path: String) -> Int {
        lock.withLock { counts["\(method.rawValue) \(path)"] ?? 0 }
    }
}

private func row(_ id: UUID, _ title: String, at time: Int, kind: String = "do", done: Bool = false, created: Int? = nil) -> [String: Any] {
    ["id": SyncIDs.wire(id), "updatedAt": time, "kind": kind, "title": title, "isDone": done, "createdAt": created ?? time]
}

private func readingItem(_ link: String) -> ReadingItem {
    ReadingItem(link: link, title: "A headline", source: "Example", published: Date(timeIntervalSince1970: 1_795_000_000), dateSource: .published, excerpt: nil, category: "Sci")
}

private func savedRow(_ link: String, notes: String, at time: Int) -> [String: Any] {
    [
        "id": SyncIDs.wire(SyncIDs.saved(link: link)), "updatedAt": time, "link": link, "title": "A headline", "source": "Example",
        "published": 1_795_000_000_000, "dateSource": "published", "excerpt": NSNull(), "category": "Sci", "notes": notes,
        "savedAt": time, "origin": "site", "interest": NSNull(),
    ]
}

private func siteRow(_ url: String, title: String, at time: Int) -> [String: Any] {
    ["id": SyncIDs.wire(SyncIDs.site(url: url)), "updatedAt": time, "url": url, "title": title, "category": "C", "mode": "links", "feedUrl": NSNull(), "createdAt": time]
}

private func ms(_ date: Date) -> Int { SyncTime.ms(date) }

@Suite(.serialized) @MainActor struct SyncReworkTests {
    let server = SyncFakeServer()
    let clock = SyncTestClock()

    private func item(_ phone: SyncTestPhone, _ id: UUID) -> ListItem? { phone.items().first { $0.id == id } }

    // MARK: Item 1: decisions from the row's current state

    /// The reviewer's probe: another phone changed a row at T; during this
    /// phone's pull the person edits it at T+2 s. The edit stays (it was
    /// replaced by the older REMOTE before) and is pushed.
    @Test func anEditMadeDuringAPullIsKeptAndPushed() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let id = phone.addItem("Original").id
        await phone.sync()
        clock.advance(5)
        let remote = ms(clock.now)
        server.write(.listItems, row(id, "REMOTE", at: remote))
        let once = HookOnce()
        server.onRequest = { @MainActor method, path in
            guard method == .get, path == SyncFakeServer.path(.listItems), once.first(), let mine = phone.items().first(where: { $0.id == id }) else { return }
            mine.title = "MINE"
            mine.updatedAt = SyncTime.date(remote + 2000)
            try? phone.context.save()
        }
        await phone.sync()
        server.onRequest = nil
        #expect(item(phone, id)?.title == "MINE")
        await phone.sync()
        #expect(server.live(.listItems)[SyncIDs.wire(id)]?.values["title"] as? String == "MINE")
        #expect(item(phone, id)?.title == "MINE")
    }

    /// A deletion made during a pull that brings the row (changed elsewhere
    /// earlier) is not undone, and its tombstone goes on the next push.
    @Test func aDeletionMadeDuringAPullIsNotUndone() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let id = phone.addItem("Doomed here").id
        await phone.sync()
        clock.advance(5)
        server.write(.listItems, row(id, "Changed elsewhere", at: ms(clock.now)))
        clock.advance(2)
        let once = HookOnce()
        server.onRequest = { @MainActor method, path in
            guard method == .get, path == SyncFakeServer.path(.listItems), once.first(), let mine = phone.items().first(where: { $0.id == id }) else { return }
            phone.lists.delete(mine)
        }
        await phone.sync()
        server.onRequest = nil
        #expect(item(phone, id) == nil)
        await phone.sync()
        #expect(item(phone, id) == nil)
        #expect(server.stored(.listItems)[SyncIDs.wire(id)]?.deleted == true)
    }

    /// One phone, its clock 60 s ahead of the server's (the server clamps):
    /// an edit made during the pull that brings back the echo of its own
    /// push is kept (the echo, with the server's earlier time, replaced it).
    @Test func withThePhoneAheadAnEditDuringTheEchosPullIsKept() async throws {
        server.clockSource = { [clock] in SyncTime.ms(clock.now) - 60_000 }
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        await phone.sync()
        let id = phone.addItem("Typed").id
        // The first pull of list items after their push brings the echo
        // back with the server's (earlier) time; the edit lands during it.
        let posted = HookOnce()
        let once = HookOnce()
        server.onRequest = { @MainActor method, path in
            guard path == SyncFakeServer.path(.listItems) else { return }
            if method == .post { _ = posted.first(); return }
            guard posted.fired, once.first(), let mine = phone.items().first(where: { $0.id == id }) else { return }
            mine.title = "Typed, then changed"
            mine.updatedAt = phone.clock.now
            try? phone.context.save()
        }
        await phone.sync()
        await phone.sync()
        server.onRequest = nil
        #expect(item(phone, id)?.title == "Typed, then changed")
        await phone.sync()
        #expect(server.live(.listItems)[SyncIDs.wire(id)]?.values["title"] as? String == "Typed, then changed")
    }

    // MARK: Item 2: the starter re-key runs once

    /// The reviewer's probe: the starter was deleted and that deletion
    /// synced; the person types "Go outside" themselves; a relaunch; three
    /// cycles. Their line keeps its own ID and stays on both sides.
    @Test func aLineTypedAfterTheStarterWasDeletedSurvivesARelaunch() async throws {
        let files = try TemporaryStore()
        defer { files.remove() }
        let first = try StarterContent.open(files.files, now: clock.now)
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false, store: first.container)
        let starter = try #require(phone.items().first { $0.id == SyncIDs.goOutside })
        phone.lists.delete(starter)
        await phone.sync()
        #expect(server.stored(.listItems)[SyncIDs.wire(SyncIDs.goOutside)]?.deleted == true)
        clock.advance(60)
        let mine = phone.addItem("Go outside").id

        let relaunched = try StarterContent.open(files.files, now: clock.now)
        let after = try SyncTestPhone(server: server, clock: clock, seeded: false, defaults: phone.defaults, store: relaunched.container)
        #expect(after.items().contains { $0.id == mine && $0.title == "Go outside" })
        #expect(!after.items().contains { $0.id == SyncIDs.goOutside })
        for _ in 0..<3 { await after.sync() }
        #expect(after.items().contains { $0.id == mine && $0.title == "Go outside" })
        #expect(server.live(.listItems)[SyncIDs.wire(mine)]?.values["title"] as? String == "Go outside")
    }

    // MARK: Item 3: settings chosen before sync are stamped

    /// The reviewer's probe: an old phone with zip 10001 and hue 200 from
    /// before sync; a fresh phone signs in first; the old phone's choices
    /// win on both.
    @Test func settingsChosenBeforeSyncBeatAFreshPhonesDefaults() async throws {
        let files = try TemporaryStore()
        defer { files.remove() }
        try files.writePre237(zip: "10001", hue: 200)
        let opened = try StarterContent.open(files.files, now: clock.now)
        let old = try SyncTestPhone(server: server, clock: clock, seeded: false, store: opened.container)

        let fresh = try SyncTestPhone(server: server, clock: clock)
        await fresh.sync()
        await old.sync()
        #expect(old.settings().zip == "10001")
        #expect(old.settings().hudHue == 200)
        #expect(server.setting("zip")?.value as? String == "10001")
        await fresh.sync()
        #expect(fresh.settings().zip == "10001")
        #expect(fresh.settings().hudHue == 200)
    }

    // MARK: Item 4: notes are never blanked by the first upload

    /// The reviewer's probe: the same article saved later, with no notes,
    /// on another phone that synced first. This phone's notes are kept and
    /// reach the server and the other phone.
    @Test func theFirstUploadKeepsNotesWhenTheServersCopyIsLater() async throws {
        let link = "https://news.example.com/kept-notes"
        let mine = try SyncTestPhone(server: server, clock: clock, seeded: false)
        mine.saved.save(readingItem(link))
        let row = try #require(mine.savedItems().first)
        row.notes = "my notes"
        row.updatedAt = clock.now
        try mine.context.save()
        clock.advance(60)
        let other = try SyncTestPhone(server: server, clock: clock, seeded: false)
        other.saved.save(readingItem(link))
        await other.sync()

        await mine.sync()
        #expect(mine.savedItems().first?.notes.contains("my notes") == true)
        await mine.sync()
        #expect((server.live(.savedItems).values.first?.values["notes"] as? String)?.contains("my notes") == true)
        await other.sync()
        #expect(other.savedItems().first?.notes.contains("my notes") == true)
    }

    /// The other way round: this phone's copy is later, the server's has
    /// notes of its own. Neither phone's notes are lost.
    @Test func theFirstUploadKeepsTheServersNotesWhenThisCopyIsLater() async throws {
        let link = "https://news.example.com/both-notes"
        let other = try SyncTestPhone(server: server, clock: clock, seeded: false)
        other.saved.save(readingItem(link))
        let theirs = try #require(other.savedItems().first)
        theirs.notes = "their notes"
        try other.context.save()
        await other.sync()
        clock.advance(60)
        let mine = try SyncTestPhone(server: server, clock: clock, seeded: false)
        mine.saved.save(readingItem(link))
        let row = try #require(mine.savedItems().first)
        row.notes = "my notes"
        try mine.context.save()

        await mine.sync()
        await mine.sync()
        await other.sync()
        for phone in [mine, other] {
            let notes = phone.savedItems().first?.notes ?? ""
            #expect(notes.contains("my notes") && notes.contains("their notes"), "\(notes)")
        }
    }

    // MARK: Item 5: the person's text is never altered on the phone

    /// The reviewer's probe: 1800 Devanagari conjuncts (5400 UTF-16 units,
    /// within the editor's 2000 characters). Held, never cut, and counted.
    @Test func aNoteOverTheServersCapIsHeldNotCut() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let notes = String(repeating: "\u{0915}\u{094D}\u{0937}", count: 1800)
        #expect(notes.count == 1800)
        phone.saved.save(readingItem("https://news.example.com/long-note"))
        let row = try #require(phone.savedItems().first)
        row.notes = notes
        row.updatedAt = clock.now
        try phone.context.save()
        await phone.sync()
        #expect(row.notes == notes)
        #expect(server.live(.savedItems).isEmpty)
        #expect(phone.engine.heldTooLong[.savedItems] == 1)
        server.clearRequests()
        await phone.sync()
        #expect(server.pushes(SyncFakeServer.path(.savedItems)).isEmpty)
        // Shortened: it goes, and the note goes away.
        row.notes = String(notes.prefix(1000))
        row.updatedAt = clock.now
        try phone.context.save()
        await phone.sync()
        #expect(server.live(.savedItems).count == 1)
        #expect(phone.engine.heldTooLong[.savedItems] == nil)
    }

    /// A synced article whose note here became too long to sync (it never
    /// reached the server) is changed later on another phone: this phone
    /// keeps its own note exactly as it is (round 3, ruling B: the other
    /// side's note is not taken in), still held and counted.
    @Test func aHeldLongNoteIsNotLostToALaterChangeElsewhere() async throws {
        let link = "https://news.example.com/held-then-changed"
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        phone.saved.save(readingItem(link))
        await phone.sync()
        let row = try #require(phone.savedItems().first)
        let long = "Mine: " + String(repeating: "\u{0915}\u{094D}\u{0937}", count: 1500)
        row.notes = long
        row.updatedAt = clock.now
        try phone.context.save()
        await phone.sync()
        #expect(phone.engine.heldTooLong[.savedItems] == 1)
        clock.advance(60)
        server.write(.savedItems, savedRow(link, notes: "Theirs", at: ms(clock.now)))
        await phone.sync()
        #expect(phone.savedItems().first?.notes == long)
        #expect(phone.engine.heldTooLong[.savedItems] == 1)
    }

    /// The notes editor fits the server's cap from now on: at most 2000
    /// characters and at most 4000 UTF-16 units.
    @Test func theNotesEditorFitsTheServersCap() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let model = phone.saved
        model.save(readingItem("https://news.example.com/editor"))
        let id = try #require(model.entries.first).id
        let kept = model.editNotes(String(repeating: "\u{0915}\u{094D}\u{0937}", count: 1800), for: id)
        #expect(kept.utf16.count <= SyncCaps.savedNotes)
        #expect(kept.count <= SavedModel.notesLimit)
        #expect(model.editNotes("short", for: id) == "short")
    }

    /// Hidden characters: the server gets a cleaned copy; the phone keeps
    /// the text as typed, also when the echo comes back with the server's
    /// own (earlier) time, and nothing is pushed again.
    @Test func textIsCleanedOnlyInThePushedCopy() async throws {
        server.clockSource = { [clock] in SyncTime.ms(clock.now) - 2_000 }
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        // U+2060, not U+200E: the direction marks are allowed since task 241 item (e).
        let typed = "Go\u{200b} outside \u{2060}now"
        let id = phone.addItem(typed).id
        let long = String(repeating: "\u{1F30A}", count: 700)
        let longID = phone.addItem(long).id
        await phone.sync()
        await phone.sync()
        #expect(item(phone, id)?.title == typed)
        #expect(item(phone, longID)?.title == long)
        #expect(server.live(.listItems)[SyncIDs.wire(id)]?.values["title"] as? String == "Go outside now")
        #expect(server.live(.listItems)[SyncIDs.wire(longID)] == nil)
        #expect(phone.engine.heldTooLong[.listItems] == 1)
        server.clearRequests()
        await phone.sync()
        #expect(server.pushes(SyncFakeServer.path(.listItems)).isEmpty)
        #expect(item(phone, id)?.title == typed)
    }

    /// Another phone changes something else in a row whose text went
    /// cleaned (it ticks the item): this phone takes the tick and keeps its
    /// text as typed, hidden characters included.
    @Test func aChangeElsewhereToAnotherFieldKeepsTheTextAsTyped() async throws {
        // U+2060, not U+200E: the direction marks are allowed since task 241 item (e).
        let typed = "Go\u{200b} outside \u{2060}now"
        let mine = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let id = mine.addItem(typed).id
        await mine.sync()
        let other = try SyncTestPhone(server: server, clock: clock, seeded: false)
        await other.sync()
        let copy = try #require(other.items().first { $0.id == id })
        #expect(copy.title == "Go outside now")
        clock.advance(5)
        other.lists.toggle(copy)
        await other.sync()
        await mine.sync()
        #expect(item(mine, id)?.isDone == true)
        #expect(item(mine, id)?.title == typed)
    }

    // MARK: Item 6: a nearly empty full pull removes nothing

    /// The reviewer's probe: the server holds less than the cursor (a
    /// restore): reset, an empty full pull. Nothing is removed and the rows
    /// are uploaded again.
    @Test func aRestoredServersEmptyPullRemovesNothing() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock)
        for i in 0..<4 { _ = phone.addItem("Mine \(i)") }
        phone.saved.save(readingItem("https://news.example.com/restore"))
        await phone.sync()
        let before = (phone.items().count, phone.savedItems().count, phone.sites().count)
        #expect(before == (6, 1, 3))
        server.wipeAccount()
        await phone.sync()
        #expect(phone.items().count == 6)
        // Round 3 (ruling F): a full pull that returned nothing removes
        // nothing, also from a collection of 3 or fewer synced rows (the
        // three starter sites, the one article), which the size guard alone
        // left to be removed.
        #expect(phone.sites().count == 3)
        #expect(phone.savedItems().count == 1)
        await phone.sync()
        #expect(server.live(.listItems).count == 6)
        #expect(server.live(.sites).count == 3)
        #expect(server.live(.savedItems).count == 1)
    }

    /// Changed by task 241 (the lead's ruling 5): no size guard; the reason
    /// decides. Deletions dropped by the server's cap answer this phone's
    /// stored cursor `tombstones_dropped`, so every row deleted elsewhere is
    /// removed, however many (was removalByAbsenceIsGuarded: 4 of 10 kept).
    @Test(arguments: [(rows: 10, gone: 3, removed: true), (rows: 10, gone: 4, removed: true), (rows: 30, gone: 4, removed: true), (rows: 10, gone: 10, removed: true)])
    func removalByAbsenceFollowsTheReasonNotTheSize(_ case: (rows: Int, gone: Int, removed: Bool)) async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let ids = (0..<`case`.rows).map { phone.addItem("Row \($0)").id }
        await phone.sync()
        // Deleted elsewhere, and the deletions dropped (the cap on kept
        // deletions is 500): this phone is told to start again from "0".
        for id in ids.prefix(`case`.gone) {
            server.write(.listItems, ["id": SyncIDs.wire(id), "updatedAt": ms(clock.now) + 1000, "deleted": true])
        }
        for _ in 0..<501 {
            server.write(.listItems, ["id": UUID().uuidString.lowercased(), "updatedAt": ms(clock.now) + 2000, "deleted": true])
        }
        await phone.sync()
        let left = Set(phone.items().map(\.id))
        for id in ids.prefix(`case`.gone) { #expect(left.contains(id) != `case`.removed) }
        #expect(left.count == (`case`.removed ? `case`.rows - `case`.gone : `case`.rows))
    }

    // MARK: Item 7: sign-out drops pending deletions

    /// The reviewer's probe: deletions made on this phone (before signing
    /// out, and while signed out) never reach the next account.
    @Test func deletionsNeverReachTheNextAccount() async throws {
        let harness = AccountHarness(.base, token: SessionToken("rework-session-not-real-7777"))
        let phone = try SyncTestPhone(server: server, clock: clock)
        let link = "https://news.example.com/b-has-it"
        phone.saved.save(readingItem(link))
        SeasignApp.wireSync(phone.engine, subscription: harness.subscription, account: harness.account, models: models(phone.context))
        await phone.sync()

        // Deleted while signed in, not yet pushed; then signed out; then
        // another deleted while signed out.
        let hn = try #require(phone.sites().first { $0.url == "https://news.ycombinator.com/" })
        #expect(FeedStore(context: phone.context).delete(hn, now: clock.now))
        await harness.account.signOut()
        let wired = try #require(phone.sites().first { $0.url == "https://www.wired.com/category/science/" })
        #expect(FeedStore(context: phone.context).delete(wired, now: clock.now))
        phone.saved.remove(try #require(phone.saved.entries.first).id)

        // Account B holds both sites and the article with B's own notes.
        server.wipeAccount()
        for url in ["https://news.ycombinator.com/", "https://www.wired.com/category/science/"] {
            server.write(.sites, siteRow(url, title: "B's", at: SyncTime.starter + 5))
        }
        server.write(.savedItems, savedRow(link, notes: "B's own notes", at: ms(clock.now) - 100_000))
        await harness.account.signIn()
        await phone.sync()
        #expect(server.live(.sites)[SyncIDs.wire(SyncIDs.site(url: "https://news.ycombinator.com/"))] != nil)
        #expect(server.live(.sites)[SyncIDs.wire(SyncIDs.site(url: "https://www.wired.com/category/science/"))] != nil)
        #expect(server.live(.savedItems).values.first?.values["notes"] as? String == "B's own notes")
    }

    /// A starter removed before the first sign-in ever still stays removed
    /// (the first account gets that deletion).
    @Test func aStarterRemovedBeforeTheFirstSignInEverStaysRemoved() async throws {
        let harness = AccountHarness(.base)
        let phone = try SyncTestPhone(server: server, clock: clock)
        SeasignApp.wireSync(phone.engine, subscription: harness.subscription, account: harness.account, models: models(phone.context))
        let starter = try #require(phone.items().first { $0.id == SyncIDs.goOutside })
        phone.lists.delete(starter)
        await harness.account.signIn()
        #expect(harness.account.sessionStatus == .present)
        await phone.sync()
        #expect(server.stored(.listItems)[SyncIDs.wire(SyncIDs.goOutside)]?.deleted == true)
    }

    // MARK: Item 8: a deletion during the first push

    /// The reviewer's probe: a new list item deleted while its first push
    /// is out. It does not come back, and the server ends with a deletion.
    @Test func aNewRowDeletedDuringItsFirstPushStaysDeleted() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        await phone.sync()
        let id = phone.addItem("Typo").id
        let once = HookOnce()
        server.onRequest = { @MainActor method, path in
            guard method == .post, path == SyncFakeServer.path(.listItems), once.first(), let mine = phone.items().first(where: { $0.id == id }) else { return }
            phone.lists.delete(mine)
        }
        await phone.sync()
        server.onRequest = nil
        #expect(item(phone, id) == nil)
        await phone.sync()
        #expect(item(phone, id) == nil)
        #expect(server.stored(.listItems)[SyncIDs.wire(id)]?.deleted == true)
    }

    /// The same for a calendar link: the removed credential does not stay
    /// on the server.
    @Test func aCalendarLinkRemovedDuringItsFirstPushLeavesTheServer() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        await phone.sync()
        let link = CalendarLink(name: "Family", url: "https://cal.example.com/secret.ics", createdAt: clock.now)
        let id = link.id
        _ = EventsStore(context: phone.context).insert(link)
        let once = HookOnce()
        server.onRequest = { @MainActor method, path in
            guard method == .post, path == SyncFakeServer.path(.calendarLinks), once.first(), let mine = phone.links().first(where: { $0.id == id }) else { return }
            _ = EventsStore(context: phone.context).delete(mine, now: phone.clock.now)
        }
        await phone.sync()
        server.onRequest = nil
        await phone.sync()
        #expect(phone.links().isEmpty)
        let stored = server.stored(.calendarLinks)[SyncIDs.wire(id)]
        #expect(stored?.deleted == true)
        #expect(stored?.values.isEmpty == true)
    }

    /// A push the server stored whose answer never arrived: the row is
    /// deleted afterwards; the deletion still reaches the server.
    @Test func aRowDeletedAfterAPushWhoseAnswerWasLostIsDeletedOnTheServer() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        await phone.sync()
        let id = phone.addItem("Sent, answer lost").id
        server.loseAnswerNext(path: SyncFakeServer.path(.listItems))
        await phone.sync()
        #expect(server.live(.listItems)[SyncIDs.wire(id)] != nil)
        phone.lists.delete(try #require(item(phone, id)))
        clock.advance(3600)
        await phone.sync()
        await phone.sync()
        #expect(item(phone, id) == nil)
        #expect(server.stored(.listItems)[SyncIDs.wire(id)]?.deleted == true)
    }

    /// A row removed with no tombstone at all while its push was out (not
    /// through the app's writers): the applied answer pushes the deletion.
    @Test func anAppliedAnswerForARowThatIsGonePushesItsDeletion() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        await phone.sync()
        let id = phone.addItem("Removed underneath").id
        let once = HookOnce()
        server.onRequest = { @MainActor method, path in
            guard method == .post, path == SyncFakeServer.path(.listItems), once.first(), let mine = phone.items().first(where: { $0.id == id }) else { return }
            phone.context.delete(mine)
            try? phone.context.save()
        }
        await phone.sync()
        server.onRequest = nil
        await phone.sync()
        #expect(item(phone, id) == nil)
        #expect(server.stored(.listItems)[SyncIDs.wire(id)]?.deleted == true)
    }

    // MARK: Item 9: a 400 keeps pending deletions

    @Test func aRefusedDeletionIsKeptAndTheRowDoesNotComeBack() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let id = phone.addItem("Delete me").id
        await phone.sync()
        phone.lists.delete(try #require(item(phone, id)))
        server.refusedIDs = [SyncIDs.wire(id)]
        await phone.sync()
        #expect(phone.tombstones().contains { $0.rowID == SyncIDs.wire(id) })
        // Not resent unchanged, and nothing waits.
        server.clearRequests()
        await phone.sync()
        #expect(server.pushes(SyncFakeServer.path(.listItems)).isEmpty)
        #expect(!phone.engine.hasLocalChanges())
        // A full pull (the server still holds the row) does not bring it back.
        phone.defaults.set("0", forKey: SyncEngine.cursorKeyPrefix + SyncTable.listItems.rawValue)
        await phone.sync()
        #expect(item(phone, id) == nil)
    }

    // MARK: Item 10: Settings lists every row

    @Test func settingsListsEverySiteAndSaysWhichAreNotInUse() throws {
        let container = try SeasignSchema.inMemoryContainer()
        let context = container.mainContext
        let base = Date(timeIntervalSince1970: 1_795_000_000)
        for i in 0..<55 {
            context.insert(Site(url: "https://s\(i).example.com/", title: "S\(i)", category: "C", mode: .links, feedUrl: nil, createdAt: base.addingTimeInterval(Double(i))))
        }
        try context.save()
        let model = FeedModel(context: context)
        #expect(model.allSites.count == 55)
        #expect(model.sites.count == 50)
        let unused = model.allSites.filter { !model.isInUse($0) }
        #expect(unused.map(\.title) == ["S50", "S51", "S52", "S53", "S54"])
        #expect(!model.canAddSite)
        // One not in use can be removed.
        model.remove(try #require(unused.first))
        #expect(model.allSites.count == 54)
        #expect(!FeedModel.notInUseNote.isEmpty)
    }

    @Test func settingsListsEveryCalendarLinkAndSaysWhichAreNotInUse() async throws {
        let container = try SeasignSchema.inMemoryContainer()
        let context = container.mainContext
        let base = Date(timeIntervalSince1970: 1_795_000_000)
        for i in 0..<12 {
            context.insert(CalendarLink(name: "C\(i)", url: "https://cal.example.com/\(i).ics", createdAt: base.addingTimeInterval(Double(i))))
        }
        try context.save()
        let model = EventsModel(context: context, timeZone: { TimeZone(identifier: "UTC")! })
        #expect(model.allLinks.count == 12)
        #expect(model.links.count == 10)
        #expect(model.allLinks.filter { !model.isInUse($0) }.map(\.name) == ["C10", "C11"])
        #expect(!model.canAddLink)
        #expect(!EventsModel.notInUseNote.isEmpty)
    }

    // MARK: Item 11: an endless pull and the follow-up's rounding

    /// A server that always says `more`: the phone stops and backs off
    /// instead of asking 30 times a minute for as long as it is open.
    @Test func aPullThatNeverEndsIsCutAndBackedOff() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let counts = RequestCount()
        server.alwaysMore = true
        server.onRequest = { [server] method, path in
            // Stops a phone that never stops by itself, so the test ends.
            if counts.add(method, path) > 300 { server.alwaysMore = false }
        }
        await phone.sync()
        server.onRequest = nil
        let gets = SyncTable.allCases.reduce(0) { $0 + counts.count(.get, SyncFakeServer.path($1)) }
        #expect(gets <= 2 * SyncTable.allCases.count)
        #expect(phone.engine.retryAt != nil)
    }

    /// A full pull longer than one cycle's request cap still finishes (cut
    /// at the cap, it started again from "0" every time).
    @Test func aLongFullPullFinishes() async throws {
        for i in 0..<150 {
            server.write(.listItems, row(UUID(), "Item \(i)", at: ms(clock.now)))
        }
        server.pageRows = 2
        let counts = RequestCount()
        server.onRequest = { [server] method, path in
            if counts.add(method, path) > 400 { server.pageRows = nil }
        }
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        await phone.sync()
        server.onRequest = nil
        #expect(phone.items().count == 150)
        #expect(counts.count(.get, SyncFakeServer.path(.listItems)) <= 80)
    }

    /// A follow-up due in under a millisecond is not slept as zero (which
    /// spun: the clock never moved and the gap never passed).
    @Test func aFollowUpUnderAMillisecondIsNotSleptAsZero() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        await phone.sync()
        clock.advance(SyncEngine.minGap - 0.0004)
        phone.engine.kick()
        await phone.engine.idle()
        #expect(phone.sleeps.zeros == 0)
    }

    // MARK: Item 12: tests the first version lacked

    /// An answer that arrives after the session ended writes nothing (the
    /// sign-out lands while the pull is out).
    @Test func anAnswerArrivingAfterSignOutWritesNothing() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        server.write(.listItems, row(UUID(), "From the account", at: ms(clock.now)))
        let once = HookOnce()
        server.onRequest = { @MainActor method, path in
            guard method == .get, path == SyncFakeServer.path(.listItems), once.first() else { return }
            phone.engine.forget(.signedOut)
            phone.engine.setPermit(.paused)
        }
        await phone.sync()
        server.onRequest = nil
        #expect(!phone.listTitles().contains("From the account"))
        // Round 3: sign-out keeps the marks made before it (the settings'
        // here); the answer that came after it added none.
        #expect(!phone.marks().contains { $0.table == SyncTable.listItems.rawValue })
        #expect(phone.cursor(.listItems) == nil)
    }

    /// A synced row deleted elsewhere (its deletion dropped) that the person
    /// edits during the full pull is kept and uploaded, not removed.
    @Test func aRowEditedDuringAFullPullIsKeptNotRemoved() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let ids = (0..<10).map { phone.addItem("Row \($0)").id }
        await phone.sync()
        let doomed = ids[0]
        server.write(.listItems, ["id": SyncIDs.wire(doomed), "updatedAt": ms(clock.now) + 1000, "deleted": true])
        for _ in 0..<501 {
            server.write(.listItems, ["id": UUID().uuidString.lowercased(), "updatedAt": ms(clock.now) + 2000, "deleted": true])
        }
        let once = HookOnce()
        server.onRequest = { @MainActor method, path in
            guard method == .get, path == SyncFakeServer.path(.listItems), once.first(), let mine = phone.items().first(where: { $0.id == doomed }) else { return }
            mine.title = "Edited during the pull"
            mine.updatedAt = phone.clock.now.addingTimeInterval(5)
            try? phone.context.save()
        }
        await phone.sync()
        server.onRequest = nil
        #expect(item(phone, doomed)?.title == "Edited during the pull")
        await phone.sync()
        #expect(server.live(.listItems)[SyncIDs.wire(doomed)]?.values["title"] as? String == "Edited during the pull")
    }

    /// An edit made while a push of the same row is out goes next time.
    @Test func anEditMadeDuringAPushGoesNextTime() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        await phone.sync()
        let id = phone.addItem("First").id
        let once = HookOnce()
        server.onRequest = { @MainActor method, path in
            guard method == .post, path == SyncFakeServer.path(.listItems), once.first(), let mine = phone.items().first(where: { $0.id == id }) else { return }
            mine.title = "Second"
            mine.updatedAt = phone.clock.now.addingTimeInterval(1)
            try? phone.context.save()
        }
        await phone.sync()
        server.onRequest = nil
        #expect(item(phone, id)?.title == "Second")
        #expect(phone.engine.hasLocalChanges())
        await phone.sync()
        #expect(server.live(.listItems)[SyncIDs.wire(id)]?.values["title"] as? String == "Second")
        #expect(item(phone, id)?.title == "Second")
    }

    private func models(_ context: ModelContext) -> SeasignApp.SyncedModels {
        SeasignApp.SyncedModels(
            today: TodayModel(context: context),
            lists: ListsModel(context: context),
            events: EventsModel(context: context, timeZone: { TimeZone(identifier: "UTC")! }),
            feed: FeedModel(context: context),
            saved: SavedModel(context: context)
        )
    }
}

// MARK: Item 2 and 3: the launch migration on real files

@Suite(.serialized) @MainActor struct SyncReworkMigrationTests {
    /// A store as the FIRST version of task 237 left it (it ran once on the
    /// iPhone 17 simulator's real store): sites on their UUIDv5 with
    /// `updatedAt`, starters on the fixed IDs, settings without change
    /// times, no done mark. Here also: the person chose zip 10001, deleted
    /// the starter "Go outside" (a pending tombstone) and typed "Go outside"
    /// themselves. The new migration stamps the zip, leaves their line on
    /// its own ID, and running it again changes nothing.
    @Test func aStoreAlreadyReKeyedByTheFirstVersionIsLeftSound() throws {
        let files = try TemporaryStore()
        defer { files.remove() }
        let created = Date(timeIntervalSince1970: 1_795_000_000)
        let typedID = UUID()
        do {
            let container = try files.firstVersionContainer()
            let context = ModelContext(container)
            context.insert(Task237V1Schema.Settings(zip: "10001"))
            context.insert(Site(url: "https://news.ycombinator.com/", title: "Hacker News", category: "Tech", mode: .feed, feedUrl: "https://news.ycombinator.com/rss", createdAt: created, updatedAt: StarterContent.untouched))
            let concert = ListItem(id: SyncIDs.concertTickets, kind: .get, title: "Concert tickets", createdAt: created)
            concert.updatedAt = StarterContent.untouched
            context.insert(concert)
            context.insert(ListItem(id: typedID, kind: .todo, title: "Go outside", createdAt: created.addingTimeInterval(600)))
            context.insert(Task237V1Schema.SyncTombstone(table: SyncTable.listItems.rawValue, rowID: SyncIDs.wire(SyncIDs.goOutside), deletedAt: SyncTime.ms(created) + 300_000))
            try context.save()
        }
        let now = Date(timeIntervalSince1970: 1_795_100_000)
        for run in 0..<2 {
            let opened = try StarterContent.open(files.files, now: now.addingTimeInterval(Double(run) * 3600))
            let context = ModelContext(opened.container)
            let lists = try context.fetch(FetchDescriptor<ListItem>())
            #expect(lists.contains { $0.id == typedID && $0.title == "Go outside" && $0.updatedAt == created.addingTimeInterval(600) })
            #expect(!lists.contains { $0.id == SyncIDs.goOutside })
            let settings = try #require(try context.fetch(FetchDescriptor<Settings>()).first)
            #expect(settings.zip == "10001")
            #expect(settings.zipChangedAt == now)
            #expect(settings.hudHueChangedAt == nil)
            #expect(try context.fetch(FetchDescriptor<StoreMigration>()).filter { $0.name == SyncRekey.onceName }.map(\.doneAt) == [now])
            let sites = try context.fetch(FetchDescriptor<Site>())
            #expect(sites.map(\.id) == [SyncIDs.site(url: "https://news.ycombinator.com/")])
            #expect(try context.fetch(FetchDescriptor<SyncTombstone>()).count == 1)
        }
    }

    /// Before task 237: a starter list item still on its random ID is moved
    /// to the fixed one at the migration, once; a chosen zip and hue are
    /// stamped, a default lightness is not; a later launch re-keys nothing.
    @Test func thePre237MigrationRunsItsOneTimePartsOnce() throws {
        let files = try TemporaryStore()
        defer { files.remove() }
        try files.writePre237(zip: "10001", hue: 200, starter: .seeded)
        let now = Date(timeIntervalSince1970: 1_795_100_000)
        let opened = try StarterContent.open(files.files, now: now)
        let context = ModelContext(opened.container)
        let lists = try context.fetch(FetchDescriptor<ListItem>())
        #expect(lists.contains { $0.id == SyncIDs.goOutside && $0.updatedAt == StarterContent.untouched })
        let settings = try #require(try context.fetch(FetchDescriptor<Settings>()).first)
        #expect(settings.zipChangedAt == now)
        #expect(settings.hudHueChangedAt == now)
        #expect(settings.hudLightnessChangedAt == nil)
        #expect(try context.fetch(FetchDescriptor<StoreMigration>()).filter { $0.name == SyncRekey.onceName }.map(\.doneAt) == [now])

        // The person deletes the starter and types it again; a relaunch
        // leaves their line alone.
        let starter = try #require(lists.first { $0.id == SyncIDs.goOutside })
        let model = ListsModel(context: context)
        model.delete(starter)
        let typed = try #require(model.add("Go outside", to: .todo))
        _ = try StarterContent.open(files.files, now: now.addingTimeInterval(60))
        let after = try ModelContext(opened.container).fetch(FetchDescriptor<ListItem>())
        #expect(after.contains { $0.id == typed.id })
        #expect(!after.contains { $0.id == SyncIDs.goOutside })
    }

    /// A store with a chosen default (zip 60611, no colour): nothing stamped.
    @Test func defaultSettingsKeepTheStarterTime() throws {
        let files = try TemporaryStore()
        defer { files.remove() }
        try files.writePre237(zip: SkyStore.defaultZip, hue: nil)
        let opened = try StarterContent.open(files.files, now: Date(timeIntervalSince1970: 1_795_100_000))
        let context = ModelContext(opened.container)
        let settings = try #require(try context.fetch(FetchDescriptor<Settings>()).first)
        #expect(settings.zipChangedAt == nil)
        #expect(settings.hudHueChangedAt == nil)
        #expect(try context.fetch(FetchDescriptor<StoreMigration>()).filter { $0.name == SyncRekey.onceName }.count == 1)
    }
}

/// The starter content in a store written before task 237.
enum Pre237Starters: Equatable {
    /// None.
    case none
    /// The three sites and two list items as seeded, untouched.
    case seeded
    /// As seeded, but the starter "Go outside" deleted and a line of that
    /// title typed by the person later.
    case goOutsideTypedLater

    static let seedTime = Date(timeIntervalSince1970: 1_790_000_000.25)
}

/// Two store files in a temporary folder, removed by `remove()`.
struct TemporaryStore {
    let directory: URL
    let files: LocalStore.Files

    init() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "SyncRework-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        files = LocalStore.Files(user: directory.appending(path: "default.store"), cache: directory.appending(path: "SkyCache.store"))
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }

    /// A store as the build before task 237 wrote it.
    @MainActor
    func writePre237(zip: String?, hue: Double?, starter: Pre237Starters = .none) throws {
        let user: [any PersistentModel.Type] = [
            Task236Schema.Settings.self, ListItem.self, Task236Schema.CalendarLink.self, Task236Schema.Site.self,
            SavedItem.self, SearchCount.self, GoogleAccount.self, GoogleCalendarChoice.self,
        ]
        let old = try ModelContainer(
            for: Schema(user + SeasignSchema.cacheModels),
            configurations: [
                ModelConfiguration("user", schema: Schema(user), url: files.user),
                ModelConfiguration("cache", schema: Schema(SeasignSchema.cacheModels), url: files.cache),
            ]
        )
        let context = ModelContext(old)
        let settings = Task236Schema.Settings(zip: zip)
        settings.hudHue = hue
        context.insert(settings)
        // As the seed before task 237 wrote them: the sites at the seed time,
        // +1 ms, +2 ms, then the list items at +3 ms, +4 ms, random IDs.
        var stamp = Pre237Starters.seedTime
        func next() -> Date {
            defer { stamp = stamp.addingTimeInterval(0.001) }
            return stamp
        }
        if starter != .none {
            for site in StarterContent.sites {
                context.insert(Task236Schema.Site(id: UUID(), url: site.url, title: site.title, category: site.category, modeRaw: "feed", feedUrl: site.feedUrl, createdAt: next()))
            }
            for item in StarterContent.listItems {
                let created = next()
                if starter == .goOutsideTypedLater, item.id == SyncIDs.goOutside { continue }
                context.insert(ListItem(id: UUID(), kind: item.kind, title: item.title, createdAt: created))
            }
        }
        if starter == .goOutsideTypedLater {
            // The person deleted the starter and typed the line a day later.
            context.insert(ListItem(id: UUID(), kind: .todo, title: "Go outside", createdAt: Pre237Starters.seedTime.addingTimeInterval(86_400)))
        }
        try context.save()
    }

    /// A container on the schema of the first version of task 237.
    @MainActor
    func firstVersionContainer() throws -> ModelContainer {
        let user: [any PersistentModel.Type] = [
            Task237V1Schema.Settings.self, ListItem.self, CalendarLink.self, Site.self,
            SavedItem.self, SearchCount.self, GoogleAccount.self, GoogleCalendarChoice.self, SyncMark.self, Task237V1Schema.SyncTombstone.self,
        ]
        return try ModelContainer(
            for: Schema(user + SeasignSchema.cacheModels),
            configurations: [
                ModelConfiguration("user", schema: Schema(user), url: files.user),
                ModelConfiguration("cache", schema: Schema(SeasignSchema.cacheModels), url: files.cache),
            ]
        )
    }
}

/// The models the first version of task 237 changed again in its rework:
/// `SyncTombstone` without `refused` (and no `StoreMigration` model). Its
/// `Settings` is today's, copied so the snapshot stays as it was if
/// `Settings` grows later.
enum Task237V1Schema {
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

    @Model
    final class SyncTombstone {
        var table: String
        var rowID: String
        var deletedAt: Int

        init(table: String, rowID: String, deletedAt: Int) {
            self.table = table
            self.rowID = rowID
            self.deletedAt = deletedAt
        }
    }
}
