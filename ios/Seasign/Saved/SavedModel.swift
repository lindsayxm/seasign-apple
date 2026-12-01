import Foundation
import Observation
import SwiftData

/// The saved articles and their notes (user store).
///
/// Saving copies the article into a `SavedItem`, so it stays after the feed
/// item is pruned or its site is removed. A link is saved once: saving it
/// again changes nothing, notes included.
///
/// Notes are the user's own writing and are handled with care:
/// - what is typed is kept here as a draft (`drafts`), never only in a view,
///   so a row scrolled away or a screen closed does not drop it;
/// - a draft is written a moment after typing stops (`noteDelay`), and at
///   once by `flushNotes()`, which the views call when a field loses focus,
///   when Saved closes and when the app leaves the foreground;
/// - a write that fails keeps the draft (on screen and in memory), sets
///   `problem` so the user is told, and is tried again on the next flush.
@MainActor
@Observable
final class SavedModel {
    enum Problem: Error, Equatable {
        /// An article could not be written to the phone.
        case notSaved
        /// A saved article could not be removed.
        case notRemoved
        /// Notes could not be written; the draft is still held.
        case notesNotSaved

        var message: String {
            switch self {
            case .notSaved:
                "That article couldn't be saved on this phone. Try again."
            case .notRemoved:
                "That article couldn't be removed. Try again."
            case .notesNotSaved:
                "Your latest notes couldn't be saved on this phone. They're kept while Seasign is open. Try again."
            }
        }
    }

    /// The longest notes kept for one article, in characters.
    nonisolated static let notesLimit = 2_000

    /// Every saved article, most recently saved first.
    private(set) var entries: [SavedEntry] = []
    /// The links of every saved article, for History's saved marks.
    private(set) var savedLinks: Set<String> = []
    /// Notes typed but not yet written, by `SavedItem.id`.
    private(set) var drafts: [UUID: String] = [:]
    /// The last thing that went wrong, shown on the screen until it is dismissed or fixed.
    var problem: Problem?

    @ObservationIgnored private let context: ModelContext
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let noteDelay: Duration
    @ObservationIgnored private let commit: (ModelContext) throws -> Void
    @ObservationIgnored private var pendingWrites: [UUID: Task<Void, Never>] = [:]

    /// `commit` writes the context; tests replace it to make a write fail.
    init(
        context: ModelContext,
        now: @escaping () -> Date = { Date() },
        noteDelay: Duration = .milliseconds(800),
        commit: @escaping (ModelContext) throws -> Void = { try $0.save() }
    ) {
        self.context = context
        self.now = now
        self.noteDelay = noteDelay
        self.commit = commit
        reload()
    }

    // MARK: Reading

    func isSaved(_ link: String) -> Bool {
        savedLinks.contains(link)
    }

    func entry(link: String) -> SavedEntry? {
        entries.first { $0.item.link == link }
    }

    /// The categories of the saved articles, each once; AI-found articles'
    /// interests are listed apart from the user's own categories.
    var categories: [CategoryChoice] {
        CategoryChoice.distinct(entries.map(\.item.categoryChoice))
    }

    /// The saved articles that match the search and category, most recently saved first.
    func visible(_ query: ArticleQuery) -> [SavedEntry] {
        entries.filter { query.matches($0.item) }
    }

    /// The notes to show for an article: the draft being typed, else what is stored.
    func notes(for id: UUID) -> String {
        drafts[id] ?? entries.first { $0.id == id }?.notes ?? ""
    }

    /// True when the article has notes, counting a draft not yet written.
    func hasNotes(_ id: UUID) -> Bool {
        !notes(for: id).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func hasNotes(link: String) -> Bool {
        entry(link: link).map { hasNotes($0.id) } ?? false
    }

    // MARK: Saving and removing

    /// Saves a copy of the article. Saving a link that is already saved
    /// changes nothing and returns true. Returns false, with nothing stored,
    /// when the link is not one the app would open or the write failed.
    @discardableResult
    func save(_ item: ReadingItem) -> Bool {
        if row(link: item.link) != nil { return true }
        guard ArticleLink.url(item.link) != nil else { return false }
        // Cleaned when fetched; cleaned again, since this copy outlives the cache.
        var copy = item
        copy.title = SiteText.clean(item.title, limit: SiteText.titleLimit)
        copy.source = SiteText.clean(item.source, limit: SiteText.sourceLimit)
        copy.excerpt = item.excerpt.map { SiteText.clean($0, limit: SiteText.excerptLimit) }
        if copy.excerpt?.isEmpty == true { copy.excerpt = nil }
        if item.isAI {
            // An AI-found article's category is the interest it matched,
            // which may be longer than a category the user names.
            copy.category = SiteText.clean(item.category, limit: InterestList.maxLength)
            copy.interest = item.interest.map { SiteText.clean($0, limit: InterestList.maxLength) }
        } else {
            copy.category = CategoryName.clean(item.category)
        }
        guard !copy.title.isEmpty else { return false }

        let saved = SavedItem(copy, savedAt: now())
        // Saved again: a deletion still waiting for sync is dropped (task 237).
        SyncLedger.forgetDeletion(.savedItems, id: saved.id, in: context)
        context.insert(saved)
        guard write() else {
            problem = .notSaved
            return false
        }
        if problem == .notSaved { problem = nil }
        return true
    }

    /// Removes a saved article and its notes, a draft included. Returns
    /// false, with the article still saved, if that could not be written.
    @discardableResult
    func remove(_ id: UUID) -> Bool {
        guard let row = row(id: id) else {
            forgetDraft(id)
            return true
        }
        // The deletion is kept for sync (`SyncLedger`, task 237).
        SyncLedger.recordDeletion(.savedItems, id: row.id, at: now(), in: context)
        context.delete(row)
        guard write() else {
            problem = .notRemoved
            return false
        }
        forgetDraft(id)
        if problem == .notRemoved { problem = nil }
        return true
    }

    /// Removes the saved copy of `link`, if there is one.
    @discardableResult
    func unsave(link: String) -> Bool {
        guard let id = entry(link: link)?.id ?? row(link: link)?.id else { return true }
        return remove(id)
    }

    // MARK: Notes

    /// Takes what is typed in an article's notes, kept as typed (spaces and
    /// line breaks included), written a moment after typing stops. Returns
    /// the text as kept, which is what the field should show.
    ///
    /// Notes hold at most `notesLimit` characters and at most the server's
    /// cap in UTF-16 units (`SyncCaps.savedNotes`): sync never cuts notes,
    /// so the editor keeps new text within what syncs (`fittedNotes`). It
    /// never shortens text the person did not delete (task 237 rework
    /// round 3): a note already longer (typed under an older editor, or
    /// made long by a merge) keeps its tail while it is edited; deleting is
    /// always taken, typing is refused until it fits.
    @discardableResult
    func editNotes(_ text: String, for id: UUID) -> String {
        guard entries.contains(where: { $0.id == id }) else { return Self.fittedNotes(text, previous: "") }
        let kept = Self.fittedNotes(text, previous: notes(for: id))
        drafts[id] = kept
        pendingWrites[id]?.cancel()
        let delay = noteDelay
        pendingWrites[id] = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.flushNotes(for: id)
        }
        return kept
    }

    /// What the editor keeps of `typed`, the field's new text, when it
    /// showed `previous`: `typed` itself when it fits both caps, grows
    /// neither measure, or only deletes; otherwise, for text added in one
    /// place, `previous` with only as much of it as fits (none, when the
    /// note is already full), and for anything else `previous` unchanged.
    /// So the result is always `typed` or holds all of `previous`. Compared
    /// by Unicode scalars, so a mark typed onto a letter never counts as
    /// replacing the letter. Added text goes in only between the old text's
    /// characters, is trimmed only between its own whole characters, and
    /// only where nothing of it joins the old text's characters.
    nonisolated static func fittedNotes(_ typed: String, previous: String) -> String {
        func fits(_ text: String) -> Bool { text.utf16.count <= SyncCaps.savedNotes && text.count <= notesLimit }
        if fits(typed) { return typed }
        if typed.count <= previous.count, typed.utf16.count <= previous.utf16.count { return typed }
        let old = Array(previous.unicodeScalars)
        let new = Array(typed.unicodeScalars)
        // The longest common start and the longest common end, each on its
        // own (they may overlap).
        var head = 0
        while head < old.count, head < new.count, old[head] == new[head] { head += 1 }
        var tail = 0
        while tail < old.count, tail < new.count, old[old.count - 1 - tail] == new[new.count - 1 - tail] { tail += 1 }
        // One run of scalars deleted is always taken (task 240), even when
        // it raises the character count (a joiner or virama deleted splits
        // a character in two): nothing is added.
        if new.count < old.count, head + tail >= new.count { return typed }
        // Only a pure insertion is trimmed. Text that grew and also differs
        // elsewhere (two changes at once: a refused character still on
        // screen, an undo) would make everything between them look
        // replaced, so the note stays as it was.
        guard new.count > old.count, head + tail >= old.count else { return previous }
        // Where the added text went in: any scalar offset from
        // `old.count - tail` to `head` reads the same. The latest one that
        // is a boundary between the old text's characters (task 240): the
        // scalar comparison alone can put it inside an old character ("क"
        // typed before an old "क्ष" matches the conjunct's first scalar).
        var split = 0
        var offset = 0
        for character in previous {
            offset += character.unicodeScalars.count
            if offset > head { break }
            split = offset
        }
        guard split >= old.count - tail else { return previous }
        func text(_ scalars: some Sequence<Unicode.Scalar>) -> String {
            var view = String.UnicodeScalarView()
            view.append(contentsOf: scalars)
            return String(view)
        }
        let before = text(old[..<split])
        let after = text(old[split...])
        // Cut only between whole characters of the added text (task 237
        // rework round 4): half a flag, a dangling joiner or virama would
        // join the old text after it.
        let added = Array(text(new[split..<(split + new.count - old.count)]))
        func joined(_ count: Int) -> String { before + String(added.prefix(count)) + after }
        // The most of the added text that fits (more never fits better).
        var low = 0
        var high = added.count
        while low < high {
            let middle = (low + high + 1) / 2
            if fits(joined(middle)) { low = middle } else { high = middle - 1 }
        }
        guard low > 0 else { return previous }
        // And whose characters stay apart from the old text's where they
        // meet (a lone regional indicator would re-pair the old flags
        // after it). Characters only join across a seam, and whether they
        // do depends only on the two characters beside it (task 240: the
        // whole text was compared for every cut, 0.3 s for a long paste).
        // The seam before the added text is the same for every cut.
        if let last = before.last, !Self.staysApart(last, added[0]) { return previous }
        var count = low
        if let first = after.first {
            while count > 0, !Self.staysApart(added[count - 1], first) { count -= 1 }
        }
        // One whole comparison confirms what the seams said; should it
        // ever disagree, shorter cuts are compared whole as before.
        func characters(_ string: String) -> [[Unicode.Scalar]] { string.map { Array($0.unicodeScalars) } }
        let beforeCharacters = characters(before)
        let afterCharacters = characters(after)
        let addedCharacters = added.map { Array($0.unicodeScalars) }
        for count in stride(from: count, to: 0, by: -1) {
            let result = joined(count)
            let apart: [[Unicode.Scalar]] = beforeCharacters + addedCharacters[..<count] + afterCharacters
            if characters(result) == apart { return result }
        }
        return previous
    }

    /// Whether two characters written side by side stay those two
    /// characters, neither joining the other nor trading scalars with it.
    /// Enough to judge a seam: grapheme breaks look only back from a
    /// break, and a character starts at one.
    private nonisolated static func staysApart(_ left: Character, _ right: Character) -> Bool {
        let both = Array(String(left) + String(right))
        return both.count == 2 && both[0].unicodeScalars.count == left.unicodeScalars.count
    }

    /// The line under the notes field, nil when there is room enough. It
    /// counts by whichever cap binds (characters, or UTF-16 units for text
    /// such as conjuncts and emoji) and never shows a negative number. The
    /// wording was approved by the user on 2026-11-30. `region` is the
    /// phone's region; the line is English, so its number is written the
    /// English way ("2,000") whatever the region (task 240 tests this).
    nonisolated static func notesCounter(_ text: String, region: Locale = .autoupdatingCurrent) -> (text: String, warning: Bool)? {
        let characters = notesLimit - text.count
        let units = SyncCaps.savedNotes - text.utf16.count
        let left = max(0, min(characters, units))
        guard left <= 200 else { return nil }
        if left > 0 { return (left == 1 ? "1 character left" : "\(left) characters left", false) }
        return (characters <= units ? "Notes are full (\(groupedNotesLimit(region: region)) characters)" : "Notes are full", true)
    }

    /// `notesLimit` with a grouping comma ("2,000"), the same in every
    /// region, since the line around it is English: formatted in en_US,
    /// never in `region`.
    private nonisolated static func groupedNotesLimit(region _: Locale) -> String {
        notesLimit.formatted(.number.grouping(.automatic).locale(Locale(identifier: "en_US")))
    }

    /// Writes every draft now. Returns true when nothing is left unwritten.
    @discardableResult
    func flushNotes() -> Bool {
        var allWritten = true
        for id in Array(drafts.keys) where !flushNotes(for: id) {
            allWritten = false
        }
        return allWritten
    }

    /// Writes one article's draft now. Returns true when it is written (or
    /// there was nothing to write). On failure the draft is kept, `problem`
    /// says so, and the next flush tries again.
    @discardableResult
    func flushNotes(for id: UUID) -> Bool {
        pendingWrites[id]?.cancel()
        pendingWrites[id] = nil
        guard let draft = drafts[id] else { return true }
        guard let row = row(id: id) else {
            // Removed meanwhile; its notes went with it.
            drafts[id] = nil
            return true
        }
        if row.notes != draft {
            row.notes = draft
            row.updatedAt = now()
            guard write() else {
                problem = .notesNotSaved
                return false
            }
        }
        drafts[id] = nil
        if problem == .notesNotSaved, drafts.isEmpty { problem = nil }
        return true
    }

    /// Sync changed the saved articles in the store (task 237): read them
    /// again. Drafts stay; one for an article removed elsewhere goes with
    /// it at the next flush.
    func reloadFromStore() {
        reload()
    }

    // MARK: Store

    private func row(link: String) -> SavedItem? {
        var descriptor = FetchDescriptor<SavedItem>(predicate: #Predicate { $0.link == link })
        descriptor.fetchLimit = 1
        return (try? context.fetch(descriptor))?.first
    }

    private func row(id: UUID) -> SavedItem? {
        var descriptor = FetchDescriptor<SavedItem>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return (try? context.fetch(descriptor))?.first
    }

    private func forgetDraft(_ id: UUID) {
        pendingWrites[id]?.cancel()
        pendingWrites[id] = nil
        drafts[id] = nil
        if problem == .notesNotSaved, drafts.isEmpty { problem = nil }
    }

    /// Saves the context. On failure the change is rolled back so memory and
    /// the store agree; drafts are held apart from the context, so a rolled
    /// back notes write loses nothing typed.
    private func write() -> Bool {
        defer { reload() }
        do {
            try commit(context)
            return true
        } catch {
            context.rollback()
            return false
        }
    }

    private func reload() {
        let rows = (try? context.fetch(FetchDescriptor<SavedItem>())) ?? []
        let fresh = rows.map(\.entry).sorted {
            ($0.savedAt, $1.id.uuidString) > ($1.savedAt, $0.id.uuidString)
        }
        if fresh != entries { entries = fresh }
        let links = Set(fresh.map(\.item.link))
        if links != savedLinks { savedLinks = links }
    }
}

#if DEBUG
extension SavedModel.Problem {
    /// The problem a DEBUG launch argument names (`-debugSavedProblem
    /// notesNotSaved`), or nil.
    static func debugNamed(_ name: String?) -> Self? {
        switch name {
        case "notSaved": .notSaved
        case "notRemoved": .notRemoved
        case "notesNotSaved": .notesNotSaved
        default: nil
        }
    }
}

extension SavedModel {
    /// Debug-only (`-debugSaved YES`): three saved articles, one with notes
    /// and one whose feed item is not in the cache, written into `context`,
    /// which is an in-memory store (see `SeasignApp`). Nothing reaches the
    /// user's own store.
    /// With `includingAI` (`-debugAI YES`), a fourth, AI-found article.
    /// With `notesFull` (`-debugSavedNotesFull YES`), the first article's
    /// notes are at the limit, so "Notes are full" shows.
    static func sample(context: ModelContext, now: Date = Date(), includingAI: Bool = false, notesFull: Bool = false) throws -> SavedModel {
        var items: [(ReadingItem, String)] = [
            (
                ReadingItem(
                    link: "https://news.example.com/sample/0",
                    title: PlaceholderHeadlines.all[0],
                    source: "Example News",
                    published: now.addingTimeInterval(-2.5 * 3600),
                    dateSource: .published,
                    excerpt: "Physicists explain superposition and where it already turns up in everyday devices, in three minutes.",
                    category: "Sci"
                ),
                ""
            ),
            (
                ReadingItem(
                    link: "https://science.example.com/2026/11/x-70-fractal",
                    title: "Here’s what we know about the X-70 Fractal, NASA’s experimental new plane",
                    source: "Science",
                    published: now.addingTimeInterval(-5 * 86_400),
                    dateSource: .published,
                    excerpt: nil,
                    category: "Sci"
                ),
                "Ask Sam about the wing shape."
            ),
            (
                ReadingItem(
                    link: "https://quantum.example.org/percolation",
                    title: "Entanglement percolation enhanced by the power of choice",
                    source: "Quantum",
                    published: now.addingTimeInterval(-12 * 86_400),
                    dateSource: .firstSeen,
                    excerpt: "A network that picks which links to keep shares entanglement further.",
                    category: "Physics"
                ),
                ""
            ),
        ]
        if includingAI {
            items.insert((
                ReadingItem(
                    link: "https://coast.example.org/2026/tide-pool-visitors",
                    title: "Tide pools are filling with warm-water visitors this fall",
                    source: "Coast Notes",
                    published: now.addingTimeInterval(-1.5 * 3600),
                    dateSource: .published,
                    excerpt: "Volunteers counting sea stars found species usually seen far to the south.",
                    category: "tide pools",
                    origin: .ai,
                    interest: "tide pools",
                    provider: .anthropic
                ),
                ""
            ), at: 0)
        }
        if notesFull {
            let line = "Sample notes, written out to the limit. "
            items[0].1 = String(String(repeating: line, count: notesLimit / line.count + 1).prefix(notesLimit))
        }
        for (index, (item, notes)) in items.enumerated() {
            context.insert(SavedItem(item, notes: notes, savedAt: now.addingTimeInterval(-Double(index) * 3600)))
        }
        try context.save()
        return SavedModel(context: context, now: { now })
    }
}
#endif
