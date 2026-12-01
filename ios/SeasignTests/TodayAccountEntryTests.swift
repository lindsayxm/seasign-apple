import Foundation
import Security
import SwiftData
import SwiftUI
import Testing

@testable import Seasign

/// Task 260, through Today itself (hosted, in memory, every request
/// stubbed): the first-open prompt shows once with no session, Not now is
/// remembered, and each way into Settings on Today (the settings button,
/// "Add your calendar... ↑", "Follow sites", the zip prompt) shows the
/// sign-in prompt, or the zip code alone, without a session, and Settings
/// with one. The flag lives in a `UserDefaults` of the test's own.
@Suite(.serialized) @MainActor struct TodayAccountEntryTests {
    private let size = CGSize(width: 402, height: 874)

    private struct Today {
        let hosted: HostedView
        let defaults: UserDefaults
        let context: ModelContext
        let feed: FeedModel
    }

    private func host(_ h: AccountHarness, zip: String? = "60601", starter: Bool = false, defaults: UserDefaults = AccountGateTests.freshDefaults()) async throws -> Today {
        let context = try inMemoryContext()
        // A fresh install's starter sites, list items and Listen links.
        if starter {
            StarterContent.seed(context, now: Date())
            try context.save()
        }
        if let zip { SkyStore(context: context).setZip(zip) }
        let zone: @MainActor () -> TimeZone = { .current }
        let today = TodayModel(api: stubbedSkyAPI(), context: context)
        // A fresh store starts with the default zip.
        if zip == nil { today.clearZip() }
        let events = EventsModel(api: stubbedCalendarAPI(CalendarStub()), context: context, timeZone: zone)
        let google = GoogleCalendarModel(
            api: stubbedCalendarAPI(CalendarStub()), context: context, config: nil,
            tokens: InMemoryGoogleTokenStore(), timeZone: zone
        )
        let feed = FeedModel(api: stubbedFeedAPI(FeedStub()), context: context)
        let ai = AISearchModel(
            api: stubbedDiscoverAPI(DiscoverStub(), session: h.memory),
            context: context,
            keyStore: InMemoryKeyStore(),
            sessionStore: h.memory,
            feed: feed
        )
        let view = TodayView()
            .environment(\.firstOpenPromptDefaults, FirstOpenPrompt.Defaults(value: defaults))
            .environment(today)
            .environment(events)
            .environment(google)
            .environment(feed)
            .environment(SavedModel(context: context))
            .environment(ai)
            .environment(h.account)
            .environment(try ListenModel.sample(context: context))
            .environment(MainTabs())
            .modelContext(context)
            // The app in the foreground, as at launch (a hosted window's own
            // scene phase is not active).
            .environment(\.scenePhase, .active)
        let hosted = HostedView(view, size: size)
        await hosted.settle()
        return Today(hosted: hosted, defaults: defaults, context: context, feed: feed)
    }

    /// Settles until `condition` holds, up to about three seconds.
    private func waitUntil(_ hosted: HostedView, _ condition: (HostedView) -> Bool) async {
        for _ in 0..<30 {
            if condition(hosted) { return }
            await hosted.settle()
        }
    }

    private func activate(_ hosted: HostedView, _ label: String) throws {
        let element = try #require(hosted.control(label), "\(label) not found in \(hosted.elements().map(\.label))")
        _ = element.object.accessibilityActivate()
    }

    /// Activates `label` on Today and waits for the locked prompt, then
    /// closes it with Not now.
    private func expectLockedPrompt(_ hosted: HostedView, from label: String) async throws {
        try activate(hosted, label)
        await waitUntil(hosted) { $0.element(AccountPromptWords.lockedHeadline) != nil }
        #expect(hosted.element(AccountPromptWords.lockedHeadline) != nil, "\(label) did not show the prompt")
        for control in ["Calendar link", "Web page address", "Link", "AI search"] {
            #expect(hosted.control(control) == nil, "\(control) shown from \(label) without a session")
        }
        try activate(hosted, AccountPromptWords.notNow)
        await waitUntil(hosted) { $0.element(AccountPromptWords.lockedHeadline) == nil }
        #expect(hosted.element(AccountPromptWords.lockedHeadline) == nil)
    }

    /// A fresh install with no session: the first-open prompt shows; Not
    /// now leaves Today usable and is remembered; then every way into
    /// Settings shows the locked prompt, and the first-open one never comes
    /// back.
    @Test func freshInstallPromptsOnceThenEveryWayInAsksToSignIn() async throws {
        let h = AccountHarness()
        let t = try await host(h)
        defer { t.hosted.close() }
        await waitUntil(t.hosted) { $0.element(AccountPromptWords.firstOpenHeadline) != nil }
        #expect(t.hosted.element(AccountPromptWords.firstOpenHeadline) != nil)
        #expect(t.hosted.control("Calendar link") == nil)
        try activate(t.hosted, AccountPromptWords.notNow)
        await waitUntil(t.hosted) { $0.element(AccountPromptWords.firstOpenHeadline) == nil }
        #expect(t.hosted.element(AccountPromptWords.firstOpenHeadline) == nil)
        #expect(FirstOpenPrompt.isDone(t.defaults))
        #expect(h.apple.requests.isEmpty)
        // Today is usable: its controls are there.
        #expect(t.hosted.element("Settings") != nil)

        try await expectLockedPrompt(t.hosted, from: "Settings")
        try await expectLockedPrompt(t.hosted, from: EventsColumn.calendarPromptLabel)
        try await expectLockedPrompt(t.hosted, from: "Follow sites in Settings to see headlines here")
        #expect(t.hosted.element(AccountPromptWords.firstOpenHeadline) == nil)
    }

    /// A fresh install with the starter content: the prompt shows, and
    /// after Not now the starter sites, list items and Listen links are all
    /// still there (Today usable with them).
    @Test func notNowKeepsTheStarterContent() async throws {
        let h = AccountHarness()
        let t = try await host(h, starter: true)
        defer { t.hosted.close() }
        let sites = try t.context.fetchCount(FetchDescriptor<Site>())
        let items = try t.context.fetchCount(FetchDescriptor<ListItem>())
        let listen = try t.context.fetchCount(FetchDescriptor<ListenLink>())
        #expect(sites == StarterContent.sites.count && sites > 0)
        #expect(items == StarterContent.listItems.count && items > 0)
        // The Listen sample Today is hosted with adds its own links too.
        #expect(listen >= StarterContent.listenLinks.count && listen > 0)
        await waitUntil(t.hosted) { $0.element(AccountPromptWords.firstOpenHeadline) != nil }
        #expect(t.hosted.element(AccountPromptWords.firstOpenHeadline) != nil)
        try activate(t.hosted, AccountPromptWords.notNow)
        await waitUntil(t.hosted) { $0.element(AccountPromptWords.firstOpenHeadline) == nil }
        #expect(FirstOpenPrompt.isDone(t.defaults))
        #expect(try t.context.fetchCount(FetchDescriptor<Site>()) == sites)
        #expect(try t.context.fetchCount(FetchDescriptor<ListItem>()) == items)
        #expect(try t.context.fetchCount(FetchDescriptor<ListenLink>()) == listen)
        #expect(t.feed.sites.count == sites)
        #expect(t.hosted.element("Settings") != nil)
    }

    /// Answered before (the flag is set): no prompt at launch.
    @Test func anAnsweredPromptIsNotShownAgain() async throws {
        let defaults = AccountGateTests.freshDefaults()
        FirstOpenPrompt.markDone(defaults)
        let t = try await host(AccountHarness(), defaults: defaults)
        defer { t.hosted.close() }
        await t.hosted.settle()
        await t.hosted.settle()
        #expect(t.hosted.element(AccountPromptWords.firstOpenHeadline) == nil)
    }

    /// No session and no zip: the zip prompt opens the zip code alone.
    @Test func theZipPromptOpensTheZipCodeWithoutASession() async throws {
        let defaults = AccountGateTests.freshDefaults()
        FirstOpenPrompt.markDone(defaults)
        let t = try await host(AccountHarness(), zip: nil, defaults: defaults)
        defer { t.hosted.close() }
        try activate(t.hosted, EventsColumn.zipPromptLabel)
        await waitUntil(t.hosted) { $0.control("Zip code") != nil }
        #expect(t.hosted.control("Zip code")?.isEnabled == true)
        #expect(t.hosted.element(AccountPromptWords.lockedHeadline) == nil)
        #expect(t.hosted.control("Calendar link") == nil)
    }

    /// Signed in: no prompt at launch (and the flag is set, so signing out
    /// later never brings it back); the settings button opens Settings.
    @Test func signedInTheSettingsButtonOpensSettings() async throws {
        let h = AccountHarness(token: .sample)
        let t = try await host(h)
        defer { t.hosted.close() }
        await t.hosted.settle()
        #expect(t.hosted.element(AccountPromptWords.firstOpenHeadline) == nil)
        #expect(FirstOpenPrompt.isDone(t.defaults))
        try activate(t.hosted, "Settings")
        await waitUntil(t.hosted) { $0.control("Calendar link") != nil }
        #expect(t.hosted.control("Calendar link")?.isEnabled == true)
        #expect(t.hosted.element(AccountPromptWords.lockedHeadline) == nil)
    }

    /// The Keychain cannot be read: no first-open prompt, and the settings
    /// button opens nothing of Settings.
    @Test func anUnreadableKeychainShowsNoPromptAndNoSettings() async throws {
        let store = InMemorySessionTokenStore(.sample)
        store.setFailure(KeychainFailure(status: errSecInteractionNotAllowed))
        let h = AccountHarness(store: store)
        let t = try await host(h)
        defer { t.hosted.close() }
        await t.hosted.settle()
        #expect(t.hosted.element(AccountPromptWords.firstOpenHeadline) == nil)
        #expect(!FirstOpenPrompt.isDone(t.defaults))
        try activate(t.hosted, "Settings")
        await waitUntil(t.hosted) { $0.element(AccountPromptWords.unreadableHeadline) != nil }
        #expect(t.hosted.element(AccountPromptWords.unreadableHeadline) != nil)
        #expect(t.hosted.control("Calendar link") == nil)
        #expect(t.hosted.control("Continue with Apple") == nil)
        #expect(store.stored == .sample)
    }
}
