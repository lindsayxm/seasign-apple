import Foundation
import Observation
import Security
import SwiftData

/// AI search on the person's own key (task 258,
/// `plans/2026-12-01-free-app-own-ai-key.md`): the settings behind the pill
/// toggle, the provider (Anthropic or OpenAI), each provider's key (in the
/// Keychain only), the one-time confirmation for the chosen provider, the
/// daily cap counted on the phone, and the searches themselves. A signed-in
/// account is needed on this phone (the user's decision of 2026-12-01 that
/// settings need an account): only whether a session token is stored is
/// read here; the token is never sent with a search, and nothing a search
/// answers (a 401 `invalid_key` included) ends the session.
///
/// Rules, all enforced here and unit-tested:
/// - THE HARD RULE (Seasign never pays for AI): a `POST /v1/discover`
///   request is sent only when signed in, with a provider chosen on this
///   phone, that provider's key read from the Keychain just before the
///   send, and the person's one-time confirmation for that provider
///   (`AIRule.maySend`, asked again through `SearchGate`). The session is
///   read from the Keychain just before the send too. The key goes in `X-LLM-Key` and
///   nowhere else; this model never keeps it in a property, and it is never
///   written to SwiftData, `UserDefaults` or a sync payload.
/// - The stored choice (`mode`) is never rewritten because the session,
///   the key, the provider or the confirmation is missing here: the mode syncs (task
///   247), and writing Use My List here would turn AI search off on the
///   person's other phones. While AI search cannot run here the pill shows
///   Use My List (`shownMode`), AI-found items are hidden (`isActive`), and
///   the AI section says what to do (`AISetUpHereNotice`). Only an empty
///   interest list moves the stored choice back, as before.
/// - With Use My List selected no request is ever made (`SearchGate`), and
///   AI-found items are hidden (`FeedModel.showsAI`).
/// - Turning AI search on with a provider the first time asks for the
///   confirmation (`AISharingNotice`, naming the provider); choosing the
///   other provider while AI search is on asks again for that one. Nothing
///   is stored until it is given (`confirmSharing(for:)`). Declining stores
///   nothing.
/// - A search is counted when it is sent, before the request leaves, in the
///   same main-actor turn as the check, so two refreshes that race can never
///   pass the cap. Only an answer that proves nothing was billed gives the
///   search back: 400 `invalid_request`, 401 `invalid_key`, and Seasign's own
///   rate limit (429 with `Retry-After`). A 429 without `Retry-After` is the
///   provider's limit and stays counted.
/// - Automatic searches (launch, return to the foreground) run only while
///   the scene is active (`setAppActive`), are spaced at least 24 h / cap
///   apart (`aiLastSentAt`, stored), and wait for `nextSearchAt` (stored,
///   task 238): Seasign's `Retry-After`, or after a "try later" failure a
///   wait of 15 minutes that doubles with each failure in a row up to 6
///   hours. After a 400 none is sent until the parsed interests change or a
///   search succeeds. "Search now" waits for none of these, never the cap.
/// - After 401 `invalid_key` automatic searches stop until the key or the
///   provider changes, or a search (Search now) succeeds. A 401 is the provider refusing the key: it has
///   nothing to do with the Seasign account and never ends its session.
/// - "No key" and "the Keychain could not be read" are kept apart
///   (`KeyStatus`): an unreadable Keychain (before the first unlock after a
///   restart) sends nothing and never asks for the key again; it is read
///   again on every search attempt, when the app becomes active and when
///   Settings opens.
@MainActor
@Observable
final class AISearchModel {
    /// Why a key typed in Settings was not saved or removed. Fixed text.
    enum KeyProblem: Error, Equatable {
        case invalidShape
        case notSaved
        case notRemoved

        var message: String {
            switch self {
            case .invalidShape:
                "That doesn't look like an API key. Keys are \(APIKey.minLength) to \(APIKey.maxLength) characters with no spaces."
            case .notSaved:
                "The key couldn't be saved on this phone. Try again."
            case .notRemoved:
                "The key couldn't be removed from this phone. Try again."
            }
        }
    }

    /// What the last search that came back found.
    struct LastSearch: Equatable {
        var at: Date
        var found: Int
    }

    private(set) var mode: AIMode = .myList
    /// The provider chosen on this phone; nil until one is.
    private(set) var provider: AIKeyProvider?
    /// The interests as typed.
    private(set) var interestsText = ""
    private(set) var dailyCap = DailyCap.default
    /// What the Keychain last said about the chosen provider's key. The key
    /// itself is never held here.
    private(set) var keyStatus: KeyStatus = .missing
    /// The Keychain holds a key for the chosen provider (and could be read).
    var hasKey: Bool { keyStatus == .saved }
    /// What the Keychain last said about the session token. The token
    /// itself is never held here.
    private(set) var sessionStatus: SessionStatus = .unknown
    /// The providers the person confirmed on this phone.
    private(set) var confirmedProviders: Set<AIKeyProvider> = []
    /// The provider refused the key; automatic searches are stopped.
    private(set) var keyRefused = false
    /// How the last search went wrong, for Settings only.
    private(set) var problem: AISearchProblem?
    private(set) var isSearching = false
    private(set) var lastSearch: LastSearch?
    /// Searches sent per day (`SearchDay.key`).
    private(set) var counts: [String: Int] = [:]
    /// When the next automatic search may be sent besides the spacing
    /// (stored in `Settings.aiNextSearchAt`).
    private(set) var nextSearchAt: Date?
    /// A 400 came back: no automatic search until the interests change or a
    /// search succeeds (stored).
    private(set) var invalidRequestHold = false
    /// "Try later" failures in a row since the last success (memory only).
    @ObservationIgnored private(set) var failuresInARow = 0
    /// The scene is active (Today says so). Automatic searches run only
    /// then; false until told, so a background launch never searches.
    @ObservationIgnored private(set) var isAppActive = false

    @ObservationIgnored private let api: SeasignAPI
    @ObservationIgnored private let context: ModelContext
    @ObservationIgnored private let keyStore: any APIKeyStore
    @ObservationIgnored private let sessionStore: any SessionTokenStore
    @ObservationIgnored private let feed: FeedModel
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let zone: () -> TimeZone
    @ObservationIgnored private let commit: (ModelContext) throws -> Void
    /// Changes whenever the key or provider does, so a 401 for an old key
    /// does not stop searches with the new one.
    @ObservationIgnored private var keyGeneration = 0
    /// Set for the DEBUG sample: nothing is ever sent.
    @ObservationIgnored private var isFrozen = false
    #if DEBUG
    /// DEBUG sample only (`-debugAIConfirmation YES`): Settings shows the
    /// one-time confirmation as soon as the AI section appears.
    @ObservationIgnored private(set) var debugShowsConfirmation = false
    #endif

    init(
        api: SeasignAPI = SeasignAPI(),
        context: ModelContext,
        keyStore: any APIKeyStore = KeychainKeyStore(),
        sessionStore: any SessionTokenStore = SessionTokenStores.app,
        feed: FeedModel,
        now: @escaping @Sendable () -> Date = { Date() },
        zone: @escaping () -> TimeZone = { .autoupdatingCurrent },
        commit: @escaping (ModelContext) throws -> Void = { try $0.save() }
    ) {
        self.api = api
        self.context = context
        self.keyStore = keyStore
        self.sessionStore = sessionStore
        self.feed = feed
        self.now = now
        self.zone = zone
        self.commit = commit
        let settings = settingsRow()
        mode = settings.aiModeRaw.flatMap(AIMode.init(rawValue:)) ?? .myList
        provider = AIKeyProvider(stored: settings.aiProviderRaw)
        interestsText = settings.aiInterestsText ?? ""
        dailyCap = DailyCap.clamp(settings.aiDailyCap)
        confirmedProviders = Self.parseConfirmed(settings.aiConfirmedProvidersRaw)
        keyRefused = settings.aiKeyRefused ?? false
        problem = settings.aiLastProblemRaw.flatMap(AISearchProblem.init(rawValue:))
        nextSearchAt = Self.restoredWait(settings.aiNextSearchAt, now: now())
        invalidRequestHold = settings.aiInvalidRequestHold ?? false
        if mode == .aiSearch, interests.isEmpty {
            mode = .myList
            write { $0.aiModeRaw = AIMode.myList.rawValue }
        }
        readSession()
        _ = readKey()
        reloadCounts()
        updateVisibility()
    }

    // MARK: Waits

    static let firstRetryWait: TimeInterval = 15 * 60
    static let longestRetryWait: TimeInterval = 6 * 60 * 60
    /// A stored wait further ahead than this is not believed (the clock was
    /// changed): the longest this build stores is `longestRetryWait`.
    static let longestStoredWait: TimeInterval = longestRetryWait

    /// The wait after `failures` "try later" failures in a row: 15 minutes,
    /// then 30, 1 hour, 2, 4, and 6 hours from then on.
    static func retryWait(afterFailures failures: Int) -> TimeInterval {
        let doublings = min(max(failures, 1) - 1, 10)
        return min(firstRetryWait * Double(1 << doublings), longestRetryWait)
    }

    /// The stored wait, when it is still ahead and believable.
    static func restoredWait(_ stored: Date?, now: Date) -> Date? {
        guard let stored, stored > now, stored.timeIntervalSince(now) <= longestStoredWait else { return nil }
        return stored
    }

    /// The comma-joined providers of `Settings.aiConfirmedProvidersRaw`;
    /// anything else in it is ignored.
    static func parseConfirmed(_ raw: String?) -> Set<AIKeyProvider> {
        guard let raw else { return [] }
        return Set(raw.split(separator: ",").compactMap { AIKeyProvider(stored: String($0)) })
    }

    static func confirmedRaw(_ providers: Set<AIKeyProvider>) -> String? {
        guard !providers.isEmpty else { return nil }
        return providers.map(\.rawValue).sorted().joined(separator: ",")
    }

    // MARK: Reading

    var parsedInterests: InterestList.Parsed {
        InterestList.parse(interestsText)
    }

    var interests: [String] {
        parsedInterests.interests
    }

    /// The person confirmed the chosen provider on this phone.
    var confirmed: Bool {
        provider.map(confirmedProviders.contains) ?? false
    }

    var precondition: AIPrecondition {
        AIPrecondition(session: sessionStatus, provider: provider, key: keyStatus, interests: interests)
    }

    /// AI search is on and can run here: signed in, the stored choice on Let
    /// AI Search, a provider chosen, its key in the Keychain, confirmed for it, and an
    /// interest set. AI-found items show only while this is true
    /// (`FeedModel.showsAI`).
    var isActive: Bool {
        mode == .aiSearch && confirmed && precondition == .ready
    }

    /// What the pill shows: Let AI Search only while it can run here; the
    /// stored choice is kept for when it can.
    var shownMode: AIMode {
        isActive ? .aiSearch : .myList
    }

    /// Moving the pill to Let AI Search shows the one-time confirmation:
    /// only while it is not given for the chosen provider and AI search
    /// could turn on straight after (a key and an interest set).
    var asksConfirmationToTurnOn: Bool {
        provider != nil && !confirmed && precondition == .ready
    }

    /// Choosing `other` while AI search is on here asks the confirmation for
    /// it first, unless it was given before.
    func asksConfirmationToSwitch(to other: AIKeyProvider) -> Bool {
        isActive && other != provider && !confirmedProviders.contains(other)
    }

    /// The line saying what to do on this phone when the stored choice is
    /// Let AI Search but AI search cannot run here. Read only by the AI
    /// section; nothing that decides a search reads it.
    var setUpHereLine: String? {
        AISetUpHereNotice.line(storedMode: mode, interests: interests, confirmed: confirmed, precondition: precondition)
    }

    /// The day searches are counted on now, in the time zone `zone` gives.
    var today: String {
        SearchDay.key(now(), timeZone: zone())
    }

    var usedToday: Int {
        counts[today] ?? 0
    }

    var capReached: Bool {
        usedToday >= dailyCap
    }

    /// "2 of 3 searches used today".
    var usageLine: String {
        DailyCap.usage(used: usedToday, cap: dailyCap)
    }

    /// What the last search that came back found.
    var resultLine: String? {
        guard let lastSearch else { return nil }
        return lastSearch.found == 1 ? "The last search found 1 article." : "The last search found \(lastSearch.found) articles."
    }

    /// Whether "Search now" can be tapped.
    var canSearchNow: Bool {
        gate(now: now()).decide(.manual, now: now()) == .send
    }

    // MARK: Changing settings

    /// Moves the pill (the person's tap). A tap on the side already shown
    /// stores nothing, so a phone that shows Use My List only because its
    /// key is missing never writes over the choice synced from another
    /// phone. Let AI Search is refused (false, nothing stored) until the
    /// provider is confirmed and a key and an interest are set;
    /// `precondition.message` says why.
    @discardableResult
    func setMode(_ newMode: AIMode) -> Bool {
        guard newMode != shownMode else { return true }
        if newMode == .aiSearch {
            guard confirmed, precondition == .ready else { return false }
        }
        store(mode: newMode)
        return true
    }

    /// The person confirmed the notice for `chosen`: it becomes the provider
    /// (if it was not), the confirmation is stored, and AI search is turned
    /// on when it can be. Returns false, storing no confirmation, if the
    /// store could not be written; AI search and the provider then stay as
    /// they were.
    @discardableResult
    func confirmSharing(for chosen: AIKeyProvider) -> Bool {
        if !confirmedProviders.contains(chosen) {
            var next = confirmedProviders
            next.insert(chosen)
            // The provider and its confirmation are saved together, before
            // anything in memory changes (task 260, from task 258's review):
            // a save that fails leaves both as they were.
            let row = settingsRow()
            row.aiConfirmedProvidersRaw = Self.confirmedRaw(next)
            if chosen != provider {
                row.aiProviderRaw = chosen.rawValue
                row.aiKeyRefused = nil
            }
            do {
                try commit(context)
            } catch {
                context.rollback()
                updateVisibility()
                return false
            }
            confirmedProviders = next
        }
        // Saved above when it was not confirmed yet; memory follows now.
        if chosen != provider { setProvider(chosen) }
        if mode == .aiSearch {
            // Already chosen (another provider before, or from sync): it now
            // runs here if it can.
            updateVisibility()
            return true
        }
        return setMode(.aiSearch)
    }

    /// Stores the choice. Used by the pill and by the rule that takes AI
    /// search off when no interest is left; never because of the key, the
    /// provider or the confirmation. Stamped with its change time, which
    /// sync's merge reads (task 247: the later change wins on every phone).
    private func store(mode newMode: AIMode) {
        guard newMode != mode else {
            updateVisibility()
            return
        }
        mode = newMode
        let at = now()
        write {
            $0.aiModeRaw = newMode.rawValue
            $0.aiModeChangedAt = at
        }
        updateVisibility()
    }

    /// Chooses the provider whose key AI search runs on. Stored on this
    /// phone only. Its own key is read; a refusal of the other provider's
    /// key no longer stops automatic searches.
    func setProvider(_ newProvider: AIKeyProvider) {
        guard newProvider != provider else { return }
        provider = newProvider
        keyGeneration += 1
        keyRefused = false
        if problem == .invalidKey { problem = nil }
        write {
            $0.aiProviderRaw = newProvider.rawValue
            $0.aiKeyRefused = nil
            $0.aiLastProblemRaw = self.problem?.rawValue
        }
        _ = readKey()
    }

    /// Stores the interests as typed, stamped with their change time (task
    /// 247, for sync). With none left, the toggle goes back to Use My List
    /// and AI-found items are hidden.
    func setInterests(_ text: String) {
        guard text != interestsText else { return }
        let before = interests
        interestsText = text
        let at = now()
        write {
            $0.aiInterestsText = text
            $0.aiInterestsChangedAt = at
        }
        // After a 400, automatic searches wait for other interests: the
        // parsed list, so a space or a comma typed changes nothing.
        if invalidRequestHold, interests != before {
            setInvalidRequestHold(false)
        }
        if mode == .aiSearch, interests.isEmpty {
            store(mode: .myList)
        }
        updateVisibility()
    }

    func setDailyCap(_ value: Int) {
        let clamped = DailyCap.clamp(value)
        guard clamped != dailyCap else { return }
        dailyCap = clamped
        write { $0.aiDailyCap = clamped }
    }

    /// Sync took the AI mode or the interests from the account into the
    /// store (task 247; `SyncChanges.ai`, through `SeasignApp.wireSync`):
    /// memory follows the row, so the setters above decide from what is
    /// stored. Only the choice and the text are read here. THE HARD RULE:
    /// nothing is sent or started, and the provider, the key and the
    /// confirmation (this phone's own, never synced) do not change: whether
    /// AI search runs is still `isActive`, and before every search
    /// `AIRule.maySend` on a fresh Keychain read. Let AI Search with no
    /// interest reads as Use My List, as at launch (written back the same
    /// way, with no change time: not the person's change, so it is never
    /// pushed over another phone's choice).
    func reloadFromStore() {
        let settings = settingsRow()
        let before = interests
        interestsText = settings.aiInterestsText ?? ""
        // After a 400, automatic searches wait for other interests: these are.
        if invalidRequestHold, interests != before { setInvalidRequestHold(false) }
        mode = settings.aiModeRaw.flatMap(AIMode.init(rawValue:)) ?? .myList
        if mode == .aiSearch, interests.isEmpty {
            mode = .myList
            write { $0.aiModeRaw = AIMode.myList.rawValue }
        }
        updateVisibility()
    }

    // MARK: The key

    /// Saves a key typed or pasted in Settings into the Keychain, as the
    /// chosen provider's. Throws a `KeyProblem`; the error never holds the
    /// key. The stored choice is not changed.
    func saveKey(_ typed: String) throws(KeyProblem) {
        guard let provider else { throw .notSaved }
        guard let key = APIKey(typed: typed) else { throw .invalidShape }
        do {
            try keyStore.save(key, for: provider)
        } catch {
            throw .notSaved
        }
        keyStatus = .saved
        keyGeneration += 1
        keyRefused = false
        if problem == .invalidKey || problem == .keyUnreadable { problem = nil }
        write {
            $0.aiKeyRefused = nil
            $0.aiLastProblemRaw = self.problem?.rawValue
        }
        updateVisibility()
    }

    /// Removes the chosen provider's key from the Keychain. AI search stops
    /// on this phone and AI-found items are hidden; a saved AI-found article
    /// stays saved. The stored choice is not changed (it syncs), so the
    /// person's other phones keep theirs.
    func removeKey() throws(KeyProblem) {
        guard let provider else { return }
        do {
            try keyStore.delete(provider)
        } catch {
            throw .notRemoved
        }
        keyStatus = .missing
        keyGeneration += 1
        keyRefused = false
        problem = nil
        write {
            $0.aiKeyRefused = nil
            $0.aiLastProblemRaw = nil
        }
        updateVisibility()
    }

    // MARK: The session

    /// Asks the Keychain again whether a session token is stored. Called
    /// after every change to the account's session, when the app becomes
    /// active and when Settings opens, so a Keychain that could not be read
    /// at launch is noticed once it can.
    func refreshSessionStatus() {
        readSession()
    }

    private func readSession() {
        let status: SessionStatus
        do {
            status = try sessionStore.read() == nil ? .absent : .present
        } catch {
            status = .unknown
        }
        if status != sessionStatus { sessionStatus = status }
        updateVisibility()
    }

    // MARK: Reading the key

    /// Asks the Keychain again whether a key is stored. Called when the app
    /// becomes active and when Settings opens, so a Keychain that could not
    /// be read at launch (the phone not yet unlocked) is noticed once it can.
    func refreshKeyStatus() {
        _ = readKey()
    }

    /// Reads the chosen provider's key and records what the Keychain said.
    /// Returns the key for the caller's local use only. A key found clears
    /// an unreadable-key problem; a read that fails marks the status
    /// unknown and records the problem (AI-found items are hidden while it
    /// is unknown). Never changes the stored choice.
    private func readKey() -> APIKey? {
        guard let provider else {
            keyStatus = .missing
            updateVisibility()
            return nil
        }
        let key: APIKey?
        do {
            key = try keyStore.read(provider)
        } catch {
            keyStatus = .unknown
            setProblem(.keyUnreadable)
            updateVisibility()
            return nil
        }
        keyStatus = key == nil ? .missing : .saved
        if problem == .keyUnreadable { setProblem(nil) }
        updateVisibility()
        return key
    }

    // MARK: Searching

    /// Today's scene phase (`TodayView`): automatic searches run only while
    /// it is active.
    func setAppActive(_ active: Bool) {
        isAppActive = active
    }

    /// Called with each feed refresh (launch, return to the foreground).
    /// Sends a search only while the scene is active and `SearchGate` allows
    /// an automatic one.
    func refreshIfDue() async {
        guard isAppActive else { return }
        await run(.automatic)
    }

    /// "Search now" in Settings: ignores the spacing and the waits, never
    /// the cap.
    func searchNow() async {
        await run(.manual)
    }

    private func gate(now: Date) -> SearchGate {
        SearchGate(
            session: sessionStatus,
            provider: provider,
            key: keyStatus,
            confirmed: confirmed,
            mode: mode,
            interests: interests,
            cap: dailyCap,
            usedToday: counts[SearchDay.key(now, timeZone: zone())] ?? 0,
            lastSentAt: settingsRow().aiLastSentAt,
            keyRefused: keyRefused,
            isSearching: isSearching,
            heldAfterInvalidRequest: invalidRequestHold,
            notBefore: nextSearchAt
        )
    }

    private func run(_ trigger: SearchGate.Trigger) async {
        // With Use My List chosen, or nothing confirmed, there is nothing to
        // check: the gate would refuse it anyway.
        guard !isFrozen, mode == .aiSearch, confirmed else { return }
        if trigger == .automatic, !isAppActive { return }
        // From here to the request everything is synchronous on the main
        // actor: the check, the count and `isSearching` change together, so
        // a second call that arrives meanwhile sees them and is dropped. No
        // `await` may be added before `isSearching = true`.
        let current = now()
        let timeZone = zone()
        let day = SearchDay.key(current, timeZone: timeZone)
        // The Keychain is asked now, so the gate sees what it says now: a
        // sign-out or a key removed since launch sends nothing, and a
        // session or key that cannot be read now sends nothing.
        readSession()
        let stored = readKey()
        guard let provider,
              AIRule.maySend(session: sessionStatus, provider: provider, key: keyStatus, confirmed: confirmed),
              gate(now: current).decide(trigger, now: current) == .send,
              let key = stored
        else { return }
        guard charge(day: day, at: current) else {
            setProblem(.countNotSaved)
            return
        }
        isSearching = true
        defer { isSearching = false }

        let generation = keyGeneration
        do {
            let answer = try await api.discover(
                key: key,
                provider: provider,
                interests: interests,
                timezone: SearchDay.ianaName(timeZone)
            )
            // Labelled with the provider this phone asked.
            feed.applyDiscovered(answer, provider: provider.provider)
            lastSearch = LastSearch(at: now(), found: answer.items.count)
            failuresInARow = 0
            if keyRefused {
                // The key works after all (Search now tried it).
                keyRefused = false
                write { $0.aiKeyRefused = nil }
            }
            setInvalidRequestHold(false)
            setProblem(nil)
        } catch {
            let failure = (error as? SeasignAPI.DiscoverFailure) ?? .unavailable
            let shown = AISearchProblem(failure)
            if shown.refundsSearch {
                refund(day: day)
            }
            if case .limitedByServer(let seconds) = failure {
                extendWait(to: now().addingTimeInterval(TimeInterval(seconds)))
            }
            if shown.waitsToRetry {
                failuresInARow += 1
                extendWait(to: now().addingTimeInterval(Self.retryWait(afterFailures: failuresInARow)))
            }
            if shown.stopsAutomaticSearch, generation == keyGeneration {
                keyRefused = true
                write { $0.aiKeyRefused = true }
            }
            if failure == .invalidRequest {
                // The same interests would be refused again.
                setInvalidRequestHold(true)
            }
            setProblem(shown)
        }
        updateVisibility()
    }

    // MARK: Store

    private func settingsRow() -> Settings {
        SkyStore(context: context).settings()
    }

    /// Changes the settings row and saves; on failure the change is rolled
    /// back so memory and the store agree on the next launch.
    private func write(_ change: (Settings) -> Void) {
        change(settingsRow())
        do {
            try commit(context)
        } catch {
            context.rollback()
        }
    }

    private func setProblem(_ value: AISearchProblem?) {
        guard value != problem else { return }
        problem = value
        write { $0.aiLastProblemRaw = value?.rawValue }
    }

    /// Moves the wait later, never earlier, and keeps it.
    private func extendWait(to date: Date) {
        let value = max(nextSearchAt ?? date, date)
        guard value != nextSearchAt else { return }
        nextSearchAt = value
        write { $0.aiNextSearchAt = value }
    }

    private func setInvalidRequestHold(_ value: Bool) {
        guard value != invalidRequestHold else { return }
        invalidRequestHold = value
        write { $0.aiInvalidRequestHold = value ? true : nil }
    }

    /// Counts one search on `day` and records when it was sent, before the
    /// request leaves. Returns false, sending nothing, if that cannot be written.
    private func charge(day: String, at date: Date) -> Bool {
        let rows = countRows(day: day)
        if let row = rows.first {
            row.count += 1
        } else {
            context.insert(SearchCount(day: day, count: 1))
        }
        settingsRow().aiLastSentAt = date
        // Days more than a week old are no longer needed.
        let oldest = SearchDay.key(date.addingTimeInterval(-8 * 86_400), timeZone: zone())
        for row in allCountRows() where row.day < oldest {
            context.delete(row)
        }
        do {
            try commit(context)
        } catch {
            context.rollback()
            reloadCounts()
            return false
        }
        reloadCounts()
        return true
    }

    /// Gives back a search counted on `day` (the day it was charged to, even
    /// if midnight has passed since).
    private func refund(day: String) {
        guard let row = countRows(day: day).first(where: { $0.count > 0 }) else { return }
        row.count -= 1
        do {
            try commit(context)
        } catch {
            context.rollback()
        }
        reloadCounts()
    }

    private func countRows(day: String) -> [SearchCount] {
        let descriptor = FetchDescriptor<SearchCount>(predicate: #Predicate { $0.day == day })
        return (try? context.fetch(descriptor)) ?? []
    }

    private func allCountRows() -> [SearchCount] {
        (try? context.fetch(FetchDescriptor<SearchCount>())) ?? []
    }

    /// Rows for the same day are summed, in case one was ever written twice.
    private func reloadCounts() {
        var fresh: [String: Int] = [:]
        for row in allCountRows() {
            fresh[row.day, default: 0] += row.count
        }
        if fresh != counts { counts = fresh }
    }

    private func updateVisibility() {
        let visible = isActive
        if feed.showsAI != visible { feed.showsAI = visible }
    }
}

#if DEBUG
extension AISearchModel {
    /// The obviously fake key the DEBUG sample and the tests use. It is never
    /// sent anywhere: the sample sends nothing.
    nonisolated static let sampleKey = "test-key-not-real-0000"

    /// Debug-only (`-debugAI YES`): AI search configured and on with
    /// Anthropic, signed in with a fake session token and a fake key held
    /// in memory, confirmed, three interests, and
    /// two of three searches used today, written into `context` (an
    /// in-memory store, see `SeasignApp`). Nothing is sent, and neither the
    /// user's store nor the real Keychain is touched. The AI-found items
    /// themselves come from `FeedModel.addSampleAIItems`.
    /// `asksConfirmation` (`-debugAIConfirmation YES`): not confirmed yet,
    /// on Use My List, and Settings shows the confirmation when the AI
    /// section appears. `fromOtherPhone` (`-debugAIFromOtherPhone YES`): Let
    /// AI Search stored as if pulled from another phone, with no provider,
    /// no key and no confirmation here, so the AI section shows
    /// `AISetUpHereNotice`. `keyUnreadable` (`-debugAIKeyUnreadable YES`):
    /// the in-memory key store will not answer, as a locked Keychain would.
    static func sample(
        feed: FeedModel,
        context: ModelContext,
        now: Date = Date(),
        asksConfirmation: Bool = false,
        fromOtherPhone: Bool = false,
        keyUnreadable: Bool = false
    ) -> AISearchModel {
        let asksConfirmation = asksConfirmation && !fromOtherPhone
        let settings = SkyStore(context: context).settings()
        settings.aiModeRaw = (asksConfirmation ? AIMode.myList : .aiSearch).rawValue
        settings.aiProviderRaw = fromOtherPhone ? nil : AIKeyProvider.anthropic.rawValue
        settings.aiInterestsText = "tide pools, new telescopes, lake ice"
        settings.aiDailyCap = 3
        settings.aiConfirmedProvidersRaw = asksConfirmation || fromOtherPhone ? nil : AIKeyProvider.anthropic.rawValue
        if !asksConfirmation, !fromOtherPhone {
            settings.aiLastSentAt = now.addingTimeInterval(-2 * 3600)
            context.insert(SearchCount(day: SearchDay.key(now, timeZone: .autoupdatingCurrent), count: 2))
        }
        try? context.save()
        let keys = InMemoryKeyStore(fromOtherPhone ? [:] : [.anthropic: APIKey(typed: sampleKey)!])
        let model = AISearchModel(
            context: context,
            keyStore: keys,
            sessionStore: InMemorySessionTokenStore(.sample),
            feed: feed,
            now: { Date() }
        )
        model.isFrozen = true
        model.debugShowsConfirmation = asksConfirmation
        if !asksConfirmation, !fromOtherPhone {
            model.lastSearch = LastSearch(at: now.addingTimeInterval(-2 * 3600), found: 3)
        }
        if keyUnreadable {
            keys.setFailure(KeychainFailure(status: errSecInteractionNotAllowed))
            model.refreshKeyStatus()
        }
        return model
    }

    /// Debug-only: what `-debugAI` uses when its sample could not be built.
    /// An empty `InMemoryKeyStore` and a fake session in memory, never the
    /// real Keychain, and frozen, so nothing is ever sent.
    static func debugFallback(feed: FeedModel, context: ModelContext) -> AISearchModel {
        let model = AISearchModel(
            context: context,
            keyStore: InMemoryKeyStore(),
            sessionStore: InMemorySessionTokenStore(.sample),
            feed: feed
        )
        model.isFrozen = true
        return model
    }

    /// For the tests: whether this model sends nothing and keeps its keys
    /// and session in memory.
    var isDebugFrozenInMemory: Bool {
        isFrozen && keyStore is InMemoryKeyStore && sessionStore is InMemorySessionTokenStore
    }
}
#endif
