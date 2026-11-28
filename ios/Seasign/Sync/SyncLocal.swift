import Foundation
import SwiftData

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
        }
        return out
    }

    /// The row as it is pushed, or nil when it cannot be sent as it is (an
    /// address the server would refuse, a site or saved article whose ID is
    /// not its address's, a title or name that is empty once cleaned). Text
    /// is cleaned and clipped to the server's caps first; where that changes
    /// what is stored, the stored row takes the cleaned text too, so both
    /// sides hold the same (its time is left as it was).
    func outgoing(_ table: SyncTable, id: String) -> SyncRow? {
        switch table {
        case .calendarLinks:
            guard let uuid = UUID(uuidString: id), let row = link(uuid),
                  SyncAddress.isCalendarAddress(row.url),
                  let name = SyncText.prepare(row.name, maxUnits: SyncCaps.calendarName, minUnits: 1)
            else { return nil }
            if name != row.name { row.name = name }
            return SyncRow(id: id, updatedAt: time(row.updatedAt ?? row.createdAt), fields: [
                "name": .text(name),
                "url": .text(row.url),
                "createdAt": .int(time(row.createdAt)),
            ])
        case .sites:
            guard let uuid = UUID(uuidString: id), let row = site(uuid),
                  row.id == SyncIDs.site(url: row.url),
                  SyncAddress.isWebAddress(row.url),
                  row.feedUrl.map(SyncAddress.isWebAddress) ?? true,
                  let title = SyncText.prepare(row.title, maxUnits: SyncCaps.siteTitle),
                  let category = SyncText.prepare(row.category, maxUnits: SyncCaps.siteCategory)
            else { return nil }
            if title != row.title { row.title = title }
            if category != row.category { row.category = category }
            return SyncRow(id: id, updatedAt: time(row.updatedAt ?? row.createdAt), fields: [
                "url": .text(row.url),
                "title": .text(title),
                "category": .text(category),
                "mode": .text(row.mode.rawValue),
                "feedUrl": row.feedUrl.map(SyncValue.text) ?? .null,
                "createdAt": .int(time(row.createdAt)),
            ])
        case .savedItems:
            guard let uuid = UUID(uuidString: id), let row = saved(uuid),
                  row.id == SyncIDs.saved(link: row.link),
                  SyncAddress.isWebAddress(row.link),
                  let title = SyncText.prepare(row.title, maxUnits: SyncCaps.savedTitle),
                  let source = SyncText.prepare(row.source, maxUnits: SyncCaps.savedSource),
                  let category = SyncText.prepare(row.category, maxUnits: SyncCaps.savedCategory),
                  let notes = SyncText.prepare(row.notes, maxUnits: SyncCaps.savedNotes)
            else { return nil }
            let excerpt = row.excerpt.flatMap { SyncText.prepare($0, maxUnits: SyncCaps.savedExcerpt) }
            let isAI = row.originRaw == FeedOrigin.ai.rawValue
            let interest = isAI ? row.interest.flatMap { SyncText.prepare($0, maxUnits: SyncCaps.savedInterest) } : nil
            if title != row.title { row.title = title }
            if source != row.source { row.source = source }
            if category != row.category { row.category = category }
            if notes != row.notes { row.notes = notes }
            if excerpt != row.excerpt { row.excerpt = excerpt }
            if isAI, interest != row.interest { row.interest = interest }
            let dateSource = FeedDateSource(rawValue: row.dateSourceRaw) ?? .published
            return SyncRow(id: id, updatedAt: time(row.updatedAt), fields: [
                "link": .text(row.link),
                "title": .text(title),
                "source": .text(source),
                "published": .int(min(max(SyncTime.ms(row.published), 0), SyncTime.latest)),
                "dateSource": .text(dateSource.rawValue),
                "excerpt": excerpt.map(SyncValue.text) ?? .null,
                "category": .text(category),
                "notes": .text(notes),
                "savedAt": .int(time(row.savedAt)),
                "origin": .text(isAI ? FeedOrigin.ai.rawValue : FeedOrigin.site.rawValue),
                "interest": interest.map(SyncValue.text) ?? .null,
            ])
        case .listItems:
            guard let uuid = UUID(uuidString: id), let row = item(uuid),
                  let title = SyncText.prepare(row.title, maxUnits: SyncCaps.listTitle, minUnits: 1)
            else { return nil }
            if title != row.title { row.title = title }
            return SyncRow(id: id, updatedAt: time(row.updatedAt), fields: [
                "kind": .text(row.kind.rawValue),
                "title": .text(title),
                "isDone": .bool(row.isDone),
                "createdAt": .int(time(row.createdAt)),
            ])
        }
    }

    /// Takes a live row from the server: updates the local row with that ID,
    /// or adds it. Returns false, changing nothing, when the row is not one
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
                if local.name != name { local.name = name }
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
                if local.title != title { local.title = title }
                if local.category != category { local.category = category }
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
            if local.title != title { local.title = title }
            if local.source != source { local.source = source }
            local.published = SyncTime.date(published)
            if local.dateSourceRaw != dateSource.rawValue { local.dateSourceRaw = dateSource.rawValue }
            if local.excerpt != excerpt { local.excerpt = excerpt }
            if local.category != category { local.category = category }
            if local.notes != notes { local.notes = notes }
            local.savedAt = SyncTime.date(savedAt)
            let originRaw = origin == .ai ? FeedOrigin.ai.rawValue : nil
            if local.originRaw != originRaw { local.originRaw = originRaw }
            if local.interest != interest { local.interest = interest }
            local.updatedAt = updated
        case .listItems:
            guard let kind = fields["kind"]?.text.flatMap(ListKind.init(rawValue:)), let title = fields["title"]?.text,
                  let isDone = fields["isDone"]?.bool, let created = fields["createdAt"]?.int
            else { return false }
            if let local = item(uuid) {
                if local.kindRaw != kind.rawValue { local.kindRaw = kind.rawValue }
                if local.title != title { local.title = title }
                if local.isDone != isDone { local.isDone = isDone }
                local.createdAt = SyncTime.date(created)
                local.updatedAt = updated
            } else {
                let item = ListItem(id: uuid, kind: kind, title: title, isDone: isDone, createdAt: SyncTime.date(created))
                item.updatedAt = updated
                context.insert(item)
            }
        }
        return true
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
        }
    }

    /// True when rows of `table` have unsaved changes (text cleaned for a push).
    func hasChangedRows(_ table: SyncTable) -> Bool {
        context.changedModelsArray.contains { model in
            switch table {
            case .calendarLinks: model is CalendarLink
            case .sites: model is Site
            case .savedItems: model is SavedItem
            case .listItems: model is ListItem
            }
        }
    }

    // MARK: Settings

    /// Each synced setting as this phone holds it, with the time of its
    /// last change (`SyncTime.starter` when never changed). A value the
    /// server would refuse is sent as none.
    func settings() -> [SyncSettingKey: SyncSetting] {
        let row = SkyStore(context: context).settings()
        let zip: SyncValue = row.zip.flatMap { TodayModel.isValidZip($0) ? SyncValue.text($0) : nil } ?? .null
        let hue: SyncValue = row.hudHue.flatMap { $0.isFinite ? SyncValue.number(min(max($0, 0), 360)) : nil } ?? .null
        let light: SyncValue = row.hudLightness.flatMap { $0.isFinite ? SyncValue.number(min(max($0, 0), 1)) : nil } ?? .null
        return [
            .zip: SyncSetting(value: zip, updatedAt: settingTime(row.zipChangedAt)),
            .hudHue: SyncSetting(value: hue, updatedAt: settingTime(row.hudHueChangedAt)),
            .hudLightness: SyncSetting(value: light, updatedAt: settingTime(row.hudLightnessChangedAt)),
        ]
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
        }
        return true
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
