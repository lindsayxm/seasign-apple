import Foundation
import SwiftData

/// Reads and writes the calendar links (user store) and the cached events
/// (cache store) in SwiftData.
@MainActor
struct EventsStore {
    let context: ModelContext

    /// The links in the order they were added, at most `EventsModel.maxLinks`
    /// (the most `POST /v1/calendar/events` takes). Sync can leave more in
    /// the store (task 237: this phone's own links the account had no room
    /// for, beside the account's ten); the rest stay stored, unshown and
    /// unsent, until one of the first is removed.
    func links() -> [CalendarLink] {
        let all = (try? context.fetch(FetchDescriptor<CalendarLink>())) ?? []
        let sorted = all.sorted {
            ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString)
        }
        return Array(sorted.prefix(EventsModel.maxLinks))
    }

    /// Saves a new link. Returns false, with nothing stored, if it could not be written.
    func insert(_ link: CalendarLink) -> Bool {
        context.insert(link)
        return save()
    }

    /// Deletes a link. Returns false, with the link still stored, if that could not be written.
    /// The deletion is kept for sync when another phone may hold the link
    /// (`SyncLedger`, task 237).
    func delete(_ link: CalendarLink, now: Date = Date()) -> Bool {
        SyncLedger.recordDeletion(.calendarLinks, id: link.id, at: now, in: context)
        context.delete(link)
        return save()
    }

    /// The cached events, if there are any and they still decode.
    func cachedEvents() -> EventsSnapshot? {
        guard let row = try? context.fetch(FetchDescriptor<CachedEvents>()).first else { return nil }
        return try? JSONDecoder().decode(EventsSnapshot.self, from: row.payload)
    }

    /// Replaces the cache with `snapshot`, or empties it when nil.
    func cache(_ snapshot: EventsSnapshot?) {
        for cached in (try? context.fetch(FetchDescriptor<CachedEvents>())) ?? [] {
            context.delete(cached)
        }
        if let snapshot, let payload = try? JSONEncoder().encode(snapshot) {
            context.insert(CachedEvents(payload: payload, fetchedAt: snapshot.fetchedAt))
        }
        _ = save()
    }

    private func save() -> Bool {
        do {
            try context.save()
            return true
        } catch {
            // Keep memory and the store in step: drop what could not be written.
            context.rollback()
            return false
        }
    }
}
