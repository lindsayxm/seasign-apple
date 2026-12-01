import Foundation
import SwiftData

/// Reads and writes the Listen links (user store) and the cached rows (cache
/// store) in SwiftData.
@MainActor
struct ListenStore {
    let context: ModelContext

    /// Every link in the order it was added.
    func allLinks() -> [ListenLink] {
        let all = (try? context.fetch(FetchDescriptor<ListenLink>())) ?? []
        return all.sorted {
            ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString)
        }
    }

    /// Saves a new link. Returns false, with nothing stored, if it could not
    /// be written. A deletion of the same link still waiting for sync is
    /// dropped (task 252, as `FeedStore.insert`): the link is there again.
    func insert(_ link: ListenLink) -> Bool {
        SyncLedger.forgetDeletion(.listenLinks, id: link.id, in: context)
        context.insert(link)
        return save()
    }

    /// Deletes the link with this ID. Returns false, with the link still
    /// stored, if that could not be written. The deletion is kept for sync
    /// in the same save (`SyncLedger`, task 252): a Listen link's ID is the
    /// same on every phone, so another phone or the server may hold it.
    func delete(id: UUID, now: Date = Date()) -> Bool {
        let rows = allLinks().filter { $0.id == id }
        guard !rows.isEmpty else { return true }
        SyncLedger.recordDeletion(.listenLinks, id: id, at: now, in: context)
        for row in rows { context.delete(row) }
        return save()
    }

    func state() -> ListenState? {
        guard let row = try? context.fetch(FetchDescriptor<CachedListenState>()).first else { return nil }
        return try? JSONDecoder().decode(ListenState.self, from: row.payload)
    }

    /// Replaces the stored state, or empties it when nil.
    func setState(_ state: ListenState?, now: Date) {
        for row in (try? context.fetch(FetchDescriptor<CachedListenState>())) ?? [] {
            context.delete(row)
        }
        if let state, let payload = try? JSONEncoder().encode(state) {
            context.insert(CachedListenState(payload: payload, fetchedAt: state.refreshedAt ?? now))
        }
        _ = save()
    }

    private func save() -> Bool {
        do {
            try context.save()
            return true
        } catch {
            context.rollback()
            return false
        }
    }
}
