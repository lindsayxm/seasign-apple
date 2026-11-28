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

/// What a sync cycle changed in the store, for the models that keep rows in
/// memory (the app reloads them: `SeasignApp.wireSync`).
struct SyncChanges: Equatable, Sendable {
    var tables: Set<SyncTable> = []
    var zip = false

    var isEmpty: Bool { tables.isEmpty && !zip }
}

/// Syncs the phone's settings, calendar links, followed sites, saved
/// articles and Do/Get items with the server (task 237; the server's contract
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
/// ONE CYCLE. Settings: push what changed, pull all. Then each collection in
/// turn: push what changed (at most 100 rows and about 60 KB per push), then
/// pull from the stored cursor to the end. So a quiet cycle is 5 requests. A
/// cycle started by a change made here covers only what has something to
/// push (usually 2 requests: the push and the pull after it). Requests are
/// paced: after `unpacedRequests` in a cycle, `pace` apart; a cycle sends at
/// most `maxRequestsPerCycle`; and the engine never sends more than
/// `maxRequestsPerMinute` (30) in any minute, waiting when it would. So two
/// phones on one network stay at half the server's 120 a minute per
/// address.
///
/// FAILURES. 401: the session has ended (`onSessionEnded`, which goes to
/// `AccountModel.sessionDidEnd`). 403: paused until a purchase is linked
/// (`subscriptionLinked`) or `refusalWait` has passed. 429: nothing before
/// its wait. 503, 500, no answer: tried again after a wait doubling from
/// `firstBackoff` to `longestBackoff`; a 503 on calendar links alone does not
/// stop the other collections. 400 on a push: those rows are held (never
/// resent unchanged; a refused push is split in halves until the one row
/// the server refuses stands alone, so the others still go); on a pull: that
/// collection starts again from "0".
///
/// THE RULES the phone applies, mirroring the server's (`sync-store.ts`):
/// - A row is "synced" once the server is known to hold it (`SyncMark`),
///   "dirty" when its own time differs from the server's known time.
/// - Pushed rows are marked with the time sent, so a change made while the
///   push was out is still dirty and goes next time.
/// - A pulled row replaces the local one unless the local one is dirty and
///   later (a deletion wins a tie, two live rows of one time keep the
///   server's). A pending local deletion later than (or as late as) the
///   server's live row is kept and pushed.
/// - After every pull that ran unbroken from cursor "0" to the end (a first
///   pull, one after the server's reset, or one asked for after a stale
///   answer), a synced row the pull did not return is removed, since the
///   server dropped its deletion; a dirty or limit-held one is kept and
///   uploaded again instead. Rows never synced are uploaded, never removed.
///   The cursor is stored only once such a pull has finished, so a pull cut
///   short starts again from "0".
/// - Text is cleaned and clipped to the server's caps before it is pushed,
///   and the stored row takes the cleaned text (`SyncLocal.outgoing`).
///
/// It never logs, never touches AI search, and holds no calendar link
/// outside the rows it is passing.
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
    /// A 403 paused sync until then, or until a purchase is linked.
    @ObservationIgnored private(set) var refusedUntil: Date?
    @ObservationIgnored private var failures = 0
    /// Requests sent in the current cycle.
    @ObservationIgnored private var sentThisCycle = 0
    /// Requests sent by this engine, for tests.
    @ObservationIgnored private(set) var requestsSent = 0

    static let cursorKeyPrefix = "syncCursor."
    static let toldLimitKeyPrefix = "syncToldLimit."
    /// A limit note not yet seen (kept across launches).
    static let limitNoteKey = "syncLimitNote"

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
        guard !isFrozen, permit == .allowed, appActive else { return }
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
            await self?.sleep(.milliseconds(Int(max(seconds, 0) * 1000)))
            guard !Task.isCancelled, let self else { return }
            self.followUp = nil
            self.kick(full: full)
        }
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

    /// Forgets everything this phone knew about the server: the cursors,
    /// every row's "synced" mark and hold, and the limit notes. Local rows
    /// and pending deletions stay. Called when a session ends (sign-out, a
    /// 401, Sign in with Apple revoked, account deletion) and when a new one
    /// starts, so a later sign-in uploads everything again and a full pull
    /// can never remove a row on another account's marks.
    func forget() {
        generation += 1
        again = false
        againFull = false
        running?.cancel()
        pushTimer?.cancel()
        followUp?.cancel()
        for mark in (try? context.fetch(FetchDescriptor<SyncMark>())) ?? [] { context.delete(mark) }
        try? context.save()
        for table in SyncTable.allCases {
            defaults.removeObject(forKey: Self.cursorKeyPrefix + table.rawValue)
            defaults.removeObject(forKey: Self.toldLimitKeyPrefix + table.rawValue)
        }
        defaults.removeObject(forKey: Self.limitNoteKey)
        limitNote = nil
        retryAt = nil
        refusedUntil = nil
        failures = 0
        lastEnd = nil
    }

    /// At launch: with no session (and marks left by a session whose end
    /// was not seen through), nothing known about the server is kept.
    func forgetIfSignedOut(_ session: SessionStatus) {
        guard session == .absent else { return }
        let marks = (try? context.fetchCount(FetchDescriptor<SyncMark>())) ?? 0
        let cursors = SyncTable.allCases.contains { defaults.string(forKey: Self.cursorKeyPrefix + $0.rawValue) != nil }
        if marks > 0 || cursors { forget() }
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
        for (key, setting) in local.settings() {
            let mark = marks[MarkKey(SyncMark.settingsTable, key.rawValue)]
            if mark?.serverUpdatedAt != setting.updatedAt, mark?.holdAt != setting.updatedAt { settings = true }
        }
        var tables = Set<SyncTable>()
        for table in SyncTable.allCases {
            if (try? context.fetchCount(tombstoneDescriptor(table))) ?? 0 > 0 {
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
            if dirty.settings { try await syncSettings(gen) }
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
        let current = now()
        switch stop {
        case nil:
            lastEnd = current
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
    private func request(_ gen: Int) async throws {
        guard gen == generation, !Task.isCancelled else { throw Stop.superseded }
        guard sentThisCycle < Self.maxRequestsPerCycle else { throw Stop.cap }
        if sentThisCycle >= Self.unpacedRequests { await sleep(Self.pace) }
        while true {
            let current = now()
            recentRequests.removeAll { current.timeIntervalSince($0) >= 60 }
            guard recentRequests.count >= Self.maxRequestsPerMinute, let oldest = recentRequests.first else { break }
            await sleep(.milliseconds(Int(max(60 - current.timeIntervalSince(oldest), 0.001) * 1000)))
            guard gen == generation, !Task.isCancelled else { throw Stop.superseded }
        }
        guard gen == generation, !Task.isCancelled else { throw Stop.superseded }
        sentThisCycle += 1
        requestsSent += 1
        recentRequests.append(now())
    }

    private func checkGeneration(_ gen: Int) throws {
        guard gen == generation else { throw Stop.superseded }
    }

    // MARK: Settings

    private func syncSettings(_ gen: Int) async throws {
        let marks = marksByKey()
        let mine = local.settings()
        var outgoing: [SyncSettingKey: SyncSetting] = [:]
        for (key, setting) in mine {
            let mark = marks[MarkKey(SyncMark.settingsTable, key.rawValue)]
            if mark?.serverUpdatedAt != setting.updatedAt, mark?.holdAt != setting.updatedAt { outgoing[key] = setting }
        }
        if !outgoing.isEmpty {
            try await request(gen)
            let answer = await transport.pushSettings(outgoing)
            try checkGeneration(gen)
            switch answer {
            case .success(let outcomes):
                for (key, setting) in outgoing {
                    let mark = ensureMark(SyncMark.settingsTable, key.rawValue)
                    switch outcomes[key] {
                    case .applied?:
                        mark.serverUpdatedAt = setting.updatedAt
                        clearHold(mark)
                    case .stale?, .limitReached?:
                        hold(mark, .stale, at: setting.updatedAt)
                    case nil:
                        break
                    }
                }
            case .failure(.invalidRequest):
                for (key, setting) in outgoing { hold(ensureMark(SyncMark.settingsTable, key.rawValue), .refused, at: setting.updatedAt) }
            case .failure(let failure):
                throw Stop.failed(failure)
            }
            save()
        }

        try await request(gen)
        let pulled = await transport.pullSettings()
        try checkGeneration(gen)
        guard case .success(let theirs) = pulled else {
            if case .failure(let failure) = pulled { throw Stop.failed(failure) }
            return
        }
        let current = local.settings()
        var zipChanged = false
        for (key, setting) in theirs {
            let mark = ensureMark(SyncMark.settingsTable, key.rawValue)
            let mine = current[key]?.updatedAt ?? SyncTime.starter
            let dirty = mark.serverUpdatedAt != mine
            if dirty, mine > setting.updatedAt {
                // Ours is later: it was pushed above, or goes next time.
                continue
            }
            if current[key]?.value != setting.value || mine != setting.updatedAt {
                guard local.take(key, setting) else { continue }
                if key == .zip, current[key]?.value != setting.value { zipChanged = true }
            }
            mark.serverUpdatedAt = setting.updatedAt
            clearHold(mark)
        }
        save()
        if zipChanged { notify(SyncChanges(zip: true)) }
    }

    // MARK: Collections

    private func sync(_ table: SyncTable, _ gen: Int) async throws {
        var stale = Set<String>()
        var roomMade = false
        try await push(table, gen, &stale, &roomMade)

        // A stale answer whose newer row the pull below does not bring is
        // settled by a full pull next time (`fullPullKey`).
        let returned = try await pull(table, gen, &roomMade)
        if !stale.subtracting(returned).isEmpty {
            defaults.set("0", forKey: Self.cursorKeyPrefix + table.rawValue)
        }
        if roomMade {
            // A deletion made room on the server: rows it had none for are tried again.
            for mark in marks(table) where mark.hold == .limitReached { clearHold(mark) }
            save()
        }
    }

    private func push(_ table: SyncTable, _ gen: Int, _ stale: inout Set<String>, _ roomMade: inout Bool) async throws {
        let marks = Dictionary(marks(table).map { ($0.rowID, $0) }, uniquingKeysWith: { first, _ in first })
        let times = local.liveTimes(table)
        var rows: [SyncRow] = []
        for (id, time) in times.sorted(by: { $0.value < $1.value }) {
            let mark = marks[id]
            guard mark?.serverUpdatedAt != time, mark?.holdAt != time else { continue }
            if let row = local.outgoing(table, id: id) {
                rows.append(row)
            } else {
                hold(ensureMark(table.rawValue, id), .invalid, at: time)
            }
        }
        for tombstone in (try? context.fetch(tombstoneDescriptor(table))) ?? [] {
            if times[tombstone.rowID] != nil {
                // Followed or saved again: the live row is what holds.
                context.delete(tombstone)
                continue
            }
            rows.append(SyncRow(id: tombstone.rowID, updatedAt: SyncTime.clamped(tombstone.deletedAt), deleted: true))
        }
        // Text cleaned for the push is now what is stored: shown so at once.
        let wroteBack = local.hasChangedRows(table)
        save()
        if wroteBack { notify(SyncChanges(tables: [table])) }

        var queue = Self.batches(rows)
        while !queue.isEmpty {
            let batch = queue.removeFirst()
            try await request(gen)
            let answer = await transport.push(table, rows: batch)
            try checkGeneration(gen)
            switch answer {
            case .success(let outcomes):
                for row in batch {
                    guard let outcome = outcomes[row.id] else { continue }
                    if row.deleted {
                        // A deletion made again meanwhile (later) stays for next time.
                        for tombstone in SyncLedger.tombstones(table, row.id, in: context) where SyncTime.clamped(tombstone.deletedAt) <= row.updatedAt {
                            context.delete(tombstone)
                        }
                        if let mark = SyncLedger.mark(table.rawValue, row.id, in: context) { context.delete(mark) }
                        if outcome == .applied { roomMade = true }
                        if outcome == .stale { stale.insert(row.id) }
                    } else {
                        let mark = ensureMark(table.rawValue, row.id)
                        switch outcome {
                        case .applied:
                            mark.serverUpdatedAt = row.updatedAt
                            clearHold(mark)
                        case .stale:
                            hold(mark, .stale, at: row.updatedAt)
                            stale.insert(row.id)
                        case .limitReached:
                            hold(mark, .limitReached, at: row.updatedAt)
                            tellLimit(table)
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
                // Never sent again unchanged: a live row is held, a deletion dropped.
                for row in batch {
                    if row.deleted {
                        for tombstone in SyncLedger.tombstones(table, row.id, in: context) { context.delete(tombstone) }
                    } else {
                        hold(ensureMark(table.rawValue, row.id), .refused, at: row.updatedAt)
                    }
                }
            case .failure(let failure):
                save()
                throw Stop.failed(failure)
            }
            save()
        }
    }

    /// Pulls `table` from its cursor to the end. Returns the IDs returned.
    private func pull(_ table: SyncTable, _ gen: Int, _ roomMade: inout Bool) async throws -> Set<String> {
        let key = Self.cursorKeyPrefix + table.rawValue
        var cursor = defaults.string(forKey: key) ?? "0"
        var full = cursor == "0"
        var returned = Set<String>()
        var resets = 0
        var state = PullState(
            times: local.liveTimes(table),
            marks: Dictionary(marks(table).map { ($0.rowID, $0) }, uniquingKeysWith: { first, _ in first }),
            tombstones: Dictionary(grouping: (try? context.fetch(tombstoneDescriptor(table))) ?? [], by: \.rowID)
        )
        while true {
            try await request(gen)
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
                cursor = "0"
                full = true
                returned = []
                defaults.set("0", forKey: key)
                continue
            }
            var changed = false
            for row in page.rows {
                returned.insert(row.id)
                if apply(table, row, &state, &roomMade) { changed = true }
            }
            save()
            // Before anything is awaited again: no model holds a removed row.
            if changed { notify(SyncChanges(tables: [table])) }
            cursor = page.cursor
            // Mid-way through a full pull nothing is stored: cut short, it
            // starts again from "0", so the removal below is never skipped.
            if !full { defaults.set(cursor, forKey: key) }
            if !page.more { break }
        }
        if full {
            let dropped = dropUnreturned(table, returned)
            save()
            if dropped { notify(SyncChanges(tables: [table])) }
            defaults.set(cursor, forKey: key)
        }
        return returned
    }

    /// What a pull reads once and keeps up to date row by row.
    private struct PullState {
        var times: [String: Int]
        var marks: [String: SyncMark]
        var tombstones: [String: [SyncTombstone]]
    }

    /// Takes one pulled row by the merge rule. True when a local row changed.
    private func apply(_ table: SyncTable, _ row: SyncRow, _ state: inout PullState, _ roomMade: inout Bool) -> Bool {
        let localTime = state.times[row.id]
        let mark = state.marks[row.id]
        let dirty = localTime != nil && mark?.serverUpdatedAt != localTime
        let tombstones = state.tombstones[row.id] ?? []
        func marked() -> SyncMark {
            if let mark { return mark }
            let created = SyncMark(table: table.rawValue, rowID: row.id)
            context.insert(created)
            state.marks[row.id] = created
            return created
        }
        if row.deleted {
            roomMade = true
            for tombstone in tombstones { context.delete(tombstone) }
            state.tombstones[row.id] = nil
            if let localTime, dirty, localTime > row.updatedAt {
                // Changed here after the deletion: kept, and pushed.
                marked().serverUpdatedAt = row.updatedAt
                return false
            }
            if let mark {
                context.delete(mark)
                state.marks[row.id] = nil
            }
            guard localTime != nil else { return false }
            local.remove(table, id: row.id)
            state.times[row.id] = nil
            return true
        }
        if let pending = tombstones.map(\.deletedAt).max() {
            if SyncTime.clamped(pending) >= row.updatedAt {
                // Deleted here as late or later: the deletion holds and goes.
                return false
            }
            for tombstone in tombstones { context.delete(tombstone) }
            state.tombstones[row.id] = nil
        }
        if let localTime, dirty, localTime > row.updatedAt {
            // Changed here later: kept, and pushed.
            marked().serverUpdatedAt = row.updatedAt
            return false
        }
        if let localTime, !dirty, localTime == row.updatedAt {
            // Already as the server holds it (an echo of this phone's push).
            return false
        }
        guard local.take(table, row) else { return false }
        let taken = marked()
        taken.serverUpdatedAt = row.updatedAt
        clearHold(taken)
        state.times[row.id] = row.updatedAt
        return true
    }

    /// After a full pull: synced rows the server no longer holds go.
    private func dropUnreturned(_ table: SyncTable, _ returned: Set<String>) -> Bool {
        var changed = false
        let times = local.liveTimes(table)
        for mark in marks(table) {
            guard !returned.contains(mark.rowID) else { continue }
            guard let time = times[mark.rowID] else {
                // A mark with no row: nothing to keep.
                context.delete(mark)
                continue
            }
            guard mark.serverUpdatedAt != nil else { continue }
            if mark.serverUpdatedAt != time || mark.hold == .limitReached {
                // Changed here, or waiting for room: uploaded again as new.
                mark.serverUpdatedAt = nil
                continue
            }
            local.remove(table, id: mark.rowID)
            context.delete(mark)
            changed = true
        }
        return changed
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
        mark.holdAt = time
        mark.holdRaw = reason.rawValue
    }

    private func clearHold(_ mark: SyncMark) {
        if mark.holdAt != nil { mark.holdAt = nil }
        if mark.holdRaw != nil { mark.holdRaw = nil }
    }

    private func tombstoneDescriptor(_ table: SyncTable) -> FetchDescriptor<SyncTombstone> {
        let name = table.rawValue
        return FetchDescriptor<SyncTombstone>(predicate: #Predicate { $0.table == name })
    }

    /// Shown until the person dismisses it (kept across launches), once per
    /// collection.
    private func tellLimit(_ table: SyncTable) {
        guard !defaults.bool(forKey: Self.toldLimitKeyPrefix + table.rawValue), limitNote == nil else { return }
        defaults.set(table.rawValue, forKey: Self.limitNoteKey)
        limitNote = table
    }

    private func save() {
        guard context.hasChanges else { return }
        do {
            try context.save()
        } catch {
            context.rollback()
        }
    }

    #if DEBUG
    /// A frozen engine for the DEBUG samples: sends nothing, ever.
    /// `limitNote` shows that collection's note (`-debugSyncLimit <table>`).
    static func frozen(context: ModelContext, limitNote: SyncTable? = nil) -> SyncEngine {
        let engine = SyncEngine(context: context, transport: FrozenTransport(), observesSaves: false)
        engine.isFrozen = true
        engine.limitNote = limitNote
        return engine
    }

    private struct FrozenTransport: SyncTransport {
        func pull(_ table: SyncTable, cursor: String) async -> Result<SyncPage, SyncFailure> { .failure(.signedOut) }
        func push(_ table: SyncTable, rows: [SyncRow]) async -> Result<[String: SyncOutcome], SyncFailure> { .failure(.signedOut) }
        func pullSettings() async -> Result<[SyncSettingKey: SyncSetting], SyncFailure> { .failure(.signedOut) }
        func pushSettings(_ settings: [SyncSettingKey: SyncSetting]) async -> Result<[SyncSettingKey: SyncOutcome], SyncFailure> { .failure(.signedOut) }
    }
    #endif
}

/// The words sync shows (task 237): the implementer's draft for the user to
/// approve.
enum SyncWords {
    static func limitNote(_ table: SyncTable) -> String {
        switch table {
        case .calendarLinks: "Your account holds up to 10 calendars, so some on this iPhone aren't synced."
        case .sites: "Your account holds up to 50 sites, so some on this iPhone aren't synced."
        case .savedItems: "Your account holds up to 1,000 saved articles, so some on this iPhone aren't synced."
        case .listItems: "Your account holds up to 500 list items, so some on this iPhone aren't synced."
        }
    }

    static let ok = "OK"
}
