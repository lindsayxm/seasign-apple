import Foundation
import SwiftData
import Testing

@testable import Seasign

// Task 252: Listen links sync through `/v1/sync/listen-links` exactly as
// followed sites do (UUIDv5 IDs from the canonical form, starter rows at the
// starter time, removal tombstones, the limit note), over `SyncFakeServer`.

private let listenPath = SyncFakeServer.path(.listenLinks)
private let starTalk = "https://feeds.simplecast.com/4T39_jAj"
private let diaryOfACEO = "UCGq-a57w-aPwyi3pW7XLiHw"
private let humanElements = "PLSGWp60h5B1Y"

private func ms(_ date: Date) -> Int { SyncTime.ms(date) }

/// An API whose every request fails at once (no network in these tests).
@MainActor private func offlineAPI() -> SeasignAPI {
    let stub = ListenStub()
    stub.setOffline(true)
    return SeasignAPI(serverURL: URL(string: "https://example.test")!, transport: stub)
}

extension SyncTestPhone {
    func listenLinks() -> [ListenLink] { (try? context.fetch(FetchDescriptor<ListenLink>())) ?? [] }

    func listenLink(_ canonical: String) -> ListenLink? {
        listenLinks().first { $0.canonical == canonical }
    }

    /// The Listen model on this phone's store, sending nothing.
    func listenModel() -> ListenModel {
        ListenModel(api: offlineAPI(), context: context, now: { [clock] in clock.now })
    }

    /// Adds a link as Settings does once resolve has answered.
    @discardableResult
    func addListen(_ kind: ListenKind, _ canonical: String, opensIn: ListenOpensIn? = nil, name: String) -> ListenLink {
        let link = ListenLink(kind: kind, canonical: canonical, opensIn: opensIn, name: name, createdAt: clock.now)
        #expect(ListenStore(context: context).insert(link))
        return link
    }

    func listenMark(_ id: UUID) -> SyncMark? {
        marks().first { $0.table == SyncTable.listenLinks.rawValue && $0.rowID == SyncIDs.wire(id) }
    }
}

// MARK: The pure rules

@Suite struct SyncListenRulesTests {
    /// The API's vectors (task 249's log, `test/sync-listen.test.ts`).
    @Test func idsAreTheAPIsUUIDv5OfTheCanonicalForm() {
        #expect(SyncIDs.wire(SyncIDs.listen(canonical: diaryOfACEO)) == "886e0b76-2ebb-58b7-a620-fd96999fa6ce")
        #expect(SyncIDs.wire(SyncIDs.listen(canonical: humanElements)) == "a701ced6-ac55-5488-a4a4-88fa538f6002")
        #expect(SyncIDs.wire(SyncIDs.listen(canonical: starTalk)) == "6d7e8960-539d-5068-89c2-c7e11bf52756")
        #expect(ListenLink.id(canonical: starTalk) == SyncIDs.listen(canonical: starTalk))
        #expect(SyncTable.listenLinks.serverCap == 20)
        #expect(SyncTable.cycleOrder.last == .listenLinks)
        #expect(Set(SyncTable.cycleOrder) == Set(SyncTable.allCases))
    }

    /// `listenLinkFits` and `LISTEN_CANONICAL` in `api/src/routes/sync.ts`,
    /// `CHANNEL_ID` and `PLAYLIST_ID` in `api/src/lib/listen.ts`.
    @Test func theShapeIsTheServersForEachKind() {
        // Channels: UC and 22 URL-safe characters; never an opensIn.
        #expect(SyncListenShape.fits(kind: "youtube_channel", canonical: diaryOfACEO, opensIn: nil))
        #expect(!SyncListenShape.fits(kind: "youtube_channel", canonical: diaryOfACEO, opensIn: "youtube"))
        #expect(!SyncListenShape.fits(kind: "youtube_channel", canonical: "UC123", opensIn: nil))
        #expect(!SyncListenShape.fits(kind: "youtube_channel", canonical: humanElements, opensIn: nil))
        // Playlists: 2 to 64 URL-safe, never starting UC; opensIn either word or none.
        #expect(SyncListenShape.fits(kind: "youtube_playlist", canonical: humanElements, opensIn: nil))
        #expect(SyncListenShape.fits(kind: "youtube_playlist", canonical: humanElements, opensIn: "youtube_music"))
        #expect(SyncListenShape.fits(kind: "youtube_playlist", canonical: "UULF" + String(diaryOfACEO.dropFirst(2)), opensIn: "youtube"))
        #expect(!SyncListenShape.fits(kind: "youtube_playlist", canonical: humanElements, opensIn: "spotify"))
        #expect(!SyncListenShape.fits(kind: "youtube_playlist", canonical: diaryOfACEO, opensIn: nil))
        #expect(!SyncListenShape.fits(kind: "youtube_playlist", canonical: "P", opensIn: nil))
        #expect(!SyncListenShape.fits(kind: "youtube_playlist", canonical: String(repeating: "P", count: 65), opensIn: nil))
        #expect(!SyncListenShape.fits(kind: "youtube_playlist", canonical: "PL/../x", opensIn: nil))
        // Podcasts: an https address with nothing hidden; never an opensIn.
        #expect(SyncListenShape.fits(kind: "podcast", canonical: starTalk, opensIn: nil))
        #expect(SyncListenShape.fits(kind: "podcast", canonical: "HTTPS://feeds.example.com/x", opensIn: nil))
        #expect(!SyncListenShape.fits(kind: "podcast", canonical: starTalk, opensIn: "youtube"))
        #expect(!SyncListenShape.fits(kind: "podcast", canonical: "http://feeds.example.com/x", opensIn: nil))
        #expect(!SyncListenShape.fits(kind: "podcast", canonical: "https://", opensIn: nil))
        for character in [" ", "\u{00a0}", "\u{0085}", "\u{200b}", "\u{2028}", "\t"] {
            #expect(!SyncListenShape.fits(kind: "podcast", canonical: "https://feeds.example.com/a\(character)b", opensIn: nil))
        }
        #expect(!SyncListenShape.fits(kind: "podcast", canonical: "https://f.example.com/" + String(repeating: "a", count: 2030), opensIn: nil))
        #expect(!SyncListenShape.fits(kind: "radio", canonical: starTalk, opensIn: nil))
    }

    /// The new words (for the user's approval). The too-long note is never
    /// reached (a name is trimmed, never held) but has its words.
    @Test func theWordsNameTheLimit() {
        #expect(SyncWords.limitNote(.listenLinks) == "Your account holds up to 20 Listen links, so some on this iPhone aren't synced.")
        #expect(ListenModel.notInUseNote.contains("20"))
        #expect(!SyncWords.tooLong(.listenLinks, 1).isEmpty)
    }
}

// MARK: Through the engine

@Suite(.serialized) @MainActor struct SyncListenTests {
    let server = SyncFakeServer()
    let clock = SyncTestClock()

    // Both ways

    @Test func aLinkAddedOnOnePhoneReachesTheOtherWithItsFields() async throws {
        let first = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let playlist = first.addListen(.youtubePlaylist, humanElements, opensIn: .youtubeMusic, name: "lindsay.making")
        let channel = first.addListen(.youtubeChannel, diaryOfACEO, name: "The Diary Of A CEO")
        let podcast = first.addListen(.podcast, starTalk, name: "StarTalk")
        await first.sync()

        let stored = server.live(.listenLinks)
        #expect(stored.count == 3)
        let sentPlaylist = try #require(stored["a701ced6-ac55-5488-a4a4-88fa538f6002"])
        #expect(sentPlaylist.values["kind"] as? String == "youtube_playlist")
        #expect(sentPlaylist.values["canonical"] as? String == humanElements)
        #expect(sentPlaylist.values["opensIn"] as? String == "youtube_music")
        #expect(sentPlaylist.values["name"] as? String == "lindsay.making")
        #expect(sentPlaylist.values["createdAt"] as? Int == ms(playlist.createdAt))
        // Only a playlist says where it opens.
        #expect(stored[SyncIDs.wire(channel.id)]?.values["opensIn"] is NSNull)
        #expect(stored[SyncIDs.wire(podcast.id)]?.values["opensIn"] is NSNull)
        // The JSON as sent: kind, canonical, name, createdAt; no opensIn key
        // for a channel or podcast.
        let push = try #require(server.pushes(listenPath).first?.json?["rows"] as? [[String: Any]])
        let channelRow = try #require(push.first { $0["id"] as? String == SyncIDs.wire(channel.id) })
        #expect(Set(channelRow.keys) == ["id", "updatedAt", "kind", "canonical", "name", "createdAt"])

        let second = try SyncTestPhone(server: server, clock: clock, seeded: false)
        await second.sync()
        let copy = try #require(second.listenLink(humanElements))
        #expect(copy.id == playlist.id)
        #expect(copy.kind == .youtubePlaylist)
        #expect(copy.opensIn == .youtubeMusic)
        #expect(copy.name == "lindsay.making")
        #expect(second.listenLink(diaryOfACEO)?.opensInRaw == nil)
        #expect(second.listenLink(starTalk)?.kind == .podcast)
        #expect(Set(second.listenModel().links.map(\.canonical)) == [humanElements, diaryOfACEO, starTalk])

        // The echo changes nothing and nothing goes again.
        server.clearRequests()
        await first.sync()
        await second.sync()
        #expect(server.pushes(listenPath).isEmpty)
        #expect(!first.engine.hasLocalChanges())
        #expect(!second.engine.hasLocalChanges())
    }

    @Test func aRemovalOnOnePhoneRemovesTheLinkOnTheOtherAndStopsItsEpisode() async throws {
        let first = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let podcast = first.addListen(.podcast, starTalk, name: "StarTalk")
        first.addListen(.youtubeChannel, diaryOfACEO, name: "The Diary Of A CEO")
        await first.sync()
        let second = try SyncTestPhone(server: server, clock: clock, seeded: false)
        await second.sync()
        let shown = second.listenModel()
        var stopped: [UUID] = []
        shown.onRemoved = { stopped.append($0) }
        second.engine.onApplied = { changes in
            if changes.tables.contains(.listenLinks) { shown.reloadFromStore() }
        }
        #expect(shown.links.count == 2)

        clock.advance(5)
        first.listenModel().remove(id: podcast.id)
        #expect(first.tombstones().map(\.table) == [SyncTable.listenLinks.rawValue])
        await first.sync()
        #expect(first.tombstones().isEmpty)
        #expect(server.stored(.listenLinks)[SyncIDs.wire(podcast.id)]?.deleted == true)

        await second.sync()
        #expect(second.listenLink(starTalk) == nil)
        #expect(shown.links.map(\.canonical) == [diaryOfACEO])
        #expect(stopped == [podcast.id])
    }

    /// A link removed while its first push is out (its mark saved before
    /// the push) leaves a tombstone, and the server ends with the deletion.
    @Test func aLinkRemovedWhileItsFirstPushIsOutIsRemovedOnTheServerToo() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let link = phone.addListen(.youtubeChannel, diaryOfACEO, name: "The Diary Of A CEO")
        let id = link.id
        let model = phone.listenModel()
        server.onRequest = { @MainActor method, path in
            if method == .post, path == listenPath { model.remove(id: id) }
        }
        await phone.sync()
        server.onRequest = nil
        await phone.sync()
        #expect(phone.listenLink(diaryOfACEO) == nil)
        #expect(server.stored(.listenLinks)[SyncIDs.wire(id)]?.deleted == true)
        #expect(phone.tombstones().isEmpty)
        #expect(!phone.engine.hasLocalChanges())
    }

    @Test func addingALinkAgainAfterRemovingItSendsOneLiveRow() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let link = phone.addListen(.youtubeChannel, diaryOfACEO, name: "The Diary Of A CEO")
        await phone.sync()
        phone.listenModel().remove(id: link.id)
        #expect(phone.tombstones().count == 1)
        clock.advance(2)
        phone.addListen(.youtubeChannel, diaryOfACEO, name: "The Diary Of A CEO")
        #expect(phone.tombstones().isEmpty)
        await phone.sync()
        #expect(server.live(.listenLinks).count == 1)
        #expect(server.stored(.listenLinks).values.allSatisfy { !$0.deleted })
    }

    /// A later change wins on both phones, the server's merge rule (a link
    /// whose name the person cannot edit changes only by being added again;
    /// the rule is the same).
    @Test func aLaterNameFromAnotherPhoneIsTaken() async throws {
        let first = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let link = first.addListen(.youtubeChannel, diaryOfACEO, name: "Diary")
        await first.sync()
        clock.advance(5)
        server.write(.listenLinks, [
            "id": SyncIDs.wire(link.id), "updatedAt": ms(clock.now), "kind": "youtube_channel",
            "canonical": diaryOfACEO, "opensIn": NSNull(), "name": "The Diary Of A CEO", "createdAt": ms(link.createdAt),
        ])
        await first.sync()
        #expect(first.listenLink(diaryOfACEO)?.name == "The Diary Of A CEO")
        #expect(first.listenLinks().count == 1)
    }

    // Starters

    @Test func twoPhonesStartersDoNotDuplicate() async throws {
        let first = try SyncTestPhone(server: server, clock: clock)
        #expect(first.listenLinks().count == 3)
        await first.sync()
        #expect(server.live(.listenLinks).count == 3)
        #expect(server.live(.listenLinks).values.allSatisfy { $0.updatedAt == SyncTime.starter })

        clock.advance(60)
        let second = try SyncTestPhone(server: server, clock: clock)
        server.clearRequests()
        await second.sync()
        // Same IDs, same times, same fields: nothing to send, nothing doubled.
        #expect(server.pushes(listenPath).isEmpty)
        #expect(second.listenLinks().count == 3)
        #expect(server.live(.listenLinks).count == 3)
        await first.sync()
        #expect(first.listenLinks().count == 3)
    }

    @Test func aRemovedStarterStaysRemovedOnEveryPhone() async throws {
        let first = try SyncTestPhone(server: server, clock: clock)
        await first.sync()
        let second = try SyncTestPhone(server: server, clock: clock)
        await second.sync()

        clock.advance(60)
        let starter = try #require(first.listenLink(starTalk))
        first.listenModel().remove(id: starter.id)
        await first.sync()
        #expect(server.stored(.listenLinks)[SyncIDs.wire(starter.id)]?.deleted == true)

        await second.sync()
        #expect(second.listenLink(starTalk) == nil)
        // A phone installed later seeds it again at the starter time: the
        // deletion is later and wins there too, and nothing brings it back.
        clock.advance(60)
        let third = try SyncTestPhone(server: server, clock: clock)
        #expect(third.listenLink(starTalk) != nil)
        await third.sync()
        #expect(third.listenLink(starTalk) == nil)
        await first.sync()
        await second.sync()
        #expect(first.listenLink(starTalk) == nil)
        #expect(second.listenLink(starTalk) == nil)
        #expect(server.live(.listenLinks).count == 2)
    }

    @Test func aStarterRemovedBeforeTheFirstSignInStaysRemoved() async throws {
        let first = try SyncTestPhone(server: server, clock: clock)
        await first.sync()
        clock.advance(60)
        // Removed on a phone never signed in (free): the fixed ID leaves a
        // tombstone, which wins over the other phone's untouched seed.
        let second = try SyncTestPhone(server: server, clock: clock)
        let starter = try #require(second.listenLink(diaryOfACEO))
        second.listenModel().remove(id: starter.id)
        #expect(second.tombstones().count == 1)
        await second.sync()
        #expect(second.listenLink(diaryOfACEO) == nil)
        await first.sync()
        #expect(first.listenLink(diaryOfACEO) == nil)
    }

    // The limit

    @Test func aLinkPastTheAccountsTwentyStaysHereIsToldOnceAndGoesWhenThereIsRoom() async throws {
        for i in 0..<20 {
            let canonical = "PLother\(i)"
            server.write(.listenLinks, [
                "id": SyncIDs.wire(SyncIDs.listen(canonical: canonical)), "updatedAt": ms(clock.now), "kind": "youtube_playlist",
                "canonical": canonical, "opensIn": NSNull(), "name": "Other \(i)", "createdAt": ms(clock.now),
            ])
        }
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        clock.advance(5)
        let mine = phone.addListen(.podcast, starTalk, name: "StarTalk")
        await phone.sync()
        #expect(phone.listenLinks().count == 21)
        #expect(server.live(.listenLinks).count == 20)
        #expect(phone.listenMark(mine.id)?.hold == .limitReached)
        #expect(phone.engine.limitNote == .listenLinks)
        phone.engine.dismissLimitNote()

        // Listen reads and shows the first twenty; Settings lists all 21,
        // the one past them as not in use, and nothing more can be added.
        let model = phone.listenModel()
        #expect(model.links.count == 20)
        #expect(model.allLinks.count == 21)
        #expect(!model.isInUse(mine.id))
        #expect(!model.canAdd)

        // Not sent again while there is no room.
        server.clearRequests()
        await phone.sync()
        #expect(server.pushes(listenPath).isEmpty)
        #expect(phone.engine.limitNote == nil)

        // Room is made elsewhere: the deletion is pulled and the link goes.
        let someone = try #require(server.live(.listenLinks).keys.first)
        server.write(.listenLinks, ["id": someone, "updatedAt": ms(clock.now) + 5000, "deleted": true])
        await phone.sync()
        await phone.sync()
        #expect(server.live(.listenLinks)[SyncIDs.wire(mine.id)] != nil)
        #expect(server.live(.listenLinks).count == 20)
    }

    // The name

    @Test func aLongNameIsTrimmedInThePushedCopyAtWholeCharactersAndKeptHere() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        // 200 waves are 400 UTF-16 units, over the 240 the server takes.
        let long = String(repeating: "\u{1F30A}", count: 200)
        let link = phone.addListen(.youtubeChannel, diaryOfACEO, name: long)
        await phone.sync()
        let sent = try #require(server.live(.listenLinks)[SyncIDs.wire(link.id)]?.values["name"] as? String)
        #expect(sent == String(repeating: "\u{1F30A}", count: 120))
        #expect(link.name == long)
        #expect(phone.engine.heldTooLong.isEmpty)
        // Its echo is its own trimmed copy: kept as it is, nothing sent again.
        server.clearRequests()
        await phone.sync()
        #expect(server.pushes(listenPath).isEmpty)
        #expect(phone.listenLink(diaryOfACEO)?.name == long)
        // Another phone gets the trimmed name.
        let second = try SyncTestPhone(server: server, clock: clock, seeded: false)
        await second.sync()
        #expect(second.listenLink(diaryOfACEO)?.name == sent)
    }

    // Links the server would refuse

    @Test func aLinkTheServerWouldRefuseIsHeldNotLooped() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        // Refused by the phone's own check: never sent.
        let plain = phone.addListen(.podcast, "http://feeds.example.com/plain", name: "Plain")
        // Only the server can tell (a local host): refused once, held.
        let local = phone.addListen(.podcast, "https://localhost/feed", name: "Local")
        let good = phone.addListen(.youtubeChannel, diaryOfACEO, name: "The Diary Of A CEO")
        await phone.sync()
        #expect(phone.listenMark(plain.id)?.hold == .invalid)
        #expect(phone.listenMark(local.id)?.hold == .refused)
        #expect(server.live(.listenLinks).keys.sorted() == [SyncIDs.wire(good.id)])
        let sent = server.pushes(listenPath).flatMap { ($0.json?["rows"] as? [[String: Any]]) ?? [] }
        #expect(!sent.contains { $0["id"] as? String == SyncIDs.wire(plain.id) })

        // Neither goes again, and both stay on the phone.
        server.clearRequests()
        await phone.sync()
        await phone.sync()
        #expect(server.pushes(listenPath).isEmpty)
        #expect(!phone.engine.hasLocalChanges())
        #expect(phone.listenLinks().count == 3)
    }

    /// A row whose stored kind this build does not know, or whose ID is not
    /// the UUIDv5 of its canonical form, is held, never sent.
    @Test func aRowThatIsNotWhatItsIDSaysIsHeld() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let odd = phone.addListen(.youtubeChannel, diaryOfACEO, name: "Odd")
        odd.kindRaw = "radio"
        let moved = phone.addListen(.youtubePlaylist, humanElements, name: "Moved")
        moved.canonical = "PLsomethingElse"
        try phone.context.save()
        await phone.sync()
        #expect(phone.listenMark(odd.id)?.hold == .invalid)
        #expect(phone.listenMark(moved.id)?.hold == .invalid)
        #expect(server.pushes(listenPath).isEmpty)
    }

    // Accounts

    @Test func aPendingRemovalNeverReachesAnotherAccount() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        #expect(phone.engine.forget(.signedIn(account: "user-a")))
        let link = phone.addListen(.youtubeChannel, diaryOfACEO, name: "The Diary Of A CEO")
        await phone.sync()
        phone.engine.forget(.signedOut)
        phone.listenModel().remove(id: link.id)
        #expect(phone.tombstones().count == 1)
        // Another account signs in: the removal made here is dropped unsent.
        #expect(phone.engine.forget(.signedIn(account: "user-b")))
        #expect(phone.tombstones().isEmpty)
        server.wipeAccount()
        server.write(.listenLinks, [
            "id": SyncIDs.wire(link.id), "updatedAt": ms(clock.now), "kind": "youtube_channel",
            "canonical": diaryOfACEO, "opensIn": NSNull(), "name": "B's", "createdAt": ms(clock.now),
        ])
        await phone.sync()
        #expect(server.live(.listenLinks)[SyncIDs.wire(link.id)] != nil)
        #expect(phone.listenLink(diaryOfACEO)?.name == "B's")
    }

    // The app's wiring

    @Test func theAppReloadsListenAfterAPullAndStopsARemovedEpisode() async throws {
        let harness = AccountHarness(.base, token: SessionToken("listen-wiring-not-real-5555"))
        let other = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let doomed = other.addListen(.podcast, starTalk, name: "StarTalk")
        await other.sync()

        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let api = offlineAPI()
        let listen = ListenModel(api: api, context: phone.context, now: { [clock] in clock.now })
        var stopped: [UUID] = []
        listen.onRemoved = { stopped.append($0) }
        SeasignApp.wireSync(phone.engine, subscription: harness.subscription, account: harness.account, models: SeasignApp.SyncedModels(
            today: TodayModel(api: api, context: phone.context),
            lists: ListsModel(context: phone.context),
            events: EventsModel(api: api, context: phone.context, timeZone: { TimeZone(identifier: "UTC")! }),
            feed: FeedModel(api: api, context: phone.context),
            saved: SavedModel(context: phone.context),
            listen: listen
        ))
        await phone.sync()
        #expect(listen.links.map(\.id) == [doomed.id])

        clock.advance(5)
        other.listenModel().remove(id: doomed.id)
        await other.sync()
        await phone.sync()
        #expect(listen.links.isEmpty)
        #expect(stopped == [doomed.id])
    }
}
