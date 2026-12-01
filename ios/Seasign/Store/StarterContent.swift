import Foundation
import SwiftData

/// What a fresh install starts with (task 218, from the plan of 2026-11-24,
/// phase A items 4 and 5; the app is free since
/// `plans/2026-12-01-free-app-own-ai-key.md`):
/// three followed sites and one item on each list, so a new person sees
/// headlines and what the lists are for, and since task 250 three Listen
/// links. For everyone: the sites are plain
/// followed sites (list refresh through `POST /v1/feed`, no AI and nothing
/// that costs money), and nothing here touches AI search.
///
/// Written once, when the user store is first created on disk
/// (`LocalStore.Opened.userStoreIsNew`: the file did not exist before this
/// launch opened it), like the default zip. Never again: a store that
/// already exists, even one with no sites and empty lists, is an install
/// from before this build or one where the person removed them, and is left
/// as it is. Stores in memory (tests, the DEBUG samples) are never seeded.
/// If the app stops between creating the file and saving the seeds, that
/// install simply starts empty: the safe side.
@MainActor
enum StarterContent {
    /// A site as `POST /v1/sites/resolve` gives it for the page address
    /// (address, mode, feed), with the user's own name for it as the title
    /// (resolve's page titles read badly and are cut off in Settings) and
    /// the category the person would type.
    struct StarterSite: Sendable, Equatable {
        /// The page address in resolve's normal form.
        var url: String
        /// The user's name for the site (the plan's wording).
        var title: String
        var category: String
        /// Feed mode always; the feed the API reads.
        var feedUrl: String
    }

    /// Checked through local `wrangler dev` on 2026-11-24: resolve gives
    /// Hacker News and Ars Technica Space feed mode with these feeds; Wired's
    /// science page has no feed of its own (links mode, no dates), so it is
    /// followed in feed mode with Wired's science feed, which answers with
    /// dated items (the plan's decision). `/v1/feed` returned 30, 16 and 13
    /// items for the three.
    static let sites: [StarterSite] = [
        StarterSite(
            url: "https://news.ycombinator.com/",
            title: "Hacker News",
            category: "Tech",
            feedUrl: "https://news.ycombinator.com/rss"
        ),
        StarterSite(
            url: "https://www.wired.com/category/science/",
            title: "Wired Science",
            category: "Science",
            feedUrl: "https://www.wired.com/feed/category/science/latest/rss"
        ),
        StarterSite(
            url: "https://arstechnica.com/space/",
            title: "Ars Technica Space",
            category: "Space",
            feedUrl: "https://arstechnica.com/space/feed/"
        ),
    ]

    /// The user's examples: one thing to do, one to get, with the fixed IDs
    /// every install gives them (task 237, `SyncIDs`), so two phones signing
    /// in to one account hold one of each.
    static let listItems: [(id: UUID, kind: ListKind, title: String)] = [
        (SyncIDs.goOutside, .todo, "Go outside"),
        (SyncIDs.concertTickets, .get, "Concert tickets"),
    ]

    /// Listen's starter rows (task 250; the user's list of 2026-11-30, in
    /// this order): a podcast, a YouTube channel and a YouTube Music
    /// playlist, stored in resolve's canonical forms with the names the
    /// user gave, so the screen shows them before the first refresh. Plain
    /// links read by `POST /v1/listen/feed` (no account, no AI).
    static let listenLinks: [(kind: ListenKind, canonical: String, opensIn: ListenOpensIn?, name: String)] = [
        (.podcast, "https://feeds.simplecast.com/4T39_jAj", nil, "StarTalk with Neil deGrasse Tyson"),
        (.youtubeChannel, "UCGq-a57w-aPwyi3pW7XLiHw", nil, "The Diary Of A CEO"),
        (.youtubePlaylist, "PLSGWp60h5B1Y", .youtubeMusic, "lindsay.making"),
    ]

    /// Opens the stores (`LocalStore.open`) and, only when the user store was
    /// created by this open, writes the starter content into it. The app's
    /// one way of opening its stores.
    /// Then, on every launch, sync's launch migration (`SyncRekey`, task 237;
    /// its one-time parts run once per store), before any model reads the
    /// store.
    static func open(_ files: LocalStore.Files = .standard, now: Date = Date()) throws(LocalStore.UserStoreUnreadable) -> LocalStore.Opened {
        let opened = try LocalStore.open(files)
        if opened.userStoreIsNew {
            seed(ModelContext(opened.container), now: now)
        }
        SyncRekey.run(ModelContext(opened.container), now: now)
        return opened
    }

    /// When an untouched starter row was changed, for sync (task 237):
    /// `SyncTime.starter`, so any real change on any phone beats a second
    /// phone's fresh seed.
    static var untouched: Date { SyncTime.date(SyncTime.starter) }

    /// Inserts the sites and items with one save; on failure nothing is kept.
    /// Each row is added a millisecond after `SyncTime.starter` plus its
    /// place, so the sites and items keep this order (both are sorted by
    /// when they were added) and every install gives them the same times;
    /// each is last changed at `SyncTime.starter`. `now` is not used since
    /// task 237 (kept so callers need not change).
    static func seed(_ context: ModelContext, now: Date) {
        var index = 0
        func next() -> Date {
            defer { index += 1 }
            return SyncTime.date(SyncTime.starter + index)
        }
        for site in sites {
            context.insert(Site(
                url: site.url,
                title: site.title,
                category: site.category,
                mode: .feed,
                feedUrl: site.feedUrl,
                createdAt: next(),
                updatedAt: untouched
            ))
        }
        for item in listItems {
            let row = ListItem(id: item.id, kind: item.kind, title: item.title, createdAt: next())
            row.updatedAt = untouched
            context.insert(row)
        }
        // After the sites and list items, so their times stay as before.
        for link in listenLinks {
            context.insert(ListenLink(
                kind: link.kind, canonical: link.canonical, opensIn: link.opensIn,
                name: link.name, createdAt: next(), updatedAt: untouched
            ))
        }
        do {
            try context.save()
        } catch {
            context.rollback()
        }
    }
}
