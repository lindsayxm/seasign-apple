import Foundation
import Observation
import SwiftData

/// Whether sync may run now (task 237; plan
/// `plans/2026-11-24-account-and-subscription.md` phase C: sync pauses on
/// lapse and resumes on renewal). The same three states, and the same rule,
/// as Google push (`GooglePushPermit`, task 238), on the REAL subscription
/// (never the gate's debug state) and the account's session.
enum SyncPermit: Equatable, Sendable {
    /// Subscribed (either tier) and signed in.
    case allowed
    /// Not known yet, and nothing known says pause: nothing is sent.
    case held
    /// Free or lapsed, or no session: nothing is sent.
    case paused

    static func from(state: SubscriptionState, session: SessionStatus) -> SyncPermit {
        switch GooglePushPermit.from(state: state, session: session) {
        case .allowed: .allowed
        case .held: .held
        case .paused: .paused
        }
    }
}

/// A session starting (a sign-in) or ending (sign-out, a 401, Sign in with
/// Apple revoked, account deletion).
enum SyncSessionChange: Equatable, Sendable {
    /// A sign-in to the account with this user ID, as the server's sign-in
    /// answer gave it (nil when the answer named none).
    case signedIn(account: String?)
    /// Sign-out, or a 401 (the session expired).
    case signedOut
    /// Sign in with Apple revoked, or the account deleted.
    case accountGone
}

/// What a sync cycle changed in the store, for the models that keep rows in
/// memory (the app reloads them: `SeasignApp.wireSync`).
struct SyncChanges: Equatable, Sendable {
    var tables: Set<SyncTable> = []
    var zip = false
    /// The AI mode or the interests (task 247): `AISearchModel` reads them
    /// again, and does nothing else (`reloadFromStore`).
    var ai = false

    var isEmpty: Bool { tables.isEmpty && !zip && !ai }
}

/// Syncs the phone's settings, calendar links, followed sites, saved
/// articles, Do/Get items and Listen links (task 252) with the server (task 237; the server's contract
/// is the task 222 and 233 entries in `memory/architecture.md`).
///
/// WHEN IT RUNS. Only while `permit` is `.allowed` and the app is in the
/// foreground (`setAppActive(true)`, which only Today's active scene says:
/// never from a background launch). A cycle starts when:
/// - the app becomes active, unless the last cycle ended under
///   `foregroundGap` ago and nothing local is waiting;
/// - something synced changes on this phone, `pushDelay` after the last save;
/// - sync becomes allowed (a sign-in, a subscription read that lands), or a
///   purchase is linked to the account after a 403;
/// - a cycle stopped at its request cap: again `capPause` later.
/// One cycle runs at a time; what asks meanwhile runs once after it,
/// `minGap` after the last one started. Nothing starts while a purchase is
/// still being linked after a sign-in (the server would answer 403).
///
/// ONE CYCLE. Settings: push what changed, pull all (the zip, the HUD
/// colour, and since task 247 the AI mode and the interests; a pull applies
/// the interests before the mode, and a setting the server names
/// `unreadable` is left as it is here, value and mark). A settings push
/// carrying the interests that is answered 503 or 400 goes again without
/// them, so a server that cannot store them (its key missing) or refuses
/// them still takes the other settings; a 503 then lets the cycle go on and
/// backs off at its end, like calendar links. Then each collection in
/// turn: pull from the stored cursor to the end, then push what changed (at
/// most 100 rows and about 60 KB per push), then, when the server applied
/// any of it, pull once more, so the stored cursor passes this phone's own
/// pushes (a server restore in between is then seen as a reset). So a quiet
/// cycle is 6 requests. A cycle started by a change made here covers only
/// what has something to push (usually 3 requests: pull, push, pull). Requests are paced:
/// after `unpacedRequests` in a cycle, `pace` apart; a cycle sends at most
/// `maxRequestsPerCycle`, except the further pages of a pull under way,
/// which `maxPagesPerPull` bounds; and the engine never sends more than
/// `maxRequestsPerMinute` (30) in any minute, waiting when it would. So two
/// phones on one network stay at half the server's 120 a minute per
/// address.
///
/// FAILURES. 401: the session has ended (`onSessionEnded`, which goes to
/// `AccountModel.sessionDidEnd`). 403: paused until a purchase is linked
/// (`subscriptionLinked`) or `refusalWait` has passed. 429: nothing before
/// its wait. 503, 500, no answer, a pull page that moves nothing on or a
/// pull past `maxPagesPerPull`: tried again after a wait doubling from
/// `firstBackoff` to `longestBackoff`; a 503 on calendar links alone does
/// not stop the other collections. 400 on a push: a live row is held (never
/// resent unchanged; a refused push is split in halves until the one row
/// the server refuses stands alone, so the others still go), a deletion is
/// kept but not resent (`SyncTombstone.refused`), so a pull never brings
/// the row back; 400 on a pull: that collection starts again from "0".
///
/// THE RULES the phone applies, mirroring the server's (`sync-store.ts`):
/// - A row is "synced" once the server is known to hold it (`SyncMark`),
///   "dirty" when its own time differs from the server's known time.
/// - Every decision to overwrite, add or remove a local row is made from
///   the row's CURRENT time, mark and pending deletion, read at the moment
///   of applying, in one main-actor step with nothing awaited between the
///   read and the write: an edit or a deletion made while a request was out
///   is never overwritten or undone.
/// - A pushed row's mark takes the time the server STORED, from its answer
///   (task 241 round 2: the time sent held to the server's clock), never
///   the time sent; a row not changed since it was sent takes that time
///   too, so it does not look changed, and a change made while the push was
///   out keeps its own time and is still dirty and goes next time. So the
///   mark only ever holds a time the server reported (a push answer or a
///   pulled row), and another phone's later write never looks older than
///   what the server was known to hold. (An answer that names no time: the
///   time sent, as before.) A row gets a mark
///   before its first push is sent, so a deletion made while it is out (or
///   after an answer that never came) leaves a tombstone; an answer for a
///   row that is gone pushes its deletion instead.
/// - A pulled row replaces the local one unless the local one is dirty and
///   later (a deletion wins a tie, two live rows of one time keep the
///   server's). A pending local deletion later than (or as late as) the
///   server's live row is kept and pushed. A row that already holds what
///   the server holds (the echo of this phone's push) keeps its text; only
///   its time follows the server's.
/// - A saved article this phone never synced keeps its notes when it meets
///   the server's copy: the other side's notes are added after a blank line
///   unless one text already holds the other (`SyncRekey.mergedNotes`),
///   whichever copy wins. One whose notes field itself cannot be sent (too
///   long or not clean) keeps its own notes exactly as they are and takes
///   the server's other fields, so remote versions never pile up in it; a
///   row held for another field (an excerpt over its cap) follows the
///   normal rule for its notes (task 237 rework round 5). Its mark
///   remembers the server's notes last joined and at which edge, and the
///   notes last sent with the time sent (task 242 and its review,
///   `SyncNotes.merge`): a later remote version takes the place of the one
///   joined before, only at that edge; the echo of its own push (an answer
///   lost: the same text, at a time not later than the send) is not merged
///   back, and the same text later is another phone's and is merged. "One
///   text holds the other" means as whole paragraphs, never inside a line.
///   A held note (too long) that meets the server's copy is not marked
///   synced at the server's time where last-writer-wins would have taken
///   the server's (or where it never synced): the server's notes are
///   remembered and merged once the note is short enough, before its push.
/// - Removal by absence (task 241, the contract in the architecture entry
///   "Sync after a database restore", with the lead's rulings): only after a
///   full pull that a `tombstones_dropped` reset of the STORED cursor
///   started, every page under that reset's epoch, run unbroken to its end,
///   is a synced row the pull did not return removed (the server dropped
///   its deletion); a dirty or limit-held one is uploaded again instead.
///   Any other full pull (a `restored` reset, another or no reason, one cut
///   short and started again, the phone's own from a stored "0") removes
///   nothing: those rows lose their mark and go up again, and a row the
///   server returns OLDER than it was known to hold (not its own echo held
///   back to the server's clock) is kept and goes up again; a saved article
///   whose notes differ in such a copy merges them as for a row never
///   synced (round 2 ruling 3: repeated, not lost). No size guard.
///   The cursor is stored exactly as given, at the end of a full pull (a
///   pull cut short starts again from "0"). After the calendar links are
///   pulled, the same link held twice under the same name keeps the row
///   created first.
/// - Settings: pushed again, each with its own time, when the settings
///   epoch changes (a restore); a server value older than the one held as
///   synced is never taken.
/// - The person's text is never altered on the phone. The pushed copy is
///   cleaned by the server's hidden-character rule; a row whose cleaned text
///   is longer than the server takes is held and counted (`heldTooLong`); a
///   pulled text field that is only the cleaned copy of this phone's keeps
///   this phone's text (`SyncLocal.take`).
///
/// It never logs and holds no calendar link outside the rows it is passing.
/// It never touches AI search: the AI mode and the interests are settings
/// like the zip (data only; THE HARD RULE: taking `ai_search` never starts a
/// search, gives the one-time confirmation, which is not synced, or
/// loosens a check), and their pushed interests are held, never cut, when
/// too long (`interestsTooLong`).
@MainActor
@Observable
final class SyncEngine {
    static let pushDelay: Duration = .seconds(3)
    static let foregroundGap: TimeInterval = 60
    static let minGap: TimeInterval = 5
    static let capPause: TimeInterval = 60
    static let unpacedRequests = 10
    static let pace: Duration = .seconds(2)
    static let maxRequestsPerCycle = 60
    /// At most this many requests in any minute, across cycles: a quarter
    /// of the server's 120 a minute per address, so two phones on one
    /// network (and the app's other routes) stay far under it.
    static let maxRequestsPerMinute = 30
    static let refusalWait: TimeInterval = 60 * 60
    static let firstBackoff: TimeInterval = 30
    static let longestBackoff: TimeInterval = 30 * 60
    /// The most pages one pull may take before the phone stops and backs
    /// off (a server that keeps saying `more`). The longest real pull is
    /// about 60 pages: 1000 saved articles at every field's cap, about 20 to
    /// a 512 KiB page, and up to 1000 deletions, 100 to a page.
    static let maxPagesPerPull = 100
    nonisolated static let maxPushRows = 100
    /// Below the server's 64 KB body cap, with room for the envelope.
    nonisolated static let maxPushBytes = 60_000

    /// Whether sync may run now.
    private(set) var permit: SyncPermit = .held
    /// A collection where the account had no room for some of this phone's
    /// rows (`limit_reached`), until the person has seen the note
    /// (`dismissLimitNote`). Each collection's note shows once.
    private(set) var limitNote: SyncTable?
    /// True while a cycle runs.
    private(set) var isSyncing = false
    /// Per collection, how many rows are held because some of their text,
    /// cleaned, is longer than the server takes (`SyncHold.tooLong`): never
    /// cut, shown in Settings until shortened. Empty when none.
    private(set) var heldTooLong: [SyncTable: Int] = [:]
    /// The interests (a setting, task 247) are held because their cleaned
    /// copy is longer than the server takes (8000 UTF-16 units): never cut,
    /// shown in Settings beside them until shortened.
    private(set) var interestsTooLong = false

    /// The session ended (401): `AccountModel.sessionDidEnd`.
    @ObservationIgnored var onSessionEnded: (@MainActor () -> Void)?
    /// A cycle changed rows the models keep in memory.
    @ObservationIgnored var onApplied: (@MainActor (SyncChanges) -> Void)?
    /// True while a purchase is still being linked to the account.
    @ObservationIgnored var linkPending: @MainActor () -> Bool = { false }

    @ObservationIgnored private let context: ModelContext
    @ObservationIgnored private let local: SyncLocal
    @ObservationIgnored private let transport: any SyncTransport
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let sleep: @Sendable (Duration) async -> Void
    @ObservationIgnored private let pushDelay: Duration
    /// Set for DEBUG samples: nothing is ever sent.
    @ObservationIgnored private(set) var isFrozen = false

    @ObservationIgnored private var appActive = false
    /// A wipe (`forget`) did not save (task 237 rework round 4): the store
    /// may still hold another account's marks and deletions, and the owner
    /// read through the context cannot be trusted. Until a wipe saves, no
    /// cycle runs and no request leaves, and a sign-in always wipes again.
    @ObservationIgnored private var wipeOwed = false
    /// Moves whenever what the engine knows stops being this session's (a
    /// wipe, a pause): an answer arriving after that changes nothing.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private(set) var running: Task<Void, Never>?
    @ObservationIgnored private var again = false
    /// What the cycle asked for meanwhile covers: everything (true), or
    /// only what changed here.
    @ObservationIgnored private var againFull = false
    /// When the requests of the last minute were sent.
    @ObservationIgnored private var recentRequests: [Date] = []
    @ObservationIgnored private var followUp: Task<Void, Never>?
    @ObservationIgnored private var pushTimer: Task<Void, Never>?
    @ObservationIgnored private var observer: (any NSObjectProtocol)?
    @ObservationIgnored private var lastStart: Date?
    @ObservationIgnored private var lastEnd: Date?
    /// Nothing is sent before then (a 429, a failure's backoff).
    @ObservationIgnored private(set) var retryAt: Date?
    /// The interests wait until then before they are pushed again: the
    /// server could not store them (503, no key for them). Their own wait;
    /// nothing else waits for it (task 241 item (h)).
    @ObservationIgnored private(set) var interestsRetryAt: Date?
    @ObservationIgnored private var interestsFailures = 0
    /// A 403 paused sync until then, or until a purchase is linked.
    @ObservationIgnored private(set) var refusedUntil: Date?
    @ObservationIgnored private var failures = 0
    /// Requests sent in the current cycle.
    @ObservationIgnored private var sentThisCycle = 0
    /// Requests sent by this engine, for tests.
    @ObservationIgnored private(set) var requestsSent = 0
    #if DEBUG
    /// For tests: this many of the next saves fail (and roll back) as a
    /// store that cannot save would.
    @ObservationIgnored var savesToFail = 0
    #endif

    static let cursorKeyPrefix = "syncCursor."
    static let toldLimitKeyPrefix = "syncToldLimit."
    /// A limit note not yet seen (kept across launches).
    static let limitNoteKey = "syncLimitNote"
    /// True once this phone has had a session (a sign-in, or a session
    /// found at launch): pending deletions are then dropped at a sign-in to
    /// an account other than the owner (`forget`).
    static let hadSessionKey = "syncHadSession"

    init(
        context: ModelContext,
        transport: any SyncTransport,
        defaults: UserDefaults = .standard,
        now: @escaping @Sendable () -> Date = { Date() },
        pushDelay: Duration = SyncEngine.pushDelay,
        sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        observesSaves: Bool = true
    ) {
        self.context = context
        local = SyncLocal(context: context)
        self.transport = transport
        self.defaults = defaults
        self.now = now
        self.pushDelay = pushDelay
        self.sleep = sleep
        limitNote = defaults.string(forKey: Self.limitNoteKey).flatMap(SyncTable.init(rawValue:))
        recountHeld()
        if observesSaves {
            observer = NotificationCenter.default.addObserver(forName: ModelContext.didSave, object: context, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.localChange() }
            }
        }
    }

    // MARK: Triggers

    /// The subscription or the session changed (`SeasignApp.wireSync`).
    func setPermit(_ value: SyncPermit) {
        guard value != permit else { return }
        permit = value
        if value == .allowed {
            // A renewal the phone has seen itself ends a 403 pause too.
            refusedUntil = nil
            kick()
        } else {
            generation += 1
            pushTimer?.cancel()
            followUp?.cancel()
        }
    }

    /// Today's scene became active (`true`) or left it (`false`). Leaving
    /// sends what is still waiting for its delay at once.
    func setAppActive(_ active: Bool) {
        guard active != appActive else { return }
        if active {
            appActive = true
            if let lastEnd, now().timeIntervalSince(lastEnd) < Self.foregroundGap, !hasLocalChanges() { return }
            kick()
        } else {
            pushTimer?.cancel()
            pushTimer = nil
            if permit == .allowed, running == nil, hasLocalChanges() { kick(full: false) }
            appActive = false
        }
    }

    /// Something was saved: a synced change goes `pushDelay` after the last one.
    func localChange() {
        guard !isFrozen, permit == .allowed, appActive else { return }
        pushTimer?.cancel()
        let delay = pushDelay
        pushTimer = Task { [weak self] in
            await self?.sleep(delay)
            guard !Task.isCancelled, let self else { return }
            self.pushTimer = nil
            if self.hasLocalChanges() { self.kick(full: false) }
        }
    }

    /// A purchase was linked to the account: a 403 pause is over.
    func subscriptionLinked() {
        refusedUntil = nil
        // After the sign-in or link that called this has finished.
        Task { @MainActor [weak self] in self?.kick() }
    }

    /// Starts a cycle now if one may run; asks for one after the running
    /// one otherwise. `full` false (a change made here): only the settings
    /// and collections with something to push are pushed and pulled.
    func kick(full: Bool = true) {
        guard !isFrozen, !wipeOwed, permit == .allowed, appActive else { return }
        if running != nil {
            again = true
            againFull = againFull || full
            return
        }
        let current = now()
        if let retryAt, current < retryAt { return }
        if let refusedUntil, current < refusedUntil { return }
        guard !linkPending() else { return }
        if let lastStart, current.timeIntervalSince(lastStart) < Self.minGap {
            scheduleFollowUp(after: Self.minGap - current.timeIntervalSince(lastStart), full: full)
            return
        }
        lastStart = current
        isSyncing = true
        running = Task { [weak self] in
            await self?.cycle(full: full)
            guard let self else { return }
            self.running = nil
            self.isSyncing = false
            if self.again {
                let wholeAgain = self.againFull
                self.again = false
                self.againFull = false
                self.scheduleFollowUp(after: Self.minGap, full: wholeAgain)
            }
        }
    }

    private func scheduleFollowUp(after seconds: TimeInterval, full: Bool = true) {
        followUp?.cancel()
        followUp = Task { [weak self] in
            // Rounded up, at least 1 ms: a wait rounded down to 0 moved no
            // clock and spun until the gap had passed.
            await self?.sleep(Self.wait(seconds))
            guard !Task.isCancelled, let self else { return }
            self.followUp = nil
            self.kick(full: full)
        }
    }

    /// `seconds` as a sleep: whole milliseconds rounded up, at least one.
    nonisolated static func wait(_ seconds: TimeInterval) -> Duration {
        .milliseconds(max(Int((seconds * 1000).rounded(.up)), 1))
    }

    /// Waits until no cycle runs and none is about to (for tests).
    func idle() async {
        while true {
            if let running {
                await running.value
            } else if let followUp {
                await followUp.value
                if self.followUp == followUp { self.followUp = nil }
            } else if let pushTimer {
                await pushTimer.value
                if self.pushTimer == pushTimer { self.pushTimer = nil }
            } else {
                return
            }
        }
    }

    // MARK: Session

    /// A session ended or started (`AccountModel.onSyncAccountChange`).
    /// Whatever it is, nothing of the running cycle lands after it.
    ///
    /// What this phone knows about the server (the cursors, every row's
    /// "synced" mark and hold, the pending deletions, the limit notes)
    /// belongs to one account, the `SyncOwner` (task 237 rework round 3):
    /// - `.signedOut` (sign-out, a 401): all of it is KEPT, and so are the
    ///   deletions made while signed out, so a sign-in to the same account
    ///   continues where it stopped (those deletions reach the server; notes
    ///   are not merged again as if never synced).
    /// - `.signedIn(account:)` to the owner: continues with all of it.
    /// - `.signedIn` to another account, or one the answer did not name, or
    ///   with no owner known: all of it is wiped, as for a new account (a
    ///   sign-in uploads everything again, and a full pull can never remove
    ///   a row on another account's marks), and the new account becomes the
    ///   owner. Pending deletions go too when this phone has had a session
    ///   before (`hadSessionKey`), so a deletion made here never deletes
    ///   another account's rows; at the first sign-in ever they are kept (a
    ///   starter removed before ever signing in stays removed).
    /// - `.accountGone` (account deletion, Sign in with Apple revoked): all
    ///   of it is wiped, the owner too.
    /// Local rows always stay (the delete alert's promise).
    ///
    /// Returns false when a wipe was needed and did not save (task 237
    /// rework round 4): the caller must not keep a new session's token, and
    /// the engine refuses every cycle until a later wipe saves (`wipeOwed`);
    /// while one is owed, a sign-in wipes again even to the owner the
    /// context shows (after a failed save it may show the new account).
    @discardableResult
    func forget(_ change: SyncSessionChange) -> Bool {
        generation += 1
        again = false
        againFull = false
        running?.cancel()
        pushTimer?.cancel()
        followUp?.cancel()
        retryAt = nil
        refusedUntil = nil
        failures = 0
        lastEnd = nil
        switch change {
        case .signedOut:
            return true
        case .accountGone:
            return wipe(deletions: true, owner: nil)
        case .signedIn(let account):
            // Read from disk; more than one owner there is not known (round
            // 5 hardening), so it wipes.
            let onDisk = ownersOnDisk()
            let owner = onDisk.count == 1 ? onDisk[0].account : nil
            let hadSession = defaults.bool(forKey: Self.hadSessionKey) || !onDisk.isEmpty
            if !wipeOwed, let account, account == owner {
                defaults.set(true, forKey: Self.hadSessionKey)
                return true
            }
            // Marked only once the session can be kept: a first sign-in
            // whose wipe did not save is still the first at the next try.
            guard wipe(deletions: hadSession, owner: account) else { return false }
            defaults.set(true, forKey: Self.hadSessionKey)
            return true
        }
    }

    /// Wipes what is known about the server and names the new owner (none:
    /// nil). The cursors and notes in the defaults go first: a stop before
    /// the store's save leaves the old owner's marks with no cursor (a full
    /// pull for that owner), never another account's cursor beside them.
    /// False when the store did not save: `wipeOwed` then stays set.
    private func wipe(deletions: Bool, owner account: String?) -> Bool {
        wipeOwed = true
        for table in SyncTable.allCases {
            defaults.removeObject(forKey: Self.cursorKeyPrefix + table.rawValue)
            defaults.removeObject(forKey: Self.toldLimitKeyPrefix + table.rawValue)
        }
        defaults.removeObject(forKey: Self.limitNoteKey)
        defaults.removeObject(forKey: Self.settingsEpochKey)
        interestsRetryAt = nil
        interestsFailures = 0
        limitNote = nil
        for mark in (try? context.fetch(FetchDescriptor<SyncMark>())) ?? [] { context.delete(mark) }
        if deletions {
            for tombstone in (try? context.fetch(FetchDescriptor<SyncTombstone>())) ?? [] { context.delete(tombstone) }
        }
        // Every owner row: the ones this context shows (a pending insert
        // too) and every one on disk, which after a failed save this
        // context may not show (round 5 hardening).
        let shown = owners()
        let shownIDs = Set(shown.map(\.persistentModelID))
        for owner in shown { context.delete(owner) }
        for owner in ownersOnDisk() where !shownIDs.contains(owner.id) {
            context.delete(context.model(for: owner.id))
        }
        if let account { context.insert(SyncOwner(account: account, since: now())) }
        guard save() else { return false }
        wipeOwed = false
        if !heldTooLong.isEmpty { heldTooLong = [:] }
        if interestsTooLong { interestsTooLong = false }
        return true
    }

    private func owners() -> [SyncOwner] {
        (try? context.fetch(FetchDescriptor<SyncOwner>())) ?? []
    }

    /// The owner rows as saved on disk, read through a fresh context: this
    /// engine's own may still show an insert or hide a deletion that a
    /// failed save left behind (the reviewer saw that on iOS 18.3).
    private func ownersOnDisk() -> [(account: String, id: PersistentIdentifier)] {
        let fresh = ModelContext(context.container)
        let rows = (try? fresh.fetch(FetchDescriptor<SyncOwner>())) ?? []
        return rows.map { ($0.account, $0.persistentModelID) }
    }

    /// At launch. With a session, this phone has had one. With none: what
    /// is kept for an owner stays (a sign-out); marks or cursors with no
    /// owner (a session from before owners were kept, or one whose end was
    /// not seen through) are wiped, pending deletions included.
    func forgetIfSignedOut(_ session: SessionStatus) {
        if session == .present { defaults.set(true, forKey: Self.hadSessionKey) }
        guard session == .absent, owners().isEmpty else { return }
        let marks = (try? context.fetchCount(FetchDescriptor<SyncMark>())) ?? 0
        let cursors = SyncTable.allCases.contains { defaults.string(forKey: Self.cursorKeyPrefix + $0.rawValue) != nil }
        if marks > 0 || cursors { forget(.accountGone) }
    }

    /// The person saw the note: that collection's note is not shown again.
    func dismissLimitNote() {
        if let limitNote { defaults.set(true, forKey: Self.toldLimitKeyPrefix + limitNote.rawValue) }
        defaults.removeObject(forKey: Self.limitNoteKey)
        limitNote = nil
    }

    // MARK: What is waiting

    /// True when something synced changed here and is not held back.
    func hasLocalChanges() -> Bool {
        let dirty = dirtyParts()
        return dirty.settings || !dirty.tables.isEmpty
    }

    /// What has something to push: the settings, and which collections.
    private func dirtyParts() -> (settings: Bool, tables: Set<SyncTable>) {
        let marks = marksByKey()
        var settings = false
        for (key, setting) in local.settings() where waitsToPush(key, setting, marks[MarkKey(SyncMark.settingsTable, key.rawValue)]) {
            settings = true
        }
        var tables = Set<SyncTable>()
        for table in SyncTable.allCases {
            if !pendingDeletions(table).isEmpty {
                tables.insert(table)
                continue
            }
            for (id, time) in local.liveTimes(table) {
                let mark = marks[MarkKey(table.rawValue, id)]
                if mark?.serverUpdatedAt != time, mark?.holdAt != time {
                    tables.insert(table)
                    break
                }
            }
        }
        return (settings, tables)
    }

    /// The models re-read what a save just changed, before anything is awaited.
    private func notify(_ changes: SyncChanges) {
        if !changes.isEmpty { onApplied?(changes) }
    }

    // MARK: The cycle

    private enum Stop: Error {
        case failed(SyncFailure)
        case superseded
        case cap
    }

    private func cycle(full: Bool) async {
        let gen = generation
        sentThisCycle = 0
        var stop: Stop?
        var calendarUnavailable = false
        let dirty = full ? (settings: true, tables: Set(SyncTable.allCases)) : dirtyParts()
        do {
            // Interests the server cannot store wait on their own (task 241
            // item (h)); what `syncSettings` says of them changes nothing here.
            if dirty.settings { _ = try await syncSettings(gen) }
            for table in SyncTable.cycleOrder where dirty.tables.contains(table) {
                do {
                    try await sync(table, gen)
                } catch Stop.failed(.unavailable) where table == .calendarLinks {
                    // The calendar-link key may be missing on the server
                    // (503 sync_unavailable): the rest still syncs.
                    calendarUnavailable = true
                }
            }
        } catch let error as Stop {
            stop = error
        } catch {}
        guard gen == generation else { return }
        recountHeld()
        let current = now()
        switch stop {
        case nil:
            lastEnd = current
            // Interests the server cannot store wait on their own
            // (`interestsRetryAt`, task 241 item (h)): nothing else backs off.
            if calendarUnavailable { backOff() } else { failures = 0 }
        case .cap:
            lastEnd = current
            scheduleFollowUp(after: Self.capPause)
        case .superseded:
            break
        case .failed(let failure):
            switch failure {
            case .sessionEnded:
                onSessionEnded?()
            case .subscriptionRequired:
                refusedUntil = current.addingTimeInterval(Self.refusalWait)
            case .rateLimited(let seconds):
                retryAt = current.addingTimeInterval(TimeInterval(seconds))
            case .unavailable, .invalidRequest:
                backOff()
            case .signedOut:
                break
            }
        }
    }

    private func backOff() {
        failures += 1
        let wait = min(Self.firstBackoff * Double(1 << min(failures - 1, 10)), Self.longestBackoff)
        retryAt = now().addingTimeInterval(wait)
    }

    /// Before every request: the cap, the pace, the budget of the last
    /// minute, and whether this cycle still belongs to the current session.
    /// `continuing`: the next page of a pull under way, which the cycle's
    /// cap does not cut (a full pull cut short starts again from "0", so a
    /// long one would never finish); `maxPagesPerPull` bounds it instead.
    private func request(_ gen: Int, continuing: Bool = false) async throws {
        guard gen == generation, !wipeOwed, !Task.isCancelled else { throw Stop.superseded }
        guard continuing || sentThisCycle < Self.maxRequestsPerCycle else { throw Stop.cap }
        if sentThisCycle >= Self.unpacedRequests { await sleep(Self.pace) }
        while true {
            let current = now()
            recentRequests.removeAll { current.timeIntervalSince($0) >= 60 }
            guard recentRequests.count >= Self.maxRequestsPerMinute, let oldest = recentRequests.first else { break }
            await sleep(Self.wait(60 - current.timeIntervalSince(oldest)))
            guard gen == generation, !Task.isCancelled else { throw Stop.superseded }
        }
        guard gen == generation, !wipeOwed, !Task.isCancelled else { throw Stop.superseded }
        sentThisCycle += 1
        requestsSent += 1
        recentRequests.append(now())
    }

    private func checkGeneration(_ gen: Int) throws {
        guard gen == generation else { throw Stop.superseded }
    }

    // MARK: Settings

    /// The epoch of the last settings pull (task 241), per account: wiped
    /// with the cursors.
    static let settingsEpochKey = "syncSettingsEpoch"

    /// Whether `key` waits to be pushed as this phone holds it now: changed
    /// since the server was known to hold it and not held at this time;
    /// never the empty interests of a phone that never chose any (the
    /// starter time: nothing to tell another phone), nor interests waiting
    /// out the server's 503 (task 241 item (h)). One rule for what is dirty
    /// (`dirtyParts`) and what is pushed, so a key never pushed is never
    /// "waiting" either.
    private func waitsToPush(_ key: SyncSettingKey, _ setting: SyncSetting, _ mark: SyncMark?) -> Bool {
        guard mark?.serverUpdatedAt != setting.updatedAt, mark?.holdAt != setting.updatedAt else { return false }
        if key == .aiInterests {
            if setting.updatedAt == SyncTime.starter, setting.value == .text("") { return false }
            if let interestsRetryAt, now() < interestsRetryAt { return false }
        }
        return true
    }

    /// Returns true when the server could not take the interests (503 to a
    /// push carrying them): they wait on their own (`interestsRetryAt`),
    /// the rest went on, and nothing else backs off (task 241 item (h)).
    private func syncSettings(_ gen: Int) async throws -> Bool {
        var interestsUnavailable = try await pushSettings(gen)

        try await request(gen)
        let pulled = await transport.pullSettings()
        try checkGeneration(gen)
        guard case .success(let answer) = pulled else {
            if case .failure(let failure) = pulled { throw Stop.failed(failure) }
            return interestsUnavailable
        }
        let theirs = answer.settings
        let current = local.settings()
        let aiBefore = local.aiSettings()
        var zipChanged = false
        // Task 241: another epoch than the last pull's (not the first pull
        // ever): the server may have lost changes (a restore). Every setting
        // this phone holds as synced goes up again with its own time; the
        // merge below then keeps the later one. A key the server cannot read
        // now is left as it is (a push of it would be refused).
        let lastEpoch = defaults.string(forKey: Self.settingsEpochKey)
        let epochChanged = lastEpoch != nil && lastEpoch != answer.epoch
        var pushAgain = epochChanged
        if epochChanged {
            for key in SyncSettingKey.allCases where !answer.unreadable.contains(key) {
                if let mark = SyncLedger.mark(SyncMark.settingsTable, key.rawValue, in: context), mark.serverUpdatedAt != nil {
                    mark.serverUpdatedAt = nil
                }
            }
        }
        // In `SyncSettingKey` order: the interests before the AI mode, which
        // reads them (`SyncLocal.take`). Each decision reads the setting as
        // it is now, with nothing awaited before the save.
        for key in SyncSettingKey.allCases {
            // Held but unreadable on the server (task 241): not "never
            // synced"; this phone's value and mark stay as they are.
            guard !answer.unreadable.contains(key), let setting = theirs[key] else { continue }
            let mark = ensureMark(SyncMark.settingsTable, key.rawValue)
            let mine = local.settings()[key]?.updatedAt ?? SyncTime.starter
            let dirty = mark.serverUpdatedAt != mine
            if dirty, mine > setting.updatedAt {
                // Ours is later: it was pushed above, or goes next time.
                continue
            }
            let value = local.settings()[key]?.value
            if !dirty, setting.updatedAt < mine, value != setting.value {
                // Task 241, the lead's ruling 3: the server holds an OLDER
                // value than the one it was known to hold (it lost a change):
                // never taken; this phone's goes up again. (The same value
                // at an older time is the server's clock holding the time
                // back: taken as below.)
                mark.serverUpdatedAt = nil
                pushAgain = true
                continue
            }
            if value != setting.value || mine != setting.updatedAt {
                guard local.take(key, setting) else { continue }
                if key == .zip, current[key]?.value != setting.value { zipChanged = true }
            }
            mark.serverUpdatedAt = setting.updatedAt
            clearHold(mark)
        }
        let aiChanged = local.aiSettings() != aiBefore
        save()
        defaults.set(answer.epoch, forKey: Self.settingsEpochKey)
        if zipChanged || aiChanged { notify(SyncChanges(zip: zipChanged, ai: aiChanged)) }
        if pushAgain, try await pushSettings(gen) { interestsUnavailable = true }
        return interestsUnavailable
    }

    /// Pushes the settings that wait (`waitsToPush`). True when the server
    /// could not store the interests (503): they wait on their own, doubling
    /// from `firstBackoff` to `longestBackoff`.
    private func pushSettings(_ gen: Int) async throws -> Bool {
        let marks = marksByKey()
        let mine = local.settings()
        var outgoing: [SyncSettingKey: SyncSetting] = [:]
        for (key, setting) in mine {
            let mark = marks[MarkKey(SyncMark.settingsTable, key.rawValue)]
            guard waitsToPush(key, setting, mark) else { continue }
            if let reason = local.unsendable(key) {
                // Too long once cleaned: held at its time, never cut.
                hold(mark ?? ensureMark(SyncMark.settingsTable, key.rawValue), reason, at: setting.updatedAt)
            } else {
                outgoing[key] = setting
            }
        }
        var interestsUnavailable = false
        guard !outgoing.isEmpty else {
            save()
            return false
        }
        try await request(gen)
        var answer = await transport.pushSettings(outgoing)
        try checkGeneration(gen)
        if case .failure(let failure) = answer, failure == .unavailable || failure == .invalidRequest,
           let interests = outgoing[.aiInterests] {
            // The interests may be what the server cannot take (503: its
            // key for them is missing) or refuses (400): the others go
            // without them.
            outgoing[.aiInterests] = nil
            if failure == .unavailable {
                interestsUnavailable = true
                interestsFailures += 1
                let wait = min(Self.firstBackoff * Double(1 << min(interestsFailures - 1, 10)), Self.longestBackoff)
                interestsRetryAt = now().addingTimeInterval(wait)
            }
            if !outgoing.isEmpty {
                try await request(gen)
                answer = await transport.pushSettings(outgoing)
                try checkGeneration(gen)
            }
            let othersWent: Bool = if case .success = answer { true } else { false }
            if failure == .invalidRequest, outgoing.isEmpty || othersWent {
                // The 400 was theirs (they went alone, or the rest went
                // without them): held until they change. Any other
                // answer to the rest proves nothing, so nothing is held.
                hold(ensureMark(SyncMark.settingsTable, SyncSettingKey.aiInterests.rawValue), .refused, at: interests.updatedAt)
                if outgoing.isEmpty { answer = .success([:]) }
            } else if outgoing.isEmpty {
                answer = .success([:])
            }
        }
        switch answer {
        case .success(let outcomes):
            for (key, setting) in outgoing {
                let mark = ensureMark(SyncMark.settingsTable, key.rawValue)
                switch outcomes[key]?.outcome {
                case .applied?:
                    // Task 241 round 2: the time the server stored (held to
                    // its clock), never the time sent; the setting takes it
                    // too when it has not changed since it was sent (read
                    // now, after the await), else it stays changed and goes.
                    let stored = Self.storedTime(outcomes[key]?.storedAt, sent: setting.updatedAt)
                    if stored != setting.updatedAt, local.settings()[key] == setting { local.setTime(key, stored) }
                    mark.serverUpdatedAt = stored
                    clearHold(mark)
                    if key == .aiInterests {
                        interestsRetryAt = nil
                        interestsFailures = 0
                    }
                case .stale?, .limitReached?:
                    hold(mark, .stale, at: setting.updatedAt)
                case nil:
                    break
                }
            }
        case .failure(.invalidRequest):
            for (key, setting) in outgoing { hold(ensureMark(SyncMark.settingsTable, key.rawValue), .refused, at: setting.updatedAt) }
        case .failure(let failure):
            save()
            throw Stop.failed(failure)
        }
        save()
        return interestsUnavailable
    }

    // MARK: Collections

    /// One collection: pull to the end, then push what changed here.
    ///
    /// Pulled first (task 237 rework) so the server's rows are known before
    /// this phone's go: a first upload meets another phone's copy of a saved
    /// article and merges the notes instead of overwriting them, and a
    /// removal by absence is decided before anything is pushed. The echo of
    /// a push arrives with the next cycle's pull.
    private func sync(_ table: SyncTable, _ gen: Int) async throws {
        var roomMade = false
        var returned = try await pull(table, gen, &roomMade)
        // Only after a pull that ran to its end (one cut short throws).
        if table == .calendarLinks, dedupeCalendarLinks() {
            save()
            notify(SyncChanges(tables: [table]))
        }
        if roomMade {
            // A deletion made room on the server: rows it had none for go now.
            releaseLimitHolds(table)
            roomMade = false
        }
        var stale = Set<String>()
        var applied = false
        try await push(table, gen, &stale, &roomMade, &applied)
        if applied {
            // Once more (task 237 rework round 3): the cursor passes this
            // phone's own pushes, so a restore that lands before the next
            // cycle lowers the server below it and is answered as a reset;
            // left behind them, the rows were never uploaded again.
            returned.formUnion(try await pull(table, gen, &roomMade))
        }
        // A stale answer whose newer row the pull did not bring is settled
        // by a full pull next time.
        if !stale.subtracting(returned).isEmpty {
            defaults.set("0", forKey: Self.cursorKeyPrefix + table.rawValue)
        }
        if roomMade { releaseLimitHolds(table) }
    }

    /// Task 241 item (f): the same calendar on two phones is two rows
    /// (calendar links have random IDs). Among the live rows with the same
    /// link (trimmed; webcal read as https) AND the same name once cleaned
    /// (round 2 ruling 4: under two names they are two calendars to the
    /// person, and both stay) the one created first is kept
    /// (`createdAt` in whole ms, as it travels; a tie to the smaller ID), so
    /// every phone picks the same one, and the others are deleted with a
    /// tombstone no earlier than their own time (a deletion wins a tie), so
    /// the phones converge. A row with changes not yet sent, or never
    /// synced, is never removed this way: it goes up first and is decided
    /// at a later pull. The kept row is not touched. True when a row went.
    private func dedupeCalendarLinks() -> Bool {
        let rows = (try? context.fetch(FetchDescriptor<CalendarLink>())) ?? []
        guard rows.count > 1 else { return false }
        func created(_ row: CalendarLink) -> Int { SyncTime.clamped(SyncTime.ms(row.createdAt)) }
        var removed = false
        for group in Dictionary(grouping: rows, by: { [Self.calendarKey($0.url), SyncText.clean($0.name)] }).values where group.count > 1 {
            let ordered = group.sorted {
                (created($0), SyncIDs.wire($0.id)) < (created($1), SyncIDs.wire($1.id))
            }
            // The row kept must itself be on the server as it is here
            // (synced at its current time, nothing held): one held (a name
            // too long, refused) or not yet sent would leave the server, and
            // the phone whose copy went, with no calendar at all.
            guard let kept = ordered.first, isSyncedAsItIs(kept) else { continue }
            for loser in ordered.dropFirst() {
                let id = SyncIDs.wire(loser.id)
                let time = SyncTime.clamped(SyncTime.ms(loser.updatedAt ?? loser.createdAt))
                guard let mark = SyncLedger.mark(SyncTable.calendarLinks.rawValue, id, in: context),
                      mark.serverUpdatedAt == time, mark.hold == nil
                else { continue }
                let at = max(SyncTime.clamped(SyncTime.ms(now())), time)
                SyncLedger.recordDeletion(.calendarLinks, id: loser.id, at: SyncTime.date(at), in: context)
                context.delete(loser)
                removed = true
            }
        }
        return removed
    }

    private func isSyncedAsItIs(_ link: CalendarLink) -> Bool {
        let time = SyncTime.clamped(SyncTime.ms(link.updatedAt ?? link.createdAt))
        guard let mark = SyncLedger.mark(SyncTable.calendarLinks.rawValue, SyncIDs.wire(link.id), in: context) else { return false }
        return mark.serverUpdatedAt == time && mark.hold == nil
    }

    /// A calendar link as compared for duplicates: white space trimmed,
    /// `webcal://` read as `https://`; the rest exactly (a secret address's
    /// letters matter).
    nonisolated static func calendarKey(_ url: String) -> String {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let scheme = "webcal://"
        if trimmed.lowercased().hasPrefix(scheme) { return "https://" + trimmed.dropFirst(scheme.count) }
        if trimmed.lowercased().hasPrefix("https://") { return "https://" + trimmed.dropFirst(8) }
        return trimmed
    }

    private func releaseLimitHolds(_ table: SyncTable) {
        for mark in marks(table) where mark.hold == .limitReached { clearHold(mark) }
        save()
    }

    private func push(_ table: SyncTable, _ gen: Int, _ stale: inout Set<String>, _ roomMade: inout Bool, _ applied: inout Bool) async throws {
        if table == .savedItems, settleUnmergedNotes() {
            save()
            // Before anything is awaited: the models read the merged notes.
            notify(SyncChanges(tables: [table]))
        }
        let marks = Dictionary(marks(table).map { ($0.rowID, $0) }, uniquingKeysWith: { first, _ in first })
        let times = local.liveTimes(table)
        var rows: [SyncRow] = []
        // What each never-synced saved article remembered as sent before
        // this push, put back where the push is known not to have been
        // stored (task 242 review, ruling 1).
        var sentBefore: [String: (notes: String?, at: Int?)] = [:]
        func unsend(_ ids: [String]) {
            for id in ids {
                guard let before = sentBefore.removeValue(forKey: id), let mark = SyncLedger.mark(table.rawValue, id, in: context) else { continue }
                if mark.notesSent != before.notes { mark.notesSent = before.notes }
                if mark.notesSentAt != before.at { mark.notesSentAt = before.at }
            }
        }
        for (id, time) in times.sorted(by: { $0.value < $1.value }) {
            let mark = marks[id]
            guard mark?.serverUpdatedAt != time else { continue }
            // A row held at this time is not sent again unchanged, except a
            // hold this phone decided alone (too long, invalid): looked at
            // again, with no request, since what can be sent may have
            // changed with the build (task 241 item (c): site-derived text is
            // now trimmed instead of held).
            if mark?.holdAt == time, mark?.hold != .tooLong, mark?.hold != .invalid { continue }
            switch local.outgoing(table, id: id) {
            case .row(let row):
                rows.append(row)
                // Saved before the request: a deletion made while it is out
                // (or after an answer that never came) leaves a tombstone.
                let sending: SyncMark
                if let mark {
                    sending = mark
                } else {
                    sending = SyncMark(table: table.rawValue, rowID: id)
                    context.insert(sending)
                }
                if table == .savedItems, sending.serverUpdatedAt == nil {
                    // Its echo, if the answer is lost, is known as its own
                    // (task 242), by its text and the time sent (ruling 1).
                    sentBefore[id] = (sending.notesSent, sending.notesSentAt)
                    sending.notesSent = row.fields["notes"]?.text
                    sending.notesSentAt = row.updatedAt
                }
            case .invalid:
                hold(mark ?? ensureMark(table.rawValue, id), .invalid, at: time)
            case .tooLong:
                hold(mark ?? ensureMark(table.rawValue, id), .tooLong, at: time)
            }
        }
        for tombstone in pendingDeletions(table) {
            if times[tombstone.rowID] != nil {
                // Followed or saved again: the live row is what holds.
                context.delete(tombstone)
                continue
            }
            rows.append(SyncRow(id: tombstone.rowID, updatedAt: SyncTime.clamped(tombstone.deletedAt), deleted: true))
        }
        save()

        var queue = Self.batches(rows)
        while !queue.isEmpty {
            let batch = queue.removeFirst()
            try await request(gen)
            let answer = await transport.push(table, rows: batch)
            try checkGeneration(gen)
            // From here every decision reads the rows as they are now: the
            // person may have changed or deleted them while the push was out.
            switch answer {
            case .success(let outcomes):
                for row in batch {
                    guard let result = outcomes[row.id] else { continue }
                    let outcome = result.outcome
                    if outcome == .applied { applied = true }
                    if row.deleted {
                        // A deletion made again meanwhile (later) stays for next time.
                        for tombstone in SyncLedger.tombstones(table, row.id, in: context) where SyncTime.clamped(tombstone.deletedAt) <= row.updatedAt {
                            context.delete(tombstone)
                        }
                        if local.liveTime(table, id: row.id) == nil, let mark = SyncLedger.mark(table.rawValue, row.id, in: context) {
                            context.delete(mark)
                        }
                        if outcome == .applied { roomMade = true }
                        if outcome == .stale { stale.insert(row.id) }
                    } else if local.liveTime(table, id: row.id) == nil {
                        // Deleted while its push was out: the server may now
                        // hold it, so its deletion goes (never the echo back).
                        if outcome == .applied { deletionOwed(table, row) }
                        if let mark = SyncLedger.mark(table.rawValue, row.id, in: context) { context.delete(mark) }
                    } else {
                        let mark = ensureMark(table.rawValue, row.id)
                        switch outcome {
                        case .applied:
                            // Task 241 round 2: the time the server STORED
                            // (the time sent held to its clock), never the
                            // time sent, as the echo branch of `apply` does.
                            // The row takes it too only when it is still
                            // what was sent (its time and its pushed copy,
                            // read now, after the await); a change made
                            // meanwhile keeps its own time and is still dirty.
                            let stored = Self.storedTime(result.storedAt, sent: row.updatedAt)
                            if stored != row.updatedAt, local.liveTime(table, id: row.id) == row.updatedAt,
                               local.outgoing(table, id: row.id) == .row(row) {
                                local.setTime(table, id: row.id, stored)
                            }
                            mark.known(at: stored)
                            clearHold(mark)
                        case .stale:
                            hold(mark, .stale, at: row.updatedAt)
                            stale.insert(row.id)
                            unsend([row.id])
                        case .limitReached:
                            hold(mark, .limitReached, at: row.updatedAt)
                            tellLimit(table)
                            unsend([row.id])
                        }
                    }
                }
            case .failure(.invalidRequest) where batch.count > 1:
                // One row the server refuses spoils the whole push: halves
                // are sent apart until it stands alone (about 2 log2(n)
                // more requests), so the others still go.
                let half = batch.count / 2
                queue.insert(contentsOf: [Array(batch[..<half]), Array(batch[half...])], at: 0)
            case .failure(.invalidRequest):
                // Never sent again unchanged. A live row is held; a deletion
                // is kept, refused, so a pull never brings the row back.
                for row in batch {
                    if row.deleted {
                        for tombstone in SyncLedger.tombstones(table, row.id, in: context) { tombstone.refused = true }
                    } else if local.liveTime(table, id: row.id) != nil {
                        hold(ensureMark(table.rawValue, row.id), .refused, at: row.updatedAt)
                    }
                }
                unsend(batch.map(\.id))
            case .failure(let failure):
                // Not stored: the batches never sent, and this one unless
                // the failure may come after storing (a 503, a 500, no
                // answer: these cannot be told apart, so what was sent is
                // kept as maybe stored).
                unsend(queue.flatMap { $0.map(\.id) })
                if failure != .unavailable { unsend(batch.map(\.id)) }
                save()
                throw Stop.failed(failure)
            }
            save()
        }
    }

    /// The time the server holds after an applied push: the one its answer
    /// names (task 241 round 2), never later than the time sent (the server
    /// only holds a time back); the time sent when it names none.
    nonisolated static func storedTime(_ storedAt: Int?, sent: Int) -> Int {
        guard let storedAt else { return sent }
        return min(storedAt, sent)
    }

    /// A row the server took live was deleted here while its push was out:
    /// its deletion is pushed, at a time no earlier than the time sent (a
    /// deletion wins a tie).
    private func deletionOwed(_ table: SyncTable, _ row: SyncRow) {
        let pending = SyncLedger.tombstones(table, row.id, in: context)
        if pending.isEmpty {
            context.insert(SyncTombstone(table: table.rawValue, rowID: row.id, deletedAt: max(SyncTime.clamped(SyncTime.ms(now())), row.updatedAt)))
        }
        for tombstone in pending where tombstone.deletedAt < row.updatedAt || tombstone.refused == true {
            tombstone.deletedAt = max(tombstone.deletedAt, row.updatedAt)
            tombstone.refused = nil
        }
        again = true
    }

    /// Pulls `table` from its cursor to the end. Returns the IDs returned.
    private func pull(_ table: SyncTable, _ gen: Int, _ roomMade: inout Bool) async throws -> Set<String> {
        let key = Self.cursorKeyPrefix + table.rawValue
        var cursor = defaults.string(forKey: key) ?? "0"
        var full = cursor == "0"
        // Task 241: the permission to remove rows by absence. Only a
        // `tombstones_dropped` reset answering the STORED cursor (the first
        // request of this pull, not "0") grants it, as the epoch of that
        // answer; any later reset, and any page under another epoch, takes
        // it away. Kept in memory only: a full pull cut short stored "0", so
        // the pull that follows is one this phone started itself and never
        // has it (the lead's rulings 2 and 4).
        var fromStored = !full
        var licence: String?
        var returned = Set<String>()
        var resets = 0
        var pages = 0
        while true {
            try await request(gen, continuing: pages > 0)
            pages += 1
            let answer = await transport.pull(table, cursor: cursor)
            try checkGeneration(gen)
            let page: SyncPage
            switch answer {
            case .success(let value):
                page = value
            case .failure(.invalidRequest):
                // A cursor the server does not take: from the start next time.
                defaults.set("0", forKey: key)
                return returned
            case .failure(let failure):
                throw Stop.failed(failure)
            }
            if page.reset {
                resets += 1
                guard resets <= 2 else { throw Stop.failed(.unavailable) }
                licence = fromStored && page.resetReason == "tombstones_dropped" ? page.epoch : nil
                fromStored = false
                cursor = "0"
                full = true
                returned = []
                defaults.set("0", forKey: key)
                continue
            }
            fromStored = false
            if let held = licence, page.epoch != held { licence = nil }
            // Each row is decided by the store as it is now, in this one
            // main-actor step: nothing is awaited between reading and writing.
            // In a full pull with no permission the server may have lost data
            // (a restore): a row older than the server was known to hold is
            // not taken over this phone's.
            let distrustOlder = full && licence == nil
            var changed = false
            for row in page.rows {
                returned.insert(row.id)
                if apply(table, row, &roomMade, distrustOlder: distrustOlder) { changed = true }
            }
            save()
            // Before anything is awaited again: no model holds a removed row.
            if changed { notify(SyncChanges(tables: [table])) }
            if page.more {
                // A page that moves nothing on, or a pull that never ends:
                // the server is not answering as it should. Tried later.
                guard !page.rows.isEmpty, page.cursor != cursor, pages < Self.maxPagesPerPull else {
                    throw Stop.failed(.unavailable)
                }
            }
            cursor = page.cursor
            // Mid-way through a full pull nothing is stored: cut short, it
            // starts again from "0", so the removal below is never skipped.
            if !full { defaults.set(cursor, forKey: key) }
            if !page.more { break }
        }
        if full {
            let dropped = dropUnreturned(table, returned, licensed: licence != nil)
            save()
            if dropped { notify(SyncChanges(tables: [table])) }
            defaults.set(cursor, forKey: key)
        }
        return returned
    }

    /// Takes one pulled row by the merge rule, deciding from the row's
    /// CURRENT state: its time, its mark and its pending deletion are read
    /// here, at the moment of applying, never from before an await (task
    /// 237 rework: an edit or a deletion made during a pull was overwritten
    /// or undone). True when a local row changed.
    private func apply(_ table: SyncTable, _ row: SyncRow, _ roomMade: inout Bool, distrustOlder: Bool = false) -> Bool {
        let localTime = local.liveTime(table, id: row.id)
        let mark = SyncLedger.mark(table.rawValue, row.id, in: context)
        let dirty = localTime != nil && mark?.serverUpdatedAt != localTime
        if distrustOlder, localTime != nil, let mark, let known = mark.serverUpdatedAt, row.updatedAt < known,
           row.deleted || !local.matches(table, row) {
            // Task 241: the server now holds an OLDER copy (or deletion) than
            // it was known to hold, in a full pull no tombstones_dropped
            // reset permitted: it lost a change (a restore to an earlier
            // point). This phone's row is kept as it is and goes up again
            // (later, so last-writer-wins takes it). The server's own echo
            // held back to its clock matches, and is not this.
            mark.serverUpdatedAt = nil
            // Round 2 ruling 3, the belt: a saved article's notes in that
            // copy are not thrown away with it (it may be another phone's
            // later text that only looks older): merged as for a row never
            // synced (repeated, never lost), or, when this phone's own notes
            // are held (too long), remembered and merged once they can go.
            if table == .savedItems, !row.deleted, let theirs = row.fields["notes"]?.text,
               let mine = local.savedNotes(row.id), SyncText.clean(mine) != SyncText.clean(theirs) {
                if local.savedNotesUnsendable(row.id) {
                    remember(row, unmergedIn: mark)
                    return false
                }
                let merge = SyncNotes.merge(local: mine, incoming: theirs, joined: mark.notesJoined, joinedFirst: mark.notesJoinedFirst, echo: mark.echo(at: row.updatedAt), incomingFirst: false)
                if merge.joined != mark.notesJoined { mark.notesJoined = merge.joined }
                if merge.joinedFirst != mark.notesJoinedFirst { mark.notesJoinedFirst = merge.joinedFirst }
                if mark.notesUnmerged != nil { mark.notesUnmerged = nil }
                return local.setNotes(row.id, merge.notes, at: nil)
            }
            return false
        }
        // A saved article whose NOTES FIELD itself cannot be sent as it is
        // now (over its cap or not clean once cleaned) keeps its own notes
        // exactly as they are, whatever the server's copy says, even where
        // last-writer-wins would take the server's: that text never reached
        // the server. Its other fields follow the merge rule (task 237
        // rework round 3: taking each remote version in piled them up in
        // the note). Read from the row itself (round 4), never from the
        // mark's hold, which a cycle broken before its push, or an edit
        // made since, leaves out of date. A row that cannot be sent for
        // another field (an excerpt over its cap) does not count (round 5):
        // its notes follow the normal rule, merged for a row never synced,
        // last writer wins otherwise, so another phone's notes are never
        // replaced by notes this phone did not merge with them.
        let holdsOwnNotes = table == .savedItems && localTime != nil && local.savedNotesUnsendable(row.id)
        // One this phone never synced (a first upload) merges its notes
        // with the server's copy, never blanks them.
        let mergesNotes = table == .savedItems && localTime != nil && mark?.serverUpdatedAt == nil && !holdsOwnNotes
        let tombstones = SyncLedger.tombstones(table, row.id, in: context)
        // One mark per row: created at most once here, however often asked.
        var made = mark
        func marked() -> SyncMark {
            if let made { return made }
            let created = SyncMark(table: table.rawValue, rowID: row.id)
            context.insert(created)
            made = created
            return created
        }

        if row.deleted {
            roomMade = true
            // The server holds a deletion already: a pending one here is done.
            for tombstone in tombstones { context.delete(tombstone) }
            if let localTime, dirty, localTime > row.updatedAt {
                // Changed here after the deletion: kept, and pushed.
                marked().known(at: row.updatedAt)
                return false
            }
            if let mark { context.delete(mark) }
            guard localTime != nil else { return false }
            local.remove(table, id: row.id)
            return true
        }

        if let pending = tombstones.map(\.deletedAt).max() {
            if SyncTime.clamped(pending) >= row.updatedAt {
                // Deleted here as late or later: the deletion holds and goes.
                return false
            }
            for tombstone in tombstones { context.delete(tombstone) }
        }
        guard let localTime else {
            // Not on this phone: added.
            guard local.take(table, row) else { return false }
            let taken = marked()
            taken.known(at: row.updatedAt)
            clearHold(taken)
            return true
        }
        if dirty, localTime > row.updatedAt {
            // Changed here later: kept, and pushed. A saved article this
            // phone never synced keeps the server's notes too (a first
            // upload must not overwrite another phone's).
            // Such a row stays never synced (round 5) until its own push is
            // applied: held for another field (an excerpt over its cap), or
            // with its push cut short, it meets a later remote edit by the
            // merge rule again, never by last-writer-wins, which would drop
            // notes that never reached the server.
            // Its mark remembers the server's notes joined here (task 242),
            // so the next remote version takes their place, and its own
            // echo (a push whose answer was lost) is not merged back.
            if mergesNotes {
                guard let theirs = row.fields["notes"]?.text, let mine = local.savedNotes(row.id) else { return false }
                let merge = SyncNotes.merge(local: mine, incoming: theirs, joined: mark?.notesJoined, joinedFirst: mark?.notesJoinedFirst, echo: mark?.echo(at: row.updatedAt), incomingFirst: false)
                let kept = marked()
                if merge.joined != kept.notesJoined { kept.notesJoined = merge.joined }
                if merge.joinedFirst != kept.notesJoinedFirst { kept.notesJoinedFirst = merge.joinedFirst }
                // The server's notes now are merged here (or are this
                // phone's echo): an older version not merged is superseded.
                if kept.notesUnmerged != nil { kept.notesUnmerged = nil }
                return local.setNotes(row.id, merge.notes, at: nil)
            }
            if holdsOwnNotes, mark?.serverUpdatedAt == nil {
                // Never synced and its notes held as too long (task 242
                // review, ruling 2): its notes never reached the server and
                // the server's are not merged into the held note, so it is
                // NOT marked synced at the server's time; the server's notes
                // are remembered and merged once the note can be sent.
                remember(row, unmergedIn: marked())
                holdAgain(table, row.id, marked())
                return false
            }
            // Synced before and changed here later: last writer wins, as for
            // any synced row (a held note too: the server's older notes would
            // be overwritten by this phone's later edit all the same).
            marked().known(at: row.updatedAt)
            if holdsOwnNotes { holdAgain(table, row.id, marked()) }
            return false
        }
        if local.matches(table, row) {
            // Already what the server holds (the echo of this phone's push,
            // whose text went cleaned, or the same row from another phone):
            // the text stays as typed; only the times are made to agree.
            local.setTime(table, id: row.id, row.updatedAt)
            let taken = marked()
            taken.known(at: row.updatedAt)
            clearHold(taken)
            return false
        }
        // The server's row replaces this one. A saved article never synced
        // keeps its notes, added after the server's; a held one keeps its
        // own notes as they are. Either goes back up at a later time (or is
        // held again while still too long, and stays counted).
        let ownNotes = mergesNotes || holdsOwnNotes ? local.savedNotes(row.id) : nil
        let memory = mark?.notesMemory ?? NotesMemory()
        let echo = mark?.echo(at: row.updatedAt)
        guard local.take(table, row) else { return false }
        let taken = marked()
        taken.known(at: row.updatedAt)
        clearHold(taken)
        if let ownNotes {
            let later = max(SyncTime.clamped(SyncTime.ms(now())), row.updatedAt + 1)
            if holdsOwnNotes {
                local.setNotes(row.id, ownNotes, at: later)
                // Not synced at the server's time (task 242 review, ruling
                // 2): the held note never reached the server and the
                // server's notes are not in it. They are remembered and
                // merged once the note can be sent; until then a later
                // remote version meets it as a row never synced.
                taken.serverUpdatedAt = nil
                taken.restore(memory)
                remember(row, unmergedIn: taken, echo: echo)
                // Held again at its new time, so a cycle that stops before
                // its push still leaves it held and counted.
                holdAgain(table, row.id, taken)
            } else {
                // The server's notes as taken (this phone's text as typed
                // where they are only its cleaned copy) first, then this
                // phone's own; a block joined before gives way to them where
                // it was joined, and the echo of its own push leaves its own
                // notes whole (task 242).
                let theirs = local.savedNotes(row.id) ?? ""
                let merge = SyncNotes.merge(local: ownNotes, incoming: theirs, joined: memory.joined, joinedFirst: memory.joinedFirst, echo: echo, incomingFirst: true)
                if local.setNotes(row.id, merge.notes, at: later) {
                    // Notes the server does not hold yet: never synced until
                    // its own push is applied (round 5, as above).
                    taken.serverUpdatedAt = nil
                    taken.restore(NotesMemory(joined: merge.joined, joinedFirst: merge.joinedFirst, sent: memory.sent, sentAt: memory.sentAt, unmerged: nil))
                }
            }
        }
        return true
    }

    /// A held note met the server's copy (ruling 2): its notes are kept as
    /// the latest not merged here, unless they are this phone's own echo or
    /// blank (nothing of another phone's in them).
    private func remember(_ row: SyncRow, unmergedIn mark: SyncMark, echo: String? = nil) {
        guard let theirs = row.fields["notes"]?.text else { return }
        let echo = echo ?? mark.echo(at: row.updatedAt)
        let isEcho = echo.map { SyncText.clean($0) == SyncText.clean(theirs) } ?? false
        guard !isEcho, !SyncNotes.paragraphs(theirs).isEmpty else { return }
        if mark.notesUnmerged != theirs { mark.notesUnmerged = theirs }
    }

    /// Before a push of saved articles (ruling 2): a note that was held as
    /// too long, and can be sent now (the person shortened it), takes the
    /// server's notes it met meanwhile, by the same merge as a row never
    /// synced (the server's first), so they are never pushed over unseen.
    /// One still over the cap waits, as it is. The row's time is kept: the
    /// person's edit is later than the server's copy. If the merge is too
    /// long, the push holds it again. True when notes changed.
    private func settleUnmergedNotes() -> Bool {
        var changed = false
        for mark in marks(.savedItems) {
            guard let theirs = mark.notesUnmerged else { continue }
            guard let notes = local.savedNotes(mark.rowID) else {
                mark.notesUnmerged = nil
                continue
            }
            guard !local.savedNotesUnsendable(mark.rowID) else { continue }
            let merge = SyncNotes.merge(local: notes, incoming: theirs, joined: mark.notesJoined, joinedFirst: mark.notesJoinedFirst, echo: nil, incomingFirst: true)
            mark.notesUnmerged = nil
            if mark.notesJoined != merge.joined { mark.notesJoined = merge.joined }
            if mark.notesJoinedFirst != merge.joinedFirst { mark.notesJoinedFirst = merge.joinedFirst }
            if local.setNotes(mark.rowID, merge.notes, at: nil) { changed = true }
        }
        return changed
    }

    /// Why the row as it is now cannot be sent (`.tooLong`, `.invalid`), or
    /// nil when it can.
    private func unsendable(_ table: SyncTable, _ id: String) -> SyncHold? {
        switch local.outgoing(table, id: id) {
        case .row: nil
        case .tooLong: .tooLong
        case .invalid: .invalid
        }
    }

    /// Holds a row at its current time when it still cannot be sent.
    private func holdAgain(_ table: SyncTable, _ id: String, _ mark: SyncMark) {
        guard let reason = unsendable(table, id), let time = local.liveTime(table, id: id) else { return }
        hold(mark, reason, at: time)
    }

    /// After a full pull (task 241, the contract and the lead's rulings):
    /// with the permission (`licensed`: a `tombstones_dropped` reset of the
    /// stored cursor started it, every page under that reset's epoch, not
    /// cut short), synced rows the pull did not return go, since the server
    /// dropped their deletions; one changed here or waiting for room is
    /// uploaded again instead. Without it (a `restored` reset, any other or
    /// no reason, a full pull this phone started itself), nothing is removed
    /// because it is missing: every such row loses its mark and is uploaded
    /// again. No size guard: the reason decides.
    private func dropUnreturned(_ table: SyncTable, _ returned: Set<String>, licensed: Bool) -> Bool {
        let times = local.liveTimes(table)
        var removed = false
        for mark in marks(table) {
            guard let time = times[mark.rowID] else {
                // A mark with no row: nothing to keep.
                context.delete(mark)
                continue
            }
            guard mark.serverUpdatedAt != nil, !returned.contains(mark.rowID) else { continue }
            if licensed, mark.serverUpdatedAt == time, mark.hold != .limitReached {
                local.remove(table, id: mark.rowID)
                context.delete(mark)
                removed = true
            } else {
                // Changed here, waiting for room, or no permission: uploaded
                // again as new.
                mark.serverUpdatedAt = nil
            }
        }
        return removed
    }

    // MARK: Batching

    /// Rows in pushes of at most `maxPushRows` and, by a generous estimate
    /// of their JSON (every text byte counted twice, for escapes),
    /// `maxPushBytes`.
    nonisolated static func batches(_ rows: [SyncRow]) -> [[SyncRow]] {
        var out: [[SyncRow]] = []
        var current: [SyncRow] = []
        var bytes = 0
        for row in rows {
            let size = estimatedBytes(row)
            if !current.isEmpty, current.count >= maxPushRows || bytes + size > maxPushBytes {
                out.append(current)
                current = []
                bytes = 0
            }
            current.append(row)
            bytes += size
        }
        if !current.isEmpty { out.append(current) }
        return out
    }

    nonisolated static func estimatedBytes(_ row: SyncRow) -> Int {
        var size = 120
        for (key, value) in row.fields {
            size += key.utf8.count + 8
            switch value {
            case .text(let text): size += 2 * text.utf8.count
            case .int, .number: size += 24
            case .bool, .null: size += 5
            }
        }
        return size
    }

    // MARK: Marks

    private struct MarkKey: Hashable {
        var table: String
        var rowID: String
        init(_ table: String, _ rowID: String) {
            self.table = table
            self.rowID = rowID
        }
    }

    private func marksByKey() -> [MarkKey: SyncMark] {
        let all = (try? context.fetch(FetchDescriptor<SyncMark>())) ?? []
        return Dictionary(all.map { (MarkKey($0.table, $0.rowID), $0) }, uniquingKeysWith: { first, _ in first })
    }

    private func marks(_ table: SyncTable) -> [SyncMark] {
        let name = table.rawValue
        return (try? context.fetch(FetchDescriptor<SyncMark>(predicate: #Predicate { $0.table == name }))) ?? []
    }

    @discardableResult
    private func ensureMark(_ table: String, _ rowID: String) -> SyncMark {
        if let mark = SyncLedger.mark(table, rowID, in: context) { return mark }
        let mark = SyncMark(table: table, rowID: rowID)
        context.insert(mark)
        return mark
    }

    private func hold(_ mark: SyncMark, _ reason: SyncHold, at time: Int) {
        if mark.holdAt != time { mark.holdAt = time }
        if mark.holdRaw != reason.rawValue { mark.holdRaw = reason.rawValue }
    }

    private func clearHold(_ mark: SyncMark) {
        if mark.holdAt != nil { mark.holdAt = nil }
        if mark.holdRaw != nil { mark.holdRaw = nil }
    }

    /// Deletions still to push: not refused. (Filtered here, not in the
    /// predicate: in SQL a nil `refused` compared with true is no match.)
    private func pendingDeletions(_ table: SyncTable) -> [SyncTombstone] {
        let name = table.rawValue
        let all = (try? context.fetch(FetchDescriptor<SyncTombstone>(predicate: #Predicate { $0.table == name }))) ?? []
        return all.filter { $0.refused != true }
    }

    private func recountHeld() {
        var counts: [SyncTable: Int] = [:]
        for table in SyncTable.allCases {
            let times = local.liveTimes(table)
            let held = marks(table).filter { $0.hold == .tooLong && $0.holdAt != nil && times[$0.rowID] == $0.holdAt }.count
            if held > 0 { counts[table] = held }
        }
        if counts != heldTooLong { heldTooLong = counts }
        let interests = SyncLedger.mark(SyncMark.settingsTable, SyncSettingKey.aiInterests.rawValue, in: context)
        let interestsHeld = interests?.hold == .tooLong && interests?.holdAt != nil
            && interests?.holdAt == local.settings()[.aiInterests]?.updatedAt
        if interestsHeld != interestsTooLong { interestsTooLong = interestsHeld }
    }

    /// Shown until the person dismisses it (kept across launches), once per
    /// collection.
    private func tellLimit(_ table: SyncTable) {
        guard !defaults.bool(forKey: Self.toldLimitKeyPrefix + table.rawValue), limitNote == nil else { return }
        defaults.set(table.rawValue, forKey: Self.limitNoteKey)
        limitNote = table
    }

    /// Saves the context. False when the save failed and was rolled back.
    @discardableResult
    private func save() -> Bool {
        guard context.hasChanges else { return true }
        do {
            #if DEBUG
            if savesToFail > 0 {
                savesToFail -= 1
                throw CocoaError(.fileWriteNoPermission)
            }
            #endif
            try context.save()
            return true
        } catch {
            context.rollback()
            return false
        }
    }

    #if DEBUG
    /// A frozen engine for the DEBUG samples: sends nothing, ever.
    /// `limitNote` shows that collection's note (`-debugSyncLimit <table>`).
    /// `heldTooLong` shows that collection's too-long note with a count
    /// of 2 (`-debugSyncTooLong <table>`).
    static func frozen(context: ModelContext, limitNote: SyncTable? = nil, heldTooLong: SyncTable? = nil, interestsTooLong: Bool = false) -> SyncEngine {
        let engine = SyncEngine(context: context, transport: FrozenTransport(), observesSaves: false)
        engine.isFrozen = true
        engine.limitNote = limitNote
        if let heldTooLong { engine.heldTooLong = [heldTooLong: 2] }
        engine.interestsTooLong = interestsTooLong
        return engine
    }

    private struct FrozenTransport: SyncTransport {
        func pull(_ table: SyncTable, cursor: String) async -> Result<SyncPage, SyncFailure> { .failure(.signedOut) }
        func push(_ table: SyncTable, rows: [SyncRow]) async -> Result<[String: SyncPushed], SyncFailure> { .failure(.signedOut) }
        func pullSettings() async -> Result<SyncSettingsPull, SyncFailure> { .failure(.signedOut) }
        func pushSettings(_ settings: [SyncSettingKey: SyncSetting]) async -> Result<[SyncSettingKey: SyncPushed], SyncFailure> { .failure(.signedOut) }
    }
    #endif
}

/// The words sync shows (task 237), approved by the user on 2026-11-30.
enum SyncWords {
    static func limitNote(_ table: SyncTable) -> String {
        switch table {
        case .calendarLinks: "Your account holds up to 10 calendars, so some on this iPhone aren't synced."
        case .sites: "Your account holds up to 50 sites, so some on this iPhone aren't synced."
        case .savedItems: "Your account holds up to 1,000 saved articles, so some on this iPhone aren't synced."
        case .listItems: "Your account holds up to 500 list items, so some on this iPhone aren't synced."
        // Task 252, wording approved by the user on 2026-11-30.
        case .listenLinks: "Your account holds up to 20 Listen links, so some on this iPhone aren't synced."
        }
    }

    static let ok = "OK"

    /// Rows held because some of their text is longer than the account
    /// takes (task 237 rework). Shown while any are held.
    static func tooLong(_ table: SyncTable, _ count: Int) -> String {
        let one = count == 1
        switch table {
        case .calendarLinks:
            return one ? "1 calendar has a name too long to sync. Shorten it to sync it."
                : "\(count) calendars have names too long to sync. Shorten them to sync them."
        case .sites:
            return one ? "1 site has a category too long to sync. It stays on this iPhone."
                : "\(count) sites have a category too long to sync. They stay on this iPhone."
        case .savedItems:
            return one ? "1 saved article has notes too long to sync. Shorten them to sync it."
                : "\(count) saved articles have notes too long to sync. Shorten them to sync them."
        case .listItems:
            return one ? "1 list item is too long to sync. Shorten it to sync it."
                : "\(count) list items are too long to sync. Shorten them to sync them."
        case .listenLinks:
            // Never shown: a Listen link's only text is its name, which is
            // trimmed in the pushed copy, never held (task 252). Wording
            // approved by the user on 2026-11-30 all the same.
            return one ? "1 Listen link can't be synced. It stays on this iPhone."
                : "\(count) Listen links can't be synced. They stay on this iPhone."
        }
    }

    /// The interests are held because they are longer than the account
    /// takes (task 247; wording approved by the user on 2026-11-30). Shown under them
    /// in the AI section while held.
    static let interestsTooLong = "Your interests are too long to sync. Shorten them to sync them."
}
