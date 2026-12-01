import Foundation
import HTTPTypes
import OpenAPIRuntime
import SwiftData
import Testing

@testable import Seasign

// Task 250: Listen on the phone. The store, the IDs, the row text, what a
// tap does, the model over a stubbed API (no network), the starter rows and
// the store migration. The player is in `ListenPlayerTests`.

/// Answers `POST /v1/listen/resolve` and `POST /v1/listen/feed` from tables,
/// the way the API would, and records every request.
final class ListenStub: ClientTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var resolveTable: [String: String] = [:]
    /// By canonical form: a row's fields, or an error code.
    private var rowTable: [String: Result<[String: Any], StubError>] = [:]
    private var resolves: [String] = []
    private var feeds: [[[String: String?]]] = []
    private var isOffline = false
    private var fixed: (HTTPResponse.Status, String, String?)?

    struct StubError: Error { var code: String }

    var resolveRequests: [String] { lock.withLock { resolves } }
    /// Each feed request's links as (kind, canonical, opensIn).
    var feedRequests: [[[String: String?]]] { lock.withLock { feeds } }

    func resolve(_ url: String, _ json: String) { lock.withLock { resolveTable[url] = json } }
    func row(_ canonical: String, _ fields: [String: Any]) { lock.withLock { rowTable[canonical] = .success(fields) } }
    func failing(_ canonical: String, _ code: String) { lock.withLock { rowTable[canonical] = .failure(StubError(code: code)) } }
    func setOffline(_ offline: Bool) { lock.withLock { isOffline = offline } }
    /// Every request answered with this status, body and Retry-After.
    func setFixed(_ status: HTTPResponse.Status?, _ json: String = "{}", retryAfter: String? = nil) {
        lock.withLock { fixed = status.map { ($0, json, retryAfter) } }
    }

    func send(_ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String) async throws -> (HTTPResponse, HTTPBody?) {
        var data = Data()
        if let body { data = try await Data(collecting: body, upTo: 1 << 20) }
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let (offline, fixed, resolveTable, rowTable) = lock.withLock {
            if operationID == "postListenResolve" {
                resolves.append(object["url"] as? String ?? "")
            } else {
                let links = object["links"] as? [[String: Any]] ?? []
                feeds.append(links.map { link in
                    ["kind": link["kind"] as? String, "canonical": link["canonical"] as? String, "opensIn": link["opensIn"] as? String]
                })
            }
            return (isOffline, self.fixed, self.resolveTable, self.rowTable)
        }
        if offline { throw URLError(.notConnectedToInternet) }
        var response = HTTPResponse(status: fixed?.0 ?? .ok)
        response.headerFields[.contentType] = "application/json"
        if let fixed {
            if let retry = fixed.2 { response.headerFields[HTTPField.Name("Retry-After")!] = retry }
            return (response, HTTPBody(fixed.1))
        }
        if operationID == "postListenResolve" {
            let url = object["url"] as? String ?? ""
            return (response, HTTPBody(resolveTable[url] ?? #"{"ok":false,"error":"not_found"}"#))
        }
        var rows: [[String: Any]] = []
        for (index, link) in (object["links"] as? [[String: Any]] ?? []).enumerated() {
            switch rowTable[link["canonical"] as? String ?? ""] {
            case .success(let fields)?:
                rows.append(fields.merging(["index": index, "ok": true]) { $1 })
            case .failure(let error)?:
                rows.append(["index": index, "ok": false, "error": error.code])
            case nil:
                rows.append(["index": index, "ok": false, "error": "fetch_failed"])
            }
        }
        return (response, HTTPBody(try JSONSerialization.data(withJSONObject: ["rows": rows])))
    }
}

/// A clock tests move by hand.
final class ListenClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date
    init(_ start: Date) { value = start }
    var now: Date { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value = value.addingTimeInterval(seconds) } }
}

let listenResolvePlaylist = """
{"ok":true,"kind":"youtube_playlist","canonical":"PLSGWp60h5B1Y","opensIn":"youtube_music","name":"lindsay.making","title":"hum@n_3l3m3nts","url":"https://music.youtube.com/playlist?list=PLSGWp60h5B1Y"}
"""
let listenResolveChannel = """
{"ok":true,"kind":"youtube_channel","canonical":"UCGq-a57w-aPwyi3pW7XLiHw","name":"The Diary Of A CEO","title":"The Sleep Expert","url":"https://www.youtube.com/watch?v=dQw4w9WgXcQ","published":"2026-11-29T18:00:00Z","videos":"regular"}
"""
let listenResolvePodcast = """
{"ok":true,"kind":"podcast","canonical":"https://feeds.example.com/show.rss","name":"Example Show","title":"Episode 42","url":"https://example.com/42","published":"2026-11-28T10:00:00Z","audioUrl":"https://media.example.com/42.mp3","audioLeftOut":false,"durationSeconds":3725}
"""

@Suite @MainActor struct ListenRulesTests {
    /// The IDs are the API's: UUIDv5 of the bare canonical form in the sync
    /// namespace (task 249's vectors), through the phone's one helper.
    @Test func idsAreTheAPIsUUIDv5Vectors() {
        #expect(ListenLink.id(canonical: "UCGq-a57w-aPwyi3pW7XLiHw").uuidString.lowercased() == "886e0b76-2ebb-58b7-a620-fd96999fa6ce")
        #expect(ListenLink.id(canonical: "PLSGWp60h5B1Y").uuidString.lowercased() == "a701ced6-ac55-5488-a4a4-88fa538f6002")
        #expect(ListenLink.id(canonical: "https://feeds.simplecast.com/4T39_jAj").uuidString.lowercased() == "6d7e8960-539d-5068-89c2-c7e11bf52756")
        let link = ListenLink(kind: .youtubeChannel, canonical: "UCGq-a57w-aPwyi3pW7XLiHw", opensIn: .youtubeMusic, name: "x", createdAt: .now)
        #expect(link.id == ListenLink.id(canonical: "UCGq-a57w-aPwyi3pW7XLiHw"))
        // opensIn is a playlist's only.
        #expect(link.opensInRaw == nil)
        #expect(link.updatedAt == link.createdAt)
    }

    @Test func rowTextIsNameHyphenTitle() {
        #expect(ListenRowText.text(name: "lindsay.making", title: "hum@n_3l3m3nts") == "lindsay.making - hum@n_3l3m3nts")
        #expect(ListenRowText.text(name: "The Diary Of A CEO", title: nil) == "The Diary Of A CEO")
        #expect(ListenRowText.text(name: "Show", title: "") == "Show")
        #expect(ListenRowText.accessibility(name: "lindsay.making", title: "hum@n_3l3m3nts") == "lindsay.making, hum@n_3l3m3nts")
        #expect(ListenRowText.accessibility(name: "Show", title: nil) == "Show")
        // The separator is a plain hyphen-minus between spaces, as the user
        // wrote it (the mono face draws it wide, like a dash).
        let separator = ListenRowText.text(name: "a", title: "b").unicodeScalars.map(\.value)
        #expect(separator == [0x61, 0x20, 0x2D, 0x20, 0x62])
    }

    private func entry(_ kind: ListenKind, _ canonical: String, opensIn: ListenOpensIn? = nil) -> ListenEntry {
        ListenEntry(id: ListenLink.id(canonical: canonical), kind: kind, canonical: canonical, opensIn: opensIn, name: "Name", createdAt: .now)
    }

    @Test func aPodcastRowPlaysItsAudioElseOpensItsPage() throws {
        let show = entry(.podcast, "https://feeds.example.com/show.rss")
        let row = ListenRow(name: "Show", title: "Ep 1", url: "https://example.com/1", audioUrl: "https://media.example.com/1.mp3", durationSeconds: 60)
        guard case .play(let episode) = ListenTapRule.tap(show, row: row) else {
            Issue.record("expected play")
            return
        }
        #expect(episode.audioURL.absoluteString == "https://media.example.com/1.mp3")
        #expect(episode.title == "Ep 1")
        #expect(episode.show == "Name")
        #expect(episode.linkID == show.id)
        #expect(episode.durationSeconds == 60)

        let leftOut = ListenRow(name: "Show", title: "Ep 1", url: "https://example.com/1", audioUrl: nil, audioLeftOut: true)
        #expect(ListenTapRule.tap(show, row: leftOut) == .open(try #require(URL(string: "https://example.com/1")), .page))
        #expect(ListenTapRule.tap(show, row: nil) == .nothing)
        #expect(ListenTapRule.tap(show, row: ListenRow(name: "Show", title: nil, url: nil)) == .nothing)
    }

    @Test func aYouTubeRowOpensYouTubeOnlyOnYouTubesHosts() throws {
        let channel = entry(.youtubeChannel, "UCGq-a57w-aPwyi3pW7XLiHw")
        let watch = try #require(URL(string: "https://www.youtube.com/watch?v=dQw4w9WgXcQ"))
        #expect(ListenTapRule.tap(channel, row: ListenRow(name: "C", title: "V", url: watch.absoluteString)) == .open(watch, .youtube))
        // Not read yet, or an address elsewhere: the channel's own page.
        let page = try #require(URL(string: "https://www.youtube.com/channel/UCGq-a57w-aPwyi3pW7XLiHw"))
        #expect(ListenTapRule.tap(channel, row: nil) == .open(page, .youtube))
        #expect(ListenTapRule.tap(channel, row: ListenRow(name: "C", title: "V", url: "https://evil.example.com/x")) == .open(page, .youtube))
        #expect(ListenTapRule.tap(channel, row: ListenRow(name: "C", title: "V", url: "http://www.youtube.com/watch?v=x")) == .open(page, .youtube))

        let music = entry(.youtubePlaylist, "PLSGWp60h5B1Y", opensIn: .youtubeMusic)
        let musicURL = try #require(URL(string: "https://music.youtube.com/playlist?list=PLSGWp60h5B1Y"))
        #expect(ListenTapRule.tap(music, row: nil) == .open(musicURL, .youtubeMusic))
        #expect(ListenTapRule.tap(music, row: ListenRow(name: "o", title: "p", url: musicURL.absoluteString)) == .open(musicURL, .youtubeMusic))
        let plain = entry(.youtubePlaylist, "PLSGWp60h5B1Y")
        #expect(ListenTapRule.tap(plain, row: nil) == .open(try #require(URL(string: "https://www.youtube.com/playlist?list=PLSGWp60h5B1Y")), .youtube))

        // An ID of the wrong shape builds nothing.
        #expect(ListenTapRule.tap(entry(.youtubeChannel, "UCshort"), row: nil) == .nothing)
        #expect(ListenTapRule.tap(entry(.youtubePlaylist, "PL/../x"), row: nil) == .nothing)
    }

    @Test func theHintSaysWhetherItPlaysHereOrOpensYouTube() throws {
        let episode = ListenEpisode(linkID: UUID(), show: "S", title: "T", audioURL: try #require(URL(string: "https://a.example.com/a.mp3")), durationSeconds: nil)
        let url = try #require(URL(string: "https://www.youtube.com/watch?v=x"))
        #expect(ListenHint.text(.play(episode), loaded: false, playing: false) == "Plays the newest episode here")
        #expect(ListenHint.text(.play(episode), loaded: true, playing: true) == "Pauses the episode")
        #expect(ListenHint.text(.play(episode), loaded: true, playing: false) == "Plays the episode")
        #expect(ListenHint.text(.open(url, .youtube), loaded: false, playing: false) == "Opens in YouTube")
        #expect(ListenHint.text(.open(url, .youtubeMusic), loaded: false, playing: false) == "Opens in YouTube Music")
        #expect(ListenHint.text(.open(url, .page), loaded: false, playing: false) == "Opens the episode's page")
        #expect(ListenHint.text(.nothing, loaded: false, playing: false) == "Nothing to play yet")
    }

    /// Third-party text is cleaned and addresses are kept only when https.
    @Test func anAnswersRowIsCleanedOnTheWayIn() {
        let row = ListenRow(answer: ListenAnswer.Row(
            name: "  Show\u{202E}  Name ", title: "Ep\n\n1\u{200B}", url: "http://example.com/1",
            published: nil, videos: .all, audioUrl: "ftp://example.com/1.mp3", audioLeftOut: nil, durationSeconds: -3
        ))
        #expect(row.name == "Show Name")
        #expect(row.title == "Ep 1")
        #expect(row.url == nil)
        #expect(row.audioUrl == nil)
        #expect(row.durationSeconds == nil)
        #expect(row.mayBeShort)
        #expect(!row.audioLeftOut)
    }

    @Test func positionsReadAsMinutesOrHours() {
        #expect(ListenTime.text(0) == "0:00")
        #expect(ListenTime.text(723.9) == "12:03")
        #expect(ListenTime.text(3725) == "1:02:05")
        #expect(ListenTime.text(.nan) == "0:00")
        #expect(ListenWords.position(723, of: 3525) == "12:03 / 58:45")
        #expect(ListenWords.position(723, of: nil) == "12:03")
    }

    @Test func refreshesAreAtMostEveryThirtyMinutesOnceEveryLinkIsRead() {
        let a = UUID(), b = UUID()
        let start = instant("2026-11-30T12:00:00Z")
        var state = ListenState(refreshedAt: start)
        state.statuses[a] = .init(problem: nil, checkedAt: start)
        #expect(ListenRefreshRule.isDue(state: state, links: [a, b], now: start, force: false), "b not read yet")
        state.statuses[b] = .init(problem: .timeout, checkedAt: start)
        #expect(!ListenRefreshRule.isDue(state: state, links: [a, b], now: start.addingTimeInterval(29 * 60), force: false))
        #expect(ListenRefreshRule.isDue(state: state, links: [a, b], now: start.addingTimeInterval(30 * 60), force: false))
        #expect(ListenRefreshRule.isDue(state: state, links: [a, b], now: start.addingTimeInterval(60), force: true))
        // A clock set back is not trusted.
        #expect(ListenRefreshRule.isDue(state: state, links: [a, b], now: start.addingTimeInterval(-60), force: false))
    }

    /// Every server reason has its own short line, and the approved lines
    /// are exactly the user's.
    @Test func everyReasonHasALineAndTheApprovedWordingIsExact() {
        let lines = ListenLinkProblem.allCases.map(\.message)
        #expect(Set(lines).count == lines.count)
        #expect(ListenWords.sectionTitle == "Listen")
        #expect(ListenWords.pasteNote == "Paste a link to add it to Listen.")
        #expect(ListenWords.podcastNote == "A podcast feed plays inside Seasign, with the screen off too. Paste the show's RSS feed address.")
        #expect(ListenWords.youtubeNote == "A YouTube channel or playlist shows its newest video or its name and opens in YouTube. Paste the channel's page or the playlist's link.")
        #expect(ListenWords.limitReached == "Listen holds up to 20 links. Remove one to add another.")
    }

    @Test func settingsShowsTheKindAndTheLastRead() {
        let podcast = entry(.podcast, "https://feeds.example.com/a")
        #expect(ListenSettingsSection.kindLabel(podcast) == "Podcast")
        #expect(ListenSettingsSection.kindLabel(entry(.youtubeChannel, "UCGq-a57w-aPwyi3pW7XLiHw")) == "YouTube")
        #expect(ListenSettingsSection.kindLabel(entry(.youtubePlaylist, "PL1", opensIn: .youtubeMusic)) == "YouTube Music")
        #expect(ListenSettingsSection.statusText(nil, title: nil) == "Not read yet.")
        #expect(ListenSettingsSection.statusText(.init(problem: .timeout, checkedAt: .now), title: "x") == ListenWords.timeout)
        #expect(ListenSettingsSection.statusText(.init(problem: nil, checkedAt: .now), title: "Ep 1") == "Ep 1")
        #expect(ListenSettingsSection.statusText(.init(problem: nil, checkedAt: .now), title: nil) == nil)
    }

    @Test func theSessionRulePausesOnlyWhenAudioIsTakenOrTheRouteIsLost() {
        #expect(ListenSessionRule.event(interruptionType: AVAudioSessionInterruptionTypeBegan) == .interrupted)
        #expect(ListenSessionRule.event(interruptionType: AVAudioSessionInterruptionTypeEnded) == nil)
        #expect(ListenSessionRule.event(interruptionType: nil) == nil)
        #expect(ListenSessionRule.event(routeChangeReason: 2) == .routeLost) // oldDeviceUnavailable
        #expect(ListenSessionRule.event(routeChangeReason: 1) == nil) // newDeviceAvailable
        #expect(ListenSessionRule.event(routeChangeReason: 3) == nil) // categoryChange
        #expect(ListenSessionRule.event(routeChangeReason: nil) == nil)
    }
}

private let AVAudioSessionInterruptionTypeBegan: UInt = 1
private let AVAudioSessionInterruptionTypeEnded: UInt = 0

@Suite @MainActor struct ListenModelTests {
    private let start = instant("2026-11-30T12:00:00Z")

    private func model(_ stub: ListenStub, context: ModelContext, clock: ListenClock) -> ListenModel {
        ListenModel(
            api: SeasignAPI(serverURL: URL(string: "https://example.test")!, transport: stub),
            context: context,
            now: { clock.now }
        )
    }

    @Test func addingResolvesStoresAndShowsResolvesRowWithNoSecondRequest() async throws {
        let stub = ListenStub()
        stub.resolve("https://music.youtube.com/playlist?list=PLSGWp60h5B1Y", listenResolvePlaylist)
        let context = try inMemoryContext()
        let clock = ListenClock(start)
        let listen = model(stub, context: context, clock: clock)

        try await listen.add(link: "  https://music.youtube.com/playlist?list=PLSGWp60h5B1Y\n")
        #expect(stub.resolveRequests == ["https://music.youtube.com/playlist?list=PLSGWp60h5B1Y"])
        #expect(stub.feedRequests.isEmpty)

        let stored = try context.fetch(FetchDescriptor<ListenLink>())
        #expect(stored.count == 1)
        let link = try #require(stored.first)
        #expect(link.kind == .youtubePlaylist)
        #expect(link.canonical == "PLSGWp60h5B1Y")
        #expect(link.opensIn == .youtubeMusic)
        #expect(link.name == "lindsay.making")
        #expect(link.id.uuidString.lowercased() == "a701ced6-ac55-5488-a4a4-88fa538f6002")
        #expect(link.createdAt == start)
        #expect(link.updatedAt == start)

        let entry = try #require(listen.links.first)
        #expect(ListenRowText.text(name: entry.name, title: listen.row(for: entry.id)?.title) == "lindsay.making - hum@n_3l3m3nts")
        #expect(listen.status(for: entry.id)?.problem == nil)
    }

    @Test func aLinkAlreadyHeldIsRefused() async throws {
        let stub = ListenStub()
        stub.resolve("youtube.com/@TheDiaryOfACEO", listenResolveChannel)
        stub.resolve("https://www.youtube.com/channel/UCGq-a57w-aPwyi3pW7XLiHw", listenResolveChannel)
        stub.resolve("https://feeds.example.com/show.rss", listenResolvePodcast)
        stub.resolve("https://FEEDS.example.com/show.rss", listenResolvePodcast.replacingOccurrences(of: "feeds.example.com/show", with: "FEEDS.example.com/show"))
        let context = try inMemoryContext()
        let listen = model(stub, context: context, clock: ListenClock(start))
        try await listen.add(link: "youtube.com/@TheDiaryOfACEO")
        await #expect(throws: ListenModel.AddProblem.alreadyAdded) {
            try await listen.add(link: "https://www.youtube.com/channel/UCGq-a57w-aPwyi3pW7XLiHw")
        }
        try await listen.add(link: "https://feeds.example.com/show.rss")
        await #expect(throws: ListenModel.AddProblem.alreadyAdded) {
            try await listen.add(link: "https://FEEDS.example.com/show.rss")
        }
        #expect(try context.fetch(FetchDescriptor<ListenLink>()).count == 2)
    }

    @Test func twentyIsTheMostAndTheTwentyFirstIsNotEvenChecked() async throws {
        let stub = ListenStub()
        let context = try inMemoryContext()
        for index in 0..<ListenModel.maxLinks {
            context.insert(ListenLink(kind: .podcast, canonical: "https://feeds.example.com/\(index)", opensIn: nil, name: "Show \(index)", createdAt: start.addingTimeInterval(Double(index))))
        }
        try context.save()
        let listen = model(stub, context: context, clock: ListenClock(start))
        #expect(!listen.canAdd)
        await #expect(throws: ListenModel.AddProblem.limitReached) {
            try await listen.add(link: "https://feeds.example.com/new")
        }
        #expect(stub.resolveRequests.isEmpty)
        #expect(ListenModel.AddProblem.limitReached.message == "Listen holds up to 20 links. Remove one to add another.")
        #expect(listen.links.map(\.name).first == "Show 0")
    }

    @Test func resolveProblemsAreShortLinesAndStoreNothing() async throws {
        let stub = ListenStub()
        stub.resolve("https://www.youtube.com/watch?v=x", #"{"ok":false,"error":"unsupported_link"}"#)
        stub.resolve("https://example.com/page", #"{"ok":false,"error":"not_feed"}"#)
        stub.resolve("https://example.com/odd", #"{"ok":false,"error":"something_new"}"#)
        let context = try inMemoryContext()
        let listen = model(stub, context: context, clock: ListenClock(start))
        await #expect(throws: ListenModel.AddProblem.link(.unsupportedLink)) { try await listen.add(link: "https://www.youtube.com/watch?v=x") }
        await #expect(throws: ListenModel.AddProblem.link(.notFeed)) { try await listen.add(link: "https://example.com/page") }
        await #expect(throws: (any Error).self) { try await listen.add(link: "https://example.com/odd") }
        await #expect(throws: ListenModel.AddProblem.missingLink) { try await listen.add(link: "   ") }
        await #expect(throws: ListenModel.AddProblem.tooLong) { try await listen.add(link: "https://example.com/" + String(repeating: "a", count: 2100)) }
        stub.setOffline(true)
        await #expect(throws: ListenModel.AddProblem.unavailable) { try await listen.add(link: "https://example.com/page") }
        stub.setOffline(false)
        stub.setFixed(.tooManyRequests, #"{"error":"rate_limited","message":"Too many"}"#, retryAfter: "60")
        await #expect(throws: ListenModel.AddProblem.rateLimited) { try await listen.add(link: "https://example.com/page") }
        #expect(try context.fetch(FetchDescriptor<ListenLink>()).isEmpty)
        #expect(ListenModel.AddProblem.link(.unsupportedLink).message == "That YouTube link isn't a channel or a playlist.")
    }

    @Test func refreshAsksForEveryLinkInOrderAndKeepsARowThatFails() async throws {
        let stub = ListenStub()
        let context = try inMemoryContext()
        for (index, starter) in StarterContent.listenLinks.enumerated() {
            context.insert(ListenLink(kind: starter.kind, canonical: starter.canonical, opensIn: starter.opensIn, name: starter.name, createdAt: start.addingTimeInterval(Double(index))))
        }
        try context.save()
        let clock = ListenClock(start)
        let listen = model(stub, context: context, clock: clock)
        #expect(listen.links.map(\.name) == ["StarTalk with Neil deGrasse Tyson", "The Diary Of A CEO", "lindsay.making"])

        stub.row("https://feeds.simplecast.com/4T39_jAj", ["name": "StarTalk Radio", "title": "Episode A", "url": "https://example.com/a", "audioUrl": "https://media.example.com/a.mp3", "audioLeftOut": false, "durationSeconds": 3000])
        stub.row("UCGq-a57w-aPwyi3pW7XLiHw", ["name": "The Diary Of A CEO", "title": "Video A", "url": "https://www.youtube.com/watch?v=aaaaaaaaaaa", "videos": "regular"])
        stub.row("PLSGWp60h5B1Y", ["name": "lindsay.making", "title": "hum@n_3l3m3nts", "url": "https://music.youtube.com/playlist?list=PLSGWp60h5B1Y"])
        await listen.refresh()
        let sent = try #require(stub.feedRequests.first)
        #expect(sent.map { $0["canonical"] ?? nil } == ["https://feeds.simplecast.com/4T39_jAj", "UCGq-a57w-aPwyi3pW7XLiHw", "PLSGWp60h5B1Y"])
        #expect(sent.map { $0["kind"] ?? nil } == ["podcast", "youtube_channel", "youtube_playlist"])
        #expect(sent.map { $0["opensIn"] ?? nil } == [nil, nil, "youtube_music"])

        let texts = listen.links.map { ListenRowText.text(name: $0.name, title: listen.row(for: $0.id)?.title) }
        // The stored name shows (the starter's own wording), the title is the feed's.
        #expect(texts == ["StarTalk with Neil deGrasse Tyson - Episode A", "The Diary Of A CEO - Video A", "lindsay.making - hum@n_3l3m3nts"])

        // Within 30 minutes nothing is asked again; then the channel fails
        // and keeps its last row.
        clock.advance(10 * 60)
        await listen.refresh()
        #expect(stub.feedRequests.count == 1)
        clock.advance(20 * 60)
        stub.failing("UCGq-a57w-aPwyi3pW7XLiHw", "timeout")
        await listen.refresh()
        #expect(stub.feedRequests.count == 2)
        let channel = listen.links[1]
        #expect(listen.row(for: channel.id)?.title == "Video A")
        #expect(listen.status(for: channel.id)?.problem == .timeout)
        #expect(!listen.state.lastRefreshFailed)

        // A forced refresh is sent at once.
        await listen.refresh(force: true)
        #expect(stub.feedRequests.count == 3)
    }

    @Test func noNetworkKeepsEveryRowAndSaysSo() async throws {
        let stub = ListenStub()
        stub.resolve("https://feeds.example.com/show.rss", listenResolvePodcast)
        let context = try inMemoryContext()
        let clock = ListenClock(start)
        let listen = model(stub, context: context, clock: clock)
        try await listen.add(link: "https://feeds.example.com/show.rss")
        clock.advance(31 * 60)
        stub.setOffline(true)
        await listen.refresh()
        let entry = try #require(listen.links.first)
        #expect(listen.row(for: entry.id)?.title == "Episode 42")
        #expect(listen.state.lastRefreshFailed)

        // The cached rows are there for the next launch, before any request.
        let again = model(ListenStub(), context: context, clock: clock)
        #expect(again.row(for: entry.id)?.title == "Episode 42")
        #expect(again.state.lastRefreshFailed)

        stub.setOffline(false)
        stub.row("https://feeds.example.com/show.rss", ["name": "Example Show", "title": "Episode 43"])
        await listen.refresh()
        #expect(listen.row(for: entry.id)?.title == "Episode 43")
        #expect(!listen.state.lastRefreshFailed)
    }

    @Test func aRateLimitHoldsEveryRefreshUntilItsDelay() async throws {
        let stub = ListenStub()
        stub.resolve("https://feeds.example.com/show.rss", listenResolvePodcast)
        let context = try inMemoryContext()
        let clock = ListenClock(start)
        let listen = model(stub, context: context, clock: clock)
        try await listen.add(link: "https://feeds.example.com/show.rss")
        stub.setFixed(.tooManyRequests, #"{"error":"rate_limited","message":"Too many"}"#, retryAfter: "120")
        await listen.refresh(force: true)
        #expect(stub.feedRequests.count == 1)
        clock.advance(60)
        await listen.refresh(force: true)
        #expect(stub.feedRequests.count == 1)
        clock.advance(61)
        stub.setFixed(nil)
        await listen.refresh(force: true)
        #expect(stub.feedRequests.count == 2)
    }

    @Test func removingDropsTheLinkAndItsRowAndTellsThePlayer() async throws {
        let stub = ListenStub()
        stub.resolve("https://feeds.example.com/show.rss", listenResolvePodcast)
        let context = try inMemoryContext()
        let listen = model(stub, context: context, clock: ListenClock(start))
        try await listen.add(link: "https://feeds.example.com/show.rss")
        let id = try #require(listen.links.first?.id)
        var removed: [UUID] = []
        listen.onRemoved = { removed.append($0) }
        listen.remove(id: id)
        #expect(listen.links.isEmpty)
        #expect(listen.row(for: id) == nil)
        #expect(removed == [id])
        #expect(try context.fetch(FetchDescriptor<ListenLink>()).isEmpty)
        #expect(ListenStore(context: context).state()?.rows.isEmpty == true)
    }

    /// The name kept is resolve's when sync could carry it unchanged.
    @Test func theStoredNameIsResolvesWhenClean() {
        #expect(ListenModel.storedName("The Diary Of A CEO", kind: .youtubeChannel, canonical: "UC") == "The Diary Of A CEO")
        #expect(ListenModel.storedName("A\u{202E}B", kind: .podcast, canonical: "https://f.example.com/x") == "AB")
        #expect(ListenModel.storedName("  ", kind: .podcast, canonical: "https://f.example.com/x") == "example.com")
        #expect(ListenModel.storedName("", kind: .youtubePlaylist, canonical: "PL1") == "PL1")
    }
}

/// The starter rows (fresh install only) and the store migration.
@Suite(.serialized) @MainActor struct ListenStoreTests {
    private let directory: URL
    private let files: LocalStore.Files

    init() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "ListenStoreTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        files = LocalStore.Files(user: directory.appending(path: "default.store"), cache: directory.appending(path: "SkyCache.store"))
    }

    private func cleanUp() {
        try? FileManager.default.removeItem(at: directory)
    }

    @Test func aFreshInstallGetsTheThreeStarterLinksInOrder() throws {
        defer { cleanUp() }
        let context = ModelContext(try StarterContent.open(files, now: instant("2026-11-30T12:00:00Z")).container)
        let links = ListenStore(context: context).allLinks()
        #expect(links.map(\.name) == ["StarTalk with Neil deGrasse Tyson", "The Diary Of A CEO", "lindsay.making"])
        #expect(links.map(\.kind) == [.podcast, .youtubeChannel, .youtubePlaylist])
        #expect(links.map(\.canonical) == ["https://feeds.simplecast.com/4T39_jAj", "UCGq-a57w-aPwyi3pW7XLiHw", "PLSGWp60h5B1Y"])
        #expect(links.map(\.opensIn) == [nil, nil, .youtubeMusic])
        #expect(links.map { $0.id.uuidString.lowercased() } == [
            "6d7e8960-539d-5068-89c2-c7e11bf52756", "886e0b76-2ebb-58b7-a620-fd96999fa6ce", "a701ced6-ac55-5488-a4a4-88fa538f6002",
        ])
        // After the sites and the list items, so their seed times stay.
        #expect(links.map { SyncTime.ms($0.createdAt) } == [SyncTime.starter + 5, SyncTime.starter + 6, SyncTime.starter + 7])
        #expect(links.allSatisfy { $0.updatedAt == StarterContent.untouched })
        let sites = FeedStore(context: context).allSites()
        #expect(sites.map { SyncTime.ms($0.createdAt) } == [SyncTime.starter, SyncTime.starter + 1, SyncTime.starter + 2])

        // The screen shows them before any refresh, by name.
        let model = ListenModel(api: SeasignAPI(serverURL: URL(string: "https://example.test")!, transport: ListenStub()), context: context)
        #expect(model.links.map { ListenRowText.text(name: $0.name, title: model.row(for: $0.id)?.title) }
            == ["StarTalk with Neil deGrasse Tyson", "The Diary Of A CEO", "lindsay.making"])
    }

    @Test func removedStartersNeverComeBackAndAnExistingStoreGetsNone() throws {
        defer { cleanUp() }
        do {
            let context = ModelContext(try StarterContent.open(files).container)
            let store = ListenStore(context: context)
            for link in store.allLinks() { #expect(store.delete(id: link.id)) }
        }
        let context = ModelContext(try StarterContent.open(files).container)
        #expect(ListenStore(context: context).allLinks().isEmpty)
    }

    /// Task 250 added `ListenLink` (user store) and `CachedListenState`
    /// (cache store). A store written with the schema before it (listed by
    /// hand) opens with nothing lost and neither file thrown away, gets no
    /// starter links, and takes a link and a cached state in their own files.
    @Test func storesFromBeforeListenOpenAndKeepEverything() throws {
        defer { cleanUp() }
        do {
            let user: [any PersistentModel.Type] = [
                Settings.self, ListItem.self, CalendarLink.self, Site.self, SavedItem.self, SearchCount.self,
                GoogleAccount.self, GoogleCalendarChoice.self, SyncMark.self, SyncTombstone.self, StoreMigration.self,
                SyncOwner.self,
            ]
            let cache: [any PersistentModel.Type] = [
                CachedSky.self, CachedEvents.self, FeedItem.self, CachedFeedState.self, CachedGoogleEvents.self,
                GoogleWatchRecord.self,
            ]
            let old = try ModelContainer(
                for: Schema(user + cache),
                configurations: [
                    ModelConfiguration("user", schema: Schema(user), url: files.user),
                    ModelConfiguration("cache", schema: Schema(cache), url: files.cache),
                ]
            )
            let context = ModelContext(old)
            context.insert(ListItem(kind: .get, title: "Oat milk", createdAt: instant("2026-11-15T12:00:00Z")))
            context.insert(Settings(zip: "10001"))
            context.insert(Site(url: "https://news.example.com/", title: "News", category: "Sci", mode: .links, feedUrl: nil, createdAt: .now))
            context.insert(CachedSky(zip: "10001", payload: Data("{}".utf8), fetchedAt: .now))
            try context.save()
        }

        do {
            let opened = try StarterContent.open(files)
            #expect(!opened.userStoreIsNew)
            #expect(opened.cache == .kept)
            let context = ModelContext(opened.container)
            #expect(try context.fetch(FetchDescriptor<ListItem>()).map(\.title) == ["Oat milk"])
            #expect(try context.fetch(FetchDescriptor<Settings>()).map(\.zip) == ["10001"])
            #expect(try context.fetch(FetchDescriptor<Site>()).map(\.title) == ["News"])
            #expect(try context.fetch(FetchDescriptor<CachedSky>()).count == 1)
            #expect(try context.fetch(FetchDescriptor<ListenLink>()).isEmpty)
            let store = ListenStore(context: context)
            #expect(store.insert(ListenLink(kind: .podcast, canonical: "https://feeds.example.com/a", opensIn: nil, name: "A", createdAt: .now)))
            var state = ListenState(refreshedAt: .now)
            state.rows[ListenLink.id(canonical: "https://feeds.example.com/a")] = ListenRow(name: "A", title: "Ep", url: nil)
            store.setState(state, now: .now)
        }

        let again = try LocalStore.open(files)
        #expect(again.cache == .kept)
        let context = ModelContext(again.container)
        #expect(try context.fetch(FetchDescriptor<ListenLink>()).map(\.name) == ["A"])
        #expect(ListenStore(context: context).state()?.rows.values.first?.title == "Ep")

        let userOnly = try ModelContainer(
            for: Schema(SeasignSchema.userModels),
            configurations: [ModelConfiguration("user", schema: Schema(SeasignSchema.userModels), url: files.user)]
        )
        #expect(try ModelContext(userOnly).fetch(FetchDescriptor<ListenLink>()).count == 1)
        let cacheOnly = try ModelContainer(
            for: Schema(SeasignSchema.cacheModels),
            configurations: [ModelConfiguration("cache", schema: Schema(SeasignSchema.cacheModels), url: files.cache)]
        )
        #expect(try ModelContext(cacheOnly).fetch(FetchDescriptor<CachedListenState>()).count == 1)
    }
}
