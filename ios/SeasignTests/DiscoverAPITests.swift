import Foundation
import HTTPTypes
import OpenAPIRuntime
import Testing

@testable import Seasign

/// `SeasignAPI.discover` through the generated client and a stub transport
/// (task 230: Seasign's own key behind a session; no key, no provider).
@Suite struct DiscoverAPITests {
    private func discover(_ api: SeasignAPI, timezone: String? = nil) async throws -> DiscoverAnswer {
        try await api.discover(interests: ["x"], timezone: timezone)
    }

    @Test func decodesTheAnswer() async throws {
        let stub = DiscoverStub()
        let answer = try await stubbedDiscoverAPI(stub).discover(interests: ["tide pools"], timezone: "America/New_York")
        #expect(answer.searchedAt == instant("2026-11-15T23:00:00Z"))
        #expect(answer.kept == false)
        #expect(answer.items.count == 3)
        #expect(answer.items[0].published == instant("2026-11-15T20:00:00Z"))
        #expect(answer.items[0].interest == "tide pools")
        #expect(answer.items[1].published == nil)
        #expect(answer.items[1].excerpt == nil)
        #expect(answer.items[1].interest == nil)
    }

    @Test func decodesAKeptAnswer() async throws {
        let stub = DiscoverStub()
        stub.answer(.ok, discoverJSONKept)
        let answer = try await discover(stubbedDiscoverAPI(stub))
        #expect(answer.kept)
        #expect(answer.items.count == 3)
    }

    /// The session token goes in `Authorization: Bearer` and nowhere else: not
    /// in the path, the query or the body, and not in any other header. No
    /// `X-LLM-Key` and no `provider` are sent.
    @Test func theSessionIsInTheAuthorizationHeaderOnly() async throws {
        let stub = DiscoverStub()
        _ = try await stubbedDiscoverAPI(stub).discover(interests: ["tide pools", "lake ice"], timezone: "America/Chicago")
        let recorded = try #require(stub.requests.first)
        #expect(authorization(recorded) == "Bearer " + fakeSession)
        #expect(recorded.request.path?.contains(fakeSession) == false)
        for field in recorded.request.headerFields where field.name != .authorization {
            #expect(!field.value.contains(fakeSession))
        }
        #expect(recorded.request.headerFields[HTTPField.Name("x-llm-key")!] == nil)
        let body = String(decoding: recorded.body, as: UTF8.self)
        #expect(!body.contains(fakeSession))
        let object = try #require(try JSONSerialization.jsonObject(with: recorded.body) as? [String: Any])
        #expect(object["interests"] as? [String] == ["tide pools", "lake ice"])
        #expect(object["timezone"] as? String == "America/Chicago")
        #expect(Set(object.keys) == ["interests", "timezone"])
    }

    /// THE HARD RULE, signed out, at the API: with no session token nothing
    /// reaches the transport and the call fails as `signedOut`. Also when the
    /// Keychain cannot be read now.
    @Test func withNoSessionNothingIsSent() async throws {
        let stub = DiscoverStub()
        await #expect(throws: SeasignAPI.DiscoverFailure.signedOut) {
            try await discover(stubbedDiscoverAPI(stub, session: InMemorySessionTokenStore()))
        }
        let locked = InMemorySessionTokenStore(.sample)
        locked.setFailure(KeychainFailure(status: -25308))
        await #expect(throws: SeasignAPI.DiscoverFailure.signedOut) {
            try await discover(stubbedDiscoverAPI(stub, session: locked))
        }
        #expect(stub.count == 0)
    }

    @Test func noTimeZoneIsLeftOut() async throws {
        let stub = DiscoverStub()
        _ = try await discover(stubbedDiscoverAPI(stub))
        let recorded = try #require(stub.requests.first)
        let object = try #require(try JSONSerialization.jsonObject(with: recorded.body) as? [String: Any])
        #expect(object["timezone"] == nil)
    }

    /// Each status, and for 403, 429 and 503 each code, maps to its own
    /// failure. A body the generated client cannot read is `unavailable`
    /// ("try later"), never a lapse.
    @Test(arguments: [
        (400, "invalid_request", SeasignAPI.DiscoverFailure.invalidRequest),
        (401, "unauthorized", .sessionEnded),
        (403, "subscription_required", .subscriptionRequired),
        (403, "ai_plan_required", .aiPlanRequired),
        // A code the generated client does not know fails to decode.
        (403, "something_new", .unavailable),
        (500, "internal_error", .internalError),
        (502, "provider_error", .providerError),
        (503, "auth_unavailable", .serviceUnavailable),
        (503, "entitlement_unavailable", .serviceUnavailable),
        (503, "search_unavailable", .serviceUnavailable),
        (504, "timeout", .timeout),
        (402, "quota_exceeded", .unavailable),
        // A redirect is never followed (see RedirectTests); if one comes
        // back it is a failure like any status the API does not send.
        (307, "internal_error", .unavailable),
        (301, "internal_error", .unavailable),
    ])
    func eachErrorStatusMapsToItsFailure(status: Int, code: String, expected: SeasignAPI.DiscoverFailure) async {
        let stub = DiscoverStub()
        // The server's message holds the token, as a misbehaving server might.
        stub.answer(.init(code: status), #"{"error":"\#(code)","message":"bad \#(fakeSession)"}"#)
        do {
            _ = try await discover(stubbedDiscoverAPI(stub))
            Issue.record("expected a failure")
        } catch {
            #expect(error as? SeasignAPI.DiscoverFailure == expected)
            #expect(!String(describing: error).contains(fakeSession))
            #expect(!String(reflecting: error).contains(fakeSession))
            #expect(!error.localizedDescription.contains(fakeSession))
        }
    }

    @Test(arguments: [#"{"nope":true}"#, "not json"])
    func anUnreadable403Or503BodyFailsSoft(body: String) async {
        let stub = DiscoverStub()
        stub.answer(.init(code: 403), body)
        await #expect(throws: SeasignAPI.DiscoverFailure.unavailable) { try await discover(stubbedDiscoverAPI(stub)) }
        stub.answer(.init(code: 503), body)
        await #expect(throws: SeasignAPI.DiscoverFailure.unavailable) { try await discover(stubbedDiscoverAPI(stub)) }
    }

    /// 429 is told apart by the body's code: `daily_limit_reached` carries the
    /// seconds to the next UTC day (up to a day), `rate_limited` the network
    /// limit's delay (1...3600 seconds).
    @Test(arguments: [
        ("rate_limited", "60", SeasignAPI.DiscoverFailure.limitedByServer(retryAfter: 60)),
        ("rate_limited", " 120 ", .limitedByServer(retryAfter: 120)),
        ("rate_limited", "0", .limitedByServer(retryAfter: 1)),
        ("rate_limited", "99999", .limitedByServer(retryAfter: 3600)),
        ("daily_limit_reached", "3300", .dailyLimitReached(retryAfter: 3300)),
        ("daily_limit_reached", "86400", .dailyLimitReached(retryAfter: 86_400)),
        ("daily_limit_reached", "999999", .dailyLimitReached(retryAfter: 90_000)),
        ("daily_limit_reached", "0", .dailyLimitReached(retryAfter: 1)),
    ] as [(String, String, SeasignAPI.DiscoverFailure)])
    func a429IsReadByItsCode(code: String, header: String, expected: SeasignAPI.DiscoverFailure) async {
        let stub = DiscoverStub()
        stub.answer(.init(code: 429), #"{"error":"\#(code)","message":"limited \#(fakeSession)"}"#, retryAfter: header)
        do {
            _ = try await discover(stubbedDiscoverAPI(stub))
            Issue.record("expected a failure")
        } catch {
            #expect(error as? SeasignAPI.DiscoverFailure == expected)
            var dumped = ""
            dump(error, to: &dumped)
            #expect(!dumped.contains(fakeSession))
            #expect(!String(reflecting: error).contains(fakeSession))
        }
    }

    /// A 429 whose `Retry-After` the generated client cannot read (missing
    /// or not a number; the spec requires one) is the network limit with the
    /// fallback delay.
    @Test(arguments: [nil, "soon", "Wed, 21 Oct 2026 07:28:00 GMT"] as [String?])
    func a429WithoutAReadableRetryAfterIsTheNetworkLimit(header: String?) async {
        let stub = DiscoverStub()
        stub.answer(.init(code: 429), discoverErrorJSON("rate_limited"), retryAfter: header)
        await #expect(throws: SeasignAPI.DiscoverFailure.limitedByServer(retryAfter: ServerRateLimit.fallbackDelay)) {
            try await discover(stubbedDiscoverAPI(stub))
        }
    }

    @Test func theDailyDelayDefaultsToTheNextUTCMidnight() {
        let now = instant("2026-11-15T23:05:00Z")
        #expect(ServerRateLimit.dailyDelay(nil, now: now) == 55 * 60)
        #expect(SearchDay.nextUTCDay(after: now) == instant("2026-11-16T00:00:00Z"))
        #expect(SearchDay.nextUTCDay(after: instant("2026-11-16T00:00:00Z")) == instant("2026-11-17T00:00:00Z"))
    }

    /// A time zone the API might not know is left out rather than sent: the
    /// API would answer 400 to every search.
    @Test(arguments: ["GMT-0500", "Mars/Olympus_Mons", "EST", ""])
    func aDoubtfulTimeZoneIsLeftOut(zone: String) async throws {
        let stub = DiscoverStub()
        _ = try await discover(stubbedDiscoverAPI(stub), timezone: zone)
        let recorded = try #require(stub.requests.first)
        let object = try #require(try JSONSerialization.jsonObject(with: recorded.body) as? [String: Any])
        #expect(object["timezone"] == nil)
        #expect(object["interests"] as? [String] == ["x"])
    }

    @Test func gmtIsSentAsUTC() async throws {
        let stub = DiscoverStub()
        _ = try await discover(stubbedDiscoverAPI(stub), timezone: "GMT")
        let recorded = try #require(stub.requests.first)
        let object = try #require(try JSONSerialization.jsonObject(with: recorded.body) as? [String: Any])
        #expect(object["timezone"] as? String == "UTC")
    }

    // MARK: https only for the session (Release builds)

    /// With the Release rule on, a server that is not https never receives
    /// the session token: nothing reaches the transport at all.
    @Test(arguments: ["http://example.test", "HTTP://example.test", "ftp://example.test", "example.test"])
    func withTheHTTPSRuleOnAPlainServerGetsNothing(server: String) async throws {
        let stub = DiscoverStub()
        let api = SeasignAPI(
            serverURL: try #require(URL(string: server)), transport: stub, keyNeedsHTTPS: true,
            session: InMemorySessionTokenStore(.sample)
        )
        await #expect(throws: SeasignAPI.DiscoverFailure.unavailable) { try await discover(api) }
        #expect(stub.count == 0)
    }

    @Test(arguments: ["https://example.test", "HTTPS://example.test"])
    func withTheHTTPSRuleOnAnHTTPSServerIsCalled(server: String) async throws {
        let stub = DiscoverStub()
        let api = SeasignAPI(
            serverURL: try #require(URL(string: server)), transport: stub, keyNeedsHTTPS: true,
            session: InMemorySessionTokenStore(.sample)
        )
        _ = try await discover(api)
        #expect(stub.count == 1)
        #expect(stub.requests.first.flatMap(authorization) == "Bearer " + fakeSession)
    }

    /// Debug builds talk to `wrangler dev` over plain http.
    @Test func withTheHTTPSRuleOffAPlainServerIsCalled() async throws {
        let stub = DiscoverStub()
        let api = SeasignAPI(
            serverURL: URL(string: "http://localhost:8787")!, transport: stub, keyNeedsHTTPS: false,
            session: InMemorySessionTokenStore(.sample)
        )
        _ = try await discover(api)
        #expect(stub.count == 1)
    }

    /// The rule follows the build: on in Release, off in Debug (tests run Debug).
    @Test func theRuleIsOffOnlyInDebugBuilds() {
        #if DEBUG
        #expect(SeasignAPI.keyNeedsHTTPSByDefault == false)
        #else
        #expect(SeasignAPI.keyNeedsHTTPSByDefault == true)
        #endif
        #expect(SeasignAPI.defaultServerURL.scheme == (SeasignAPI.keyNeedsHTTPSByDefault ? "https" : "http"))
    }

    /// The shared session keeps nothing between requests.
    @Test func theSessionStoresNoCookiesCacheOrCredentials() {
        let configuration = SeasignAPI.session.configuration
        #expect(configuration.httpCookieStorage == nil)
        #expect(configuration.httpShouldSetCookies == false)
        #expect(configuration.urlCache == nil)
        #expect(configuration.urlCredentialStorage == nil)
        #expect(SeasignAPI.session.delegate is RefuseRedirects)
    }

    @Test func anUnreadableAnswerIsUnavailable() async {
        let stub = DiscoverStub()
        stub.answer(.ok, #"{"items":[{"title":1}],"kept":false}"#)
        await #expect(throws: SeasignAPI.DiscoverFailure.unavailable) { try await discover(stubbedDiscoverAPI(stub)) }
    }

    /// A transport error is wrapped by the generated client in an error that
    /// describes the request, header included. None of it may come through.
    @Test func aTransportErrorCarriesNothingOfTheRequest() async {
        let stub = DiscoverStub()
        stub.fail(with: EchoingError(text: "authorization: Bearer " + fakeSession))
        do {
            _ = try await discover(stubbedDiscoverAPI(stub))
            Issue.record("expected a failure")
        } catch {
            #expect(error as? SeasignAPI.DiscoverFailure == .unavailable)
            var dumped = ""
            dump(error, to: &dumped)
            #expect(!dumped.contains(fakeSession))
            #expect(!String(reflecting: error).contains(fakeSession))
        }
    }
}

/// `SessionBearer`, the middleware that adds the session token: only to the
/// operations that need a session, never without a token (THE HARD RULE's
/// signed-out case, at the last step before the transport), and never over
/// plain http while the https rule is on.
@Suite struct SessionBearerTests {
    /// Records whether the next step was reached and with which request.
    private final class Next: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [HTTPRequest] = []
        var requests: [HTTPRequest] { lock.withLock { seen } }

        func call(_ request: HTTPRequest, _ body: HTTPBody?, _ url: URL) async throws -> (HTTPResponse, HTTPBody?) {
            lock.withLock { seen.append(request) }
            return (HTTPResponse(status: .ok), nil)
        }
    }

    private func run(
        _ bearer: SessionBearer,
        operation: String,
        base: String = "https://example.test",
        request: HTTPRequest = HTTPRequest(method: .post, scheme: "https", authority: "example.test", path: "/v1/discover")
    ) async throws -> Next {
        let next = Next()
        _ = try await bearer.intercept(request, body: nil, baseURL: URL(string: base)!, operationID: operation, next: { try await next.call($0, $1, $2) })
        return next
    }

    @Test func theTokenIsAddedToADiscoverRequest() async throws {
        let next = try await run(SessionBearer(store: InMemorySessionTokenStore(.sample), needsHTTPS: true), operation: "postDiscover")
        #expect(next.requests.count == 1)
        #expect(next.requests.first?.headerFields[.authorization] == "Bearer " + fakeSession)
    }

    /// No token: the request is not passed on at all.
    @Test func withNoTokenARequestThatNeedsOneIsNotPassedOn() async throws {
        for store in [InMemorySessionTokenStore(), {
            let locked = InMemorySessionTokenStore(.sample)
            locked.setFailure(KeychainFailure(status: -25308))
            return locked
        }()] {
            let next = Next()
            await #expect(throws: SessionBearer.SessionMissing.self) {
                _ = try await SessionBearer(store: store, needsHTTPS: false).intercept(
                    HTTPRequest(method: .post, scheme: "https", authority: "example.test", path: "/v1/discover"),
                    body: nil, baseURL: URL(string: "https://example.test")!, operationID: "postDiscover", next: { try await next.call($0, $1, $2) }
                )
            }
            #expect(next.requests.isEmpty)
        }
    }

    /// Routes that need no session never carry the token, and an
    /// `Authorization` header from anywhere else is never passed on.
    @Test func otherRoutesNeverCarryTheToken() async throws {
        var request = HTTPRequest(method: .get, scheme: "https", authority: "example.test", path: "/v1/sky?zip=10001")
        request.headerFields[.authorization] = "Bearer not-ours"
        for operation in ["getSky", "postFeed", "postCalendarEvents", "getGoogleCalendars", "getHealth"] {
            let next = try await run(
                SessionBearer(store: InMemorySessionTokenStore(.sample), needsHTTPS: false),
                operation: operation, request: request
            )
            #expect(next.requests.count == 1)
            #expect(next.requests.first?.headerFields[.authorization] == nil)
        }
    }

    /// Every operation the spec marks with `bearerAuth` is in the list.
    @Test func theListMatchesTheSpecsBearerOperations() throws {
        let spec = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "openapi/openapi.json")
        let object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: spec)) as? [String: Any])
        let paths = try #require(object["paths"] as? [String: [String: Any]])
        var bearer: Set<String> = []
        for (_, methods) in paths {
            for (_, raw) in methods {
                guard let operation = raw as? [String: Any], let id = operation["operationId"] as? String,
                      let security = operation["security"] as? [[String: Any]],
                      security.contains(where: { $0["bearerAuth"] != nil })
                else { continue }
                bearer.insert(id)
            }
        }
        #expect(bearer.contains("postDiscover"))
        #expect(bearer == SessionBearer.operations)
    }

    @Test func withTheHTTPSRuleOnAPlainServerGetsNoToken() async throws {
        let next = Next()
        await #expect(throws: SessionBearer.SessionMissing.self) {
            _ = try await SessionBearer(store: InMemorySessionTokenStore(.sample), needsHTTPS: true).intercept(
                HTTPRequest(method: .post, scheme: "http", authority: "example.test", path: "/v1/discover"),
                body: nil, baseURL: URL(string: "http://example.test")!, operationID: "postDiscover", next: { try await next.call($0, $1, $2) }
            )
        }
        #expect(next.requests.isEmpty)
    }
}
