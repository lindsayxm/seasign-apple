import Foundation
import HTTPTypes
import SwiftData
import Testing

@testable import Seasign

// Task 237 rework round 5: the lead's rulings 1 and 2, from the reviewer's
// fourth-round probes. (1) This phone's notes are kept against the server's
// only when the notes field itself cannot be sent; a saved article that
// cannot be sent for another field (an excerpt over its cap) follows the
// normal rule for its notes: merged for a row never synced to this account,
// last writer wins otherwise. (2) wipe() removes every owner row on disk,
// and more than one owner on disk counts as unknown, which wipes.

private func ms(_ date: Date) -> Int { SyncTime.ms(date) }

private func reading(_ link: String, excerpt: String? = nil) -> ReadingItem {
    ReadingItem(link: link, title: "A headline", source: "Example", published: Date(timeIntervalSince1970: 1_795_000_000), dateSource: .published, excerpt: excerpt, category: "Sci")
}

private func savedRow(_ link: String, notes: String, at time: Int, excerpt: Any = NSNull()) -> [String: Any] {
    [
        "id": SyncIDs.wire(SyncIDs.saved(link: link)), "updatedAt": time, "link": link, "title": "A headline", "source": "Example",
        "published": 1_795_000_000_000, "dateSource": "published", "excerpt": excerpt, "category": "Sci", "notes": notes,
        "savedAt": time, "origin": "site", "interest": NSNull(),
    ]
}

/// A Devanagari conjunct: one character, three UTF-16 units.
private let conjunct = "\u{0915}\u{094D}\u{0937}"
/// 1400 characters, 4200 UTF-16 units: over the excerpt cap (4000 units),
/// though the feed's clipping (2000 characters) lets it through.
private let longExcerpt = String(repeating: conjunct, count: 1400)
/// 80 characters, 240 UTF-16 units: over the category cap (200 units). An
/// AI-found article's category is its interest, up to 80 characters
/// (`InterestList.maxLength`). Since task 241 item (c) an excerpt over its
/// cap is trimmed in the pushed copy and no longer holds a row, so the tests
/// below that need a row held for a field other than its notes hold it by
/// this category (their names still say "excerpt": the case is the same).
private let longCategory = String(repeating: conjunct, count: 80)

/// Saves the article and makes it unsendable by its category alone.
@MainActor private func saveHeldByCategory(_ phone: SyncTestPhone, _ link: String) throws {
    phone.saved.save(reading(link))
    let row = try #require(phone.savedItems().first { $0.link == link })
    row.category = longCategory
    try phone.context.save()
}

/// Over the notes cap (4000 units).
private let longNote = "LONG " + String(repeating: conjunct, count: 1500)

@Suite(.serialized) @MainActor struct SyncRound5Tests {
    let server = SyncFakeServer()
    let clock = SyncTestClock()

    private func serverNotes() -> String? {
        server.live(.savedItems).values.first?.values["notes"] as? String
    }

    // MARK: 1. Notes are held only for the notes field itself

    @Test func theLongExcerptIsOverItsCap() {
        #expect(longExcerpt.count == 1400 && longExcerpt.count <= SiteText.excerptLimit && longExcerpt.utf16.count > SyncCaps.savedExcerpt)
        #expect(longCategory.count == 80 && longCategory.utf16.count > SyncCaps.savedCategory)
        #expect(longNote.utf16.count > SyncCaps.savedNotes)
    }

    /// The reviewer's probeR4UnsendableExcerptNewerServerCopyFirstSync: a
    /// saved article never synced, held by its excerpt, while another
    /// phone's newer copy with notes is on the server at the first sync.
    @Test func anExcerptOverItsCapNeverReplacesANewerServerCopysNotes() async throws {
        let link = "https://news.example.com/long-excerpt-newer"
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        try saveHeldByCategory(phone, link)
        clock.advance(120)
        server.write(.savedItems, savedRow(link, notes: "Other phone's notes", at: ms(clock.now), excerpt: "Short"))
        await phone.sync()
        await phone.sync()
        #expect(serverNotes() == "Other phone's notes", "server notes now: \(String(describing: serverNotes()))")
        #expect(phone.savedItems().first?.notes.contains("Other phone's notes") == true, "phone notes: \(phone.savedItems().first?.notes ?? "")")
    }

    /// The reviewer's probeR4UnsendableExcerptNewerServerCopyMineVsTheirs:
    /// the same with notes typed here; both texts reach the server.
    @Test func anExcerptOverItsCapMergesNotesWithANewerServerCopy() async throws {
        let link = "https://news.example.com/long-excerpt-newer-2"
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        try saveHeldByCategory(phone, link)
        let saved = phone.saved
        let id = try #require(saved.entries.first).id
        saved.editNotes("Mine", for: id)
        #expect(saved.flushNotes())
        #expect(phone.savedItems().first?.notes == "Mine", "premise: notes stored")
        clock.advance(120)
        server.write(.savedItems, savedRow(link, notes: "Theirs", at: ms(clock.now), excerpt: "Short"))
        await phone.sync()
        await phone.sync()
        let onServer = serverNotes() ?? ""
        #expect(onServer.contains("Theirs"), "server notes now: \(onServer)")
        #expect(onServer.contains("Mine"), "server notes now: \(onServer)")
    }

    /// The reviewer's probeR4HeldByExcerptThenNewerServerCopy: held by its
    /// excerpt at a first sync with nothing on the server, then another
    /// phone saves it later with notes.
    @Test func aRowHeldByItsExcerptTakesALaterServerCopysNotes() async throws {
        let link = "https://news.example.com/long-excerpt-held"
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        try saveHeldByCategory(phone, link)
        await phone.sync()
        #expect(phone.engine.heldTooLong[.savedItems] == 1, "premise: held by its excerpt")
        clock.advance(120)
        server.write(.savedItems, savedRow(link, notes: "Other phone's notes", at: ms(clock.now), excerpt: "Short"))
        await phone.sync()
        await phone.sync()
        #expect(serverNotes() == "Other phone's notes", "server notes now: \(String(describing: serverNotes()))")
        #expect(phone.savedItems().first?.notes == "Other phone's notes")
    }

    /// Never synced, held by its excerpt, the server's copy older: this
    /// phone's row stays (it is later) and merges the server's notes; the
    /// server keeps its own (nothing is pushed while the excerpt is over).
    @Test func anExcerptOverItsCapKeepsAnOlderServerCopysNotes() async throws {
        let link = "https://news.example.com/long-excerpt-older"
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        try saveHeldByCategory(phone, link)
        let saved = phone.saved
        let id = try #require(saved.entries.first).id
        saved.editNotes("Mine", for: id)
        #expect(saved.flushNotes())
        server.write(.savedItems, savedRow(link, notes: "Theirs", at: ms(clock.now) - 60_000, excerpt: "Short"))
        await phone.sync()
        await phone.sync()
        #expect(serverNotes() == "Theirs", "server notes now: \(String(describing: serverNotes()))")
        let notes = phone.savedItems().first?.notes ?? ""
        #expect(notes.contains("Mine") && notes.contains("Theirs"), "phone notes: \(notes)")
        #expect(phone.engine.heldTooLong[.savedItems] == 1)
    }

    /// The same, then another phone edits the notes later: this phone's
    /// "Mine" never reached the server, and the row was never synced to
    /// this account, so it is merged again, never dropped.
    @Test func anExcerptOverItsCapKeepsItsNotesThroughALaterRemoteEdit() async throws {
        let link = "https://news.example.com/long-excerpt-older-then-newer"
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        try saveHeldByCategory(phone, link)
        let saved = phone.saved
        let id = try #require(saved.entries.first).id
        saved.editNotes("Mine", for: id)
        #expect(saved.flushNotes())
        server.write(.savedItems, savedRow(link, notes: "Theirs", at: ms(clock.now) - 60_000, excerpt: "Short"))
        await phone.sync()
        await phone.sync()
        #expect(phone.engine.heldTooLong[.savedItems] == 1, "premise: held by its excerpt")
        clock.advance(120)
        server.write(.savedItems, savedRow(link, notes: "Theirs, edited", at: ms(clock.now), excerpt: "Short"))
        await phone.sync()
        await phone.sync()
        let notes = phone.savedItems().first?.notes ?? ""
        #expect(notes.contains("Mine"), "phone notes: \(notes)")
        let onServer = serverNotes() ?? ""
        #expect(onServer.contains("Theirs, edited") && onServer.contains("Mine"), "server notes now: \(onServer)")
    }

    /// An ordinary saved article never synced meets a newer server copy and
    /// merges its notes, but its push is cut short (a 503); another phone
    /// then edits the notes again. "Mine" never reached the server, so it is
    /// merged again, never dropped by last-writer-wins.
    @Test func mergedNotesWhosePushWasCutShortMergeAgain() async throws {
        let link = "https://news.example.com/merged-push-cut"
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        phone.saved.save(reading(link))
        let saved = phone.saved
        let id = try #require(saved.entries.first).id
        saved.editNotes("Mine", for: id)
        #expect(saved.flushNotes())
        clock.advance(120)
        server.write(.savedItems, savedRow(link, notes: "Theirs", at: ms(clock.now)))
        server.failNext(503, path: SyncFakeServer.path(.savedItems), skipping: 1)
        await phone.sync()
        let merged = phone.savedItems().first?.notes ?? ""
        #expect(merged.contains("Mine") && merged.contains("Theirs"), "premise: merged here: \(merged)")
        #expect(serverNotes() == "Theirs", "premise: the push was cut short")
        clock.advance(3600)
        server.write(.savedItems, savedRow(link, notes: "Theirs, edited", at: ms(clock.now)))
        await phone.sync()
        await phone.sync()
        let notes = phone.savedItems().first?.notes ?? ""
        #expect(notes.contains("Mine") && notes.contains("Theirs, edited"), "phone notes: \(notes)")
        let onServer = serverNotes() ?? ""
        #expect(onServer.contains("Mine") && onServer.contains("Theirs, edited"), "server notes now: \(onServer)")
    }

    /// Excerpt AND notes over their caps, never synced, a newer server copy:
    /// the notes field itself cannot be sent, so this phone's note is kept
    /// exactly as it is and held; the server keeps the other phone's notes.
    @Test func anExcerptAndANoteOverTheirCapsKeepTheNoteAndSendNothing() async throws {
        let link = "https://news.example.com/both-long"
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        try saveHeldByCategory(phone, link)
        let row = try #require(phone.savedItems().first)
        row.notes = longNote
        row.updatedAt = clock.now
        try phone.context.save()
        clock.advance(120)
        server.write(.savedItems, savedRow(link, notes: "Theirs", at: ms(clock.now), excerpt: "Short"))
        server.clearRequests()
        await phone.sync()
        await phone.sync()
        #expect(server.pushes(SyncFakeServer.path(.savedItems)).isEmpty, "the held row was pushed")
        #expect(serverNotes() == "Theirs", "server notes now: \(String(describing: serverNotes()))")
        #expect(phone.savedItems().first?.notes == longNote)
        #expect(phone.savedItems().first?.category == "Sci", "the other fields follow the merge rule")
        #expect(phone.engine.heldTooLong[.savedItems] == 1)
    }

    /// Synced before; then another phone edits the notes, and this phone
    /// later edits its notes and gets an excerpt over the cap. This phone's
    /// row is later and wins here (last writer wins), but it cannot be
    /// sent: the server keeps the other phone's notes, nothing is merged.
    @Test func anExcerptOverItsCapOnASyncedRowWinsByTimeAndIsHeld() async throws {
        let link = "https://news.example.com/synced-then-long"
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        phone.saved.save(reading(link, excerpt: "Short"))
        await phone.sync()
        await phone.sync()
        #expect(server.live(.savedItems).count == 1)
        clock.advance(60)
        server.write(.savedItems, savedRow(link, notes: "Theirs", at: ms(clock.now), excerpt: "Short"))
        clock.advance(60)
        let row = try #require(phone.savedItems().first)
        row.category = longCategory
        row.notes = "Mine"
        row.updatedAt = clock.now
        try phone.context.save()
        server.clearRequests()
        await phone.sync()
        await phone.sync()
        #expect(server.pushes(SyncFakeServer.path(.savedItems)).isEmpty, "the held row was pushed")
        #expect(serverNotes() == "Theirs")
        #expect(phone.savedItems().first?.notes == "Mine")
        #expect(phone.engine.heldTooLong[.savedItems] == 1)
    }

    /// Synced before, held by its excerpt, and another phone's copy is
    /// newer: last writer wins, the server's copy is taken whole, and this
    /// phone's notes are never pushed over the other phone's.
    @Test func anExcerptOverItsCapOnASyncedRowLosesToANewerServerCopy() async throws {
        let link = "https://news.example.com/synced-long-loses"
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        phone.saved.save(reading(link, excerpt: "Short"))
        await phone.sync()
        await phone.sync()
        clock.advance(60)
        let row = try #require(phone.savedItems().first)
        row.category = longCategory
        row.notes = "Mine"
        row.updatedAt = clock.now
        try phone.context.save()
        await phone.sync()
        #expect(phone.engine.heldTooLong[.savedItems] == 1, "premise: held by its excerpt")
        clock.advance(60)
        server.write(.savedItems, savedRow(link, notes: "Theirs", at: ms(clock.now), excerpt: "Short"))
        server.clearRequests()
        await phone.sync()
        await phone.sync()
        #expect(server.pushes(SyncFakeServer.path(.savedItems)).isEmpty, "this phone's notes were pushed")
        #expect(serverNotes() == "Theirs")
        #expect(phone.savedItems().first?.notes == "Theirs")
        #expect(phone.engine.heldTooLong[.savedItems] ?? 0 == 0)
    }

    // MARK: 2. Owners on disk

    /// Two owner rows on disk at a sign-in to one of them: the owner is
    /// unknown, so the sign-in wipes, and exactly one owner is left on disk.
    @Test func twoOwnersOnDiskAtASignInWipe() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        phone.engine.forget(.signedIn(account: "user-a"))
        _ = phone.addItem("A row")
        await phone.sync()
        await phone.sync()
        #expect(!phone.marks().isEmpty)
        phone.context.insert(SyncOwner(account: "user-b", since: clock.now))
        try phone.context.save()
        #expect(try ModelContext(phone.container).fetchCount(FetchDescriptor<SyncOwner>()) == 2, "premise: two owners on disk")

        phone.engine.forget(.signedIn(account: "user-a"))
        #expect(phone.marks().isEmpty, "a sign-in with two owners on disk did not wipe")
        let fresh = ModelContext(phone.container)
        #expect(try fresh.fetch(FetchDescriptor<SyncOwner>()).map(\.account) == ["user-a"])
    }

    /// The same with the sign-in to the other owner on disk.
    @Test func twoOwnersOnDiskAtASignInToTheOtherWipe() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        phone.engine.forget(.signedIn(account: "user-a"))
        _ = phone.addItem("A row")
        await phone.sync()
        await phone.sync()
        phone.context.insert(SyncOwner(account: "user-b", since: clock.now))
        try phone.context.save()

        phone.engine.forget(.signedIn(account: "user-b"))
        #expect(phone.marks().isEmpty)
        let fresh = ModelContext(phone.container)
        #expect(try fresh.fetch(FetchDescriptor<SyncOwner>()).map(\.account) == ["user-b"])
    }

    /// After a wipe at account deletion no owner row is left on disk, even
    /// with two there before.
    @Test func aWipeLeavesNoOwnerOnDisk() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        phone.engine.forget(.signedIn(account: "user-a"))
        phone.context.insert(SyncOwner(account: "user-b", since: clock.now))
        try phone.context.save()
        #expect(phone.engine.forget(.accountGone))
        let fresh = ModelContext(phone.container)
        #expect(try fresh.fetchCount(FetchDescriptor<SyncOwner>()) == 0)
    }

    /// An owner row the engine's context does not show (stored through
    /// another context) still goes at a wipe.
    @Test func aWipeRemovesAnOwnerStoredThroughAnotherContext() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        phone.engine.forget(.signedIn(account: "user-a"))
        let other = ModelContext(phone.container)
        other.insert(SyncOwner(account: "user-b", since: clock.now))
        try other.save()
        phone.engine.forget(.signedIn(account: "user-c"))
        let fresh = ModelContext(phone.container)
        #expect(try fresh.fetch(FetchDescriptor<SyncOwner>()).map(\.account) == ["user-c"])
    }
}
