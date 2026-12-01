import Foundation
import Observation
import SwiftData

/// The calendar links and their upcoming events: shows the cached events at
/// once, then refreshes them from `POST /v1/calendar/events`.
///
/// A calendar link is a credential. This type hands views the `CalendarLink`
/// rows so they can show a name and a masked host; it never puts a link into
/// an error, a message or a log.
@MainActor
@Observable
final class EventsModel {
    /// Why a link typed in Settings was not added.
    enum AddProblem: Error, Equatable {
        case missingName
        case missingLink
        case alreadyAdded
        case limitReached
        /// The API could not read the link.
        case link(LinkProblem)
        /// The API could not be asked.
        case unavailable
        /// The API's per-network limit refused the check.
        case rateLimited
        /// The link was fine but could not be written to the phone.
        case notSaved

        var message: String {
            switch self {
            case .missingName:
                "Give this calendar a name."
            case .missingLink:
                "Paste the calendar's link."
            case .alreadyAdded:
                "That calendar is already in your list."
            case .limitReached:
                "You can have up to \(EventsModel.maxLinks) calendars. Remove one to add another."
            case .link(let problem):
                problem.message
            case .unavailable:
                "We couldn't check that link. Check your connection and try again."
            case .rateLimited:
                ServerRateLimit.message
            case .notSaved:
                "That calendar couldn't be saved on this phone. Try again."
            }
        }
    }

    /// The API takes at most this many links in one request.
    nonisolated static let maxLinks = 10

    /// Events younger than this are not fetched again by the scheduled
    /// checks. User decision 2026-11-21: pasted links are the slow fallback
    /// (Connect Google is the fast path). The API caches each calendar for 5
    /// minutes too, so with Today's minute loop an event added to a calendar
    /// shows within about 5 minutes, up to about 10 when another phone keeps
    /// the same link's cache entry warm. A pull, adding a link and a return to
    /// the foreground with stale events ask the API to read the links again
    /// (`fresh`). That is one scheduled request every 5 minutes, far under
    /// the API's calendar limit of 20 a minute per network.
    static let refreshInterval: TimeInterval = 5 * 60

    /// The user's links in use, oldest first: at most `maxLinks`.
    private(set) var links: [CalendarLink] = []
    /// Every link, oldest first, for Settings (task 237 rework): sync can
    /// leave more than `maxLinks` (this phone's own beside an account's
    /// ten); those past the first are not read for Today.
    private(set) var allLinks: [CalendarLink] = []
    /// The latest events, from the cache or the network.
    private(set) var snapshot: EventsSnapshot?
    /// The API's rate limit asked to wait until then: refreshes are not
    /// sent before it (adding a link in Settings still is).
    @ObservationIgnored private(set) var retryNotBefore: Date?

    @ObservationIgnored private let api: SeasignAPI
    @ObservationIgnored private let store: EventsStore
    /// The store's container, kept alive as long as this model (task 252
    /// item 6): a refresh in flight (one sync's `onApplied` starts, say)
    /// reads and writes the store after its await; had the container gone
    /// meanwhile (a test's in-memory one, at the test's end), SwiftData
    /// destroys the models still held and the next read of one traps.
    @ObservationIgnored private let container: ModelContainer
    @ObservationIgnored private let timeZone: @MainActor () -> TimeZone
    @ObservationIgnored private let now: @Sendable () -> Date
    /// Set for the DEBUG sample: nothing is fetched and nothing is dropped.
    @ObservationIgnored private var isFrozen = false
    /// Requests sent by `refresh` so far; each request's number is the count
    /// once it is sent.
    @ObservationIgnored private var requestsSent = 0
    /// The newest fresh request whose answer was shown. A fresh answer to an
    /// older request is dropped (a return's slow answer landing after a
    /// later pull's).
    @ObservationIgnored private var freshShown: Int?
    /// A scheduled answer to a request numbered this or lower is dropped:
    /// one sent before a scheduled answer that was shown (a hung request
    /// after the zone went A, B, A), and one sent before a fresh answer was
    /// shown, which may come from the API's cache and is never newer than
    /// that fresh answer (on a return to the foreground the minute loop and
    /// the return can both ask at once). A fresh answer is not dropped for a
    /// scheduled one: it was read again, the scheduled one maybe not.
    ///
    /// This mark clears with the snapshot, so a scheduled answer still out
    /// can fill an empty Today; `freshShown` is kept, so a fresh answer
    /// that hung across zone changes (A, B, A) never replaces a newer one
    /// shown since. Only answers that were shown count, so a request that
    /// fails (a 429, say) or whose answer was out of date never hides
    /// another. No links or zone need comparing: an answer for other links
    /// or another zone is dropped as out of date anyway, and a newer answer
    /// for more links (one added, then removed) still holds newer events for
    /// the older one's links, since a removed link never comes back with the
    /// same id.
    @ObservationIgnored private var scheduledShownThrough: Int?
    /// Whether the app is in the foreground (its scene active), as Today
    /// last told it (`setAppActive`). While it is not, a check without
    /// `force` (the minute loop's turn, a zone change) sends nothing: on a
    /// return after a while in the background the loop's expired sleep can
    /// run before the scene goes active (measured in task 164), and its
    /// answer, maybe from the API's cache, landing first made the return
    /// read the events as not due, so no fresh request went out. Skipped
    /// checks are made up on the return, whose `isDue` covers every reason
    /// such a check sends.
    @ObservationIgnored private(set) var isAppActive = true

    /// `timeZone` is asked each time events are fetched or shown: the zip's
    /// zone when a zip is set, otherwise the phone's (see `EventZone`).
    init(
        api: SeasignAPI = SeasignAPI(),
        context: ModelContext,
        timeZone: @escaping @MainActor () -> TimeZone,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.api = api
        self.store = EventsStore(context: context)
        self.container = context.container
        self.timeZone = timeZone
        self.now = now
        loadLinks()
        if links.isEmpty {
            // Events without a link to belong to are never shown or kept.
            if store.cachedEvents() != nil { store.cache(nil) }
        } else {
            snapshot = store.cachedEvents()?.pruned(at: now())
        }
    }

    /// Under a calendar Settings lists past the first `maxLinks` (task 237
    /// rework; wording approved by the user on 2026-11-30).
    nonisolated static let notInUseNote = "Not in use: Today shows the first 10 calendars. Remove a calendar to use this one."

    /// False for a link past the first `maxLinks`: listed in Settings so it
    /// can be removed, not read for Today.
    func isInUse(_ link: CalendarLink) -> Bool {
        links.contains { $0.id == link.id }
    }

    var canAddLink: Bool {
        allLinks.count < Self.maxLinks
    }

    /// Whether this is the DEBUG sample (`-debugEvents YES`), whose links
    /// are made up and must never be sent. Always false in a Release build.
    var isSample: Bool {
        isFrozen
    }

    /// The next events for Today at `now`, in the events' time zone, with
    /// times in the phone's 12- or 24-hour form (`clock`). Empty while the
    /// cached events belong to another time zone.
    func labels(now: Date, clock: ClockStyle, limit: Int = 3) -> [EventLabel] {
        let zone = timeZone()
        return EventPicker.next(upcoming(now: now), now: now, limit: limit).map {
            EventLabel(event: $0, now: now, timeZone: zone, clock: clock)
        }
    }

    /// The events that have not ended, soonest first, in the events' time
    /// zone; empty while the cached events belong to another zone. Today
    /// merges these with the Google events (`TodayEvents`).
    func upcoming(now: Date) -> [UpcomingEvent] {
        guard let snapshot, isFrozen || snapshot.timezone == timeZone().identifier else { return [] }
        return EventPicker.upcoming(snapshot.events, now: now)
    }

    /// How the last read of `link` went; nil if it has not been read yet.
    func status(for link: CalendarLink) -> LinkStatus? {
        snapshot?.status(for: link.id)
    }

    /// Whether the events are due for a check: there are links and the
    /// events are missing, lack a link, belong to another zone or are at
    /// least `refreshInterval` old. It does not look at whether the app is
    /// active or at a hold (a scheduled check would still skip then). Today
    /// reads it as the app comes back to the foreground, to decide whether
    /// that return asks with `force`.
    var isDue: Bool {
        guard !isFrozen, !links.isEmpty else { return false }
        guard let snapshot, snapshot.timezone == timeZone().identifier else { return true }
        let coversEveryLink = Set(snapshot.statuses.map(\.link)) == Set(links.map(\.id))
        return !coversEveryLink || now().timeIntervalSince(snapshot.fetchedAt) >= Self.refreshInterval
    }

    /// Fetches the events of every link unless the current ones are fresh. If
    /// the request fails as a whole, what is on screen stays.
    ///
    /// `force` (the pull, a return to the foreground with stale events) asks
    /// even when the events are fresh, and asks the API to read the links
    /// again instead of answering from its cache. A 429's delay still holds
    /// it back.
    func refresh(force: Bool = false) async {
        guard !isFrozen else { return }
        let zone = timeZone().identifier
        guard !links.isEmpty else {
            setSnapshot(nil)
            return
        }
        // All-day events were placed in the zone they were asked for.
        if let snapshot, snapshot.timezone != zone {
            setSnapshot(nil)
        }
        let ids = links.map(\.id)
        if let snapshot {
            let pruned = snapshot.pruned(at: now())
            if pruned != snapshot { setSnapshot(pruned) }
            let coversEveryLink = Set(pruned.statuses.map(\.link)) == Set(ids)
            if !force, coversEveryLink, now().timeIntervalSince(pruned.fetchedAt) < Self.refreshInterval {
                return
            }
        }
        // In the background, or not yet active again: the return asks.
        if !force, !isAppActive { return }
        if let retryNotBefore, now() < retryNotBefore { return }
        let fresh = force
        requestsSent += 1
        let number = requestsSent
        let holdAtStart = retryNotBefore
        let answer: CalendarAnswer
        do {
            answer = try await api.calendarEvents(links: links.map(\.url), timezone: zone, fresh: fresh)
        } catch {
            // What is on screen stays; after a 429 nothing is asked again
            // until the delay has passed.
            if case .rateLimited(let seconds)? = error as? SeasignAPI.CalendarFailure { hold(seconds) }
            return
        }
        answered(holdAtStart: holdAtStart)
        // A newer answer has been shown since this request went out.
        if fresh {
            if let freshShown, freshShown > number { return }
        } else {
            if let scheduledShownThrough, scheduledShownThrough >= number { return }
        }
        // The links or the zone may have changed while the request was in
        // flight; whatever changed them asks again.
        guard ids == links.map(\.id), zone == timeZone().identifier else { return }
        setSnapshot(.make(from: answer, links: ids, timezone: zone, previous: snapshot, now: now()))
        if fresh {
            freshShown = number
            // Every request sent by now, this one's answer included.
            scheduledShownThrough = requestsSent
        } else {
            scheduledShownThrough = max(scheduledShownThrough ?? 0, number)
        }
    }

    /// Checks a link typed in Settings by asking the API to read it, and
    /// saves it. Throws an `AddProblem`, storing nothing.
    func add(name: String, link: String) async throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw AddProblem.missingName }
        guard !url.isEmpty else { throw AddProblem.missingLink }
        try checkRoom(for: url)

        let zone = timeZone().identifier
        let holdAtStart = retryNotBefore
        let answer: CalendarAnswer
        do {
            // Fresh: the link may have been cached by an earlier try.
            answer = try await api.calendarEvents(links: [url], timezone: zone, fresh: true)
        } catch SeasignAPI.CalendarFailure.rateLimited(let seconds) {
            hold(seconds)
            throw AddProblem.rateLimited
        } catch {
            throw AddProblem.unavailable
        }
        answered(holdAtStart: holdAtStart)
        guard let status = answer.calendars.first(where: { $0.index == 0 }) else {
            throw AddProblem.unavailable
        }
        guard status.ok else {
            throw AddProblem.link(status.error ?? .fetchFailed)
        }
        // The list may have changed while the request was in flight.
        try checkRoom(for: url)

        let added = CalendarLink(name: name, url: url, createdAt: now())
        guard store.insert(added) else { throw AddProblem.notSaved }
        loadLinks()

        // Show the new calendar's events without asking a second time.
        let fresh = EventsSnapshot.make(from: answer, links: [added.id], timezone: zone, previous: nil, now: now())
        if zone == timeZone().identifier {
            if var merged = snapshot, merged.timezone == zone {
                merged.events = EventPicker.upcoming(merged.events + fresh.events, now: now())
                merged.statuses += fresh.statuses
                setSnapshot(merged)
            } else {
                setSnapshot(fresh)
            }
        }
        // A snapshot that lacks another link's status is refetched here.
        await refresh()
    }

    /// Sync changed the links in the store (task 237): read them again at
    /// once (no removed row is held a moment longer); a link removed
    /// elsewhere leaves Today at once. True when the set of links changed,
    /// so the caller refreshes and a new one is read.
    @discardableResult
    func reloadLinksFromStore() -> Bool {
        guard !isFrozen else { return false }
        let before = links.map(\.id)
        loadLinks()
        let after = links.map(\.id)
        guard before != after else { return false }
        var next = links.isEmpty ? nil : snapshot
        for gone in Set(before).subtracting(after) { next = next?.removing(link: gone) }
        if next != snapshot { setSnapshot(next) }
        return true
    }

    /// Removes a link and its events from Today at once, then refreshes.
    func remove(_ link: CalendarLink) async {
        let id = link.id
        guard store.delete(link) else { return }
        loadLinks()
        setSnapshot(links.isEmpty ? nil : snapshot?.removing(link: id))
        await refresh()
    }

    /// Today's scene went active (`true`) or left it (`false`). Today calls
    /// this before it reads `isDue` on a return, and as it appears.
    func setAppActive(_ active: Bool) {
        isAppActive = active
    }

    /// Our API's 429 asked to wait `seconds`: no refresh is sent before then.
    /// The day screen (`DayModel`) records its own 429s here too, so the
    /// delay holds for Today and for the day screen opened again.
    func hold(_ seconds: Int) {
        retryNotBefore = now().addingTimeInterval(TimeInterval(seconds))
    }

    /// A request sent while `retryNotBefore` was `holdAtStart` was answered:
    /// the API let it through, so the hold is over, unless a 429 (another of
    /// Today's requests, the day screen's) set a new hold while this one was
    /// out and it has not passed. This answer is no news about that limit.
    /// The same rule as `GoogleCalendarModel.answered(holdAtStart:)`.
    private func answered(holdAtStart: Date?) {
        if let retryNotBefore, retryNotBefore != holdAtStart, now() < retryNotBefore { return }
        retryNotBefore = nil
    }

    private func checkRoom(for url: String) throws {
        guard allLinks.count < Self.maxLinks else { throw AddProblem.limitReached }
        guard !allLinks.contains(where: { $0.url == url }) else { throw AddProblem.alreadyAdded }
    }

    private func loadLinks() {
        allLinks = store.allLinks()
        links = Array(allLinks.prefix(Self.maxLinks))
    }

    private func setSnapshot(_ value: EventsSnapshot?) {
        // Nothing is shown, so a scheduled answer still out may fill it. An
        // older fresh answer still may not: `freshShown` is kept.
        if value == nil {
            scheduledShownThrough = nil
        }
        guard value != snapshot else { return }
        snapshot = value
        store.cache(value)
    }
}

/// What on Today asks for the pasted-link events, and whether it asks with
/// `force` (`EventsModel.refresh(force:)`: sent even when the events are
/// fresh, and read again by the API instead of from its 5-minute cache).
/// Today passes each of its calls through here, so the choice is tested.
enum EventsRefreshTrigger: Equatable {
    /// The minute loop shared with the sky: a scheduled check, never forced.
    case minuteLoop
    /// The app came back to the foreground; `isDue` is `EventsModel.isDue`
    /// read as it did, before anything else is asked.
    case returnToForeground(isDue: Bool)
    /// The pull above the horizon.
    case pull
    /// The events' time zone changed (a zip saved or removed).
    case zoneChange

    var force: Bool {
        switch self {
        case .minuteLoop, .zoneChange: false
        case .returnToForeground(let isDue): isDue
        case .pull: true
        }
    }
}

#if DEBUG
extension EventsModel {
    /// Debug-only (`-debugEvents YES`): two sample links and three sample
    /// events for screenshots, held in a store that lives in memory. Nothing
    /// is fetched and the user's own store is not touched.
    static func sample(now: Date = Date(), timeZone: TimeZone = .current) throws -> EventsModel {
        let context = ModelContext(try SeasignSchema.inMemoryContainer())
        let family = CalendarLink(name: "Family", url: "https://calendar.example.com/sample/family.ics", createdAt: now)
        let work = CalendarLink(name: "Work", url: "webcal://cal.example.org/sample/work", createdAt: now.addingTimeInterval(1))
        context.insert(family)
        context.insert(work)
        // `-debugSyncOverflow YES`: 10 more, so two are not in use.
        if UserDefaults.standard.bool(forKey: "debugSyncOverflow") {
            for index in 0..<10 {
                context.insert(CalendarLink(name: "Club \(index + 1)", url: "https://calendar.example.com/sample/club\(index).ics", createdAt: now.addingTimeInterval(Double(10 + index))))
            }
        }
        try context.save()

        let model = EventsModel(context: context, timeZone: { timeZone }, now: { now })
        model.isFrozen = true

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        // The next quarter hour, so the first event is never already over.
        let soon = Date(timeIntervalSinceReferenceDate: (now.timeIntervalSinceReferenceDate / 900).rounded(.up) * 900 + 900)
        let tomorrow = calendar.startOfDay(for: now).addingTimeInterval(26 * 3600)
        let tomorrowStart = calendar.startOfDay(for: tomorrow)
        model.snapshot = EventsSnapshot(
            events: [
                UpcomingEvent(link: family.id, title: "Hanna's show", start: soon, end: soon.addingTimeInterval(3600), allDay: false),
                UpcomingEvent(link: work.id, title: "Submit work hours for stage", start: soon.addingTimeInterval(5400), end: soon.addingTimeInterval(7200), allDay: false),
                UpcomingEvent(
                    link: family.id,
                    title: "Brush pets teeth",
                    start: tomorrowStart,
                    end: tomorrowStart.addingTimeInterval(86400),
                    allDay: true,
                    date: SkySnapshot.localDateString(for: tomorrowStart, in: timeZone)
                ),
            ],
            statuses: [
                .init(link: family.id, status: LinkStatus(problem: nil, partial: true)),
                .init(link: work.id, status: LinkStatus(problem: .fetchFailed, partial: false)),
            ],
            timezone: timeZone.identifier,
            fetchedAt: now
        )
        return model
    }

    /// Debug-only (`-debugSeedLink <link>`): one link named "Seeded", held in
    /// a store that lives in memory and asked for from the API like any
    /// other, so the requests a launch and a return send can be counted
    /// without typing a link (task 164). For a public calendar only, never a
    /// private link. The user's own store is not touched, so every launch
    /// starts without cached events.
    static func seeded(link: String, timeZone: @escaping @MainActor () -> TimeZone) throws -> EventsModel {
        let context = ModelContext(try SeasignSchema.inMemoryContainer())
        context.insert(CalendarLink(name: "Seeded", url: link, createdAt: Date()))
        try context.save()
        return EventsModel(context: context, timeZone: timeZone)
    }
}
extension EventLabel {
    /// The v12 mockup's four event titles (`design-ideas/v12-imago/`).
    static let mockupTitles = [
        "Hanna\u{2019}s Show", "Wearables and sensing demo", "Submit hours for studio payroll", "Night Workout",
    ]

    /// Debug-only (`-debugMockupEvents YES`): the four events of the v12
    /// mockup, 11:00 AM, 1:00 PM, 6:45 PM and 8:15 PM on the screen's day,
    /// worded for `now`, so Today can be set beside the mockup's stills at
    /// any debug time. `titles` replaces the titles and sets how many there
    /// are (up to four, in the same slots), for checking real-text cases.
    static func mockupSamples(
        now: Date, timeZone: TimeZone, clock: ClockStyle, titles: [String] = mockupTitles
    ) -> [EventLabel] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let today = calendar.startOfDay(for: now)
        let link = UUID()
        let starts: [TimeInterval] = [11 * 3600, 13 * 3600, 18 * 3600 + 45 * 60, 20 * 3600 + 15 * 60]
        return zip(starts, titles).map { offset, title in
            let start = today.addingTimeInterval(offset)
            let event = UpcomingEvent(link: link, title: title, start: start, end: start.addingTimeInterval(3600), allDay: false)
            return EventLabel(event: event, now: now, timeZone: timeZone, clock: clock)
        }
    }
}
#endif
