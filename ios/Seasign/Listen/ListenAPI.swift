import Foundation
import OpenAPIRuntime

/// The Listen routes' answers in the app's own types (task 249's shapes).
enum ListenAnswer {
    /// One link's row, from resolve or from the feed route.
    struct Row: Equatable, Sendable {
        enum Videos: Equatable, Sendable { case regular, all }

        var name: String
        var title: String?
        var url: String?
        var published: Date?
        var videos: Videos?
        var audioUrl: String?
        var audioLeftOut: Bool?
        var durationSeconds: Int?
    }

    /// A link resolve could read: what to store, and its row now.
    struct Resolved: Equatable, Sendable {
        var kind: ListenKind
        var canonical: String
        var opensIn: ListenOpensIn?
        var row: Row
    }

    enum Resolve: Equatable, Sendable {
        case resolved(Resolved)
        case failed(ListenLinkProblem)
    }

    /// One entry of `POST /v1/listen/feed`'s answer, by request index.
    enum FeedRow: Equatable, Sendable {
        case row(Row)
        case failed(ListenLinkProblem)
    }
}

extension SeasignAPI {
    /// Why a Listen request failed as a whole. Payload-free.
    enum ListenFailure: Error, Equatable {
        /// 400: a bad body (more than 20 links, say).
        case invalidRequest
        /// No answer, a 500, or something unreadable.
        case unavailable
        /// The API's own per-network limit (429): wait `retryAfter` seconds.
        case rateLimited(retryAfter: Int)
    }

    /// `POST /v1/listen/resolve`: what a pasted link is, its canonical form
    /// and its row now, or why it cannot be read (`.failed`, not thrown).
    /// Throws a `ListenFailure`.
    func resolveListen(url: String) async throws -> ListenAnswer.Resolve {
        let output: Operations.postListenResolve.Output
        do {
            output = try await client.postListenResolve(body: .json(.init(url: url)))
        } catch {
            if let delay = ServerRateLimit.delay(after: error) { throw ListenFailure.rateLimited(retryAfter: delay) }
            throw ListenFailure.unavailable
        }
        switch output {
        case .ok(let response):
            guard let body = try? response.body.json else { throw ListenFailure.unavailable }
            guard body.ok else {
                let problem = body.error.flatMap { ListenLinkProblem(rawValue: $0.rawValue) } ?? .fetchFailed
                return .failed(problem)
            }
            guard let rawKind = body.kind, let kind = ListenKind(rawValue: rawKind.rawValue),
                  let canonical = body.canonical, !canonical.isEmpty,
                  let name = body.name
            else { throw ListenFailure.unavailable }
            return .resolved(ListenAnswer.Resolved(
                kind: kind,
                canonical: canonical,
                opensIn: body.opensIn.flatMap { ListenOpensIn(rawValue: $0.rawValue) },
                row: ListenAnswer.Row(
                    name: name,
                    title: body.title,
                    url: body.url,
                    published: body.published,
                    videos: body.videos.map { $0 == .all ? .all : .regular },
                    audioUrl: body.audioUrl,
                    audioLeftOut: body.audioLeftOut,
                    durationSeconds: body.durationSeconds
                )
            ))
        case .badRequest:
            throw ListenFailure.invalidRequest
        case .tooManyRequests(let response):
            throw ListenFailure.rateLimited(retryAfter: ServerRateLimit.delay(response.headers.Retry_hyphen_After))
        default:
            throw ListenFailure.unavailable
        }
    }

    /// `POST /v1/listen/feed`: one row per link (1 to 20), in request
    /// order. A link that cannot be read is `.failed` at its index; a row
    /// missing from the answer is nil. Throws a `ListenFailure`.
    func listenFeed(links: [ListenRequest]) async throws -> [ListenAnswer.FeedRow?] {
        let output: Operations.postListenFeed.Output
        do {
            output = try await client.postListenFeed(body: .json(.init(links: links.map { link in
                Components.Schemas.ListenLink(
                    kind: Components.Schemas.ListenLink.kindPayload(rawValue: link.kind.rawValue) ?? .podcast,
                    canonical: link.canonical,
                    opensIn: link.kind == .youtubePlaylist ? link.opensIn?.rawValue : nil
                )
            })))
        } catch {
            if let delay = ServerRateLimit.delay(after: error) { throw ListenFailure.rateLimited(retryAfter: delay) }
            throw ListenFailure.unavailable
        }
        switch output {
        case .ok(let response):
            guard let body = try? response.body.json else { throw ListenFailure.unavailable }
            var rows = [ListenAnswer.FeedRow?](repeating: nil, count: links.count)
            for row in body.rows where rows.indices.contains(row.index) && rows[row.index] == nil {
                if row.ok, let name = row.name {
                    rows[row.index] = .row(ListenAnswer.Row(
                        name: name,
                        title: row.title,
                        url: row.url,
                        published: row.published,
                        videos: row.videos.map { $0 == .all ? .all : .regular },
                        audioUrl: row.audioUrl,
                        audioLeftOut: row.audioLeftOut,
                        durationSeconds: row.durationSeconds
                    ))
                } else {
                    rows[row.index] = .failed(row.error.flatMap { ListenLinkProblem(rawValue: $0.rawValue) } ?? .fetchFailed)
                }
            }
            return rows
        case .badRequest:
            throw ListenFailure.invalidRequest
        case .tooManyRequests(let response):
            throw ListenFailure.rateLimited(retryAfter: ServerRateLimit.delay(response.headers.Retry_hyphen_After))
        default:
            throw ListenFailure.unavailable
        }
    }
}
