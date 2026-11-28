import Foundation
import HTTPTypes
import OpenAPIRuntime
import OpenAPIURLSession

/// Thin wrapper over the client that swift-openapi-generator builds from
/// `openapi/openapi.json`. Screens talk to this type, not to `Client` directly.
struct SeasignAPI: Sendable {
    /// Where the API lives. Debug builds talk to `npx wrangler dev` on this Mac,
    /// which the Simulator reaches as localhost.
    static var defaultServerURL: URL {
        #if DEBUG
        URL(string: "http://localhost:8787")!
        #else
        // Placeholder: nothing is deployed yet. Set when the Worker gets a real address.
        URL(string: "https://seasign-api.invalid")!
        #endif
    }

    /// Whether `discover` and the `/v1/google/*` calls refuse to send the
    /// session token or the Google token to a server that is not https. On in Release builds; Debug builds talk to `wrangler dev` over
    /// plain http on this Mac.
    static var keyNeedsHTTPSByDefault: Bool {
        #if DEBUG
        false
        #else
        true
        #endif
    }

    /// The one URLSession every API call goes through. Ephemeral, with no
    /// cookies, cache or credential store, and it never follows a redirect:
    /// URLSession would send the request's headers, the session token and
    /// the Google token among them, again to whatever address a redirect names. None of the
    /// API's routes redirects, so a 3xx answer comes back as itself and each
    /// call reports it as a failure. Shared, because a session with a
    /// delegate lives until it is invalidated.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCredentialStorage = nil
        return URLSession(configuration: configuration, delegate: RefuseRedirects(), delegateQueue: nil)
    }()

    /// The transport over `session`. Buffered, not streaming: in streaming
    /// mode swift-openapi-urlsession puts a delegate of its own on each task,
    /// and buffered mode leaves the session's delegate as the only one that
    /// decides on redirects. The API's bodies are small JSON.
    static var defaultTransport: any ClientTransport {
        URLSessionTransport(configuration: .init(session: session, httpBodyProcessingMode: .buffered))
    }

    /// Internal (not private) for the sync calls in `Sync/SyncAPI.swift`.
    let client: Client
    private let serverURL: URL
    private let keyNeedsHTTPS: Bool
    /// Where the session token is read for the calls that need one.
    /// Internal for `Sync/SyncAPI.swift`.
    let session: any SessionTokenStore

    init(
        serverURL: URL = SeasignAPI.defaultServerURL,
        transport: any ClientTransport = SeasignAPI.defaultTransport,
        keyNeedsHTTPS: Bool = SeasignAPI.keyNeedsHTTPSByDefault,
        session: any SessionTokenStore = SessionTokenStores.app
    ) {
        self.serverURL = serverURL
        self.keyNeedsHTTPS = keyNeedsHTTPS
        self.session = session
        client = Client(
            serverURL: serverURL,
            transport: transport,
            middlewares: [SessionBearer(store: session, needsHTTPS: keyNeedsHTTPS), RawGoogleTokenHeader(), SyncExplicitNulls()]
        )
    }

    /// Why a `/v1/google/*` request failed as a whole. Payload-free: the
    /// generated client's errors describe the request, and these requests
    /// carry the user's Google access token in a header.
    enum GoogleFailure: Error, Equatable {
        /// 401 `google_auth`: Google did not take the access token. Refresh
        /// it and ask once more.
        case googleAuth
        /// 403 `google_forbidden` (calendar list only): the token lacks a
        /// scope; refreshing will not help, the user must connect again.
        case forbidden
        /// 400: the request was refused (a bad header, ids or zone).
        case invalidRequest
        /// The API's own per-network limit (429): wait `retryAfter` seconds.
        case rateLimited(retryAfter: Int)
        /// The server or Google could not be reached, failed, or sent
        /// something unreadable (502, 500, a 3xx, no answer).
        case unavailable
    }

    /// Whether this server can wake the app with Google Calendar pushes: only
    /// a deployed API (https) can. Google calls the production Worker's
    /// webhook, never `wrangler dev` on this Mac, so channels made through a
    /// local server (`http://localhost:8787` in Debug) would never deliver a
    /// push while slowing Today's poll. The one place this is decided; the
    /// watch keeper does nothing for push when it is false.
    var pushAvailable: Bool {
        serverURL.scheme?.lowercased() == "https"
    }

    /// Whether a request carrying the session token or Google token may go
    /// to `serverURL`: Release builds (`keyNeedsHTTPS`) send them only over
    /// https.
    var secretMayBeSent: Bool {
        !keyNeedsHTTPS || serverURL.scheme?.lowercased() == "https"
    }

    /// `GET /v1/google/calendars`: the calendars on the user's Google
    /// calendar list, read with `token` (sent in `X-Google-Token` and nowhere
    /// else). When `keyNeedsHTTPS` is on and the server is not https,
    /// nothing is sent and it fails as `unavailable`. Throws a `GoogleFailure`.
    func googleCalendars(token: GoogleSecret) async throws -> [GoogleCalendarEntry] {
        guard secretMayBeSent else { throw GoogleFailure.unavailable }
        let output: Operations.getGoogleCalendars.Output
        do {
            output = try await client.getGoogleCalendars(headers: .init(x_hyphen_google_hyphen_token: token.secret))
        } catch {
            // Dropped on purpose: its description includes the token header.
            if let delay = ServerRateLimit.delay(after: error) { throw GoogleFailure.rateLimited(retryAfter: delay) }
            throw GoogleFailure.unavailable
        }
        switch output {
        case .ok(let response):
            guard let body = try? response.body.json else { throw GoogleFailure.unavailable }
            return body.calendars.map {
                GoogleCalendarEntry(
                    id: $0.id, name: $0.name, primary: $0.primary,
                    accessRole: $0.accessRole.flatMap { GoogleAccessRole(rawValue: $0.rawValue) }
                )
            }
        case .badRequest:
            throw GoogleFailure.invalidRequest
        case .unauthorized:
            throw GoogleFailure.googleAuth
        case .forbidden:
            throw GoogleFailure.forbidden
        case .tooManyRequests(let response):
            throw GoogleFailure.rateLimited(retryAfter: ServerRateLimit.delay(response.headers.Retry_hyphen_After))
        default:
            throw GoogleFailure.unavailable
        }
    }

    /// `POST /v1/google/events`: the events of up to ten Google calendars
    /// (by Google's calendar id) that have not ended and start within seven
    /// days, and how reading each went, read with `token`. A calendar that
    /// cannot be read is reported in `calendars`, not thrown. Not sent over
    /// plain http when `keyNeedsHTTPS` is on (as `googleCalendars`). Throws a
    /// `GoogleFailure`.
    ///
    /// `day` (`YYYY-MM-DD` in `timezone`, today or one of the next six days)
    /// asks instead for every event that overlaps that day, ended ones
    /// included (the day screen). Any other date is the 400
    /// (`invalidRequest`). Left out of the body when nil, so Today's
    /// requests look as they always have.
    func googleEvents(token: GoogleSecret, calendars: [String], timezone: String?, day: String? = nil) async throws -> GoogleEventsAnswer {
        guard secretMayBeSent else { throw GoogleFailure.unavailable }
        let output: Operations.postGoogleEvents.Output
        do {
            output = try await client.postGoogleEvents(
                headers: .init(x_hyphen_google_hyphen_token: token.secret),
                body: .json(.init(calendars: calendars, timezone: timezone, day: day))
            )
        } catch {
            if let delay = ServerRateLimit.delay(after: error) { throw GoogleFailure.rateLimited(retryAfter: delay) }
            throw GoogleFailure.unavailable
        }
        switch output {
        case .ok(let response):
            guard let body = try? response.body.json else { throw GoogleFailure.unavailable }
            return GoogleEventsAnswer(body)
        case .badRequest:
            throw GoogleFailure.invalidRequest
        case .unauthorized:
            throw GoogleFailure.googleAuth
        case .tooManyRequests(let response):
            throw GoogleFailure.rateLimited(retryAfter: ServerRateLimit.delay(response.headers.Retry_hyphen_After))
        default:
            throw GoogleFailure.unavailable
        }
    }

    /// Why `googleCreateEvent` failed. Payload-free, like `GoogleFailure`:
    /// the request carries the Google token, and the title and times.
    enum GoogleCreateFailure: Error, Equatable {
        /// 401 `google_auth`: renew the access token and ask once more.
        case googleAuth
        /// 403 `insufficient_scope`: the sign-in has no write access; the
        /// user must connect again and allow adding events.
        case insufficientScope
        /// 403 `forbidden`: Google will not add events to this calendar.
        case forbidden
        /// 404 `not_found`: Google has no such calendar for this user.
        case notFound
        /// 400: the request was refused as sent. Not retried.
        case invalidRequest
        /// 502 `rejected`: Google refused the event as sent. Nothing was
        /// added; the same request would be refused again.
        case rejected
        /// 429: `retryAfter` seconds when it is the API's own limit (with
        /// `Retry-After`), nil when Google is limiting requests.
        case rateLimited(retryAfter: Int?)
        /// The server or Google could not be reached, timed out, failed or
        /// answered in a way that could not be read (502 `fetch_failed` or
        /// `timeout`, 500, no answer): the event may have been added, so
        /// retry with the same id.
        case unavailable
    }

    /// `POST /v1/google/events/create`: adds `event` to one of the user's
    /// Google calendars with `token` (sent in `X-Google-Token` only). Not
    /// sent over plain http when `keyNeedsHTTPS` is on. Throws a
    /// `GoogleCreateFailure`; the error code in a failure's body tells the
    /// 403s and 502s apart, and nothing else from it is kept.
    func googleCreateEvent(token: GoogleSecret, event: GoogleNewEvent) async throws -> GoogleCreateAnswer {
        guard secretMayBeSent else { throw GoogleCreateFailure.unavailable }
        var body = Components.Schemas.GoogleCreateEventRequest(
            calendar: event.calendarID, id: event.id, title: event.title, timezone: event.timezone
        )
        switch event.timing {
        case .timed(let start, let end):
            body.start = GoogleNewEvent.rfc3339(start)
            body.end = GoogleNewEvent.rfc3339(end)
        case .allDay(let date):
            body.date = date
        }
        let output: Operations.postGoogleCreateEvent.Output
        do {
            output = try await client.postGoogleCreateEvent(
                headers: .init(x_hyphen_google_hyphen_token: token.secret),
                body: .json(body)
            )
        } catch {
            // Dropped on purpose: its description includes the token header and the body.
            if let delay = ServerRateLimit.delay(after: error) { throw GoogleCreateFailure.rateLimited(retryAfter: delay) }
            throw GoogleCreateFailure.unavailable
        }
        switch output {
        case .ok(let response):
            guard let answer = try? response.body.json else { throw GoogleCreateFailure.unavailable }
            return GoogleCreateAnswer(id: answer.id, created: answer.created)
        case .badRequest:
            throw GoogleCreateFailure.invalidRequest
        case .unauthorized:
            throw GoogleCreateFailure.googleAuth
        case .forbidden(let response):
            let code = try? response.body.json.error.rawValue
            throw code == "insufficient_scope" ? GoogleCreateFailure.insufficientScope : GoogleCreateFailure.forbidden
        case .notFound:
            throw GoogleCreateFailure.notFound
        case .tooManyRequests(let response):
            throw GoogleCreateFailure.rateLimited(retryAfter: response.headers.Retry_hyphen_After.map { ServerRateLimit.delay($0) })
        case .badGateway(let response):
            let code = try? response.body.json.error.rawValue
            throw code == "rejected" ? GoogleCreateFailure.rejected : GoogleCreateFailure.unavailable
        default:
            throw GoogleCreateFailure.unavailable
        }
    }

    /// Why `googleWatch` or `googleUnwatch` failed as a whole. Payload-free,
    /// like `GoogleFailure`: these requests carry the Google token in a
    /// header and the device token in the body.
    enum GooglePushFailure: Error, Equatable {
        /// 401 `google_auth`: renew the access token and ask once more.
        case googleAuth
        /// 400: the request was refused.
        case invalidRequest
        /// The API's own per-network limit (429): wait `retryAfter` seconds.
        case rateLimited(retryAfter: Int)
        /// 503 `push_unavailable`: this server has no webhook address (local
        /// `wrangler dev`, say), so it cannot ask Google for notifications.
        case pushUnavailable
        /// The server could not be reached, failed, or sent something unreadable.
        case unavailable
    }

    /// `POST /v1/google/watch`: asks the API to wake this device (`deviceToken`,
    /// lowercase hex, on the `environment` APNs) whenever one of `calendars`
    /// (Google's ids, 1 to 10) changes. Replaces the device's earlier
    /// channels. Sent with `token` in `X-Google-Token`; never over plain http
    /// when `keyNeedsHTTPS` is on. Throws a `GooglePushFailure`.
    func googleWatch(
        token: GoogleSecret, calendars: [String], deviceToken: APNsDeviceToken, environment: APNsEnvironment
    ) async throws -> GoogleWatchAnswer {
        guard secretMayBeSent else { throw GooglePushFailure.unavailable }
        let output: Operations.postGoogleWatch.Output
        do {
            output = try await client.postGoogleWatch(
                headers: .init(x_hyphen_google_hyphen_token: token.secret),
                body: .json(.init(
                    calendars: calendars,
                    deviceToken: deviceToken.hex,
                    environment: environment == .production ? .production : .sandbox
                ))
            )
        } catch {
            // Dropped on purpose: its description includes the token header and the body.
            if let delay = ServerRateLimit.delay(after: error) { throw GooglePushFailure.rateLimited(retryAfter: delay) }
            throw GooglePushFailure.unavailable
        }
        switch output {
        case .ok(let response):
            guard let body = try? response.body.json else { throw GooglePushFailure.unavailable }
            return GoogleWatchAnswer(body)
        case .badRequest:
            throw GooglePushFailure.invalidRequest
        case .unauthorized:
            throw GooglePushFailure.googleAuth
        case .tooManyRequests(let response):
            throw GooglePushFailure.rateLimited(retryAfter: ServerRateLimit.delay(response.headers.Retry_hyphen_After))
        case .serviceUnavailable:
            throw GooglePushFailure.pushUnavailable
        default:
            throw GooglePushFailure.unavailable
        }
    }

    /// `POST /v1/google/unwatch`: stops waking this device; returns how many
    /// channels it had. Sent with `token` (Google stops the channels only if
    /// it still takes the token; the API forgets them either way). Throws a
    /// `GooglePushFailure`.
    @discardableResult
    func googleUnwatch(token: GoogleSecret, deviceToken: APNsDeviceToken) async throws -> Int {
        guard secretMayBeSent else { throw GooglePushFailure.unavailable }
        let output: Operations.postGoogleUnwatch.Output
        do {
            output = try await client.postGoogleUnwatch(
                headers: .init(x_hyphen_google_hyphen_token: token.secret),
                body: .json(.init(deviceToken: deviceToken.hex))
            )
        } catch {
            if let delay = ServerRateLimit.delay(after: error) { throw GooglePushFailure.rateLimited(retryAfter: delay) }
            throw GooglePushFailure.unavailable
        }
        switch output {
        case .ok(let response):
            guard let body = try? response.body.json else { throw GooglePushFailure.unavailable }
            return body.removed
        case .badRequest:
            throw GooglePushFailure.invalidRequest
        case .tooManyRequests(let response):
            throw GooglePushFailure.rateLimited(retryAfter: ServerRateLimit.delay(response.headers.Retry_hyphen_After))
        default:
            throw GooglePushFailure.unavailable
        }
    }

    /// `GET /v1/health`. Throws when the server is unreachable or answers with anything but 200.
    func health() async throws -> Components.Schemas.Health {
        try await client.getHealth().ok.body.json
    }

    /// Why `sky(zip:)` failed.
    enum SkyFailure: Error, Equatable {
        /// The zip is not five digits (400).
        case invalidZip
        /// No US place is known for the zip (404). Some real zips are missing
        /// from the geocoder, such as PO-box-only zips.
        case unknownZip
        /// The server or the weather provider could not be reached or failed.
        case unavailable
        /// The API's own per-network limit (429): wait `retryAfter` seconds
        /// (`ServerRateLimit.delay`) before asking again.
        case rateLimited(retryAfter: Int)
    }

    /// `GET /v1/sky`: weather now, and sun and moon times for today and
    /// tomorrow, for a 5-digit US zip. Throws a `SkyFailure`.
    func sky(zip: String) async throws -> Components.Schemas.Sky {
        let output: Operations.getSky.Output
        do {
            output = try await client.getSky(query: .init(zip: zip))
        } catch {
            if let delay = ServerRateLimit.delay(after: error) { throw SkyFailure.rateLimited(retryAfter: delay) }
            throw SkyFailure.unavailable
        }
        switch output {
        case .ok(let response):
            guard let sky = try? response.body.json else { throw SkyFailure.unavailable }
            return sky
        case .badRequest:
            throw SkyFailure.invalidZip
        case .notFound:
            throw SkyFailure.unknownZip
        case .tooManyRequests(let response):
            throw SkyFailure.rateLimited(retryAfter: ServerRateLimit.delay(response.headers.Retry_hyphen_After))
        default:
            throw SkyFailure.unavailable
        }
    }

    /// Why `calendarEvents(links:timezone:fresh:)` failed as a whole. It carries
    /// nothing from the request or the underlying error: either could hold a
    /// calendar link, which is a credential.
    enum CalendarFailure: Error, Equatable {
        /// The API refused the request (400): no links, more than ten, or a
        /// time zone it does not know.
        case invalidRequest
        /// The server could not be reached, failed, or sent something unreadable.
        case unavailable
        /// The API's own per-network limit (429): wait `retryAfter` seconds.
        case rateLimited(retryAfter: Int)
    }

    /// `POST /v1/calendar/events`: the events of up to ten calendar links that
    /// have not ended and start within seven days, and how reading each link
    /// went. A link that cannot be read is reported in `calendars`, not
    /// thrown. Throws a `CalendarFailure`.
    ///
    /// `fresh` asks the API to read every link again instead of answering
    /// from its 5-minute cache: for a pull, adding a link and a return to the
    /// foreground, never for the scheduled checks. It is left out of the body
    /// when false, so a scheduled request looks as it always has.
    ///
    /// `day` (`YYYY-MM-DD` in `timezone`, today or one of the next six days)
    /// asks instead for every event that overlaps that day, ended ones
    /// included (the day screen). Any other date is the 400
    /// (`invalidRequest`). Left out of the body when nil.
    func calendarEvents(links: [String], timezone: String?, fresh: Bool = false, day: String? = nil) async throws -> CalendarAnswer {
        let output: Operations.postCalendarEvents.Output
        do {
            output = try await client.postCalendarEvents(
                body: .json(.init(links: links, timezone: timezone, fresh: fresh ? true : nil, day: day))
            )
        } catch {
            // The error is dropped on purpose: its description includes the request.
            if let delay = ServerRateLimit.delay(after: error) { throw CalendarFailure.rateLimited(retryAfter: delay) }
            throw CalendarFailure.unavailable
        }
        switch output {
        case .ok(let response):
            guard let body = try? response.body.json else { throw CalendarFailure.unavailable }
            return CalendarAnswer(body)
        case .badRequest:
            throw CalendarFailure.invalidRequest
        case .tooManyRequests(let response):
            throw CalendarFailure.rateLimited(retryAfter: ServerRateLimit.delay(response.headers.Retry_hyphen_After))
        default:
            throw CalendarFailure.unavailable
        }
    }

    /// Why a sites or feed request failed as a whole. Payload-free, like
    /// `CalendarFailure`: the generated client's errors describe the request.
    enum SitesFailure: Error, Equatable {
        /// The API refused the request (400): a bad body, too many sites, or
        /// a body over 64 KB.
        case invalidRequest
        /// The server could not be reached, failed, or sent something unreadable.
        case unavailable
        /// The API's own per-network limit (429): wait `retryAfter` seconds.
        /// Resolve and feed are limited separately.
        case rateLimited(retryAfter: Int)
    }

    /// `POST /v1/sites/resolve`: how the page at `url` can be followed, or why
    /// it cannot. A page that cannot be read is `.failed`, not thrown. Throws
    /// a `SitesFailure`.
    func resolveSite(url: String) async throws -> SiteResolveResult {
        let output: Operations.postSitesResolve.Output
        do {
            output = try await client.postSitesResolve(body: .json(.init(url: url)))
        } catch {
            if let delay = ServerRateLimit.delay(after: error) { throw SitesFailure.rateLimited(retryAfter: delay) }
            throw SitesFailure.unavailable
        }
        switch output {
        case .ok(let response):
            guard let body = try? response.body.json,
                  let result = SiteResolveResult(body)
            else { throw SitesFailure.unavailable }
            return result
        case .badRequest:
            throw SitesFailure.invalidRequest
        case .tooManyRequests(let response):
            throw SitesFailure.rateLimited(retryAfter: ServerRateLimit.delay(response.headers.Retry_hyphen_After))
        default:
            throw SitesFailure.unavailable
        }
    }

    /// `POST /v1/feed`: the last 7 days of items from up to 50 sites, newest
    /// first, and how reading each site went. A site that cannot be read is
    /// reported in `sites`, not thrown. Throws a `SitesFailure`.
    func feed(sites: [FeedAnswer.Request]) async throws -> FeedAnswer {
        let output: Operations.postFeed.Output
        do {
            output = try await client.postFeed(
                body: .json(.init(sites: sites.map {
                    Components.Schemas.FeedSite(
                        url: $0.url,
                        mode: $0.mode == .feed ? .feed : .links,
                        feedUrl: $0.feedUrl
                    )
                }))
            )
        } catch {
            if let delay = ServerRateLimit.delay(after: error) { throw SitesFailure.rateLimited(retryAfter: delay) }
            throw SitesFailure.unavailable
        }
        switch output {
        case .ok(let response):
            guard let body = try? response.body.json else { throw SitesFailure.unavailable }
            return FeedAnswer(body)
        case .badRequest:
            throw SitesFailure.invalidRequest
        case .tooManyRequests(let response):
            throw SitesFailure.rateLimited(retryAfter: ServerRateLimit.delay(response.headers.Retry_hyphen_After))
        default:
            throw SitesFailure.unavailable
        }
    }

    /// Why `discover` failed: the API's fixed error codes, plus `signedOut`
    /// (nothing was sent: no session on this phone) and `unavailable` (the
    /// server could not be reached or answered with something unreadable).
    /// Payload-free: the generated client's errors describe the request,
    /// and this request carries the session token in a header.
    ///
    /// 403 and 429 each carry more than one code, so those are told apart
    /// by the body's `error`; a body that cannot be read is `unavailable`
    /// ("try later"), never a lapse.
    enum DiscoverFailure: Error, Equatable, CaseIterable {
        /// No session token on this phone (signed out, or the Keychain
        /// cannot be read now). Nothing was sent.
        case signedOut
        /// 400 `invalid_request`.
        case invalidRequest
        /// 401 `unauthorized`: the session has ended or is not known.
        case sessionEnded
        /// 403 `subscription_required`: the server sees no active subscription.
        case subscriptionRequired
        /// 403 `ai_plan_required`: active, but the plan without AI search.
        case aiPlanRequired
        /// 429 `rate_limited`: Seasign's per-network limit. Carries only the
        /// delay in seconds (`ServerRateLimit.delay`).
        case limitedByServer(retryAfter: Int)
        /// 429 `daily_limit_reached`: the account's search of the day was
        /// used and no result is kept. Carries the seconds to the next UTC
        /// day (`ServerRateLimit.dailyDelay`).
        case dailyLimitReached(retryAfter: Int)
        /// 502 `provider_error`.
        case providerError
        /// 504 `timeout`: counts as the day's search on the server.
        case timeout
        /// 500 `internal_error`.
        case internalError
        /// 503 `auth_unavailable`, `entitlement_unavailable` or
        /// `search_unavailable`: try later. Never a lapse.
        case serviceUnavailable
        case unavailable

        static var allCases: [DiscoverFailure] {
            [
                .signedOut, .invalidRequest, .sessionEnded, .subscriptionRequired, .aiPlanRequired,
                .limitedByServer(retryAfter: ServerRateLimit.fallbackDelay),
                .dailyLimitReached(retryAfter: ServerRateLimit.fallbackDelay),
                .providerError, .timeout, .internalError, .serviceUnavailable, .unavailable,
            ]
        }
    }

    /// `POST /v1/discover`: recent publications on `interests`, found by
    /// Claude on Seasign's own key. Needs a session: the token goes in
    /// `Authorization: Bearer` (`SessionBearer`) and nowhere else. With no
    /// token in `session` nothing is sent and it fails as `signedOut`.
    /// `timezone` is sent only when it is an IANA name the API accepts
    /// (`SearchDay.ianaName(identifier:)`); anything else is left out, so
    /// the API uses UTC rather than refusing the search. When `keyNeedsHTTPS`
    /// is on (Release builds) and the server is not https, nothing is sent
    /// and the call fails as `unavailable`. Throws a `DiscoverFailure`; a
    /// redirect, which is never followed, is `unavailable`.
    func discover(interests: [String], timezone: String?) async throws -> DiscoverAnswer {
        // No session, no request: checked here as well as in `SessionBearer`.
        guard session.current() != nil else { throw DiscoverFailure.signedOut }
        guard secretMayBeSent else { throw DiscoverFailure.unavailable }
        let output: Operations.postDiscover.Output
        do {
            output = try await client.postDiscover(
                body: .json(.init(
                    interests: interests,
                    timezone: timezone.flatMap(SearchDay.ianaName(identifier:))
                ))
            )
        } catch {
            // Dropped on purpose: a ClientError describes the request.
            // Only the status and `Retry-After` are read.
            if (error as? ClientError)?.underlyingError is SessionBearer.SessionMissing {
                throw DiscoverFailure.signedOut
            }
            // A 429 whose `Retry-After` the generated client could not read.
            if ServerRateLimit.status(of: error) == 429 {
                let seconds = ServerRateLimit.header(of: error).flatMap(ServerRateLimit.parse)
                throw DiscoverFailure.limitedByServer(retryAfter: ServerRateLimit.delay(seconds))
            }
            throw DiscoverFailure.unavailable
        }
        switch output {
        case .ok(let response):
            guard let body = try? response.body.json else { throw DiscoverFailure.unavailable }
            return DiscoverAnswer(body)
        case .badRequest:
            throw DiscoverFailure.invalidRequest
        case .unauthorized:
            throw DiscoverFailure.sessionEnded
        case .forbidden(let response):
            // A body the generated client cannot read never gets here: it
            // fails above as `unavailable`.
            switch try? response.body.json.error.rawValue {
            case "ai_plan_required": throw DiscoverFailure.aiPlanRequired
            case "subscription_required": throw DiscoverFailure.subscriptionRequired
            default: throw DiscoverFailure.unavailable
            }
        case .tooManyRequests(let response):
            let seconds = response.headers.Retry_hyphen_After
            if (try? response.body.json.error.rawValue) == "daily_limit_reached" {
                throw DiscoverFailure.dailyLimitReached(retryAfter: ServerRateLimit.dailyDelay(seconds))
            }
            throw DiscoverFailure.limitedByServer(retryAfter: ServerRateLimit.delay(seconds))
        case .badGateway:
            throw DiscoverFailure.providerError
        case .serviceUnavailable:
            throw DiscoverFailure.serviceUnavailable
        case .gatewayTimeout:
            throw DiscoverFailure.timeout
        case .internalServerError:
            throw DiscoverFailure.internalError
        case .undocumented:
            throw DiscoverFailure.unavailable
        }
    }

    // MARK: The account (task 14)

    /// How `POST /v1/subscription/link` ended. Payload-free: the request
    /// carries the session token and the purchase token.
    enum LinkAnswer: Equatable, Sendable {
        /// 200: the subscription belongs to this account. `aiActive`: the
        /// server recorded it active on the AI tier (false when the body
        /// could not be read). It never turns anything on; it only lets the
        /// phone forget an old AI refusal (task 239).
        case linked(aiActive: Bool)
        /// 409 `already_linked`: it belongs to another Seasign account.
        case alreadyLinked
        /// 422 `not_linkable`.
        case notLinkable
        /// 400 `invalid_request`: the same request would be refused again.
        case invalidRequest
        /// 429: wait this many seconds.
        case rateLimited(Int)
        /// 401: the session has ended.
        case sessionEnded
        /// 503 (any code), 500, an unreadable answer or no answer: try
        /// again later. Never a lapse, never signed out.
        case unavailable
        /// No session token on this phone: nothing was sent.
        case signedOut
    }

    /// `POST /v1/subscription/link` with the purchase's transaction ID and
    /// its purchase token. Needs a session (`SessionBearer`).
    func linkSubscription(transactionID: UInt64, appAccountToken: UUID) async -> LinkAnswer {
        guard session.current() != nil else { return .signedOut }
        guard secretMayBeSent else { return .unavailable }
        let output: Operations.postSubscriptionLink.Output
        do {
            output = try await client.postSubscriptionLink(body: .json(.init(
                transactionId: String(transactionID),
                appAccountToken: appAccountToken.uuidString.lowercased()
            )))
        } catch {
            // Dropped on purpose: a ClientError describes the request.
            if (error as? ClientError)?.underlyingError is SessionBearer.SessionMissing { return .signedOut }
            switch ServerRateLimit.status(of: error) {
            case 200: return .linked(aiActive: false)
            case 400: return .invalidRequest
            case 401: return .sessionEnded
            case 409: return .alreadyLinked
            case 422: return .notLinkable
            case 429: return .rateLimited(ServerRateLimit.delay(ServerRateLimit.header(of: error).flatMap(ServerRateLimit.parse)))
            default: return .unavailable
            }
        }
        switch output {
        case .ok(let response):
            guard let body = try? response.body.json else { return .linked(aiActive: false) }
            return .linked(aiActive: body.active && body.tier.rawValue == SubscriptionTier.ai.rawValue)
        case .badRequest: return .invalidRequest
        case .unauthorized: return .sessionEnded
        case .conflict: return .alreadyLinked
        case .unprocessableContent: return .notLinkable
        case .tooManyRequests(let response): return .rateLimited(ServerRateLimit.delay(response.headers.Retry_hyphen_After))
        default: return .unavailable
        }
    }

    /// The transport errors that prove a request never reached the server
    /// (no connection was made, or TLS refused it before anything was
    /// sent). A time-out or a connection lost mid-way proves nothing: the
    /// request may have arrived.
    static let neverSentCodes: Set<URLError.Code> = [
        .notConnectedToInternet, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost,
        .dataNotAllowed, .internationalRoamingOff, .secureConnectionFailed,
        .serverCertificateHasBadDate, .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
        .serverCertificateNotYetValid,
    ]

    static func neverReachedServer(_ error: any Error) -> Bool {
        guard let urlError = ((error as? ClientError)?.underlyingError ?? error) as? URLError else { return false }
        return neverSentCodes.contains(urlError.code)
    }

    /// How `DELETE /v1/account` ended. Payload-free.
    enum DeleteAnswer: Equatable, Sendable {
        /// 200: the account is gone.
        case deleted(appleAccessRevoked: Bool, subscriptionMayRenew: Bool)
        /// 401: no session (or the account is already gone).
        case sessionEnded
        /// 503 `deletion_unavailable`: not confirmed; the deletion may have
        /// gone through with only its answer lost. Try again with the same
        /// session: a 401 then means the account is gone.
        case unconfirmed
        /// 503 `auth_unavailable`: the session could not be checked, so
        /// nothing was deleted. Also a request that never reached the
        /// server (no connection, `SeasignAPI.neverSentCodes`). A 401 after it is an ended session, never a
        /// deletion (task 239).
        case notChecked
        /// A 503 whose code could not be read: whether anything was deleted
        /// is not known, and a 401 after it is never read as a deletion.
        case unclear
        /// No answer at all (the network): as unconfirmed, the request may
        /// have reached the server.
        case noAnswer
        /// 429: wait this many seconds.
        case rateLimited(Int)
        /// 400, 500 or another status: not deleted as far as the phone can
        /// tell; try again. (A 200 whose body cannot be read is `deleted`,
        /// with revocation unknown and the subscription possibly renewing.)
        case failed
        /// No session token on this phone: nothing was sent.
        case signedOut
    }

    /// `DELETE /v1/account` with the three optional headers: the fresh
    /// Sign in with Apple authorization code (for revocation), this phone's
    /// APNs device token (its Google watch channels go too) and the Google
    /// token (to stop them at Google). Needs a session (`SessionBearer`).
    func deleteAccount(appleCode: AppleSecret?, deviceToken: APNsDeviceToken?, googleToken: GoogleSecret?) async -> DeleteAnswer {
        guard session.current() != nil else { return .signedOut }
        guard secretMayBeSent else { return .failed }
        let output: Operations.deleteAccount.Output
        do {
            output = try await client.deleteAccount(headers: .init(
                x_hyphen_apple_hyphen_authorization_hyphen_code: appleCode?.text,
                x_hyphen_device_hyphen_token: deviceToken?.hex,
                x_hyphen_google_hyphen_token: googleToken?.secret
            ))
        } catch {
            if (error as? ClientError)?.underlyingError is SessionBearer.SessionMissing { return .signedOut }
            switch ServerRateLimit.status(of: error) {
            // Nothing reached the server (task 239's review): as 503
            // `auth_unavailable`, a 401 after it is an ended session.
            case nil where Self.neverReachedServer(error): return .notChecked
            case nil: return .noAnswer
            // A 200 whose body could not be read: deleted, with neither fact
            // known, so both hints are shown.
            case 200: return .deleted(appleAccessRevoked: false, subscriptionMayRenew: true)
            case 401: return .sessionEnded
            // The body (and so its code) could not be read.
            case 503: return .unclear
            case 429: return .rateLimited(ServerRateLimit.delay(ServerRateLimit.header(of: error).flatMap(ServerRateLimit.parse)))
            default: return .failed
            }
        }
        switch output {
        case .ok(let response):
            guard let body = try? response.body.json else { return .deleted(appleAccessRevoked: false, subscriptionMayRenew: true) }
            return .deleted(appleAccessRevoked: body.appleAccessRevoked, subscriptionMayRenew: body.subscriptionMayRenew)
        case .unauthorized: return .sessionEnded
        case .serviceUnavailable(let response):
            // Told apart by the body's code: only `deletion_unavailable` may
            // have deleted anything.
            switch try? response.body.json.error.rawValue {
            case "deletion_unavailable": return .unconfirmed
            case "auth_unavailable": return .notChecked
            default: return .unclear
            }
        case .tooManyRequests(let response): return .rateLimited(ServerRateLimit.delay(response.headers.Retry_hyphen_After))
        default: return .failed
        }
    }
}

/// The API's own per-network rate limit (429 `rate_limited` with
/// `Retry-After`, declared on sky, calendar, sites/resolve, feed and
/// discover). The app never retries on its own because of it; each model
/// only holds its automatic refreshes until the delay has passed.
enum ServerRateLimit {
    /// The delay the app honours, in seconds: a value from the server is
    /// brought into this range, so a strange one can neither stop refreshes
    /// for long nor let them run at once.
    static let delayRange = 1...3600
    /// Used when a 429 on a route that requires `Retry-After` arrives
    /// without a readable one. The API sends 60.
    static let fallbackDelay = 60

    /// Fixed text for Settings when sky, calendar or sites answer 429.
    static let message = "Too many requests from this network. Try again in a minute."

    /// The bounds of the delay `daily_limit_reached` asks for: the seconds
    /// to the next UTC day, so up to a day (with an hour to spare for a
    /// server clock a little off).
    static let dailyDelayRange = 1...90_000

    /// A daily-limit delay brought into `dailyDelayRange`; nil is the
    /// seconds to the next UTC midnight by this phone's clock.
    static func dailyDelay(_ seconds: Int?, now: Date = Date()) -> Int {
        guard let seconds else { return SearchDay.secondsToNextUTCDay(after: now) }
        return min(dailyDelayRange.upperBound, max(dailyDelayRange.lowerBound, seconds))
    }

    /// `seconds` brought into `delayRange`; nil is `fallbackDelay`.
    static func delay(_ seconds: Int?) -> Int {
        guard let seconds else { return fallbackDelay }
        return min(delayRange.upperBound, max(delayRange.lowerBound, seconds))
    }

    /// A `Retry-After` value as a whole number of seconds; nil for anything
    /// else (an HTTP date, text, empty).
    static func parse(_ value: String) -> Int? {
        Int(value.trimmingCharacters(in: .whitespaces))
    }

    /// For a route whose 429 must carry `Retry-After`: the delay when
    /// `error` is the generated client failing to read a 429 (no or an
    /// unreadable header, or an unexpected body), else nil. Reads only the
    /// status and that one header; the error itself is dropped by the caller.
    static func delay(after error: any Error) -> Int? {
        guard status(of: error) == 429 else { return nil }
        return delay(header(of: error).flatMap(parse))
    }

    /// The HTTP status of the response the generated client failed to read, if any.
    static func status(of error: any Error) -> Int? {
        (error as? ClientError)?.response?.status.code
    }

    /// That response's `Retry-After`, as sent.
    static func header(of error: any Error) -> String? {
        (error as? ClientError)?.response?.headerFields[retryAfter]
    }

    private static let retryAfter = HTTPField.Name("Retry-After")!
}

/// Refuses every redirect, so the completed task carries the 3xx answer
/// itself and no request goes to the address it names (see `SeasignAPI.session`).
final class RefuseRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// The generated client writes header parameters as URI components, so the
/// Google access token in `X-Google-Token`, which may hold `/`, `+` and `=`,
/// would reach the server percent-encoded, that is, as a different token.
/// This puts the token's own characters back before the request leaves.
/// Percent-encoding is reversed exactly, and only these headers are touched:
/// the Google token, and since task 14 the Sign in with Apple authorization
/// code that account deletion sends (`appleCodeName`), so the server can
/// revoke with the code Apple gave.
struct RawGoogleTokenHeader: ClientMiddleware {
    static let name = HTTPField.Name("x-google-token")!
    static let appleCodeName = HTTPField.Name("x-apple-authorization-code")!

    func intercept(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String,
        next: @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        var request = request
        for name in [Self.name, Self.appleCodeName] {
            if let encoded = request.headerFields[name], let raw = encoded.removingPercentEncoding {
                request.headerFields[name] = raw
            }
        }
        return try await next(request, body, baseURL)
    }
}

/// One calendar on the user's Google calendar list (`GET /v1/google/calendars`).
struct GoogleCalendarEntry: Sendable, Equatable {
    /// Google's calendar id, sent back in `POST /v1/google/events`.
    var id: String
    /// The user's name for it; may be empty.
    var name: String
    var primary: Bool
    /// The user's access to it, as Google's calendar list gives it; nil when
    /// the API left it out (Google gave none, or a value it does not know).
    var accessRole: GoogleAccessRole? = nil
}

/// Google's `accessRole` for a calendar on the user's list.
enum GoogleAccessRole: String, Sendable, Equatable, CaseIterable {
    case owner
    case writer
    case writerWithoutPrivateAccess
    case reader
    case freeBusyReader

    /// Whether Seasign offers this calendar for new events. The sign-in
    /// asks for `calendar.events.owned` ("See, create, change, and delete
    /// events on Google calendars you own"); Google's docs do not say it
    /// covers calendars the user may only write to, so only `owner` is
    /// offered. The one place this is decided.
    var takesNewEvents: Bool {
        self == .owner
    }
}

/// A `POST /v1/google/events` response in the app's own types. Calendars are
/// named by their index in the request.
struct GoogleEventsAnswer: Sendable, Equatable {
    struct Status: Sendable, Equatable {
        var index: Int
        var ok: Bool
        var partial: Bool
        var error: GoogleCalendarProblem?
    }

    /// The same event shape as `/v1/calendar/events`; `calendar` is the index
    /// of the calendar id in the request.
    var events: [CalendarAnswer.Event]
    var calendars: [Status]
}

extension GoogleEventsAnswer {
    init(_ body: Components.Schemas.GoogleEvents) {
        events = body.events.map { event in
            CalendarAnswer.Event(
                calendar: event.calendar,
                title: event.title,
                start: event.start,
                end: event.end,
                allDay: event.allDay,
                date: event.date
            )
        }
        calendars = body.calendars.map { status in
            Status(
                index: status.index,
                ok: status.ok,
                partial: status.partial,
                error: status.error.flatMap { GoogleCalendarProblem(rawValue: $0.rawValue) }
            )
        }
    }
}

/// One event to add with `POST /v1/google/events/create` (task 171).
struct GoogleNewEvent: Sendable, Equatable {
    /// Google's calendar id.
    var calendarID: String
    /// 32 lowercase hex digits, made once per confirmed event and sent
    /// again on a retry of the same event (`GoogleNewEvent.makeID`).
    var id: String
    var title: String
    /// `UTC` or an IANA Area/Location name (`GoogleNewEvent.zoneName`).
    var timezone: String
    var timing: EventDraft.Timing

    /// A random UUID without its dashes, in lower case.
    static func makeID() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    /// The name the API takes for `zone`: its IANA name, or `UTC` for a
    /// zone that has none (`GMT-0500`). The times are sent as instants with
    /// an offset, so they stay exact either way; only the zone Google keeps
    /// with the event differs.
    static func zoneName(_ zone: TimeZone) -> String {
        SearchDay.ianaName(zone) ?? "UTC"
    }

    /// RFC 3339 to the second, in UTC (`2026-11-22T21:00:00Z`).
    static func rfc3339(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(
            format: "%04d-%02d-%02dT%02d:%02d:%02dZ",
            parts.year ?? 0, parts.month ?? 0, parts.day ?? 0, parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0
        )
    }
}

/// A `POST /v1/google/events/create` answer: `created` false means Google
/// already had this id (most likely an earlier try that did succeed).
struct GoogleCreateAnswer: Sendable, Equatable {
    var id: String
    var created: Bool
}

/// A `POST /v1/google/watch` response in the app's own types. Calendars are
/// named by their index in the request.
struct GoogleWatchAnswer: Sendable, Equatable {
    struct Status: Sendable, Equatable {
        var index: Int
        var ok: Bool
        /// The API's code (`forbidden`, `not_found`, `rate_limited`,
        /// `fetch_failed`, `timeout`, `too_large`, `webhook_refused`); nil when ok.
        var error: String?
    }

    var calendars: [Status]
    /// When the first new channel ends; nil when none was made (or the
    /// answer's time could not be read).
    var expiresAt: Date?
}

extension GoogleWatchAnswer {
    init(_ body: Components.Schemas.GoogleWatch) {
        calendars = body.calendars.map { status in
            Status(index: status.index, ok: status.ok, error: status.ok ? nil : (status.error?.rawValue ?? "fetch_failed"))
        }
        expiresAt = body.expiresAt.flatMap { try? Date($0, strategy: .iso8601) }
    }
}

/// A `POST /v1/discover` response in the app's own types. Everything in an
/// item came from a model and the web: untrusted text, cleaned before it is stored.
struct DiscoverAnswer: Sendable, Equatable {
    struct Item: Sendable, Equatable {
        var title: String
        var link: String
        var source: String
        var published: Date?
        var excerpt: String?
        /// The request's interest it matched, as sent; nil when unclear.
        var interest: String?
    }

    var items: [Item]
    var searchedAt: Date
    /// The account's search of the day answered again (the server allows
    /// one a day and keeps its result); false for a new search.
    var kept: Bool
}

extension DiscoverAnswer {
    init(_ body: Components.Schemas.Discover) {
        items = body.items.map {
            Item(
                title: $0.title,
                link: $0.link,
                source: $0.source,
                published: $0.published,
                excerpt: $0.excerpt,
                interest: $0.interest
            )
        }
        searchedAt = body.searchedAt
        kept = body.kept
    }
}

/// A `POST /v1/sites/resolve` answer in the app's own types.
enum SiteResolveResult: Sendable, Equatable {
    struct Resolved: Sendable, Equatable {
        /// The page's or feed's title, as the site gives it (untrusted text).
        var title: String
        /// The address in normal form; what to store and send to `/v1/feed`.
        var url: String
        var mode: SiteMode
        /// Only in feed mode.
        var feedUrl: String?
        /// How many article links the page shows now; nil when the address is a feed.
        var linkCount: Int?
    }

    case resolved(Resolved)
    case failed(SiteProblem)
}

extension SiteResolveResult {
    /// Nil for an answer that says it worked but lacks what following the
    /// site needs (an address and a mode, and a feed address in feed mode).
    init?(_ body: Components.Schemas.SiteResolve) {
        guard body.ok else {
            let problem = body.error.flatMap { SiteProblem(rawValue: $0.rawValue) } ?? .fetchFailed
            self = .failed(problem)
            return
        }
        guard let url = body.url, !url.isEmpty, let rawMode = body.mode,
              let mode = SiteMode(rawValue: rawMode.rawValue)
        else { return nil }
        let feedUrl = mode == .feed ? body.feedUrl : nil
        if mode == .feed, feedUrl?.isEmpty ?? true { return nil }
        self = .resolved(Resolved(
            title: body.title ?? "",
            url: url,
            mode: mode,
            feedUrl: feedUrl,
            linkCount: body.linkCount
        ))
    }
}

/// A `POST /v1/feed` response in the app's own types. Sites are named by
/// their index in the request.
struct FeedAnswer: Sendable, Equatable {
    /// One site as the request names it.
    struct Request: Sendable, Equatable {
        var url: String
        var mode: SiteMode
        var feedUrl: String?
    }

    struct Item: Sendable, Equatable {
        /// Index of the site in the request.
        var site: Int
        var title: String
        var link: String
        var source: String
        var published: Date
        var dateSource: FeedDateSource
        /// Nil when the site gives no summary (always for links mode).
        var excerpt: String?
    }

    struct Status: Sendable, Equatable {
        var index: Int
        var ok: Bool
        var error: SiteProblem?
    }

    var items: [Item]
    /// One entry per site, in request order.
    var sites: [Status]
}

extension FeedAnswer {
    init(_ body: Components.Schemas.Feed) {
        items = body.items.map { item in
            Item(
                site: item.site,
                title: item.title,
                link: item.link,
                source: item.source,
                published: item.published,
                dateSource: FeedDateSource(rawValue: item.dateSource.rawValue) ?? .published,
                excerpt: item.excerpt
            )
        }
        sites = body.sites.map { status in
            Status(
                index: status.index,
                ok: status.ok,
                error: status.error.flatMap { SiteProblem(rawValue: $0.rawValue) }
            )
        }
    }
}

/// A `POST /v1/calendar/events` response in the app's own types. Calendars are
/// named by their index in the request; the response never holds a link.
struct CalendarAnswer: Sendable, Equatable {
    struct Event: Sendable, Equatable {
        /// Index of the link in the request this event came from.
        var calendar: Int
        var title: String
        var start: Date
        var end: Date
        var allDay: Bool
        /// Only for all-day events: the local start date, `YYYY-MM-DD`.
        var date: String?
    }

    struct Status: Sendable, Equatable {
        var index: Int
        var ok: Bool
        var partial: Bool
        var error: LinkProblem?
    }

    var events: [Event]
    /// One entry per link, in request order.
    var calendars: [Status]
}

extension CalendarAnswer {
    /// Copies a response from the generated client.
    init(_ body: Components.Schemas.CalendarEvents) {
        events = body.events.map { event in
            Event(
                calendar: event.calendar,
                title: event.title,
                start: event.start,
                end: event.end,
                allDay: event.allDay,
                date: event.date
            )
        }
        calendars = body.calendars.map { status in
            Status(
                index: status.index,
                ok: status.ok,
                partial: status.partial,
                error: status.error.flatMap { LinkProblem(rawValue: $0.rawValue) }
            )
        }
    }
}
