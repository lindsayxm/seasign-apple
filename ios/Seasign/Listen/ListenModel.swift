import Foundation
import Observation
import SwiftData

/// The Listen links and their rows (task 250): shows the cached rows at
/// once, then refreshes them from `POST /v1/listen/feed`; adds a pasted link
/// through `POST /v1/listen/resolve`. Modelled on `FeedModel`.
///
/// Nothing here touches AI search or the subscription: adding is gated in
/// Settings by the read-only rule (`SettingsAction.addListenLink`), and the
/// routes are open ones that need no account.
@MainActor
@Observable
final class ListenModel {
    /// Why a pasted link was not added. Messages are fixed text.
    enum AddProblem: Error, Equatable {
        case missingLink
        /// Longer than any address the API takes.
        case tooLong
        case alreadyAdded
        case limitReached
        /// The API could not read the link.
        case link(ListenLinkProblem)
        /// The API could not be asked, or answered something unreadable.
        case unavailable
        /// The API's per-network limit refused the check.
        case rateLimited
        /// The link was fine but could not be written to the phone.
        case notSaved

        var message: String {
            switch self {
            case .missingLink, .tooLong: ListenWords.invalidURL
            case .alreadyAdded: ListenWords.alreadyAdded
            case .limitReached: ListenWords.limitReached
            case .link(let problem): problem.message
            case .unavailable: ListenWords.unavailable
            case .rateLimited: ServerRateLimit.message
            case .notSaved: ListenWords.notSaved
            }
        }
    }

    /// The most links Listen holds (the API's feed and sync cap).
    nonisolated static let maxLinks = 20
    /// The longest link sent to resolve (the API's canonical cap).
    nonisolated static let maxLinkLength = 2048

    /// The links in use, oldest first: the first `maxLinks` of `allLinks`.
    /// Listen shows and reads only these.
    private(set) var links: [ListenEntry] = []
    /// Every stored link, oldest first, for Settings (task 252): sync can
    /// leave more than `maxLinks` (this phone's own beside an account's
    /// twenty, as for sites); those past the first are not read.
    private(set) var allLinks: [ListenEntry] = []
    /// The rows and statuses from the last answers.
    private(set) var state = ListenState()
    /// True while a refresh is in flight.
    private(set) var isRefreshing = false
    /// The API's rate limit on the feed route asked to wait until then.
    @ObservationIgnored private(set) var retryNotBefore: Date?
    /// Called after a link is removed (the player stops its episode).
    @ObservationIgnored var onRemoved: ((UUID) -> Void)?

    @ObservationIgnored private let api: SeasignAPI
    @ObservationIgnored private let store: ListenStore
    /// The store's container, kept alive as long as this model (task 252
    /// item 6): a refresh in flight (one sync's `onApplied` starts, say)
    /// reads and writes the store after its await; had the container gone
    /// meanwhile (a test's in-memory one, at the test's end), SwiftData
    /// destroys the models still held and the next read of one traps.
    @ObservationIgnored private let container: ModelContainer
    @ObservationIgnored private let now: @Sendable () -> Date
    /// Set for the DEBUG sample: nothing is fetched.
    @ObservationIgnored var isFrozen = false

    init(
        api: SeasignAPI = SeasignAPI(),
        context: ModelContext,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.api = api
        self.store = ListenStore(context: context)
        self.container = context.container
        self.now = now
        loadLinks()
        state = store.state()?.keeping(links: Set(allLinks.map(\.id))) ?? ListenState()
    }

    var canAdd: Bool {
        allLinks.count < Self.maxLinks
    }

    /// Under a link Settings lists past the first `maxLinks` (task 252, in
    /// the words of `FeedModel.notInUseNote`; wording approved by the user
    /// on 2026-11-30).
    nonisolated static let notInUseNote = "Not in use: Listen reads the first 20 links. Remove a link to use this one."

    /// False for a link past the first `maxLinks`: listed in Settings so it
    /// can be removed, not read or shown on Listen.
    func isInUse(_ id: UUID) -> Bool {
        links.contains { $0.id == id }
    }

    func row(for id: UUID) -> ListenRow? {
        state.rows[id]
    }

    func status(for id: UUID) -> ListenState.Status? {
        state.statuses[id]
    }

    /// What a tap on this link's row does now.
    func tap(_ entry: ListenEntry) -> ListenTap {
        ListenTapRule.tap(entry, row: state.rows[entry.id])
    }

    // MARK: Refreshing

    /// Asks for every link's row, unless the last full refresh is younger
    /// than `ListenRefreshRule.interval` and every link has been read. A
    /// failing link keeps its last row; a failure of the whole request keeps
    /// every row and says so on the screen. After the API's 429 nothing is
    /// sent before its delay, forced or not.
    func refresh(force: Bool = false) async {
        guard !isFrozen, !isRefreshing, !links.isEmpty else { return }
        let current = now()
        guard ListenRefreshRule.isDue(state: state, links: links.map(\.id), now: current, force: force) else { return }
        if let retryNotBefore, current < retryNotBefore { return }
        isRefreshing = true
        defer { isRefreshing = false }
        let sent = Array(links.prefix(Self.maxLinks))
        let answer: [ListenAnswer.FeedRow?]
        do {
            answer = try await api.listenFeed(links: sent.map(\.request))
        } catch {
            if case .rateLimited(let seconds)? = error as? SeasignAPI.ListenFailure {
                retryNotBefore = now().addingTimeInterval(TimeInterval(seconds))
            }
            var next = state
            next.lastRefreshFailed = true
            setState(next)
            return
        }
        retryNotBefore = nil
        apply(answer, sent: sent.map(\.id), at: now())
    }

    private func apply(_ answer: [ListenAnswer.FeedRow?], sent ids: [UUID], at time: Date) {
        // A link removed while the request was in flight gets nothing.
        let current = Set(allLinks.map(\.id))
        var next = state
        for (index, id) in ids.enumerated() where current.contains(id) {
            switch answer.indices.contains(index) ? answer[index] : nil {
            case .row(let row)?:
                next.rows[id] = ListenRow(answer: row)
                next.statuses[id] = .init(problem: nil, checkedAt: time)
            case .failed(let problem)?:
                next.statuses[id] = .init(problem: problem, checkedAt: time)
            case nil:
                next.statuses[id] = .init(problem: .fetchFailed, checkedAt: time)
            }
        }
        next.refreshedAt = time
        next.lastRefreshFailed = false
        setState(next.keeping(links: current))
    }

    // MARK: Adding and removing

    /// Checks a pasted link with `POST /v1/listen/resolve` and adds it with
    /// the row resolve answered (no second request). Throws an
    /// `AddProblem`, storing nothing.
    func add(link typed: String) async throws {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw AddProblem.missingLink }
        guard text.utf16.count <= Self.maxLinkLength else { throw AddProblem.tooLong }
        guard canAdd else { throw AddProblem.limitReached }

        let result: ListenAnswer.Resolve
        do {
            result = try await api.resolveListen(url: text)
        } catch SeasignAPI.ListenFailure.rateLimited {
            throw AddProblem.rateLimited
        } catch {
            throw AddProblem.unavailable
        }
        let resolved: ListenAnswer.Resolved
        switch result {
        case .failed(let problem):
            throw AddProblem.link(problem)
        case .resolved(let value):
            resolved = value
        }
        guard resolved.canonical.utf16.count <= Self.maxLinkLength,
              resolved.kind != .podcast || ArticleLink.url(resolved.canonical) != nil
        else { throw AddProblem.link(.invalidURL) }
        // The list may have changed while the request was in flight.
        guard canAdd else { throw AddProblem.limitReached }
        guard !holds(kind: resolved.kind, canonical: resolved.canonical) else { throw AddProblem.alreadyAdded }

        let created = now()
        let link = ListenLink(
            kind: resolved.kind,
            canonical: resolved.canonical,
            opensIn: resolved.opensIn,
            name: Self.storedName(resolved.row.name, kind: resolved.kind, canonical: resolved.canonical),
            createdAt: created
        )
        guard store.insert(link) else { throw AddProblem.notSaved }
        loadLinks()
        var next = state
        next.rows[link.id] = ListenRow(answer: resolved.row)
        next.statuses[link.id] = .init(problem: nil, checkedAt: created)
        setState(next)
    }

    /// Removes a link and its row at once. Sync pushes the removal (a
    /// tombstone in the same save).
    func remove(id: UUID) {
        guard store.delete(id: id, now: now()) else { return }
        loadLinks()
        setState(state.keeping(links: Set(allLinks.map(\.id))))
        onRemoved?(id)
    }

    /// Sync changed the links in the store (task 252): read them again at
    /// once, in the same main-actor turn as the save (no removed link is
    /// held a moment longer), drop the rows of links no longer there, and
    /// stop the episode of a link sync removed (`onRemoved`). The caller
    /// then refreshes, so new links are read.
    func reloadFromStore() {
        guard !isFrozen else { return }
        let before = Set(allLinks.map(\.id))
        loadLinks()
        let after = Set(allLinks.map(\.id))
        setState(state.keeping(links: after))
        for id in before.subtracting(after) { onRemoved?(id) }
    }

    /// Whether a link with this canonical form is already held (by its
    /// UUIDv5, and a feed address ignoring letter case).
    private func holds(kind: ListenKind, canonical: String) -> Bool {
        let id = ListenLink.id(canonical: canonical)
        return allLinks.contains { entry in
            entry.id == id
                || (kind == .podcast && entry.kind == .podcast
                    && entry.canonical.caseInsensitiveCompare(canonical) == .orderedSame)
        }
    }

    /// The name kept for a link: resolve's answer as it is when it is plain
    /// text sync can carry unchanged (the API already cleaned it), else
    /// cleaned here; empty, the feed's host or the ID.
    static func storedName(_ answered: String, kind: ListenKind, canonical: String) -> String {
        let cleaned = SiteText.clean(answered, limit: ListenRow.nameLimit)
        var name = cleaned == answered && SyncText.isClean(answered) ? answered : SyncText.clean(cleaned)
        if name.isEmpty {
            name = kind == .podcast ? (LinkMask.host(of: canonical) ?? canonical) : canonical
        }
        return name
    }

    private func loadLinks() {
        allLinks = store.allLinks().map(ListenEntry.init)
        links = Array(allLinks.prefix(Self.maxLinks))
    }

    private func setState(_ value: ListenState) {
        state = value
        store.setState(value, now: now())
    }
}
