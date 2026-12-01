import Foundation
import HTTPTypes
import OpenAPIRuntime
import SwiftData
import Testing

@testable import Seasign

/// A transport that holds every request until `open()`, then answers each
/// with `json` (task 252 item 6).
final class HeldTransport: ClientTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false
    private var count = 0
    private let json: String

    init(json: String) {
        self.json = json
    }

    var asked: Int { lock.withLock { count } }

    func open() {
        let resumed = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            isOpen = true
            defer { waiting = [] }
            return waiting
        }
        for continuation in resumed { continuation.resume() }
    }

    func send(_ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String) async throws -> (HTTPResponse, HTTPBody?) {
        lock.withLock { count += 1 }
        await withCheckedContinuation { continuation in
            let go = lock.withLock { () -> Bool in
                if isOpen { return true }
                waiting.append(continuation)
                return false
            }
            if go { continuation.resume() }
        }
        var fields = HTTPFields()
        fields[.contentType] = "application/json"
        return (HTTPResponse(status: .ok, headerFields: fields), HTTPBody(json))
    }
}

/// Task 252 item 6: a refresh started by sync's `onApplied` (a detached
/// `Task` in `SeasignApp.wireSync`) can outlive the store it reads, in
/// tests: each test's in-memory container goes when the test ends, and
/// SwiftData then destroys the models the refresh still holds ("model
/// instance was destroyed by calling ModelContext.reset", seen as an
/// intermittent crash at `Site.id` in `FeedModel.apply`). Reproduced here
/// before the fix (the same trap at `Site`). A model that refreshes over
/// the network keeps its store's container alive (`FeedModel`,
/// `ListenModel`, `EventsModel`, `TodayModel`), so an answer that arrives
/// after the test let go of it lands in a store that still exists.
@Suite(.serialized) @MainActor struct RefreshLifetimeTests {
    private func waitForRequest(_ transport: HeldTransport) async {
        for _ in 0..<500 where transport.asked == 0 {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func aFeedRefreshOutlivingItsTestsContainerLandsSafely() async throws {
        let transport = HeldTransport(json: feedJSONThreeSites)
        var container: ModelContainer? = try SeasignSchema.inMemoryContainer()
        let context = try #require(container?.mainContext)
        StarterContent.seed(context, now: Date())
        let feed = FeedModel(api: SeasignAPI(serverURL: URL(string: "https://example.test")!, transport: transport), context: context)
        #expect(feed.sites.count == 3)
        let refresh = Task { await feed.refresh(force: true) }
        await waitForRequest(transport)
        #expect(transport.asked == 1)
        // The test lets go of its container while the request is out.
        container = nil
        transport.open()
        await refresh.value
        #expect(feed.sites.count == 3)
        #expect(!feed.state.statuses.isEmpty)
    }

    @Test func aListenRefreshOutlivingItsTestsContainerLandsSafely() async throws {
        let json = """
        { "rows": [ { "index": 0, "ok": true, "name": "StarTalk", "title": "Cosmic Queries" } ] }
        """
        let transport = HeldTransport(json: json)
        var container: ModelContainer? = try SeasignSchema.inMemoryContainer()
        let context = try #require(container?.mainContext)
        StarterContent.seed(context, now: Date())
        let listen = ListenModel(api: SeasignAPI(serverURL: URL(string: "https://example.test")!, transport: transport), context: context)
        #expect(listen.links.count == 3)
        let refresh = Task { await listen.refresh(force: true) }
        await waitForRequest(transport)
        container = nil
        transport.open()
        await refresh.value
        #expect(listen.links.count == 3)
        #expect(listen.state.refreshedAt != nil)
    }
}
