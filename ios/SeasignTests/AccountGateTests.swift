import Foundation
import Observation
import Security
import SwiftData
import SwiftUI
import Testing

@testable import Seasign

/// Task 260: an account before changing settings. The gate's rules (every
/// way into Settings, the zip code free, the first-open prompt) and, through
/// a hosted `SettingsCover` over a real `AccountModel` (`AccountHarness`),
/// what the person sees as the session changes: sign-in from the prompt
/// opens Settings; a cancelled or failed one leaves the prompt; sign-out, an
/// ended session and a deletion lock Settings at once with the data kept and
/// no AI search; an unreadable Keychain opens nothing.
@Suite(.serialized) @MainActor struct AccountGateTests {
    private let discover = DiscoverStub()
    private let feedStub = FeedStub()

    // MARK: The rules

    @Test func theDecisionForEachSession() {
        #expect(SettingsGate.decision(for: .present) == .settings)
        #expect(SettingsGate.decision(for: .absent) == .signIn)
        #expect(SettingsGate.decision(for: .unknown) == .unreadable)

        #expect(SettingsGate.screen(origin: .wayIntoSettings, session: .present) == .settings)
        #expect(SettingsGate.screen(origin: .wayIntoSettings, session: .absent) == .prompt(.locked))
        #expect(SettingsGate.screen(origin: .wayIntoSettings, session: .unknown) == .prompt(.unreadable))
        // The first-open prompt never becomes Settings: it closes.
        #expect(SettingsGate.screen(origin: .firstOpen, session: .present) == .close)
        #expect(SettingsGate.screen(origin: .firstOpen, session: .absent) == .prompt(.firstOpen))
        #expect(SettingsGate.screen(origin: .firstOpen, session: .unknown) == .prompt(.unreadable))
    }

    /// Every way into Settings (the settings button, "Add your calendar...
    /// ↑", "Follow sites", the zip prompt, the day screen's Open Settings,
    /// `-debugOpenSettings`) shows Settings only with a session. Without one
    /// each shows the prompt, except the zip prompt, which opens the zip
    /// code alone (free).
    @Test(arguments: [SessionStatus.present, .absent, .unknown])
    func everyWayIntoSettingsIsGated(_ session: SessionStatus) {
        #expect(SettingsEntry.allCases.count == 6)
        for entry in SettingsEntry.allCases {
            switch SettingsGate.route(entry, session: session) {
            case .cover:
                let screen = SettingsGate.screen(origin: .wayIntoSettings, session: session)
                #expect((screen == .settings) == (session == .present), "\(entry)")
                if session != .present {
                    #expect(entry != .zipPrompt, "the zip prompt opens the zip code alone without a session")
                }
            case .zipSheet:
                #expect(entry == .zipPrompt, "\(entry)")
                #expect(session != .present)
            }
        }
        // With a session the zip prompt opens Settings, as every other way in.
        #expect(SettingsGate.route(.zipPrompt, session: .present) == .cover)
    }

    /// Once per install, only with no session (not while unknown, never
    /// with one), never over another cover, in the background or on another
    /// page.
    @Test func theFirstOpenPromptRule() {
        #expect(FirstOpenPrompt.shows(session: .absent, done: false, coverOpen: false, appActive: true, todayShowing: true))
        #expect(!FirstOpenPrompt.shows(session: .unknown, done: false, coverOpen: false, appActive: true, todayShowing: true))
        #expect(!FirstOpenPrompt.shows(session: .present, done: false, coverOpen: false, appActive: true, todayShowing: true))
        #expect(!FirstOpenPrompt.shows(session: .absent, done: true, coverOpen: false, appActive: true, todayShowing: true))
        #expect(!FirstOpenPrompt.shows(session: .absent, done: false, coverOpen: true, appActive: true, todayShowing: true))
        #expect(!FirstOpenPrompt.shows(session: .absent, done: false, coverOpen: false, appActive: false, todayShowing: true))
        #expect(!FirstOpenPrompt.shows(session: .absent, done: false, coverOpen: false, appActive: true, todayShowing: false))
    }

    /// A fresh install (or an update from a build before the prompt) has no
    /// flag; once marked it stays.
    @Test func theFirstOpenFlagIsKept() {
        let defaults = Self.freshDefaults()
        #expect(!FirstOpenPrompt.isDone(defaults))
        FirstOpenPrompt.markDone(defaults)
        #expect(FirstOpenPrompt.isDone(defaults))
        #expect(defaults.bool(forKey: FirstOpenPrompt.doneKey))
    }

    /// The zip code changes with no session: the same editor and save path
    /// as Settings (the zip sheet's `ZipCodeSection`).
    @Test func theZipChangesWithoutASession() async throws {
        let h = AccountHarness()
        #expect(h.account.sessionStatus == .absent)
        let today = TodayModel(api: stubbedSkyAPI(), context: try inMemoryContext())
        let editor = ZipEditor(model: today)
        editor.type("1a0-0019")
        #expect(editor.text == "10001")
        #expect(await editor.save())
        #expect(today.zip == "10001")
        #expect(h.account.sessionStatus == .absent)
    }

    // MARK: Through the cover

    /// The models Settings reads, in memory, with AI search on the
    /// harness's session (searches go to `discover`).
    private struct Models {
        let context: ModelContext
        let today: TodayModel
        let feed: FeedModel
        let events: EventsModel
        let google: GoogleCalendarModel
        let ai: AISearchModel
        let listen: ListenModel
    }

    private func models(_ h: AccountHarness) throws -> Models {
        let context = try inMemoryContext()
        // A colour chosen, so Default has something to undo.
        SkyStore(context: context).setHUDColour(hue: 200, lightness: 0.2)
        let row = SkyStore(context: context).settings()
        row.aiModeRaw = AIMode.aiSearch.rawValue
        row.aiInterestsText = "tide pools"
        row.aiProviderRaw = AIKeyProvider.openai.rawValue
        row.aiConfirmedProvidersRaw = AIKeyProvider.openai.rawValue
        try context.save()
        let feed = try FeedModel.sample(context: context)
        let ai = AISearchModel(
            api: stubbedDiscoverAPI(discover, session: h.memory),
            context: context,
            keyStore: InMemoryKeyStore([.openai: APIKey(typed: fakeKey)!]),
            sessionStore: h.memory,
            feed: feed
        )
        ai.setAppActive(true)
        // As the app wires it (`SeasignApp.liveAccount`).
        h.account.onSessionChange = { [weak ai] in ai?.refreshSessionStatus() }
        return Models(
            context: context,
            today: TodayModel(api: stubbedSkyAPI(), context: context),
            feed: feed,
            events: try EventsModel.sample(),
            google: try GoogleCalendarModel.sample(),
            ai: ai,
            listen: try ListenModel.sample(context: context)
        )
    }

    private func cover(_ h: AccountHarness, _ m: Models, origin: SettingsGate.Origin = .wayIntoSettings, defaults: UserDefaults) -> some View {
        SettingsCover(origin: origin)
            .environment(\.firstOpenPromptDefaults, FirstOpenPrompt.Defaults(value: defaults))
            .environment(m.today)
            .environment(m.feed)
            .environment(m.events)
            .environment(m.google)
            .environment(m.ai)
            .environment(m.listen)
            .environment(h.account)
            .modelContext(m.context)
    }

    private func host(_ h: AccountHarness, _ m: Models, defaults: UserDefaults = AccountGateTests.freshDefaults()) async -> HostedView {
        let hosted = HostedView(cover(h, m, defaults: defaults))
        await hosted.settle()
        return hosted
    }

    /// A few of Settings' controls, one per section that changes data.
    private static let settingsControls = ["Web page address", "Calendar link", "Link", "AI search", "Change voice", "Default HUD color", "Zip code"]

    private func showsSettings(_ hosted: HostedView) -> Bool {
        Self.settingsControls.contains { hosted.control($0) != nil }
    }

    private func noSettingsControl(_ hosted: HostedView, _ comment: String = "") {
        for label in Self.settingsControls + [AccountWords.signOut, AccountWords.deleteAccount] {
            #expect(hosted.control(label) == nil, "\(label) is shown without a session \(comment)")
        }
        #expect(hosted.elements().filter { $0.label.hasPrefix("Remove ") }.isEmpty)
    }

    /// No session: the locked prompt (the user's line, what an account
    /// keeps, Apple's button, Change zip code, Not now) and nothing of
    /// Settings.
    @Test func noSessionShowsTheLockedPrompt() async throws {
        let h = AccountHarness()
        let m = try models(h)
        let hosted = await host(h, m)
        defer { hosted.close() }
        #expect(hosted.element(AccountPromptWords.lockedHeadline) != nil)
        #expect(hosted.element(AccountPromptWords.whatItKeeps) != nil)
        #expect(hosted.control("Continue with Apple")?.isEnabled == true)
        #expect(hosted.control(AccountPromptWords.changeZip)?.isEnabled == true)
        #expect(hosted.control(AccountPromptWords.notNow)?.isEnabled == true)
        noSettingsControl(hosted)
        // Nothing of a purchase anywhere.
        for gone in ["Subscription", "Subscribe", "Restore purchases", "Manage subscription"] {
            #expect(!hosted.elements().contains { $0.label.localizedCaseInsensitiveContains(gone) }, "\(gone)")
        }
    }

    /// A session: Settings, everything usable.
    @Test func aSessionShowsSettings() async throws {
        let h = AccountHarness(token: .sample)
        let m = try models(h)
        let hosted = await host(h, m)
        defer { hosted.close() }
        for label in Self.settingsControls {
            let control = try #require(hosted.control(label), "\(label)")
            #expect(control.isEnabled, "\(label)")
        }
        #expect(hosted.element(AccountPromptWords.lockedHeadline) == nil)
    }

    /// The prompt's sign-in (the same action as the Account section's)
    /// turns it into Settings in place.
    @Test func signingInFromThePromptOpensSettings() async throws {
        let h = AccountHarness()
        let m = try models(h)
        let hosted = await host(h, m)
        defer { hosted.close() }
        #expect(!showsSettings(hosted))
        await h.account.signIn()
        await hosted.settle()
        #expect(h.memory.stored?.secret == AccountStub.bearer)
        #expect(hosted.element(AccountPromptWords.lockedHeadline) == nil)
        for label in Self.settingsControls {
            #expect(hosted.control(label)?.isEnabled == true, "\(label)")
        }
    }

    /// A cancelled sign-in leaves the prompt as it was; a failed one leaves
    /// it with the account's note. Settings never opens.
    @Test func aCancelledOrFailedSignInLeavesThePrompt() async throws {
        let h = AccountHarness(apple: [.failure(.cancelled), .failure(.failed)])
        let m = try models(h)
        let hosted = await host(h, m)
        defer { hosted.close() }
        await h.account.signIn()
        await hosted.settle()
        #expect(hosted.element(AccountPromptWords.lockedHeadline) != nil)
        #expect(hosted.control("Continue with Apple")?.isEnabled == true)
        #expect(hosted.element(AccountWords.appleFailed) == nil)
        noSettingsControl(hosted, "after a cancel")

        await h.account.signIn()
        await hosted.settle()
        #expect(hosted.element(AccountPromptWords.lockedHeadline) != nil)
        #expect(hosted.element(AccountWords.appleFailed) != nil)
        noSettingsControl(hosted, "after a failure")
        // The server refusing: its note, still the prompt.
        let refused = AccountStub()
        refused.answer(AccountStub.signIn, AccountStub.noAnswer)
        let h2 = AccountHarness(stub: refused)
        let hosted2 = await host(h2, try models(h2))
        defer { hosted2.close() }
        await h2.account.signIn()
        await hosted2.settle()
        #expect(hosted2.element(AccountWords.noAnswer) != nil)
        noSettingsControl(hosted2, "after no answer")
    }

    /// Signing out with Settings open: Settings goes at once (the prompt
    /// shows), the data stays on the phone and in the models, and AI search
    /// sends nothing.
    @Test func signingOutWithSettingsOpenLocksItAtOnce() async throws {
        let h = AccountHarness(token: .sample)
        let m = try models(h)
        let hosted = await host(h, m)
        defer { hosted.close() }
        #expect(m.ai.isActive)
        await m.ai.searchNow()
        #expect(discover.count == 1)
        let sites = m.feed.sites
        let links = m.events.links
        let listen = m.listen.links
        let zip = m.today.zip
        #expect(!sites.isEmpty && !links.isEmpty && !listen.isEmpty)
        #expect(showsSettings(hosted))

        await h.account.signOut()
        await hosted.settle()
        noSettingsControl(hosted)
        #expect(hosted.element(AccountPromptWords.lockedHeadline) != nil)
        #expect(hosted.control("Continue with Apple") != nil)
        // The data stays and keeps showing.
        #expect(m.feed.sites == sites)
        #expect(m.events.links == links)
        #expect(m.listen.links.map(\.id) == listen.map(\.id))
        #expect(m.today.zip == zip)
        #expect(m.ai.interestsText == "tide pools")
        // No AI search.
        #expect(!m.ai.isActive)
        await m.ai.searchNow()
        await m.ai.refreshIfDue()
        #expect(discover.count == 1)
    }

    /// A 401 ends the session with Settings open: locked at once, with the
    /// account's note on the prompt.
    @Test func anEndedSessionLocksSettingsWithItsNote() async throws {
        let h = AccountHarness(token: .sample)
        let m = try models(h)
        let hosted = await host(h, m)
        defer { hosted.close() }
        #expect(showsSettings(hosted))
        h.account.sessionDidEnd()
        await hosted.settle()
        noSettingsControl(hosted)
        #expect(hosted.element(AccountWords.sessionEnded) != nil)
        #expect(hosted.control("Continue with Apple") != nil)
        await m.ai.searchNow()
        #expect(discover.count == 0)
    }

    /// Deleting the account from Settings works, then the lock applies,
    /// with the deletion's notes on the prompt.
    @Test func aDeletionLocksSettingsWithItsNotes() async throws {
        let stub = AccountStub()
        stub.answer(AccountStub.account, AccountStub.deleted(revoked: false))
        let h = AccountHarness(token: .sample, stub: stub)
        let m = try models(h)
        let hosted = await host(h, m)
        defer { hosted.close() }
        #expect(hosted.control(AccountWords.deleteAccount)?.isEnabled == true)
        await h.account.deleteAccount()
        await hosted.settle()
        #expect(stub.requests(AccountStub.account).count == 1)
        noSettingsControl(hosted)
        #expect(hosted.element(AccountWords.deleted) != nil)
        #expect(hosted.element(AccountWords.appleAccessStillOn) != nil)
        #expect(hosted.element(AccountPromptWords.lockedHeadline) != nil)
    }

    /// The Keychain cannot be read: nothing opens (no Settings, no Apple
    /// button), nothing is lost (the token stays), and Try again reads it
    /// again: a session found opens Settings in place.
    @Test func anUnreadableKeychainOpensNothing() async throws {
        let store = InMemorySessionTokenStore(.sample)
        store.setFailure(KeychainFailure(status: errSecInteractionNotAllowed))
        let h = AccountHarness(store: store)
        let m = try models(h)
        let hosted = await host(h, m)
        defer { hosted.close() }
        #expect(h.account.sessionStatus == .unknown)
        #expect(hosted.element(AccountPromptWords.unreadableHeadline) != nil)
        #expect(hosted.control("Continue with Apple") == nil)
        noSettingsControl(hosted)
        #expect(store.stored == .sample)
        let tryAgain = try #require(hosted.control(AccountPromptWords.tryAgain))
        // Still unreadable: nothing changes.
        _ = tryAgain.object.accessibilityActivate()
        await hosted.settle()
        #expect(hosted.element(AccountPromptWords.unreadableHeadline) != nil)
        noSettingsControl(hosted)

        store.setFailure(nil)
        _ = try #require(hosted.control(AccountPromptWords.tryAgain)).object.accessibilityActivate()
        await hosted.settle()
        #expect(h.account.sessionStatus == .present)
        #expect(hosted.control("Calendar link")?.isEnabled == true)
    }

    // MARK: Presented, as Today presents it

    /// Whether the cover is up, for a host that presents it.
    @Observable final class Shown {
        var value = true
    }

    private struct Presenter<Cover: View>: View {
        @Bindable var shown: Shown
        let cover: Cover
        var body: some View {
            Color.black.fullScreenCover(isPresented: $shown.value) { cover }
        }
    }

    private func present(_ h: AccountHarness, _ m: Models, origin: SettingsGate.Origin, defaults: UserDefaults) async -> (HostedView, Shown) {
        let shown = Shown()
        let hosted = HostedView(Presenter(shown: shown, cover: cover(h, m, origin: origin, defaults: defaults)))
        await waitUntil(hosted) { !$0.elements().isEmpty && $0.control(AccountPromptWords.notNow) != nil }
        return (hosted, shown)
    }

    /// Settles until `condition` holds, up to about three seconds (a cover
    /// animates in and out).
    private func waitUntil(_ hosted: HostedView, _ condition: (HostedView) -> Bool) async {
        for _ in 0..<30 {
            if condition(hosted) { return }
            await hosted.settle()
        }
    }

    /// The first-open prompt: its own lines, Apple's button and Not now, no
    /// zip link; a sign-in closes it (it does not turn into Settings) and it
    /// is not shown again.
    @Test func aSignInOnTheFirstOpenPromptClosesIt() async throws {
        let h = AccountHarness()
        let m = try models(h)
        let defaults = Self.freshDefaults()
        let (hosted, shown) = await present(h, m, origin: .firstOpen, defaults: defaults)
        defer { hosted.close() }
        #expect(hosted.element(AccountPromptWords.firstOpenHeadline) != nil)
        #expect(hosted.element(AccountPromptWords.whatItKeeps) != nil)
        #expect(hosted.control("Continue with Apple") != nil)
        #expect(hosted.control(AccountPromptWords.changeZip) == nil)
        #expect(!FirstOpenPrompt.isDone(defaults))

        await h.account.signIn()
        await waitUntil(hosted) { _ in !shown.value }
        #expect(!shown.value)
        await waitUntil(hosted) { _ in FirstOpenPrompt.isDone(defaults) }
        #expect(FirstOpenPrompt.isDone(defaults))
    }

    /// Not now closes the first-open prompt and is remembered.
    @Test func notNowClosesTheFirstOpenPromptAndIsRemembered() async throws {
        let h = AccountHarness()
        let m = try models(h)
        let defaults = Self.freshDefaults()
        let (hosted, shown) = await present(h, m, origin: .firstOpen, defaults: defaults)
        defer { hosted.close() }
        _ = try #require(hosted.control(AccountPromptWords.notNow)).object.accessibilityActivate()
        await waitUntil(hosted) { _ in !shown.value && FirstOpenPrompt.isDone(defaults) }
        #expect(!shown.value)
        #expect(FirstOpenPrompt.isDone(defaults))
        #expect(h.apple.requests.isEmpty)
        #expect(h.account.sessionStatus == .absent)
    }

    /// The locked prompt's Change zip code opens the zip code alone: its
    /// field, usable, and nothing else of Settings.
    @Test func changeZipOnTheLockedPromptOpensTheZipCodeAlone() async throws {
        let h = AccountHarness()
        let m = try models(h)
        let (hosted, _) = await present(h, m, origin: .wayIntoSettings, defaults: Self.freshDefaults())
        defer { hosted.close() }
        #expect(hosted.control("Zip code") == nil)
        _ = try #require(hosted.control(AccountPromptWords.changeZip)).object.accessibilityActivate()
        await waitUntil(hosted) { $0.control("Zip code") != nil }
        let field = try #require(hosted.control("Zip code"))
        #expect(field.isEnabled)
        for label in ["Web page address", "Calendar link", "Link", "AI search"] {
            #expect(hosted.control(label) == nil, "\(label)")
        }
    }

    // MARK: Helpers

    nonisolated static func freshDefaults() -> UserDefaults {
        UserDefaults(suiteName: "seasign.tests.prompt." + UUID().uuidString)!
    }
}
