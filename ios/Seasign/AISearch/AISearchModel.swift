import Foundation
import Observation
import Security
import SwiftData

/// AI search: the settings behind the pill toggle, the one-time confirmation
/// that interests go to Anthropic, and the searches themselves. Since task
/// 230 a search runs on Seasign's own Claude key behind the person's session,
/// and the server allows one per account per UTC day; the phone has no key,
/// no provider choice, no cap and no spacing of its own.
///
/// Rules, all enforced here and unit-tested:
/// - THE HARD RULE: a `POST /v1/discover` request is sent only when the
///   subscription is active on the AI tier, a session token is stored, and
///   the person has confirmed once (`AIRule.maySend`, asked through
///   `SearchGate`). Before every search the subscription is read again
///   (`SubscriptionSource.refresh`) and the Keychain is asked for the token,
///   and those answers decide. The stored choice (`mode`) is never
///   rewritten because of the subscription or the sign-in: while either is
///   missing the toggle shows Use My List (`shownMode`) and cannot be moved.
/// - With Use My List selected no request is ever made (`SearchGate`), and
///   AI-found items are hidden (`FeedModel.showsAI`).
/// - Turning AI search on the first time asks for the confirmation
///   (`AISharingNotice`); `setMode(.aiSearch)` stores nothing until it is
///   given (`confirmSharing`). Declining stores nothing.
/// - One search at a time: the check and `isSearching` change in the same
///   main-actor turn, so two refreshes that race send once.
/// - Automatic searches (launch, return to the foreground) run only while
///   the scene is active (`setAppActive`, from Today; false until it says
///   so, so a background launch for a push never searches), and wait for
///   `nextSearchAt`, an instant the server's answers give: the next UTC day
///   after a result (new or kept) or a search that used the day (since
///   task 243 any search that reached Anthropic does: 502, 504, and a 500
///   that may have; task 246), or the `Retry-After` of a 429. No answer
///   shortens it. It is kept in the store (`Settings.aiNextSearchAt`, task
///   238): every request costs the server a session read, the AI gate
///   (which may ask Apple) and a database write, so a relaunch on the same
///   UTC day sends nothing. One exception (task 246): a 429
///   `daily_limit_reached` while this phone does not know how the day's
///   search went (it lost the answer, or another phone sent it) may be a
///   search still finishing on the server, whose result the server then
///   answers as kept; the wait is then `firstRetryWait` and one more
///   automatic request asks for it (`keptMayCome`). "Search now" does not
///   wait: the server answers the kept result or the daily limit.
/// - "Try later" failures (503, no network or an unreadable answer) are
///   never a lapse. Automatic searches then wait `retryWait`:
///   15 minutes after the first failure in a row, doubling to at most 6
///   hours, in memory only (`retryAt`), cleared by a success. After a 400
///   no automatic search is sent until the parsed interests change or a
///   search succeeds (`Settings.aiInvalidRequestHold`).
/// - 401: the session has ended; the token is deleted (signed out). If the
///   Keychain will not delete it, the token is treated as gone anyway
///   (`sessionRefused`) until the Keychain reads empty, so nothing is sent
///   on every trigger.
///   403: the server refused AI for this account; AI-found items are hidden
///   and automatic searches stop. Kept in the store
///   (`Settings.aiServerRefusalRaw`), so a relaunch does not show AI as on,
///   but only until the next UTC day after the refused request (task 238
///   rework; one automatic attempt then asks the server again); also
///   cleared, with its problem line, by a search that succeeds (Search now
///   may always try) or by
///   a subscription read that answers anything but Subscribed on the AI
///   tier (free, lapsed, the 2.99 tier; the hard rule stops AI then
///   anyway), so a renewal or an upgrade that follows, in this run or a
///   later one, is not locked out by an old refusal. A read that says the
///   AI tier clears nothing: the 403 came while the phone said so. Since
///   task 239 also cleared by a new sign-in and by a subscription link the
///   server answers active on the AI tier (`forgetServerRefusal`, from the
///   account): that only forgets the refusal; the four checks above and
///   the server still decide every search.
@MainActor
@Observable
final class AISearchModel {
    /// What the last search that came back found.
    struct LastSearch: Equatable {
        var at: Date
        var found: Int
        /// The server answered the day's earlier search again.
        var kept: Bool
    }

    private(set) var mode: AIMode = .myList
    /// The interests as typed.
    private(set) var interestsText = ""
    /// What the Keychain last said about the session token. The token itself
    /// is never held here.
    private(set) var sessionStatus: SessionStatus = .unknown
    /// The person confirmed that AI search sends their interests to Anthropic.
    private(set) var confirmed = false
    /// How the last search went wrong, for Settings only.
    private(set) var problem: AISearchProblem?
    private(set) var isSearching = false
    /// A search attempt is reading the subscription before it decides. A
    /// second attempt meanwhile (a second tap on Search now) is dropped, so
    /// it can never send twice.
    private(set) var isCheckingSubscription = false
    private(set) var lastSearch: LastSearch?
    /// When the next automatic search may be sent, from the server's
    /// answers (kept in the store, `Settings.aiNextSearchAt`).
    private(set) var nextSearchAt: Date?
    /// After a "try later" failure, automatic searches wait until then
    /// (memory only; `retryWait`).
    private(set) var retryAt: Date?
    /// "Try later" failures in a row since the last success (memory only).
    @ObservationIgnored private(set) var failuresInARow = 0
    /// The server refused AI search for this account (403) and nothing has
    /// cleared it since (kept in the store). While set, AI is off on this
    /// phone.
    private(set) var serverRefusal: AISearchProblem?
    /// When the refusal lapses: the next UTC day after the refused request
    /// (kept with it). Nil: not known (an earlier build's), so it lapses now.
    @ObservationIgnored private(set) var serverRefusalUntil: Date?
    /// A 400 came back: no automatic search until the interests change or a
    /// search succeeds (kept in the store).
    private(set) var invalidRequestHold = false
    /// The scene is active (Today says so). Automatic searches run only
    /// then; false until told, so a background launch never searches.
    @ObservationIgnored private(set) var isAppActive = false
    /// The server answered 401 to the token the Keychain still holds (its
    /// deletion failed): it counts as no session until the Keychain reads
    /// empty. Memory only.
    @ObservationIgnored private(set) var sessionRefused = false

    /// Called after a 401 has removed the session token (task 14: the
    /// account's `sessionDidEnd`).
    @ObservationIgnored var sessionEnded: (@MainActor () -> Void)?
    @ObservationIgnored private let api: SeasignAPI
    @ObservationIgnored private let context: ModelContext
    @ObservationIgnored private let sessionStore: any SessionTokenStore
    @ObservationIgnored private let feed: FeedModel
    /// What the hard rule reads. No default: every caller says which.
    @ObservationIgnored private let subscription: any SubscriptionSource
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let zone: () -> TimeZone
    @ObservationIgnored private let commit: (ModelContext) throws -> Void
    /// Set for the DEBUG sample: nothing is ever sent.
    @ObservationIgnored private var isFrozen = false
    #if DEBUG
    /// DEBUG sample only (`-debugAIConfirmation YES`): Settings shows the
    /// one-time confirmation as soon as the AI section appears.
    @ObservationIgnored private(set) var debugShowsConfirmation = false
    #endif

    /// `api` and `sessionStore` must read the same store in the app (the
    /// Keychain); tests give them their own to pin each check on its own.
    init(
        api: SeasignAPI? = nil,
        context: ModelContext,
        sessionStore: any SessionTokenStore = SessionTokenStores.app,
        feed: FeedModel,
        subscription: any SubscriptionSource,
        now: @escaping @Sendable () -> Date = { Date() },
        zone: @escaping () -> TimeZone = { .autoupdatingCurrent },
        commit: @escaping (ModelContext) throws -> Void = { try $0.save() }
    ) {
        self.api = api ?? SeasignAPI(session: sessionStore)
        self.context = context
        self.sessionStore = sessionStore
        self.feed = feed
        self.subscription = subscription
        self.now = now
        self.zone = zone
        self.commit = commit
        let settings = settingsRow()
        mode = settings.aiModeRaw.flatMap(AIMode.init(rawValue:)) ?? .myList
        interestsText = settings.aiInterestsText ?? ""
        confirmed = settings.aiSharingConfirmed ?? false
        problem = settings.aiLastProblemRaw.flatMap(AISearchProblem.init(rawValue:))
        nextSearchAt = Self.restoredWait(settings.aiNextSearchAt, now: now())
        if let kept = Self.parseRefusal(settings.aiServerRefusalRaw) {
            serverRefusal = kept.0
            serverRefusalUntil = kept.1
        }
        invalidRequestHold = settings.aiInvalidRequestHold ?? false
        // A refusal whose day has passed is not kept (`expireRefusalIfDue`).
        expireRefusalIfDue()
        if mode == .aiSearch, interests.isEmpty {
            mode = .myList
            write { $0.aiModeRaw = AIMode.myList.rawValue }
        }
        readSession()
        // The subscription never rewrites the choice; it only decides
        // whether the choice is in effect (`isActive`, `shownMode`). Each
        // read that lands updates what is shown.
        subscription.whenJudged { [weak self] access in
            self?.judged(access)
        }
        updateVisibility()
    }

    // MARK: Waits

    /// A stored wait further ahead than this is not believed (the clock was
    /// changed): the server's longest, a daily-limit `Retry-After`
    /// (`ServerRateLimit.dailyDelay`), is at most 90,000 seconds.
    static let longestStoredWait: TimeInterval = 90_000
    static let firstRetryWait: TimeInterval = 15 * 60
    static let longestRetryWait: TimeInterval = 6 * 60 * 60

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

    /// The later of two instants (nil is none).
    private static func later(_ a: Date?, _ b: Date?) -> Date? {
        switch (a, b) {
        case let (a?, b?): max(a, b)
        case let (a?, nil): a
        case let (nil, b): b
        }
    }

    /// When automatic searches may go again: the server's wait or the wait
    /// after a failure, whichever is later.
    var automaticNotBefore: Date? {
        Self.later(nextSearchAt, retryAt)
    }

    // MARK: Reading

    var parsedInterests: InterestList.Parsed {
        InterestList.parse(interestsText)
    }

    var interests: [String] {
        parsedInterests.interests
    }

    var precondition: AIPrecondition {
        AIPrecondition(subscription: subscription.access, session: sessionStatus, interests: interests)
    }

    /// AI search is on and can run: subscribed on the AI tier, signed in,
    /// confirmed, the stored choice on Let AI Search, an interest set, and
    /// the server has not refused it since the last success. AI-found items
    /// show only while this is true (`FeedModel.showsAI`).
    var isActive: Bool {
        mode == .aiSearch && confirmed && precondition == .ready && serverRefusal == nil
    }

    /// What the pill shows: the stored choice while it can be in effect, Use
    /// My List otherwise (the stored choice is kept for when it can).
    var shownMode: AIMode {
        precondition.locksToggle || !confirmed ? .myList : mode
    }

    /// Turning AI search on now would first ask the one-time confirmation.
    var needsConfirmation: Bool {
        !confirmed
    }

    /// Moving the pill to Let AI Search shows the one-time confirmation:
    /// only while it is not given and AI search could turn on straight
    /// after (subscribed on the AI tier, signed in, an interest set). With
    /// no interest the pill stays and its message asks for one.
    var asksConfirmationToTurnOn: Bool {
        needsConfirmation && precondition == .ready
    }

    /// The line asking to turn Let AI Search on here, on a phone that took
    /// it from another phone but has not confirmed (task 254). Read only by
    /// the AI section; nothing that decides a search reads it.
    var confirmHereLine: String? {
        AIConfirmHereNotice.line(storedMode: mode, interests: interests, confirmed: confirmed, precondition: precondition)
    }

    /// Whether "Search now" can be tapped.
    var canSearchNow: Bool {
        !isCheckingSubscription
            && gate(subscription: subscription.access).decide(.manual, now: now()) == .send
    }

    /// Under the problem, when the daily limit was reached: when the next
    /// search can run, in the phone's time zone.
    var nextSearchLine: String? {
        guard problem == .dailyLimitReached, let nextSearchAt else { return nil }
        // While a kept result may still come, `nextSearchAt` is the short
        // wait before asking for it; a new search still waits for the next
        // UTC day.
        let next = max(nextSearchAt, SearchDay.nextUTCDay(after: now()))
        return "The next search can run after " + next.formatted(date: .omitted, time: .shortened) + "."
    }

    /// What the last search that came back found.
    var resultLine: String? {
        guard let lastSearch else { return nil }
        let found = lastSearch.found == 1 ? "1 article" : "\(lastSearch.found) articles"
        return lastSearch.kept
            ? "Today's AI search was already done. It found " + found + "."
            : "The last search found " + found + "."
    }

    // MARK: Changing settings

    /// Moves the pill (the person's tap). Refused (returns false, nothing
    /// stored) in either direction while the toggle is locked (not
    /// subscribed on the AI tier, or not signed in), so a tap then never
    /// changes the choice that comes back later; Let AI Search is also
    /// refused until the person has confirmed and an interest is set.
    @discardableResult
    func setMode(_ newMode: AIMode) -> Bool {
        guard !precondition.locksToggle else { return false }
        if newMode == .aiSearch {
            guard confirmed, precondition == .ready else { return false }
        }
        store(mode: newMode)
        return true
    }

    /// The person confirmed the notice: stored, then AI search is turned on
    /// (when it can be). Returns false, storing nothing, if the store could
    /// not be written; AI search then stays off.
    @discardableResult
    func confirmSharing() -> Bool {
        guard !precondition.locksToggle else { return false }
        if !confirmed {
            settingsRow().aiSharingConfirmed = true
            do {
                try commit(context)
            } catch {
                context.rollback()
                return false
            }
            confirmed = true
        }
        return setMode(.aiSearch)
    }

    /// Stores the choice. Used by the pill and by the rule that takes AI
    /// search off when no interest is left, never because of the
    /// subscription or the sign-in. Stamped with its change time, which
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

    /// Sync took the AI mode or the interests from the account into the
    /// store (task 247; `SyncChanges.ai`, through `SeasignApp.wireSync`):
    /// memory follows the row, so the setters above decide from what is
    /// stored. Only the choice and the text are read here. THE HARD RULE:
    /// nothing is sent or started, the one-time confirmation is not given
    /// (`confirmed` is this phone's own and is not synced), and nothing the
    /// checks read changes: whether AI search runs is still `isActive`, and
    /// before every search `AIRule.maySend` on a fresh subscription read.
    /// Let AI Search with no interest reads as Use My List, as at launch
    /// (written back the same way, with no change time: not the person's
    /// change, so it is never pushed over another phone's choice).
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

    // MARK: The session

    /// Asks the Keychain again whether a session token is stored. Called when
    /// the app becomes active and when Settings opens (and by sign-in, task
    /// 14), so a Keychain that could not be read at launch is noticed once
    /// it can.
    func refreshSessionStatus() {
        readSession()
    }

    private func readSession() {
        var status: SessionStatus
        do {
            status = try sessionStore.read() == nil ? .absent : .present
        } catch {
            status = .unknown
        }
        if status == .absent {
            // The refused token is gone: a token stored from now on is a
            // new sign-in's.
            sessionRefused = false
        } else if sessionRefused, status == .present {
            // Still the token the server answered 401 to.
            status = .absent
        }
        if status != sessionStatus { sessionStatus = status }
        updateVisibility()
    }

    // MARK: The subscription

    /// After every subscription read that lands. A 403 refusal is cleared
    /// by an answered read that is not Subscribed on the AI tier (free,
    /// lapsed, the 2.99 tier; Unknown is no answer): the hard rule keeps AI
    /// off then anyway, and the renewal or upgrade that may follow, in this
    /// run or after a relaunch, is then not locked out by the old refusal.
    /// A read that says the AI tier (a first read after a relaunch
    /// included) clears nothing: the 403 came while the phone said so.
    /// The account says a remembered 403 may be stale (task 239): a new
    /// sign-in, or a link the server answered active on the AI tier. Only
    /// the refusal goes; nothing is turned on and nothing is sent here.
    func forgetServerRefusal() {
        guard !isFrozen else { return }
        clearRefusal()
        updateVisibility()
    }

    private func judged(_ access: SubscriptionAccess) {
        if serverRefusal != nil, access.state != .unknown, !AIRule.mayRun(access) {
            clearRefusal()
        }
        updateVisibility()
    }

    /// The refusal goes, and with it a problem line that says AI is off
    /// for it (task 238 rework: "AI search is off because your
    /// subscription isn't active." no longer shows beside AI that is on).
    private func clearRefusal() {
        setServerRefusal(nil)
        if problem?.turnsAIOff == true { setProblem(nil) }
    }

    /// A stored 403 lasts only until the next UTC day after the refused
    /// request (`serverRefusalUntil`). Then one automatic attempt asks the
    /// server again and the server decides (task 238 rework: a phone that
    /// reads the AI tier the whole time is not locked out for good). It
    /// only removes a reason not to send; the four checks still decide
    /// every search. A day further ahead than a day and a margin
    /// (`longestStoredWait`) is not believed either (task 240): the 403
    /// came while the clock ran ahead, so the refusal goes like one
    /// without its day, and the server decides again.
    private func expireRefusalIfDue() {
        guard serverRefusal != nil else { return }
        if let serverRefusalUntil, Self.keepsRefusal(until: serverRefusalUntil, now: now()) { return }
        clearRefusal()
    }

    /// A refusal's day is believed while it is still ahead and at most
    /// `longestStoredWait` ahead: the next UTC day after a refused request
    /// is at most a day after it was sent.
    static func keepsRefusal(until: Date, now: Date) -> Bool {
        until > now && until.timeIntervalSince(now) <= longestStoredWait
    }

    // MARK: Searching

    /// Today's scene phase (`TodayView`): automatic searches run only while
    /// it is active.
    func setAppActive(_ active: Bool) {
        isAppActive = active
    }

    /// Called with each feed refresh (launch, return to the foreground). Sends
    /// a search only while the scene is active and `SearchGate` allows an
    /// automatic one.
    func refreshIfDue() async {
        guard isAppActive else { return }
        await run(.automatic)
    }

    /// "Search now" in Settings: does not wait for `nextSearchAt`.
    func searchNow() async {
        await run(.manual)
    }

    private func gate(subscription: SubscriptionAccess) -> SearchGate {
        SearchGate(
            subscription: subscription,
            session: sessionStatus,
            confirmed: confirmed,
            mode: mode,
            interests: interests,
            isSearching: isSearching,
            refusedByServer: serverRefusal != nil,
            heldAfterInvalidRequest: invalidRequestHold,
            notBefore: automaticNotBefore
        )
    }

    private func run(_ trigger: SearchGate.Trigger) async {
        // With Use My List chosen, or nothing confirmed, there is nothing to
        // check: the gate would refuse it anyway. One attempt at a time
        // reads the subscription.
        guard !isFrozen, mode == .aiSearch, confirmed, !isCheckingSubscription else { return }
        // The hard rule: the subscription is read again before every search,
        // and this answer, from a read started now, decides. A running app
        // may not be told of an expiry, so the last state is not trusted.
        isCheckingSubscription = true
        let fresh = await subscription.refresh()
        isCheckingSubscription = false
        // From here to the request everything is synchronous on the main
        // actor: the checks and `isSearching` change together, so a second
        // call that arrives meanwhile sees them and is dropped. No `await`
        // may be added before `isSearching = true`.
        let current = now()
        // A stored 403 whose day has passed asks the server again.
        expireRefusalIfDue()
        // The Keychain is asked now, so the gate sees what it says now: a
        // token removed (signed out) since launch sends nothing.
        readSession()
        // The scene may have left the foreground during the read.
        if trigger == .automatic, !isAppActive { return }
        guard AIRule.maySend(subscription: fresh, signedIn: sessionStatus == .present, confirmed: confirmed),
              gate(subscription: fresh).decide(trigger, now: current) == .send
        else { return }
        isSearching = true
        defer { isSearching = false }

        do {
            let answer = try await api.discover(interests: interests, timezone: SearchDay.ianaName(zone()))
            feed.applyDiscovered(answer)
            let answeredAt = now()
            lastSearch = LastSearch(at: answeredAt, found: answer.items.count, kept: answer.kept)
            // The day's search is used (or was already): nothing new until
            // the next UTC day after the request was SENT (task 238 rework:
            // one sent before UTC midnight and answered after it does not
            // skip a day). Kept, so a relaunch today sends nothing.
            extendWait(to: SearchDay.nextUTCDay(after: current))
            retryAt = nil
            failuresInARow = 0
            setServerRefusal(nil)
            setInvalidRequestHold(false)
            setProblem(nil)
            updateVisibility()
        } catch {
            let failure = (error as? SeasignAPI.DiscoverFailure) ?? .unavailable
            handle(failure, sentAt: current)
        }
    }

    private func handle(_ failure: SeasignAPI.DiscoverFailure, sentAt: Date) {
        switch failure {
        case .signedOut:
            // The token went between the check and the send: nothing was sent.
            readSession()
        case .sessionEnded:
            // Treated as signed out: the token is no longer any good. Marked
            // first, so a Keychain that will not delete it still counts as
            // signed out (`readSession` clears the mark once it reads empty).
            // The account (task 14) is told, so it shows signed out and
            // stops this phone's push channels.
            sessionRefused = true
            try? sessionStore.delete()
            readSession()
            sessionEnded?()
        case .limitedByServer(let seconds):
            extendWait(to: now().addingTimeInterval(TimeInterval(seconds)))
        case .dailyLimitReached(let seconds):
            let serverWait = now().addingTimeInterval(TimeInterval(seconds))
            if Self.keptMayCome(sentAt: sentAt, nextSearchAt: nextSearchAt, problem: problem) {
                // The day's search may still be finishing on the server (one
                // whose answer this phone lost, or another phone's), and a
                // result would be answered as kept: one more automatic
                // request after a short wait asks for it (task 246).
                extendWait(to: min(serverWait, now().addingTimeInterval(Self.firstRetryWait)))
            } else {
                extendWait(to: serverWait)
            }
        case .timeout, .providerError, .internalError:
            // Since task 243 the server counts any search that reached
            // Anthropic as the day's (a 500 may have come after that): no
            // automatic search until the next UTC day after it was sent
            // (task 246). Search now may still ask; the server decides.
            extendWait(to: SearchDay.nextUTCDay(after: sentAt))
        case .invalidRequest:
            // The same interests would be refused again.
            setInvalidRequestHold(true)
        case .serviceUnavailable, .unavailable:
            // Try later: a wait that grows with each failure in a row.
            failuresInARow += 1
            retryAt = Self.later(retryAt, now().addingTimeInterval(Self.retryWait(afterFailures: failuresInARow)))
        case .subscriptionRequired, .aiPlanRequired:
            break
        }
        let shown = AISearchProblem(failure)
        if let shown, shown.turnsAIOff {
            // Kept until the next UTC day after this request
            // (`expireRefusalIfDue`): then one automatic attempt asks again.
            setServerRefusal(shown, until: SearchDay.nextUTCDay(after: sentAt))
        }
        if failure != .signedOut { setProblem(shown) }
        updateVisibility()
    }

    /// Whether a 429 `daily_limit_reached` to a request sent at `sentAt` may
    /// still be followed by the day's result, answered as kept (task 246).
    /// The server answers 429 while the day's search is still running and
    /// after it failed, and cannot say which. Only the stored state decides,
    /// so it holds across relaunches:
    /// - false when the phone already holds this UTC day (`nextSearchAt` at
    ///   or after its end): a result came, or a 502, 504 or 500 used the day;
    /// - false when this phone already waited for a kept result this UTC day
    ///   (the last problem is the daily limit and the short wait, which
    ///   starts at least `firstRetryWait` into the day, has passed): the
    ///   server's call is long over by then (its deadline is 25 seconds), so
    ///   no result is coming;
    /// - true otherwise (nothing known about the day: the phone lost the
    ///   answer, another phone sent the search, or a fresh install).
    /// So at most one more automatic request per UTC day comes of it.
    static func keptMayCome(sentAt: Date, nextSearchAt: Date?, problem: AISearchProblem?) -> Bool {
        let dayEnd = SearchDay.nextUTCDay(after: sentAt)
        let dayStart = dayEnd.addingTimeInterval(-86_400)
        guard let held = nextSearchAt, held >= dayStart.addingTimeInterval(firstRetryWait) else { return true }
        if held >= dayEnd { return false }
        if problem == .dailyLimitReached, sentAt >= held { return false }
        return true
    }

    /// Moves the server's wait later, never earlier, and keeps it.
    private func extendWait(to date: Date) {
        let value = Self.later(nextSearchAt, date)
        guard value != nextSearchAt else { return }
        nextSearchAt = value
        write { $0.aiNextSearchAt = value }
    }

    private func setServerRefusal(_ value: AISearchProblem?, until: Date? = nil) {
        let until = value == nil ? nil : until
        guard value != serverRefusal || until != serverRefusalUntil else { return }
        serverRefusal = value
        serverRefusalUntil = until
        write { $0.aiServerRefusalRaw = Self.refusalRaw(value, until: until) }
        updateVisibility()
    }

    /// How a refusal is kept in `Settings.aiServerRefusalRaw`: the
    /// problem's raw value, then `|` and the end of its day in whole Unix
    /// seconds (task 238 rework; no schema change). A value without the
    /// day (written by an earlier build) has no known day, so it is not
    /// kept past the launch that reads it.
    static func refusalRaw(_ value: AISearchProblem?, until: Date?) -> String? {
        guard let value else { return nil }
        guard let until else { return value.rawValue }
        return value.rawValue + "|" + String(Int(until.timeIntervalSince1970.rounded()))
    }

    static func parseRefusal(_ raw: String?) -> (AISearchProblem, Date?)? {
        guard let raw else { return nil }
        let parts = raw.split(separator: "|", maxSplits: 1).map(String.init)
        guard let problem = parts.first.flatMap(AISearchProblem.init(rawValue:)), problem.turnsAIOff else { return nil }
        // A day that is not a finite time is no day (task 240): the
        // refusal then lapses at launch, and `refusalRaw` never writes one.
        let seconds = parts.count == 2 ? Double(parts[1]).flatMap { $0.isFinite ? $0 : nil } : nil
        return (problem, seconds.map(Date.init(timeIntervalSince1970:)))
    }

    private func setInvalidRequestHold(_ value: Bool) {
        guard value != invalidRequestHold else { return }
        invalidRequestHold = value
        write { $0.aiInvalidRequestHold = value ? true : nil }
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

    private func updateVisibility() {
        let visible = isActive
        if feed.showsAI != visible { feed.showsAI = visible }
    }
}

#if DEBUG
extension AISearchModel {
    /// Debug-only (`-debugAI YES`): AI search configured and on, signed in
    /// with a fake session token held in memory, confirmed, three interests,
    /// written into `context` (an in-memory store, see `SeasignApp`).
    /// Nothing is sent, and neither the user's store nor the real Keychain is
    /// touched. The AI-found items themselves come from
    /// `FeedModel.addSampleAIItems`. `asksConfirmation`
    /// (`-debugAIConfirmation YES`): not confirmed yet, on Use My List, and
    /// Settings shows the confirmation when the AI section appears.
    /// `fromOtherPhone` (`-debugAIFromOtherPhone YES`, task 254): Let AI
    /// Search stored as if pulled from another phone, not confirmed here,
    /// no confirmation shown, so the AI section shows
    /// `AIConfirmHereNotice.line`.
    static func sample(
        feed: FeedModel,
        context: ModelContext,
        subscription: any SubscriptionSource,
        now: Date = Date(),
        asksConfirmation: Bool = false,
        fromOtherPhone: Bool = false
    ) -> AISearchModel {
        let asksConfirmation = asksConfirmation && !fromOtherPhone
        let settings = SkyStore(context: context).settings()
        settings.aiModeRaw = (asksConfirmation ? AIMode.myList : .aiSearch).rawValue
        settings.aiInterestsText = "tide pools, new telescopes, lake ice"
        settings.aiSharingConfirmed = !asksConfirmation && !fromOtherPhone
        try? context.save()
        let model = AISearchModel(
            context: context,
            sessionStore: InMemorySessionTokenStore(.sample),
            feed: feed,
            subscription: subscription,
            now: { Date() }
        )
        model.isFrozen = true
        model.debugShowsConfirmation = asksConfirmation
        if !asksConfirmation, !fromOtherPhone {
            model.lastSearch = LastSearch(at: now.addingTimeInterval(-2 * 3600), found: 3, kept: false)
        }
        return model
    }

    /// Debug-only: what `-debugAI` uses when its sample could not be built.
    /// A fake session in an `InMemorySessionTokenStore`, never the real
    /// Keychain, and frozen, so nothing is ever sent.
    static func debugFallback(feed: FeedModel, context: ModelContext, subscription: any SubscriptionSource) -> AISearchModel {
        let model = AISearchModel(
            context: context,
            sessionStore: InMemorySessionTokenStore(.sample),
            feed: feed,
            subscription: subscription
        )
        model.isFrozen = true
        return model
    }

    /// For the tests: whether this model sends nothing and keeps its session
    /// in memory.
    var isDebugFrozenInMemory: Bool {
        isFrozen && sessionStore is InMemorySessionTokenStore
    }
}
#endif
