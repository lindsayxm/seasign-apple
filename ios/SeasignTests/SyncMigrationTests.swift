import Foundation
import SwiftData
import Testing

@testable import Seasign

/// Task 237: a store written before sync opens, and its sites and saved
/// articles take the UUIDv5 of their address with nothing left pointing at
/// an old ID (`SyncRekey`). Real SQLite files in a temporary directory.
@Suite(.serialized) @MainActor struct SyncMigrationTests {
    private let directory: URL
    private let files: LocalStore.Files

    init() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "SyncMigrationTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        files = LocalStore.Files(user: directory.appending(path: "default.store"), cache: directory.appending(path: "SkyCache.store"))
    }

    private func cleanUp() {
        try? FileManager.default.removeItem(at: directory)
    }

    private let starterURL = "https://news.ycombinator.com/"
    private let lakesURL = "https://lakes.example.com/"
    private let oldStarterID = UUID()
    private let oldLakesID = UUID()
    private let created = instant("2026-11-20T12:00:00Z")

    /// Writes a store exactly as the build before task 237 would have.
    private func writeOldStore() throws {
        let user: [any PersistentModel.Type] = [
            Task236Schema.Settings.self, ListItem.self, Task236Schema.CalendarLink.self, Task236Schema.Site.self,
            SavedItem.self, SearchCount.self, GoogleAccount.self, GoogleCalendarChoice.self,
        ]
        let old = try ModelContainer(
            for: Schema(user + SeasignSchema.cacheModels),
            configurations: [
                ModelConfiguration("user", schema: Schema(user), url: files.user),
                ModelConfiguration("cache", schema: Schema(SeasignSchema.cacheModels), url: files.cache),
            ]
        )
        let context = ModelContext(old)
        context.insert(Task236Schema.Settings(zip: "10001"))
        // Task 218's starter, seeded with a random ID at install time.
        context.insert(Task236Schema.Site(id: oldStarterID, url: starterURL, title: "Hacker News", category: "Tech", modeRaw: "feed", feedUrl: "https://news.ycombinator.com/rss", createdAt: created))
        context.insert(Task236Schema.Site(id: oldLakesID, url: lakesURL, title: "Lakes", category: "Sci", modeRaw: "links", feedUrl: nil, createdAt: created.addingTimeInterval(60)))
        context.insert(Task236Schema.CalendarLink(id: UUID(), name: "Family", url: "webcal://cal.example.com/f", createdAt: created))
        // Starter list item with a random ID, untouched, where the seed put
        // it (3 ms after the first starter site); and the person's own.
        context.insert(ListItem(id: UUID(), kind: .todo, title: "Go outside", createdAt: created.addingTimeInterval(0.003)))
        context.insert(ListItem(id: UUID(), kind: .get, title: "Oat milk", createdAt: created))
        // Saved: one article, and one link saved twice (never expected).
        let one = SavedItem(id: UUID(), ReadingItem(link: "https://news.example.com/one", title: "One", source: "S", published: created, dateSource: .published, excerpt: nil, category: "Sci"), savedAt: created)
        let olderTwin = SavedItem(id: UUID(), ReadingItem(link: "https://news.example.com/twin", title: "Twin", source: "S", published: created, dateSource: .published, excerpt: nil, category: "Sci"), notes: "old notes", savedAt: created)
        let newerTwin = SavedItem(id: UUID(), ReadingItem(link: "https://news.example.com/twin", title: "Twin", source: "S", published: created, dateSource: .published, excerpt: nil, category: "Sci"), notes: "new notes", savedAt: created.addingTimeInterval(3600))
        for item in [one, olderTwin, newerTwin] { context.insert(item) }
        // Cached feed items of both sites, one AI-found item, and the statuses.
        for (site, link) in [(oldStarterID, "https://news.ycombinator.com/item?id=1"), (oldLakesID, "https://lakes.example.com/a")] {
            context.insert(FeedItem(FeedEntry(link: link, title: "T", source: "S", published: Date(), dateSource: .published, excerpt: nil, siteID: site, category: "Sci", firstFetchedAt: Date())))
        }
        context.insert(FeedItem(FeedEntry(link: "https://ai.example.com/x", title: "AI", source: "S", published: Date(), dateSource: .published, excerpt: nil, siteID: nil, category: "tide pools", firstFetchedAt: Date(), origin: .ai, interest: "tide pools", provider: .anthropic)))
        let state = FeedState(statuses: [
            .init(site: oldStarterID, problem: nil, checkedAt: Date()),
            .init(site: oldLakesID, problem: .timeout, checkedAt: Date()),
        ], refreshedAt: Date())
        context.insert(CachedFeedState(payload: try JSONEncoder().encode(state), fetchedAt: Date()))
        try context.save()
    }

    private func checkRekeyed(_ container: ModelContainer) throws {
        let context = ModelContext(container)
        let sites = try context.fetch(FetchDescriptor<Site>())
        #expect(Set(sites.map(\.id)) == [SyncIDs.site(url: starterURL), SyncIDs.site(url: lakesURL)])
        let starter = try #require(sites.first { $0.url == starterURL })
        #expect(starter.updatedAt == StarterContent.untouched)
        #expect(sites.first { $0.url == lakesURL }?.updatedAt == created.addingTimeInterval(60))

        // Nothing orphaned: every site item points at a site, the AI item at none.
        let items = try context.fetch(FetchDescriptor<FeedItem>())
        #expect(items.count == 3)
        let siteIDs = Set(sites.map(\.id))
        for item in items where item.origin == .site { #expect(siteIDs.contains(item.siteID)) }
        #expect(items.first { $0.origin == .ai }?.siteID == FeedItem.noSite)
        let row = try #require(try context.fetch(FetchDescriptor<CachedFeedState>()).first)
        let state = try JSONDecoder().decode(FeedState.self, from: row.payload)
        #expect(Set(state.statuses.map(\.site)) == siteIDs)
        #expect(state.status(for: SyncIDs.site(url: lakesURL))?.problem == .timeout)

        let saved = try context.fetch(FetchDescriptor<SavedItem>())
        #expect(saved.count == 2)
        for item in saved { #expect(item.id == SyncIDs.saved(link: item.link)) }
        #expect(saved.first { $0.link.hasSuffix("twin") }?.notes == "new notes\n\nold notes")

        let lists = try context.fetch(FetchDescriptor<ListItem>())
        let goOutside = try #require(lists.first { $0.title == "Go outside" })
        #expect(goOutside.id == SyncIDs.goOutside)
        #expect(goOutside.updatedAt == StarterContent.untouched)
        #expect(lists.first { $0.title == "Oat milk" }?.id != SyncIDs.concertTickets)

        let link = try #require(try context.fetch(FetchDescriptor<CalendarLink>()).first)
        #expect(link.updatedAt == link.createdAt)
        let settings = try #require(try context.fetch(FetchDescriptor<Settings>()).first)
        #expect(settings.zip == "10001")
        // Chosen before sync: stamped once, at the migration (task 237 rework).
        #expect(settings.zipChangedAt != nil)
        #expect(try context.fetch(FetchDescriptor<StoreMigration>()).filter { $0.name == SyncRekey.onceName }.count == 1)
        #expect(try context.fetch(FetchDescriptor<SyncMark>()).isEmpty)
        #expect(try context.fetch(FetchDescriptor<SyncTombstone>()).isEmpty)
    }

    @Test func aStoreFromBeforeSyncIsReKeyedWithNothingOrphanedAndAgainChangesNothing() throws {
        defer { cleanUp() }
        try writeOldStore()
        let opened = try StarterContent.open(files)
        #expect(!opened.userStoreIsNew)
        try checkRekeyed(opened.container)
        // The feed model's prune at launch keeps every site item.
        _ = FeedModel(context: opened.container.mainContext)
        #expect(try ModelContext(opened.container).fetch(FetchDescriptor<FeedItem>()).count == 3)

        // Run again: the same, notes not doubled.
        let again = try StarterContent.open(files)
        try checkRekeyed(again.container)
    }

    /// The two stores do not save together: a stop after the cache's save
    /// and before the user store's leaves feed items on the new IDs and the
    /// sites on the old ones. The next run finishes it.
    @Test func aRunStoppedBetweenTheTwoStoresIsFinishedNextTime() throws {
        defer { cleanUp() }
        try writeOldStore()
        do {
            let opened = try LocalStore.open(files)
            let context = ModelContext(opened.container)
            for item in try context.fetch(FetchDescriptor<FeedItem>()) where item.origin == .site {
                item.siteID = item.siteID == oldStarterID ? SyncIDs.site(url: starterURL) : SyncIDs.site(url: lakesURL)
            }
            try context.save()
        }
        let opened = try StarterContent.open(files)
        let context = ModelContext(opened.container)
        let siteIDs = Set(try context.fetch(FetchDescriptor<Site>()).map(\.id))
        for item in try context.fetch(FetchDescriptor<FeedItem>()) where item.origin == .site {
            #expect(siteIDs.contains(item.siteID))
        }
    }

    /// A fresh install's starters already carry the fixed IDs and times.
    @Test func aFreshInstallSeedsTheFixedIDsAndTheUntouchedTime() throws {
        defer { cleanUp() }
        let opened = try StarterContent.open(files)
        #expect(opened.userStoreIsNew)
        let context = ModelContext(opened.container)
        let sites = try context.fetch(FetchDescriptor<Site>())
        #expect(Set(sites.map { SyncIDs.wire($0.id) }) == ["33135569-f738-51e2-ad02-13d7d404c7da", "2a34b5b7-d298-5506-ba16-0e8c2ae5e55d", "a0aed3e8-4a56-5709-a7ec-18e86bd84513"])
        #expect(sites.allSatisfy { $0.updatedAt == StarterContent.untouched })
        #expect(FeedStore(context: context).sites().map(\.title) == ["Hacker News", "Wired Science", "Ars Technica Space"])
        let lists = try context.fetch(FetchDescriptor<ListItem>())
        #expect(Set(lists.map(\.id)) == [SyncIDs.goOutside, SyncIDs.concertTickets])
        #expect(lists.allSatisfy { $0.updatedAt == StarterContent.untouched })
    }
}

/// The models as they were before task 237 added `updatedAt` to `Site` and
/// `CalendarLink` and the three change times to `Settings` (after task 238).
enum Task236Schema {
    @Model
    final class Site {
        var id: UUID
        var url: String
        var title: String
        var category: String
        var modeRaw: String
        var feedUrl: String?
        var createdAt: Date

        init(id: UUID, url: String, title: String, category: String, modeRaw: String, feedUrl: String?, createdAt: Date) {
            self.id = id
            self.url = url
            self.title = title
            self.category = category
            self.modeRaw = modeRaw
            self.feedUrl = feedUrl
            self.createdAt = createdAt
        }
    }

    @Model
    final class CalendarLink {
        var id: UUID
        var name: String
        var url: String
        var createdAt: Date

        init(id: UUID, name: String, url: String, createdAt: Date) {
            self.id = id
            self.name = name
            self.url = url
            self.createdAt = createdAt
        }
    }

    @Model
    final class Settings {
        var zip: String?
        var aiModeRaw: String?
        var aiProviderRaw: String?
        var aiInterestsText: String?
        var aiDailyCap: Int?
        var aiLastSentAt: Date?
        var aiKeyRefused: Bool?
        var aiLastProblemRaw: String?
        var voiceIdentifier: String?
        var hudHue: Double?
        var hudLightness: Double?
        var aiSharingConfirmed: Bool?
        var aiNextSearchAt: Date?
        var aiServerRefusalRaw: String?
        var aiInvalidRequestHold: Bool?

        init(zip: String? = nil) {
            self.zip = zip
        }
    }
}
