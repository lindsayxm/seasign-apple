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
/// - Automatic searches (launch, return to the foreground) wait for
///   `nextSearchAt`, an instant the server's answers give: the next UTC day
///   after a result (new or kept) or a timeout, or the `Retry-After` of a
///   429. "Search now" does not wait: the server answers the kept result
///   or the daily limit. Kept in memory only: after a relaunch one request
///   finds the same answer again, at no cost.
/// - 401: the session has ended; the token is deleted (signed out).
///   403: the server refused AI for this account; AI-found items are hidden
///   and automatic searches stop until a search succeeds. 503 and 502 are
///   "try later", never a lapse.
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
    /// When the next automatic search may be sent (in memory only).
    private(set) var nextSearchAt: Date?
    /// The server refused AI search for this account (403) since the last
    /// success, in memory only. While set, AI is off on this phone.
    private(set) var serverRefusal: AISearchProblem?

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
        sessionStore: any SessionTokenStore = KeychainSessionTokenStore(),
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
        if mode == .aiSearch, interests.isEmpty {
            mode = .myList
            write { $0.aiModeRaw = AIMode.myList.rawValue }
        }
        readSession()
        // The subscription never rewrites the choice; it only decides
        // whether the choice is in effect (`isActive`, `shownMode`). Each
        // read that lands updates what is shown.
        subscription.whenJudged { [weak self] _ in
            self?.updateVisibility()
        }
        updateVisibility()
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

    /// Whether "Search now" can be tapped.
    var canSearchNow: Bool {
        !isCheckingSubscription
            && gate(subscription: subscription.access).decide(.manual, now: now()) == .send
    }

    /// Under the problem, when the daily limit was reached: when the next
    /// search can run, in the phone's time zone.
    var nextSearchLine: String? {
        guard problem == .dailyLimitReached, let nextSearchAt else { return nil }
        return "The next search can run after " + nextSearchAt.formatted(date: .omitted, time: .shortened) + "."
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
    /// subscription or the sign-in.
    private func store(mode newMode: AIMode) {
        guard newMode != mode else {
            updateVisibility()
            return
        }
        mode = newMode
        write { $0.aiModeRaw = newMode.rawValue }
        updateVisibility()
    }

    /// Stores the interests as typed. With none left, the toggle goes back to
    /// Use My List and AI-found items are hidden.
    func setInterests(_ text: String) {
        guard text != interestsText else { return }
        interestsText = text
        write { $0.aiInterestsText = text }
        if mode == .aiSearch, interests.isEmpty {
            store(mode: .myList)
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
        let status: SessionStatus
        do {
            status = try sessionStore.read() == nil ? .absent : .present
        } catch {
            status = .unknown
        }
        if status != sessionStatus { sessionStatus = status }
        updateVisibility()
    }

    // MARK: Searching

    /// Called with each feed refresh (launch, return to the foreground). Sends
    /// a search only when `SearchGate` allows an automatic one.
    func refreshIfDue() async {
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
            notBefore: nextSearchAt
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
        // The Keychain is asked now, so the gate sees what it says now: a
        // token removed (signed out) since launch sends nothing.
        readSession()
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
            // the next UTC day.
            nextSearchAt = SearchDay.nextUTCDay(after: answeredAt)
            serverRefusal = nil
            setProblem(nil)
            updateVisibility()
        } catch {
            let failure = (error as? SeasignAPI.DiscoverFailure) ?? .unavailable
            handle(failure)
        }
    }

    private func handle(_ failure: SeasignAPI.DiscoverFailure) {
        switch failure {
        case .signedOut:
            // The token went between the check and the send: nothing was sent.
            readSession()
        case .sessionEnded:
            // Treated as signed out: the token is no longer any good. The
            // account (task 14) is told, so it shows signed out and stops
            // this phone's push channels.
            try? sessionStore.delete()
            readSession()
            sessionEnded?()
        case .limitedByServer(let seconds), .dailyLimitReached(let seconds):
            nextSearchAt = now().addingTimeInterval(TimeInterval(seconds))
        case .timeout:
            // The server counts a timed-out search as the day's.
            nextSearchAt = SearchDay.nextUTCDay(after: now())
        default:
            break
        }
        let shown = AISearchProblem(failure)
        if let shown, shown.turnsAIOff {
            serverRefusal = shown
        }
        if failure != .signedOut { setProblem(shown) }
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
    static func sample(
        feed: FeedModel,
        context: ModelContext,
        subscription: any SubscriptionSource,
        now: Date = Date(),
        asksConfirmation: Bool = false
    ) -> AISearchModel {
        let settings = SkyStore(context: context).settings()
        settings.aiModeRaw = (asksConfirmation ? AIMode.myList : .aiSearch).rawValue
        settings.aiInterestsText = "tide pools, new telescopes, lake ice"
        settings.aiSharingConfirmed = !asksConfirmation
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
        if !asksConfirmation {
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
