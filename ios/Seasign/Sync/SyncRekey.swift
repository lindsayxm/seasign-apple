import Foundation
import SwiftData

/// Brings a store written before task 237 in line with sync's IDs and times.
/// Runs on every launch (`StarterContent.open`), before any model reads the
/// store; on a store already in line it changes nothing.
///
/// EVERY LAUNCH (idempotent: an ID derived from an address is the same
/// every time):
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
///
/// ONCE PER STORE (task 237 rework; a `StoreMigration` row named `onceName`
/// is the done mark, saved in the same save as what it covers):
/// - A starter list item from task 218, which got a random ID, gets the fixed
///   starter ID when it is plainly the untouched starter: same list, same
///   title, not done, never changed (`updatedAt` equal to `createdAt`),
///   created at the very millisecond the seed put it (told by a starter
///   site still in the store, `pre237SeedTimes`; round 3: a line the person
///   typed later with that title is theirs), no row has the fixed ID yet,
///   and no deletion of the starter is waiting
///   (a store the first version of task 237 already ran on, where the
///   person deleted the starter and typed the line again). Its time becomes
///   `SyncTime.starter`. Done every launch before the rework, it took a line
///   the person typed after deleting the starter for the starter, and the
///   server's deletion of the starter then deleted it.
/// - A synced setting (zip, HUD hue, HUD lightness) with no change time
///   whose value differs from a fresh install's (zip `SkyStore.defaultZip`,
///   no colour) is stamped with `now`, so a choice made before sync beats a
///   fresh phone's defaults, which carry `SyncTime.starter`. A default value
///   keeps the starter time.
/// - Since task 247, ONCE more (`aiOnceName`, its own done mark, since stores
///   that already ran the first one need it too): the AI mode and the
///   interests, synced from this build, are stamped the same way when they
///   have no change time and differ from a fresh install's (Let AI Search;
///   any interests text that is not empty), so a choice made before they
///   synced beats a new phone's defaults instead of being overwritten by
///   them (both would carry the starter time, and the first to push wins).
///
/// Safe to stop at any point and to run again. The two stores are separate
/// SQLite files and one save is not atomic across them, so the cache rows
/// are moved and saved first, then the user rows (with the one-time parts
/// and their done mark): a stop between the two leaves cached items
/// pointing at the new site IDs, and the next run maps the old IDs again to
/// the same new ones and does the one-time parts then. A save that fails is
/// rolled back and tried again at the next launch; cached feed items that
/// end up pointing at no site are only a cache, pruned and fetched again.
@MainActor
enum SyncRekey {
    static func run(_ context: ModelContext, now: Date = Date()) {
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

        // 3. Once per store, saved with its done mark.
        let name = onceName
        let done = ((try? context.fetchCount(FetchDescriptor<StoreMigration>(predicate: #Predicate { $0.name == name }))) ?? 0) > 0
        if !done {
            let pendingStarterDeletions = Set(
                ((try? context.fetch(FetchDescriptor<SyncTombstone>())) ?? []).filter { $0.table == SyncTable.listItems.rawValue }.map(\.rowID)
            )
            let seedTimes = pre237SeedTimes(sites)
            for (index, starter) in StarterContent.listItems.enumerated()
            where !lists.contains(where: { $0.id == starter.id }) && !pendingStarterDeletions.contains(SyncIDs.wire(starter.id)) {
                // Where the seed before task 237 put this starter.
                let offset = 0.001 * Double(StarterContent.sites.count + index)
                if let row = lists.first(where: { row in
                    row.kindRaw == starter.kind.rawValue && row.title == starter.title && !row.isDone && row.updatedAt == row.createdAt
                        && seedTimes.contains { abs(row.createdAt.timeIntervalSince($0.addingTimeInterval(offset))) < 0.0005 }
                }) {
                    row.id = starter.id
                    row.updatedAt = StarterContent.untouched
                }
            }
            // No settings row yet (a new store): nothing was chosen; the one
            // the app makes on first read carries the defaults.
            if let settings = (try? context.fetch(FetchDescriptor<Settings>()))?.first {
                stampChosenSettings(settings, now: now)
            }
            context.insert(StoreMigration(name: onceName, doneAt: now))
            userChanged = true
        }

        // 4. Once per store (task 247), saved with its own done mark.
        let aiName = aiOnceName
        let aiDone = ((try? context.fetchCount(FetchDescriptor<StoreMigration>(predicate: #Predicate { $0.name == aiName }))) ?? 0) > 0
        if !aiDone {
            if let settings = (try? context.fetch(FetchDescriptor<Settings>()))?.first {
                stampChosenAISettings(settings, now: now)
            }
            context.insert(StoreMigration(name: aiOnceName, doneAt: now))
            userChanged = true
        }

        if userChanged { _ = save(context) }
    }

    /// When the seed before task 237 may have run, told by each starter site
    /// still in the store: that seed stamped the three sites at its time,
    /// +1 ms and +2 ms, then the two list items at +3 ms and +4 ms. Empty
    /// when no starter site is left: the time cannot be told, and nothing
    /// is re-keyed.
    private static func pre237SeedTimes(_ sites: [Site]) -> [Date] {
        StarterContent.sites.enumerated().flatMap { index, starter in
            sites.filter { $0.url == starter.url }.map { $0.createdAt.addingTimeInterval(-0.001 * Double(index)) }
        }
    }

    /// The done mark of the one-time parts (`StoreMigration.name`).
    static let onceName = "sync-237-once"

    /// The done mark of the AI settings' one-time stamp (task 247).
    static let aiOnceName = "sync-247-ai-once"

    /// The AI mode and the interests chosen before they synced (no change
    /// time, not a fresh install's value) take `SyncTime.starter` + 1 ms as
    /// their change time (task 241 item (g), from task 247's review): later
    /// than a fresh phone's defaults, earlier than any real edit made on
    /// another phone, so an old choice never overwrites a newer one. `now`
    /// is not used (kept for the caller's shape).
    static func stampChosenAISettings(_ settings: Settings, now: Date) {
        let stamp = SyncTime.date(SyncTime.starter + 1)
        if settings.aiModeChangedAt == nil, settings.aiModeRaw == AIMode.aiSearch.rawValue { settings.aiModeChangedAt = stamp }
        if settings.aiInterestsChangedAt == nil, !(settings.aiInterestsText ?? "").isEmpty { settings.aiInterestsChangedAt = stamp }
    }

    /// A setting chosen before sync (no change time, not a fresh install's
    /// value) takes `now` as its change time.
    static func stampChosenSettings(_ settings: Settings, now: Date) {
        if settings.zipChangedAt == nil, settings.zip != SkyStore.defaultZip { settings.zipChangedAt = now }
        if settings.hudHueChangedAt == nil, settings.hudHue != nil { settings.hudHueChangedAt = now }
        if settings.hudLightnessChangedAt == nil, settings.hudLightness != nil { settings.hudLightnessChangedAt = now }
    }

    /// The notes kept when two saved rows become one: `other` added after
    /// a blank line, unless one text already holds the other (task 237
    /// rework round 3), compared without the characters the server's rule
    /// strips (its copy of a note lacks them): `kept` when it holds `other`,
    /// `other` when it holds `kept`. "Holds" means equal, or as a run of
    /// whole paragraphs (`SyncNotes.holds`, task 242 review ruling 3):
    /// never a text inside a word or a line, so a short note is never
    /// absorbed into a longer one that happens to contain its letters.
    static func mergedNotes(kept: String, other: String) -> String {
        guard !SyncNotes.paragraphs(other).isEmpty else { return kept }
        if SyncNotes.paragraphs(kept).isEmpty { return other }
        if SyncNotes.holds(kept, other) { return kept }
        if SyncNotes.holds(other, kept) { return other }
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
