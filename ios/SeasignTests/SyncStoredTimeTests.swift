import Foundation
import HTTPTypes
import SwiftData
import Testing

@testable import Seasign

// Task 241 round 2 (the lead's rulings after the phone-side review). A push
// answer carries the `updatedAt` the server stored (held to its clock), and
// the phone keeps THAT as the time the server is known to hold, never its
// own time sent; a row (or setting) not changed since it was sent takes the
// stored time too, so it does not look changed. With the phone's clock
// ahead of the server's, the mark used to hold the phone's later time, so
// another phone's later write could look "older than known" and be thrown
// away (the reviewer's probes, ported here with the fake server's clock tied
// to the phones' so the server's clamp is real).

private func ms(_ date: Date) -> Int { SyncTime.ms(date) }

private func reading(_ link: String) -> ReadingItem {
    ReadingItem(link: link, title: "A headline", source: "Example", published: Date(timeIntervalSince1970: 1_795_000_000), dateSource: .published, excerpt: nil, category: "Sci")
}

private func listRow(_ id: String, _ title: String, updatedAt: Int, createdAt: Int, done: Bool = false) -> [String: Any] {
    ["id": id, "updatedAt": updatedAt, "kind": "do", "title": title, "isDone": done, "createdAt": createdAt]
}

private func savedRow(_ link: String, notes: String, at time: Int) -> [String: Any] {
    [
        "id": SyncIDs.wire(SyncIDs.saved(link: link)), "updatedAt": time, "link": link, "title": "A headline", "source": "Example",
        "published": 1_795_000_000_000, "dateSource": "published", "excerpt": NSNull(), "category": "Sci", "notes": notes,
        "savedAt": time, "origin": "site", "interest": NSNull(),
    ]
}

@MainActor private func edit(_ phone: SyncTestPhone, _ notes: String, for id: UUID) {
    let model = phone.saved
    model.editNotes(notes, for: id)
    #expect(model.flushNotes())
}

/// Fires once.
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func first() -> Bool { lock.withLock { defer { done = true }; return !done } }
}

private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T?
    var value: T? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

@Suite(.serialized) @MainActor struct SyncStoredTimeTests {
    let server = SyncFakeServer()
    let clock = SyncTestClock()
    let lists = SyncFakeServer.path(.listItems)
    let savedPath = SyncFakeServer.path(.savedItems)
    /// The server's clock 10 minutes behind the phones'.
    nonisolated static let skew = 600_000

    private func skewed() {
        server.clockSource = { [clock] in SyncTime.ms(clock.now) - Self.skew }
    }

    private func cycles(_ phone: SyncTestPhone, _ count: Int = 3) async {
        for _ in 0..<count {
            clock.advance(120)
            await phone.sync()
        }
    }

    /// Pushes of every kind over a few quiet cycles.
    private func quietPushes(_ phone: SyncTestPhone) async -> Int {
        await cycles(phone, 1)
        server.clearRequests()
        await cycles(phone, 4)
        return server.requests.filter { $0.method == .post }.count
    }

    private func serverNotes() -> String { (server.live(.savedItems).values.first?.values["notes"] as? String) ?? "<none>" }

    // MARK: The reviewer's three skew probes

    /// probeFullPullDistrustOverwritesANewerEditInTheSkewWindow: A's push
    /// applied (stored at the server's earlier clock), the pull-again that
    /// would bring the echo fails; another phone ticks the item later; A's
    /// cursor is refused (400), so its next pull is a full pull with no
    /// permission. The tick is taken, not thrown away as "older than known".
    @Test func aNewerTickElsewhereInTheSkewWindowIsTakenByAFullPull() async throws {
        skewed()
        let a = try SyncTestPhone(server: server, clock: clock, seeded: false)
        await a.sync()
        let item = a.addItem("Buy milk")
        let id = SyncIDs.wire(item.id)
        let sent = ms(item.updatedAt)
        server.failNext(503, path: lists, skipping: 2)
        await a.sync()
        let stored = try #require(server.live(.listItems)[id])
        let mark = try #require(a.marks().first { $0.rowID == id })
        #expect(stored.updatedAt < sent, "premise: held back to the server's clock")
        // Ruling 2: the mark and the row hold the time the server stored.
        #expect(mark.serverUpdatedAt == stored.updatedAt)
        #expect(ms(try #require(a.items().first).updatedAt) == stored.updatedAt)
        clock.advance(120)
        server.write(.listItems, listRow(id, "Buy milk", updatedAt: stored.updatedAt + 60_000, createdAt: stored.values["createdAt"] as! Int, done: true))
        #expect(server.live(.listItems).values.first?.values["isDone"] as? Bool == true, "premise: the tick stored")
        server.failNext(400, path: lists)
        await cycles(a, 3)
        #expect(a.items().first?.isDone == true)
        #expect(server.live(.listItems).values.first?.values["isDone"] as? Bool == true, "another phone's later tick undone")
        #expect(await quietPushes(a) == 0)
    }

    /// probeFullPullDistrustOverwritesNewerNotesInTheSkewWindow: the same
    /// window with a saved article's notes: the other phone's typed text is
    /// kept on both sides.
    @Test func newerNotesElsewhereInTheSkewWindowAreKept() async throws {
        skewed()
        let link = "https://news.example.com/skew-notes"
        let a = try SyncTestPhone(server: server, clock: clock, seeded: false)
        a.saved.save(reading(link))
        let id = try #require(a.saved.entries.first).id
        edit(a, "Base", for: id)
        await a.sync()
        await a.sync()
        clock.advance(600)
        edit(a, "Base, edited on A", for: id)
        server.failNext(503, path: savedPath, skipping: 2)
        await a.sync()
        #expect(serverNotes() == "Base, edited on A", "premise: A's edit applied")
        let stored = try #require(server.live(.savedItems).values.first)
        #expect(a.marks().first { $0.table == SyncTable.savedItems.rawValue }?.serverUpdatedAt == stored.updatedAt)
        clock.advance(120)
        server.write(.savedItems, savedRow(link, notes: "Base, edited on A, and B typed this", at: stored.updatedAt + 60_000))
        #expect(serverNotes() == "Base, edited on A, and B typed this", "premise: B's text stored")
        server.failNext(400, path: savedPath)
        await cycles(a, 3)
        #expect(serverNotes().contains("B typed this"), "B's typed text lost")
        #expect(a.savedItems().first?.notes.contains("B typed this") == true)
        #expect(await quietPushes(a) == 0)
    }

    /// probeOlderSettingRuleOverwritesANewerZipInTheSkewWindow: A's zip
    /// push applied, the settings pull after it fails; another phone sets
    /// a zip later; A takes it (it is not older than what the server was
    /// known to hold) and never pushes its own over it.
    @Test func aNewerZipElsewhereInTheSkewWindowIsTaken() async throws {
        skewed()
        let a = try SyncTestPhone(server: server, clock: clock, seeded: false)
        await a.sync()
        SkyStore(context: a.context).setZip("10001", now: clock.now)
        try a.context.save()
        server.failNext(503, path: "/v1/sync/settings", skipping: 1)
        await a.sync()
        let stored = try #require(server.setting("zip"))
        #expect(stored.value as? String == "10001", "premise: the push was applied")
        let mark = try #require(a.marks().first { $0.table == SyncMark.settingsTable && $0.rowID == SyncSettingKey.zip.rawValue })
        #expect(mark.serverUpdatedAt == stored.updatedAt)
        #expect(a.settings().zipChangedAt.map(ms) == stored.updatedAt)
        clock.advance(120)
        server.writeSetting("zip", "94110", updatedAt: stored.updatedAt + 60_000)
        await cycles(a, 3)
        #expect(a.settings().zip == "94110")
        #expect(server.setting("zip")?.value as? String == "94110", "another phone's later zip overwritten")
        #expect(await quietPushes(a) == 0)
    }

    // MARK: Ruling 2, the neighbouring cases

    /// Edited again while its push was out: the mark takes the stored time
    /// of what was sent, the row keeps its newer time, stays changed, and
    /// the edit goes next time.
    @Test func anEditMadeWhileThePushIsOutStaysChangedAndGoes() async throws {
        skewed()
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        await phone.sync()
        let id = phone.addItem("Typed").id
        let wire = SyncIDs.wire(id)
        let once = Once()
        let editedAt = Box<Int>()
        server.onRequest = { @MainActor [clock] method, path in
            guard method == .post, path == SyncFakeServer.path(.listItems), once.first(),
                  let mine = phone.items().first(where: { $0.id == id }) else { return }
            clock.advance(1)
            mine.title = "Typed, then changed"
            mine.updatedAt = clock.now
            editedAt.value = ms(clock.now)
            try? phone.context.save()
        }
        await phone.sync()
        server.onRequest = nil
        let stored = try #require(server.live(.listItems)[wire])
        #expect(stored.values["title"] as? String == "Typed", "premise: what was sent is stored")
        let mark = try #require(phone.marks().first { $0.rowID == wire })
        #expect(mark.serverUpdatedAt == stored.updatedAt)
        let row = try #require(phone.items().first)
        #expect(row.title == "Typed, then changed")
        #expect(ms(row.updatedAt) == editedAt.value, "the edit's own time is kept")
        #expect(phone.engine.hasLocalChanges())
        await cycles(phone, 2)
        #expect(server.live(.listItems)[wire]?.values["title"] as? String == "Typed, then changed")
        #expect(phone.items().first?.title == "Typed, then changed")
        #expect(await quietPushes(phone) == 0)
    }

    /// The same for a setting: changed while its push was out, it stays
    /// changed and goes next time.
    @Test func aSettingChangedWhileItsPushIsOutStaysChangedAndGoes() async throws {
        skewed()
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        await phone.sync()
        SkyStore(context: phone.context).setZip("10001", now: clock.now)
        try phone.context.save()
        let once = Once()
        server.onRequest = { @MainActor [clock] method, path in
            guard method == .post, path == "/v1/sync/settings", once.first() else { return }
            clock.advance(1)
            SkyStore(context: phone.context).setZip("94110", now: clock.now)
            try? phone.context.save()
        }
        await phone.sync()
        server.onRequest = nil
        let stored = try #require(server.setting("zip"))
        #expect(stored.value as? String == "10001", "premise: what was sent is stored")
        #expect(phone.marks().first { $0.table == SyncMark.settingsTable && $0.rowID == SyncSettingKey.zip.rawValue }?.serverUpdatedAt == stored.updatedAt)
        #expect(phone.settings().zip == "94110")
        await cycles(phone, 2)
        #expect(server.setting("zip")?.value as? String == "94110")
        #expect(phone.settings().zip == "94110")
        #expect(await quietPushes(phone) == 0)
    }

    /// The answer to an applied push is lost: nothing is known of the time
    /// stored, the row stays changed, the next pull's echo settles it (one
    /// push again at most), and quiet cycles then push nothing.
    @Test func aLostAnswerWithThePhoneAheadSettles() async throws {
        skewed()
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        await phone.sync()
        let id = SyncIDs.wire(phone.addItem("Buy milk").id)
        server.loseAnswerNext(path: lists)
        await phone.sync()
        #expect(server.live(.listItems)[id] != nil, "premise: stored, answer lost")
        await cycles(phone, 3)
        let stored = try #require(server.live(.listItems)[id])
        #expect(phone.marks().first { $0.rowID == id }?.serverUpdatedAt == stored.updatedAt)
        #expect(ms(try #require(phone.items().first).updatedAt) == stored.updatedAt)
        #expect(server.live(.listItems).count == 1 && phone.items().count == 1)
        #expect(await quietPushes(phone) == 0)
    }

    /// A site and a calendar link (both start with no `updatedAt` of their
    /// own, their time is `createdAt`) with the phone ahead: each takes the
    /// stored time, and quiet cycles push nothing.
    @Test func aSiteAndACalendarLinkTakeTheStoredTime() async throws {
        skewed()
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let site = Site(url: "https://blog.example.com/", title: "A blog", category: "Sci", mode: .feed, feedUrl: nil, createdAt: clock.now)
        _ = FeedStore(context: phone.context).insert(site)
        let link = CalendarLink(name: "Family", url: "https://cal.example.com/family.ics", createdAt: clock.now)
        _ = EventsStore(context: phone.context).insert(link)
        await cycles(phone, 2)
        for (table, id) in [(SyncTable.sites, SyncIDs.wire(site.id)), (.calendarLinks, SyncIDs.wire(link.id))] {
            let stored = try #require(server.live(table)[id])
            #expect(phone.marks().first { $0.table == table.rawValue && $0.rowID == id }?.serverUpdatedAt == stored.updatedAt)
        }
        #expect(phone.sites().first.map { ms($0.updatedAt ?? $0.createdAt) } == server.live(.sites).values.first?.updatedAt)
        #expect(phone.links().first.map { ms($0.updatedAt ?? $0.createdAt) } == server.live(.calendarLinks).values.first?.updatedAt)
        #expect(await quietPushes(phone) == 0)
    }

    /// The phone's clock behind the server's (no clamp): stored as sent, the
    /// row's time unchanged, nothing pushed again.
    @Test func thePhoneBehindTheServerKeepsItsTime() async throws {
        server.clockSource = { [clock] in SyncTime.ms(clock.now) + Self.skew }
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let item = phone.addItem("Buy milk")
        let sent = ms(item.updatedAt)
        SkyStore(context: phone.context).setZip("10001", now: clock.now)
        try phone.context.save()
        let zipSent = try #require(phone.settings().zipChangedAt).timeIntervalSince1970
        await cycles(phone, 2)
        let id = SyncIDs.wire(item.id)
        #expect(server.live(.listItems)[id]?.updatedAt == sent)
        #expect(phone.marks().first { $0.rowID == id }?.serverUpdatedAt == sent)
        #expect(ms(try #require(phone.items().first).updatedAt) == sent)
        #expect(phone.settings().zipChangedAt?.timeIntervalSince1970 == zipSent)
        #expect(await quietPushes(phone) == 0)
    }

    /// An answer that names no time (a server from before this change):
    /// the time sent is kept as before, and the next pull's echo settles it.
    @Test func anAnswerWithNoTimeKeepsTheTimeSent() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        server.omitStoredTimes = true
        let item = phone.addItem("Buy milk")
        await cycles(phone, 2)
        let id = SyncIDs.wire(item.id)
        #expect(phone.marks().first { $0.rowID == id }?.serverUpdatedAt == ms(item.updatedAt))
        #expect(await quietPushes(phone) == 0)
    }

    // MARK: Ruling 3: the belt for saved notes

    /// A restore brings back another phone's notes the server held older
    /// than this phone's synced edit (B's write landed just before A's push
    /// and A's push replaced it; the restore point is between the two). The
    /// "older than known" rule keeps A's row, and now merges B's notes into
    /// it instead of throwing them away: repeated, never lost.
    @Test func aRestoredOlderCopyWithOtherNotesIsMergedNotDiscarded() async throws {
        let link = "https://news.example.com/belt-notes"
        let a = try SyncTestPhone(server: server, clock: clock, seeded: false)
        a.saved.save(reading(link))
        let id = try #require(a.saved.entries.first).id
        edit(a, "Mine", for: id)
        await a.sync()
        await a.sync()
        clock.advance(600)
        edit(a, "Mine, edited", for: id)
        let point = Box<SyncFakeServer.Snapshot>()
        let once = Once()
        server.onRequest = { @MainActor [server, clock] method, path in
            guard method == .post, path == SyncFakeServer.path(.savedItems), once.first() else { return }
            server.write(.savedItems, savedRow(link, notes: "Theirs from B", at: ms(clock.now) - 30_000))
            point.value = server.snapshot()
        }
        await a.sync()
        server.onRequest = nil
        #expect(serverNotes() == "Mine, edited", "premise: A's later edit replaced B's")
        server.restore(to: try #require(point.value))
        server.runbookStep()
        #expect(serverNotes() == "Theirs from B", "premise: the restore brought B's back")
        await cycles(a, 3)
        let notes = try #require(a.savedItems().first).notes
        #expect(notes.contains("Mine, edited"))
        #expect(notes.contains("Theirs from B"), "B's notes thrown away")
        #expect(serverNotes() == notes)
        #expect(await quietPushes(a) == 0)
    }

    /// The same with A's notes held as too long: B's notes are remembered,
    /// the held note stays exactly as it is, and they are merged once the
    /// person shortens it.
    @Test func aRestoredOlderCopyMeetingAHeldNoteIsRemembered() async throws {
        let link = "https://news.example.com/belt-held"
        let long = "LONG " + String(repeating: "\u{0915}\u{094D}\u{0937}", count: 1500)
        let a = try SyncTestPhone(server: server, clock: clock, seeded: false)
        a.saved.save(reading(link))
        let id = try #require(a.saved.entries.first).id
        edit(a, "Mine", for: id)
        await a.sync()
        await a.sync()
        clock.advance(600)
        edit(a, "Mine, edited", for: id)
        let point = Box<SyncFakeServer.Snapshot>()
        let once = Once()
        server.onRequest = { @MainActor [server, clock] method, path in
            guard method == .post, path == SyncFakeServer.path(.savedItems), once.first() else { return }
            server.write(.savedItems, savedRow(link, notes: "Theirs from B", at: ms(clock.now) - 30_000))
            point.value = server.snapshot()
        }
        await a.sync()
        server.onRequest = nil
        // Held: longer than the server takes (typed in an older build).
        clock.advance(60)
        let row = try #require(a.savedItems().first)
        row.notes = long
        row.updatedAt = clock.now
        let heldAt = ms(clock.now)
        try a.context.save()
        server.restore(to: try #require(point.value))
        server.runbookStep()
        await cycles(a, 2)
        #expect(a.savedItems().first?.notes == long, "a held note is never altered")
        #expect(a.marks().first { $0.table == SyncTable.savedItems.rawValue }?.notesUnmerged == "Theirs from B")
        #expect(ms(row.updatedAt) == heldAt)
        clock.advance(60)
        edit(a, "Short now", for: id)
        await cycles(a, 2)
        let notes = try #require(a.savedItems().first).notes
        #expect(notes.contains("Short now") && notes.contains("Theirs from B"))
        #expect(serverNotes() == notes)
    }
}
