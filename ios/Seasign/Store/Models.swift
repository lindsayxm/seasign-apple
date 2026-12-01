import Foundation
import SwiftData

/// The user's settings. There is one row; `SkyStore.settings()` creates it on
/// first use.
///
/// Every field added after the first release is optional, with nil meaning
/// the default, so a store written by an earlier build opens by lightweight
/// migration with nothing lost (`LocalStoreTests`). No field is ever
/// removed or retyped: the ones marked "no longer used" are kept so older
/// stores open unchanged, and nothing reads or writes them.
@Model
final class Settings {
    /// The 5-digit US zip the Today scene follows. A fresh install starts with
    /// `SkyStore.defaultZip`; nil only after the user removes it.
    var zip: String?
    /// An `AIMode` raw value; nil is Use My List.
    var aiModeRaw: String?
    /// No longer used (task 230: no choice of provider). Was the provider
    /// the person's own key was for.
    var aiProviderRaw: String?
    /// The interests exactly as typed; `InterestList.parse` reads them.
    var aiInterestsText: String?
    /// No longer used (task 230: the server allows one search a day). Was
    /// the phone's own daily cap.
    var aiDailyCap: Int?
    /// No longer used (task 230). Was when the last search was sent, for the
    /// phone's own spacing.
    var aiLastSentAt: Date?
    /// No longer used (task 230: no key of the person's own). Was set after
    /// the provider refused that key.
    var aiKeyRefused: Bool?
    /// An `AISearchProblem` raw value: how the last search went wrong.
    var aiLastProblemRaw: String?
    /// The `AVSpeechSynthesisVoice.identifier` the confirm popup reads aloud
    /// in (task 172); nil is the system default. A voice no longer installed
    /// also reads as the default (`VoiceChoice.resolve`).
    var voiceIdentifier: String?
    /// The HUD accent's hue in degrees, from the Settings colour picker
    /// (design v12); nil is the default orange-red. `HUDAccent.rgb(hue:)` turns it
    /// into the colour.
    var hudHue: Double?
    /// How far the HUD accent is mixed toward white, from the Settings
    /// colour picker (task 206): nil or 0 is the colour of `hudHue`, 1 is
    /// white. Read through `HUDAccent.clampedLightness`, which holds it to
    /// 0...1; `HUDAccent.rgb(hue:lightness:)` turns both into the colour.
    var hudLightness: Double?
    /// True once the person confirmed that AI search sends their interests
    /// to Anthropic (task 230; asked the first time AI search is turned on).
    /// nil or false: not confirmed, and nothing is ever sent.
    var aiSharingConfirmed: Bool?
    /// When the next automatic AI search may be sent (task 238): the next
    /// UTC midnight after an answered search, or a wait the server gave
    /// (429 `Retry-After`, a timed-out search). Kept so a relaunch asks
    /// nothing; read back only when it is in the future and at most
    /// `AISearchModel.longestStoredWait` ahead. nil: no wait.
    var aiNextSearchAt: Date?
    /// An `AISearchProblem` raw value when the server refused AI search for
    /// this account (403 `subscription_required` / `ai_plan_required`) and
    /// nothing has cleared it yet (a 200, or a subscription read that is not
    /// the AI tier; task 238). nil: no refusal.
    var aiServerRefusalRaw: String?
    /// True after a 400 `invalid_request` until the interests change or a
    /// search succeeds (task 238): no automatic search meanwhile.
    var aiInvalidRequestHold: Bool?
    /// When the person last changed the zip, the HUD hue and the HUD
    /// lightness on this phone (or the time sync took from the server), for
    /// sync's merge rule, one per setting (task 237). Nil: never changed,
    /// which syncs as `SyncTime.starter`, so a fresh install's default never
    /// beats a choice made on another phone.
    var zipChangedAt: Date?
    var hudHueChangedAt: Date?
    var hudLightnessChangedAt: Date?
    /// When the AI mode and the interests last changed on this phone (the
    /// person's choice, through `AISearchModel.store(mode:)` and
    /// `setInterests`) or the time sync took from the server (task 247).
    /// Nil: never changed, which syncs as `SyncTime.starter`. The one-time
    /// confirmation (`aiSharingConfirmed`) has none: it is asked on each
    /// phone and never synced.
    var aiModeChangedAt: Date?
    var aiInterestsChangedAt: Date?

    init(zip: String? = nil) {
        self.zip = zip
    }
}

/// A one-time launch migration that has run on this store (task 237
/// rework): one row per migration, by `name`, never deleted, so its
/// one-time parts never run twice. User store, saved in the same save as
/// what the migration changed.
@Model
final class StoreMigration {
    /// Which migration (`SyncRekey.onceName`).
    var name: String
    /// When it ran.
    var doneAt: Date

    init(name: String, doneAt: Date) {
        self.name = name
        self.doneAt = doneAt
    }
}

/// No longer used (task 230: the server counts the one search a day; task
/// 238 keeps the server's wait in `Settings.aiNextSearchAt` instead). Was
/// how many AI searches the phone sent on one local calendar day. Kept in the
/// schema so stores written by earlier builds open unchanged; nothing reads
/// or writes it.
@Model
final class SearchCount {
    /// "2026-11-16".
    var day: String
    var count: Int

    init(day: String, count: Int) {
        self.day = day
        self.count = count
    }
}

/// The last `GET /v1/sky` response for the user's zip, so Today can draw at
/// launch before the network answers. At most one row is kept.
@Model
final class CachedSky {
    var zip: String
    /// A JSON-encoded `SkySnapshot`.
    var payload: Data
    var fetchedAt: Date

    init(zip: String, payload: Data, fetchedAt: Date) {
        self.zip = zip
        self.payload = payload
        self.fetchedAt = fetchedAt
    }
}

/// The last `POST /v1/calendar/events` response, so Today can show events at
/// launch before the network answers. At most one row is kept. It holds no
/// calendar link: events are tied to `CalendarLink.id`.
@Model
final class CachedEvents {
    /// A JSON-encoded `EventsSnapshot`.
    var payload: Data
    var fetchedAt: Date

    init(payload: Data, fetchedAt: Date) {
        self.payload = payload
        self.fetchedAt = fetchedAt
    }
}

/// The SwiftData models of the app, in one place for the container and tests.
///
/// They are kept in two store files (see `LocalStore`), split by what losing
/// them would mean. A new model goes into `cacheModels` only if everything in
/// it can be fetched again; anything the user typed belongs in `userModels`.
enum SeasignSchema {
    /// What the user entered: settings, the Do/Get lists, the calendar links,
    /// the followed sites, the saved articles with their notes, the day's AI
    /// search count, the Google connection state with the chosen Google
    /// calendars (deleted only when the user disconnects Google), sync's
    /// bookkeeping (task 237: marks, pending deletions and the account they
    /// belong to), the done marks
    /// of one-time launch migrations and the Listen links (task 250). Never deleted by the app otherwise.
    static let userModels: [any PersistentModel.Type] = [
        Settings.self, ListItem.self, CalendarLink.self, Site.self, SavedItem.self, SearchCount.self,
        GoogleAccount.self, GoogleCalendarChoice.self, SyncMark.self, SyncTombstone.self, StoreMigration.self,
        SyncOwner.self, ListenLink.self,
    ]
    /// Copies of what the API returned. Safe to throw away.
    static let cacheModels: [any PersistentModel.Type] = [
        CachedSky.self, CachedEvents.self, FeedItem.self, CachedFeedState.self, CachedGoogleEvents.self,
        GoogleWatchRecord.self, CachedListenState.self,
    ]
    static let models: [any PersistentModel.Type] = userModels + cacheModels

    /// A container that lives only in memory, for tests and previews.
    /// The stores on disk are opened by `LocalStore.open`.
    static func inMemoryContainer() throws -> ModelContainer {
        // Each in-memory store gets its own name so that containers never share one.
        let id = UUID().uuidString
        return try ModelContainer(
            for: Schema(models),
            configurations: [
                ModelConfiguration("user-\(id)", schema: Schema(userModels), isStoredInMemoryOnly: true),
                ModelConfiguration("cache-\(id)", schema: Schema(cacheModels), isStoredInMemoryOnly: true),
            ]
        )
    }
}
