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
/// Over the excerpt cap (1200 units): the row is held by its excerpt.
private let longExcerpt = String(repeating: conjunct, count: 450)

private func count(_ needle: String, in hay: String) -> Int { hay.components(separatedBy: needle).count - 1 }

@Suite(.serialized) @MainActor struct SyncNotesRepeatTests {
    let server = SyncFakeServer()
    let clock = SyncTestClock()

    private func serverNotes() -> String { (server.live(.savedItems).values.first?.values["notes"] as? String) ?? "<none>" }

    private func phoneWithMine(_ link: String, excerpt: String?) throws -> (SyncTestPhone, SavedModel) {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let saved = phone.saved
        saved.save(reading(link, excerpt: excerpt))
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
        let (phone, _) = try phoneWithMine(link, excerpt: longExcerpt)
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
        let (phone, _) = try phoneWithMine(link, excerpt: nil)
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
        let (phone, saved) = try phoneWithMine(link, excerpt: nil)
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
        // Replaced at the end, and at the start (the take branch's order).
        #expect(SyncNotes.merge(local: "Mine\n\nTheirs v1", incoming: "Theirs v2", joined: "Theirs v1", sent: nil, incomingFirst: false)
            == .init(notes: "Mine\n\nTheirs v2", joined: "Theirs v2"))
        #expect(SyncNotes.merge(local: "Theirs v1\n\nMine", incoming: "Theirs v2", joined: "Theirs v1", sent: nil, incomingFirst: false)
            == .init(notes: "Theirs v2\n\nMine", joined: "Theirs v2"))
        // This phone had nothing of its own: the block alone is replaced.
        #expect(SyncNotes.merge(local: "Theirs v1", incoming: "Theirs v2", joined: "Theirs v1", sent: nil, incomingFirst: false)
            == .init(notes: "Theirs v2", joined: "Theirs v2"))
        // Never by search: "milk" inside this phone's text is not a block.
        #expect(SyncNotes.merge(local: "Remember the milk", incoming: "eggs", joined: "milk", sent: nil, incomingFirst: false)
            == .init(notes: "Remember the milk\n\neggs", joined: "eggs"))
        // One text holds the other: nothing appended, nothing remembered,
        // so this phone's text is never taken for a remote block.
        #expect(SyncNotes.merge(local: "Remember the milk", incoming: "milk", joined: nil, sent: nil, incomingFirst: false)
            == .init(notes: "Remember the milk", joined: nil))
        #expect(SyncNotes.merge(local: "Mine", incoming: "Mine and theirs", joined: nil, sent: nil, incomingFirst: true)
            == .init(notes: "Mine and theirs", joined: nil))
        // A block edited here is not removed: the next version is appended.
        #expect(SyncNotes.merge(local: "Mine\n\nTheirs v1 typed here", incoming: "Theirs v2", joined: "Theirs v1", sent: nil, incomingFirst: false)
            == .init(notes: "Mine\n\nTheirs v1 typed here\n\nTheirs v2", joined: "Theirs v2"))
        // The echo of this phone's own push (cleaned as sent) adds nothing.
        #expect(SyncNotes.merge(local: "Mine only", incoming: "Theirs\n\nMine", joined: "Theirs", sent: "Theirs\n\nMine", incomingFirst: false)
            == .init(notes: "Mine only", joined: "Theirs"))
        #expect(SyncNotes.merge(local: "Mine\u{200B} only", incoming: "Mine only", joined: nil, sent: "Mine only", incomingFirst: true)
            == .init(notes: "Mine\u{200B} only", joined: nil))
        // The other phone emptied its notes: its old block goes, this
        // phone's own text stays.
        #expect(SyncNotes.merge(local: "Mine\n\nTheirs v1", incoming: "", joined: "Theirs v1", sent: nil, incomingFirst: false)
            == .init(notes: "Mine", joined: nil))
    }

    /// A held row (excerpt over its cap) never synced: an older remote edit
    /// merged, the person types offline inside the merged block, a sign-out
    /// and a sign-in to the same account, another older remote edit. The
    /// edited block is not removed (nothing typed is lost); the new remote
    /// text is appended once; idle cycles add nothing.
    @Test func aBlockEditedOfflineIsKeptAndTheNextEditAppended() async throws {
        let link = "https://news.example.com/t242-edited-block"
        let (phone, saved) = try phoneWithMine(link, excerpt: longExcerpt)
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
        let (phone, _) = try phoneWithMine(link, excerpt: nil)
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
        let (phone, _) = try phoneWithMine(link, excerpt: nil)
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

    /// The echo of this phone's push (answer lost) comes back LATER than a
    /// trim made here (another phone, its clock ahead, touched the row
    /// without changing its notes): the trim is kept whole and goes up, the
    /// other phone's change to another field is taken.
    @Test func anEchoLaterThanATrimKeepsTheTrim() async throws {
        let link = "https://news.example.com/t242-echo-later"
        let (phone, saved) = try phoneWithMine(link, excerpt: nil)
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
        #expect(item.notes == "Mine only")
        #expect(item.title == "A better headline")
        #expect(serverNotes() == "Mine only")
    }

    /// The same lost answer, then a REAL remote edit (not the echo) before
    /// the trim goes up: the trim is not lost, the remote text is added.
    @Test func aTrimAfterALostAnswerMeetsARealRemoteEdit() async throws {
        let link = "https://news.example.com/t242-trim-then-remote"
        let (phone, saved) = try phoneWithMine(link, excerpt: nil)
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
        let (phone, saved) = try phoneWithMine(link, excerpt: nil)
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
