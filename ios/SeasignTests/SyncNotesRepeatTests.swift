import Foundation
import SwiftData
import Testing

@testable import Seasign

// Task 242: a saved article's merged notes no longer repeat. While a row has
// never synced, each remote edit replaced the copy of the other phone's
// notes merged before instead of appending another one; and the echo of
// this phone's own push, whose answer was lost, is recognised, so a trim
// made after it stays a trim. From the reviewer's fifth-round probes of
// task 237 (ReviewProbes237R5).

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
/// Over the category cap (200 units): the row is held by its category (an
/// AI-found article's category is its interest, up to 80 characters). Was
/// an excerpt over its cap, which task 241 item (c) trims in the pushed
/// copy instead of holding the row.
private let longCategory = String(repeating: conjunct, count: 80)
/// Over the notes cap (4000 units).
private let longNote = "LONG " + String(repeating: conjunct, count: 1500)

private func count(_ needle: String, in hay: String) -> Int { hay.components(separatedBy: needle).count - 1 }

@Suite(.serialized) @MainActor struct SyncNotesRepeatTests {
    let server = SyncFakeServer()
    let clock = SyncTestClock()

    private func serverNotes() -> String { (server.live(.savedItems).values.first?.values["notes"] as? String) ?? "<none>" }

    private func phoneWithMine(_ link: String, held: Bool) throws -> (SyncTestPhone, SavedModel) {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let saved = phone.saved
        saved.save(reading(link))
        if held {
            try #require(phone.savedItems().first).category = longCategory
            try phone.context.save()
        }
        let id = try #require(saved.entries.first).id
        saved.editNotes("Mine", for: id)
        #expect(saved.flushNotes())
        #expect(phone.savedItems().first?.notes == "Mine")
        return (phone, saved)
    }

    // MARK: The reviewer's three probes

    /// probeR5HeldByExcerptGrowthPerOlderRemoteEdit: never synced, held by
    /// its excerpt, this phone's edit later than every remote edit. Each
    /// remote edit replaces the one merged before; idle cycles add nothing.
    @Test func aHeldRowTakesEachOlderRemoteEditInPlaceOfTheLast() async throws {
        let link = "https://news.example.com/r5-growth-older"
        let (phone, _) = try phoneWithMine(link, held: true)
        let localTime = ms(try #require(phone.savedItems().first).updatedAt)
        for k in 1...4 {
            server.write(.savedItems, savedRow(link, notes: "Theirs v\(k)", at: localTime - 60_000 + k * 1000, excerpt: "Short"))
            await phone.sync()
        }
        let notes = phone.savedItems().first?.notes ?? ""
        #expect(count("Theirs v", in: notes) <= 2, "grows per remote edit: \(notes.debugDescription)")
        #expect(notes.contains("Mine"))
        #expect(notes == "Mine\n\nTheirs v4")
        server.clearRequests()
        let before = notes
        for _ in 0..<5 {
            clock.advance(120)
            await phone.sync()
        }
        #expect(phone.savedItems().first?.notes == before, "grows on idle cycles")
        #expect(server.pushes(SyncFakeServer.path(.savedItems)).isEmpty, "held row pushed on idle cycles")
    }

    /// probeR5PushFailingGrowthPerNewerRemoteEdit: an ordinary never-synced
    /// row; newer remote edits; every push of saved items gets a 503 while
    /// pulls are answered. One copy of the latest remote notes, and "Mine",
    /// reach the server; once synced, last writer wins.
    @Test func aRowWhosePushesFailTakesEachNewerRemoteEditInPlaceOfTheLast() async throws {
        let link = "https://news.example.com/r5-growth-503"
        let (phone, _) = try phoneWithMine(link, held: false)
        for k in 1...4 {
            clock.advance(3600)
            server.write(.savedItems, savedRow(link, notes: "Theirs v\(k)", at: ms(clock.now)))
            server.failNext(503, path: SyncFakeServer.path(.savedItems), skipping: 1)
            await phone.sync()
        }
        clock.advance(3600)
        await phone.sync()
        await phone.sync()
        let final = phone.savedItems().first?.notes ?? ""
        #expect(serverNotes().contains("Mine"), "Mine lost on server")
        #expect(serverNotes().contains("Theirs v4"), "latest remote lost on server")
        #expect(count("Theirs v", in: final) <= 2, "grows per remote edit while push fails: \(final.debugDescription)")
        #expect(final == "Theirs v4\n\nMine")
        #expect(serverNotes() == final)
        clock.advance(3600)
        server.write(.savedItems, savedRow(link, notes: "Theirs v5 only", at: ms(clock.now)))
        await phone.sync()
        await phone.sync()
        #expect(phone.savedItems().first?.notes == "Theirs v5 only", "still merging after synced: \(phone.savedItems().first?.notes ?? "")")
    }

    /// probeR5LostAnswerThenTrimIsKept: a merged never-synced row whose push
    /// is stored but whose answer is lost; the person then trims the note.
    /// The echo of this phone's own push is not merged back.
    @Test func aTrimAfterALostAnswerStaysATrim() async throws {
        let link = "https://news.example.com/r5-lost-answer"
        let (phone, saved) = try phoneWithMine(link, held: false)
        clock.advance(120)
        server.write(.savedItems, savedRow(link, notes: "Theirs", at: ms(clock.now)))
        server.loseAnswerNext(path: SyncFakeServer.path(.savedItems))
        await phone.sync()
        #expect(serverNotes() == "Theirs\n\nMine", "premise: the merged push was stored")
        clock.advance(3600)
        let id = try #require(saved.entries.first).id
        saved.editNotes("Mine only", for: id)
        #expect(saved.flushNotes())
        await phone.sync()
        await phone.sync()
        let notes = phone.savedItems().first?.notes ?? ""
        #expect(notes.contains("Mine only"), "typed text lost: \(notes.debugDescription)")
        #expect(serverNotes().contains("Mine only"), "typed text not on server")
        #expect(notes == "Mine only", "trim undone: \(notes.debugDescription)")
        #expect(serverNotes() == "Mine only")
    }

    // MARK: The cases walked before the fix

    /// The pure rule: a block joined before gives way only where it was
    /// joined, joiner included; never found by search inside the text, so
    /// a word of this phone's that the remote text also holds stays.
    @Test func theMergeRemovesOnlyTheBlockItJoined() {
        func merge(_ local: String, _ incoming: String, joined: String? = nil, first: Bool? = nil, echo: String? = nil, incomingFirst: Bool = false) -> SyncNotes.Merge {
            SyncNotes.merge(local: local, incoming: incoming, joined: joined, joinedFirst: first, echo: echo, incomingFirst: incomingFirst)
        }
        // Replaced at the end, and at the start (the take branch's order).
        #expect(merge("Mine\n\nTheirs v1", "Theirs v2", joined: "Theirs v1", first: false)
            == .init(notes: "Mine\n\nTheirs v2", joined: "Theirs v2", joinedFirst: false))
        #expect(merge("Theirs v1\n\nMine", "Theirs v2", joined: "Theirs v1", first: true)
            == .init(notes: "Theirs v2\n\nMine", joined: "Theirs v2", joinedFirst: true))
        // This phone had nothing of its own: the block alone is replaced.
        #expect(merge("Theirs v1", "Theirs v2", joined: "Theirs v1")
            == .init(notes: "Theirs v2", joined: "Theirs v2", joinedFirst: nil))
        // Never by search: "milk" inside this phone's text is not a block.
        #expect(merge("Remember the milk", "eggs", joined: "milk", first: false)
            == .init(notes: "Remember the milk\n\neggs", joined: "eggs", joinedFirst: false))
        // One text holds the other only as whole paragraphs (ruling 3):
        // inside a line it is appended, and then remembered as a block.
        #expect(merge("Remember the milk", "milk")
            == .init(notes: "Remember the milk\n\nmilk", joined: "milk", joinedFirst: false))
        #expect(merge("Mine", "Mine and theirs", incomingFirst: true)
            == .init(notes: "Mine and theirs\n\nMine", joined: "Mine and theirs", joinedFirst: true))
        // As whole paragraphs: nothing appended, nothing remembered, so this
        // phone's text is never taken for a remote block.
        #expect(merge("Remember\n\nmilk", "milk")
            == .init(notes: "Remember\n\nmilk", joined: nil, joinedFirst: nil))
        #expect(merge("Mine", "Theirs\n\nMine", incomingFirst: true)
            == .init(notes: "Theirs\n\nMine", joined: nil, joinedFirst: nil))
        // A block edited here is not removed: the next version is appended.
        #expect(merge("Mine\n\nTheirs v1 typed here", "Theirs v2", joined: "Theirs v1", first: false)
            == .init(notes: "Mine\n\nTheirs v1 typed here\n\nTheirs v2", joined: "Theirs v2", joinedFirst: false))
        // The echo of this phone's own push (cleaned as sent) adds nothing.
        #expect(merge("Mine only", "Theirs\n\nMine", joined: "Theirs", first: true, echo: "Theirs\n\nMine")
            == .init(notes: "Mine only", joined: "Theirs", joinedFirst: true))
        #expect(merge("Mine\u{200B} only", "Mine only", echo: "Mine only", incomingFirst: true)
            == .init(notes: "Mine\u{200B} only", joined: nil, joinedFirst: nil))
        // The other phone emptied its notes: its old block goes, this
        // phone's own text stays.
        #expect(merge("Mine\n\nTheirs v1", "", joined: "Theirs v1", first: false)
            == .init(notes: "Mine", joined: nil, joinedFirst: nil))
    }

    /// Ruling 4: only at the edge where it was joined; anything else is in
    /// doubt and the new version is appended.
    @Test func aBlockIsReplacedOnlyAtTheEdgeItWasJoined() {
        func merge(_ local: String, joined: String, first: Bool?, incomingFirst: Bool) -> String {
            SyncNotes.merge(local: local, incoming: "T2", joined: joined, joinedFirst: first, echo: nil, incomingFirst: incomingFirst).notes
        }
        // Joined at the start, the same text typed at the end: the start goes.
        #expect(merge("T\n\nMine\n\nT", joined: "T", first: true, incomingFirst: true) == "T2\n\nMine\n\nT")
        #expect(merge("T\n\nMine\n\nT", joined: "T", first: true, incomingFirst: false) == "T2\n\nMine\n\nT")
        // Joined at the end, the same text typed at the start: the end goes.
        #expect(merge("T\n\nMine\n\nT", joined: "T", first: false, incomingFirst: true) == "T\n\nMine\n\nT2")
        // Joined at the start, now only at the end (moved): appended.
        #expect(merge("Mine\n\nT", joined: "T", first: true, incomingFirst: true) == "T2\n\nMine\n\nT")
        #expect(merge("T\n\nMine", joined: "T", first: false, incomingFirst: false) == "T\n\nMine\n\nT2")
        // It stood alone (or where is not known) and text was typed around
        // it: appended, never cut out.
        #expect(merge("T\n\nmy note", joined: "T", first: nil, incomingFirst: true) == "T2\n\nT\n\nmy note")
        #expect(merge("my note\n\nT", joined: "T", first: nil, incomingFirst: false) == "my note\n\nT\n\nT2")
        // Still the whole note: replaced, wherever it was.
        #expect(merge("T", joined: "T", first: nil, incomingFirst: true) == "T2")
        #expect(merge("T", joined: "T", first: true, incomingFirst: false) == "T2")
    }

    /// Ruling 3: paragraphs, not letters.
    @Test func oneTextHoldsAnotherOnlyAsWholeParagraphs() {
        #expect(SyncNotes.holds("Great read", "Great read"))
        #expect(SyncNotes.holds("Great read\u{200B}", "Great read"))
        #expect(SyncNotes.holds("A\n\nB\n\nC", "B\n\nC"))
        #expect(SyncNotes.holds("A\n\n  B  \n \nC", "B"))
        #expect(SyncNotes.holds("A\nB\n\nC", "A\nB"))
        #expect(!SyncNotes.holds("Great read", "eat"))
        #expect(!SyncNotes.holds("first thought, then more", "first thought"))
        #expect(!SyncNotes.holds("A\nB", "A"), "a line of a paragraph is not a paragraph")
        #expect(!SyncNotes.holds("A\n\nB\n\nC", "A\n\nC"), "not a run")
        #expect(!SyncNotes.holds("A", ""))
        #expect(SyncNotes.paragraphs("a\r\nb\n\n\nc") == ["a\r\nb", "c"])
        #expect(SyncRekey.mergedNotes(kept: "Buy milk", other: "milk") == "Buy milk\n\nmilk")
        #expect(SyncRekey.mergedNotes(kept: "Buy milk\n\nmilk", other: "milk") == "Buy milk\n\nmilk")
        #expect(SyncRekey.mergedNotes(kept: "", other: "milk") == "milk")
        #expect(SyncRekey.mergedNotes(kept: "milk", other: " \n ") == "milk")
    }

    /// A held row (excerpt over its cap) never synced: an older remote edit
    /// merged, the person types offline inside the merged block, a sign-out
    /// and a sign-in to the same account, another older remote edit. The
    /// edited block is not removed (nothing typed is lost); the new remote
    /// text is appended once; idle cycles add nothing.
    @Test func aBlockEditedOfflineIsKeptAndTheNextEditAppended() async throws {
        let link = "https://news.example.com/t242-edited-block"
        let (phone, saved) = try phoneWithMine(link, held: true)
        #expect(phone.engine.forget(.signedIn(account: "user-a")))
        let localTime = ms(try #require(phone.savedItems().first).updatedAt)
        server.write(.savedItems, savedRow(link, notes: "Theirs v1", at: localTime - 60_000, excerpt: "Short"))
        await phone.sync()
        #expect(phone.savedItems().first?.notes == "Mine\n\nTheirs v1")
        #expect(phone.engine.forget(.signedOut))
        clock.advance(60)
        let id = try #require(saved.entries.first).id
        saved.editNotes("Mine\n\nTheirs v1 typed offline", for: id)
        #expect(saved.flushNotes())
        #expect(phone.engine.forget(.signedIn(account: "user-a")))
        server.write(.savedItems, savedRow(link, notes: "Theirs v2", at: localTime - 50_000, excerpt: "Short"))
        await phone.sync()
        #expect(phone.savedItems().first?.notes == "Mine\n\nTheirs v1 typed offline\n\nTheirs v2")
        // The next one replaces only the block joined last.
        server.write(.savedItems, savedRow(link, notes: "Theirs v3", at: localTime - 40_000, excerpt: "Short"))
        await phone.sync()
        #expect(phone.savedItems().first?.notes == "Mine\n\nTheirs v1 typed offline\n\nTheirs v3")
        server.clearRequests()
        for _ in 0..<3 { clock.advance(120); await phone.sync() }
        #expect(phone.savedItems().first?.notes == "Mine\n\nTheirs v1 typed offline\n\nTheirs v3")
        #expect(server.pushes(SyncFakeServer.path(.savedItems)).isEmpty)
    }

    /// Pushes failing with a 503, with a sign-out and a sign-in to the same
    /// account between remote edits: what was remembered is kept with the
    /// marks, so the latest remote version still replaces the last.
    @Test func aSameAccountSignInMidwayKeepsWhatWasJoined() async throws {
        let link = "https://news.example.com/t242-503-signin"
        let (phone, _) = try phoneWithMine(link, held: false)
        #expect(phone.engine.forget(.signedIn(account: "user-a")))
        for k in 1...3 {
            clock.advance(3600)
            server.write(.savedItems, savedRow(link, notes: "Theirs v\(k)", at: ms(clock.now)))
            server.failNext(503, path: SyncFakeServer.path(.savedItems), skipping: 1)
            await phone.sync()
            #expect(phone.engine.forget(.signedOut))
            #expect(phone.engine.forget(.signedIn(account: "user-a")))
        }
        #expect(phone.savedItems().first?.notes == "Theirs v3\n\nMine")
        clock.advance(3600)
        await phone.sync()
        #expect(serverNotes() == "Theirs v3\n\nMine")
        let mark = try #require(phone.marks().first { $0.table == SyncTable.savedItems.rawValue })
        #expect(mark.serverUpdatedAt != nil && mark.notesJoined == nil && mark.notesSent == nil)
    }

    /// A sign-in to another account wipes the marks and with them what was
    /// remembered: the old rule (append) applies, so nothing is lost and
    /// nothing of account A's server is taken for B's.
    @Test func aSignInToAnotherAccountForgetsWhatWasJoined() async throws {
        let link = "https://news.example.com/t242-other-account"
        let (phone, _) = try phoneWithMine(link, held: false)
        #expect(phone.engine.forget(.signedIn(account: "user-a")))
        clock.advance(3600)
        server.write(.savedItems, savedRow(link, notes: "Theirs A", at: ms(clock.now)))
        server.failNext(503, path: SyncFakeServer.path(.savedItems), skipping: 1)
        await phone.sync()
        #expect(phone.savedItems().first?.notes == "Theirs A\n\nMine")
        server.wipeAccount()
        #expect(phone.engine.forget(.signedIn(account: "user-b")))
        #expect(phone.marks().isEmpty)
        clock.advance(3600)
        server.write(.savedItems, savedRow(link, notes: "Theirs B", at: ms(clock.now)))
        await phone.sync()
        await phone.sync()
        #expect(phone.savedItems().first?.notes == "Theirs B\n\nTheirs A\n\nMine")
        #expect(serverNotes() == "Theirs B\n\nTheirs A\n\nMine")
    }

    /// The echo of this phone's push (answer lost) comes back LATER than
    /// the send (another phone, its clock ahead, touched the row without
    /// changing its notes). Ruling 1: a server row later than this phone's
    /// send is another phone's text, so it is merged: the trim is undone,
    /// nothing is lost (was anEchoLaterThanATrimKeepsTheTrim, which kept
    /// the trim and so would also have taken another phone's identical
    /// text for the echo).
    @Test func anEchoLaterThanTheSendIsMergedAsAnotherPhonesText() async throws {
        let link = "https://news.example.com/t242-echo-later"
        let (phone, saved) = try phoneWithMine(link, held: false)
        clock.advance(120)
        server.write(.savedItems, savedRow(link, notes: "Theirs", at: ms(clock.now)))
        server.loseAnswerNext(path: SyncFakeServer.path(.savedItems))
        await phone.sync()
        let echo = serverNotes()
        #expect(echo == "Theirs\n\nMine")
        clock.advance(60)
        let id = try #require(saved.entries.first).id
        saved.editNotes("Mine only", for: id)
        #expect(saved.flushNotes())
        // Another phone, an hour ahead, renames the article; notes untouched.
        var row = savedRow(link, notes: echo, at: ms(clock.now) + 3_600_000)
        row["title"] = "A better headline"
        server.write(.savedItems, row)
        await phone.sync()
        await phone.sync()
        let item = try #require(phone.savedItems().first)
        #expect(item.notes == "Theirs\n\nMine\n\nMine only")
        #expect(item.title == "A better headline")
        #expect(serverNotes() == "Theirs\n\nMine\n\nMine only")
    }

    /// The same lost answer, then a REAL remote edit (not the echo) before
    /// the trim goes up: the trim is not lost, the remote text is added.
    @Test func aTrimAfterALostAnswerMeetsARealRemoteEdit() async throws {
        let link = "https://news.example.com/t242-trim-then-remote"
        let (phone, saved) = try phoneWithMine(link, held: false)
        clock.advance(120)
        server.write(.savedItems, savedRow(link, notes: "Theirs", at: ms(clock.now)))
        server.loseAnswerNext(path: SyncFakeServer.path(.savedItems))
        await phone.sync()
        clock.advance(60)
        let id = try #require(saved.entries.first).id
        saved.editNotes("Mine only", for: id)
        #expect(saved.flushNotes())
        clock.advance(3600)
        server.write(.savedItems, savedRow(link, notes: "Theirs, edited", at: ms(clock.now)))
        await phone.sync()
        await phone.sync()
        let notes = phone.savedItems().first?.notes ?? ""
        #expect(notes.contains("Mine only") && notes.contains("Theirs, edited"))
        #expect(serverNotes() == notes)
    }

    /// The echo of the lost answer is pulled after the trim and not merged
    /// back; the trim's own push then gets a 503, and a newer remote edit
    /// comes: the row is still never synced, so the trim is merged with the
    /// remote text, never replaced by it.
    @Test func aTrimWhosePushFailsAfterTheEchoMeetsANewerRemoteEdit() async throws {
        let link = "https://news.example.com/t242-echo-then-503"
        let (phone, saved) = try phoneWithMine(link, held: false)
        clock.advance(120)
        server.write(.savedItems, savedRow(link, notes: "Theirs", at: ms(clock.now)))
        server.loseAnswerNext(path: SyncFakeServer.path(.savedItems))
        await phone.sync()
        #expect(serverNotes() == "Theirs\n\nMine")
        clock.advance(60)
        let id = try #require(saved.entries.first).id
        saved.editNotes("Mine only", for: id)
        #expect(saved.flushNotes())
        server.failNext(503, path: SyncFakeServer.path(.savedItems), skipping: 1)
        await phone.sync()
        #expect(phone.savedItems().first?.notes == "Mine only", "echo merged back")
        #expect(serverNotes() == "Theirs\n\nMine", "premise: the trim's push failed")
        clock.advance(3600)
        server.write(.savedItems, savedRow(link, notes: "Theirs, edited", at: ms(clock.now)))
        await phone.sync()
        await phone.sync()
        #expect(phone.savedItems().first?.notes == "Theirs, edited\n\nMine only")
        #expect(serverNotes() == "Theirs, edited\n\nMine only")
    }

    // MARK: The review of task 242 (ReviewProbes242), as the lead ruled

    private func savedMark(_ phone: SyncTestPhone) -> SyncMark? { phone.marks().first { $0.table == SyncTable.savedItems.rawValue } }

    /// Quiet cycles after one settling cycle: how many saved-item pushes.
    private func quietPushes(_ phone: SyncTestPhone) async -> Int {
        clock.advance(120)
        await phone.sync()
        server.clearRequests()
        for _ in 0..<4 { clock.advance(120); await phone.sync() }
        return server.pushes(SyncFakeServer.path(.savedItems)).count
    }

    /// Edits the notes through a model read from the store now (one made
    /// earlier still holds the notes from before a sync).
    private func edit(_ phone: SyncTestPhone, _ id: UUID, _ notes: String) {
        let saved = phone.saved
        saved.editNotes(notes, for: id)
        #expect(saved.flushNotes())
    }

    private func phone(_ link: String, notes: String) throws -> (SyncTestPhone, SavedModel, UUID) {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let saved = phone.saved
        saved.save(reading(link))
        let id = try #require(saved.entries.first).id
        edit(phone, id, notes)
        return (phone, saved, id)
    }

    /// probeEchoIdenticalTextFromAnotherPhone (ruling 1): this phone's push
    /// of "Mine" never reached the server (503), the person changed it to
    /// "Bye"; an hour later another phone saves the article with "Mine".
    /// That text is later than this phone's send, so it is the other
    /// phone's, never this phone's echo: merged, never overwritten.
    @Test func anIdenticalTextTypedLaterOnAnotherPhoneIsNotTakenForTheEcho() async throws {
        let link = "https://news.example.com/t242r-echo-identical"
        let path = SyncFakeServer.path(.savedItems)
        let (phone, _, id) = try phone(link, notes: "Mine")
        server.failNext(503, path: path, skipping: 1)
        await phone.sync()
        #expect(server.live(.savedItems).isEmpty, "premise: nothing reached the server")
        clock.advance(60)
        edit(phone, id, "Bye")
        clock.advance(3600)
        server.write(.savedItems, savedRow(link, notes: "Mine", at: ms(clock.now)))
        await phone.sync()
        await phone.sync()
        #expect(phone.savedItems().first?.notes == "Mine\n\nBye")
        #expect(serverNotes() == "Mine\n\nBye", "other phone's later 'Mine' overwritten: server \(serverNotes().debugDescription)")
        #expect(await quietPushes(phone) == 0)
    }

    /// probeCapAfterRememberedBlock (ruling 2): this phone's note near the
    /// editor's limit, never synced; a remote V1 merged makes it too long
    /// (held); a remote V2 then arrives. The held row is not marked synced
    /// at V2's time: when the person shortens the note, it is merged with
    /// V2, never pushed over it.
    @Test func aHeldNoteMeetingALaterRemoteVersionMergesItOnceShortened() async throws {
        let link = "https://news.example.com/t242r-cap"
        let (phone, _, id) = try phone(link, notes: "Mine " + String(repeating: "a", count: 1990))
        let own = try #require(phone.savedItems().first?.notes)
        clock.advance(3600)
        let v1 = "V1 " + String(repeating: "b", count: 2100)
        server.write(.savedItems, savedRow(link, notes: v1, at: ms(clock.now)))
        await phone.sync()
        #expect(phone.savedItems().first?.notes == v1 + "\n\n" + own)
        #expect(phone.engine.heldTooLong[.savedItems] == 1, "premise: the merged note is over the cap")
        clock.advance(3600)
        let v2 = "V2 " + String(repeating: "c", count: 2100)
        server.write(.savedItems, savedRow(link, notes: v2, at: ms(clock.now)))
        await phone.sync()
        #expect(phone.savedItems().first?.notes == v1 + "\n\n" + own, "the held note is kept as it is")
        #expect(savedMark(phone)?.serverUpdatedAt == nil, "marked synced at V2's time")
        #expect(await quietPushes(phone) == 0)
        clock.advance(60)
        edit(phone, id, "Mine trimmed")
        await phone.sync()
        await phone.sync()
        #expect(phone.savedItems().first?.notes == v2 + "\n\nMine trimmed", "V2 lost here")
        #expect(serverNotes() == v2 + "\n\nMine trimmed", "V2 overwritten on the server")
        #expect(phone.engine.heldTooLong[.savedItems] == nil)
        #expect(await quietPushes(phone) == 0)
    }

    /// Ruling 1, the time sent: a push the server refused (400) stored
    /// nothing, so nothing is remembered as sent; another phone's "Mine",
    /// typed BEFORE this phone's send, then reaches the server: merged.
    @Test func anIdenticalTextTypedBeforeARefusedSendIsMerged() async throws {
        let link = "https://news.example.com/t242r-echo-refused"
        let path = SyncFakeServer.path(.savedItems)
        let (phone, _, id) = try phone(link, notes: "Mine")
        let sentAt = ms(try #require(phone.savedItems().first).updatedAt)
        server.failNext(400, path: path, skipping: 1)
        await phone.sync()
        #expect(server.live(.savedItems).isEmpty, "premise: nothing stored")
        #expect(savedMark(phone)?.notesSent == nil && savedMark(phone)?.notesSentAt == nil)
        clock.advance(60)
        edit(phone, id, "Bye")
        server.write(.savedItems, savedRow(link, notes: "Mine", at: sentAt - 30_000))
        await phone.sync()
        await phone.sync()
        #expect(phone.savedItems().first?.notes == "Bye\n\nMine")
        #expect(serverNotes() == "Bye\n\nMine")
    }

    /// Ruling 2, the other branch: never synced, its own note over the cap,
    /// a remote version OLDER than it. Not marked synced at the server's
    /// time: once shortened, the server's notes are merged, never pushed
    /// over by last-writer-wins.
    @Test func aHeldNoteMeetingAnOlderRemoteVersionMergesItOnceShortened() async throws {
        let link = "https://news.example.com/t242r-held-older"
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        phone.saved.save(reading(link))
        let row = try #require(phone.savedItems().first)
        row.notes = longNote
        row.updatedAt = clock.now
        try phone.context.save()
        server.write(.savedItems, savedRow(link, notes: "Theirs", at: ms(clock.now) - 60_000))
        await phone.sync()
        await phone.sync()
        #expect(phone.savedItems().first?.notes == longNote)
        #expect(phone.engine.heldTooLong[.savedItems] == 1)
        #expect(savedMark(phone)?.serverUpdatedAt == nil)
        #expect(serverNotes() == "Theirs")
        clock.advance(60)
        row.notes = "Mine trimmed"
        row.updatedAt = clock.now
        try phone.context.save()
        await phone.sync()
        await phone.sync()
        #expect(phone.savedItems().first?.notes == "Theirs\n\nMine trimmed")
        #expect(serverNotes() == "Theirs\n\nMine trimmed")
        #expect(await quietPushes(phone) == 0)
    }

    /// Ruling 2: the shortened note, merged with the server's, is over the
    /// cap again: held again, nothing pushed, the server's text now in the
    /// note (shown to the person); what the person then deletes is theirs
    /// to delete.
    @Test func aShortenedNoteMergedOverTheCapIsHeldAgain() async throws {
        let link = "https://news.example.com/t242r-cap-again"
        let path = SyncFakeServer.path(.savedItems)
        let (phone, _, id) = try phone(link, notes: "Mine " + String(repeating: "a", count: 1990))
        let own = try #require(phone.savedItems().first?.notes)
        clock.advance(3600)
        let v1 = "V1 " + String(repeating: "b", count: 2100)
        server.write(.savedItems, savedRow(link, notes: v1, at: ms(clock.now)))
        await phone.sync()
        clock.advance(3600)
        let v2 = "V2 " + String(repeating: "c", count: 2100)
        server.write(.savedItems, savedRow(link, notes: v2, at: ms(clock.now)))
        await phone.sync()
        #expect(savedMark(phone)?.notesUnmerged == v2)
        clock.advance(60)
        edit(phone, id, own)
        server.clearRequests()
        await phone.sync()
        await phone.sync()
        #expect(phone.savedItems().first?.notes == v2 + "\n\n" + own)
        #expect(phone.engine.heldTooLong[.savedItems] == 1)
        #expect(server.pushes(path).isEmpty)
        #expect(savedMark(phone)?.notesUnmerged == nil)
        #expect(serverNotes() == v2)
        clock.advance(60)
        edit(phone, id, "Short now")
        await phone.sync()
        await phone.sync()
        #expect(phone.savedItems().first?.notes == "Short now")
        #expect(serverNotes() == "Short now")
    }

    /// Ruling 2 on a row synced before: its note made too long here, a later
    /// remote V2 (not merged into the held note), the person shortens it,
    /// and a remote V3 lands before this phone syncs again. The row is not
    /// synced at V2's time, so V3 meets it as a row never synced: merged,
    /// never taken over the shortened note (V2 is V3's own earlier text).
    @Test func aSyncedRowWithAHeldNoteMergesTheNextVersionAfterShortening() async throws {
        let link = "https://news.example.com/t242r-synced-held"
        let (phone, _, id) = try phone(link, notes: "Base")
        await phone.sync()
        await phone.sync()
        #expect(serverNotes() == "Base" && savedMark(phone)?.serverUpdatedAt != nil, "premise: synced")
        clock.advance(60)
        let row = try #require(phone.savedItems().first)
        row.notes = longNote
        row.updatedAt = clock.now
        try phone.context.save()
        await phone.sync()
        #expect(phone.engine.heldTooLong[.savedItems] == 1)
        clock.advance(60)
        server.write(.savedItems, savedRow(link, notes: "Base, V2", at: ms(clock.now)))
        await phone.sync()
        #expect(phone.savedItems().first?.notes == longNote)
        #expect(savedMark(phone)?.serverUpdatedAt == nil)
        clock.advance(60)
        edit(phone, id, "Short")
        clock.advance(60)
        server.write(.savedItems, savedRow(link, notes: "Base, V3", at: ms(clock.now)))
        await phone.sync()
        await phone.sync()
        #expect(phone.savedItems().first?.notes == "Base, V3\n\nShort")
        #expect(serverNotes() == "Base, V3\n\nShort")
        #expect(await quietPushes(phone) == 0)
    }

    /// probeShortNoteAbsorbedBySubstring (ruling 3): this phone's short
    /// note "eat" is inside "Great read", but not as a paragraph: kept.
    @Test func aShortNoteInsideAWordIsNotAbsorbed() {
        let merge = SyncNotes.merge(local: "Buy milk\n\neat", incoming: "Great read", joined: "Buy milk", joinedFirst: true, echo: nil, incomingFirst: true)
        #expect(merge == .init(notes: "Great read\n\neat", joined: "Great read", joinedFirst: true))
        // probeAbsorbThenFurtherVersion: a short note never sticks as a
        // remote version's; the next version replaces only the block.
        let a = SyncNotes.merge(local: "Buy milk\n\nCall", incoming: "Call mum", joined: "Buy milk", joinedFirst: true, echo: nil, incomingFirst: true)
        #expect(a == .init(notes: "Call mum\n\nCall", joined: "Call mum", joinedFirst: true))
        let b = SyncNotes.merge(local: a.notes, incoming: "Ring dad", joined: a.joined, joinedFirst: a.joinedFirst, echo: nil, incomingFirst: true)
        #expect(b.notes == "Ring dad\n\nCall")
    }

    /// probeTypedTextAroundTheBlock (ruling 4): the block "T" was joined at
    /// the start; the person types a paragraph and a trailing "T". The next
    /// remote version replaces the block at the start only.
    @Test func aBlockJoinedAtTheStartIsReplacedOnlyThere() async throws {
        let link = "https://news.example.com/t242r-around"
        let path = SyncFakeServer.path(.savedItems)
        let (phone, _, id) = try phone(link, notes: "Mine")
        clock.advance(3600)
        server.write(.savedItems, savedRow(link, notes: "T", at: ms(clock.now)))
        server.failNext(503, path: path, skipping: 1)
        await phone.sync()
        #expect(phone.savedItems().first?.notes == "T\n\nMine")
        clock.advance(60)
        edit(phone, id, "T\n\nMine\n\nnew typed\n\nT")
        clock.advance(3600)
        server.write(.savedItems, savedRow(link, notes: "T2", at: ms(clock.now)))
        server.failNext(503, path: path, skipping: 1)
        await phone.sync()
        #expect(phone.savedItems().first?.notes == "T2\n\nMine\n\nnew typed\n\nT")
        clock.advance(60)
        await phone.sync()
        #expect(serverNotes() == "T2\n\nMine\n\nnew typed\n\nT")
        #expect(await quietPushes(phone) == 0)
    }

    // MARK: Store migration

    /// The store as task 237 round 5 left it (`SyncMark` without
    /// `notesJoined` and `notesSent`), on real files: it opens with every
    /// mark kept and the two new fields empty, and they are saved and read
    /// back after a merge.
    @Test func aStoreFromRound5OpensAndRemembersAfterIt() async throws {
        let files = try TemporaryStore()
        defer { files.remove() }
        let link = "https://news.example.com/t242-migration"
        let savedID = SyncIDs.saved(link: link)
        let listID = UUID()
        do {
            let user: [any PersistentModel.Type] = SeasignSchema.userModels.map {
                ObjectIdentifier($0) == ObjectIdentifier(SyncMark.self) ? Task242BeforeSchema.SyncMark.self : $0
            }
            let old = try ModelContainer(
                for: Schema(user + SeasignSchema.cacheModels),
                configurations: [
                    ModelConfiguration("user", schema: Schema(user), url: files.files.user),
                    ModelConfiguration("cache", schema: Schema(SeasignSchema.cacheModels), url: files.files.cache),
                ]
            )
            let context = ModelContext(old)
            let item = SavedItem(id: savedID, reading(link), notes: "Mine", savedAt: clock.now)
            item.updatedAt = clock.now
            context.insert(item)
            context.insert(Task242BeforeSchema.SyncMark(table: SyncTable.savedItems.rawValue, rowID: SyncIDs.wire(savedID)))
            context.insert(ListItem(id: listID, kind: .todo, title: "Synced", createdAt: clock.now))
            let synced = Task242BeforeSchema.SyncMark(table: SyncTable.listItems.rawValue, rowID: SyncIDs.wire(listID))
            synced.serverUpdatedAt = ms(clock.now)
            synced.holdAt = 7
            synced.holdRaw = SyncHold.limitReached.rawValue
            context.insert(synced)
            context.insert(StoreMigration(name: SyncRekey.onceName, doneAt: clock.now))
            try context.save()
        }
        do {
            let opened = try StarterContent.open(files.files, now: clock.now)
            let context = ModelContext(opened.container)
            let marks = try context.fetch(FetchDescriptor<SyncMark>())
            #expect(marks.count == 2)
            #expect(marks.allSatisfy { $0.notesJoined == nil && $0.notesSent == nil })
            let kept = try #require(marks.first { $0.table == SyncTable.listItems.rawValue })
            #expect(kept.serverUpdatedAt == ms(clock.now) && kept.holdAt == 7 && kept.hold == .limitReached)
            #expect(try context.fetch(FetchDescriptor<SavedItem>()).map(\.notes) == ["Mine"])
            let phone = try SyncTestPhone(server: server, clock: clock, seeded: false, store: opened.container)
            clock.advance(3600)
            server.write(.savedItems, savedRow(link, notes: "Theirs v1", at: ms(clock.now)))
            server.failNext(503, path: SyncFakeServer.path(.savedItems), skipping: 1)
            await phone.sync()
            #expect(phone.savedItems().first?.notes == "Theirs v1\n\nMine")
        }
        let reopened = try StarterContent.open(files.files, now: clock.now)
        let mark = try #require(try ModelContext(reopened.container).fetch(FetchDescriptor<SyncMark>()).first { $0.table == SyncTable.savedItems.rawValue })
        #expect(mark.serverUpdatedAt == nil)
        #expect(mark.notesJoined == "Theirs v1")
        #expect(mark.notesSent == "Theirs v1\n\nMine")
    }
    /// The store as task 242's first version left it (`SyncMark` with
    /// `notesJoined` and `notesSent`, without `notesJoinedFirst`,
    /// `notesSentAt` and `notesUnmerged`), on real files: it opens with
    /// every mark and both remembered texts kept and the three new fields
    /// empty. A block remembered without its edge is in doubt (ruling 4):
    /// the next version is appended, never cut in. The new fields are saved
    /// and read back.
    @Test func aStoreFromTask242sFirstVersionOpensAndKeepsWhatItRemembered() async throws {
        let files = try TemporaryStore()
        defer { files.remove() }
        let link = "https://news.example.com/t242-migration-v1"
        let savedID = SyncIDs.saved(link: link)
        do {
            let user: [any PersistentModel.Type] = SeasignSchema.userModels.map {
                ObjectIdentifier($0) == ObjectIdentifier(SyncMark.self) ? Task242V1Schema.SyncMark.self : $0
            }
            let old = try ModelContainer(
                for: Schema(user + SeasignSchema.cacheModels),
                configurations: [
                    ModelConfiguration("user", schema: Schema(user), url: files.files.user),
                    ModelConfiguration("cache", schema: Schema(SeasignSchema.cacheModels), url: files.files.cache),
                ]
            )
            let context = ModelContext(old)
            let item = SavedItem(id: savedID, reading(link), notes: "Theirs v1\n\nMine", savedAt: clock.now)
            item.updatedAt = clock.now
            context.insert(item)
            let mark = Task242V1Schema.SyncMark(table: SyncTable.savedItems.rawValue, rowID: SyncIDs.wire(savedID))
            mark.notesJoined = "Theirs v1"
            mark.notesSent = "Theirs v1\n\nMine"
            context.insert(mark)
            context.insert(StoreMigration(name: SyncRekey.onceName, doneAt: clock.now))
            try context.save()
        }
        do {
            let opened = try StarterContent.open(files.files, now: clock.now)
            let context = ModelContext(opened.container)
            let mark = try #require(try context.fetch(FetchDescriptor<SyncMark>()).first)
            #expect(mark.notesJoined == "Theirs v1" && mark.notesSent == "Theirs v1\n\nMine")
            #expect(mark.notesJoinedFirst == nil && mark.notesSentAt == nil && mark.notesUnmerged == nil && mark.serverUpdatedAt == nil)
            let phone = try SyncTestPhone(server: server, clock: clock, seeded: false, store: opened.container)
            clock.advance(3600)
            server.write(.savedItems, savedRow(link, notes: "Theirs v2", at: ms(clock.now)))
            server.failNext(503, path: SyncFakeServer.path(.savedItems), skipping: 1)
            await phone.sync()
            #expect(phone.savedItems().first?.notes == "Theirs v2\n\nTheirs v1\n\nMine")
        }
        let reopened = try StarterContent.open(files.files, now: clock.now)
        let mark = try #require(try ModelContext(reopened.container).fetch(FetchDescriptor<SyncMark>()).first { $0.table == SyncTable.savedItems.rawValue })
        #expect(mark.serverUpdatedAt == nil)
        #expect(mark.notesJoined == "Theirs v2" && mark.notesJoinedFirst == true)
        #expect(mark.notesSent == "Theirs v2\n\nTheirs v1\n\nMine" && mark.notesSentAt != nil)
        #expect(mark.notesUnmerged == nil)
    }
}

/// `SyncMark` as task 242's first version (8d7f2c2, b857c41) left it,
/// before its review added `notesJoinedFirst`, `notesSentAt` and
/// `notesUnmerged`.
enum Task242V1Schema {
    @Model
    final class SyncMark {
        var table: String
        var rowID: String
        var serverUpdatedAt: Int?
        var holdAt: Int?
        var holdRaw: String?
        var notesJoined: String?
        var notesSent: String?

        init(table: String, rowID: String) {
            self.table = table
            self.rowID = rowID
        }
    }
}

/// `SyncMark` as task 237 round 5 (f75ab83) left it, before task 242 added
/// `notesJoined` and `notesSent`.
enum Task242BeforeSchema {
    @Model
    final class SyncMark {
        var table: String
        var rowID: String
        var serverUpdatedAt: Int?
        var holdAt: Int?
        var holdRaw: String?

        init(table: String, rowID: String) {
            self.table = table
            self.rowID = rowID
        }
    }
}
