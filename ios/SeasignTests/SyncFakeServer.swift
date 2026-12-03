import Foundation
import HTTPTypes
import OpenAPIRuntime

@testable import Seasign

/// A small in-memory stand-in for the API's sync routes (task 237), at the
/// HTTP level: the real `SeasignAPI` (with its middlewares) talks to it as a
/// `ClientTransport`, so what is tested is the JSON that would really be
/// sent. One account. It follows `api/src/routes/sync.ts` and
/// `api/src/lib/sync-store.ts`:
///
/// - the gate: a bearer equal to `token` (else 401), `entitled` (else 403);
/// - the push checks: strict keys, every field of a live row present (null
///   only where allowed), a deletion with nothing else, each ID once, 1 to
///   100 rows, a 64 KB body, UTF-16 caps, times from 1600000000000 to
///   1e13 - 1, the UUID spelling, a site's or saved article's ID equal to
///   the UUIDv5 of its address, addresses by scheme and with nothing hidden,
///   and text by the hidden-character rule; any failure is a 400 for the
///   whole push, storing nothing;
/// - the merge rule: last writer wins by the phone's time held to the
///   server's clock, a deletion wins a tie, a live row of equal time keeps
///   what is stored; a deletion of an unknown ID is stored;
/// - one revision counter per account, bumped per pushed row, pages by
///   revision, the cursor `<revision>.<floor>.<epoch>` (always three parts,
///   an empty collection's too; "0" alone is the start, never checked, and
///   is answered only on a reset; two-part and bare cursors read as epoch
///   0), `reset` with `resetReason` exactly as `resetReasonFor` decides
///   (task 241);
/// - the sync epoch, one for the whole database: `snapshot()` and
///   `restore(to:)` model a D1 Time Travel restore (everything rolls back,
///   the epoch included) and `runbookStep()` the restore runbook's epoch
///   bump (`max(now, stored + 1)`);
/// - the live-row limits (`limit_reached`), tombstones capped at the limit
///   and at 90 days with the floor raised to the highest dropped revision;
/// - settings merged per key by time; since task 247 also `aiMode` (exactly
///   `my_list` or `ai_search`) and `aiInterests` (0 to 8000 UTF-16 units,
///   the hidden-character rule), neither nullable; with
///   `interestsKeyMissing` a settings pull leaves the interests out and
///   names them in `unreadable`, and a push carrying them is a 503 storing
///   nothing (task 241's contract);
/// - every pull page carries `resetReason` and `epoch`, and the settings pull
///   `epoch` (task 241);
/// - every push result carries the `updatedAt` the server holds after the
///   push (task 241 round 2): the time stored when applied (held to the
///   server's clock), the stored one when stale, none for `limit_reached`;
/// - Listen links (task 249, phone side task 252): limit 20, the ID the
///   UUIDv5 of `canonical`, the kind and canonical form checked by the
///   phone's own `SyncListenShape` (pinned to the API's patterns in
///   `SyncListenTests`), and podcast hosts in `refusedPodcastHosts` refused
///   as the real server's `parseSafeUrl` would.
///
/// WHERE IT MAY DIFFER FROM THE REAL SERVER. The hidden-character rule is
/// the app's own Swift port (`SyncText.isClean`), pinned separately against
/// the API's test vectors; JavaScript's Unicode tables may differ from
/// Swift's for characters added recently. It does no re-check with Apple
/// and has no D1 limits or transaction failures; it answers the whole page
/// byte budget only roughly (by `JSONSerialization` sizes); it keeps no
/// `changedAt` apart from its own clock; calendar links are not encrypted;
/// it holds one account, so it cannot show one account's rows leaking to
/// another; its errors are fixed bodies with the right codes but not the
/// server's exact messages.
final class SyncFakeServer: ClientTransport, CustomReflectable, @unchecked Sendable {
    var customMirror: Mirror { Mirror(self, children: [:]) }

    static let token = "sync-session-not-real-1111"
    static let starter = 1_600_000_000_000
    static let latest = 9_999_999_999_999
    static let tombstoneAge = 90 * 24 * 60 * 60 * 1000

    struct Stored {
        var updatedAt: Int
        var deleted: Bool
        var revision: Int
        var changedAt: Int
        var values: [String: Any]
    }

    struct Recorded {
        var method: HTTPRequest.Method
        var path: String
        var query: String
        var body: Data
        var json: [String: Any]? { try? JSONSerialization.jsonObject(with: body) as? [String: Any] }
    }

    private let lock = NSLock()
    private var rows: [String: [String: Stored]] = [:]
    private var settings: [String: (value: Any, updatedAt: Int)] = [:]
    private var revision = 0
    private var floors: [String: Int] = [:]
    private var recorded: [Recorded] = []
    private var queued: [(path: String?, status: Int, retryAfter: Int?, skip: Int)] = []

    /// The server's clock (Unix ms).
    var now: Int {
        get { lock.withLock { clock } }
        set { lock.withLock { fixedClock = newValue } }
    }
    private var fixedClock = 1_795_900_000_000
    /// Under the lock.
    private var clock: Int { source?() ?? fixedClock }
    /// False: every request is 403 `subscription_required`.
    var entitled: Bool {
        get { lock.withLock { isEntitled } }
        set { lock.withLock { isEntitled = newValue } }
    }
    private var isEntitled = true
    /// True: every calendar-link request is 503 `sync_unavailable` (no key).
    var calendarKeyMissing: Bool {
        get { lock.withLock { noKey } }
        set { lock.withLock { noKey = newValue } }
    }
    private var noKey = false
    /// True: the server cannot read or store the interests (its key for
    /// them missing or changed).
    var interestsKeyMissing: Bool {
        get { lock.withLock { noInterestsKey } }
        set { lock.withLock { noInterestsKey = newValue } }
    }
    private var noInterestsKey = false
    /// The sync epoch every answer carries (decimal; "0" before any runbook
    /// step).
    var epoch: String {
        get { lock.withLock { String(epochValue) } }
        set { lock.withLock { epochValue = Int(newValue) ?? 0 } }
    }
    private var epochValue = 0
    /// Nil: the network is down for every request (no answer at all).
    var reachable: Bool {
        get { lock.withLock { isReachable } }
        set { lock.withLock { isReachable = newValue } }
    }
    private var isReachable = true

    // MARK: Test controls

    /// The next request (to `path`, or any) gets `status`; with `skipping`,
    /// that many such requests are answered as usual first.
    func failNext(_ status: Int, path: String? = nil, retryAfter: Int? = nil, skipping: Int = 0) {
        lock.withLock { queued.append((path, status, retryAfter, skipping)) }
    }

    /// A push holding any of these IDs is a 400 (a row the real server
    /// would refuse for a reason the phone does not check).
    var refusedIDs: Set<String> {
        get { lock.withLock { refused } }
        set { lock.withLock { refused = newValue } }
    }
    private var refused: Set<String> = []

    /// Called as each request arrives (its method and path, no query),
    /// before it is answered and outside the lock: a test edits or deletes
    /// rows on the phone here to act DURING a push or a pull.
    var onRequest: (@Sendable (HTTPRequest.Method, String) async -> Void)? {
        get { lock.withLock { hook } }
        set { lock.withLock { hook = newValue } }
    }
    private var hook: (@Sendable (HTTPRequest.Method, String) async -> Void)?

    /// When set, the server's clock is read from here (Unix ms) instead of
    /// `now`: a test ties it to the phones' clock to make the server's clamp
    /// (`min(updatedAt, now)`) real.
    var clockSource: (@Sendable () -> Int)? {
        get { lock.withLock { source } }
        set { lock.withLock { source = newValue } }
    }
    private var source: (@Sendable () -> Int)?

    /// The next push to `path` is stored but answered with no answer at
    /// all (the answer lost on the way back).
    func loseAnswerNext(path: String) {
        lock.withLock { losing.insert(path) }
    }
    private var losing: Set<String> = []

    /// True: push answers name no `updatedAt` (a server from before task
    /// 241 round 2).
    var omitStoredTimes: Bool {
        get { lock.withLock { noStoredTimes } }
        set { lock.withLock { noStoredTimes = newValue } }
    }
    private var noStoredTimes = false

    /// When set, a pull page holds at most this many rows, whatever the
    /// phone asks for.
    var pageRows: Int? {
        get { lock.withLock { pageCap } }
        set { lock.withLock { pageCap = newValue } }
    }
    private var pageCap: Int?

    /// True: every page says `more: true`, whatever is left (a broken server).
    var alwaysMore: Bool {
        get { lock.withLock { endless } }
        set { lock.withLock { endless = newValue } }
    }
    private var endless = false

    /// Everything the database holds for the account, and the epoch: what a
    /// D1 Time Travel restore rolls back to.
    struct Snapshot {
        fileprivate var rows: [String: [String: Stored]]
        fileprivate var settings: [String: (value: Any, updatedAt: Int)]
        fileprivate var revision: Int
        fileprivate var floors: [String: Int]
        fileprivate var epoch: Int
    }

    func snapshot() -> Snapshot {
        lock.withLock { Snapshot(rows: rows, settings: settings, revision: revision, floors: floors, epoch: epochValue) }
    }

    /// A restore to `point`: rows, settings, the counter, the floors AND the
    /// epoch roll back (the epoch lives in the database too).
    func restore(to point: Snapshot) {
        lock.withLock {
            rows = point.rows
            settings = point.settings
            revision = point.revision
            floors = point.floors
            epochValue = point.epoch
        }
    }

    /// The runbook's step after a restore (`scripts/sync-epoch-bump.sql`):
    /// the epoch becomes `max(now, stored + 1)`, unlike any given out before.
    func runbookStep() {
        lock.withLock { epochValue = max(clock, epochValue + 1) }
    }

    /// Every tombstone dropped now, as 90 days passing would, the floors
    /// raised to the highest revision dropped.
    func dropTombstones() {
        lock.withLock {
            for (path, table) in rows {
                let doomed = table.filter { $0.value.deleted }
                guard let highest = doomed.map(\.value.revision).max() else { continue }
                floors[path] = max(floors[path] ?? 0, highest)
                rows[path] = table.filter { !$0.value.deleted }
            }
        }
    }

    /// The table's floor (for tests).
    func floor(_ table: SyncTable) -> Int { lock.withLock { floors[Self.path(table)] ?? 0 } }

    /// Another account: nothing stored.
    func wipeAccount() {
        lock.withLock {
            rows = [:]
            settings = [:]
            revision = 0
            floors = [:]
        }
    }

    var requests: [Recorded] { lock.withLock { recorded } }
    func clearRequests() { lock.withLock { recorded = [] } }
    func pushes(_ path: String) -> [Recorded] { requests.filter { $0.method == .post && $0.path == path } }

    /// The stored rows of a collection (live and tombstones).
    func stored(_ table: SyncTable) -> [String: Stored] { lock.withLock { rows[Self.path(table)] ?? [:] } }
    func live(_ table: SyncTable) -> [String: Stored] { stored(table).filter { !$0.value.deleted } }
    func setting(_ key: String) -> (value: Any, updatedAt: Int)? { lock.withLock { settings[key] } }

    /// Writes a row as another phone's push would (through the merge rule).
    @discardableResult
    func write(_ table: SyncTable, _ row: [String: Any]) -> String {
        lock.withLock { merge(Self.path(table), [row]).first?.outcome ?? "" }
    }

    static func path(_ table: SyncTable) -> String {
        switch table {
        case .calendarLinks: "/v1/sync/calendar-links"
        case .sites: "/v1/sync/sites"
        case .savedItems: "/v1/sync/saved-items"
        case .listItems: "/v1/sync/list-items"
        case .listenLinks: "/v1/sync/listen-links"
        }
    }

    // MARK: Fields

    private enum Kind {
        case text(min: Int, max: Int)
        case webAddress
        case calendarAddress
        case time
        case int(min: Int, max: Int)
        case word([String])
        case bool
        /// `LISTEN_CANONICAL` and the address rule (task 249).
        case listenCanonical
    }

    private struct Field {
        var name: String
        var kind: Kind
        var nullable = false
        var required = true
    }

    private static let specs: [String: (fields: [Field], cap: Int, idFrom: String?)] = [
        "/v1/sync/calendar-links": ([
            Field(name: "name", kind: .text(min: 1, max: 200)),
            Field(name: "url", kind: .calendarAddress),
            Field(name: "createdAt", kind: .time),
        ], 10, nil),
        "/v1/sync/sites": ([
            Field(name: "url", kind: .webAddress),
            Field(name: "title", kind: .text(min: 0, max: 240)),
            Field(name: "category", kind: .text(min: 0, max: 100)),
            Field(name: "mode", kind: .word(["feed", "links"])),
            Field(name: "feedUrl", kind: .webAddress, nullable: true),
            Field(name: "createdAt", kind: .time),
        ], 50, "url"),
        "/v1/sync/saved-items": ([
            Field(name: "link", kind: .webAddress),
            Field(name: "title", kind: .text(min: 0, max: 600)),
            Field(name: "source", kind: .text(min: 0, max: 240)),
            Field(name: "published", kind: .int(min: 0, max: latest)),
            Field(name: "dateSource", kind: .word(["published", "first_seen"])),
            Field(name: "excerpt", kind: .text(min: 0, max: 4000), nullable: true, required: false),
            Field(name: "category", kind: .text(min: 0, max: 200)),
            Field(name: "notes", kind: .text(min: 0, max: 4000)),
            Field(name: "savedAt", kind: .time),
            Field(name: "origin", kind: .word(["site", "ai"])),
            Field(name: "interest", kind: .text(min: 0, max: 200), nullable: true, required: false),
        ], 1000, "link"),
        "/v1/sync/list-items": ([
            Field(name: "kind", kind: .word(["do", "get"])),
            Field(name: "title", kind: .text(min: 1, max: 1000)),
            Field(name: "isDone", kind: .bool),
            Field(name: "createdAt", kind: .time),
        ], 500, nil),
        // Task 249: the kind and canonical form must fit (`listenLinkFits`,
        // checked in `valid`), opensIn may be left out.
        "/v1/sync/listen-links": ([
            Field(name: "kind", kind: .word(["youtube_channel", "youtube_playlist", "podcast"])),
            Field(name: "canonical", kind: .listenCanonical),
            Field(name: "opensIn", kind: .word(["youtube", "youtube_music"]), nullable: true, required: false),
            Field(name: "name", kind: .text(min: 0, max: 240)),
            Field(name: "createdAt", kind: .time),
        ], 20, "canonical"),
    ]

    /// Podcast feed hosts the real server refuses beyond the shape
    /// (`parseSafeUrl`: private and local hosts, ports, YouTube's), for
    /// tests: a canonical form on one of these is a 400.
    var refusedPodcastHosts: Set<String> {
        get { lock.withLock { refusedHosts } }
        set { lock.withLock { refusedHosts = newValue } }
    }
    private var refusedHosts: Set<String> = ["localhost", "10.0.0.1", "www.youtube.com"]

    // MARK: ClientTransport

    func send(_ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String) async throws -> (HTTPResponse, HTTPBody?) {
        var data = Data()
        if let body { data = try await Data(collecting: body, upTo: 1 << 22) }
        let full = request.path ?? ""
        let parts = full.split(separator: "?", maxSplits: 1).map(String.init)
        let path = parts.first ?? ""
        if let hook = onRequest { await hook(request.method, path) }
        let query = parts.count > 1 ? parts[1] : ""
        let answer: (Int, Any, Int?) = lock.withLock {
            recorded.append(Recorded(method: request.method, path: path, query: query, body: data))
            return handle(request, path: path, query: query, body: data)
        }
        if answer.0 == -1 { throw URLError(.notConnectedToInternet) }
        var fields = HTTPFields()
        fields[.contentType] = "application/json"
        if let retry = answer.2 { fields[HTTPField.Name("Retry-After")!] = String(retry) }
        let json = try JSONSerialization.data(withJSONObject: answer.1)
        return (HTTPResponse(status: .init(code: answer.0), headerFields: fields), HTTPBody(json))
    }

    private func error(_ code: String) -> [String: Any] { ["error": code, "message": "fixed"] }

    /// Under the lock.
    private func handle(_ request: HTTPRequest, path: String, query: String, body: Data) -> (Int, Any, Int?) {
        guard isReachable else { return (-1, [:], nil) }
        if let index = queued.firstIndex(where: { $0.path == nil || $0.path == path }), queued[index].skip > 0 {
            queued[index].skip -= 1
        } else if let index = queued.firstIndex(where: { $0.path == nil || $0.path == path }) {
            let failure = queued.remove(at: index)
            let code: String = switch failure.status {
            case 400: "invalid_request"
            case 401: "unauthorized"
            case 403: "subscription_required"
            case 429: "rate_limited"
            case 500: "internal_error"
            default: "sync_unavailable"
            }
            return (failure.status, error(code), failure.status == 429 ? (failure.retryAfter ?? 60) : nil)
        }
        guard request.headerFields[.authorization] == "Bearer " + Self.token else { return (401, error("unauthorized"), nil) }
        guard isEntitled else { return (403, error("subscription_required"), nil) }
        if path == "/v1/sync/settings" {
            return request.method == .get ? (200, pullSettings(), nil) : pushSettings(body)
        }
        guard Self.specs[path] != nil else { return (404, error("invalid_request"), nil) }
        if path == "/v1/sync/calendar-links", noKey { return (503, error("sync_unavailable"), nil) }
        if request.method == .get { return pull(path, query: query) }
        let answer = push(path, body: body)
        if losing.remove(path) != nil { return (-1, [:], nil) }
        return answer
    }

    // MARK: Push

    private func push(_ path: String, body: Data) -> (Int, Any, Int?) {
        guard body.count <= 64 * 1024,
              let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              Set(object.keys) == ["rows"],
              let list = object["rows"] as? [[String: Any]],
              (1...100).contains(list.count),
              list.count == (object["rows"] as? [Any])?.count,
              Set(list.compactMap { ($0["id"] as? String)?.lowercased() }).count == list.count,
              list.allSatisfy({ valid($0, path: path) }),
              !list.contains(where: { refused.contains((($0["id"] as? String) ?? "").lowercased()) })
        else { return (400, error("invalid_request"), nil) }
        let outcomes = merge(path, list)
        let results = zip(list, outcomes).map { row, result -> [String: Any] in
            var json: [String: Any] = ["id": (row["id"] as! String).lowercased(), "outcome": result.outcome]
            if let time = result.updatedAt, !noStoredTimes { json["updatedAt"] = time }
            return json
        }
        return (200, ["results": results], nil)
    }

    private func valid(_ row: [String: Any], path: String) -> Bool {
        guard let spec = Self.specs[path] else { return false }
        let allowed = Set(["id", "updatedAt", "deleted"] + spec.fields.map(\.name))
        guard Set(row.keys).isSubset(of: allowed),
              let id = row["id"] as? String, Self.isUUID(id),
              let updatedAt = Self.int(row["updatedAt"]), (Self.starter...Self.latest).contains(updatedAt)
        else { return false }
        if let deleted = row["deleted"], !(deleted is Bool) || Self.isNumberNotBool(deleted) { return false }
        if (row["deleted"] as? Bool) == true {
            return spec.fields.allSatisfy { row[$0.name] == nil }
        }
        for field in spec.fields {
            guard let value = row[field.name] else {
                if field.required { return false }
                continue
            }
            if value is NSNull {
                if !field.nullable { return false }
                continue
            }
            guard Self.check(value, field.kind) else { return false }
        }
        if path == "/v1/sync/listen-links" {
            // `listenLinkFits`: the canonical form is the shape its kind
            // reads, and only a playlist says where it opens.
            guard let kind = row["kind"] as? String, let canonical = row["canonical"] as? String else { return false }
            let opensIn = row["opensIn"] as? String
            guard SyncListenShape.fits(kind: kind, canonical: canonical, opensIn: opensIn) else { return false }
            if kind == "podcast", let host = URL(string: canonical)?.host()?.lowercased(), refusedHosts.contains(host) { return false }
        }
        if let from = spec.idFrom, let address = row[from] as? String {
            return id.lowercased() == SyncIDs.wire(SyncIDs.v5(address))
        }
        return true
    }

    private static func check(_ value: Any, _ kind: Kind) -> Bool {
        switch kind {
        case .text(let min, let max):
            guard let text = value as? String else { return false }
            let units = text.utf16.count
            return units >= min && units <= max && SyncText.isClean(text)
        case .webAddress:
            guard let text = value as? String else { return false }
            return SyncAddress.isWebAddress(text)
        case .calendarAddress:
            guard let text = value as? String else { return false }
            return SyncAddress.isCalendarAddress(text)
        case .time:
            guard let number = int(value) else { return false }
            return (starter...latest).contains(number)
        case .int(let min, let max):
            guard let number = int(value) else { return false }
            return (min...max).contains(number)
        case .word(let words):
            guard let text = value as? String else { return false }
            return words.contains(text)
        case .bool:
            return value is Bool && !isNumberNotBool(value)
        case .listenCanonical:
            guard let text = value as? String else { return false }
            return SyncListenShape.fits(kind: "youtube_channel", canonical: text, opensIn: nil)
                || SyncListenShape.fits(kind: "youtube_playlist", canonical: text, opensIn: nil)
                || SyncListenShape.fits(kind: "podcast", canonical: text, opensIn: nil)
        }
    }

    private static func isNumberNotBool(_ value: Any) -> Bool {
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) != CFBooleanGetTypeID()
    }

    private static func int(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, !(CFGetTypeID(number) == CFBooleanGetTypeID()) else { return nil }
        let double = number.doubleValue
        guard double.rounded() == double else { return nil }
        return number.intValue
    }

    private static func isUUID(_ text: String) -> Bool {
        text.range(of: "^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$", options: .regularExpression) != nil
    }

    /// The merge rule, row by row, then the tombstone purge. Under the lock.
    private func merge(_ path: String, _ list: [[String: Any]]) -> [(outcome: String, updatedAt: Int?)] {
        guard let spec = Self.specs[path] else { return [] }
        var table = rows[path] ?? [:]
        var outcomes: [(outcome: String, updatedAt: Int?)] = []
        for row in list {
            let id = (row["id"] as! String).lowercased()
            let deleted = (row["deleted"] as? Bool) == true
            let held = min(Self.int(row["updatedAt"]) ?? 0, clock)
            revision += 1
            let existing = table[id]
            let liveCount = table.values.filter { !$0.deleted }.count
            let admitted = deleted || (existing.map { !$0.deleted } ?? false) || liveCount < spec.cap
            var applied = false
            if admitted {
                if let existing {
                    if held > existing.updatedAt || (held == existing.updatedAt && deleted && !existing.deleted) { applied = true }
                } else {
                    applied = true
                }
            }
            if applied {
                var values: [String: Any] = [:]
                if !deleted { for field in spec.fields { values[field.name] = row[field.name] ?? NSNull() } }
                table[id] = Stored(updatedAt: held, deleted: deleted, revision: revision, changedAt: clock, values: values)
                outcomes.append(("applied", held))
            } else {
                let current = table[id]
                let newer = current.map { $0.updatedAt > held || ($0.updatedAt == held && !(deleted && !$0.deleted)) } ?? false
                outcomes.append(deleted || newer ? ("stale", current?.updatedAt) : ("limit_reached", nil))
            }
        }
        // Tombstones past the limit (newest kept) or older than 90 days.
        let tombs = table.filter { $0.value.deleted }.sorted { $0.value.revision > $1.value.revision }
        let kept = Set(tombs.prefix(spec.cap).map(\.key))
        let cutoff = clock - Self.tombstoneAge
        let doomed = tombs.filter { $0.value.changedAt < cutoff || !kept.contains($0.key) }
        if let highest = doomed.map(\.value.revision).max() { floors[path] = max(floors[path] ?? 0, highest) }
        for (id, _) in doomed { table[id] = nil }
        rows[path] = table
        return outcomes
    }

    // MARK: Pull

    private func pull(_ path: String, query: String) -> (Int, Any, Int?) {
        var params: [String: String] = [:]
        for pair in query.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1).map { String($0).removingPercentEncoding ?? String($0) }
            if kv.count == 2 { params[kv[0]] = kv[1] }
        }
        let text = params["cursor"] ?? "0"
        // `parseCursor` (sync-store.ts): at most three parts of 1 to 16
        // digits, no leading zero, at most 50 characters.
        guard text.count <= 50,
              let match = text.wholeMatch(of: /(0|[1-9]\d{0,15})(?:\.(0|[1-9]\d{0,15})(?:\.(0|[1-9]\d{0,15}))?)?/),
              let cursorRevision = Int(match.1)
        else { return (400, error("invalid_request"), nil) }
        let cursorFloor = match.2.flatMap { Int($0) } ?? 0
        let cursorEpoch = match.3.flatMap { Int($0) } ?? 0
        let asked = Int(params["limit"] ?? "100") ?? 100
        guard (1...200).contains(asked) else { return (400, error("invalid_request"), nil) }
        let limit = min(asked, pageCap ?? asked)
        let floor = floors[path] ?? 0
        // `resetReasonFor`: "0" alone is the start, never checked.
        if text != "0" {
            var reason: String?
            if cursorEpoch != epochValue || cursorRevision > revision || cursorFloor > floor {
                reason = "restored"
            } else if cursorFloor < floor && cursorRevision < floor {
                reason = "tombstones_dropped"
            }
            if let reason {
                return (200, ["rows": [], "cursor": "0", "more": false, "reset": true, "resetReason": reason, "epoch": String(epochValue)], nil)
            }
        }
        let page = (rows[path] ?? [:]).filter { $0.value.revision > cursorRevision }.sorted { $0.value.revision < $1.value.revision }.prefix(limit)
        var out: [[String: Any]] = []
        var bytes = 2
        var lastRevision = cursorRevision
        var cut = false
        for (id, row) in page {
            var json: [String: Any] = ["id": id, "updatedAt": row.updatedAt, "deleted": row.deleted]
            for field in Self.specs[path]!.fields { json[field.name] = row.deleted ? NSNull() : (row.values[field.name] ?? NSNull()) }
            let size = ((try? JSONSerialization.data(withJSONObject: json))?.count ?? 0) + (out.isEmpty ? 0 : 1)
            if !out.isEmpty, bytes + size > 512 * 1024 {
                cut = true
                break
            }
            bytes += size
            out.append(json)
            lastRevision = row.revision
        }
        let cursor = "\(lastRevision).\(floor).\(epochValue)"
        return (200, ["rows": out, "cursor": cursor, "more": endless || cut || page.count == limit, "reset": false, "resetReason": NSNull(), "epoch": String(epochValue)], nil)
    }

    // MARK: Settings

    private func pullSettings() -> [String: Any] {
        var out: [String: Any] = ["epoch": String(epochValue)]
        for (key, entry) in settings {
            if key == "aiInterests", noInterestsKey {
                out["unreadable"] = ["aiInterests"]
                continue
            }
            out[key] = ["value": entry.value, "updatedAt": entry.updatedAt]
        }
        return out
    }

    private func pushSettings(_ body: Data) -> (Int, Any, Int?) {
        let keys: Set<String> = ["zip", "hudHue", "hudLightness", "aiMode", "aiInterests"]
        guard let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              !object.isEmpty, Set(object.keys).isSubset(of: keys)
        else { return (400, error("invalid_request"), nil) }
        var writes: [(String, Any, Int)] = []
        for (key, raw) in object {
            guard let entry = raw as? [String: Any], Set(entry.keys) == ["value", "updatedAt"],
                  let updatedAt = Self.int(entry["updatedAt"]), (Self.starter...Self.latest).contains(updatedAt),
                  let value = entry["value"]
            else { return (400, error("invalid_request"), nil) }
            if key == "aiMode" || key == "aiInterests" {
                // Not nullable.
                guard let text = value as? String else { return (400, error("invalid_request"), nil) }
                if key == "aiMode", text != "my_list", text != "ai_search" { return (400, error("invalid_request"), nil) }
                if key == "aiInterests", text.utf16.count > 8000 || !SyncText.isClean(text) { return (400, error("invalid_request"), nil) }
            } else if !(value is NSNull) {
                switch key {
                case "zip":
                    guard let zip = value as? String, zip.wholeMatch(of: /\d{5}/) != nil else { return (400, error("invalid_request"), nil) }
                case "hudHue":
                    guard let number = value as? NSNumber, Self.isNumberNotBool(number), (0...360).contains(number.doubleValue) else { return (400, error("invalid_request"), nil) }
                default:
                    guard let number = value as? NSNumber, Self.isNumberNotBool(number), (0...1).contains(number.doubleValue) else { return (400, error("invalid_request"), nil) }
                }
            }
            writes.append((key, value, min(updatedAt, clock)))
        }
        // The interests cannot be encrypted: nothing of the push is stored.
        if noInterestsKey, object["aiInterests"] != nil { return (503, error("sync_unavailable"), nil) }
        var results: [[String: Any]] = []
        for (key, value, time) in writes {
            var result: [String: Any]
            if let stored = settings[key], stored.updatedAt >= time {
                result = ["key": key, "outcome": "stale", "updatedAt": stored.updatedAt]
            } else {
                settings[key] = (value, time)
                result = ["key": key, "outcome": "applied", "updatedAt": time]
            }
            if noStoredTimes { result["updatedAt"] = nil }
            results.append(result)
        }
        return (200, ["results": results], nil)
    }

    /// Stores a setting as another phone's push would.
    func writeSetting(_ key: String, _ value: Any, updatedAt: Int) {
        lock.withLock {
            if let stored = settings[key], stored.updatedAt >= updatedAt { return }
            settings[key] = (value, min(updatedAt, clock))
        }
    }
}
