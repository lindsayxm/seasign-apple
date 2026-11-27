import CryptoKit
import Foundation
import Observation
import SwiftData

/// Which APNs a device token belongs to: sandbox for Debug builds (the
/// `aps-environment` development entitlement), production for Release
/// (TestFlight and the App Store).
enum APNsEnvironment: String, Sendable, Equatable {
    case sandbox
    case production

    static var current: APNsEnvironment {
        #if DEBUG
        .sandbox
        #else
        .production
        #endif
    }
}

/// This app's APNs device token, as lowercase hex. It is the address the
/// Worker sends background pushes to, so it never prints, is never logged,
/// and is kept in memory only (the store keeps a hash, `GoogleWatchRecord`).
struct APNsDeviceToken: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// Read only where the request body is built.
    let hex: String

    /// The bytes from `application(_:didRegisterForRemoteNotificationsWithDeviceToken:)`.
    init(_ data: Data) {
        hex = data.map { String(format: "%02x", $0) }.joined()
    }

    var description: String { "<redacted>" }
    var debugDescription: String { "<redacted>" }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// The last channels the API made for this device, so a relaunch does not
/// ask Google again while they still have time left. One row at most, in the
/// cache store: losing it only means watching once more. It holds no device
/// token and no calendar id, only a hash of both (`GoogleWatchKeeper.fingerprint`).
@Model
final class GoogleWatchRecord {
    var fingerprint: String
    /// When the first of the channels ends.
    var expiresAt: Date
    /// Every calendar asked for got a channel.
    var complete: Bool

    init(fingerprint: String, expiresAt: Date, complete: Bool) {
        self.fingerprint = fingerprint
        self.expiresAt = expiresAt
        self.complete = complete
    }
}

/// Whether this phone's Google Calendar push may run (task 238; plan
/// `plans/2026-11-24-account-and-subscription.md`: "On lapse: sync and the
/// Google Calendar push pause", and while the account is not finished they
/// "wait for the sign-in"). Only the server's push pauses: Today goes on
/// asking Google itself while the app is open (the 5-second poll).
enum GooglePushPermit: Equatable, Sendable {
    /// Subscribed (either tier) and signed in: channels are kept as usual.
    case allowed
    /// Not known, and nothing known says pause: the subscription has not
    /// answered (Unknown) while a session is stored or unreadable, or the
    /// Keychain cannot be read (as before the first unlock after a restart,
    /// when a push can launch the app) while the subscription is
    /// Subscribed or Unknown. Nothing is sent, neither a watch nor an
    /// unwatch; channels already made are left as they are. (No session at
    /// all is paused, whatever the subscription: Unknown and signed out is
    /// paused, not held.)
    case held
    /// Free or lapsed (any session), or no session (any subscription,
    /// Unknown included): this phone's channels are stopped
    /// once (`POST /v1/google/unwatch`) and none are made until it is
    /// allowed again, when they are set up the normal way.
    case paused

    /// A free user never had Google (Settings is gated), but is paused all
    /// the same.
    static func from(state: SubscriptionState, session: SessionStatus) -> GooglePushPermit {
        if state == .free || state == .lapsed { return .paused }
        if session == .absent { return .paused }
        if state == .subscribed, session == .present { return .allowed }
        return .held
    }
}

/// What `GoogleWatchKeeper` needs from the Google connection.
@MainActor
protocol GoogleWatchHost: AnyObject {
    /// The Google ids of the calendars that are on, in the order shown; nil
    /// when nothing is connected (or the model is a frozen sample).
    var watchCalendars: [String]? { get }
    /// An access token, renewed if needed.
    func watchToken() async throws -> GoogleSecret
    /// Google did not take the token: the next `watchToken()` renews it.
    func watchTokenRejected()
}

/// Keeps this device's Google push channels in step with the chosen
/// calendars (plan plans/2026-11-19-google-calendar-push.md, task E).
///
/// - It asks for remote notifications once Google is connected, and sends
///   `POST /v1/google/watch` with the calendars that are on, the device
///   token and the APNs environment: when the token arrives or changes,
///   when the calendars change, and when the app opens and the channels have
///   less than `renewalWindow` left (Google's channels cannot be renewed,
///   only replaced).
/// - One watch or unwatch runs at a time, and the latest wanted state wins:
///   the API keeps the channels of whichever request commits last, so a
///   request is never cancelled to make way for a newer one; the newer one
///   waits for it, and states wanted meanwhile collapse into the last.
/// - Its failures never touch the events' holds or status: polling goes on
///   as before. Our 429 and calendars Google would not watch show in
///   Settings; anything else (no server, a server without a webhook) is
///   retried when the app next opens, after `failureHold`.
///
/// - It runs only while `permit` is `.allowed` (task 238): `.held` sends
///   nothing at all, `.paused` stops the channels once and makes no new
///   ones. A new keeper is `.held` until the app says otherwise.
///
/// - Against a server that cannot deliver pushes (`SeasignAPI.pushAvailable`
///   false: a Debug build on `wrangler dev`) it does nothing at all: no
///   device token is asked for, nothing is sent, nothing is owed, and it is
///   never live, so Today keeps the 5-second poll.
///
/// Nothing here logs; the device token and the Google token never leave
/// memory except in the request.
@MainActor
@Observable
final class GoogleWatchKeeper {
    /// Re-register when the channels have less than this left.
    static let renewalWindow: TimeInterval = 2 * 24 * 60 * 60
    /// After a failure other than our 429, opening the app does not try again before this.
    static let failureHold: TimeInterval = 15 * 60
    /// What a failure hold on stopping the channels is about (see `heldFingerprint`).
    private static let unwatchHoldKey = "unwatch"

    /// Why the last watch did not happen, when Settings should say so.
    enum Problem: Equatable {
        /// The API's own per-network limit (429).
        case rateLimited

        var message: String {
            switch self {
            case .rateLimited:
                "Too many requests from this network, so instant updates aren't set up yet. Today keeps checking every few seconds."
            }
        }
    }

    private(set) var problem: Problem?
    /// The API's code for each calendar (Google id) that could not be watched.
    private(set) var calendarProblems: [String: String] = [:]
    /// The channels cover every calendar that is on and have not ended:
    /// Today then polls slowly (`GooglePoll.interval`).
    private(set) var isLive = false
    /// Whether push may run now (`setPermit`).
    private(set) var permit: GooglePushPermit

    /// Asks the system for a device token (`registerForRemoteNotifications`).
    /// Set by the app; a no-op in tests unless they set one.
    @ObservationIgnored var register: @MainActor () -> Void = {}
    @ObservationIgnored weak var host: (any GoogleWatchHost)?

    @ObservationIgnored private let api: SeasignAPI
    /// `api.pushAvailable`: false leaves every push path off (see the type's notes).
    @ObservationIgnored let pushAvailable: Bool
    @ObservationIgnored private let context: ModelContext
    @ObservationIgnored private let environment: APNsEnvironment
    @ObservationIgnored private let now: @Sendable () -> Date
    /// Memory only.
    @ObservationIgnored private(set) var deviceToken: APNsDeviceToken?
    @ObservationIgnored private var registered = false
    @ObservationIgnored private var holdUntil: Date?
    @ObservationIgnored private var holdIsRateLimit = false
    /// The set a failure hold is about (other than our 429, which holds
    /// everything), or `unwatchHoldKey` for an unwatch that could not be sent.
    @ObservationIgnored private var heldFingerprint: String?
    /// Channels may be at the API for this device (a record from an earlier
    /// launch, or a watch made this launch).
    @ObservationIgnored private(set) var mayHaveChannels = false
    /// A complete watch answered with under `renewalWindow` left (Google gave
    /// less, or this device's clock runs ahead): sending it again at once
    /// would get the same answer, so that set counts as fresh until `until`.
    /// Memory only: a relaunch with such a record watches once more.
    @ObservationIgnored private var shortAnswer: (fingerprint: String, until: Date)?
    /// Disconnect came before the device token, with channels possibly at
    /// the API: the unwatch is sent with this token when the device token
    /// arrives (memory only, never logged).
    @ObservationIgnored private var owedUnwatch: GoogleSecret?
    /// Moves when the connection ends, so a watch answering afterwards changes nothing.
    @ObservationIgnored private var generation = 0

    private enum Operation {
        case watch(calendars: [String], device: APNsDeviceToken, fingerprint: String)
        /// `token` nil: ask the host for one when it runs.
        case unwatch(device: APNsDeviceToken, token: GoogleSecret?)
    }

    /// The latest state wanted and not yet sent.
    @ObservationIgnored private var wanted: Operation?
    @ObservationIgnored private var running: Task<Void, Never>?
    /// The fingerprint of the watch being sent, if one is.
    @ObservationIgnored private var sendingFingerprint: String?
    /// An unwatch is being sent: a pause meanwhile queues no second one.
    @ObservationIgnored private var sendingUnwatch = false

    /// `permit` is where it starts, with nothing sent for it: `.held` in
    /// the app until the subscription and the session are known; tests of
    /// the channels themselves start `.allowed`.
    init(
        api: SeasignAPI,
        context: ModelContext,
        environment: APNsEnvironment = .current,
        now: @escaping @Sendable () -> Date,
        permit: GooglePushPermit = .held
    ) {
        self.permit = permit
        self.api = api
        pushAvailable = api.pushAvailable
        self.context = context
        self.environment = environment
        self.now = now
        mayHaveChannels = pushAvailable && record != nil
    }

    // MARK: Triggers

    /// Why `sync` runs.
    enum Reason: Equatable {
        case launch, opened, token, calendars
        /// A request has just ended: what is wanted now is decided again.
        case afterRequest
        /// The permit changed (task 238).
        case permit
    }

    /// The subscription or the session changed (the app's wiring,
    /// `SeasignApp.wireGooglePush`). Allowed: the channels are set up the
    /// normal way. Paused: they are stopped once. Held: nothing is sent,
    /// and a watch not yet sent is dropped. `acting` false (the permit the
    /// app starts with, set inside `App.init`, before the app has finished
    /// launching): only noted, nothing is asked of the system or sent; the
    /// launch (`sync(.launch)`) acts on it.
    func setPermit(_ value: GooglePushPermit, acting: Bool = true) {
        guard value != permit else { return }
        permit = value
        guard acting else {
            updateLive()
            return
        }
        switch value {
        case .allowed:
            sync(.permit)
        case .paused:
            pauseChannels(reason: .permit)
        case .held:
            if case .unwatch(_, .some) = wanted {} else { wanted = nil }
            updateLive()
        }
    }

    /// While paused: stops the channels that may be at the API (once; a
    /// failure to get a Google token is held like any unwatch), and asks
    /// for the device token first when it is not known yet. Nothing is
    /// sent when there are no channels, or Google is not connected (its
    /// own Disconnect or ended sign-in stops them).
    private func pauseChannels(reason: Reason) {
        updateLive()
        guard pushAvailable, host?.watchCalendars != nil, mayHaveChannels else { return }
        guard let device = deviceToken else {
            // The unwatch names the device: it follows when the token
            // arrives (`registered` syncs, which comes back here).
            if !registered {
                registered = true
                register()
            }
            return
        }
        guard !isHeld(Self.unwatchHoldKey, reason: reason) else { return }
        let operation = Operation.unwatch(device: device, token: nil)
        if running == nil {
            want(operation)
        } else if case .unwatch(_, .some) = wanted {
            // The unwatch of an ended connection, with its own token, goes first.
        } else if sendingUnwatch {
            // Already on its way; whatever it leaves is looked at when it ends.
            wanted = nil
        } else {
            wanted = operation
        }
    }

    /// The system gave a device token (every launch; it may differ from last time).
    func registered(_ token: APNsDeviceToken) {
        guard pushAvailable else { return }
        deviceToken = token
        if let owed = owedUnwatch {
            owedUnwatch = nil
            // Connected again meanwhile: the next watch replaces the
            // device's channels, or, with no calendar on, the unwatch is
            // sent with the new connection's token.
            if host?.watchCalendars == nil {
                want(.unwatch(device: token, token: owed))
                return
            }
            mayHaveChannels = true
        }
        sync(.token)
    }

    /// The system could not give a device token: asked again next time.
    func registrationFailed() {
        registered = false
    }

    /// Brings the channels in line with what is wanted now (see the type's
    /// notes). While a request is out, this only replaces what is queued
    /// behind it; when it ends, the decision is made again against the
    /// calendars on then (`Reason.afterRequest`).
    func sync(_ reason: Reason) {
        switch permit {
        case .allowed: break
        case .held:
            updateLive()
            return
        case .paused:
            pauseChannels(reason: reason)
            return
        }
        guard pushAvailable, let calendars = host?.watchCalendars else { return }
        if !registered {
            registered = true
            register()
        }
        updateLive()
        let next = nextOperation(calendars: calendars, reason: reason)
        if running == nil {
            if let next { want(next) }
        } else if case .unwatch(_, .some) = wanted, next == nil {
            // The unwatch of a connection that ended (it carries its own
            // token) stays queued when the new state needs nothing sent; a
            // watch may replace it, since a watch replaces the device's channels.
        } else {
            wanted = next
        }
    }

    /// What to send for `calendars`, or nil when nothing needs sending.
    private func nextOperation(calendars: [String], reason: Reason) -> Operation? {
        guard let device = deviceToken else { return nil }
        if calendars.isEmpty {
            // Nothing to be woken for: an empty watch is refused, so the
            // channels are stopped instead.
            guard mayHaveChannels, !isHeld(Self.unwatchHoldKey, reason: reason) else { return nil }
            return .unwatch(device: device, token: nil)
        }
        let fingerprint = Self.fingerprint(calendars: calendars, device: device, environment: environment)
        if isFresh(fingerprint) { return nil }
        // Already on its way: whatever it leaves is looked at when it ends.
        if sendingFingerprint == fingerprint { return nil }
        if isHeld(fingerprint, reason: reason) { return nil }
        return .watch(calendars: calendars, device: device, fingerprint: fingerprint)
    }

    /// Our 429 holds everything. Another failure holds only retries of the
    /// same operation that nobody asked for (opening the app, the check
    /// after a request); a set chosen since then goes ahead.
    private func isHeld(_ key: String, reason: Reason) -> Bool {
        guard let holdUntil, now() < holdUntil else { return false }
        if holdIsRateLimit { return true }
        let unasked = reason == .opened || reason == .launch || reason == .afterRequest
        return unasked && heldFingerprint == key
    }

    /// What an operation is, for telling whether the one after a request repeats it.
    private static func key(_ operation: Operation) -> String {
        switch operation {
        case .watch(_, _, let fingerprint): fingerprint
        case .unwatch: unwatchHoldKey
        }
    }

    /// The connection ended (Disconnect, or the sign-in expired): forgets the
    /// channels here and asks the API to stop them with `token`, after any
    /// request already out. The API forgets the device's channels whatever
    /// Google makes of the token, so an expired or revoked one still helps.
    ///
    /// With no device token yet and `channelsLeft` (channels may be at the
    /// API), the unwatch is owed: it is sent with `token` when the device
    /// token arrives this launch, unless Google is connected again by then.
    /// Without a Google token nothing can be sent (the sign-in was found
    /// ended at launch, before any token was had). The device's rows then
    /// stay at the API until the channels expire (within 7 days); pushes that
    /// still arrive find nothing connected and fetch nothing.
    func stop(using token: GoogleSecret?, channelsLeft: Bool) async {
        forget()
        guard pushAvailable, let token else { return }
        guard let device = deviceToken else {
            if channelsLeft { owedUnwatch = token }
            return
        }
        want(.unwatch(device: device, token: token))
        await idle()
    }

    /// Forgets the channels here at once (no request): no status, not live,
    /// and an answer still out changes nothing. `stop` does this first.
    func forget() {
        generation += 1
        wanted = nil
        registered = false
        holdUntil = nil
        holdIsRateLimit = false
        heldFingerprint = nil
        shortAnswer = nil
        owedUnwatch = nil
        problem = nil
        calendarProblems = [:]
        mayHaveChannels = false
        store(nil)
        updateLive()
    }

    /// Whether an unwatch could be wanted when the connection ends: a
    /// device token is known (send now), or channels may be at the API (send
    /// when the token arrives).
    var mayNeedUnwatch: Bool {
        pushAvailable && (deviceToken != nil || channelsMayBeLeft)
    }

    /// Channels may be at the API for this device, counting an unwatch
    /// still owed from an earlier Disconnect.
    var channelsMayBeLeft: Bool {
        pushAvailable && (mayHaveChannels || owedUnwatch != nil)
    }

    /// Returns when no request is out or queued.
    func idle() async {
        while let running {
            await running.value
        }
    }

    // MARK: State

    /// A hash of what one watch covers: the APNs environment, the device token
    /// and the calendar ids, in no particular order.
    nonisolated static func fingerprint(calendars: [String], device: APNsDeviceToken, environment: APNsEnvironment) -> String {
        let text = (["v1", environment.rawValue, device.hex] + Set(calendars).sorted()).joined(separator: "\n")
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    var record: GoogleWatchRecord? {
        try? context.fetch(FetchDescriptor<GoogleWatchRecord>()).first
    }

    /// When the current channels end, if any are known.
    var expiresAt: Date? {
        record?.expiresAt
    }

    /// The stored channels cover `fingerprint` completely and have more than
    /// `renewalWindow` left, or were just answered with less (`shortAnswer`).
    private func isFresh(_ fingerprint: String) -> Bool {
        guard let record, record.fingerprint == fingerprint, record.complete else { return false }
        if let shortAnswer, shortAnswer.fingerprint == fingerprint, now() < shortAnswer.until { return true }
        return record.expiresAt.timeIntervalSince(now()) > Self.renewalWindow
    }

    /// Each turn of Today's poll: whether the channels are live is looked at
    /// again, so channels that ended while the app stayed open speed the poll
    /// back up without waiting for the next open. Sends nothing.
    func checkLive() {
        updateLive()
    }

    private func updateLive() {
        let live: Bool
        if pushAvailable, permit == .allowed, let device = deviceToken, let calendars = host?.watchCalendars, !calendars.isEmpty,
           let record, record.complete, record.expiresAt > now() {
            live = record.fingerprint == Self.fingerprint(calendars: calendars, device: device, environment: environment)
        } else {
            live = false
        }
        if live != isLive { isLive = live }
    }

    private func store(_ value: (fingerprint: String, expiresAt: Date, complete: Bool)?) {
        shortAnswer = nil
        for row in (try? context.fetch(FetchDescriptor<GoogleWatchRecord>())) ?? [] {
            context.delete(row)
        }
        if let value {
            context.insert(GoogleWatchRecord(fingerprint: value.fingerprint, expiresAt: value.expiresAt, complete: value.complete))
        }
        do {
            try context.save()
        } catch {
            context.rollback()
        }
    }

    private func hold(_ seconds: TimeInterval, rateLimit: Bool, fingerprint: String? = nil) {
        // A hold for one operation never cuts our 429's hold on everything short.
        if !rateLimit, holdIsRateLimit, let holdUntil, now() < holdUntil { return }
        holdUntil = now().addingTimeInterval(seconds)
        holdIsRateLimit = rateLimit
        heldFingerprint = fingerprint
    }

    // MARK: One request at a time

    private func want(_ operation: Operation) {
        wanted = operation
        guard running == nil else { return }
        running = Task { [weak self] in
            await self?.drain()
        }
    }

    private func drain() async {
        while let operation = wanted {
            wanted = nil
            let started = generation
            await perform(operation)
            // An unwatch with its own token (the connection ended) stays
            // queued; anything else is decided again from the state now, so
            // an answer that landed after the calendars changed is put right.
            if case .unwatch(_, .some) = wanted { continue }
            // Paused or held (task 238): nothing new is set up. A pause's
            // own unwatch, queued meanwhile, still goes; held sends nothing.
            guard permit == .allowed else {
                if permit == .held { wanted = nil }
                updateLive()
                continue
            }
            if let calendars = host?.watchCalendars {
                updateLive()
                wanted = nextOperation(calendars: calendars, reason: .afterRequest)
                // The calendars do not change by themselves, so the check
                // after a request asking for that same request again means
                // its outcome was not taken in. Hold it rather than send it
                // over and over; opening the app tries again after the hold.
                if let next = wanted, started == generation, Self.key(next) == Self.key(operation) {
                    wanted = nil
                    hold(Self.failureHold, rateLimit: false, fingerprint: Self.key(operation))
                }
            }
        }
        running = nil
    }

    private func perform(_ operation: Operation) async {
        switch operation {
        case .watch(let calendars, let device, let fingerprint):
            await watch(calendars: calendars, device: device, fingerprint: fingerprint)
        case .unwatch(let device, let token):
            sendingUnwatch = true
            defer { sendingUnwatch = false }
            let started = generation
            var token = token
            if token == nil { token = try? await host?.watchToken() }
            guard let token else {
                // No Google token to be had (offline, Google down, the
                // Keychain locked): tried again when the app opens after
                // the hold, or when a calendar change asks for it.
                if started == generation { hold(Self.failureHold, rateLimit: false, fingerprint: Self.unwatchHoldKey) }
                return
            }
            // Best effort: the API forgets the channels even when Google
            // will not stop them, and channels end by themselves.
            _ = try? await api.googleUnwatch(token: token, deviceToken: device)
            // Sent, so taken as done whatever came back (a failure is not retried).
            guard started == generation else { return }
            mayHaveChannels = false
            store(nil)
            updateLive()
        }
    }

    private func watch(calendars: [String], device: APNsDeviceToken, fingerprint: String) async {
        let started = generation
        sendingFingerprint = fingerprint
        defer { sendingFingerprint = nil }
        mayHaveChannels = true
        let answer: GoogleWatchAnswer
        do {
            answer = try await withToken { api, token in
                try await api.googleWatch(token: token, calendars: calendars, deviceToken: device, environment: self.environment)
            }
        } catch {
            guard started == generation else { return }
            if case SeasignAPI.GooglePushFailure.rateLimited(let seconds) = error {
                hold(TimeInterval(seconds), rateLimit: true)
                problem = .rateLimited
            } else {
                hold(Self.failureHold, rateLimit: false, fingerprint: fingerprint)
            }
            return
        }
        guard started == generation else { return }
        problem = nil
        var problems: [String: String] = [:]
        for status in answer.calendars where !status.ok && calendars.indices.contains(status.index) {
            problems[calendars[status.index]] = status.error ?? "fetch_failed"
        }
        let complete = calendars.indices.allSatisfy { index in
            answer.calendars.contains { $0.index == index && $0.ok }
        }
        calendarProblems = problems
        if let expiresAt = answer.expiresAt {
            store((fingerprint, expiresAt, complete))
            if complete {
                holdUntil = nil
                holdIsRateLimit = false
                heldFingerprint = nil
                if expiresAt.timeIntervalSince(now()) <= Self.renewalWindow {
                    // Fresh until these channels end, and at least for the
                    // failure hold (an answer already ended, from a clock
                    // running a week or more ahead, would otherwise repeat).
                    shortAnswer = (fingerprint, max(expiresAt, now().addingTimeInterval(Self.failureHold)))
                }
            } else {
                hold(Self.failureHold, rateLimit: false, fingerprint: fingerprint)
            }
        } else {
            // Nothing was made; the API kept the earlier channels, whose
            // calendars are no longer the ones wanted.
            store(nil)
            hold(Self.failureHold, rateLimit: false, fingerprint: fingerprint)
        }
        updateLive()
    }

    /// Runs `call` with an access token; on a 401 renews it and tries once
    /// more, unless the connection ended meanwhile (`forget`): the token the
    /// host has then may be another account's, so it is left alone and the
    /// request is not sent again with it (task 178).
    private func withToken<T>(_ call: (SeasignAPI, GoogleSecret) async throws -> T) async throws -> T {
        guard let host else { throw SeasignAPI.GooglePushFailure.unavailable }
        let started = generation
        let token = try await host.watchToken()
        guard started == generation else { throw ConnectionEnded() }
        do {
            return try await call(api, token)
        } catch SeasignAPI.GooglePushFailure.googleAuth {
            guard started == generation else { throw ConnectionEnded() }
            host.watchTokenRejected()
            let renewed = try await host.watchToken()
            guard started == generation else { throw ConnectionEnded() }
            return try await call(api, renewed)
        }
    }

    /// The connection ended while a request was out; its answer is dropped.
    private struct ConnectionEnded: Error {}

    #if DEBUG
    /// For the frozen `-debugGoogle` sample: a calendar Google would not watch.
    func showSampleProblem(calendar: String, code: String) {
        calendarProblems = [calendar: code]
    }
    #endif
}

/// What a background push did, for `UIBackgroundFetchResult`.
enum GooglePushOutcome: Equatable, Sendable {
    case newData, noData, failed
}

/// How a push from the Worker is handled.
enum GooglePushHandling {
    /// The only push the Worker sends: `{"aps":{"content-available":1},"type":"calendar-changed"}`.
    static let calendarChanged = "calendar-changed"
    /// The completion handler is called by then: the system allows 30 seconds.
    static let deadline: Duration = .seconds(25)
    /// Pushes arriving within this of the first share one fetch (Google often
    /// sends a few notifications for one change).
    static let coalescingWindow: Duration = .seconds(1)
}
