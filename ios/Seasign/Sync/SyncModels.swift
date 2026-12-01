import Foundation
import SwiftData

/// What this phone knows about one synced row or setting and the server
/// (task 237). User store. One per (`table`, `rowID`); `table` is a
/// `SyncTable` raw value, or `SyncMark.settingsTable` for a setting, whose
/// `rowID` is the setting's key.
///
/// Kept at sign-out and at a 401 for the account in `SyncOwner`, so a
/// sign-in to that same account continues with them; wiped (every row
/// deleted) at a sign-in to another account or to one not known, at an
/// account deletion and at a Sign in with Apple revoke, so that sign-in
/// uploads everything again and a full pull can never drop a row because
/// of another account's marks (task 237 rework round 3).
@Model
final class SyncMark {
    var table: String
    /// The row's ID in lower case, or a setting's key.
    var rowID: String
    /// The `updatedAt` (ms) the server is known to hold for this row: set
    /// when a push of it was applied (the time sent) and when it was pulled.
    /// Nil: the server has never been known to hold it ("not synced"). A row
    /// whose own time differs from this has changed since ("dirty").
    var serverUpdatedAt: Int?
    /// A push of this row at this `updatedAt` (ms) is held back (`holdRaw`
    /// says why) until the row changes again.
    var holdAt: Int?
    /// A `SyncHold` raw value.
    var holdRaw: String?
    /// A saved article never synced (task 242): the server's notes this
    /// phone last joined to its own, as one block after or before them
    /// (`SyncNotes.merge`), so the next remote version replaces that block
    /// instead of being appended beside it. Nil: none known.
    var notesJoined: String?
    /// A saved article never synced (task 242): the notes (cleaned, as
    /// pushed) this phone last sent, saved before the push goes, so the
    /// echo of that push after a lost answer is known as this phone's own
    /// and never merged back. Nil: none sent.
    var notesSent: String?
    /// Where `notesJoined` was joined (task 242 review, ruling 4): true at
    /// the start of this phone's notes, false at the end. Nil: it stood
    /// alone (this phone had no notes of its own), or not known; then it is
    /// replaced only while it is still the whole note.
    var notesJoinedFirst: Bool?
    /// The `updatedAt` (ms) sent with `notesSent` (task 242 review, ruling
    /// 1). Server notes equal to `notesSent` are this phone's echo only
    /// when the server's row is not later than this: the server holds a
    /// time back to its clock, never forward. Nil: no echo is known.
    var notesSentAt: Int?
    /// A saved article whose own notes are held as too long (task 242
    /// review, ruling 2): the server's notes it met and did not merge (the
    /// held note stays exactly as it is), the latest only. Merged into the
    /// note once it can be sent again, before it is pushed, so a remote
    /// version is never pushed over unseen. Nil: none.
    var notesUnmerged: String?

    static let settingsTable = "settings"

    init(table: String, rowID: String) {
        self.table = table
        self.rowID = rowID
    }

    var hold: SyncHold? {
        holdRaw.flatMap(SyncHold.init(rawValue:))
    }

    /// The server is known to hold this row at `ms`: the row has synced, so
    /// what the notes merge remembered for it goes (task 242).
    func known(at ms: Int) {
        serverUpdatedAt = ms
        forgetNotes()
    }

    /// What the notes merge remembered (task 242), all of it.
    func forgetNotes() {
        if notesJoined != nil { notesJoined = nil }
        if notesJoinedFirst != nil { notesJoinedFirst = nil }
        if notesSent != nil { notesSent = nil }
        if notesSentAt != nil { notesSentAt = nil }
        if notesUnmerged != nil { notesUnmerged = nil }
    }

    /// The notes memory as it is now, to put back after `known(at:)` where
    /// the row stays never synced.
    var notesMemory: NotesMemory {
        NotesMemory(joined: notesJoined, joinedFirst: notesJoinedFirst, sent: notesSent, sentAt: notesSentAt, unmerged: notesUnmerged)
    }

    func restore(_ memory: NotesMemory) {
        if notesJoined != memory.joined { notesJoined = memory.joined }
        if notesJoinedFirst != memory.joinedFirst { notesJoinedFirst = memory.joinedFirst }
        if notesSent != memory.sent { notesSent = memory.sent }
        if notesSentAt != memory.sentAt { notesSentAt = memory.sentAt }
        if notesUnmerged != memory.unmerged { notesUnmerged = memory.unmerged }
    }

    /// The server's notes in `notes` this phone sent, or nil: `notesSent`
    /// when the server's row (at `serverTime`) is not later than the time
    /// it was sent (ruling 1). Text equal to it at a later time is another
    /// phone's, merged like any other.
    func echo(at serverTime: Int) -> String? {
        guard let notesSent, let notesSentAt, serverTime <= notesSentAt else { return nil }
        return notesSent
    }
}

/// What a `SyncMark` remembers for the notes merge (task 242).
struct NotesMemory: Equatable {
    var joined: String?
    var joinedFirst: Bool?
    var sent: String?
    var sentAt: Int?
    var unmerged: String?
}

/// Why a row's push is held back (`SyncMark.holdRaw`).
enum SyncHold: String, Sendable {
    /// The server answered `limit_reached`: tried again only when room may
    /// have been made (a deletion in that collection).
    case limitReached = "limit"
    /// The server refused the push it was in (400).
    case refused
    /// It cannot be sent as it is (an address the server would refuse, a
    /// title that is empty once cleaned).
    case invalid
    /// The server holds a change as new or newer (`stale`); the pull brings it.
    case stale
    /// Some of its text, cleaned, is longer than the server takes (task 237
    /// rework): never cut on the phone, held until the person shortens it,
    /// and counted in the note Settings shows (`SyncEngine.heldTooLong`).
    case tooLong
}

/// A row deleted on this phone whose deletion the server has not taken yet
/// (task 237). User store. Deleted once a push of it is answered. Kept, like
/// the marks, for the account in `SyncOwner` across a sign-out or a 401, so
/// a deletion made while signed out reaches that account at its next
/// sign-in; dropped, unsent, at a sign-in to another (or an unknown)
/// account after an earlier session, at an account deletion and at a
/// revoke, so a deletion made here never reaches another account.
@Model
final class SyncTombstone {
    /// A `SyncTable` raw value.
    var table: String
    /// The row's ID in lower case.
    var rowID: String
    /// When it was deleted, Unix ms.
    var deletedAt: Int
    /// True when the server refused the push that carried this deletion
    /// alone (400): never sent again, but kept, so a pull never brings the
    /// row back (task 237 rework). Nil: not refused.
    var refused: Bool?

    init(table: String, rowID: String, deletedAt: Int) {
        self.table = table
        self.rowID = rowID
        self.deletedAt = deletedAt
    }
}

/// The account the sync state in this store (the marks, the pending
/// deletions, and the cursors kept beside them) belongs to: its user ID as
/// the server's sign-in answer gave it (task 237 rework round 3). At most
/// one row; none when that is not known (no sign-in yet, a session from
/// before this was kept, an answer that named no user), and then the next
/// sign-in wipes the state as for another account. User store, saved in
/// the same save as the wipe it goes with.
@Model
final class SyncOwner {
    var account: String
    var since: Date

    init(account: String, since: Date) {
        self.account = account
        self.since = since
    }
}

/// The bookkeeping writers call (task 237): a deletion leaves a tombstone, a
/// row added again forgets its tombstone. Nothing here saves; the caller's
/// save writes it with the change itself.
@MainActor
enum SyncLedger {
    /// The most tombstones kept per collection, newest first: the server
    /// keeps no more than its own limit either.
    static func tombstoneLimit(_ table: SyncTable) -> Int { table.serverCap }

    /// Notes that `id` in `table` was deleted at `date`, when another phone
    /// or the server may hold it: a row sync has a mark for (the engine
    /// saves one before a row's first push is sent, so a row deleted while
    /// that push is out, or after a push whose answer was lost, is covered),
    /// or one whose ID any phone makes the same (a site, a saved article, a
    /// Listen link, a starter list item). A row with a random ID that sync never touched
    /// needs no tombstone: nothing else can hold it.
    static func recordDeletion(_ table: SyncTable, id: UUID, at date: Date, in context: ModelContext) {
        let rowID = SyncIDs.wire(id)
        let mark = self.mark(table.rawValue, rowID, in: context)
        let mayExistElsewhere = mark != nil || sharedID(table, id)
        if let mark { context.delete(mark) }
        guard mayExistElsewhere else { return }
        for old in tombstones(table, rowID, in: context) { context.delete(old) }
        context.insert(SyncTombstone(table: table.rawValue, rowID: rowID, deletedAt: SyncTime.clamped(SyncTime.ms(date))))
        trimTombstones(table, in: context)
    }

    /// A row is there again (followed or saved again, or pulled): its
    /// pending deletion is dropped, so one ID is never sent twice.
    static func forgetDeletion(_ table: SyncTable, id: UUID, in context: ModelContext) {
        for old in tombstones(table, SyncIDs.wire(id), in: context) { context.delete(old) }
    }

    /// IDs every phone gives the same thing.
    static func sharedID(_ table: SyncTable, _ id: UUID) -> Bool {
        switch table {
        // A Listen link's ID is the UUIDv5 of its canonical form (task 252).
        case .sites, .savedItems, .listenLinks: true
        case .listItems: id == SyncIDs.goOutside || id == SyncIDs.concertTickets
        case .calendarLinks: false
        }
    }

    static func mark(_ table: String, _ rowID: String, in context: ModelContext) -> SyncMark? {
        var descriptor = FetchDescriptor<SyncMark>(predicate: #Predicate { $0.table == table && $0.rowID == rowID })
        descriptor.fetchLimit = 1
        return (try? context.fetch(descriptor))?.first
    }

    static func tombstones(_ table: SyncTable, _ rowID: String, in context: ModelContext) -> [SyncTombstone] {
        let name = table.rawValue
        return (try? context.fetch(FetchDescriptor<SyncTombstone>(predicate: #Predicate { $0.table == name && $0.rowID == rowID }))) ?? []
    }

    private static func trimTombstones(_ table: SyncTable, in context: ModelContext) {
        let name = table.rawValue
        let all = (try? context.fetch(FetchDescriptor<SyncTombstone>(predicate: #Predicate { $0.table == name }))) ?? []
        let limit = tombstoneLimit(table)
        guard all.count > limit else { return }
        for old in all.sorted(by: { $0.deletedAt > $1.deletedAt }).dropFirst(limit) { context.delete(old) }
    }
}
