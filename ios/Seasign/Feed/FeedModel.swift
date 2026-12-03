import Foundation
import Observation
import SwiftData

/// The followed sites and their recent items: shows the cached items at once,
/// then refreshes them from `POST /v1/feed`.
///
/// Sites live in the user store; items and the per-site status in the cache
/// store. Everything that came from a site is cleaned (`SiteText.clean`) on
/// the way in and is plain text from then on.
@MainActor
@Observable
final class FeedModel {
    /// Why a site typed in Settings was not added. Messages are fixed text.
    enum AddProblem: Error, Equatable {
        case missingAddress
        case missingCategory
        /// Not a web address the app can send (another scheme, spaces, no host).
        case invalidAddress
        /// The address, with its feed's, is longer than `SiteAddress.maxBytes`.
        case tooLong
        case alreadyFollowed
        case limitReached
        /// The API could not read the page.
        case site(SiteProblem)
        /// The page was read but shows no article links, so following it would give nothing.
        case noArticles
        /// The API could not be asked.
        case unavailable
        /// The API's per-network limit refused the check.
        case rateLimited
        /// The site was fine but could not be written to the phone.
        case notSaved

        var message: String {
            switch self {
            case .missingAddress:
                "Enter the address of a page to follow."
            case .missingCategory:
                "Give this site a category, such as Sci or News."
            case .invalidAddress:
                SiteProblem.invalidURL.message
            case .tooLong:
                "That address is too long to follow."
            case .alreadyFollowed:
                "You already follow that site."
            case .limitReached:
                "You can follow up to \(FeedModel.maxSites) sites. Remove one to add another."
            case .site(let problem):
                problem.message
            case .noArticles:
                "We found no articles on that page, so it wasn't added. Try the page that lists a section's stories, or the site's feed."
            case .unavailable:
                "We couldn't check that site. Check your connection and try again."
            case .rateLimited:
                ServerRateLimit.message
            case .notSaved:
                "That site couldn't be saved on this phone. Try again."
            }
        }
    }

    /// The API takes at most this many sites in one request.
    nonisolated static let maxSites = 50
    /// Longest stored site title.
    nonisolated static let siteTitleLimit = 120

    /// A full refresh younger than this is not repeated, unless a site has
    /// never been read. The API caches each site for 30 minutes.
    nonisolated static let refreshInterval: TimeInterval = 15 * 60

    /// The followed sites in use, oldest first: at most `maxSites`.
    private(set) var sites: [Site] = []
    /// Every followed site, oldest first, for Settings (task 237 rework):
    /// sync can leave more than `maxSites` (this phone's own beside an
    /// account's fifty); those past the first are not read for Today.
    private(set) var allSites: [Site] = []
    /// Every cached item, AI-found ones included, newest first.
    private(set) var allEntries: [FeedEntry] = []
    /// Whether AI-found items are shown. `AISearchModel` sets it: true only
    /// while the toggle is on Let AI Search with a key and an interest.
    /// AI-found items stay cached while hidden (finding them again would
    /// cost the user another search) and come back when it is true again.
    var showsAI = false

    /// The items Today and History show, newest first: everything from the
    /// followed sites, and AI-found items only while `showsAI` is true.
    var entries: [FeedEntry] {
        showsAI ? allEntries : allEntries.filter { !$0.isAI }
    }
    /// How each site went the last time it was read.
    private(set) var state = FeedState()
    /// True while a refresh is in flight.
    private(set) var isRefreshing = false
    /// The API's rate limit on `/v1/feed` asked to wait until then:
    /// automatic refreshes are not sent before it ("Refresh headlines now"
    /// still is). Resolve is limited separately and does not set it.
    @ObservationIgnored private(set) var retryNotBefore: Date?

    @ObservationIgnored private let api: SeasignAPI
    @ObservationIgnored private let store: FeedStore
    /// The store's container, kept alive as long as this model (task 252
    /// item 6): a refresh in flight (one sync's `onApplied` starts, say)
    /// reads and writes the store after its await; had the container gone
    /// meanwhile (a test's in-memory one, at the test's end), SwiftData
    /// destroys the models still held and the next read of one traps.
    @ObservationIgnored private let container: ModelContainer
    @ObservationIgnored private let now: @Sendable () -> Date
    /// Set for the DEBUG sample: nothing is fetched.
    @ObservationIgnored private var isFrozen = false

    init(
        api: SeasignAPI = SeasignAPI(),
        context: ModelContext,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.api = api
        self.store = FeedStore(context: context)
        self.container = context.container
        self.now = now
        loadSites()
        let followed = Set(sites.map(\.id))
        store.prune(now: now(), keepingSites: followed)
        allEntries = store.items()
        if sites.isEmpty {
            if store.state() != nil { store.setState(nil) }
        } else {
            state = store.state()?.keeping(sites: followed) ?? FeedState()
        }
    }

    /// Under a site Settings lists past the first `maxSites` (task 237
    /// rework; wording approved by the user on 2026-11-30).
    nonisolated static let notInUseNote = "Not in use: Today reads the first 50 sites. Remove a site to use this one."

    /// False for a site past the first `maxSites`: listed in Settings so it
    /// can be removed, not read for Today.
    func isInUse(_ site: Site) -> Bool {
        sites.contains { $0.id == site.id }
    }

    var canAddSite: Bool {
        allSites.count < Self.maxSites
    }

    /// The categories in use, for reuse when adding a site.
    var categories: [String] {
        CategoryName.distinct(allSites.map(\.category))
    }

    /// How the last read of `site` went; nil if it has not been read yet.
    func status(for site: Site) -> FeedState.Entry? {
        state.status(for: site.id)
    }

    /// How many cached items of the last 7 days came from `site`.
    func itemCount(for site: Site) -> Int {
        entries.reduce(0) { $0 + ($1.siteID == site.id ? 1 : 0) }
    }

    /// Today's candidates: items dated since the start of yesterday in
    /// `timeZone`, the followed sites' and the AI-found taken in turn, each
    /// newest first (`HeadlinePicker.everyOther`); with AI-found items hidden
    /// or none found, simply newest first. Today shows as many of these as
    /// fit. History keeps `entries`, strictly newest first.
    func headlines(now: Date, timeZone: TimeZone) -> [FeedEntry] {
        HeadlinePicker.everyOther(entries, now: now, timeZone: timeZone)
    }

    /// Asks for every site's items, unless the last full refresh is younger
    /// than `refreshInterval` and every site has been read. If the request
    /// fails as a whole, the cached items stay; a site that fails keeps its
    /// items and shows its problem in Settings. After the API's rate limit
    /// (429), only a forced refresh is sent before its delay has passed,
    /// and only when `waitsOutDelay` is false: "Refresh headlines now" in
    /// Settings is sent anyway, the pull on Today is not.
    func refresh(force: Bool = false, waitsOutDelay: Bool = false) async {
        guard !isFrozen, !isRefreshing else { return }
        let current = now()
        store.prune(now: current, keepingSites: Set(sites.map(\.id)))
        reloadEntries()
        guard !sites.isEmpty else { return }
        let everySiteRead = Set(sites.map(\.id)).isSubset(of: Set(state.statuses.map(\.site)))
        if !force, everySiteRead, let last = state.refreshedAt,
           current >= last, current.timeIntervalSince(last) < Self.refreshInterval {
            return
        }
        if !force || waitsOutDelay, let retryNotBefore, current < retryNotBefore { return }
        isRefreshing = true
        defer { isRefreshing = false }
        await fetch(sites, isFullRefresh: true)
    }

    /// Checks a page typed in Settings with `POST /v1/sites/resolve` and
    /// follows it, then fetches its items. Throws an `AddProblem`, storing nothing.
    func add(address: String, category: String) async throws {
        let category = CategoryName.clean(category, existing: categories)
        guard !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AddProblem.missingAddress
        }
        guard !category.isEmpty else { throw AddProblem.missingCategory }
        guard let typed = SiteAddress.normalize(address) else { throw AddProblem.invalidAddress }
        guard SiteAddress.fits(url: typed, feedUrl: nil) else { throw AddProblem.tooLong }
        try checkRoom(url: typed, feedUrl: nil)

        let result: SiteResolveResult
        do {
            result = try await api.resolveSite(url: typed)
        } catch SeasignAPI.SitesFailure.rateLimited {
            // Resolve's own limit; it holds nothing else back.
            throw AddProblem.rateLimited
        } catch {
            throw AddProblem.unavailable
        }
        let resolved: SiteResolveResult.Resolved
        switch result {
        case .failed(let problem):
            throw AddProblem.site(problem)
        case .resolved(let value):
            resolved = value
        }
        if resolved.mode == .links, (resolved.linkCount ?? 0) == 0 {
            throw AddProblem.noArticles
        }
        guard ArticleLink.url(resolved.url) != nil,
              resolved.feedUrl.map({ ArticleLink.url($0) != nil }) ?? true
        else { throw AddProblem.site(.invalidURL) }
        guard SiteAddress.fits(url: resolved.url, feedUrl: resolved.feedUrl) else { throw AddProblem.tooLong }
        // The list may have changed while the request was in flight, and the
        // normal form may match a site already followed.
        try checkRoom(url: resolved.url, feedUrl: resolved.feedUrl)

        var title = SiteText.clean(resolved.title, limit: Self.siteTitleLimit)
        if title.isEmpty { title = LinkMask.host(of: resolved.url) ?? "Untitled site" }
        let site = Site(
            url: resolved.url,
            title: title,
            category: CategoryName.clean(category, existing: categories),
            mode: resolved.mode,
            feedUrl: resolved.feedUrl,
            createdAt: now()
        )
        guard store.insert(site) else { throw AddProblem.notSaved }
        loadSites()
        // The new site's items, without asking for every other site again.
        await fetch([site], isFullRefresh: false)
    }

    /// Sync changed the followed sites in the store (task 237): read them
    /// again at once (no removed row is held a moment longer) and drop what
    /// belonged to sites no longer followed. The caller then refreshes, so
    /// new sites' headlines are read.
    func reloadSitesFromStore() {
        guard !isFrozen else { return }
        loadSites()
        let followed = Set(sites.map(\.id))
        store.prune(now: now(), keepingSites: followed)
        setState(sites.isEmpty ? nil : state.keeping(sites: followed))
        reloadEntries()
    }

    /// Stops following a site; its items leave Today and the cache at once.
    func remove(_ site: Site) {
        guard store.delete(site) else { return }
        loadSites()
        let followed = Set(sites.map(\.id))
        store.prune(now: now(), keepingSites: followed)
        setState(sites.isEmpty ? nil : state.keeping(sites: followed))
        reloadEntries()
    }

    // MARK: Fetching

    private func fetch(_ subset: [Site], isFullRefresh: Bool) async {
        let ids = subset.map(\.id)
        let request = subset.map { FeedAnswer.Request(url: $0.url, mode: $0.mode, feedUrl: $0.feedUrl) }
        guard !request.isEmpty else { return }
        let answer: FeedAnswer
        do {
            answer = try await api.feed(sites: request)
        } catch {
            if case .rateLimited(let seconds)? = error as? SeasignAPI.SitesFailure {
                retryNotBefore = now().addingTimeInterval(TimeInterval(seconds))
            }
            return
        }
        retryNotBefore = nil
        apply(answer, ids: ids, isFullRefresh: isFullRefresh)
    }

    /// Merges an answer into the cache. `ids` are the sites in the order they
    /// were sent; a site removed while the request was in flight is skipped.
    private func apply(_ answer: FeedAnswer, ids: [UUID], isFullRefresh: Bool) {
        let current = now()
        let followed = Dictionary(sites.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var incoming: [FeedEntry] = []
        for item in answer.items {
            guard ids.indices.contains(item.site), let site = followed[ids[item.site]],
                  let entry = Self.entry(from: item, site: site, now: current)
            else { continue }
            incoming.append(entry)
        }
        store.upsert(incoming)

        var statuses: [FeedState.Entry] = []
        for (index, id) in ids.enumerated() where followed[id] != nil {
            let problem: SiteProblem?
            if let status = answer.sites.first(where: { $0.index == index }) {
                problem = status.ok ? nil : (status.error ?? .fetchFailed)
            } else {
                // The API answers for every site; one without an answer was not read.
                problem = .fetchFailed
            }
            statuses.append(.init(site: id, problem: problem, checkedAt: current))
        }
        var next = state.merging(statuses).keeping(sites: Set(followed.keys))
        if isFullRefresh {
            next.refreshedAt = current
        }
        setState(next)
        store.prune(now: current, keepingSites: Set(followed.keys))
        reloadEntries()
    }

    /// One answer item as the app keeps it, or nil when it should not be kept:
    /// a link that is not https, an empty title, or a date over 7 days ago.
    static func entry(from item: FeedAnswer.Item, site: Site, now: Date) -> FeedEntry? {
        guard ArticleLink.url(item.link) != nil else { return nil }
        let title = SiteText.clean(item.title, limit: SiteText.titleLimit)
        guard !title.isEmpty else { return nil }
        var source = SiteText.clean(item.source, limit: SiteText.sourceLimit)
        if source.isEmpty { source = site.title }
        let excerpt = item.excerpt.map { SiteText.clean($0, limit: SiteText.excerptLimit) }
        let entry = FeedEntry(
            link: item.link,
            title: title,
            source: source,
            published: item.published,
            dateSource: item.dateSource,
            excerpt: excerpt?.isEmpty == false ? excerpt : nil,
            siteID: site.id,
            category: site.category,
            firstFetchedAt: now
        )
        return entry.isExpired(at: now) ? nil : entry
    }

    // MARK: AI search

    /// Blends what AI search found into the cache: cleaned like site items,
    /// https links only, nothing older than 7 days, and an article a
    /// followed site already has stays the site's (`FeedStore.upsertDiscovered`).
    /// `provider` is the one the phone asked, for the "Found by" line.
    func applyDiscovered(_ answer: DiscoverAnswer, provider: AIProvider) {
        let current = now()
        let incoming = answer.items.compactMap {
            Self.entry(fromDiscovered: $0, provider: provider, searchedAt: answer.searchedAt, now: current)
        }
        store.upsertDiscovered(incoming)
        store.prune(now: current, keepingSites: Set(sites.map(\.id)))
        reloadEntries()
    }

    /// One AI-found item as the app keeps it, or nil when it should not be
    /// kept. With no date of its own it is dated when the search was
    /// answered and marked first seen. Its category is the interest it
    /// matched, kept apart from the user's categories by `origin`.
    static func entry(
        fromDiscovered item: DiscoverAnswer.Item,
        provider: AIProvider,
        searchedAt: Date,
        now: Date
    ) -> FeedEntry? {
        guard let url = ArticleLink.url(item.link) else { return nil }
        let title = SiteText.clean(item.title, limit: SiteText.titleLimit)
        guard !title.isEmpty else { return nil }
        var source = SiteText.clean(item.source, limit: SiteText.sourceLimit)
        if source.isEmpty { source = url.host() ?? "" }
        let excerpt = item.excerpt.map { SiteText.clean($0, limit: SiteText.excerptLimit) }
        let interest = item.interest
            .map { SiteText.clean($0, limit: InterestList.maxLength) }
            .flatMap { $0.isEmpty ? nil : $0 }
        // Never later than now: a date ahead of the clock would sit on top of Today.
        let published = min(item.published ?? searchedAt, max(now, searchedAt))
        let entry = FeedEntry(
            link: item.link,
            title: title,
            source: source,
            published: published,
            dateSource: item.published == nil ? .firstSeen : .published,
            excerpt: excerpt?.isEmpty == false ? excerpt : nil,
            siteID: nil,
            category: interest ?? "",
            firstFetchedAt: now,
            origin: .ai,
            interest: interest,
            provider: provider
        )
        return entry.isExpired(at: now) ? nil : entry
    }

    private func checkRoom(url: String, feedUrl: String?) throws {
        guard allSites.count < Self.maxSites else { throw AddProblem.limitReached }
        let taken = allSites.contains { site in
            site.url.caseInsensitiveCompare(url) == .orderedSame
                || (feedUrl != nil && site.feedUrl?.caseInsensitiveCompare(feedUrl ?? "") == .orderedSame)
        }
        guard !taken else { throw AddProblem.alreadyFollowed }
    }

    private func loadSites() {
        allSites = store.allSites()
        sites = Array(allSites.prefix(Self.maxSites))
    }

    private func reloadEntries() {
        let fresh = store.items()
        if fresh != allEntries { allEntries = fresh }
    }

    private func setState(_ value: FeedState?) {
        state = value ?? FeedState()
        store.setState(value)
    }
}

#if DEBUG
extension FeedModel {
    /// Sample prose longer than the excerpt limit, for `-debugLongExcerpt`.
    static let debugLongExcerpt = """
        Physicists explain superposition and where it already turns up in everyday devices, in three minutes. \
        A particle in superposition is not secretly in one state that we have yet to learn; until it is measured, \
        the mathematics that predicts every experiment keeps both possibilities alive, each with its own weight, \
        and the two can interfere with one another the way ripples on a pond add up or cancel out. \
        The idea sounds remote from daily life, but the transistors in a phone, the lasers in a supermarket scanner \
        and the magnetic resonance scanners in hospitals were all designed with it. \
        In a laser, countless atoms are coaxed into the same state so that the light they give off marches in step. \
        In a scanner, the nuclei of hydrogen atoms in the body are tipped into a superposition of two spin states, \
        and the faint signal they send back as they settle tells the machine what kind of tissue they sit in. \
        What is new is the effort to keep superpositions intact for long enough to compute with them. \
        A quantum computer stores information in qubits, each of which can hold a weighted mix of zero and one, \
        and a register of them can explore many arrangements at once before a measurement picks out an answer. \
        The catch is that the outside world measures them too: a stray photon, a vibration in the chip, \
        or a little warmth from the wiring is enough to collapse the delicate state, a process called decoherence. \
        Engineers fight it by cooling chips to a fraction of a degree above absolute zero, by shielding them from \
        magnetic fields, and by spreading one logical qubit across many physical ones so that errors can be caught \
        and corrected before they spread. Progress has been steady rather than sudden. \
        Ten years ago a few qubits could be held together for microseconds; today processors with hundreds of qubits \
        run short programs, and the first error-corrected qubits are beginning to outlast their physical parts. \
        None of this makes the idea any less strange, the researchers say, but it does make it ordinary engineering: \
        measured, budgeted and improved one fraction of a percent at a time, like any other part of a machine \
        that people expect to work every morning. The video ends with a question for viewers: which device in your \
        pocket would stop working first if superposition were switched off?
        """

    /// Debug-only (`-debugFeed YES`): three sample sites and their items for
    /// screenshots, held in a store that lives in memory (`context`, or a new
    /// one). Five items are from the last half day, for Today; three more are
    /// two to six days old, for the 7-day history. Nothing is fetched and the
    /// user's own store is not touched.
    static func sample(now: Date = Date(), context: ModelContext? = nil) throws -> FeedModel {
        let context = try context ?? ModelContext(SeasignSchema.inMemoryContainer())
        let science = Site(
            url: "https://news.example.com/science/", title: "Science | Example News", category: "Sci",
            mode: .feed, feedUrl: "https://news.example.com/science/feed/", createdAt: now
        )
        let lakes = Site(
            url: "https://lakes.example.org/", title: "The Lakes Review", category: "Local",
            mode: .links, feedUrl: nil, createdAt: now.addingTimeInterval(1)
        )
        let wire = Site(
            url: "https://wire.example.net/world", title: "Example Wire: World", category: "News",
            mode: .links, feedUrl: nil, createdAt: now.addingTimeInterval(2)
        )
        for site in [science, lakes, wire] { context.insert(site) }
        // `-debugSyncOverflow YES`: 50 more, so three are not in use.
        if UserDefaults.standard.bool(forKey: "debugSyncOverflow") {
            for index in 0..<50 {
                context.insert(Site(
                    url: "https://more\(index).example.com/", title: "Example Site \(index + 4)", category: "More",
                    mode: .links, feedUrl: nil, createdAt: now.addingTimeInterval(Double(10 + index))
                ))
            }
        }

        let titles = PlaceholderHeadlines.all
        var excerpts: [String?] = [
            "Physicists explain superposition and where it already turns up in everyday devices, in three minutes.",
            "Botanists say even the hardiest plants are struggling through the longest dry spell on record.",
            nil,
            nil,
            "Phones know where we are, but a folded map still teaches us where everything else is.",
        ]
        // `-debugLongExcerpt YES`: the first article's summary at the full
        // 2000 characters (task 264), for the reading screen.
        if UserDefaults.standard.bool(forKey: "debugLongExcerpt") {
            excerpts[0] = SiteText.clean(Self.debugLongExcerpt, limit: SiteText.excerptLimit)
        }
        let siteFor = [science, science, lakes, lakes, wire]
        for (index, title) in titles.enumerated() {
            let site = siteFor[index]
            let published = now.addingTimeInterval(-Double(index + 1) * 2.5 * 3600)
            context.insert(FeedItem(FeedEntry(
                link: "https://\(URL(string: site.url)?.host() ?? "example.com")/sample/\(index)",
                title: title,
                source: site.title.components(separatedBy: " | ").last ?? site.title,
                published: published,
                dateSource: site.mode == .links ? .firstSeen : .published,
                excerpt: excerpts[index],
                siteID: site.id,
                category: site.category,
                firstFetchedAt: published
            )))
        }
        let older: [(title: String, site: Site, days: Double)] = [
            ("Lake-effect snow arrives early along the eastern shore", lakes, 2),
            ("Why the night sky looks brighter than it did a decade ago", science, 4),
            ("Ferries add a winter crossing for the first time in years", wire, 6),
        ]
        for (index, entry) in older.enumerated() {
            let published = now.addingTimeInterval(-entry.days * 86_400)
            context.insert(FeedItem(FeedEntry(
                link: "https://\(URL(string: entry.site.url)?.host() ?? "example.com")/sample/older-\(index)",
                title: entry.title,
                source: entry.site.title.components(separatedBy: " | ").last ?? entry.site.title,
                published: published,
                dateSource: .published,
                excerpt: nil,
                siteID: entry.site.id,
                category: entry.site.category,
                firstFetchedAt: published
            )))
        }
        try context.save()

        let model = FeedModel(context: context, now: { now })
        model.isFrozen = true
        model.setState(FeedState(
            statuses: [
                .init(site: science.id, problem: nil, checkedAt: now),
                .init(site: lakes.id, problem: nil, checkedAt: now),
                .init(site: wire.id, problem: .timeout, checkedAt: now),
            ],
            refreshedAt: now
        ))
        return model
    }

    /// Debug-only (`-debugAI YES`): three AI-found items as a search would
    /// have left them, two from the last day for Today and one older for
    /// History, put into this model's in-memory store.
    func addSampleAIItems(now: Date = Date()) {
        let answer = DiscoverAnswer(
            items: [
                .init(
                    title: "Tide pools are filling with warm-water visitors this fall",
                    link: "https://coast.example.org/2026/tide-pool-visitors",
                    source: "Coast Notes",
                    published: now.addingTimeInterval(-1.5 * 3600),
                    excerpt: "Volunteers counting sea stars found species usually seen far to the south.",
                    interest: "tide pools"
                ),
                .init(
                    title: "A small telescope on a dark ridge caught a comet's tail splitting",
                    link: "https://sky.example.net/comet-tail",
                    source: "Sky Example",
                    published: nil,
                    excerpt: nil,
                    interest: "new telescopes"
                ),
                .init(
                    title: "Why lake ice is forming later every decade",
                    link: "https://lakes.example.org/sample/ai-lake-ice",
                    source: "The Lakes Review",
                    published: now.addingTimeInterval(-3 * 86_400),
                    excerpt: "Records from four lakes show the first ice arriving about a week later than in 1990.",
                    interest: "lake ice"
                ),
            ],
            provider: .anthropic,
            searchedAt: now.addingTimeInterval(-2 * 3600)
        )
        let current = now
        let incoming = answer.items.compactMap {
            Self.entry(fromDiscovered: $0, provider: .anthropic, searchedAt: answer.searchedAt, now: current)
        }
        store.upsertDiscovered(incoming)
        reloadEntries()
    }
}
#endif
