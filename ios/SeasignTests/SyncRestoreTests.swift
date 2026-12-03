import Foundation
import HTTPTypes
import SwiftData
import Testing

@testable import Seasign

// Task 241, the phone side: sync after a database restore. The fake server
// models the real one (api/src/lib/sync-store.ts): the three-part cursor
// `<revision>.<floor>.<epoch>`, `resetReason` as `resetReasonFor` decides,
// a D1 Time Travel restore (`snapshot()`, `restore(to:)`: everything rolls
// back, the epoch too) and the runbook's step (`runbookStep()`). The rule
// above every case: a row a person still wants is never removed on a guess,
// and lost text is never acceptable; repeated text is.
//
// The contract (memory/architecture.md, "Sync after a database restore"),
// with the lead's rulings: rows are removed by absence only after a full
// pull that a `tombstones_dropped` reset of the STORED cursor started, every
// page under that reset's epoch, and not cut short or restarted; any other
// full pull removes nothing and uploads what the server lacks; a cycle pulls
// before it pushes; settings are pushed again when the epoch changes, and a
// server setting older than the one held as synced is never taken.

private func ms(_ date: Date) -> Int { SyncTime.ms(date) }

private func reading(_ link: String) -> ReadingItem {
    ReadingItem(link: link, title: "A headline", source: "Example", published: Date(timeIntervalSince1970: 1_795_000_000), dateSource: .published, excerpt: nil, category: "Sci")
}

private final class Gets: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int { lock.withLock { count += 1; return count } }
}

@Suite(.serialized) @MainActor struct SyncRestoreTests {
    let server = SyncFakeServer()
    let clock = SyncTestClock()
    let lists = SyncFakeServer.path(.listItems)

    private func titles(_ phone: SyncTestPhone) -> [String] { phone.listTitles() }
    private func serverTitles() -> [String] { server.live(.listItems).values.compactMap { $0.values["title"] as? String }.sorted() }

    private func cycles(_ phone: SyncTestPhone, _ count: Int = 3) async {
        for _ in 0..<count {
            clock.advance(120)
            await phone.sync()
        }
    }

    /// Pushes of every kind over a few quiet cycles.
    private func quietPushes(_ phone: SyncTestPhone) async -> Int {
        await cycles(phone, 1)
        server.clearRequests()
        await cycles(phone, 4)
        return server.requests.filter { $0.method == .post }.count
    }

    // MARK: Ruling 1: a cycle pulls before it pushes

    @Test func aCyclePullsBeforeItPushes() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        await phone.sync()
        _ = phone.addItem("Buy milk")
        server.clearRequests()
        await phone.sync()
        let methods = server.requests.filter { $0.path == lists }.map(\.method)
        #expect(methods == [.get, .post, .get], "\(methods)")
    }

    // MARK: Restores

    /// A restore to an empty database, then the runbook's step: every
    /// pull is answered `restored`; nothing is removed, everything goes up
    /// again, settings included.
    @Test func aRestoreToEmptyRemovesNothingAndUploadsEverything() async throws {
        let empty = server.snapshot()
        let phone = try SyncTestPhone(server: server, clock: clock)
        _ = EventsStore(context: phone.context).insert(CalendarLink(name: "Family", url: "https://cal.example.com/family-secret.ics", createdAt: clock.now))
        for i in 0..<3 { _ = phone.addItem("Mine \(i)") }
        for i in 0..<2 { phone.saved.save(reading("https://news.example.com/empty-\(i)")) }
        for row in phone.savedItems() {
            row.notes = "my notes on \(row.link)"
            row.updatedAt = clock.now
        }
        SkyStore(context: phone.context).setZip("10001", now: clock.now)
        try phone.context.save()
        await cycles(phone, 2)
        server.restore(to: empty)
        server.runbookStep()
        await cycles(phone)
        #expect(phone.links().count == 1)
        #expect(phone.sites().count == 3)
        #expect(phone.items().count == 5)
        #expect(phone.savedItems().count == 2 && phone.savedItems().allSatisfy { $0.notes.hasPrefix("my notes on") })
        #expect(server.live(.calendarLinks).count == 1)
        #expect(server.live(.sites).count == 3)
        #expect(server.live(.listItems).count == 5)
        #expect(server.live(.savedItems).count == 2)
        #expect(server.setting("zip")?.value as? String == "10001")
        #expect(await quietPushes(phone) == 0)
    }

    /// The second task-237 review's probe (probeRestoreToEarlierPointKeepsRowsAddedSince),
    /// with the runbook's step after the restore: the rows added since the
    /// restore point are kept and go up again.
    @Test func aRestoreToAnEarlierPointKeepsRowsAddedSince() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        for i in 0..<20 { _ = phone.addItem("Old \(i)") }
        for i in 0..<6 { phone.saved.save(reading("https://news.example.com/older-\(i)")) }
        await phone.sync()
        let point = server.snapshot()
        clock.advance(3600)
        for i in 0..<4 { _ = phone.addItem("New \(i)") }
        phone.saved.save(reading("https://news.example.com/new-with-notes"))
        let new = try #require(phone.savedItems().first { $0.link.hasSuffix("new-with-notes") })
        new.notes = "notes I wrote today"
        new.updatedAt = clock.now
        _ = EventsStore(context: phone.context).insert(CalendarLink(name: "Family", url: "https://cal.example.com/family-secret.ics", createdAt: clock.now))
        _ = EventsStore(context: phone.context).insert(CalendarLink(name: "Work", url: "https://cal.example.com/work-secret.ics", createdAt: clock.now))
        try phone.context.save()
        await phone.sync()
        #expect(server.live(.listItems).count == 24)
        server.restore(to: point)
        server.runbookStep()
        await cycles(phone)
        #expect(phone.items().count == 24, "list items left: \(phone.items().count)")
        #expect(phone.savedItems().count == 7, "saved left: \(phone.savedItems().count)")
        #expect(phone.savedItems().contains { $0.notes == "notes I wrote today" })
        #expect(phone.links().count == 2)
        #expect(server.live(.listItems).count == 24)
        #expect(server.live(.savedItems).count == 7)
        #expect(server.live(.calendarLinks).count == 2)
    }

    private func restoreScenario(echoBeforeRestore: Bool) async throws -> SyncTestPhone {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        for i in 0..<20 { _ = phone.addItem("Old \(i)") }
        for i in 0..<6 { phone.saved.save(reading("https://news.example.com/older-\(i)")) }
        await phone.sync()
        await phone.sync()
        let point = server.snapshot()
        clock.advance(3600)
        for i in 0..<4 { _ = phone.addItem("New \(i)") }
        phone.saved.save(reading("https://news.example.com/new-with-notes"))
        let new = try #require(phone.savedItems().first { $0.link.hasSuffix("new-with-notes") })
        new.notes = "notes I wrote today"
        new.updatedAt = clock.now
        try phone.context.save()
        await phone.sync()
        if echoBeforeRestore { clock.advance(120); await phone.sync() }
        #expect(server.live(.listItems).count == 24)
        server.restore(to: point)
        server.runbookStep()
        await cycles(phone)
        return phone
    }

    /// probeRestoreAfterEchoRemovesNewestRows, with the step.
    @Test func aRestoreAfterTheEchoKeepsTheNewestRows() async throws {
        let phone = try await restoreScenario(echoBeforeRestore: true)
        #expect(phone.items().count == 24)
        #expect(phone.savedItems().contains { $0.notes == "notes I wrote today" })
        #expect(server.live(.listItems).count == 24)
    }

    /// probeRestoreInsideCursorLagNeverReuploads, with the step: a second
    /// phone gets everything.
    @Test func aRestoreInsideTheCursorLagStillUploadsEverything() async throws {
        let phone = try await restoreScenario(echoBeforeRestore: false)
        #expect(phone.items().count == 24)
        #expect(server.live(.listItems).count == 24)
        let second = try SyncTestPhone(server: server, clock: clock, seeded: false)
        await second.sync()
        #expect(second.items().count == 24)
        #expect(second.savedItems().contains { $0.notes == "notes I wrote today" })
    }

    /// A row edited after the restore point: the restored server returns
    /// its older copy at an older time than this phone knows the server held.
    /// The edit is kept and goes up again; never replaced by the older copy.
    @Test func aRowEditedAfterTheRestorePointKeepsItsEdit() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let item = phone.addItem("Draft")
        await cycles(phone, 2)
        let point = server.snapshot()
        clock.advance(3600)
        item.title = "Final"
        item.updatedAt = clock.now
        try phone.context.save()
        await cycles(phone, 2)
        #expect(serverTitles() == ["Final"])
        server.restore(to: point)
        server.runbookStep()
        await cycles(phone)
        #expect(titles(phone) == ["Final"])
        #expect(serverTitles() == ["Final"])
        #expect(await quietPushes(phone) == 0)
    }

    /// An article removed, then saved again with notes, after which the
    /// server is restored to a point that holds its older deletion: the
    /// article saved again stays, with its notes, and goes up again.
    @Test func anArticleSavedAgainAfterTheRestorePointIsKept() async throws {
        let link = "https://news.example.com/saved-again"
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let saved = phone.saved
        #expect(saved.save(reading(link)))
        await cycles(phone, 2)
        #expect(saved.remove(try #require(saved.entries.first).id))
        await cycles(phone, 2)
        #expect(server.live(.savedItems).isEmpty && server.stored(.savedItems).count == 1, "premise: the deletion is stored")
        let point = server.snapshot()
        clock.advance(3600)
        let again = phone.saved
        #expect(again.save(reading(link)))
        let row = try #require(phone.savedItems().first)
        row.notes = "saved again"
        row.updatedAt = clock.now
        try phone.context.save()
        await cycles(phone, 2)
        #expect(server.live(.savedItems).count == 1)
        server.restore(to: point)
        server.runbookStep()
        await cycles(phone)
        #expect(phone.savedItems().map(\.notes) == ["saved again"])
        #expect(server.live(.savedItems).values.first?.values["notes"] as? String == "saved again")
    }

    // MARK: Removal by absence: only on a tombstones_dropped reset of the stored cursor

    /// A phone away past the tombstones' lifetime (no restore): the full
    /// pull its stored cursor's `tombstones_dropped` reset started removes
    /// only what was deleted elsewhere; a row changed here, a row added
    /// here, and the others stay.
    @Test func aPhoneAwayPastTheTombstoneLifetimeRemovesOnlyWhatWasDeleted() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let gone = phone.addItem("Deleted elsewhere")
        let changed = phone.addItem("Deleted elsewhere, changed here")
        for i in 0..<5 { _ = phone.addItem("Kept \(i)") }
        await cycles(phone, 2)
        server.write(.listItems, ["id": SyncIDs.wire(gone.id), "updatedAt": ms(clock.now) + 1000, "deleted": true])
        server.write(.listItems, ["id": SyncIDs.wire(changed.id), "updatedAt": ms(clock.now) + 1000, "deleted": true])
        server.dropTombstones()
        clock.advance(3600)
        changed.title = "Changed here, later"
        changed.updatedAt = clock.now
        let added = phone.addItem("Added here")
        try phone.context.save()
        await cycles(phone, 2)
        let left = Set(phone.items().map(\.id))
        #expect(!left.contains(gone.id))
        #expect(left.contains(changed.id) && left.contains(added.id))
        #expect(left.count == 7)
        #expect(serverTitles().count == 7)
        #expect(serverTitles().contains("Changed here, later"))
    }

    private func phoneWithADroppedDeletion() async throws -> (SyncTestPhone, ListItem) {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let gone = phone.addItem("Deleted elsewhere")
        for i in 0..<7 { _ = phone.addItem("Kept \(i)") }
        await cycles(phone, 2)
        server.write(.listItems, ["id": SyncIDs.wire(gone.id), "updatedAt": ms(clock.now) + 1000, "deleted": true])
        server.dropTombstones()
        return (phone, gone)
    }

    /// Ruling 2: the full pull a `tombstones_dropped` reset started is cut
    /// short (a 503 on its second page): the permission is gone; the full
    /// pull that follows removes nothing (the row whose deletion was
    /// dropped comes back from this phone: the accepted cost).
    @Test func aCutLicensedFullPullLosesThePermission() async throws {
        let (phone, gone) = try await phoneWithADroppedDeletion()
        server.pageRows = 2
        // The stored cursor's reset, page 1, then page 2 fails.
        server.failNext(503, path: lists, skipping: 2)
        await phone.sync()
        #expect(phone.items().count == 8)
        server.pageRows = nil
        clock.advance(3600)
        await cycles(phone, 2)
        #expect(phone.items().contains { $0.id == gone.id })
        #expect(phone.items().count == 8)
        #expect(serverTitles().count == 8)
    }

    /// A restore while a `tombstones_dropped` full pull is cut short: the
    /// licensed pull is cut after its first page, then the server is
    /// restored to a point before a row this phone added, and the step
    /// runs. The permission is gone: nothing is removed, that row goes up
    /// again.
    @Test func aRestoreWhileALicensedFullPullIsCutShortRemovesNothing() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let gone = phone.addItem("Deleted elsewhere")
        for i in 0..<7 { _ = phone.addItem("Kept \(i)") }
        await cycles(phone, 2)
        let point = server.snapshot()
        clock.advance(60)
        let late = phone.addItem("Added after the point")
        await cycles(phone, 2)
        #expect(server.live(.listItems).count == 9)
        server.write(.listItems, ["id": SyncIDs.wire(gone.id), "updatedAt": ms(clock.now) + 1000, "deleted": true])
        server.dropTombstones()
        server.pageRows = 2
        // The stored cursor's reset (tombstones_dropped), page 1, then page 2 fails.
        server.failNext(503, path: lists, skipping: 2)
        clock.advance(120)
        await phone.sync()
        #expect(phone.items().count == 9, "removed while cut short")
        server.restore(to: point)
        server.runbookStep()
        server.pageRows = nil
        clock.advance(3600)
        await cycles(phone, 2)
        let left = Set(phone.items().map(\.id))
        #expect(left.contains(late.id) && left.contains(gone.id))
        #expect(left.count == 9)
        #expect(serverTitles().contains("Added after the point"))
        #expect(serverTitles().count == 9)
    }

    /// An epoch change between two pages of a licensed full pull (the
    /// runbook's step lands meanwhile): the next page is answered
    /// `restored`, the permission is gone, nothing is removed.
    @Test func anEpochChangeMidPullCancelsThePermission() async throws {
        let (phone, gone) = try await phoneWithADroppedDeletion()
        server.pageRows = 2
        let gets = Gets()
        let path = lists
        server.onRequest = { [server] method, requested in
            guard method == .get, requested == path else { return }
            // 1: the stored cursor (reset), 2: page 1 from "0", 3: page 2.
            if gets.next() == 3 { server.runbookStep() }
        }
        await phone.sync()
        server.onRequest = nil
        server.pageRows = nil
        #expect(phone.items().contains { $0.id == gone.id })
        #expect(phone.items().count == 8)
        await cycles(phone, 2)
        #expect(phone.items().count == 8)
        #expect(serverTitles().count == 8)
    }

    /// A page of a licensed full pull showing another epoch than the reset
    /// that granted it (no reset in between: the step lands between the
    /// reset and the first page from "0"): the permission is gone.
    @Test func aFirstPageUnderAnotherEpochCancelsThePermission() async throws {
        let (phone, gone) = try await phoneWithADroppedDeletion()
        let gets = Gets()
        let path = lists
        server.onRequest = { [server] method, requested in
            guard method == .get, requested == path else { return }
            if gets.next() == 2 { server.runbookStep() }
        }
        await phone.sync()
        server.onRequest = nil
        #expect(phone.items().contains { $0.id == gone.id })
        #expect(phone.items().count == 8)
    }

    /// Ruling 4: a stored cursor of "0" (an old build's empty collection, a
    /// 400, a stale answer) is a full pull the phone started itself: it
    /// removes nothing, even when tombstones were dropped.
    @Test func aStoredZeroCursorRemovesNothing() async throws {
        let (phone, gone) = try await phoneWithADroppedDeletion()
        phone.defaults.set("0", forKey: SyncEngine.cursorKeyPrefix + SyncTable.listItems.rawValue)
        await cycles(phone, 2)
        #expect(phone.items().contains { $0.id == gone.id })
        #expect(phone.items().count == 8)
    }

    // MARK: Old stored cursors

    /// A cursor an older build stored in the two-part form, and a bare
    /// revision: carried on unchanged until the step; then answered
    /// `restored`, and after a restore to an earlier point nothing is
    /// removed.
    @Test(arguments: ["twoPart", "bare"])
    func anOldStoredCursorCarriesOnAndIsAnsweredRestored(_ form: String) async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        for i in 0..<5 { _ = phone.addItem("Old \(i)") }
        await cycles(phone, 2)
        let point = server.snapshot()
        clock.advance(60)
        _ = phone.addItem("Late")
        await cycles(phone, 2)
        let key = SyncEngine.cursorKeyPrefix + SyncTable.listItems.rawValue
        let stored = try #require(phone.cursor(.listItems))
        let parts = stored.split(separator: ".")
        #expect(parts.count == 3, "a three-part cursor stored: \(stored)")
        let old = form == "twoPart" ? "\(parts[0]).\(parts[1])" : String(parts[0])
        phone.defaults.set(old, forKey: key)
        // Epoch 0 on both sides: an incremental pull, no reset.
        server.write(.listItems, ["id": UUID().uuidString.lowercased(), "updatedAt": ms(clock.now), "kind": "do", "title": "From elsewhere", "isDone": false, "createdAt": ms(clock.now)])
        server.clearRequests()
        await phone.sync()
        #expect(titles(phone).contains("From elsewhere"))
        #expect(server.requests.filter { $0.method == .get && $0.path == lists }.count == 1)
        // An old cursor again, then a restore to before "Late" and the step.
        phone.defaults.set(old, forKey: key)
        server.restore(to: point)
        server.runbookStep()
        await cycles(phone)
        #expect(titles(phone).contains("Late"))
        #expect(phone.items().count == 7, "rows left: \(titles(phone))")
        #expect(serverTitles().count == 7)
        #expect(serverTitles().contains("Late"))
    }

    // MARK: Settings

    /// The settings epoch changes (a restore and the step): every setting
    /// this phone holds as synced goes up again with its own time, never
    /// replaced by the older value the restored server holds.
    @Test func settingsAfterARestoreArePushedAgain() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        SkyStore(context: phone.context).setZip("10001", now: clock.now)
        await cycles(phone, 1)
        #expect(server.setting("zip")?.value as? String == "10001")
        let point = server.snapshot()
        clock.advance(3600)
        SkyStore(context: phone.context).setZip("94110", now: clock.now)
        await cycles(phone, 1)
        #expect(server.setting("zip")?.value as? String == "94110")
        server.restore(to: point)
        server.runbookStep()
        await cycles(phone, 2)
        #expect(phone.settings().zip == "94110")
        #expect(server.setting("zip")?.value as? String == "94110")
        #expect(await quietPushes(phone) == 0)
    }

    /// Ruling 3: with no step (the epoch the same), a restored server's
    /// older setting is still never taken over the one held as synced.
    @Test func anOlderServerSettingIsNeverTaken() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        SkyStore(context: phone.context).setZip("10001", now: clock.now)
        await cycles(phone, 1)
        let point = server.snapshot()
        clock.advance(3600)
        SkyStore(context: phone.context).setZip("94110", now: clock.now)
        await cycles(phone, 1)
        server.restore(to: point)
        await cycles(phone, 2)
        #expect(phone.settings().zip == "94110")
        #expect(server.setting("zip")?.value as? String == "94110")
    }

    /// Interests the server cannot read are not pushed again because of an
    /// epoch change (the push would be a 503); the rest go.
    @Test func anEpochChangeLeavesUnreadableInterestsAlone() async throws {
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let settings = phone.settings()
        settings.aiInterestsText = "tide pools"
        settings.aiInterestsChangedAt = clock.now
        SkyStore(context: phone.context).setZip("10001", now: clock.now)
        try phone.context.save()
        await cycles(phone, 1)
        #expect(server.setting("aiInterests")?.value as? String == "tide pools")
        let point = server.snapshot()
        clock.advance(3600)
        SkyStore(context: phone.context).setZip("94110", now: clock.now)
        await cycles(phone, 1)
        // Restored to a point that holds the interests, which the server
        // cannot read now (its key changed): named in `unreadable`.
        server.interestsKeyMissing = true
        server.restore(to: point)
        server.runbookStep()
        server.clearRequests()
        await cycles(phone, 2)
        let pushed = server.pushes("/v1/sync/settings").compactMap(\.json)
        #expect(pushed.allSatisfy { $0["aiInterests"] == nil })
        #expect(server.setting("zip")?.value as? String == "94110")
        #expect(phone.settings().aiInterestsText == "tide pools")
    }

    // MARK: The server's clamp

    /// The server's clock behind the phone's: it holds each time back to
    /// its own, so this phone's echo is older than the time it sent. Quiet
    /// cycles push nothing, before and after a restore.
    @Test func aServerClockBehindThePhonesCausesNoPushLoop() async throws {
        server.clockSource = { [clock] in ms(clock.now) - 60_000 }
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        _ = phone.addItem("Buy milk")
        phone.saved.save(reading("https://news.example.com/clamp"))
        SkyStore(context: phone.context).setZip("10001", now: clock.now)
        await cycles(phone, 2)
        #expect(await quietPushes(phone) == 0)
        let point = server.snapshot()
        clock.advance(60)
        let item = try #require(phone.items().first)
        item.title = "Buy oat milk"
        item.updatedAt = clock.now
        try phone.context.save()
        await cycles(phone, 2)
        server.restore(to: point)
        server.runbookStep()
        await cycles(phone, 3)
        #expect(titles(phone) == ["Buy oat milk"])
        #expect(serverTitles() == ["Buy oat milk"])
        #expect(await quietPushes(phone) == 0)
    }

    // MARK: Item (f): the same calendar link on two phones

    /// Two phones add the same calendar (one as webcal) under the same name
    /// (equal once cleaned, round 2 ruling 4): after a few cycles each holds
    /// one row, the earlier one, and the server one live row. A row with
    /// unsent changes is never removed meanwhile.
    @Test func theSameCalendarLinkOnTwoPhonesBecomesOneRow() async throws {
        let a = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let b = try SyncTestPhone(server: server, clock: clock, seeded: false)
        _ = EventsStore(context: a.context).insert(CalendarLink(name: "Family", url: "https://cal.example.com/family-secret.ics", createdAt: clock.now))
        clock.advance(60)
        _ = EventsStore(context: b.context).insert(CalendarLink(name: "Fam\u{200b}ily", url: "webcal://cal.example.com/family-secret.ics", createdAt: clock.now))
        await a.sync()
        // B's own row cannot go up yet (its push gets a 503): it is never
        // removed while unsent, even though A's row was created first.
        server.failNext(503, path: SyncFakeServer.path(.calendarLinks), skipping: 1)
        await b.sync()
        #expect(b.links().count == 2, "a row with unsent changes was removed")
        for _ in 0..<3 {
            clock.advance(120)
            await a.sync()
            await b.sync()
        }
        let kept = try #require(a.links().first)
        #expect(a.links().count == 1 && b.links().count == 1)
        #expect(kept.name == "Family" && b.links().first?.id == kept.id)
        #expect(server.live(.calendarLinks).count == 1)
        #expect(await quietPushes(a) == 0)
        #expect(SyncEngine.calendarKey(" webcal://cal.example.com/x.ics\n") == SyncEngine.calendarKey("HTTPS://cal.example.com/x.ics"))
        #expect(SyncEngine.calendarKey("https://cal.example.com/X.ics") != SyncEngine.calendarKey("https://cal.example.com/x.ics"))
        #expect(await quietPushes(b) == 0)
    }

    /// Round 2 ruling 4: the same link under two names is two calendars to
    /// the person (each name was chosen): both stay, on both phones and on
    /// the server.
    @Test func theSameCalendarLinkUnderTwoNamesStaysTwoRows() async throws {
        let a = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let b = try SyncTestPhone(server: server, clock: clock, seeded: false)
        _ = EventsStore(context: a.context).insert(CalendarLink(name: "Family", url: "https://cal.example.com/family-secret.ics", createdAt: clock.now))
        clock.advance(60)
        _ = EventsStore(context: b.context).insert(CalendarLink(name: "Family (B)", url: "webcal://cal.example.com/family-secret.ics", createdAt: clock.now))
        for _ in 0..<4 {
            clock.advance(120)
            await a.sync()
            await b.sync()
        }
        #expect(Set(a.links().map(\.name)) == ["Family", "Family (B)"])
        #expect(Set(b.links().map(\.name)) == ["Family", "Family (B)"])
        #expect(server.live(.calendarLinks).count == 2)
        #expect(await quietPushes(a) == 0)
    }

    /// Item (f): the row kept (created first) cannot go up (the server
    /// refuses it: held): the other phone's copy, synced, is never deleted
    /// for it, or the server and that phone would lose the calendar.
    @Test func aDuplicateIsNeverRemovedForAKeptRowTheServerLacks() async throws {
        let a = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let b = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let first = CalendarLink(name: "Family", url: "https://cal.example.com/held.ics", createdAt: clock.now)
        _ = EventsStore(context: a.context).insert(first)
        server.refusedIDs = [SyncIDs.wire(first.id)]
        clock.advance(60)
        _ = EventsStore(context: b.context).insert(CalendarLink(name: "Family", url: "https://cal.example.com/held.ics", createdAt: clock.now))
        for _ in 0..<3 {
            clock.advance(120)
            await b.sync()
            await a.sync()
        }
        #expect(a.marks().first { $0.rowID == SyncIDs.wire(first.id) }?.hold == .refused, "premise: the kept row is held")
        #expect(a.links().count == 2)
        #expect(b.links().count == 1)
        #expect(server.live(.calendarLinks).count == 1)
    }

    /// Item (c) on a row held as too long by a build before it (its title or
    /// excerpt over the cap): the hold is looked at again and the row goes
    /// up trimmed, with no change made here.
    @Test func aRowHeldForItsExcerptBeforeTrimmingGoesUp() async throws {
        let conjunct = "\u{0915}\u{094D}\u{0937}"
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        // 1400 characters, 4200 UTF-16 units: over the excerpt cap (task 264).
        let longExcerpt = String(repeating: conjunct, count: 1400)
        phone.saved.save(ReadingItem(link: "https://news.example.com/held-before", title: "T", source: "S", published: Date(timeIntervalSince1970: 1_795_000_000), dateSource: .published, excerpt: longExcerpt, category: "Sci"))
        let row = try #require(phone.savedItems().first)
        let mark = SyncMark(table: SyncTable.savedItems.rawValue, rowID: SyncIDs.wire(row.id))
        mark.holdAt = SyncTime.clamped(ms(row.updatedAt))
        mark.holdRaw = SyncHold.tooLong.rawValue
        phone.context.insert(mark)
        try phone.context.save()
        await cycles(phone, 2)
        #expect(server.live(.savedItems).count == 1)
        #expect(phone.engine.heldTooLong.isEmpty)
        #expect(await quietPushes(phone) == 0)
    }

    // MARK: Item (c): site-derived text is trimmed in the pushed copy

    /// An article's title and excerpt and a site's title longer than the
    /// server takes: the pushed copy is trimmed at whole characters, the row
    /// is not held, the phone keeps the full text, and nothing more goes.
    @Test func siteDerivedTextIsTrimmedNotHeld() async throws {
        let conjunct = "\u{0915}\u{094D}\u{0937}"
        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let longTitle = String(repeating: "t", count: 700)
        // 1400 characters, 4200 UTF-16 units: over the excerpt cap (task 264).
        let longExcerpt = String(repeating: conjunct, count: 1400)
        phone.saved.save(ReadingItem(link: "https://news.example.com/long", title: "Short", source: "Example", published: Date(timeIntervalSince1970: 1_795_000_000), dateSource: .published, excerpt: longExcerpt, category: "Sci"))
        // Longer than the phone's own title limit (300 characters), as an
        // older build or another path may have stored it.
        let stored = try #require(phone.savedItems().first)
        stored.title = longTitle
        try phone.context.save()
        let siteTitle = String(repeating: "s", count: 300)
        _ = FeedStore(context: phone.context).insert(Site(url: "https://blog.example.com/", title: siteTitle, category: "Sci", mode: .feed, feedUrl: nil, createdAt: clock.now))
        await cycles(phone, 2)
        #expect(phone.engine.heldTooLong.isEmpty)
        let row = try #require(server.live(.savedItems).values.first)
        #expect(row.values["title"] as? String == String(repeating: "t", count: SyncCaps.savedTitle))
        #expect(row.values["excerpt"] as? String == String(repeating: conjunct, count: SyncCaps.savedExcerpt / 3))
        let site = try #require(server.live(.sites).values.first)
        #expect(site.values["title"] as? String == String(repeating: "s", count: SyncCaps.siteTitle))
        #expect(phone.savedItems().first?.title == longTitle && phone.savedItems().first?.excerpt == longExcerpt)
        #expect(phone.sites().first?.title == siteTitle)
        #expect(await quietPushes(phone) == 0)
        #expect(phone.savedItems().first?.title == longTitle)
    }

    /// Task 265: an excerpt as long as the feed gives (2000 characters,
    /// task 264) reaches the server whole, as plain letters and as 2000
    /// emoji (4000 UTF-16 units, the cap exactly). Fails if the phone's cap
    /// (`SyncCaps.savedExcerpt`) falls back below 4000.
    @Test func aFeedLengthExcerptIsPushedWhole() async throws {
        let letters = String(repeating: "a", count: 2000)
        // U+1F600: one scalar, two UTF-16 units, nothing joined to it.
        let emoji = String(repeating: "\u{1F600}", count: 2000)
        #expect(letters.count == 2000 && letters.utf16.count == 2000)
        #expect(emoji.count == 2000 && emoji.utf16.count == 4000)
        #expect(SyncText.clean(emoji) == emoji && SyncText.isClean(emoji), "premise: nothing in it is taken out")

        let phone = try SyncTestPhone(server: server, clock: clock, seeded: false)
        let links = ["https://news.example.com/long-letters": letters, "https://news.example.com/long-emoji": emoji]
        for (link, excerpt) in links {
            phone.saved.save(ReadingItem(link: link, title: "A headline", source: "Example", published: Date(timeIntervalSince1970: 1_795_000_000), dateSource: .published, excerpt: excerpt, category: "Sci"))
            #expect(phone.savedItems().first { $0.link == link }?.excerpt == excerpt, "premise: the phone keeps it whole")
        }
        await cycles(phone, 2)
        #expect(phone.engine.heldTooLong.isEmpty)
        for (link, excerpt) in links {
            let row = try #require(server.live(.savedItems)[SyncIDs.wire(SyncIDs.saved(link: link))])
            let pushed = row.values["excerpt"] as? String
            #expect(pushed == excerpt, "\(link): \(pushed?.count ?? 0) characters, \(pushed?.utf16.count ?? 0) units on the server")
        }
    }
}
