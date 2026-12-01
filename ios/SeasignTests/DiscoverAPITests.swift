import Foundation
import HTTPTypes
import OpenAPIRuntime
import Testing

@testable import Seasign

/// `SeasignAPI.discover` through the generated client and a stub transport
/// (task 258: the person's own key in `X-LLM-Key`, Anthropic or OpenAI; no
/// `Authorization`, even when signed in).
@Suite struct DiscoverAPITests {
    private var key: APIKey { APIKey(typed: fakeKey)! }

    private func discover(
        _ api: SeasignAPI,
        provider: AIKeyProvider = .anthropic,
        timezone: String? = nil
    ) async throws -> DiscoverAnswer {
        try await api.discover(key: key, provider: provider, interests: ["x"], timezone: timezone)
    }

    @Test func decodesTheAnswer() async throws {
        let stub = DiscoverStub()
        let answer = try await stubbedDiscoverAPI(stub).discover(key: key, provider: .anthropic, interests: ["tide pools"], timezone: "America/New_York")
        #expect(answer.searchedAt == instant("2026-11-15T23:00:00Z"))
        #expect(answer.provider == .anthropic)
        #expect(answer.items.count == 3)
        #expect(answer.items[0].published == instant("2026-11-15T20:00:00Z"))
        #expect(answer.items[0].interest == "tide pools")
        #expect(answer.items[1].published == nil)
        #expect(answer.items[1].excerpt == nil)
        #expect(answer.items[1].interest == nil)
    }

    @Test func decodesAnOpenAIAnswer() async throws {
        let stub = DiscoverStub()
        stub.answer(.ok, discoverJSONOpenAI)
        let answer = try await discover(stubbedDiscoverAPI(stub), provider: .openai)
        #expect(answer.provider == .openai)
        #expect(answer.items.count == 3)
    }

    /// The key goes in `X-LLM-Key` and nowhere else: not in the path, the
    /// query or the body, and not in any other header. No `Authorization`
    /// is sent although the API's session store holds a token: discover
    /// needs no account at the server.
    @Test func theKeyIsInItsHeaderOnlyAndNoSessionIsSent() async throws {
        let stub = DiscoverStub()
        _ = try await stubbedDiscoverAPI(stub).discover(key: key, provider: .openai, interests: ["tide pools", "lake ice"], timezone: "America/Chicago")
        let recorded = try #require(stub.requests.first)
        #expect(llmKeyHeader(recorded) == fakeKey)
        #expect(authorization(recorded) == nil)
        #expect(recorded.request.path?.contains(fakeKey) == false)
        for field in recorded.request.headerFields where field.name != RawKeyHeader.name {
            #expect(!field.value.contains(fakeKey))
            #expect(!field.value.contains(fakeSession))
        }
        let body = String(decoding: recorded.body, as: UTF8.self)
        #expect(!body.contains(fakeKey))
        #expect(!body.contains(fakeSession))
        let object = try #require(try JSONSerialization.jsonObject(with: recorded.body) as? [String: Any])
        #expect(object["provider"] as? String == "openai")
        #expect(object["interests"] as? [String] == ["tide pools", "lake ice"])
        #expect(object["timezone"] as? String == "America/Chicago")
        #expect(Set(object.keys) == ["provider", "interests", "timezone"])
    }

    /// Signed out, the call is sent all the same: whether a search may go is
    /// `AIRule`'s decision in the model, and the server needs no session.
    @Test func theAPICallNeedsNoSession() async throws {
        let stub = DiscoverStub()
        _ = try await discover(stubbedDiscoverAPI(stub, session: InMemorySessionTokenStore()))
        #expect(stub.count == 1)
        #expect(stub.requests.first.flatMap(authorization) == nil)
    }

    /// Exactly the two providers, each sent as itself.
    @Test func eachProviderIsSentAsItself() async throws {
        #expect(AIKeyProvider.allCases.map(\.rawValue) == ["anthropic", "openai"])
        for provider in AIKeyProvider.allCases {
            let stub = DiscoverStub()
            _ = try await discover(stubbedDiscoverAPI(stub), provider: provider)
            #expect(stub.requests.first.flatMap(sentProvider) == provider.rawValue)
        }
    }

    /// The generated client percent-encodes header values; `RawKeyHeader`
    /// puts the key's own characters back.
    @Test func aKeyWithSlashesPlusesAndEqualsArrivesAsTyped() async throws {
        let stub = DiscoverStub()
        let typed = "fake/key+not=real%2F0000"
        _ = try await stubbedDiscoverAPI(stub).discover(key: APIKey(typed: typed)!, provider: .anthropic, interests: ["x"], timezone: nil)
        #expect(stub.requests.first.flatMap(llmKeyHeader) == typed)
    }

    @Test func noTimeZoneIsLeftOut() async throws {
        let stub = DiscoverStub()
        _ = try await discover(stubbedDiscoverAPI(stub))
        let recorded = try #require(stub.requests.first)
        let object = try #require(try JSONSerialization.jsonObject(with: recorded.body) as? [String: Any])
        #expect(object["timezone"] == nil)
    }

    /// Each status maps to its own failure; 401 is the provider refusing the
    /// key, never a session problem.
    @Test(arguments: [
        (400, "invalid_request", SeasignAPI.DiscoverFailure.invalidRequest),
        (401, "invalid_key", .invalidKey),
        (402, "quota_exceeded", .quotaExceeded),
        (500, "internal_error", .internalError),
        (502, "provider_error", .providerError),
        (504, "timeout", .timeout),
        // Statuses the API no longer sends.
        (403, "subscription_required", .unavailable),
        (503, "search_unavailable", .unavailable),
        // A redirect is never followed (see RedirectTests); if one comes
        // back it is a failure like any status the API does not send.
        (307, "internal_error", .unavailable),
        (301, "internal_error", .unavailable),
    ])
    func eachErrorStatusMapsToItsFailure(status: Int, code: String, expected: SeasignAPI.DiscoverFailure) async {
        let stub = DiscoverStub()
        // The server's message holds the key, as a misbehaving server might.
        stub.answer(.init(code: status), #"{"error":"\#(code)","message":"bad \#(fakeKey)"}"#)
        do {
            _ = try await discover(stubbedDiscoverAPI(stub))
            Issue.record("expected a failure")
        } catch {
            #expect(error as? SeasignAPI.DiscoverFailure == expected)
            #expect(!String(describing: error).contains(fakeKey))
            #expect(!String(reflecting: error).contains(fakeKey))
            #expect(!error.localizedDescription.contains(fakeKey))
        }
    }

    /// 429 is told apart by `Retry-After` alone: ours always sends one (the
    /// delay kept in 1...3600 seconds), the provider's limit never does.
    @Test(arguments: [
        ("60", SeasignAPI.DiscoverFailure.limitedByServer(retryAfter: 60)),
        (" 120 ", .limitedByServer(retryAfter: 120)),
        ("0", .limitedByServer(retryAfter: 1)),
        ("99999", .limitedByServer(retryAfter: 3600)),
    ] as [(String, SeasignAPI.DiscoverFailure)])
    func a429WithRetryAfterIsOurLimit(header: String, expected: SeasignAPI.DiscoverFailure) async {
        let stub = DiscoverStub()
        stub.answer(.init(code: 429), #"{"error":"rate_limited","message":"limited \#(fakeKey)"}"#, retryAfter: header)
        do {
            _ = try await discover(stubbedDiscoverAPI(stub))
            Issue.record("expected a failure")
        } catch {
            #expect(error as? SeasignAPI.DiscoverFailure == expected)
            var dumped = ""
            dump(error, to: &dumped)
            #expect(!dumped.contains(fakeKey))
            #expect(!String(reflecting: error).contains(fakeKey))
        }
    }

    @Test(arguments: [nil, "soon", "Wed, 21 Oct 2026 07:28:00 GMT"] as [String?])
    func a429WithoutAReadableRetryAfterIsTheProvidersLimit(header: String?) async {
        let stub = DiscoverStub()
        stub.answer(.init(code: 429), discoverErrorJSON("rate_limited"), retryAfter: header)
        await #expect(throws: SeasignAPI.DiscoverFailure.rateLimited) {
            try await discover(stubbedDiscoverAPI(stub))
        }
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

    // MARK: https only for the key (Release builds)

    /// With the Release rule on, a server that is not https never receives
    /// the key: nothing reaches the transport at all.
    @Test(arguments: ["http://example.test", "HTTP://example.test", "ftp://example.test", "example.test"])
    func withTheHTTPSRuleOnAPlainServerGetsNothing(server: String) async throws {
        let stub = DiscoverStub()
        let api = SeasignAPI(serverURL: try #require(URL(string: server)), transport: stub, keyNeedsHTTPS: true)
        await #expect(throws: SeasignAPI.DiscoverFailure.unavailable) { try await discover(api) }
        #expect(stub.count == 0)
    }

    @Test(arguments: ["https://example.test", "HTTPS://example.test"])
    func withTheHTTPSRuleOnAnHTTPSServerIsCalled(server: String) async throws {
        let stub = DiscoverStub()
        let api = SeasignAPI(serverURL: try #require(URL(string: server)), transport: stub, keyNeedsHTTPS: true)
        _ = try await discover(api)
        #expect(stub.count == 1)
        #expect(stub.requests.first.flatMap(llmKeyHeader) == fakeKey)
    }

    /// Debug builds talk to `wrangler dev` over plain http.
    @Test func withTheHTTPSRuleOffAPlainServerIsCalled() async throws {
        let stub = DiscoverStub()
        let api = SeasignAPI(serverURL: URL(string: "http://localhost:8787")!, transport: stub, keyNeedsHTTPS: false)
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
        stub.answer(.ok, #"{"items":[{"title":1}],"provider":"anthropic"}"#)
        await #expect(throws: SeasignAPI.DiscoverFailure.unavailable) { try await discover(stubbedDiscoverAPI(stub)) }
    }

    /// The answer of the builds of 2026-11-27 (`kept`, no `provider`) is no
    /// longer the API's: it fails to decode, softly.
    @Test func theOldAnswerShapeIsUnavailable() async {
        let stub = DiscoverStub()
        stub.answer(.ok, #"{"items":[],"searchedAt":"2026-11-15T23:00:00Z","kept":false}"#)
        await #expect(throws: SeasignAPI.DiscoverFailure.unavailable) { try await discover(stubbedDiscoverAPI(stub)) }
    }

    /// A transport error is wrapped by the generated client in an error that
    /// describes the request, header included. None of it may come through.
    @Test func aTransportErrorCarriesNothingOfTheRequest() async {
        let stub = DiscoverStub()
        stub.fail(with: EchoingError(text: "x-llm-key: " + fakeKey))
        do {
            _ = try await discover(stubbedDiscoverAPI(stub))
            Issue.record("expected a failure")
        } catch {
            #expect(error as? SeasignAPI.DiscoverFailure == .unavailable)
            var dumped = ""
            dump(error, to: &dumped)
            #expect(!dumped.contains(fakeKey))
            #expect(!String(reflecting: error).contains(fakeKey))
        }
    }

    /// No other route ever carries `X-LLM-Key`.
    @Test func noOtherRouteCarriesTheKey() async throws {
        let stub = DiscoverStub()
        stub.answer(.ok, #"{"ok":true}"#)
        let api = stubbedDiscoverAPI(stub)
        _ = try? await api.health()
        _ = await api.pullSettings()
        for recorded in stub.requests {
            #expect(llmKeyHeader(recorded) == nil)
        }
        #expect(stub.count == 2)
    }
}

/// `SessionBearer`, the middleware that adds the session token: only to the
/// operations that need a session (discover is not one since task 258),
/// never without a token, and never over plain http while the https rule
/// is on.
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
        request: HTTPRequest = HTTPRequest(method: .get, scheme: "https", authority: "example.test", path: "/v1/sync/settings")
    ) async throws -> Next {
        let next = Next()
        _ = try await bearer.intercept(request, body: nil, baseURL: URL(string: base)!, operationID: operation, next: { try await next.call($0, $1, $2) })
        return next
    }

    @Test func theTokenIsAddedToASyncRequest() async throws {
        let next = try await run(SessionBearer(store: InMemorySessionTokenStore(.sample), needsHTTPS: true), operation: "getSyncSettings")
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
                    HTTPRequest(method: .get, scheme: "https", authority: "example.test", path: "/v1/sync/settings"),
                    body: nil, baseURL: URL(string: "https://example.test")!, operationID: "getSyncSettings", next: { try await next.call($0, $1, $2) }
                )
            }
            #expect(next.requests.isEmpty)
        }
    }

    /// Routes that need no session never carry the token, discover among
    /// them, and an `Authorization` header from anywhere else is never
    /// passed on.
    @Test func otherRoutesNeverCarryTheToken() async throws {
        var request = HTTPRequest(method: .get, scheme: "https", authority: "example.test", path: "/v1/sky?zip=10001")
        request.headerFields[.authorization] = "Bearer not-ours"
        for operation in ["postDiscover", "getSky", "postFeed", "postCalendarEvents", "getGoogleCalendars", "getHealth"] {
            let next = try await run(
                SessionBearer(store: InMemorySessionTokenStore(.sample), needsHTTPS: false),
                operation: operation, request: request
            )
            #expect(next.requests.count == 1)
            #expect(next.requests.first?.headerFields[.authorization] == nil)
        }
    }

    /// Every operation the spec marks with `bearerAuth` is in the list, and
    /// nothing else: not discover, not the removed subscription link.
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
        #expect(!bearer.contains("postDiscover"))
        #expect(!SessionBearer.operations.contains("postSubscriptionLink"))
        #expect(bearer == SessionBearer.operations)
    }

    @Test func withTheHTTPSRuleOnAPlainServerGetsNoToken() async throws {
        let next = Next()
        await #expect(throws: SessionBearer.SessionMissing.self) {
            _ = try await SessionBearer(store: InMemorySessionTokenStore(.sample), needsHTTPS: true).intercept(
                HTTPRequest(method: .get, scheme: "http", authority: "example.test", path: "/v1/sync/settings"),
                body: nil, baseURL: URL(string: "http://example.test")!, operationID: "getSyncSettings", next: { try await next.call($0, $1, $2) }
            )
        }
        #expect(next.requests.isEmpty)
    }
}
