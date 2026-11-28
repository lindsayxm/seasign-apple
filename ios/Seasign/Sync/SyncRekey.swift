import Foundation
import SwiftData

/// Brings a store written before task 237 in line with sync's IDs and times.
/// Runs on every launch (`StarterContent.open`), before any model reads the
/// store; on a store already in line it changes nothing.
///
/// - Every site gets the UUIDv5 of its page address as its ID, and every
///   saved article the UUIDv5 of its link (`SyncIDs`). What points at a
///   site's ID moves with it: each cached feed item's `siteID` and the
///   cached feed state's per-site statuses. Nothing points at a saved
///   article's ID outside memory (Saved's drafts live only while the app
///   runs, and this runs before Saved is made).
/// - Two rows that come to the same ID (one page followed twice, one article
///   saved twice: never expected, since the app looks the address up before
///   adding) become one: the one changed last is kept. For saved articles,
///   notes are never lost: when the other row's notes are not empty and not
///   already part of the kept row's, they are added after the kept row's
///   notes, separated by a blank line. Feed items of a site that goes follow
///   the kept site.
/// - A site or calendar link with no `updatedAt` (stores from before task
///   237) gets one: a starter site exactly as seeded is untouched
///   (`SyncTime.starter`), anything else its `createdAt`.
/// - A starter list item from task 218, which got a random ID, gets the fixed
///   starter ID when it is plainly the untouched starter: same list, same
///   title, not done, never changed (`updatedAt` equal to `createdAt`), and
///   no row has the fixed ID yet. Its time becomes `SyncTime.starter`.
///
/// Safe to stop at any point and to run again. The two stores are separate
/// SQLite files and one save is not atomic across them, so the cache rows
/// are moved and saved first, then the user rows: a stop between the two
/// leaves cached items pointing at the new site IDs, and the next run maps
/// the old IDs again to the same new ones (an ID derived from its address
/// is the same every time). A save that fails is rolled back and tried
/// again at the next launch; cached feed items that end up pointing at no
/// site are only a cache, pruned and fetched again.
@MainActor
enum SyncRekey {
    static func run(_ context: ModelContext) {
        let sites = (try? context.fetch(FetchDescriptor<Site>())) ?? []
        let saved = (try? context.fetch(FetchDescriptor<SavedItem>())) ?? []
        let lists = (try? context.fetch(FetchDescriptor<ListItem>())) ?? []
        let links = (try? context.fetch(FetchDescriptor<CalendarLink>())) ?? []

        // Sites: old ID to new ID, and which rows go.
        var siteMap: [UUID: UUID] = [:]
        var keptSite: [UUID: Site] = [:]
        var siteLosers: [Site] = []
        for site in sites.sorted(by: { changed($0) > changed($1) }) {
            let target = SyncIDs.site(url: site.url)
            if site.id != target { siteMap[site.id] = target }
            if keptSite[target] == nil {
                keptSite[target] = site
            } else {
                siteMap[site.id] = target
                siteLosers.append(site)
            }
        }

        // 1. The cache store first: feed items and statuses follow the new IDs.
        if !siteMap.isEmpty {
            var cacheChanged = false
            for item in (try? context.fetch(FetchDescriptor<FeedItem>())) ?? [] {
                if let target = siteMap[item.siteID] {
                    item.siteID = target
                    cacheChanged = true
                }
            }
            for row in (try? context.fetch(FetchDescriptor<CachedFeedState>())) ?? [] {
                guard var state = try? JSONDecoder().decode(FeedState.self, from: row.payload) else { continue }
                var seen = Set<UUID>()
                var statuses: [FeedState.Entry] = []
                for var entry in state.statuses {
                    entry.site = siteMap[entry.site] ?? entry.site
                    if seen.insert(entry.site).inserted { statuses.append(entry) }
                }
                guard statuses != state.statuses else { continue }
                state.statuses = statuses
                if let payload = try? JSONEncoder().encode(state) {
                    row.payload = payload
                    cacheChanged = true
                }
            }
            if cacheChanged, !save(context) { return }
        }

        // 2. The user store.
        var userChanged = false
        for loser in siteLosers {
            context.delete(loser)
            userChanged = true
        }
        for (target, site) in keptSite where site.id != target {
            site.id = target
            userChanged = true
        }
        for site in sites where !siteLosers.contains(where: { $0 === site }) && site.updatedAt == nil {
            site.updatedAt = isUntouchedStarter(site) ? StarterContent.untouched : site.createdAt
            userChanged = true
        }
        for link in links where link.updatedAt == nil {
            link.updatedAt = link.createdAt
            userChanged = true
        }

        var keptSaved: [UUID: SavedItem] = [:]
        for item in saved.sorted(by: { ($0.updatedAt, $0.savedAt) > ($1.updatedAt, $1.savedAt) }) {
            let target = SyncIDs.saved(link: item.link)
            if let kept = keptSaved[target] {
                kept.notes = mergedNotes(kept: kept.notes, other: item.notes)
                context.delete(item)
                userChanged = true
            } else {
                keptSaved[target] = item
            }
        }
        for (target, item) in keptSaved where item.id != target {
            item.id = target
            userChanged = true
        }

        for starter in StarterContent.listItems where !lists.contains(where: { $0.id == starter.id }) {
            if let row = lists.first(where: {
                $0.kindRaw == starter.kind.rawValue && $0.title == starter.title && !$0.isDone && $0.updatedAt == $0.createdAt
            }) {
                row.id = starter.id
                row.updatedAt = StarterContent.untouched
                userChanged = true
            }
        }

        if userChanged { _ = save(context) }
    }

    /// The notes kept when two saved rows become one.
    static func mergedNotes(kept: String, other: String) -> String {
        let extra = other.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !extra.isEmpty, !kept.contains(other), !kept.contains(extra) else { return kept }
        if kept.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return other }
        return kept + "\n\n" + other
    }

    private static func changed(_ site: Site) -> Date {
        site.updatedAt ?? site.createdAt
    }

    private static func isUntouchedStarter(_ site: Site) -> Bool {
        StarterContent.sites.contains {
            $0.url == site.url && $0.title == site.title && $0.category == site.category
                && site.modeRaw == SiteMode.feed.rawValue && $0.feedUrl == site.feedUrl
        }
    }

    private static func save(_ context: ModelContext) -> Bool {
        do {
            try context.save()
            return true
        } catch {
            context.rollback()
            return false
        }
    }
}
