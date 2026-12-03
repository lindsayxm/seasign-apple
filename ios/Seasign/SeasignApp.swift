import SwiftData
import SwiftUI

@main
struct SeasignApp: App {
    /// The local stores and the models that read them, or the fact that the
    /// user's store would not open (see `LocalStore`).
    private enum Session {
        case ready(ModelContainer, TodayModel, ListsModel, EventsModel, GoogleCalendarModel, FeedModel, SavedModel, AISearchModel, AccountModel, SyncEngine, ListenWiring)
        case storeUnreadable
    }

    @State private var session: Session
    /// Remote-notification callbacks (Google Calendar push, task 158).
    @UIApplicationDelegateAdaptor(SeasignAppDelegate.self) private var appDelegate

    init() {
        _session = State(initialValue: Self.start())
    }

    var body: some Scene {
        WindowGroup {
            switch session {
            case .ready(let container, let today, let lists, let events, let google, let feed, let saved, let ai, let account, let sync, let listen):
                // The HUD accent comes from the settings row (design v12);
                // the four main pages switch in place (`MainTabsView`).
                HUDAccentRoot { MainTabsView() }
                    .environment(today)
                    .environment(lists)
                    .environment(events)
                    .environment(google)
                    .environment(feed)
                    .environment(saved)
                    .environment(ai)
                    .environment(account)
                    .environment(sync)
                    // Listen (task 250): links and rows, and the one player.
                    .environment(listen.model)
                    .environment(listen.player)
                    .modelContainer(container)
                    // The phone's 12- or 24-hour setting for every time shown,
                    // kept current while the app runs.
                    .followsSystemClockStyle()
            case .storeUnreadable:
                StoreErrorView {
                    session = Self.start()
                }
            }
        }
    }

    private static func start() -> Session {
        #if DEBUG
        // `-debugStoreFailure YES` shows the error screen without harming a store.
        if UserDefaults.standard.bool(forKey: "debugStoreFailure") {
            return .storeUnreadable
        }
        #endif
        // The single LLM key the builds before 2026-11-27 kept is deleted
        // once (task 230). Keys stored since task 258 are per provider under
        // other accounts, which this never matches (`LegacyLLMKey`).
        LegacyLLMKey.removeOnce()
        do {
            // A fresh install gets the starter sites and list items here,
            // before any model reads the store (task 218, `StarterContent`).
            let container = try StarterContent.open().container
            #if DEBUG
            // `-debugNoZip YES`: Today and Settings on a store held in memory
            // with no zip, so neither the user's zip, its place nor its
            // weather shows and nothing is asked (the zip prompt shows).
            let today = UserDefaults.standard.bool(forKey: "debugNoZip")
                ? Self.debugTodayWithoutZip() ?? TodayModel(context: container.mainContext)
                : TodayModel(context: container.mainContext)
            #else
            let today = TodayModel(context: container.mainContext)
            #endif
            let live = EventsModel(context: container.mainContext) {
                // The zip's time zone when a zip is set, otherwise the phone's.
                EventZone.resolve(zip: today.zip, snapshot: today.snapshot, device: .autoupdatingCurrent)
            }
            let liveGoogle = GoogleCalendarModel(context: container.mainContext) {
                EventZone.resolve(zip: today.zip, snapshot: today.snapshot, device: .autoupdatingCurrent)
            }
            // Asked only while Google is connected (`GoogleWatchKeeper`).
            liveGoogle.watch.register = { UIApplication.shared.registerForRemoteNotifications() }
            #if DEBUG
            // `-debugLists YES`: sample Do and Get items in a store held in memory.
            let lists = UserDefaults.standard.bool(forKey: "debugLists")
                ? (try? SeasignSchema.inMemoryContainer()).flatMap { try? ListsModel.sample(context: ModelContext($0)) }
                    ?? ListsModel(context: container.mainContext)
                : ListsModel(context: container.mainContext)
            #else
            let lists = ListsModel(context: container.mainContext)
            #endif
            let feed = FeedModel(context: container.mainContext)
            let saved = SavedModel(context: container.mainContext)
            // `-debugListen YES` (Debug): sample Listen rows in memory and a
            // silent player; `-debugListenPlayer YES` shows it loaded.
            let listen = ListenWiring.make(context: container.mainContext)
            // Searches are counted per day in the zip's time zone when known.
            let zone = { EventZone.resolve(zip: today.zip, snapshot: today.snapshot, device: .autoupdatingCurrent) }
            #if DEBUG
            // `-debugEvents YES` shows sample links and events held in memory;
            // `-debugFeed YES` sample sites and headlines, likewise
            // (`-debugLongExcerpt YES` gives the first a 2000-character summary);
            // `-debugSaved YES` sample saved articles, likewise;
            // `-debugAI YES` AI search configured with Anthropic, a fake key
            // held in memory and confirmed, with AI-found items, likewise (it
            // implies the feed sample); `-debugAIConfirmation YES` (with
            // `-debugAI`) not confirmed yet, so the AI section in Settings
            // shows the one-time confirmation when it appears;
            // `-debugAIFromOtherPhone YES` (with `-debugAI`) Let AI Search as
            // if taken from another phone, with no provider, key or
            // confirmation here (tasks 254, 258); `-debugAIKeyUnreadable YES`
            // (with `-debugAI`) the key store will not answer, as a locked
            // Keychain would.
            // `-debugSeedLink <link>` one public calendar link in a store held
            // in memory, asked for from the API as usual (`EventsModel.seeded`).
            let defaults = UserDefaults.standard
            let seeded = defaults.string(forKey: "debugSeedLink").flatMap { link in
                try? EventsModel.seeded(link: link) {
                    EventZone.resolve(zip: today.zip, snapshot: today.snapshot, device: .autoupdatingCurrent)
                }
            }
            let events = defaults.bool(forKey: "debugEvents") ? (try? EventsModel.sample()) ?? live : seeded ?? live
            // `-debugGoogle YES`: a connected Google account with sample
            // calendars and events, in memory, with no token and no requests;
            // `-debugGoogleReadOnly YES` the same without write access.
            // `-debugGoogleConnectProblem <case>` (with either) shows that
            // Connect problem's note on the sample, e.g. `accountNotShown`.
            let googleReadOnly = defaults.bool(forKey: "debugGoogleReadOnly")
            let google = defaults.bool(forKey: "debugGoogle") || googleReadOnly
                ? (try? GoogleCalendarModel.sample(
                    readOnly: googleReadOnly,
                    connectProblem: .debugNamed(defaults.string(forKey: "debugGoogleConnectProblem"))
                )) ?? liveGoogle
                : liveGoogle
            // `-debugSavedProblem <case>` shows that problem's line on Saved
            // (`notSaved`, `notRemoved`, `notesNotSaved`), on the in-memory
            // Saved store; `-debugSavedNotesFull YES` (with `-debugSaved`)
            // the first sample's notes at the limit.
            let showAI = defaults.bool(forKey: "debugAI")
            let savedProblem = SavedModel.Problem.debugNamed(defaults.string(forKey: "debugSavedProblem"))
            let sample = debugSamples(
                feed: feed,
                saved: saved,
                showFeed: defaults.bool(forKey: "debugFeed") || showAI,
                showSaved: defaults.bool(forKey: "debugSaved"),
                showAI: showAI,
                savedProblem: savedProblem,
                savedNotesFull: defaults.bool(forKey: "debugSavedNotesFull"),
                aiAsksConfirmation: defaults.bool(forKey: "debugAIConfirmation"),
                aiFromOtherPhone: defaults.bool(forKey: "debugAIFromOtherPhone"),
                aiKeyUnreadable: defaults.bool(forKey: "debugAIKeyUnreadable")
            )
            // With `-debugAI` the real Keychain is never used, even when the
            // samples could not be built: the fallback keeps its keys in
            // memory and sends nothing.
            let ai = sample.ai ?? (showAI
                ? AISearchModel.debugFallback(feed: sample.feed, context: container.mainContext)
                : AISearchModel(context: container.mainContext, feed: sample.feed, zone: zone))
            // `-debugAccount signedIn|signedOut|deleted|endedUnconfirmed`: a
            // frozen account sample (a fake session in memory, no Apple
            // sheet, nothing sent); `deleted` shows the notes after a
            // deletion. `-debugAccountDelete YES` with `signedIn` shows the
            // deletion confirmation when the Account section appears.
            // Never the real Keychain, never a real sign-in.
            // Sync (task 237) runs only beside the live account; with an
            // account sample it is frozen and sends nothing.
            // `-debugSyncLimit <collection>` (`calendarLinks`, `sites`,
            // `savedItems`, `listItems`, with an account sample) shows that
            // collection's limit note in Settings; `-debugSyncTooLong
            // <collection>` that collection's too-long note (two rows), or
            // with `aiInterests` the interests' note in the AI section.
            // `-debugSyncOverflow YES` (with `-debugFeed` / `-debugEvents`)
            // adds sample sites past 50 and links past 10, so Settings shows
            // which are not in use.
            let account: AccountModel
            let sync: SyncEngine
            if let named = defaults.string(forKey: "debugAccount") {
                account = AccountModel.sample(
                    signedIn: named == "signedIn",
                    confirmingDeletion: defaults.bool(forKey: "debugAccountDelete"),
                    deleted: named == "deleted",
                    endedUnconfirmed: named == "endedUnconfirmed"
                )
                sync = SyncEngine.frozen(
                    context: container.mainContext,
                    limitNote: defaults.string(forKey: "debugSyncLimit").flatMap(SyncTable.init(rawValue:)),
                    heldTooLong: defaults.string(forKey: "debugSyncTooLong").flatMap(SyncTable.init(rawValue:)),
                    interestsTooLong: defaults.string(forKey: "debugSyncTooLong") == SyncSettingKey.aiInterests.rawValue
                )
            } else {
                account = liveAccount(google: liveGoogle, ai: ai)
                sync = SyncEngine(context: container.mainContext, transport: SeasignAPI())
                wireSync(sync, account: account, models: SyncedModels(
                    today: today, lists: lists, events: live, feed: feed, saved: saved, ai: ai, listen: listen.model
                ))
            }
            RemotePushRelay.shared.attach(google)
            return .ready(container, today, lists, events, google, sample.feed, sample.saved, ai, account, sync, listen)
            #else
            let ai = AISearchModel(
                context: container.mainContext,
                feed: feed,
                zone: zone
            )
            let account = liveAccount(google: liveGoogle, ai: ai)
            let sync = SyncEngine(context: container.mainContext, transport: SeasignAPI())
            wireSync(sync, account: account, models: SyncedModels(
                today: today, lists: lists, events: live, feed: feed, saved: saved, ai: ai, listen: listen.model
            ))
            RemotePushRelay.shared.attach(liveGoogle)
            return .ready(container, today, lists, live, liveGoogle, feed, saved, ai, account, sync, listen)
            #endif
        } catch {
            return .storeUnreadable
        }
    }

    /// The account (task 14) on the real Keychain and Apple's sheet, wired
    /// to AI search (each change to the session makes it read the Keychain
    /// again; nothing AI search hears ends the session) and to Google
    /// (device token, deletion, unwatch).
    @MainActor
    static func liveAccount(google: GoogleCalendarModel, ai: AISearchModel) -> AccountModel {
        let account = AccountModel(apple: SystemAppleSignIn())
        account.google = google
        // AI search needs a signed-in account on this phone: each change to
        // the session makes it read the Keychain again.
        account.onSessionChange = { [weak ai] in ai?.refreshSessionStatus() }
        wireGooglePush(account: account, google: google)
        return account
    }

    /// Google Calendar push follows the account's session (task 238; since
    /// task 257 nothing else): allowed while signed in, paused (channels
    /// stopped) while signed out, held (nothing sent) while the Keychain
    /// cannot be read (`GooglePushPermit.from`). The first permit is only
    /// noted (this runs inside `App.init`, before the app has finished
    /// launching, so nothing is asked of the system here): the relay's
    /// launch acts on it. Set again, acting, after every change to the
    /// session.
    @MainActor
    static func wireGooglePush(account: AccountModel, google: GoogleCalendarModel) {
        account.onSessionStatusChange = { [weak google] status in
            google?.setPushPermit(GooglePushPermit.from(session: status), acting: true)
        }
        google.setPushPermit(GooglePushPermit.from(session: account.sessionStatus), acting: false)
    }

    /// The models that keep synced rows in memory, read again after a sync
    /// cycle changed them (the live ones, on the user's store).
    struct SyncedModels {
        let today: TodayModel
        let lists: ListsModel
        let events: EventsModel
        let feed: FeedModel
        let saved: SavedModel
        /// Reads the AI mode and interests again after a pull took them
        /// (task 247); nothing else.
        var ai: AISearchModel? = nil
        /// The Listen links (task 252): read again after a pull changed
        /// them, then refreshed. A `-debugListen` sample is frozen and
        /// ignores both.
        var listen: ListenModel? = nil
    }

    /// Sync (task 237) follows the account's session, like Google push
    /// (since task 257 nothing else): allowed while signed in, paused while
    /// signed out, held while the Keychain cannot be read
    /// (`SyncPermit.from`). The account's own `onSessionStatusChange`
    /// (Google push's, task 238) is kept and called first. What sync knew
    /// about the server, pending deletions included, is kept for the account
    /// at a sign-out or a 401 and continued at a sign-in to that same
    /// account; a sign-in to another (or an unknown) account, a revoke or an
    /// account deletion wipes it (`SyncEngine.forget`); a 401 on a sync
    /// request ends the session through the account. AI search only reads
    /// the AI mode and interests a pull took
    /// (`AISearchModel.reloadFromStore`): nothing here sends, starts or
    /// permits a search. The engine sends nothing until Today's active
    /// scene says the app is in the foreground.
    @MainActor
    static func wireSync(_ sync: SyncEngine, account: AccountModel, models: SyncedModels) {
        sync.forgetIfSignedOut(account.sessionStatus)
        sync.onSessionEnded = { [weak account] in account?.sessionDidEnd() }
        account.onSyncAccountChange = { [weak sync] change in sync?.forget(change) ?? true }
        let previous = account.onSessionStatusChange
        account.onSessionStatusChange = { [weak sync] status in
            previous?(status)
            sync?.setPermit(SyncPermit.from(session: status))
        }
        sync.setPermit(SyncPermit.from(session: account.sessionStatus))
        // Called right after each save that changed synced rows, before the
        // engine awaits anything: the models drop removed rows in the same
        // main-actor turn; only the network refreshes run later.
        sync.onApplied = { changes in
            if changes.tables.contains(.listItems) { models.lists.reloadFromStore() }
            if changes.tables.contains(.savedItems) { models.saved.reloadFromStore() }
            if changes.tables.contains(.sites) {
                models.feed.reloadSitesFromStore()
                Task { await models.feed.refresh() }
            }
            if changes.tables.contains(.calendarLinks), models.events.reloadLinksFromStore() {
                Task { await models.events.refresh() }
            }
            if changes.zip, models.today.reloadZipFromStore() {
                Task { await models.today.refresh() }
            }
            // Memory only: no search, no refresh.
            if changes.ai { models.ai?.reloadFromStore() }
            if changes.tables.contains(.listenLinks), let listen = models.listen {
                listen.reloadFromStore()
                Task { await listen.refresh() }
            }
        }
    }

    #if DEBUG
    /// The DEBUG feed, saved and AI samples share one store in memory. With
    /// any flag on, Saved uses that store too (empty unless `showSaved`),
    /// so saving a sample headline never writes into the user's own store.
    /// The AI sample also keeps its settings and its fake key in memory, so the user's store and the real Keychain are not touched;
    /// if the feed sample cannot be built, the AI model is still the frozen
    /// in-memory fallback, never one on the real Keychain. `ai` is nil only
    /// when `showAI` is off or no in-memory store could be made.
    /// A Saved problem (`savedProblem`) also puts Saved on that store, and
    /// is shown there.
    static func debugSamples(
        feed: FeedModel,
        saved: SavedModel,
        showFeed: Bool,
        showSaved: Bool,
        showAI: Bool,
        savedProblem: SavedModel.Problem? = nil,
        savedNotesFull: Bool = false,
        aiAsksConfirmation: Bool = false,
        aiFromOtherPhone: Bool = false,
        aiKeyUnreadable: Bool = false,
        feedSample: (ModelContext) throws -> FeedModel = { try FeedModel.sample(context: $0) }
    ) -> (feed: FeedModel, saved: SavedModel, ai: AISearchModel?) {
        guard showFeed || showSaved || showAI || savedProblem != nil,
              let container = try? SeasignSchema.inMemoryContainer()
        else { return (feed, saved, nil) }
        let context = ModelContext(container)
        let sampleFeed = showFeed ? (try? feedSample(context)) ?? feed : feed
        let sampleSaved = showSaved
            ? (try? SavedModel.sample(context: context, includingAI: showAI, notesFull: savedNotesFull)) ?? SavedModel(context: context)
            : SavedModel(context: context)
        sampleSaved.problem = savedProblem
        var ai: AISearchModel?
        if showAI {
            if sampleFeed !== feed {
                sampleFeed.addSampleAIItems()
                ai = AISearchModel.sample(
                    feed: sampleFeed, context: context,
                    asksConfirmation: aiAsksConfirmation, fromOtherPhone: aiFromOtherPhone,
                    keyUnreadable: aiKeyUnreadable
                )
            } else {
                ai = AISearchModel.debugFallback(feed: sampleFeed, context: context)
            }
        }
        return (sampleFeed, sampleSaved, ai)
    }

    /// `-debugNoZip`: a Today model on a store held in memory, its zip
    /// removed (a fresh store starts with the default one).
    @MainActor
    static func debugTodayWithoutZip() -> TodayModel? {
        guard let container = try? SeasignSchema.inMemoryContainer() else { return nil }
        let today = TodayModel(context: ModelContext(container))
        today.clearZip()
        return today
    }
    #endif
}
