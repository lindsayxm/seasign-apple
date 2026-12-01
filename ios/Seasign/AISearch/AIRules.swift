import Foundation

/// Who found an AI-found item, as stored in `FeedItem.providerRaw` and
/// `SavedItem.providerRaw`, for the reading view's "Found by" line. Since
/// task 230 every search runs on Seasign's own Claude key, so new items are
/// always `anthropic`; items found by an earlier build on the person's own
/// key may name another provider, and keep saying so. There is no choice of
/// provider any more.
enum AIProvider: String, CaseIterable, Codable, Sendable {
    case anthropic
    case openai
    case gemini
    case perplexity

    /// The provider's name as people know it.
    var displayName: String {
        switch self {
        case .anthropic: "Anthropic"
        case .openai: "OpenAI"
        case .gemini: "Google Gemini"
        case .perplexity: "Perplexity"
        }
    }

    /// Who runs every search now: Claude, on Seasign's key.
    static let seasign = AIProvider.anthropic
}

/// The pill toggle in Settings: the user's own list only, or the list plus
/// what AI search (Claude, on Seasign's key) finds on their interests.
enum AIMode: String, Codable, Sendable {
    case myList = "my_list"
    case aiSearch = "ai_search"
}

/// Where a feed item came from. Raw values are stored in `FeedItem` and `SavedItem`.
enum FeedOrigin: String, Codable, Sendable {
    /// A site the user follows.
    case site
    /// Found by AI search through `POST /v1/discover`.
    case ai
}

/// The interests typed in Settings, as the API takes them.
///
/// The API (`cleanInterest` in `api/src/routes/discover.ts`) takes at most
/// 400 UTF-16 units as sent, then, after collapsing white space and dropping
/// control and direction characters, 1 to 80 code points. `SiteText.clean`
/// already drops everything that cleaning would, so what is sent is what
/// the API measures, and it is measured the same way here: Unicode scalars
/// (code points) and UTF-16 units, not Swift `Character`s. A flag is two
/// scalars, a family emoji seven; an interest is never cut inside one.
enum InterestList {
    static let maxCount = 20
    /// Unicode scalars (the API's code points), after cleaning.
    static let maxLength = 80
    /// UTF-16 units, as sent.
    static let maxUTF16 = 400

    /// What was left out or shortened while reading the typed text.
    struct Trim: Equatable, Sendable {
        /// Interests beyond `maxCount` that were dropped.
        var dropped = 0
        /// Interests cut to fit `maxLength`.
        var shortened = 0
        /// Interests left out because even their first character is over
        /// the limit (one character built from more than 80 code points),
        /// so no cut can make them fit.
        var tooLong = 0

        var isEmpty: Bool { dropped == 0 && shortened == 0 && tooLong == 0 }

        /// Fixed text for Settings.
        var message: String? {
            var parts: [String] = []
            if dropped > 0 {
                parts.append("Only the first \(InterestList.maxCount) interests are used.")
            }
            if shortened > 0 {
                parts.append("Interests are cut to \(InterestList.maxLength) characters (an emoji can count as several).")
            }
            if tooLong > 0 {
                parts.append(tooLong == 1
                    ? "One interest is too long to use and was left out."
                    : "\(tooLong) interests are too long to use and were left out.")
            }
            return parts.isEmpty ? nil : parts.joined(separator: " ")
        }
    }

    struct Parsed: Equatable, Sendable {
        var interests: [String]
        var trim: Trim
    }

    /// Whether the API takes `interest` as it stands (already cleaned).
    static func fits(_ interest: String) -> Bool {
        let scalars = interest.unicodeScalars.count
        return scalars >= 1 && scalars <= maxLength && interest.utf16.count <= maxUTF16
    }

    /// The longest run of whole characters from the start that fits, with
    /// trailing spaces trimmed; empty when not even the first character fits.
    static func cut(_ interest: String) -> String {
        var scalars = 0
        var utf16 = 0
        var end = interest.startIndex
        for character in interest {
            let nextScalars = scalars + character.unicodeScalars.count
            let nextUTF16 = utf16 + character.utf16.count
            guard nextScalars <= maxLength, nextUTF16 <= maxUTF16 else { break }
            scalars = nextScalars
            utf16 = nextUTF16
            end = interest.index(after: end)
        }
        return String(interest[..<end]).trimmingCharacters(in: .whitespaces)
    }

    /// Splits on commas, cleans each piece like site text (white space
    /// collapsed, invisible characters dropped), drops empty ones and
    /// repeats that differ only in case (the first spelling wins), cuts each
    /// to fit the API's limits on a character boundary (or leaves it out
    /// when no cut can), and keeps the first `maxCount`.
    static func parse(_ typed: String) -> Parsed {
        var trim = Trim()
        var seen = Set<String>()
        var result: [String] = []
        for piece in typed.split(separator: ",", omittingEmptySubsequences: false) {
            var interest = SiteText.clean(String(piece), limit: Int.max)
            guard !interest.isEmpty else { continue }
            if !fits(interest) {
                interest = cut(interest)
                guard !interest.isEmpty else {
                    trim.tooLong += 1
                    continue
                }
                trim.shortened += 1
            }
            guard seen.insert(interest.lowercased()).inserted else { continue }
            if result.count == maxCount {
                trim.dropped += 1
                continue
            }
            result.append(interest)
        }
        return Parsed(interests: result, trim: trim)
    }
}

/// Days and time zones for AI search.
enum SearchDay {
    /// The server counts one search per account per UTC day: the next UTC
    /// midnight after `date`, when the next search can be new.
    static func nextUTCDay(after date: Date) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let start = calendar.startOfDay(for: date)
        return calendar.date(byAdding: .day, value: 1, to: start) ?? date.addingTimeInterval(86_400)
    }

    /// Whole seconds from `date` to the next UTC midnight, at least 1.
    static func secondsToNextUTCDay(after date: Date) -> Int {
        max(1, Int(nextUTCDay(after: date).timeIntervalSince(date).rounded(.up)))
    }

    /// The zone's identifier when it is an IANA name the API can read
    /// (`America/Chicago`, `UTC`); nil for anything else, such as
    /// `GMT-0500`, which the API would refuse.
    static func ianaName(_ timeZone: TimeZone) -> String? {
        ianaName(identifier: timeZone.identifier)
    }

    /// The API checks `timezone` with `Intl.DateTimeFormat` and a 64
    /// character limit, and answers 400 to a name it does not know, which
    /// would refuse every search. So only a name that is certainly one of
    /// the IANA database's is sent: UTC under any of its names (sent as
    /// `UTC`), or, in at most 64 characters of letters, digits, `/`, `_`,
    /// `-` and `+`, a name Foundation lists as known or an `Area/Place` name
    /// in one of the database's areas that `TimeZone(identifier:)`
    /// recognises unchanged (Foundation's known list has `Asia/Calcutta`
    /// but not `Asia/Kolkata`, which `TimeZone(identifier:)` accepts).
    /// Anything else (offset zones such as `GMT-0500`, abbreviations such
    /// as `CST`, whose acceptance depends on the server's time zone data,
    /// unknown names) is nil and the field is left out; the API then
    /// counts days in UTC.
    static func ianaName(identifier: String) -> String? {
        // Foundation names UTC "GMT"; both are UTC to the API.
        if ["GMT", "UTC", "Etc/UTC", "Etc/GMT"].contains(identifier) { return "UTC" }
        guard (1...64).contains(identifier.utf16.count),
              identifier.unicodeScalars.allSatisfy(isNameScalar)
        else { return nil }
        if TimeZone.knownTimeZoneIdentifiers.contains(identifier) { return identifier }
        guard let area = identifier.split(separator: "/", omittingEmptySubsequences: false).first,
              ianaAreas.contains(String(area)),
              identifier.contains("/"),
              TimeZone(identifier: identifier)?.identifier == identifier
        else { return nil }
        return identifier
    }

    /// The geographic areas of the IANA database's `Area/Place` names.
    private static let ianaAreas: Set<String> = [
        "Africa", "America", "Antarctica", "Arctic", "Asia", "Atlantic",
        "Australia", "Europe", "Indian", "Pacific",
    ]

    private static func isNameScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "A"..."Z", "a"..."z", "0"..."9", "/", "_", "-", "+": true
        default: false
        }
    }
}

/// What is known about the session token in the Keychain (sign-in, task
/// 14). The token itself is never held here.
enum SessionStatus: Equatable, Sendable {
    /// A token is stored: signed in.
    case present
    /// The Keychain answered that no token is stored: signed out.
    case absent
    /// The Keychain could not be read (for one, before the phone's first
    /// unlock after a restart). Nothing is sent until it can be read.
    case unknown
}

/// THE HARD RULE (`memory/decisions/2026-11-24-subscription-gate-and-ai-lapse-rule.md`):
/// no AI on anything but an active subscription, ever, so that nothing is
/// charged once a subscription has lapsed. Since task 229 (two prices,
/// `plans/2026-11-27-two-tiers-and-own-ai-key.md`) AI search is the 5.99
/// tier's alone, and since task 230 it runs on Seasign's own key behind a
/// session, which the server checks again. This is the one place that
/// decides; `SearchGate` (every search, automatic or manual),
/// `AISearchModel.run` (on the fresh read before each send) and
/// `AIPrecondition` (the toggle, its message, `isActive` and so the display
/// of AI-found items) all ask it.
enum AIRule {
    /// The subscription's half: true only for Subscribed AND the `ai` tier.
    /// The 2.99 tier (`base`), free, lapsed and unknown (including "not read
    /// yet" and a product this build does not know) all say no.
    static func mayRun(_ access: SubscriptionAccess) -> Bool {
        access.state == .subscribed && access.tier == .ai
    }

    /// Whether a `POST /v1/discover` request may be sent at all: Subscribed,
    /// on the AI tier, signed in (a session token is stored) and the person
    /// has confirmed once that their interests go to Anthropic. All four, no
    /// defaults.
    static func maySend(subscription: SubscriptionAccess, signedIn: Bool, confirmed: Bool) -> Bool {
        mayRun(subscription) && signedIn && confirmed
    }
}

/// Whether AI search can be switched on, and if not, why. The one-time
/// confirmation is not here: the toggle asks for it (`AISharingNotice`).
enum AIPrecondition: Equatable, Sendable {
    case ready
    case needsInterests
    /// No session token: sign-in (task 14) has not happened or has ended.
    case signInNeeded
    /// The Keychain cannot be read right now; the token may well be there.
    case sessionUnreadable
    /// No subscription was ever bought (`SubscriptionState.free`).
    case subscriptionNeeded
    /// The subscription has lapsed (`SubscriptionState.lapsed`, billing
    /// retry included).
    case subscriptionNotActive
    /// The subscription could not be checked, or has not been yet
    /// (`SubscriptionState.unknown`).
    case subscriptionUnchecked
    /// Subscribed to the 2.99 tier, which has no AI search (task 229).
    /// Settings shows the 5.99 plan's price and ADD AI SEARCH beside it.
    case aiTierNeeded

    /// The subscription comes first, then the sign-in, then the interests.
    init(subscription: SubscriptionAccess, session: SessionStatus, interests: [String]) {
        guard AIRule.mayRun(subscription) else {
            switch (subscription.state, subscription.tier) {
            case (.free, _): self = .subscriptionNeeded
            case (.lapsed, _): self = .subscriptionNotActive
            case (.subscribed, .base): self = .aiTierNeeded
            // Unknown, and Subscribed without a tier this rule allows.
            default: self = .subscriptionUnchecked
            }
            return
        }
        switch session {
        case .absent: self = .signInNeeded
        case .unknown: self = .sessionUnreadable
        case .present: self = interests.isEmpty ? .needsInterests : .ready
        }
    }

    /// Whether the pill is held on Use My List (anything but interests,
    /// which the person can add right there).
    var locksToggle: Bool {
        self != .ready && self != .needsInterests
    }

    /// Shown next to the toggle while it cannot move to Let AI Search.
    var message: String? {
        switch self {
        case .subscriptionNeeded: "AI search needs a subscription."
        case .subscriptionNotActive: "AI search is off because your subscription isn't active."
        case .subscriptionUnchecked: "AI search waits until your subscription can be checked."
        // The approved line names the 5.99 plan's own price, which this pure
        // rule does not have; Settings shows that line
        // (`UpgradeWords.aiPlanLine`) in place of this one whenever it can.
        case .aiTierNeeded: UpgradeWords.aiPlanLineWithoutPrice
        case .signInNeeded: "AI search needs you to sign in."
        case .sessionUnreadable: "AI search waits until your sign-in can be read on this phone."
        case .needsInterests: "Add at least one interest below to let AI search."
        case .ready: nil
        }
    }
}

/// The line in the AI section and the one-time confirmation the first time
/// AI search is turned on (the user's decision of 2026-11-27).
enum AISharingNotice {
    /// Always shown in the AI section (the user's wording).
    static let line = "AI search sends your interests to Anthropic's Claude."
    /// The confirmation's title, buttons and message (approved by the user
    /// on 2026-11-30).
    static let title = "Send your interests to Anthropic?"
    static let message = "AI search sends your interests to Anthropic's Claude, which searches the web for new articles on them. Your interests are kept in your Seasign account. Seasign asks you once."
    static let confirm = "Turn on AI search"
    static let decline = "Not now"
}

/// The line on a phone that took Let AI Search from another phone (task
/// 247: the mode syncs) but has not given its own one-time confirmation
/// here (`aiSharingConfirmed` is this phone's and never syncs), so the pill
/// shows Use My List and Search now is off (task 254; wording approved by
/// the user on 2026-11-30). Text only: it enables nothing, and moving the
/// pill still asks the confirmation (`AISharingNotice`).
enum AIConfirmHereNotice {
    static let line = "Turn on Let AI Search on this iPhone to use it here."

    /// The line, only when the stored choice is Let AI Search, an interest
    /// is set, this phone has not confirmed, and every other precondition
    /// is met (so no other reason line shows). `.ready` already needs the
    /// AI tier and a session (`AIRule.mayRun`), so a free, 2.99, lapsed,
    /// unknown or signed-out phone never gets it and keeps its own line.
    static func line(storedMode: AIMode, interests: [String], confirmed: Bool, precondition: AIPrecondition) -> String? {
        guard storedMode == .aiSearch, !interests.isEmpty, !confirmed, precondition == .ready else { return nil }
        return line
    }
}

/// Why a search was not sent, or what went wrong with one.
enum AISearchProblem: Equatable, Sendable {
    /// 400 `invalid_request`.
    case invalidRequest
    /// 401: the session has ended. The token is deleted (signed out).
    case sessionEnded
    /// 403 `subscription_required`: the server sees no active subscription.
    case subscriptionRequired
    /// 403 `ai_plan_required`: active, but the plan without AI search.
    case aiPlanRequired
    /// Seasign's own per-network limit (429 `rate_limited`).
    case limitedByServer
    /// 429 `daily_limit_reached`: the day's search was used. When the next
    /// one can run is `AISearchModel.nextSearchAt`, not kept here, so the
    /// message stays fixed and the stored value round-trips.
    case dailyLimitReached
    case providerError
    case timeout
    case internalError
    /// 503: accounts, the subscription check or AI search are not available
    /// on the server right now. Never read as a lapse.
    case serviceUnavailable
    /// The server could not be reached or sent something unreadable.
    case unavailable

    /// Nil for `signedOut`: nothing was sent, and the toggle's own message
    /// already says that sign-in is needed.
    init?(_ failure: SeasignAPI.DiscoverFailure) {
        switch failure {
        case .signedOut: return nil
        case .invalidRequest: self = .invalidRequest
        case .sessionEnded: self = .sessionEnded
        case .subscriptionRequired: self = .subscriptionRequired
        case .aiPlanRequired: self = .aiPlanRequired
        case .limitedByServer: self = .limitedByServer
        case .dailyLimitReached: self = .dailyLimitReached
        case .providerError: self = .providerError
        case .timeout: self = .timeout
        case .internalError: self = .internalError
        case .serviceUnavailable: self = .serviceUnavailable
        case .unavailable: self = .unavailable
        }
    }

    /// Shown in Settings' AI section only, never on Today. Fixed text: it
    /// never holds a token or anything the server sent.
    var message: String {
        switch self {
        case .invalidRequest:
            "Seasign's server refused the search. Check your interests and try again."
        case .sessionEnded:
            "Your sign-in has ended. Sign in again to use AI search."
        case .subscriptionRequired:
            "AI search is off because your subscription isn't active."
        case .aiPlanRequired:
            UpgradeWords.aiPlanLineWithoutPrice
        case .limitedByServer:
            "Too many searches from this network. Try again in a minute."
        case .dailyLimitReached:
            "Today's AI search has been used."
        case .providerError:
            "The search couldn't be completed. It counts as today's search."
        case .timeout:
            "The search took too long. It counts as today's search."
        case .internalError:
            "Seasign's server had a problem with the search. It may count as today's search."
        case .serviceUnavailable:
            "AI search isn't available right now. Try again later."
        case .unavailable:
            "We couldn't reach Seasign's server. Check your connection."
        }
    }

    /// The server refused AI search for this account (a lapse or the plan
    /// without AI, as it sees it): AI is off on this phone, across
    /// relaunches, until a search succeeds or a subscription read answers
    /// anything but the AI tier (so a renewal or upgrade after it is not
    /// locked out) (AI-found items hidden, no automatic searches).
    var turnsAIOff: Bool {
        self == .subscriptionRequired || self == .aiPlanRequired
    }

    /// Stored in `Settings.aiLastProblemRaw` so the message survives a
    /// relaunch. Values earlier builds stored (`invalid_key` and the like)
    /// read as no problem.
    var rawValue: String {
        switch self {
        case .invalidRequest: "invalid_request"
        case .sessionEnded: "session_ended"
        case .subscriptionRequired: "subscription_required"
        case .aiPlanRequired: "ai_plan_required"
        case .limitedByServer: "server_rate_limited"
        case .dailyLimitReached: "daily_limit_reached"
        case .providerError: "provider_error"
        case .timeout: "timeout"
        case .internalError: "internal_error"
        case .serviceUnavailable: "service_unavailable"
        case .unavailable: "unavailable"
        }
    }

    static let all: [AISearchProblem] = [
        .invalidRequest, .sessionEnded, .subscriptionRequired, .aiPlanRequired, .limitedByServer,
        .dailyLimitReached, .providerError, .timeout, .internalError, .serviceUnavailable, .unavailable,
    ]

    init?(rawValue: String) {
        guard let match = Self.all.first(where: { $0.rawValue == rawValue }) else { return nil }
        self = match
    }
}

/// Whether a search may be sent now. Pure, so every rule is tested on its own.
///
/// There is no cap on the phone: the server allows one search per account
/// per UTC day and answers later requests that day with the kept result.
/// Each request still costs the server a session read, the AI gate (which
/// may ask Apple) and a database write, so automatic searches wait for
/// `notBefore` (the server's wait, kept across relaunches: the next UTC day
/// after a result or a search that used the day, or the wait after a "try
/// later" failure; see `AISearchModel`), stop after a 403, and stop after a
/// 400 until the interests change. "Search now" waits for none of these;
/// the server decides.
struct SearchGate: Equatable, Sendable {
    enum Trigger: Sendable {
        /// A feed refresh (launch, return to the foreground): waits for `notBefore`.
        case automatic
        /// "Search now" in Settings: does not wait; the server decides.
        case manual
    }

    enum Decision: Equatable, Sendable {
        case send
        /// `AIRule` says no: not subscribed, or not on the AI tier (the hard rule).
        case notSubscribed
        /// No session token (or it cannot be read now).
        case signedOut
        /// The person has not confirmed that interests go to Anthropic.
        case notConfirmed
        case myListMode
        case notReady(AIPrecondition)
        case alreadySearching
        /// The server refused AI for this account; only Search now retries.
        case refusedByServer
        /// A 400 came back for these interests; only Search now retries
        /// until they change.
        case heldAfterInvalidRequest
        case tooSoon(until: Date)
    }

    /// Checked before anything else (`AIRule`). No defaults on the first
    /// three, so no caller can leave one out. `AISearchModel` passes the
    /// answer of a read made just before the send.
    var subscription: SubscriptionAccess
    var session: SessionStatus
    var confirmed: Bool
    var mode: AIMode
    var interests: [String]
    var isSearching: Bool
    /// The server refused AI for this account (403) since the last success.
    var refusedByServer: Bool = false
    /// A 400 came back and the interests have not changed since.
    var heldAfterInvalidRequest: Bool = false
    /// Automatic searches wait until then (the day's result is in, the
    /// server's `Retry-After`, or the wait after a "try later" failure).
    var notBefore: Date? = nil

    func decide(_ trigger: Trigger, now: Date) -> Decision {
        // The hard rule: nothing is sent unless subscribed on the AI tier,
        // signed in and confirmed, whatever else holds.
        guard AIRule.mayRun(subscription) else { return .notSubscribed }
        guard session == .present else { return .signedOut }
        guard confirmed else { return .notConfirmed }
        // With Use My List selected nothing is ever sent, whatever else holds.
        guard mode == .aiSearch else { return .myListMode }
        let precondition = AIPrecondition(subscription: subscription, session: session, interests: interests)
        guard precondition == .ready else { return .notReady(precondition) }
        guard !isSearching else { return .alreadySearching }
        if trigger == .automatic {
            guard !refusedByServer else { return .refusedByServer }
            guard !heldAfterInvalidRequest else { return .heldAfterInvalidRequest }
            if let notBefore, now < notBefore { return .tooSoon(until: notBefore) }
        }
        // Said again as one rule, so the four can never drift apart.
        guard AIRule.maySend(subscription: subscription, signedIn: session == .present, confirmed: confirmed) else {
            return .notSubscribed
        }
        return .send
    }
}

/// How an AI-found item is marked.
enum AILabel {
    /// The visible mark.
    static let mark = "AI"
    /// Spoken before the title.
    static let spoken = "AI-found"

    /// The accessibility label of a row or headline: plain strings joined by
    /// hand, since the title came from a website.
    static func accessibility(title: String, isAI: Bool) -> String {
        isAI ? spoken + ": " + title : title
    }

    /// "AI · Anthropic" for the reading view.
    static func foundBy(_ provider: AIProvider?) -> String {
        guard let provider else { return "AI search" }
        return "AI search · " + provider.displayName
    }
}
