import Foundation
import SwiftData

/// Reads and writes the zip setting and the cached sky in SwiftData.
@MainActor
struct SkyStore {
    let context: ModelContext

    /// The zip a fresh install starts with: downtown Chicago, on Lake Michigan.
    /// It is only written when the settings row is first created, so a zip the
    /// user later changes or removes stays as they left it.
    static let defaultZip = "60611"

    /// The single settings row, created if it does not exist yet.
    func settings() -> Settings {
        if let existing = try? context.fetch(FetchDescriptor<Settings>()).first {
            return existing
        }
        let created = Settings(zip: Self.defaultZip)
        context.insert(created)
        try? context.save()
        return created
    }

    var zip: String? {
        settings().zip
    }

    /// Stores a new zip and drops any cached sky that belongs to another one.
    /// A change is stamped for sync (`Settings.zipChangedAt`, task 237);
    /// `syncedAt` is the server's time for a zip sync took from it.
    func setZip(_ zip: String?, syncedAt: Date? = nil, now: Date = Date()) {
        let settings = settings()
        if let syncedAt {
            settings.zip = zip
            settings.zipChangedAt = syncedAt
        } else if settings.zip != zip {
            settings.zip = zip
            settings.zipChangedAt = now
        }
        for cached in (try? context.fetch(FetchDescriptor<CachedSky>())) ?? [] where cached.zip != zip {
            context.delete(cached)
        }
        try? context.save()
    }

    /// The cached sky for `zip`, if there is one and it still decodes.
    func cachedSky(for zip: String) -> SkySnapshot? {
        let rows = (try? context.fetch(FetchDescriptor<CachedSky>())) ?? []
        guard let row = rows.first(where: { $0.zip == zip }) else { return nil }
        return try? JSONDecoder().decode(SkySnapshot.self, from: row.payload)
    }

    /// Replaces the cache with `snapshot`.
    func cache(_ snapshot: SkySnapshot) {
        guard let payload = try? JSONEncoder().encode(snapshot) else { return }
        for cached in (try? context.fetch(FetchDescriptor<CachedSky>())) ?? [] {
            context.delete(cached)
        }
        context.insert(CachedSky(zip: snapshot.zip, payload: payload, fetchedAt: snapshot.fetchedAt))
        try? context.save()
    }
}
