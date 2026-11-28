import Foundation
import HTTPTypes
import OpenAPIRuntime
import Security
import SwiftData
import Testing

@testable import Seasign

// MARK: Fixtures

/// Stands in for the API's account routes: sign-in and sign-out (Better
/// Auth, not in the spec), the link route and account deletion. Each path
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
    static let link = "/v1/subscription/link"
    static let account = "/v1/account"

    init() {
        answer(Self.signIn, Self.signedIn())
        answer(Self.signOut, Answer(status: 200, json: #"{"success":true}"#))
        answer(Self.link, Self.linked)
        answer(Self.account, Self.deleted(revoked: true, mayRenew: false))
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
    static let linked = Answer(
        status: 200,
        json: #"{"linked":true,"active":true,"tier":"ai","state":"active","expiresAt":1767225600000,"environment":"Sandbox"}"#
    )
    static func deleted(revoked: Bool, mayRenew: Bool) -> Answer {
        Answer(status: 200, json: #"{"deleted":true,"appleAccessRevoked":\#(revoked),"subscriptionMayRenew":\#(mayRenew)}"#)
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

/// A purchase on this phone, with an obviously fake purchase token.
let samplePurchaseLink = PurchaseLink(
    transactionID: 2_000_000_123_456_789,
    originalTransactionID: 2_000_000_000_000_001,
    productID: SubscriptionTier.ai.productID,
    appAccountToken: UUID(uuidString: "7D3C1F0A-2B4E-4C6D-8E9F-0A1B2C3D4E5F")!
)

/// A clock the account tests can move (the owed link's wait, task 239).
final class AccountClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 1_795_000_000)
    var now: Date { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value = value.addingTimeInterval(seconds) } }
}

/// The purchase `StoreKitStorefront.currentPurchaseLink` would give, which a
/// test can change (an upgrade in Apple's sheet, task 239).
@MainActor
final class PurchaseBox {
    var link: PurchaseLink?
    private(set) var reads = 0
    init(_ link: PurchaseLink?) { self.link = link }
    func read() -> PurchaseLink? {
        reads += 1
        return link
    }
}

@MainActor
struct AccountHarness {
    let account: AccountModel
    let stub: AccountStub
    let store: any SessionTokenStore
    /// The in-memory store under `store` (the same one unless `store` was given).
    let memory: InMemorySessionTokenStore
    let apple: FakeAppleSignIn
    let subscription: TestSubscription
    let google: FakeAccountGoogle
    let appleUsers: InMemoryAppleUserStore
    let defaults: UserDefaults
    let clock: AccountClock
    let purchase: PurchaseBox

    init(
        _ standing: SubscriptionStanding = .ai,
        token: SessionToken? = nil,
        apple answers: [Result<AppleCredential, AppleSignInFailure>] = [.success(.sample(1)), .success(.sample(2))],
        link: PurchaseLink? = samplePurchaseLink,
        stub: AccountStub = AccountStub(),
        store: InMemorySessionTokenStore? = nil,
        wrap: ((InMemorySessionTokenStore, UserDefaults) -> any SessionTokenStore)? = nil,
        defaults given: UserDefaults? = nil
    ) {
        self.stub = stub
        memory = store ?? InMemorySessionTokenStore(token)
        apple = FakeAppleSignIn(answers)
        subscription = TestSubscription(standing)
        google = FakeAccountGoogle()
        appleUsers = InMemoryAppleUserStore()
        defaults = given ?? UserDefaults(suiteName: "seasign.tests.account." + UUID().uuidString)!
        self.store = wrap?(memory, defaults) ?? memory
        clock = AccountClock()
        let purchase = PurchaseBox(link)
        self.purchase = purchase
        let server = URL(string: "https://example.test")!
        let clock = self.clock
        account = AccountModel(
            store: self.store,
            appleUsers: appleUsers,
            auth: AuthClient(serverURL: server, transport: stub, needsHTTPS: true),
            api: SeasignAPI(serverURL: server, transport: stub, keyNeedsHTTPS: true, session: self.store),
            apple: apple,
            subscription: subscription,
            purchaseLink: { purchase.read() },
            defaults: defaults,
            retryDelay: .zero,
            now: { clock.now }
        )
        account.google = google
    }
}

// MARK: Offering sign-in

@Suite @MainActor struct AccountOfferTests {
    /// Only a subscriber (either tier) with no session is offered sign-in.
    @Test func theRule() {
        for state in SubscriptionState.allCases {
            for session in [SessionStatus.absent, .present, .unknown] {
                #expect(
                    AccountRules.offersSignIn(state: state, session: session) == (state == .subscribed && session == .absent),
                    "\(state) \(session)"
                )
            }
        }
    }

    /// Free, Lapsed and Unknown: no row, and `signIn()` (however reached)
    /// shows no Apple sheet and sends nothing; the subscription is read
    /// again before deciding.
    @Test(arguments: [SubscriptionStanding.free, .lapsed, .unknown])
    func neverWithoutASubscription(_ standing: SubscriptionStanding) async {
        let h = AccountHarness(standing)
        #expect(!h.account.offersSignIn)
        await h.account.signIn()
        #expect(h.subscription.reads == 1)
        #expect(h.apple.requests.isEmpty)
        #expect(h.stub.requests.isEmpty)
        #expect(h.memory.stored == nil)
        await h.account.purchaseCompleted()
        #expect(!h.account.showsSetup)
    }

    /// Subscribed on either tier, signed out: offered (the row), and the
    /// sheet after a purchase opens.
    @Test(arguments: [SubscriptionStanding.base, .ai])
    func aSubscriberWithoutASessionIsOffered(_ standing: SubscriptionStanding) async {
        let h = AccountHarness(standing)
        #expect(h.account.offersSignIn)
        await h.account.purchaseCompleted()
        #expect(h.account.showsSetup)
        #expect(h.stub.requests.isEmpty)
        h.account.notNow()
        #expect(!h.account.showsSetup)
        #expect(h.account.offersSignIn)
    }

    /// Signed in, or a Keychain that cannot be read: not offered.
    @Test func notOfferedWhenSignedInOrUnreadable() async {
        let signedIn = AccountHarness(.ai, token: .sample)
        #expect(!signedIn.account.offersSignIn)
        let store = InMemorySessionTokenStore()
        store.setFailure(KeychainFailure(status: errSecInteractionNotAllowed))
        let unreadable = AccountHarness(.ai, store: store)
        #expect(unreadable.account.sessionStatus == .unknown)
        #expect(!unreadable.account.offersSignIn)
        await unreadable.account.signIn()
        #expect(unreadable.apple.requests.isEmpty)
    }

    /// A person who paid and did not sign in keeps Settings: signing in or
    /// not never changes what the subscription allows.
    @Test func paidWithoutSignInKeepsSettings() {
        let access = SubscriptionAccess(standing: .base, isSignedIn: false)
        #expect(access.allowsPaidFeatures)
        #expect(SettingsAccess(state: access.state) == .full)
        #expect(SettingsGate.decision(for: access.state) == .settings)
    }
}

// MARK: Sign-in

@Suite @MainActor struct AccountSignInTests {
    /// Sign in with Apple with a hashed nonce, the token and the raw nonce
    /// to the API, the bearer from `set-auth-token` into the store, then the
    /// link with the purchase's IDs.
    @Test func signInStoresTheBearerAndLinks() async throws {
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

        let links = h.stub.requests(AccountStub.link)
        #expect(links.count == 1)
        #expect(links[0].header("authorization") == "Bearer " + AccountStub.bearer)
        let linkBody = try #require(links[0].json)
        #expect(linkBody["transactionId"] as? String == "2000000123456789")
        #expect(linkBody["appAccountToken"] as? String == "7d3c1f0a-2b4e-4c6d-8e9f-0a1b2c3d4e5f")
        #expect(!h.account.linkOwed)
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
        #expect(stub.requests(AccountStub.link).isEmpty)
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
            apple: FakeAppleSignIn([.success(.sample())]),
            subscription: TestSubscription(.ai),
            purchaseLink: { samplePurchaseLink },
            defaults: h.defaults
        )
        await account.signIn()
        #expect(account.note == .notSaved)
        #expect(!account.isSignedIn)
        let signOut = h.stub.requests(AccountStub.signOut)
        #expect(signOut.count == 1)
        #expect(signOut.first?.header("authorization") == "Bearer " + AccountStub.bearer)
        #expect(h.stub.requests(AccountStub.link).isEmpty)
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

// MARK: Linking

@Suite @MainActor struct AccountLinkTests {
    /// Each answer of the link route, signed in.
    @Test func eachLinkAnswer() async {
        let cases: [(AccountStub.Answer, AccountNote?, Bool)] = [
            (AccountStub.linked, nil, false),
            (AccountStub.error(409, "already_linked"), .alreadyLinked, false),
            (AccountStub.error(422, "not_linkable"), .notLinkable, false),
            // Task 239: a 400 would be refused again, so it is not owed.
            (AccountStub.error(400, "invalid_request"), .notLinkable, false),
            (AccountStub.error(429, "rate_limited"), .linkLater, true),
            (AccountStub.error(503, "verification_unavailable"), .linkLater, true),
            (AccountStub.error(503, "auth_unavailable"), .linkLater, true),
            (AccountStub.error(500, "internal_error"), .linkLater, true),
            (AccountStub.noAnswer, .linkLater, true),
        ]
        for (answer, note, owed) in cases {
            let stub = AccountStub()
            stub.answer(AccountStub.link, answer)
            let h = AccountHarness(token: .sample, stub: stub)
            await h.account.purchaseCompleted()
            #expect(stub.requests(AccountStub.link).count == 1, "\(answer.status)")
            #expect(h.account.note == note, "\(answer.status)")
            #expect(h.account.linkOwed == owed, "\(answer.status)")
            #expect(h.defaults.bool(forKey: AccountModel.linkOwedKey) == owed)
            // 503 and the rest keep the session.
            #expect(h.memory.stored == .sample, "\(answer.status)")
            #expect(h.account.isSignedIn)
        }
    }

    /// 401 from the link: the session has ended. The token goes, AI is
    /// told, this phone's push channels are stopped.
    @Test func a401EndsTheSession() async {
        let stub = AccountStub()
        stub.answer(AccountStub.link, AccountStub.error(401, "unauthorized"))
        let h = AccountHarness(token: .sample, stub: stub)
        var told = 0
        h.account.onSessionChange = { told += 1 }
        await h.account.linkNow()
        await h.account.pushStop?.value
        #expect(h.memory.stored == nil)
        #expect(!h.account.isSignedIn)
        #expect(told == 1)
        #expect(h.google.stops == 1)
        #expect(h.account.note == .sessionEnded)
        #expect(!h.account.linkOwed)
    }

    /// An owed link is tried again when the app opens once its wait has
    /// passed (task 239), and on Try again.
    @Test func anOwedLinkIsTriedAgain() async {
        let stub = AccountStub()
        stub.answer(AccountStub.link, AccountStub.error(503, "verification_unavailable"), AccountStub.linked)
        let h = AccountHarness(token: .sample, stub: stub)
        await h.account.purchaseCompleted()
        #expect(h.account.linkOwed)
        h.clock.advance(AccountModel.firstLinkWait)
        await h.account.appBecameActive()
        #expect(stub.requests(AccountStub.link).count == 2)
        #expect(!h.account.linkOwed)
        #expect(h.account.note == nil)
        // Nothing owed: opening the app sends nothing.
        await h.account.appBecameActive()
        #expect(stub.requests(AccountStub.link).count == 2)
    }

    /// No purchase on this phone, or one without a purchase token: nothing sent.
    @Test func nothingToLinkSendsNothing() async {
        let none = AccountHarness(token: .sample, link: nil)
        await none.account.purchaseCompleted()
        #expect(none.stub.requests.isEmpty)
        var tokenless = samplePurchaseLink
        tokenless.appAccountToken = nil
        let h = AccountHarness(token: .sample, link: tokenless)
        await h.account.purchaseCompleted()
        #expect(h.stub.requests.isEmpty)
        #expect(h.account.note == .notLinkable)
    }

    /// After an upgrade (2.99 to 5.99) through the gate while signed in, the
    /// link is called; the debug storefront's purchases never reach it.
    @Test func linkIsCalledAfterAnUpgrade() async {
        let h = AccountHarness(token: .sample)
        let store = ScriptedSubscriptionStore(FixedSubscriptionStore.reading(for: .base))
        let real = SubscriptionModel(store: store)
        await real.refresh()
        let storefront = ScriptedStorefront()
        storefront.afterPurchase = { store.reading = FixedSubscriptionStore.reading(for: .ai) }
        let gate = UpgradeModel(subscription: real, storefront: storefront, confirmDelay: .zero)
        gate.afterPurchase = { await h.account.purchaseCompleted() }
        await gate.loadOffer()
        await gate.upgrade(to: .ai) { _, _ in .userCancelled }
        #expect(storefront.purchases == 1)
        #expect(h.stub.requests(AccountStub.link).count == 1)

        // A restore that finds the subscription links too.
        await gate.restore()
        #expect(h.stub.requests(AccountStub.link).count == 2)

        // A cancelled purchase does not.
        storefront.purchaseOutcome = .cancelled
        let free = UpgradeModel(subscription: SubscriptionModel(store: FixedSubscriptionStore(standing: .free)), storefront: storefront)
        free.afterPurchase = { await h.account.purchaseCompleted() }
        await free.refreshSubscription()
        await free.loadOffer()
        await free.upgrade(to: .base) { _, _ in .userCancelled }
        #expect(h.stub.requests(AccountStub.link).count == 2)

        // A debug state's purchase buys nothing and links nothing.
        let debug = UpgradeModel(subscription: real, storefront: storefront)
        debug.afterPurchase = { await h.account.purchaseCompleted() }
        debug.setDebugState(.free)
        await debug.loadOffer()
        await debug.upgrade(to: .base) { _, _ in .userCancelled }
        #expect(debug.debugStorefrontForTests.purchases == 1)
        #expect(h.stub.requests(AccountStub.link).count == 2)
    }

    /// Signed out, a confirmed purchase offers the sheet and links nothing.
    @Test func aPurchaseSignedOutOffersTheSheet() async {
        let h = AccountHarness()
        let store = ScriptedSubscriptionStore(FixedSubscriptionStore.reading(for: .free))
        let real = SubscriptionModel(store: store)
        await real.refresh()
        let storefront = ScriptedStorefront()
        storefront.afterPurchase = { store.reading = FixedSubscriptionStore.reading(for: .base) }
        let gate = UpgradeModel(subscription: real, storefront: storefront, confirmDelay: .zero)
        gate.afterPurchase = { await h.account.purchaseCompleted() }
        await gate.loadOffer()
        await gate.upgrade(to: .base) { _, _ in .userCancelled }
        #expect(h.account.showsSetup)
        #expect(h.stub.requests.isEmpty)
    }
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
    /// token is wiped, and the answer's two facts are kept for the notes.
    @Test func deletionSendsTheCodeAndDeviceTokenAndWipes() async throws {
        let stub = AccountStub()
        stub.answer(AccountStub.account, AccountStub.deleted(revoked: false, mayRenew: true))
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
        #expect(h.account.deletion == .init(appleAccessRevoked: false, subscriptionMayRenew: true))
        #expect(h.google.forgets == 1)
        // Not offered again straight after a deletion.
        #expect(!h.account.offersSignIn)
    }

    /// A 503, then a 401 on the one retry: deleted, with both notes; the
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
        #expect(h.account.deletion == .init(appleAccessRevoked: false, subscriptionMayRenew: true))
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
/// The rule still needs Subscribed, the AI tier, a token and the
/// confirmation (`AISendRuleTests`); here: the account's sign-in gives AI
/// its token, and a sign-out or a 401 from any session route takes it away
/// before the next discover.
@Suite @MainActor struct AccountAIRuleTests {
    private let discover = DiscoverStub()
    private let feedStub = FeedStub()

    private func pair(
        _ standing: SubscriptionStanding = .ai,
        token: SessionToken?,
        stub: AccountStub = AccountStub()
    ) throws -> (AccountHarness, AISearchModel) {
        let store = InMemorySessionTokenStore(token)
        let h = AccountHarness(standing, stub: stub, store: store)
        let context = try inMemoryContext()
        let row = SkyStore(context: context).settings()
        row.aiModeRaw = AIMode.aiSearch.rawValue
        row.aiInterestsText = "tide pools"
        row.aiSharingConfirmed = true
        try context.save()
        let ai = AISearchModel(
            api: stubbedDiscoverAPI(discover, session: store),
            context: context,
            sessionStore: store,
            feed: FeedModel(api: stubbedFeedAPI(feedStub), context: context),
            subscription: TestSubscription(standing)
        )
        ai.setAppActive(true)
        h.account.onSessionChange = { [weak ai] in ai?.refreshSessionStatus() }
        h.account.onAIRefusalMayBeStale = { [weak ai] in ai?.forgetServerRefusal() }
        ai.sessionEnded = { [weak account = h.account] in account?.sessionDidEnd() }
        return (h, ai)
    }

    /// Signed out, nothing is sent; after the account's sign-in the search
    /// carries the stored bearer.
    @Test func signInGivesAISearchItsSession() async throws {
        let (h, ai) = try pair(token: nil)
        await ai.searchNow()
        #expect(discover.count == 0)
        await h.account.signIn()
        #expect(ai.sessionStatus == .present)
        await ai.searchNow()
        #expect(discover.count == 1)
        #expect(authorization(discover.requests[0]) == "Bearer " + AccountStub.bearer)
    }

    /// A sign-in on the 2.99 tier still sends no discover.
    @Test func theBaseTierStillSendsNothing() async throws {
        let (h, ai) = try pair(.base, token: nil)
        await h.account.signIn()
        #expect(h.memory.stored != nil)
        await ai.searchNow()
        #expect(discover.count == 0)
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

    /// A 401 from the link route or the delete route: the next discover sends nothing.
    @Test(arguments: [AccountStub.link, AccountStub.account])
    func a401FromASessionRouteStopsAI(_ path: String) async throws {
        let stub = AccountStub()
        stub.answer(path, AccountStub.error(401, "unauthorized"))
        let (h, ai) = try pair(token: .sample, stub: stub)
        if path == AccountStub.link { await h.account.linkNow() } else { await h.account.deleteAccount() }
        #expect(h.memory.stored == nil)
        #expect(!ai.isActive)
        await ai.searchNow()
        #expect(discover.count == 0)
    }

    /// `AIRule.mayRun` checks the state itself, not only through the tier
    /// that `SubscriptionAccess`'s init drops for anything but Subscribed
    /// (a mutation that removed the state check survived every other test).
    @Test func mayRunChecksTheStateItself() {
        for state in [SubscriptionState.free, .lapsed, .unknown] {
            var access = SubscriptionAccess(standing: .ai, isSignedIn: true)
            access.state = state
            #expect(access.tier == .ai)
            #expect(!AIRule.mayRun(access), "\(state)")
            #expect(!AIRule.maySend(subscription: access, signedIn: true, confirmed: true), "\(state)")
        }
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

    /// A 401 from discover itself ends the session in the account too, and
    /// this phone's push channels are stopped.
    @Test func a401FromDiscoverEndsTheAccountsSession() async throws {
        let (h, ai) = try pair(token: .sample)
        discover.answer(.unauthorized, discoverErrorJSON("unauthorized"))
        await ai.searchNow()
        #expect(discover.count == 1)
        await h.account.pushStop?.value
        #expect(h.memory.stored == nil)
        #expect(!h.account.isSignedIn)
        #expect(h.google.stops == 1)
        await ai.searchNow()
        #expect(discover.count == 1)
    }
}
