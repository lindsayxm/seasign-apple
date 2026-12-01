import Foundation
import SwiftData

/// What a Listen link is, as `POST /v1/listen/resolve` answers it. The raw
/// values are the API's.
enum ListenKind: String, Codable, Sendable, CaseIterable {
    /// The canonical form is the channel ID (`UC` and 22 characters).
    case youtubeChannel = "youtube_channel"
    /// The canonical form is the playlist ID.
    case youtubePlaylist = "youtube_playlist"
    /// The canonical form is the feed's https address.
    case podcast
}

/// Where a playlist opens (playlists only; the API's raw values). Not part
/// of the link's identity.
enum ListenOpensIn: String, Codable, Sendable {
    case youtube
    case youtubeMusic = "youtube_music"
}

/// A YouTube channel, a YouTube (Music) playlist or a podcast feed the person
/// added in Settings › Listen (task 250, plan `plans/2026-11-30-listen.md`).
/// Lives in the user store. Synced through `/v1/sync/listen-links` (task
/// 252, the API's task 249) like a followed site: `SyncLocal` pushes kind,
/// canonical form, opensIn (playlists only) and the name (trimmed in the
/// pushed copy); a removal leaves a tombstone (`ListenStore.delete`).
///
/// `name` is resolve's answer (the channel's name, the playlist owner's or
/// the podcast's title; a starter row's is the user's own wording) and is
/// untrusted text: shown only through `Text(verbatim:)`.
@Model
final class ListenLink {
    /// The UUIDv5 of `canonical` in the sync namespace (`SyncIDs.v5`), as
    /// the server's sync collection requires, so one link added on two
    /// phones is one row.
    var id: UUID
    /// A `ListenKind` raw value; read it through `kind`.
    var kindRaw: String
    /// As resolve answered it: the channel ID, the playlist ID or the feed's
    /// https address. Sent to `POST /v1/listen/feed`.
    var canonical: String
    /// A `ListenOpensIn` raw value for a playlist; nil otherwise (and nil
    /// for a playlist means YouTube).
    var opensInRaw: String?
    /// The name shown before " - " on the row.
    var name: String
    var createdAt: Date
    /// When it was added or last changed (sync's merge rule; a starter's
    /// is `SyncTime.starter`).
    var updatedAt: Date

    var kind: ListenKind {
        ListenKind(rawValue: kindRaw) ?? .podcast
    }

    var opensIn: ListenOpensIn? {
        opensInRaw.flatMap(ListenOpensIn.init(rawValue:))
    }

    /// `updatedAt` nil is `createdAt`. `opensIn` is kept for a playlist only.
    init(kind: ListenKind, canonical: String, opensIn: ListenOpensIn?, name: String, createdAt: Date, updatedAt: Date? = nil) {
        self.id = ListenLink.id(canonical: canonical)
        self.kindRaw = kind.rawValue
        self.canonical = canonical
        self.opensInRaw = kind == .youtubePlaylist ? opensIn?.rawValue : nil
        self.name = name
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
    }

    /// The row ID of a link: the UUIDv5 of its canonical form, bare (as the
    /// API's sync collection derives it; task 249's vectors).
    static func id(canonical: String) -> UUID {
        SyncIDs.v5(canonical)
    }

    /// The link as `POST /v1/listen/feed` takes it.
    var request: ListenRequest {
        ListenRequest(kind: kind, canonical: canonical, opensIn: opensIn)
    }
}

/// The last `POST /v1/listen/feed` rows and how each link went, so Listen
/// shows rows at once before the network answers. One row, keyed by link
/// ID; the links themselves stay in the user store. Cache store: all of it
/// can be fetched again.
@Model
final class CachedListenState {
    /// A JSON-encoded `ListenState`.
    var payload: Data
    var fetchedAt: Date

    init(payload: Data, fetchedAt: Date) {
        self.payload = payload
        self.fetchedAt = fetchedAt
    }
}
