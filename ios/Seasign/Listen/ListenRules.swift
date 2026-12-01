import Foundation

// Pure rules for Listen (task 250): the row text, what a tap does, the
// cached state, the problems and every line a person sees. Nothing here
// reads the store, the network or the audio system.

/// One link as `POST /v1/listen/feed` takes it.
struct ListenRequest: Equatable, Sendable {
    var kind: ListenKind
    var canonical: String
    var opensIn: ListenOpensIn?
}

/// A link as the screens see it: plain values, never a SwiftData row (a
/// removal deletes the row while a view may still hold its values).
struct ListenEntry: Equatable, Sendable, Identifiable {
    var id: UUID
    var kind: ListenKind
    var canonical: String
    var opensIn: ListenOpensIn?
    var name: String
    var createdAt: Date

    init(id: UUID, kind: ListenKind, canonical: String, opensIn: ListenOpensIn?, name: String, createdAt: Date) {
        self.id = id
        self.kind = kind
        self.canonical = canonical
        self.opensIn = opensIn
        self.name = name
        self.createdAt = createdAt
    }

    init(_ link: ListenLink) {
        self.init(
            id: link.id, kind: link.kind, canonical: link.canonical,
            opensIn: link.opensIn, name: link.name, createdAt: link.createdAt
        )
    }

    var request: ListenRequest {
        ListenRequest(kind: kind, canonical: canonical, opensIn: opensIn)
    }

    /// A playlist pasted from music.youtube.com opens there.
    var opensInMusic: Bool {
        kind == .youtubePlaylist && opensIn == .youtubeMusic
    }
}

/// One row as the API answered it for a link, cleaned on the way in
/// (`ListenRow.init(answer:)`) and plain text from then on.
struct ListenRow: Codable, Equatable, Sendable {
    /// The channel's name, the playlist owner's or the podcast's title.
    var name: String
    /// The newest regular video, the playlist's name or the newest episode.
    var title: String?
    /// What a tap opens (https only).
    var url: String?
    var published: Date?
    /// A channel whose list of regular videos failed, so the newest video
    /// may be a Short (`videos: "all"`).
    var mayBeShort: Bool
    /// Podcast: the newest episode's audio (https only).
    var audioUrl: String?
    /// Podcast: the episode has audio the API left out (not https, a
    /// private host, not audio).
    var audioLeftOut: Bool
    var durationSeconds: Int?

    init(
        name: String, title: String?, url: String?, published: Date? = nil, mayBeShort: Bool = false,
        audioUrl: String? = nil, audioLeftOut: Bool = false, durationSeconds: Int? = nil
    ) {
        self.name = name
        self.title = title
        self.url = url
        self.published = published
        self.mayBeShort = mayBeShort
        self.audioUrl = audioUrl
        self.audioLeftOut = audioLeftOut
        self.durationSeconds = durationSeconds
    }

    /// Longest name and title kept (the API's own caps).
    static let nameLimit = 120
    static let titleLimit = 300

    /// The answer's fields made safe to keep: text through `SiteText.clean`
    /// (third-party text), addresses kept only when https, a duration only
    /// when it is a sane number of seconds.
    init(answer: ListenAnswer.Row) {
        name = SiteText.clean(answer.name, limit: Self.nameLimit)
        title = answer.title.map { SiteText.clean($0, limit: Self.titleLimit) }.flatMap { $0.isEmpty ? nil : $0 }
        url = answer.url.flatMap { ArticleLink.url($0) != nil ? $0 : nil }
        published = answer.published
        mayBeShort = answer.videos == .all
        audioUrl = answer.audioUrl.flatMap { ArticleLink.url($0) != nil ? $0 : nil }
        audioLeftOut = answer.audioLeftOut ?? false
        durationSeconds = answer.durationSeconds.flatMap { (1...360_000).contains($0) ? $0 : nil }
    }
}

/// Why the API could not read a link (its fixed codes).
enum ListenLinkProblem: String, Codable, Sendable, CaseIterable {
    case invalidURL = "invalid_url"
    case blockedHost = "blocked_host"
    case unsupportedLink = "unsupported_link"
    case notFound = "not_found"
    case fetchFailed = "fetch_failed"
    case timeout
    case tooLarge = "too_large"
    case notFeed = "not_feed"

    /// Under a link in Settings and in place of the reason when adding.
    var message: String {
        switch self {
        case .invalidURL: ListenWords.invalidURL
        case .blockedHost: ListenWords.blockedHost
        case .unsupportedLink: ListenWords.unsupportedLink
        case .notFound: ListenWords.notFound
        case .fetchFailed: ListenWords.fetchFailed
        case .timeout: ListenWords.timeout
        case .tooLarge: ListenWords.tooLarge
        case .notFeed: ListenWords.notFeed
        }
    }
}

/// What Listen knows from the last answers: each link's row and problem,
/// and when the last full refresh landed. Kept as JSON in the cache store
/// (`CachedListenState`).
struct ListenState: Codable, Equatable, Sendable {
    struct Status: Codable, Equatable, Sendable {
        var problem: ListenLinkProblem?
        var checkedAt: Date
    }

    var rows: [UUID: ListenRow] = [:]
    var statuses: [UUID: Status] = [:]
    /// When the last full refresh was answered.
    var refreshedAt: Date?
    /// The last full refresh failed as a whole (no answer, a 400, a 500 or
    /// a 429): the screen says the rows are the last ones read.
    var lastRefreshFailed = false

    /// Only what belongs to `links`.
    func keeping(links: Set<UUID>) -> ListenState {
        var copy = self
        copy.rows = rows.filter { links.contains($0.key) }
        copy.statuses = statuses.filter { links.contains($0.key) }
        return copy
    }

    /// Whether every link in `links` has been read at least once.
    func hasRead(_ links: [UUID]) -> Bool {
        links.allSatisfy { statuses[$0] != nil }
    }
}

/// The row text: "name - title" with a plain hyphen between spaces; the name
/// alone when there is no title yet (the user's format, 2026-11-30).
enum ListenRowText {
    static func text(name: String, title: String?) -> String {
        guard let title, !title.isEmpty else { return name }
        return name + " - " + title
    }

    /// What VoiceOver reads: "name, title".
    static func accessibility(name: String, title: String?) -> String {
        guard let title, !title.isEmpty else { return name }
        return name + ", " + title
    }
}

/// A podcast episode the player can load: plain values copied from a row,
/// so a refresh that finds a newer episode never changes what is playing.
struct ListenEpisode: Equatable, Sendable {
    var linkID: UUID
    /// The podcast's name, shown as the artist on the lock screen.
    var show: String
    var title: String
    var audioURL: URL
    var durationSeconds: Int?
}

/// What a tap on a Listen row does.
enum ListenTap: Equatable, Sendable {
    /// Play this episode in the app.
    case play(ListenEpisode)
    /// Open this address (YouTube, YouTube Music, or an episode's page).
    case open(URL, ListenDestination)
    /// Nothing yet (a podcast not read, or one with no audio and no page).
    case nothing
}

/// Where an opened row goes, for the VoiceOver hint.
enum ListenDestination: Equatable, Sendable {
    case youtube
    case youtubeMusic
    case page
}

enum ListenTapRule {
    /// The hosts a YouTube row may open. The API builds every YouTube
    /// address from checked IDs on these; anything else falls back to the
    /// address built here.
    static let youtubeHosts: Set<String> = ["www.youtube.com", "youtube.com", "m.youtube.com", "music.youtube.com"]

    static func tap(_ entry: ListenEntry, row: ListenRow?) -> ListenTap {
        switch entry.kind {
        case .podcast:
            if let row, let audio = row.audioUrl.flatMap(ArticleLink.url) {
                let title = row.title ?? ""
                return .play(ListenEpisode(
                    linkID: entry.id, show: entry.name,
                    title: title.isEmpty ? entry.name : title,
                    audioURL: audio, durationSeconds: row.durationSeconds
                ))
            }
            if let page = row?.url.flatMap(ArticleLink.url) { return .open(page, .page) }
            return .nothing
        case .youtubeChannel, .youtubePlaylist:
            let destination: ListenDestination = entry.opensInMusic ? .youtubeMusic : .youtube
            if let url = row?.url.flatMap(ArticleLink.url), let host = url.host()?.lowercased(),
               youtubeHosts.contains(host) {
                return .open(url, destination)
            }
            if let fallback = fallbackURL(entry) { return .open(fallback, destination) }
            return .nothing
        }
    }

    /// The channel's or playlist's own page, built from its ID, for a row
    /// not read yet: `https://www.youtube.com/channel/UC…`, or
    /// `https://www.youtube.com/playlist?list=…` (music.youtube.com for a
    /// playlist added from there). Nil for an ID of the wrong shape.
    static func fallbackURL(_ entry: ListenEntry) -> URL? {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        let id = entry.canonical
        guard !id.isEmpty, id.count <= 64, id.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        var components = URLComponents()
        components.scheme = "https"
        switch entry.kind {
        case .youtubeChannel:
            guard id.hasPrefix("UC"), id.count == 24 else { return nil }
            components.host = "www.youtube.com"
            components.path = "/channel/" + id
        case .youtubePlaylist:
            components.host = entry.opensInMusic ? "music.youtube.com" : "www.youtube.com"
            components.path = "/playlist"
            components.queryItems = [URLQueryItem(name: "list", value: id)]
        case .podcast:
            return nil
        }
        return components.url
    }
}

/// Refreshes: at launch, on return to the foreground and when Listen
/// appears, but a full refresh younger than this is not repeated while
/// every link has been read. The API keeps each link's row for 30 minutes,
/// so asking sooner gives the same rows.
enum ListenRefreshRule {
    static let interval: TimeInterval = 30 * 60

    static func isDue(state: ListenState, links: [UUID], now: Date, force: Bool) -> Bool {
        if force { return true }
        guard state.hasRead(links), let last = state.refreshedAt, now >= last else { return true }
        return now.timeIntervalSince(last) >= interval
    }
}

/// A time as the player shows it: `m:ss`, or `h:mm:ss` from an hour.
enum ListenTime {
    static func text(_ seconds: Double) -> String {
        let total = seconds.isFinite ? max(0, Int(seconds.rounded(.down))) : 0
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }

    /// For VoiceOver: "12 minutes, 3 seconds".
    static func spoken(_ seconds: Double) -> String {
        let total = seconds.isFinite ? max(0, Int(seconds.rounded(.down))) : 0
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .full
        formatter.allowedUnits = total >= 3600 ? [.hour, .minute, .second] : [.minute, .second]
        formatter.zeroFormattingBehavior = .dropLeading
        return formatter.string(from: TimeInterval(total)) ?? text(seconds)
    }
}

/// Every line Listen shows. The first five are the user's approved wording
/// (2026-11-30, task 250's LEAD note); the rest were approved by the user
/// later on 2026-11-30 (`memory/decisions/2026-11-30-user-decisions.md`).
enum ListenWords {
    // MARK: Approved

    static let sectionTitle = "Listen"
    static let pasteNote = "Paste a link to add it to Listen."
    static let podcastNote = "A podcast feed plays inside Seasign, with the screen off too. Paste the show's RSS feed address."
    static let youtubeNote = "A YouTube channel or playlist shows its newest video or its name and opens in YouTube. Paste the channel's page or the playlist's link."
    static let limitReached = "Listen holds up to \(ListenModel.maxLinks) links. Remove one to add another."

    // MARK: Approved later on 2026-11-30

    // Settings
    static let fieldLabel = "Link"
    static let fieldPrompt = "youtube.com/@channel"
    static let addButton = "Add link"
    static let checking = "Checking"
    static let removeTitle = "Remove this link?"
    static let removeMessage = "It leaves Listen. You can add it again later."
    static let kindPodcast = "Podcast"
    static let kindYouTube = "YouTube"
    static let kindYouTubeMusic = "YouTube Music"
    static let notReadYet = "Not read yet."

    // Adding: the server's reasons
    static let invalidURL = "That isn't a link Listen can read. Paste the whole address."
    static let blockedHost = "That address can't be reached from Seasign."
    static let unsupportedLink = "That YouTube link isn't a channel or a playlist."
    static let notFound = "Nothing was found at that link."
    static let fetchFailed = "That link couldn't be read. Try again later."
    static let timeout = "That link took too long to answer. Try again later."
    static let tooLarge = "That feed is too large to read."
    static let notFeed = "That address isn't a podcast feed."
    // Adding: the phone's reasons
    static let alreadyAdded = "That link is already in Listen."
    static let unavailable = "We couldn't check that link. Check your connection and try again."
    static let notSaved = "That link couldn't be saved on this phone. Try again."

    // The Listen screen
    static let empty = "Nothing to listen to yet. Add a link in Settings."
    static let refreshFailed = "Listen couldn't be refreshed. These are the last ones read."
    static let rowFailed = "Couldn't be read just now."

    // VoiceOver hints on a row
    static let hintPlays = "Plays the newest episode here"
    static let hintPauses = "Pauses the episode"
    static let hintResumes = "Plays the episode"
    static let hintYouTube = "Opens in YouTube"
    static let hintYouTubeMusic = "Opens in YouTube Music"
    static let hintPage = "Opens the episode's page"
    static let hintNothing = "Nothing to play yet"

    // The player
    static let play = "Play"
    static let pause = "Pause"
    static let stop = "Stop"
    static let back15 = "Back 15"
    static let forward30 = "Forward 30"
    static let back15Spoken = "Back 15 seconds"
    static let forward30Spoken = "Forward 30 seconds"
    static let loading = "Loading"
    static let playFailed = "This episode couldn't be played. Check your connection and try again."
    static func position(_ elapsed: Double, of duration: Double?) -> String {
        guard let duration, duration > 0 else { return ListenTime.text(elapsed) }
        return ListenTime.text(elapsed) + " / " + ListenTime.text(duration)
    }
    static func positionSpoken(_ elapsed: Double, of duration: Double?) -> String {
        guard let duration, duration > 0 else { return ListenTime.spoken(elapsed) }
        return ListenTime.spoken(elapsed) + " of " + ListenTime.spoken(duration)
    }
}
