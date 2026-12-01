import Foundation
import HTTPTypes
import OpenAPIRuntime

// The twelve sync operations (`/v1/sync/*`, task 222; Listen links since
// task 252) in the app's own types (task 237). Rows travel as `SyncRow`: one
// shape for every collection, field names as the API's, so the engine and
// the tests' fake server need one code path. Calendar links are credentials: no type here prints a
// row's fields, and no failure carries anything from a request or answer.

/// One field's value as it travels.
enum SyncValue: Equatable, Sendable {
    case text(String)
    case int(Int)
    case number(Double)
    case bool(Bool)
    case null

    var text: String? {
        if case .text(let value) = self { return value }
        return nil
    }

    var int: Int? {
        switch self {
        case .int(let value): value
        case .number(let value): value.isFinite ? Int(value) : nil
        default: nil
        }
    }

    var number: Double? {
        switch self {
        case .number(let value): value
        case .int(let value): Double(value)
        default: nil
        }
    }

    var bool: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }
}

/// One row of a collection, pushed or pulled: a live row with every field,
/// or a deletion with none. Prints as its ID only: a calendar link's
/// fields hold the link.
struct SyncRow: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// Lower case.
    var id: String
    /// Unix ms.
    var updatedAt: Int
    var deleted: Bool
    /// By the API's field names; empty on a deletion.
    var fields: [String: SyncValue]

    init(id: String, updatedAt: Int, deleted: Bool = false, fields: [String: SyncValue] = [:]) {
        self.id = id.lowercased()
        self.updatedAt = updatedAt
        self.deleted = deleted
        self.fields = deleted ? [:] : fields
    }

    var description: String { "SyncRow(\(id))" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: ["id": id]) }
}

/// One page of a pull.
struct SyncPage: Sendable, Equatable {
    var rows: [SyncRow]
    var cursor: String
    var more: Bool
    var reset: Bool
    /// Why the cursor could not be continued (task 241): nil when `reset`
    /// is false, else `"tombstones_dropped"`, `"restored"` or a value this
    /// build does not know (read as `"restored"`).
    var resetReason: String? = nil
    /// The server's sync epoch (task 241), compared only for equality.
    var epoch: String = ""
}

/// What a push did with one row (`SyncPushResult.outcome`).
enum SyncOutcome: Sendable, Equatable {
    case applied
    case stale
    case limitReached
}

/// One push result (`SyncPushResult`, `SyncSettingResult`): what was done,
/// and the `updatedAt` (ms) the server holds after the push (task 241 round
/// 2): the time stored when applied (the time sent held to the server's
/// clock), the stored one when stale; nil for `limitReached`, or from a
/// server that does not say.
struct SyncPushed: Sendable, Equatable {
    var outcome: SyncOutcome
    var storedAt: Int? = nil
}

/// The synced settings (`SYNCED_SETTING_KEYS`). Since task 247 the AI mode
/// and the interests too (the user's decision of 2026-11-30); they are data
/// only: taking them never starts a search, gives the one-time confirmation
/// or loosens any check (`AIRule`). Nothing else syncs: not the voice, not
/// the confirmations (`aiConfirmedProvidersRaw`, asked on each phone for
/// each provider), not the provider chosen (`aiProviderRaw`) or its key,
/// not this phone's AI search state. In the order a pull applies them: the interests
/// before the mode, since Let AI Search with no interest reads as Use My
/// List (`SyncLocal.take`).
enum SyncSettingKey: String, CaseIterable, Sendable {
    case zip
    case hudHue
    case hudLightness
    case aiInterests
    case aiMode
}

/// One setting with the time of its last change (Unix ms).
struct SyncSetting: Equatable, Sendable {
    /// `.text` for the zip, the AI mode (`my_list` or `ai_search`) and the
    /// interests, `.number` for the colour, `.null` for none (the zip and
    /// the colour only: the AI mode and the interests are never null).
    var value: SyncValue
    var updatedAt: Int
}

/// What a settings pull answered.
struct SyncSettingsPull: Equatable, Sendable {
    var settings: [SyncSettingKey: SyncSetting]
    /// The server's sync epoch (task 241), compared only for equality.
    var epoch: String = ""
    /// Settings the server holds but cannot read now (task 241: today only
    /// the interests, when its key for them is missing or changed); left
    /// out of `settings`. Not "never synced": this phone keeps its own value
    /// and mark, and does not push it because of this.
    var unreadable: Set<SyncSettingKey> = []
}

/// Why a sync request failed as a whole. Payload-free.
enum SyncFailure: Error, Equatable, Sendable {
    /// No session token on this phone: nothing was sent.
    case signedOut
    /// 401: the session has ended.
    case sessionEnded
    /// 403: the server refused. Since task 256 the API no longer answers
    /// 403 on sync (the spec lists none); one that comes anyway is still
    /// read as this, and sync waits (`SyncEngine.refusalWait`). Never a lapse.
    case forbidden
    /// 400: the server refused this request; the same one would be refused again.
    case invalidRequest
    /// 429: wait this many seconds.
    case rateLimited(Int)
    /// 503 (any code), 500, an answer that could not be read, or no answer:
    /// try again later.
    case unavailable
}

/// What the sync engine needs from the API. `SeasignAPI` in the app; the
/// tests run the real `SeasignAPI` over a fake server's transport.
protocol SyncTransport: Sendable {
    func pull(_ table: SyncTable, cursor: String) async -> Result<SyncPage, SyncFailure>
    /// Results by row ID (lower case).
    func push(_ table: SyncTable, rows: [SyncRow]) async -> Result<[String: SyncPushed], SyncFailure>
    func pullSettings() async -> Result<SyncSettingsPull, SyncFailure>
    func pushSettings(_ settings: [SyncSettingKey: SyncSetting]) async -> Result<[SyncSettingKey: SyncPushed], SyncFailure>
}

extension SeasignAPI: SyncTransport {
    /// The rows a page asks for (the server's default).
    static let syncPageRows = 100

    func pull(_ table: SyncTable, cursor: String) async -> Result<SyncPage, SyncFailure> {
        guard session.current() != nil else { return .failure(.signedOut) }
        guard secretMayBeSent else { return .failure(.unavailable) }
        let limit = String(Self.syncPageRows)
        do {
            switch table {
            case .calendarLinks:
                let output = try await client.getSyncCalendarLinks(query: .init(cursor: cursor, limit: limit))
                switch output {
                case .ok(let response):
                    guard let body = try? response.body.json else { return .failure(.unavailable) }
                    return .success(SyncPage(rows: body.rows.map(Self.row), cursor: body.cursor, more: body.more, reset: body.reset, resetReason: body.resetReason, epoch: body.epoch))
                case .badRequest: return .failure(.invalidRequest)
                case .unauthorized: return .failure(.sessionEnded)
                case .undocumented(statusCode: 403, _): return .failure(.forbidden)
                case .tooManyRequests(let response): return .failure(.rateLimited(ServerRateLimit.delay(response.headers.Retry_hyphen_After)))
                default: return .failure(.unavailable)
                }
            case .sites:
                let output = try await client.getSyncSites(query: .init(cursor: cursor, limit: limit))
                switch output {
                case .ok(let response):
                    guard let body = try? response.body.json else { return .failure(.unavailable) }
                    return .success(SyncPage(rows: body.rows.map(Self.row), cursor: body.cursor, more: body.more, reset: body.reset, resetReason: body.resetReason, epoch: body.epoch))
                case .badRequest: return .failure(.invalidRequest)
                case .unauthorized: return .failure(.sessionEnded)
                case .undocumented(statusCode: 403, _): return .failure(.forbidden)
                case .tooManyRequests(let response): return .failure(.rateLimited(ServerRateLimit.delay(response.headers.Retry_hyphen_After)))
                default: return .failure(.unavailable)
                }
            case .savedItems:
                let output = try await client.getSyncSavedItems(query: .init(cursor: cursor, limit: limit))
                switch output {
                case .ok(let response):
                    guard let body = try? response.body.json else { return .failure(.unavailable) }
                    return .success(SyncPage(rows: body.rows.map(Self.row), cursor: body.cursor, more: body.more, reset: body.reset, resetReason: body.resetReason, epoch: body.epoch))
                case .badRequest: return .failure(.invalidRequest)
                case .unauthorized: return .failure(.sessionEnded)
                case .undocumented(statusCode: 403, _): return .failure(.forbidden)
                case .tooManyRequests(let response): return .failure(.rateLimited(ServerRateLimit.delay(response.headers.Retry_hyphen_After)))
                default: return .failure(.unavailable)
                }
            case .listItems:
                let output = try await client.getSyncListItems(query: .init(cursor: cursor, limit: limit))
                switch output {
                case .ok(let response):
                    guard let body = try? response.body.json else { return .failure(.unavailable) }
                    return .success(SyncPage(rows: body.rows.map(Self.row), cursor: body.cursor, more: body.more, reset: body.reset, resetReason: body.resetReason, epoch: body.epoch))
                case .badRequest: return .failure(.invalidRequest)
                case .unauthorized: return .failure(.sessionEnded)
                case .undocumented(statusCode: 403, _): return .failure(.forbidden)
                case .tooManyRequests(let response): return .failure(.rateLimited(ServerRateLimit.delay(response.headers.Retry_hyphen_After)))
                default: return .failure(.unavailable)
                }
            case .listenLinks:
                let output = try await client.getSyncListenLinks(query: .init(cursor: cursor, limit: limit))
                switch output {
                case .ok(let response):
                    guard let body = try? response.body.json else { return .failure(.unavailable) }
                    return .success(SyncPage(rows: body.rows.map(Self.row), cursor: body.cursor, more: body.more, reset: body.reset, resetReason: body.resetReason, epoch: body.epoch))
                case .badRequest: return .failure(.invalidRequest)
                case .unauthorized: return .failure(.sessionEnded)
                case .undocumented(statusCode: 403, _): return .failure(.forbidden)
                case .tooManyRequests(let response): return .failure(.rateLimited(ServerRateLimit.delay(response.headers.Retry_hyphen_After)))
                default: return .failure(.unavailable)
                }
            }
        } catch {
            return .failure(Self.failure(error))
        }
    }

    func push(_ table: SyncTable, rows: [SyncRow]) async -> Result<[String: SyncPushed], SyncFailure> {
        guard session.current() != nil else { return .failure(.signedOut) }
        guard secretMayBeSent else { return .failure(.unavailable) }
        do {
            switch table {
            case .calendarLinks:
                let body = Components.Schemas.SyncCalendarLinkPush(rows: rows.map { row in
                    row.deleted
                        ? .init(id: row.id, updatedAt: row.updatedAt, deleted: true)
                        : .init(id: row.id, updatedAt: row.updatedAt, name: row.fields["name"]?.text, url: row.fields["url"]?.text, createdAt: row.fields["createdAt"]?.int)
                })
                return try await client.postSyncCalendarLinks(body: .json(body)).syncOutcomes
            case .sites:
                let body = Components.Schemas.SyncSitePush(rows: rows.map { row in
                    row.deleted
                        ? .init(id: row.id, updatedAt: row.updatedAt, deleted: true)
                        : .init(
                            id: row.id,
                            updatedAt: row.updatedAt,
                            url: row.fields["url"]?.text,
                            title: row.fields["title"]?.text,
                            category: row.fields["category"]?.text,
                            mode: row.fields["mode"]?.text.flatMap(Components.Schemas.SyncSiteChange.modePayload.init(rawValue:)),
                            // nil is sent as null by `SyncExplicitNulls`: the server needs the key.
                            feedUrl: row.fields["feedUrl"]?.text,
                            createdAt: row.fields["createdAt"]?.int
                        )
                })
                return try await client.postSyncSites(body: .json(body)).syncOutcomes
            case .savedItems:
                let body = Components.Schemas.SyncSavedItemPush(rows: rows.map { row in
                    row.deleted
                        ? .init(id: row.id, updatedAt: row.updatedAt, deleted: true)
                        : .init(
                            id: row.id,
                            updatedAt: row.updatedAt,
                            link: row.fields["link"]?.text,
                            title: row.fields["title"]?.text,
                            source: row.fields["source"]?.text,
                            published: row.fields["published"]?.int,
                            dateSource: row.fields["dateSource"]?.text.flatMap(Components.Schemas.SyncSavedItemChange.dateSourcePayload.init(rawValue:)),
                            excerpt: row.fields["excerpt"]?.text,
                            category: row.fields["category"]?.text,
                            notes: row.fields["notes"]?.text,
                            savedAt: row.fields["savedAt"]?.int,
                            origin: row.fields["origin"]?.text.flatMap(Components.Schemas.SyncSavedItemChange.originPayload.init(rawValue:)),
                            interest: row.fields["interest"]?.text
                        )
                })
                return try await client.postSyncSavedItems(body: .json(body)).syncOutcomes
            case .listItems:
                let body = Components.Schemas.SyncListItemPush(rows: rows.map { row in
                    row.deleted
                        ? .init(id: row.id, updatedAt: row.updatedAt, deleted: true)
                        : .init(
                            id: row.id,
                            updatedAt: row.updatedAt,
                            kind: row.fields["kind"]?.text.flatMap(Components.Schemas.SyncListItemChange.kindPayload.init(rawValue:)),
                            title: row.fields["title"]?.text,
                            isDone: row.fields["isDone"]?.bool,
                            createdAt: row.fields["createdAt"]?.int
                        )
                })
                return try await client.postSyncListItems(body: .json(body)).syncOutcomes
            case .listenLinks:
                let body = Components.Schemas.SyncListenLinkPush(rows: rows.map { row in
                    row.deleted
                        ? .init(id: row.id, updatedAt: row.updatedAt, deleted: true)
                        : .init(
                            id: row.id,
                            updatedAt: row.updatedAt,
                            kind: row.fields["kind"]?.text.flatMap(Components.Schemas.SyncListenLinkChange.kindPayload.init(rawValue:)),
                            canonical: row.fields["canonical"]?.text,
                            // nil (not a playlist's) is left out: the server
                            // reads a missing opensIn as none.
                            opensIn: row.fields["opensIn"]?.text,
                            name: row.fields["name"]?.text,
                            createdAt: row.fields["createdAt"]?.int
                        )
                })
                return try await client.postSyncListenLinks(body: .json(body)).syncOutcomes
            }
        } catch {
            return .failure(Self.failure(error))
        }
    }

    func pullSettings() async -> Result<SyncSettingsPull, SyncFailure> {
        guard session.current() != nil else { return .failure(.signedOut) }
        guard secretMayBeSent else { return .failure(.unavailable) }
        do {
            switch try await client.getSyncSettings() {
            case .ok(let response):
                guard let body = try? response.body.json else { return .failure(.unavailable) }
                var out: [SyncSettingKey: SyncSetting] = [:]
                if let zip = body.zip { out[.zip] = SyncSetting(value: zip.value.map(SyncValue.text) ?? .null, updatedAt: zip.updatedAt) }
                if let hue = body.hudHue { out[.hudHue] = SyncSetting(value: hue.value.map(SyncValue.number) ?? .null, updatedAt: hue.updatedAt) }
                if let light = body.hudLightness { out[.hudLightness] = SyncSetting(value: light.value.map(SyncValue.number) ?? .null, updatedAt: light.updatedAt) }
                if let mode = body.aiMode { out[.aiMode] = SyncSetting(value: .text(mode.value.rawValue), updatedAt: mode.updatedAt) }
                if let interests = body.aiInterests { out[.aiInterests] = SyncSetting(value: .text(interests.value), updatedAt: interests.updatedAt) }
                let unreadable = Set((body.unreadable ?? []).compactMap(SyncSettingKey.init(rawValue:)))
                for key in unreadable { out[key] = nil }
                return .success(SyncSettingsPull(settings: out, epoch: body.epoch, unreadable: unreadable))
            case .unauthorized: return .failure(.sessionEnded)
            case .undocumented(statusCode: 403, _): return .failure(.forbidden)
            case .tooManyRequests(let response): return .failure(.rateLimited(ServerRateLimit.delay(response.headers.Retry_hyphen_After)))
            default: return .failure(.unavailable)
            }
        } catch {
            return .failure(Self.failure(error))
        }
    }

    func pushSettings(_ settings: [SyncSettingKey: SyncSetting]) async -> Result<[SyncSettingKey: SyncPushed], SyncFailure> {
        guard session.current() != nil else { return .failure(.signedOut) }
        guard secretMayBeSent else { return .failure(.unavailable) }
        // nil values are sent as null by `SyncExplicitNulls`: the server needs the key.
        let body = Components.Schemas.SyncSettingsPush(
            zip: settings[.zip].map { .init(value: $0.value.text, updatedAt: $0.updatedAt) },
            hudHue: settings[.hudHue].map { .init(value: $0.value.number, updatedAt: $0.updatedAt) },
            hudLightness: settings[.hudLightness].map { .init(value: $0.value.number, updatedAt: $0.updatedAt) },
            // Never null (the server refuses it): the engine always gives text.
            aiMode: settings[.aiMode].flatMap { setting in
                setting.value.text.flatMap(Components.Schemas.SyncSettingAiMode.valuePayload.init(rawValue:)).map { .init(value: $0, updatedAt: setting.updatedAt) }
            },
            aiInterests: settings[.aiInterests].flatMap { setting in
                setting.value.text.map { .init(value: $0, updatedAt: setting.updatedAt) }
            }
        )
        do {
            switch try await client.postSyncSettings(body: .json(body)) {
            case .ok(let response):
                guard let answer = try? response.body.json else { return .failure(.unavailable) }
                var out: [SyncSettingKey: SyncPushed] = [:]
                for result in answer.results {
                    guard let key = SyncSettingKey(rawValue: result.key.rawValue) else { continue }
                    out[key] = SyncPushed(outcome: result.outcome.rawValue == "applied" ? .applied : .stale, storedAt: result.updatedAt)
                }
                return .success(out)
            case .badRequest: return .failure(.invalidRequest)
            case .unauthorized: return .failure(.sessionEnded)
            case .undocumented(statusCode: 403, _): return .failure(.forbidden)
            case .tooManyRequests(let response): return .failure(.rateLimited(ServerRateLimit.delay(response.headers.Retry_hyphen_After)))
            default: return .failure(.unavailable)
            }
        } catch {
            return .failure(Self.failure(error))
        }
    }

    // MARK: Mapping

    private static func failure(_ error: any Error) -> SyncFailure {
        // Dropped on purpose: a ClientError describes the request, a calendar link included.
        if (error as? ClientError)?.underlyingError is SessionBearer.SessionMissing { return .signedOut }
        switch ServerRateLimit.status(of: error) {
        case 400: return .invalidRequest
        case 401: return .sessionEnded
        case 403: return .forbidden
        case 429: return .rateLimited(ServerRateLimit.delay(ServerRateLimit.header(of: error).flatMap(ServerRateLimit.parse)))
        default: return .unavailable
        }
    }

    private static func row(_ page: Components.Schemas.SyncCalendarLink) -> SyncRow {
        SyncRow(id: page.id, updatedAt: page.updatedAt, deleted: page.deleted, fields: [
            "name": page.name.map(SyncValue.text) ?? .null,
            "url": page.url.map(SyncValue.text) ?? .null,
            "createdAt": page.createdAt.map(SyncValue.int) ?? .null,
        ])
    }

    private static func row(_ page: Components.Schemas.SyncSite) -> SyncRow {
        SyncRow(id: page.id, updatedAt: page.updatedAt, deleted: page.deleted, fields: [
            "url": page.url.map(SyncValue.text) ?? .null,
            "title": page.title.map(SyncValue.text) ?? .null,
            "category": page.category.map(SyncValue.text) ?? .null,
            "mode": page.mode.map(SyncValue.text) ?? .null,
            "feedUrl": page.feedUrl.map(SyncValue.text) ?? .null,
            "createdAt": page.createdAt.map(SyncValue.int) ?? .null,
        ])
    }

    private static func row(_ page: Components.Schemas.SyncSavedItem) -> SyncRow {
        SyncRow(id: page.id, updatedAt: page.updatedAt, deleted: page.deleted, fields: [
            "link": page.link.map(SyncValue.text) ?? .null,
            "title": page.title.map(SyncValue.text) ?? .null,
            "source": page.source.map(SyncValue.text) ?? .null,
            "published": page.published.map(SyncValue.int) ?? .null,
            "dateSource": page.dateSource.map(SyncValue.text) ?? .null,
            "excerpt": page.excerpt.map(SyncValue.text) ?? .null,
            "category": page.category.map(SyncValue.text) ?? .null,
            "notes": page.notes.map(SyncValue.text) ?? .null,
            "savedAt": page.savedAt.map(SyncValue.int) ?? .null,
            "origin": page.origin.map(SyncValue.text) ?? .null,
            "interest": page.interest.map(SyncValue.text) ?? .null,
        ])
    }

    private static func row(_ page: Components.Schemas.SyncListenLink) -> SyncRow {
        SyncRow(id: page.id, updatedAt: page.updatedAt, deleted: page.deleted, fields: [
            "kind": page.kind.map(SyncValue.text) ?? .null,
            "canonical": page.canonical.map(SyncValue.text) ?? .null,
            "opensIn": page.opensIn.map(SyncValue.text) ?? .null,
            "name": page.name.map(SyncValue.text) ?? .null,
            "createdAt": page.createdAt.map(SyncValue.int) ?? .null,
        ])
    }

    private static func row(_ page: Components.Schemas.SyncListItem) -> SyncRow {
        SyncRow(id: page.id, updatedAt: page.updatedAt, deleted: page.deleted, fields: [
            "kind": page.kind.map(SyncValue.text) ?? .null,
            "title": page.title.map(SyncValue.text) ?? .null,
            "isDone": page.isDone.map(SyncValue.bool) ?? .null,
            "createdAt": page.createdAt.map(SyncValue.int) ?? .null,
        ])
    }
}

/// The five push operations' outputs, read the same way.
private func syncPushOutcomes(_ answer: Components.Schemas.SyncPushAnswer?) -> Result<[String: SyncPushed], SyncFailure> {
    guard let answer else { return .failure(.unavailable) }
    var out: [String: SyncPushed] = [:]
    for result in answer.results {
        let outcome: SyncOutcome = switch result.outcome {
        case .applied: .applied
        case .stale: .stale
        case .limit_reached: .limitReached
        }
        out[result.id.lowercased()] = SyncPushed(outcome: outcome, storedAt: result.updatedAt)
    }
    return .success(out)
}

extension Operations.postSyncCalendarLinks.Output {
    fileprivate var syncOutcomes: Result<[String: SyncPushed], SyncFailure> {
        switch self {
        case .ok(let response): syncPushOutcomes(try? response.body.json)
        case .badRequest: .failure(.invalidRequest)
        case .unauthorized: .failure(.sessionEnded)
        case .undocumented(statusCode: 403, _): .failure(.forbidden)
        case .tooManyRequests(let response): .failure(.rateLimited(ServerRateLimit.delay(response.headers.Retry_hyphen_After)))
        default: .failure(.unavailable)
        }
    }
}

extension Operations.postSyncSites.Output {
    fileprivate var syncOutcomes: Result<[String: SyncPushed], SyncFailure> {
        switch self {
        case .ok(let response): syncPushOutcomes(try? response.body.json)
        case .badRequest: .failure(.invalidRequest)
        case .unauthorized: .failure(.sessionEnded)
        case .undocumented(statusCode: 403, _): .failure(.forbidden)
        case .tooManyRequests(let response): .failure(.rateLimited(ServerRateLimit.delay(response.headers.Retry_hyphen_After)))
        default: .failure(.unavailable)
        }
    }
}

extension Operations.postSyncSavedItems.Output {
    fileprivate var syncOutcomes: Result<[String: SyncPushed], SyncFailure> {
        switch self {
        case .ok(let response): syncPushOutcomes(try? response.body.json)
        case .badRequest: .failure(.invalidRequest)
        case .unauthorized: .failure(.sessionEnded)
        case .undocumented(statusCode: 403, _): .failure(.forbidden)
        case .tooManyRequests(let response): .failure(.rateLimited(ServerRateLimit.delay(response.headers.Retry_hyphen_After)))
        default: .failure(.unavailable)
        }
    }
}

extension Operations.postSyncListItems.Output {
    fileprivate var syncOutcomes: Result<[String: SyncPushed], SyncFailure> {
        switch self {
        case .ok(let response): syncPushOutcomes(try? response.body.json)
        case .badRequest: .failure(.invalidRequest)
        case .unauthorized: .failure(.sessionEnded)
        case .undocumented(statusCode: 403, _): .failure(.forbidden)
        case .tooManyRequests(let response): .failure(.rateLimited(ServerRateLimit.delay(response.headers.Retry_hyphen_After)))
        default: .failure(.unavailable)
        }
    }
}

extension Operations.postSyncListenLinks.Output {
    fileprivate var syncOutcomes: Result<[String: SyncPushed], SyncFailure> {
        switch self {
        case .ok(let response): syncPushOutcomes(try? response.body.json)
        case .badRequest: .failure(.invalidRequest)
        case .unauthorized: .failure(.sessionEnded)
        case .undocumented(statusCode: 403, _): .failure(.forbidden)
        case .tooManyRequests(let response): .failure(.rateLimited(ServerRateLimit.delay(response.headers.Retry_hyphen_After)))
        default: .failure(.unavailable)
        }
    }
}

/// The server needs some keys present even when their value is null: a live
/// site's `feedUrl` (null in links mode) and every pushed setting's `value`
/// (null for a zip removed or a colour back to the default). The generated
/// types leave a nil out of the JSON, which the server refuses (400) for the
/// whole push. This puts those keys back as `null` on the two push
/// operations, and touches nothing else.
struct SyncExplicitNulls: ClientMiddleware {
    /// The largest body read back (the API's own cap is 64 KB).
    static let maxBody = 1 << 20

    func intercept(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String,
        next: @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        guard operationID == "postSyncSites" || operationID == "postSyncSettings", let body else {
            return try await next(request, body, baseURL)
        }
        let data = try await Data(collecting: body, upTo: Self.maxBody)
        let fixed = Self.fill(data, operationID: operationID) ?? data
        var request = request
        request.headerFields[.contentLength] = String(fixed.count)
        return try await next(request, HTTPBody(fixed), baseURL)
    }

    /// The body with the missing nulls, or nil when it is not the JSON expected.
    static func fill(_ data: Data, operationID: String) -> Data? {
        guard var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        switch operationID {
        case "postSyncSites":
            guard let rows = object["rows"] as? [[String: Any]] else { return nil }
            object["rows"] = rows.map { row -> [String: Any] in
                var row = row
                if (row["deleted"] as? Bool) != true, row["feedUrl"] == nil { row["feedUrl"] = NSNull() }
                return row
            }
        case "postSyncSettings":
            for (key, value) in object {
                guard var entry = value as? [String: Any] else { continue }
                if entry["value"] == nil { entry["value"] = NSNull() }
                object[key] = entry
            }
        default:
            return nil
        }
        return try? JSONSerialization.data(withJSONObject: object)
    }
}
