import Foundation
import HTTPTypes
import OpenAPIRuntime

/// The two Better Auth calls the phone makes, which are not in the OpenAPI
/// spec (`api/src/routes/auth.ts`):
///
///     POST /api/auth/sign-in/social   { provider: "apple", idToken: { token, nonce } }
///     POST /api/auth/sign-out         Authorization: Bearer <session token>
///
/// The session token is the `set-auth-token` header of the sign-in's 200,
/// kept byte for byte; the body's `token` is refused by the server (it
/// checks the signature). Requests go through the same transport as every
/// other API call (`SeasignAPI.defaultTransport`: no cookies, no cache, no
/// redirects), and in Release builds nothing is sent to a server that is
/// not https. Nothing here logs; failures carry no payload.
struct AuthClient: Sendable {
    let serverURL: URL
    let transport: any ClientTransport
    let needsHTTPS: Bool

    init(
        serverURL: URL = SeasignAPI.defaultServerURL,
        transport: any ClientTransport = SeasignAPI.defaultTransport,
        needsHTTPS: Bool = SeasignAPI.keyNeedsHTTPSByDefault
    ) {
        self.serverURL = serverURL
        self.transport = transport
        self.needsHTTPS = needsHTTPS
    }

    static let signInPath = "/api/auth/sign-in/social"
    static let signOutPath = "/api/auth/sign-out"
    static let tokenHeader = HTTPField.Name("set-auth-token")!

    /// How a sign-in ended.
    enum SignInAnswer: Equatable, Sendable {
        /// 200 with a usable `set-auth-token`, and the account's user ID
        /// from the body (`user.id`), nil when the body names none.
        case signedIn(SessionToken, account: String?)
        /// 401 `token_used`: this identity token has signed in once already.
        /// Never sent again; ask Apple for a new one.
        case tokenUsed
        /// Another 401: Better Auth did not take the token (or a one-off
        /// race on the server). The token is still unused.
        case rejected
        /// 500 `internal_error`: the token is still unused (task 236).
        case failed
        /// 503 `auth_unavailable`: try again later.
        case unavailable
        /// 429: wait this many seconds.
        case rateLimited(Int)
        /// 400, another status, a 200 without a usable header, no answer at
        /// all, or nothing sent (plain http in Release). The token may have
        /// been used: never sent again.
        case noAnswer
    }

    private var mayBeSent: Bool {
        !needsHTTPS || serverURL.scheme?.lowercased() == "https"
    }

    /// Sends the identity token and the raw nonce once.
    func signIn(identityToken: AppleSecret, nonce: String) async -> SignInAnswer {
        guard mayBeSent else { return .noAnswer }
        let body: [String: Any] = ["provider": "apple", "idToken": ["token": identityToken.text, "nonce": nonce]]
        // Sorted keys: the one retry sends the very same bytes.
        guard let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]) else { return .noAnswer }
        var request = HTTPRequest(method: .post, scheme: nil, authority: nil, path: Self.signInPath)
        request.headerFields[.contentType] = "application/json"
        request.headerFields[.accept] = "application/json"
        let response: HTTPResponse
        let responseBody: HTTPBody?
        do {
            (response, responseBody) = try await transport.send(request, body: HTTPBody(data), baseURL: serverURL, operationID: "authSignIn")
        } catch {
            // Dropped on purpose: nothing of the request is kept.
            return .noAnswer
        }
        switch response.status.code {
        case 200:
            guard let value = response.headerFields[Self.tokenHeader], let token = SessionToken(value) else { return .noAnswer }
            return .signedIn(token, account: await Self.userID(responseBody))
        case 401:
            return await Self.errorCode(responseBody) == "token_used" ? .tokenUsed : .rejected
        case 429:
            return .rateLimited(ServerRateLimit.delay(response.headerFields[HTTPField.Name("Retry-After")!].flatMap(ServerRateLimit.parse)))
        case 500:
            return .failed
        case 503:
            return .unavailable
        default:
            return .noAnswer
        }
    }

    /// Ends `token`'s session on the server. Best effort: the phone forgets
    /// the token whatever the answer, so the result only says whether the
    /// server answered 200.
    @discardableResult
    func signOut(_ token: SessionToken) async -> Bool {
        guard mayBeSent else { return false }
        var request = HTTPRequest(method: .post, scheme: nil, authority: nil, path: Self.signOutPath)
        request.headerFields[.authorization] = "Bearer " + token.secret
        do {
            let (response, _) = try await transport.send(request, body: nil, baseURL: serverURL, operationID: "authSignOut")
            return response.status.code == 200
        } catch {
            return false
        }
    }

    /// The account's user ID in a sign-in's 200 (`user.id`, Better Auth's
    /// body, passed on by the API unchanged), or nil. Only that field is
    /// read; the body's own `token` is never used or kept.
    private static func userID(_ body: HTTPBody?) async -> String? {
        guard let body, let data = try? await Data(collecting: body, upTo: 64 * 1024),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let user = object["user"] as? [String: Any],
              let id = user["id"] as? String, !id.isEmpty, id.count <= 256
        else { return nil }
        return id
    }

    /// The `error` field of a small JSON error body, or nil.
    private static func errorCode(_ body: HTTPBody?) async -> String? {
        guard let body, let data = try? await Data(collecting: body, upTo: 16 * 1024),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return object["error"] as? String
    }
}
