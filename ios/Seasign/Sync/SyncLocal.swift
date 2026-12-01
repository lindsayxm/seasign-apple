import Foundation
import SwiftData

/// How a row would be pushed (`SyncLocal.outgoing`).
enum SyncOutgoing: Equatable {
    case row(SyncRow)
    /// It cannot be sent as it is.
    case invalid
    /// Some text is longer than the server takes, once cleaned.
    case tooLong
}

/// The phone's side of sync (task 237): this store's rows as `SyncRow`s and
/// back. Reads and writes the given context; never saves (the engine saves
/// after each step), never logs.
@MainActor
struct SyncLocal {
    let context: ModelContext

    // MARK: Live rows

    /// Every live row of `table` by its wire ID, with its own time (ms).
    /// Every row in the store, also those `FeedStore` and `EventsStore` leave
    /// unshown past the phone's limit.
    func liveTimes(_ table: SyncTable) -> [String: Int] {
        var out: [String: Int] = [:]
        switch table {
        case .calendarLinks:
            for row in fetch(CalendarLink.self) { out[SyncIDs.wire(row.id)] = time(row.updatedAt ?? row.createdAt) }
        case .sites:
            for row in fetch(Site.self) { out[SyncIDs.wire(row.id)] = time(row.updatedAt ?? row.createdAt) }
        case .savedItems:
            for row in fetch(SavedItem.self) { out[SyncIDs.wire(row.id)] = time(row.updatedAt) }
        case .listItems:
            for row in fetch(ListItem.self) { out[SyncIDs.wire(row.id)] = time(row.updatedAt) }
        case .listenLinks:
            for row in fetch(ListenLink.self) { out[SyncIDs.wire(row.id)] = time(row.updatedAt) }
        }
        return out
    }

    /// The live row's own time (ms), or nil when there is no such row now.
    func liveTime(_ table: SyncTable, id: String) -> Int? {
        guard let uuid = UUID(uuidString: id) else { return nil }
        switch table {
        case .calendarLinks: return link(uuid).map { time($0.updatedAt ?? $0.createdAt) }
        case .sites: return site(uuid).map { time($0.updatedAt ?? $0.createdAt) }
        case .savedItems: return saved(uuid).map { time($0.updatedAt) }
        case .listItems: return item(uuid).map { time($0.updatedAt) }
        case .listenLinks: return listen(uuid).map { time($0.updatedAt) }
        }
    }

    /// The copy of the row that is pushed. The stored row is never changed
    /// here: the person's text stays exactly as typed (task 237 rework).
    /// Each text field travels cleaned by the server's hidden-character rule
    /// (`SyncText.clean`); a field that is still longer than the server's
    /// cap once cleaned makes the row `.tooLong` (held, never cut); an
    /// address the server would refuse, a site or saved article whose ID is
    /// not its address's, or a list title or calendar name that is empty
    /// once cleaned makes it `.invalid`. Text that comes from the site, not
    /// the person (a site's title, an article's title, source and excerpt),
    /// is trimmed in the copy at whole characters to its cap instead
    /// (`SyncLocal.siteText`, task 241 item (c)); the person's own text
    /// (notes, list titles, calendar names, categories, interests) is never
    /// cut. A Listen link's name is third-party text (resolve's answer, or a
    /// starter's), trimmed the same way (task 252); a kind this build does
    /// not know, an ID not the UUIDv5 of the canonical form, or a canonical
    /// form not the shape its kind reads (`SyncListenShape`) makes it
    /// `.invalid`.
    func outgoing(_ table: SyncTable, id: String) -> SyncOutgoing {
        guard let uuid = UUID(uuidString: id) else { return .invalid }
        var invalid = false
        var tooLong = false
        func text(_ value: String, _ cap: Int, min: Int = 0) -> String {
            let cleaned = SyncText.clean(value)
            if !SyncText.isClean(cleaned) || cleaned.utf16.count < min { invalid = true }
            if cleaned.utf16.count > cap { tooLong = true }
            return cleaned
        }
        func siteText(_ value: String, _ cap: Int) -> String {
            let trimmed = Self.siteText(value, cap)
            if !SyncText.isClean(trimmed) { invalid = true }
            return trimmed
        }
        func result(_ row: SyncRow) -> SyncOutgoing {
            invalid ? .invalid : tooLong ? .tooLong : .row(row)
        }
        switch table {
        case .calendarLinks:
            guard let row = link(uuid), SyncAddress.isCalendarAddress(row.url) else { return .invalid }
            return result(SyncRow(id: id, updatedAt: time(row.updatedAt ?? row.createdAt), fields: [
                "name": .text(text(row.name, SyncCaps.calendarName, min: 1)),
                "url": .text(row.url),
                "createdAt": .int(time(row.createdAt)),
            ]))
        case .sites:
            guard let row = site(uuid), row.id == SyncIDs.site(url: row.url), SyncAddress.isWebAddress(row.url),
                  row.feedUrl.map(SyncAddress.isWebAddress) ?? true
            else { return .invalid }
            return result(SyncRow(id: id, updatedAt: time(row.updatedAt ?? row.createdAt), fields: [
                "url": .text(row.url),
                "title": .text(siteText(row.title, SyncCaps.siteTitle)),
                "category": .text(text(row.category, SyncCaps.siteCategory)),
                "mode": .text(row.mode.rawValue),
                "feedUrl": row.feedUrl.map(SyncValue.text) ?? .null,
                "createdAt": .int(time(row.createdAt)),
            ]))
        case .savedItems:
            guard let row = saved(uuid), row.id == SyncIDs.saved(link: row.link), SyncAddress.isWebAddress(row.link) else { return .invalid }
            let isAI = row.originRaw == FeedOrigin.ai.rawValue
            let dateSource = FeedDateSource(rawValue: row.dateSourceRaw) ?? .published
            let interest: SyncValue = isAI ? row.interest.map { .text(text($0, SyncCaps.savedInterest)) } ?? .null : .null
            return result(SyncRow(id: id, updatedAt: time(row.updatedAt), fields: [
                "link": .text(row.link),
                "title": .text(siteText(row.title, SyncCaps.savedTitle)),
                "source": .text(siteText(row.source, SyncCaps.savedSource)),
                "published": .int(min(max(SyncTime.ms(row.published), 0), SyncTime.latest)),
                "dateSource": .text(dateSource.rawValue),
                "excerpt": row.excerpt.map { .text(siteText($0, SyncCaps.savedExcerpt)) } ?? .null,
                "category": .text(text(row.category, SyncCaps.savedCategory)),
                "notes": .text(text(row.notes, SyncCaps.savedNotes)),
                "savedAt": .int(time(row.savedAt)),
                "origin": .text(isAI ? FeedOrigin.ai.rawValue : FeedOrigin.site.rawValue),
                "interest": interest,
            ]))
        case .listItems:
            guard let row = item(uuid) else { return .invalid }
            return result(SyncRow(id: id, updatedAt: time(row.updatedAt), fields: [
                "kind": .text(row.kind.rawValue),
                "title": .text(text(row.title, SyncCaps.listTitle, min: 1)),
                "isDone": .bool(row.isDone),
                "createdAt": .int(time(row.createdAt)),
            ]))
        case .listenLinks:
            // The stored kind itself, never `ListenLink.kind`'s fallback.
            // `opensIn` always travels (null unless a playlist's), so the
            // pulled echo compares equal (`matches`).
            guard let row = listen(uuid), let kind = ListenKind(rawValue: row.kindRaw),
                  row.id == SyncIDs.listen(canonical: row.canonical)
            else { return .invalid }
            let opensIn = kind == .youtubePlaylist ? row.opensInRaw.flatMap(ListenOpensIn.init(rawValue:))?.rawValue : nil
            guard SyncListenShape.fits(kind: kind.rawValue, canonical: row.canonical, opensIn: opensIn) else { return .invalid }
            return result(SyncRow(id: id, updatedAt: time(row.updatedAt), fields: [
                "kind": .text(kind.rawValue),
                "canonical": .text(row.canonical),
                "opensIn": opensIn.map(SyncValue.text) ?? .null,
                "name": .text(siteText(row.name, SyncCaps.listenName)),
                "createdAt": .int(time(row.createdAt)),
            ]))
        }
    }

    /// Site-derived text as pushed: cleaned, then cut at whole characters to
    /// `cap` UTF-16 units (cleaned again, so a joiner left last is never
    /// sent).
    nonisolated static func siteText(_ value: String, _ cap: Int) -> String {
        let cleaned = SyncText.clean(value)
        guard cleaned.utf16.count > cap else { return cleaned }
        return SyncText.clean(SyncText.clip(cleaned, maxUnits: cap))
    }

    /// True when the row as this phone would push it now holds what `row`
    /// (from the server) holds: the echo of this phone's own push (whose
    /// text went cleaned), or the same row from another phone. Times aside.
    func matches(_ table: SyncTable, _ row: SyncRow) -> Bool {
        guard case .row(let mine) = outgoing(table, id: row.id) else { return false }
        return mine.fields == row.fields
    }

    /// Sets the live row's own time to the server's (ms), changing nothing
    /// else: an echo whose time the server held back to its clock.
    func setTime(_ table: SyncTable, id: String, _ ms: Int) {
        guard let uuid = UUID(uuidString: id) else { return }
        let date = SyncTime.date(ms)
        switch table {
        case .calendarLinks: if let row = link(uuid), row.updatedAt != date { row.updatedAt = date }
        case .sites: if let row = site(uuid), row.updatedAt != date { row.updatedAt = date }
        case .savedItems: if let row = saved(uuid), row.updatedAt != date { row.updatedAt = date }
        case .listItems: if let row = item(uuid), row.updatedAt != date { row.updatedAt = date }
        case .listenLinks: if let row = listen(uuid), row.updatedAt != date { row.updatedAt = date }
        }
    }

    /// A saved article's notes as stored, or nil when there is no such row.
    func savedNotes(_ id: String) -> String? {
        UUID(uuidString: id).flatMap(saved)?.notes
    }

    /// True when the saved article's notes FIELD itself cannot be sent:
    /// once cleaned (`SyncText.clean`, as `outgoing` sends it) it is longer
    /// than the server's cap or still not clean. Other fields do not count
    /// (task 237 rework round 5). False when there is no such row.
    func savedNotesUnsendable(_ id: String) -> Bool {
        guard let notes = savedNotes(id) else { return false }
        let cleaned = SyncText.clean(notes)
        return !SyncText.isClean(cleaned) || cleaned.utf16.count > SyncCaps.savedNotes
    }

    /// Puts `notes` as the saved article's notes. When they change and `at`
    /// is given, the row's time becomes `at` (ms) so they are pushed (or
    /// held again). True when they changed.
    @discardableResult
    func setNotes(_ id: String, _ notes: String, at ms: Int?) -> Bool {
        guard let row = UUID(uuidString: id).flatMap(saved), row.notes != notes else { return false }
        row.notes = notes
        if let ms { row.updatedAt = SyncTime.date(ms) }
        return true
    }

    /// Takes a live row from the server: updates the local row with that ID,
    /// or adds it. A text field whose incoming value is the cleaned copy of
    /// this phone's keeps this phone's text as typed (`typed`). Returns false, changing nothing, when the row is not one
    /// this build can keep (a field missing or of another kind).
    @discardableResult
    func take(_ table: SyncTable, _ row: SyncRow) -> Bool {
        guard !row.deleted, let uuid = UUID(uuidString: row.id) else { return false }
        let updated = SyncTime.date(row.updatedAt)
        let fields = row.fields
        switch table {
        case .calendarLinks:
            guard let name = fields["name"]?.text, let url = fields["url"]?.text, let created = fields["createdAt"]?.int else { return false }
            if let local = link(uuid) {
                if local.name != name { local.name = typed(local.name, name) }
                if local.url != url { local.url = url }
                local.createdAt = SyncTime.date(created)
                local.updatedAt = updated
            } else {
                context.insert(CalendarLink(id: uuid, name: name, url: url, createdAt: SyncTime.date(created), updatedAt: updated))
            }
        case .sites:
            guard let url = fields["url"]?.text, let title = fields["title"]?.text, let category = fields["category"]?.text,
                  let mode = fields["mode"]?.text.flatMap(SiteMode.init(rawValue:)), let created = fields["createdAt"]?.int,
                  uuid == SyncIDs.site(url: url)
            else { return false }
            let feedUrl = fields["feedUrl"]?.text
            if let local = site(uuid) {
                if local.url != url { local.url = url }
                if local.title != title { local.title = typed(local.title, title, cap: SyncCaps.siteTitle) }
                if local.category != category { local.category = typed(local.category, category) }
                if local.modeRaw != mode.rawValue { local.modeRaw = mode.rawValue }
                if local.feedUrl != feedUrl { local.feedUrl = feedUrl }
                local.createdAt = SyncTime.date(created)
                local.updatedAt = updated
            } else {
                context.insert(Site(id: uuid, url: url, title: title, category: category, mode: mode, feedUrl: feedUrl, createdAt: SyncTime.date(created), updatedAt: updated))
            }
        case .savedItems:
            guard let link = fields["link"]?.text, let title = fields["title"]?.text, let source = fields["source"]?.text,
                  let published = fields["published"]?.int, let dateSource = fields["dateSource"]?.text.flatMap(FeedDateSource.init(rawValue:)),
                  let category = fields["category"]?.text, let notes = fields["notes"]?.text, let savedAt = fields["savedAt"]?.int,
                  let origin = fields["origin"]?.text.flatMap(FeedOrigin.init(rawValue:)),
                  uuid == SyncIDs.saved(link: link)
            else { return false }
            let excerpt = fields["excerpt"]?.text
            let interest = origin == .ai ? fields["interest"]?.text : nil
            let local: SavedItem
            if let found = saved(uuid) {
                local = found
            } else {
                local = SavedItem(id: uuid, ReadingItem(link: link, title: title, source: source, published: SyncTime.date(published), dateSource: dateSource, excerpt: excerpt, category: category), savedAt: SyncTime.date(savedAt))
                context.insert(local)
            }
            if local.link != link { local.link = link }
            if local.title != title { local.title = typed(local.title, title, cap: SyncCaps.savedTitle) }
            if local.source != source { local.source = typed(local.source, source, cap: SyncCaps.savedSource) }
            local.published = SyncTime.date(published)
            if local.dateSourceRaw != dateSource.rawValue { local.dateSourceRaw = dateSource.rawValue }
            if local.excerpt != excerpt { local.excerpt = typed(optional: local.excerpt, excerpt, cap: SyncCaps.savedExcerpt) }
            if local.category != category { local.category = typed(local.category, category) }
            if local.notes != notes { local.notes = typed(local.notes, notes) }
            local.savedAt = SyncTime.date(savedAt)
            let originRaw = origin == .ai ? FeedOrigin.ai.rawValue : nil
            if local.originRaw != originRaw { local.originRaw = originRaw }
            if local.interest != interest { local.interest = typed(optional: local.interest, interest) }
            local.updatedAt = updated
        case .listItems:
            guard let kind = fields["kind"]?.text.flatMap(ListKind.init(rawValue:)), let title = fields["title"]?.text,
                  let isDone = fields["isDone"]?.bool, let created = fields["createdAt"]?.int
            else { return false }
            if let local = item(uuid) {
                if local.kindRaw != kind.rawValue { local.kindRaw = kind.rawValue }
                if local.title != title { local.title = typed(local.title, title) }
                if local.isDone != isDone { local.isDone = isDone }
                local.createdAt = SyncTime.date(created)
                local.updatedAt = updated
            } else {
                let item = ListItem(id: uuid, kind: kind, title: title, isDone: isDone, createdAt: SyncTime.date(created))
                item.updatedAt = updated
                context.insert(item)
            }
        case .listenLinks:
            guard let kind = fields["kind"]?.text.flatMap(ListenKind.init(rawValue:)), let canonical = fields["canonical"]?.text,
                  let name = fields["name"]?.text, let created = fields["createdAt"]?.int,
                  uuid == SyncIDs.listen(canonical: canonical)
            else { return false }
            let opensIn = kind == .youtubePlaylist ? fields["opensIn"]?.text.flatMap(ListenOpensIn.init(rawValue:)) : nil
            if let local = listen(uuid) {
                if local.kindRaw != kind.rawValue { local.kindRaw = kind.rawValue }
                if local.canonical != canonical { local.canonical = canonical }
                if local.opensInRaw != opensIn?.rawValue { local.opensInRaw = opensIn?.rawValue }
                if local.name != name { local.name = typed(local.name, name, cap: SyncCaps.listenName) }
                local.createdAt = SyncTime.date(created)
                local.updatedAt = updated
            } else {
                context.insert(ListenLink(kind: kind, canonical: canonical, opensIn: opensIn, name: name, createdAt: SyncTime.date(created), updatedAt: updated))
            }
        }
        return true
    }

    /// The text a field keeps when a pulled row is taken: this phone's own
    /// when the server's is just its cleaned copy (the person's text is
    /// never altered by its own echo, also when another field of the row
    /// changed elsewhere), the server's otherwise.
    /// With `cap` (site-derived text, trimmed in the pushed copy): also when
    /// it is the trimmed copy of this phone's (task 241 item (c)).
    private func typed(_ mine: String, _ theirs: String, cap: Int? = nil) -> String {
        if SyncText.clean(mine) == theirs { return mine }
        if let cap, Self.siteText(mine, cap) == theirs { return mine }
        return theirs
    }

    private func typed(optional mine: String?, _ theirs: String?, cap: Int? = nil) -> String? {
        guard let mine, let theirs else { return theirs }
        return typed(mine, theirs, cap: cap)
    }

    /// Removes the local row with this ID, leaving no tombstone (the server
    /// already holds the deletion, or never held the row).
    func remove(_ table: SyncTable, id: String) {
        guard let uuid = UUID(uuidString: id) else { return }
        switch table {
        case .calendarLinks: if let row = link(uuid) { context.delete(row) }
        case .sites: if let row = site(uuid) { context.delete(row) }
        case .savedItems: if let row = saved(uuid) { context.delete(row) }
        case .listItems: if let row = item(uuid) { context.delete(row) }
        case .listenLinks: if let row = listen(uuid) { context.delete(row) }
        }
    }

    // MARK: Settings

    /// Each synced setting as this phone holds it, with the time of its
    /// last change (`SyncTime.starter` when never changed). A zip or colour
    /// the server would refuse is sent as none. The AI mode is its stored
    /// value (none is `my_list`); the interests are the pushed COPY, cleaned
    /// by the server's hidden-character rule (`SyncText.clean`; none is
    /// ""), while the stored text stays exactly as typed (task 247). Whether
    /// that copy can be sent is `unsendable(_:)`'s.
    func settings() -> [SyncSettingKey: SyncSetting] {
        let row = SkyStore(context: context).settings()
        let zip: SyncValue = row.zip.flatMap { TodayModel.isValidZip($0) ? SyncValue.text($0) : nil } ?? .null
        let hue: SyncValue = row.hudHue.flatMap { $0.isFinite ? SyncValue.number(min(max($0, 0), 360)) : nil } ?? .null
        let light: SyncValue = row.hudLightness.flatMap { $0.isFinite ? SyncValue.number(min(max($0, 0), 1)) : nil } ?? .null
        let mode = row.aiModeRaw.flatMap(AIMode.init(rawValue:)) ?? .myList
        return [
            .zip: SyncSetting(value: zip, updatedAt: settingTime(row.zipChangedAt)),
            .hudHue: SyncSetting(value: hue, updatedAt: settingTime(row.hudHueChangedAt)),
            .hudLightness: SyncSetting(value: light, updatedAt: settingTime(row.hudLightnessChangedAt)),
            .aiMode: SyncSetting(value: .text(mode.rawValue), updatedAt: settingTime(row.aiModeChangedAt)),
            .aiInterests: SyncSetting(value: .text(SyncText.clean(row.aiInterestsText ?? "")), updatedAt: settingTime(row.aiInterestsChangedAt)),
        ]
    }

    /// Why a setting as this phone holds it now cannot be sent, or nil when
    /// it can: the interests are `.tooLong` when their cleaned copy is over
    /// `SyncCaps.aiInterests` UTF-16 units (held, never cut: the person's
    /// text is not altered), `.invalid` if still not clean (it cannot be,
    /// once cleaned; kept as a guard). The other settings always can.
    func unsendable(_ key: SyncSettingKey) -> SyncHold? {
        guard key == .aiInterests else { return nil }
        let cleaned = SyncText.clean(SkyStore(context: context).settings().aiInterestsText ?? "")
        if !SyncText.isClean(cleaned) { return .invalid }
        return cleaned.utf16.count > SyncCaps.aiInterests ? .tooLong : nil
    }

    /// Sets a setting's time of change to the server's (ms), changing
    /// nothing else (task 241 round 2: a setting not changed since its push
    /// takes the time the server stored, held to its clock). Not `take`:
    /// that also decides the value (the AI mode's own rule, the zip's
    /// place).
    func setTime(_ key: SyncSettingKey, _ ms: Int) {
        let row = SkyStore(context: context).settings()
        let at = SyncTime.date(ms)
        switch key {
        case .zip: if row.zipChangedAt != at { row.zipChangedAt = at }
        case .hudHue: if row.hudHueChangedAt != at { row.hudHueChangedAt = at }
        case .hudLightness: if row.hudLightnessChangedAt != at { row.hudLightnessChangedAt = at }
        case .aiMode: if row.aiModeChangedAt != at { row.aiModeChangedAt = at }
        case .aiInterests: if row.aiInterestsChangedAt != at { row.aiInterestsChangedAt = at }
        }
    }

    /// Takes a setting from the server, with its time. False when the value
    /// is not one this build keeps.
    @discardableResult
    func take(_ key: SyncSettingKey, _ setting: SyncSetting) -> Bool {
        let store = SkyStore(context: context)
        let row = store.settings()
        let at = SyncTime.date(setting.updatedAt)
        switch key {
        case .zip:
            let zip: String?
            switch setting.value {
            case .null: zip = nil
            case .text(let value) where TodayModel.isValidZip(value): zip = value
            default: return false
            }
            store.setZip(zip, syncedAt: at)
        case .hudHue:
            switch setting.value {
            case .null: row.hudHue = nil
            case let value: guard let number = value.number, number.isFinite else { return false }
                row.hudHue = min(max(number, 0), 360)
            }
            row.hudHueChangedAt = at
        case .hudLightness:
            switch setting.value {
            case .null: row.hudLightness = nil
            case let value: guard let number = value.number, number.isFinite else { return false }
                row.hudLightness = min(max(number, 0), 1)
            }
            row.hudLightnessChangedAt = at
        case .aiInterests:
            // Never null on the wire; a null is not one this build keeps.
            guard let text = setting.value.text else { return false }
            let mine = row.aiInterestsText ?? ""
            // The echo of this phone's own push (its cleaned copy) keeps the
            // text as typed.
            let kept = SyncText.clean(mine) == text ? mine : text
            if mine != kept { row.aiInterestsText = kept }
            if row.aiInterestsChangedAt != at { row.aiInterestsChangedAt = at }
        case .aiMode:
            guard let mode = setting.value.text.flatMap(AIMode.init(rawValue:)) else { return false }
            // Data only (THE HARD RULE): the stored choice, nothing else. Let
            // AI Search with no interest on this phone, as it is now, reads
            // as Use My List, the phone's own rule (task 244): kept so,
            // with the server's time (never a new one, so it is never pushed
            // back over the other phone's choice), and taken again by the
            // next pull once interests are here (the engine applies the
            // interests of a pull first).
            let kept: AIMode = mode == .aiSearch && InterestList.parse(row.aiInterestsText ?? "").interests.isEmpty ? .myList : mode
            let stored = row.aiModeRaw.flatMap(AIMode.init(rawValue:)) ?? .myList
            if stored != kept { row.aiModeRaw = kept.rawValue }
            if row.aiModeChangedAt != at { row.aiModeChangedAt = at }
        }
        return true
    }

    /// The AI mode and the interests as stored, to tell whether a pull
    /// changed them (`SyncChanges.ai`).
    func aiSettings() -> (mode: String?, interests: String?) {
        let row = SkyStore(context: context).settings()
        return (row.aiModeRaw, row.aiInterestsText)
    }

    // MARK: Helpers

    private func link(_ id: UUID) -> CalendarLink? {
        first(FetchDescriptor<CalendarLink>(predicate: #Predicate { $0.id == id }))
    }

    private func site(_ id: UUID) -> Site? {
        first(FetchDescriptor<Site>(predicate: #Predicate { $0.id == id }))
    }

    private func saved(_ id: UUID) -> SavedItem? {
        first(FetchDescriptor<SavedItem>(predicate: #Predicate { $0.id == id }))
    }

    private func item(_ id: UUID) -> ListItem? {
        first(FetchDescriptor<ListItem>(predicate: #Predicate { $0.id == id }))
    }

    private func listen(_ id: UUID) -> ListenLink? {
        first(FetchDescriptor<ListenLink>(predicate: #Predicate { $0.id == id }))
    }

    private func first<T: PersistentModel>(_ descriptor: FetchDescriptor<T>) -> T? {
        var descriptor = descriptor
        descriptor.fetchLimit = 1
        return (try? context.fetch(descriptor))?.first
    }

    private func fetch<T: PersistentModel>(_ type: T.Type) -> [T] {
        (try? context.fetch(FetchDescriptor<T>())) ?? []
    }

    /// A row's time as the server takes it.
    private func time(_ date: Date) -> Int {
        SyncTime.clamped(SyncTime.ms(date))
    }

    private func settingTime(_ date: Date?) -> Int {
        date.map(time) ?? SyncTime.starter
    }
}

/// How a saved article this phone never synced meets the server's notes
/// (task 242). The launch migration's rule (`SyncRekey.mergedNotes`: the
/// other text after a blank line, unless one already holds the other as
/// whole paragraphs) appended every remote version beside the one merged
/// before, and merged back the echo of this phone's own push. What is
/// remembered on the row's mark stops that: the server's notes last joined
/// here and at which edge, and the notes last sent with their time.
///
/// THE RULE above every choice here: repeated text is acceptable, lost text
/// is not. Whenever a case is in doubt, the server's text is appended.
@MainActor
enum SyncNotes {
    static let joiner = "\n\n"

    struct Merge: Equatable {
        /// The notes to keep.
        let notes: String
        /// The server's notes now joined to this phone's as one block, to
        /// remember (`SyncMark.notesJoined`); nil when no such block can be
        /// told apart (nothing was appended, or the two were one text).
        let joined: String?
        /// Where `joined` stands: true at the start, false at the end, nil
        /// when it is the whole note (`SyncMark.notesJoinedFirst`).
        let joinedFirst: Bool?
    }

    /// - `local`: this phone's notes as they are now (own text, and the
    ///   block joined before, if any).
    /// - `incoming`: the server's notes.
    /// - `joined`, `joinedFirst`: the server's notes this phone last joined
    ///   to its own, and where (true: the start, false: the end, nil: they
    ///   were the whole note, or where is not known).
    /// - `echo`: the notes this phone sent (cleaned, as pushed) when the
    ///   server's row is not later than the time they were sent
    ///   (`SyncMark.echo(at:)`), else nil.
    /// - `incomingFirst`: where the server's block goes when no block joined
    ///   before is found (the take branch puts the server's text first).
    ///
    /// The server's notes equal to `echo` are this phone's own: nothing of
    /// another phone's is in them, so `local` stays as it is (a trim made
    /// since stays a trim). Otherwise, the block joined before gives way to
    /// `incoming` only where it was joined: the whole note when it stood
    /// alone; else exactly at the remembered edge, joiner included. Never
    /// searched for inside the text and never at the other edge, so a block
    /// the person has edited, moved or typed again stays, and `incoming` is
    /// appended as before. Nothing this phone's own text holds is removed.
    static func merge(local: String, incoming: String, joined: String?, joinedFirst: Bool?, echo: String?, incomingFirst: Bool) -> Merge {
        if let echo, SyncText.clean(incoming) == SyncText.clean(echo) {
            return Merge(notes: local, joined: joined, joinedFirst: joinedFirst)
        }
        var own = local
        var first = incomingFirst
        if let joined, !isBlank(joined) {
            if same(local, joined) {
                own = ""
            } else if joinedFirst == false, let rest = dropping(suffix: joiner + joined, from: local) {
                own = rest
                first = false
            } else if joinedFirst == true, let rest = dropping(prefix: joined + joiner, from: local) {
                own = rest
                first = true
            }
        }
        let notes = first ? SyncRekey.mergedNotes(kept: incoming, other: own) : SyncRekey.mergedNotes(kept: own, other: incoming)
        // A block is remembered only where it stands apart: the server's
        // text appended beside this phone's, or alone where this phone had
        // none. When one text held the other, nothing is remembered, so
        // this phone's text can never be taken for a remote block.
        if isBlank(own) {
            let alone = !isBlank(incoming) && same(notes, incoming)
            return Merge(notes: notes, joined: alone ? incoming : nil, joinedFirst: nil)
        }
        let block = first ? incoming + joiner + own : own + joiner + incoming
        let remembered = !isBlank(incoming) && same(notes, block)
        return Merge(notes: notes, joined: remembered ? incoming : nil, joinedFirst: remembered ? first : nil)
    }

    private static func isBlank(_ text: String) -> Bool {
        SyncText.clean(text).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Equal unit by unit (not by canonical equivalence: the block must be
    /// the very text joined).
    private static func same(_ a: String, _ b: String) -> Bool {
        a.utf16.elementsEqual(b.utf16)
    }

    /// `text` without `suffix`, when it ends with it unit by unit. The
    /// suffix starts with the joiner, so the cut falls just before an ASCII
    /// line feed, never inside a character.
    private static func dropping(suffix: String, from text: String) -> String? {
        let units = Array(text.utf16), tail = Array(suffix.utf16)
        guard units.count > tail.count, units.suffix(tail.count).elementsEqual(tail) else { return nil }
        return String(decoding: units.prefix(units.count - tail.count), as: UTF16.self)
    }

    /// `text` without `prefix`, when it starts with it unit by unit (the
    /// prefix ends with the joiner).
    private static func dropping(prefix: String, from text: String) -> String? {
        let units = Array(text.utf16), head = Array(prefix.utf16)
        guard units.count > head.count, units.prefix(head.count).elementsEqual(head) else { return nil }
        return String(decoding: units.dropFirst(head.count), as: UTF16.self)
    }

    // MARK: Whole paragraphs (ruling 3)

    /// The text's paragraphs, cleaned (`SyncText.clean`): runs of lines
    /// between blank lines (a line of only white space is blank), each
    /// without the white space at its two ends. Lines are split at U+000A
    /// only, so a CR LF stays inside its line.
    nonisolated static func paragraphs(_ text: String) -> [String] {
        var out: [String] = []
        var current: [String] = []
        func close() {
            if !current.isEmpty {
                out.append(current.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines))
                current = []
            }
        }
        for line in SyncText.clean(text).unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false) {
            let string = String(String.UnicodeScalarView(line))
            if string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                close()
            } else {
                current.append(string)
            }
        }
        close()
        return out
    }

    /// True when `small`'s paragraphs appear in `big` as a run of whole
    /// paragraphs, in order (equal texts included). A text inside a word or
    /// inside a line never counts. False when `small` has no paragraph.
    nonisolated static func holds(_ big: String, _ small: String) -> Bool {
        let whole = paragraphs(big), part = paragraphs(small)
        guard !part.isEmpty, part.count <= whole.count else { return false }
        for start in 0...(whole.count - part.count) where whole[start..<(start + part.count)].elementsEqual(part) {
            return true
        }
        return false
    }
}
