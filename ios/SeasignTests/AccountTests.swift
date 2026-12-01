import Foundation
import HTTPTypes
import OpenAPIRuntime
import Security
import SwiftData
import Testing

@testable import Seasign

// MARK: Fixtures

/// Stands in for the API's account routes: sign-in and sign-out (Better
/// Auth, not in the spec) and account deletion. Each path
/// answers from its own queue (the last answer repeats); every request is
/// recorded. It reflects as nothing: what it records holds tokens.
final class AccountStub: ClientTransport, CustomReflectable, @unchecked Sendable {
    var customMirror: Mirror { Mirror(self, children: [:]) }

    struct Answer {
        var status: Int
        var json: String = "{}"
        var headers: [String: String] = [:]
        /// No answer at all (a network failure).
        var fails = false
        /// The transport error a failure throws.
        var failure: URLError.Code = .networkConnectionLost
    }

    struct Recorded {
        var request: HTTPRequest
        var body: Data
        var path: String { request.path ?? "" }
        func header(_ name: String) -> String? { request.headerFields[HTTPField.Name(name)!] }
        var json: [String: Any]? { try? JSONSerialization.jsonObject(with: body) as? [String: Any] }
    }

    private let lock = NSLock()
    private var answers: [String: [Answer]] = [:]
    private var recorded: [Recorded] = []
    /// Requests to these paths wait for `release()` (task 239).
    private var heldPaths: Set<String> = []
    private var held: [CheckedContinuation<Void, Never>] = []

    func hold(_ path: String) { lock.withLock { _ = heldPaths.insert(path) } }
    var waitingCount: Int { lock.withLock { held.count } }
    func release() {
        let waiting = lock.withLock {
            heldPaths = []
            let list = held
            held = []
            return list
        }
        for continuation in waiting { continuation.resume() }
    }

    static let signIn = AuthClient.signInPath
    static let signOut = AuthClient.signOutPath
    static let account = "/v1/account"

    init() {
        answer(Self.signIn, Self.signedIn())
        answer(Self.signOut, Answer(status: 200, json: #"{"success":true}"#))
        answer(Self.account, Self.deleted(revoked: true))
    }

    func answer(_ path: String, _ answers: Answer...) {
        lock.withLock { self.answers[path] = answers }
    }

    var requests: [Recorded] { lock.withLock { recorded } }
    func requests(_ path: String) -> [Recorded] { requests.filter { $0.path == path } }

    func send(_ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String) async throws -> (HTTPResponse, HTTPBody?) {
        var data = Data()
        if let body { data = try await Data(collecting: body, upTo: 1 << 20) }
        let path = request.path ?? ""
        let answer: Answer = lock.withLock {
            recorded.append(Recorded(request: request, body: data))
            var queue = answers[path] ?? [Answer(status: 404)]
            let next = queue.count > 1 ? queue.removeFirst() : queue[0]
            answers[path] = queue
            return next
        }
        if lock.withLock({ heldPaths.contains(path) }) {
            await withCheckedContinuation { continuation in
                lock.withLock { held.append(continuation) }
            }
        }
        if answer.fails { throw URLError(answer.failure) }
        var fields = HTTPFields()
        fields[.contentType] = "application/json"
        for (name, value) in answer.headers { fields[HTTPField.Name(name)!] = value }
        return (HTTPResponse(status: .init(code: answer.status), headerFields: fields), HTTPBody(answer.json))
    }

    // Canned answers
    static let bearer = "fake-bearer-from-header.signature0000"
    static func signedIn(_ bearer: String = AccountStub.bearer, user: String? = "u1") -> Answer {
        // The body's token differs from the header's: only the header counts.
        let account = user.map { #","user":{"id":"\#($0)","email":"someone@example.test"}"# } ?? ""
        return Answer(status: 200, json: #"{"token":"body-token-not-the-bearer"\#(account)}"#, headers: ["set-auth-token": bearer])
    }
    static func error(_ status: Int, _ code: String) -> Answer {
        Answer(status: status, json: #"{"error":"\#(code)","message":"Fixed text"}"#, headers: status == 429 ? ["Retry-After": "60"] : [:])
    }
    /// The API's answer since task 256: no `subscriptionMayRenew`.
    static func deleted(revoked: Bool) -> Answer {
        Answer(status: 200, json: #"{"deleted":true,"appleAccessRevoked":\#(revoked)}"#)
    }
    static let noAnswer = Answer(status: 0, fails: true)
}

/// The account's Google side, recorded.
@MainActor
final class FakeAccountGoogle: AccountGoogleHooks {
    var accountDeviceToken: APNsDeviceToken? = APNsDeviceToken(Data([0x00, 0xfc, 0x13, 0xad]))
    var token: GoogleSecret? = GoogleSecret("ya29.fake/google+token=")
    private(set) var stops = 0
    private(set) var forgets = 0

    func accountGoogleToken() async -> GoogleSecret? { token }
    func stopPushAfterSessionEnded() async { stops += 1 }
    func forgetPushAfterDeletion() { forgets += 1 }
}

@MainActor
struct AccountHarness {
    let account: AccountModel
    let stub: AccountStub
    let store: any SessionTokenStore
    /// The in-memory store under `store` (the same one unless `store` was given).
    let memory: InMemorySessionTokenStore
    let apple: FakeAppleSignIn
    let google: FakeAccountGoogle
    let appleUsers: InMemoryAppleUserStore
    /// For a store `wrap` builds (`RetiringSessionTokenStore`).
    let defaults: UserDefaults

    init(
        token: SessionToken? = nil,
        apple answers: [Result<AppleCredential, AppleSignInFailure>] = [.success(.sample(1)), .success(.sample(2))],
        stub: AccountStub = AccountStub(),
        store: InMemorySessionTokenStore? = nil,
        wrap: ((InMemorySessionTokenStore, UserDefaults) -> any SessionTokenStore)? = nil,
        defaults given: UserDefaults? = nil
    ) {
        self.stub = stub
        memory = store ?? InMemorySessionTokenStore(token)
        apple = FakeAppleSignIn(answers)
        google = FakeAccountGoogle()
        appleUsers = InMemoryAppleUserStore()
        defaults = given ?? UserDefaults(suiteName: "seasign.tests.account." + UUID().uuidString)!
        self.store = wrap?(memory, defaults) ?? memory
        let server = URL(string: "https://example.test")!
        account = AccountModel(
            store: self.store,
            appleUsers: appleUsers,
            auth: AuthClient(serverURL: server, transport: stub, needsHTTPS: true),
            api: SeasignAPI(serverURL: server, transport: stub, keyNeedsHTTPS: true, session: self.store),
            apple: apple,
            retryDelay: .zero
        )
        account.google = google
    }
}

// MARK: Offering sign-in

@Suite @MainActor struct AccountOfferTests {
    /// Since task 257 (the app is free): anyone with no session is offered
    /// sign-in; no subscription is asked.
    @Test func theRule() {
        #expect(AccountRules.offersSignIn(session: .absent))
        #expect(!AccountRules.offersSignIn(session: .present))
        #expect(!AccountRules.offersSignIn(session: .unknown))
    }

    /// Signed out, on a fresh install: offered, and `signIn()` shows Apple's
    /// sheet and signs in. Nothing else is sent: there is no purchase to link.
    @Test func anyoneSignedOutIsOfferedAndCanSignIn() async {
        let h = AccountHarness()
        #expect(h.account.offersSignIn)
        await h.account.signIn()
        #expect(h.apple.requests.count == 1)
        #expect(h.memory.stored?.secret == AccountStub.bearer)
        #expect(h.stub.requests.map(\.path) == [AccountStub.signIn])
        #expect(!h.account.offersSignIn)
    }

    /// Signed in, or a Keychain that cannot be read: not offered.
    @Test func notOfferedWhenSignedInOrUnreadable() async {
        let signedIn = AccountHarness(token: .sample)
        #expect(!signedIn.account.offersSignIn)
        let store = InMemorySessionTokenStore()
        store.setFailure(KeychainFailure(status: errSecInteractionNotAllowed))
        let unreadable = AccountHarness(store: store)
        #expect(unreadable.account.sessionStatus == .unknown)
        #expect(!unreadable.account.offersSignIn)
        await unreadable.account.signIn()
        #expect(unreadable.apple.requests.isEmpty)
    }

    /// After a deletion on this phone: offered again at once (task 257), the
    /// deletion's notes stay until a new sign-in, which clears them.
    @Test func offeredAgainAfterADeletion() async {
        let h = AccountHarness(token: .sample, apple: [.success(.sample(1)), .success(.sample(2))])
        await h.account.deleteAccount()
        #expect(h.account.deletion != nil)
        #expect(h.account.offersSignIn)
        await h.account.signIn()
        #expect(h.account.isSignedIn)
        #expect(h.account.deletion == nil)
    }
}

// MARK: Sign-in

@Suite @MainActor struct AccountSignInTests {
    /// Sign in with Apple with a hashed nonce, the token and the raw nonce
    /// to the API, the bearer from `set-auth-token` into the store. Nothing
    /// else is sent (no link since task 257).
    @Test func signInStoresTheBearer() async throws {
        let h = AccountHarness()
        var told = 0
        h.account.onSessionChange = { told += 1 }
        await h.account.signIn()

        #expect(h.memory.stored?.secret == AccountStub.bearer)
        #expect(h.account.isSignedIn)
        #expect(told == 1)
        #expect(h.appleUsers.read() == AppleCredential.sample(1).userID)

        let request = try #require(h.apple.requests.first)
        #expect(request.wantsEmail)
        let signIns = h.stub.requests(AccountStub.signIn)
        #expect(signIns.count == 1)
        let body = try #require(signIns[0].json)
        #expect(body["provider"] as? String == "apple")
        let idToken = try #require(body["idToken"] as? [String: String])
        #expect(idToken["token"] == "fake-identity-token-1")
        let raw = try #require(idToken["nonce"])
        #expect(raw.count == 64)
        #expect(SignInNonce.sha256Hex(raw) == request.nonceHash)
        #expect(raw != request.nonceHash)
        #expect(signIns[0].header("authorization") == nil)

        #expect(h.stub.requests.count == 1)
        #expect(h.account.note == nil)
    }

    /// `token_used`: never sent again, nothing stored, one Apple request.
    @Test func tokenUsedIsNotRetried() async {
        let stub = AccountStub()
        stub.answer(AccountStub.signIn, AccountStub.error(401, "token_used"), AccountStub.signedIn())
        let h = AccountHarness(stub: stub)
        await h.account.signIn()
        #expect(stub.requests(AccountStub.signIn).count == 1)
        #expect(h.apple.requests.count == 1)
        #expect(h.memory.stored == nil)
        #expect(h.account.note == .tokenUsed)
        // The next attempt asks Apple for a new token.
        await h.account.signIn()
        let tokens = stub.requests(AccountStub.signIn).compactMap { ($0.json?["idToken"] as? [String: String])?["token"] }
        #expect(tokens == ["fake-identity-token-1", "fake-identity-token-2"])
        #expect(h.memory.stored?.secret == AccountStub.bearer)
    }

    /// A 500 is retried once with the same token and nonce; a second 500 stops.
    @Test func a500IsRetriedOnceWithTheSameToken() async throws {
        let stub = AccountStub()
        stub.answer(AccountStub.signIn, AccountStub.error(500, "internal_error"), AccountStub.signedIn())
        let h = AccountHarness(stub: stub)
        await h.account.signIn()
        let signIns = stub.requests(AccountStub.signIn)
        #expect(signIns.count == 2)
        #expect(signIns[0].body == signIns[1].body)
        #expect(h.apple.requests.count == 1)
        #expect(h.memory.stored?.secret == AccountStub.bearer)

        let twice = AccountStub()
        twice.answer(AccountStub.signIn, AccountStub.error(500, "internal_error"))
        let h2 = AccountHarness(stub: twice)
        await h2.account.signIn()
        #expect(twice.requests(AccountStub.signIn).count == 2)
        #expect(h2.memory.stored == nil)
        #expect(h2.account.note == .signInRejected)
    }

    /// 503, 429, 400 and no answer: one request, nothing stored, a note.
    @Test func otherAnswersStopWithANote() async {
        let cases: [(AccountStub.Answer, AccountNote)] = [
            (AccountStub.error(503, "auth_unavailable"), .unavailable),
            (AccountStub.error(429, "rate_limited"), .tooManyTries),
            (AccountStub.error(400, "invalid_request"), .noAnswer),
            (AccountStub.noAnswer, .noAnswer),
            // A 200 without the header: the token is spent, never resent.
            (AccountStub.Answer(status: 200, json: #"{"token":"t"}"#), .noAnswer),
        ]
        for (answer, note) in cases {
            let stub = AccountStub()
            stub.answer(AccountStub.signIn, answer)
            let h = AccountHarness(stub: stub)
            await h.account.signIn()
            #expect(stub.requests(AccountStub.signIn).count == 1, "\(note)")
            #expect(h.memory.stored == nil)
            #expect(h.account.note == note)
        }
    }

    /// Closing Apple's sheet: nothing sent, nothing said. A sheet that fails: a note.
    @Test func appleCancelOrFailure() async {
        let cancelled = AccountHarness(apple: [.failure(.cancelled)])
        await cancelled.account.signIn()
        #expect(cancelled.stub.requests.isEmpty)
        #expect(cancelled.account.note == nil)
        let failed = AccountHarness(apple: [.failure(.failed)])
        await failed.account.signIn()
        #expect(failed.stub.requests.isEmpty)
        #expect(failed.account.note == .appleFailed)
    }

    /// A Keychain that will not take the token: not signed in, and the
    /// server's session is ended with it.
    @Test func aTokenThatCannotBeSavedIsSignedOut() async {
        let h = AccountHarness()
        let failing = FailingSaveStore()
        let server = URL(string: "https://example.test")!
        let account = AccountModel(
            store: failing,
            appleUsers: InMemoryAppleUserStore(),
            auth: AuthClient(serverURL: server, transport: h.stub, needsHTTPS: true),
            api: SeasignAPI(serverURL: server, transport: h.stub, session: failing),
            apple: FakeAppleSignIn([.success(.sample())])
        )
        await account.signIn()
        #expect(account.note == .notSaved)
        #expect(!account.isSignedIn)
        let signOut = h.stub.requests(AccountStub.signOut)
        #expect(signOut.count == 1)
        #expect(signOut.first?.header("authorization") == "Bearer " + AccountStub.bearer)
    }

    /// Release builds send no identity token over plain http.
    @Test func nothingOverPlainHTTPWhenHTTPSIsNeeded() async {
        let stub = AccountStub()
        let auth = AuthClient(serverURL: URL(string: "http://example.test")!, transport: stub, needsHTTPS: true)
        let answer = await auth.signIn(identityToken: AppleSecret("fake-identity-token-1")!, nonce: "n")
        #expect(answer == .noAnswer)
        #expect(stub.requests.isEmpty)
    }

    /// The nonce: 64 hex characters, the hash is SHA-256 hex, and it never prints.
    @Test func theNonce() throws {
        let nonce = try #require(SignInNonce())
        #expect(nonce.raw.count == 64)
        #expect(nonce.raw.allSatisfy { $0.isHexDigit })
        #expect(SignInNonce(raw: "abc").hashed == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect("\(nonce)" == "<redacted>")
        #expect(String(describing: AppleSecret("secret-code")!) == "<redacted>")
        #expect(SignInNonce()?.raw != SignInNonce()?.raw)
    }
}

/// A Keychain store that reads nothing and refuses to save.
final class FailingSaveStore: SessionTokenStore, @unchecked Sendable {
    func read() throws -> SessionToken? { nil }
    func save(_ token: SessionToken) throws { throw KeychainFailure(status: errSecNotAvailable) }
    func delete() throws {}
}

// MARK: Sign-out and Apple's credential state

@Suite @MainActor struct AccountSignOutTests {
    @Test func signOutRemovesTheTokenAndTellsTheServer() async {
        let h = AccountHarness(token: .sample)
        var told = 0
        h.account.onSessionChange = { told += 1 }
        await h.account.signOut()
        await h.account.pushStop?.value
        #expect(h.memory.stored == nil)
        #expect(!h.account.isSignedIn)
        #expect(told == 1)
        #expect(h.google.stops == 1)
        let signOut = h.stub.requests(AccountStub.signOut)
        #expect(signOut.count == 1)
        #expect(signOut[0].header("authorization") == "Bearer " + SessionToken.sample.secret)
    }

    /// The server failing does not keep the person signed in on the phone.
    @Test func signOutWorksWhenTheServerFails() async {
        let stub = AccountStub()
        stub.answer(AccountStub.signOut, AccountStub.error(503, "auth_unavailable"))
        let h = AccountHarness(token: .sample, stub: stub)
        await h.account.signOut()
        #expect(h.memory.stored == nil)
    }

    /// Removed under Settings > Apple Account > Sign in with Apple: signed
    /// out when the app opens. Authorized: nothing changes.
    @Test func aRevokedAppleSignInSignsOut() async {
        let h = AccountHarness(token: .sample)
        h.appleUsers.save("000000.sample")
        await h.account.appBecameActive()
        #expect(h.memory.stored == .sample)
        h.apple.state = .revoked
        await h.account.appBecameActive()
        #expect(h.memory.stored == nil)
        #expect(h.appleUsers.read() == nil)
    }
}

// MARK: Deletion

@Suite @MainActor struct AccountDeletionTests {
    /// The fresh code, the device token and the Google token are sent, the
    /// token is wiped, and whether Apple's access was revoked is kept for
    /// the notes (the answer's subscription fact is not, task 257).
    @Test func deletionSendsTheCodeAndDeviceTokenAndWipes() async throws {
        let stub = AccountStub()
        stub.answer(AccountStub.account, AccountStub.deleted(revoked: false))
        let h = AccountHarness(token: .sample, stub: stub)
        var told = 0
        h.account.onSessionChange = { told += 1 }
        await h.account.deleteAccount()

        let request = try #require(stub.requests(AccountStub.account).first)
        #expect(stub.requests(AccountStub.account).count == 1)
        #expect(request.request.method == .delete)
        #expect(request.header("authorization") == "Bearer " + SessionToken.sample.secret)
        // `/`, `+` and `=` reach the server as Apple gave them.
        #expect(request.header("x-apple-authorization-code") == "fake/auth+code=1")
        #expect(request.header("x-device-token") == "00fc13ad")
        #expect(request.header("x-google-token") == "ya29.fake/google+token=")
        #expect(h.apple.requests.first?.wantsEmail == false)

        #expect(h.memory.stored == nil)
        #expect(told == 1)
        #expect(h.account.deletion == .init(appleAccessRevoked: false))
        #expect(h.google.forgets == 1)
        // Offered again (task 257: accounts are free).
        #expect(h.account.offersSignIn)
    }

    /// A 503, then a 401 on the one retry: deleted, with Apple's note; the
    /// retry carries the same code.
    @Test func a401AfterA503MeansDeleted() async {
        let stub = AccountStub()
        stub.answer(AccountStub.account, AccountStub.error(503, "deletion_unavailable"), AccountStub.error(401, "unauthorized"))
        let h = AccountHarness(token: .sample, stub: stub)
        await h.account.deleteAccount()
        let sent = stub.requests(AccountStub.account)
        #expect(sent.count == 2)
        #expect(sent[0].header("x-apple-authorization-code") == sent[1].header("x-apple-authorization-code"))
        #expect(h.memory.stored == nil)
        #expect(h.account.deletion == .init(appleAccessRevoked: false))
        #expect(h.apple.requests.count == 1)
    }

    /// 503 twice: not confirmed, the session kept. Task 239: nothing of it
    /// carries over, so the person's next, separate try that gets a 401 is
    /// an ended session, not a deletion.
    @Test func twoUnconfirmedAttemptsKeepTheSession() async {
        let stub = AccountStub()
        stub.answer(AccountStub.account, AccountStub.error(503, "deletion_unavailable"))
        let h = AccountHarness(token: .sample, stub: stub)
        await h.account.deleteAccount()
        #expect(stub.requests(AccountStub.account).count == 2)
        #expect(h.memory.stored == .sample)
        #expect(h.account.note == .deletionUnconfirmed)
        #expect(h.account.deletion == nil)

        stub.answer(AccountStub.account, AccountStub.error(401, "unauthorized"))
        await h.account.deleteAccount()
        #expect(stub.requests(AccountStub.account).count == 3)
        #expect(h.memory.stored == nil)
        #expect(h.account.deletion == nil)
        #expect(h.account.note == .sessionEnded)
    }

    /// A 401 with no unconfirmed attempt before: the session ended, not
    /// necessarily deleted.
    @Test func a401FirstIsAnEndedSession() async {
        let stub = AccountStub()
        stub.answer(AccountStub.account, AccountStub.error(401, "unauthorized"))
        let h = AccountHarness(token: .sample, stub: stub)
        await h.account.deleteAccount()
        await h.account.pushStop?.value
        #expect(stub.requests(AccountStub.account).count == 1)
        #expect(h.memory.stored == nil)
        #expect(h.account.deletion == nil)
        #expect(h.account.note == .sessionEnded)
        #expect(h.google.stops == 1)
    }

    /// 429 and 500 keep the session and say so; no retry.
    @Test func refusalsKeepTheSession() async {
        for (answer, note) in [(AccountStub.error(429, "rate_limited"), AccountNote.tooManyTries), (AccountStub.error(500, "internal_error"), .deletionFailed)] {
            let stub = AccountStub()
            stub.answer(AccountStub.account, answer)
            let h = AccountHarness(token: .sample, stub: stub)
            await h.account.deleteAccount()
            #expect(stub.requests(AccountStub.account).count == 1)
            #expect(h.memory.stored == .sample)
            #expect(h.account.note == note)
        }
    }

    /// Closing Apple's sheet deletes nothing; a sheet that fails does not
    /// block the deletion (sent without a code, so access is not revoked).
    @Test func appleSheetAtDeletion() async throws {
        let cancelled = AccountHarness(token: .sample, apple: [.failure(.cancelled)])
        await cancelled.account.deleteAccount()
        #expect(cancelled.stub.requests.isEmpty)
        #expect(cancelled.memory.stored == .sample)

        let failed = AccountHarness(token: .sample, apple: [.failure(.failed)])
        await failed.account.deleteAccount()
        let request = try #require(failed.stub.requests(AccountStub.account).first)
        #expect(request.header("x-apple-authorization-code") == nil)
        #expect(failed.memory.stored == nil)
    }

    /// No device token known: none sent, and the channels are stopped by unwatch instead.
    @Test func withoutADeviceToken() async throws {
        let h = AccountHarness(token: .sample)
        h.google.accountDeviceToken = nil
        h.google.token = nil
        await h.account.deleteAccount()
        await h.account.pushStop?.value
        let request = try #require(h.stub.requests(AccountStub.account).first)
        #expect(request.header("x-device-token") == nil)
        #expect(request.header("x-google-token") == nil)
        #expect(h.google.stops == 1)
        #expect(h.google.forgets == 0)
    }
}

// MARK: The hard rule with a real session

/// Task 14 makes the session token exist, so AI search can really send.
/// The rule needs a session, a provider, its key and the confirmation
/// (`AISendRuleTests`); here: the account's sign-in lets AI search run, and
/// a sign-out, a deletion or a 401 from any session route stops it before
/// the next discover. The session is never sent to discover, and the
/// provider refusing the key never ends it.
@Suite @MainActor struct AccountAIRuleTests {
    private let discover = DiscoverStub()
    private let feedStub = FeedStub()

    private func pair(
        token: SessionToken?,
        stub: AccountStub = AccountStub()
    ) throws -> (AccountHarness, AISearchModel) {
        let store = InMemorySessionTokenStore(token)
        let h = AccountHarness(stub: stub, store: store)
        let context = try inMemoryContext()
        let row = SkyStore(context: context).settings()
        row.aiModeRaw = AIMode.aiSearch.rawValue
        row.aiInterestsText = "tide pools"
        row.aiProviderRaw = AIKeyProvider.openai.rawValue
        row.aiConfirmedProvidersRaw = AIKeyProvider.openai.rawValue
        try context.save()
        let ai = AISearchModel(
            api: stubbedDiscoverAPI(discover, session: store),
            context: context,
            keyStore: InMemoryKeyStore([.openai: APIKey(typed: fakeKey)!]),
            sessionStore: store,
            feed: FeedModel(api: stubbedFeedAPI(feedStub), context: context)
        )
        ai.setAppActive(true)
        h.account.onSessionChange = { [weak ai] in ai?.refreshSessionStatus() }
        return (h, ai)
    }

    /// Signed out, nothing is sent; after the account's sign-in a search
    /// goes, with the key and without the bearer.
    @Test func signInLetsAISearchRun() async throws {
        let (h, ai) = try pair(token: nil)
        await ai.searchNow()
        #expect(discover.count == 0)
        #expect(ai.precondition.message == "AI search needs you to sign in.")
        await h.account.signIn()
        #expect(ai.sessionStatus == .present)
        await ai.searchNow()
        #expect(discover.count == 1)
        #expect(authorization(discover.requests[0]) == nil)
        #expect(llmKeyHeader(discover.requests[0]) == fakeKey)
    }

    @Test func signOutStopsAIAtOnce() async throws {
        let (h, ai) = try pair(token: .sample)
        #expect(ai.isActive)
        await h.account.signOut()
        #expect(!ai.isActive)
        await ai.searchNow()
        await ai.refreshIfDue()
        #expect(discover.count == 0)
    }

    /// A 401 from the delete route: the next discover sends nothing.
    @Test func a401FromASessionRouteStopsAI() async throws {
        let stub = AccountStub()
        stub.answer(AccountStub.account, AccountStub.error(401, "unauthorized"))
        let (h, ai) = try pair(token: .sample, stub: stub)
        await h.account.deleteAccount()
        #expect(h.memory.stored == nil)
        #expect(!ai.isActive)
        await ai.searchNow()
        #expect(discover.count == 0)
    }

    /// A deletion that answers 200 stops AI at once too.
    @Test func aDeletionStopsAI() async throws {
        let (h, ai) = try pair(token: .sample)
        #expect(ai.isActive)
        await h.account.deleteAccount()
        #expect(h.account.deletion != nil)
        #expect(!ai.isActive)
        await ai.searchNow()
        await ai.refreshIfDue()
        #expect(discover.count == 0)
    }

    /// A 401 from discover is the provider refusing the key (task 258): the
    /// account's session is not touched and no push channel is stopped.
    @Test func a401FromDiscoverNeverEndsTheAccountsSession() async throws {
        let (h, ai) = try pair(token: .sample)
        discover.answer(.unauthorized, discoverErrorJSON("invalid_key"))
        await ai.searchNow()
        #expect(discover.count == 1)
        #expect(ai.problem == .invalidKey)
        #expect(h.memory.stored == .sample)
        #expect(h.account.isSignedIn)
        #expect(h.google.stops == 0)
        #expect(ai.sessionStatus == .present)
    }
}
