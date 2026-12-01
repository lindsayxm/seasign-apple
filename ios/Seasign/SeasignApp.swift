import SwiftData
import SwiftUI

@main
struct SeasignApp: App {
    /// The local stores and the models that read them, or the fact that the
    /// user's store would not open (see `LocalStore`).
    private enum Session {
        case ready(ModelContainer, TodayModel, ListsModel, EventsModel, GoogleCalendarModel, FeedModel, SavedModel, AISearchModel, SubscriptionWiring, AccountModel, SyncEngine, ListenWiring)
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
            case .ready(let container, let today, let lists, let events, let google, let feed, let saved, let ai, let subscription, let account, let sync, let listen):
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
                    .environment(subscription.real)
                    .environment(subscription.gate)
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
        // The LLM key earlier builds kept in the Keychain is deleted once
        // (task 230: AI search runs on Seasign's own key).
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
            // `-debugFeed YES` sample sites and headlines, likewise;
            // `-debugSaved YES` sample saved articles, likewise;
            // `-debugAI YES` AI search configured, signed in with a fake
            // session token and confirmed, with AI-found items, likewise (it
            // implies the feed sample); `-debugAIConfirmation YES` (with
            // `-debugAI`) not confirmed yet, so the AI section in Settings
            // shows the one-time confirmation when it appears;
            // `-debugAIFromOtherPhone YES` (with `-debugAI`) Let AI Search as
            // if taken from another phone, not confirmed here (task 254).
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
            // The subscription (task 217): the real StoreKit model, the gate
            // over it, and AI search's source (`subscriptionWiring`).
            // `-debugSubscription free|base|ai|lapsed|unknown` (`subscribed`
            // is `ai`; or the persistent Debug subscription control, same
            // key) sets the gate's state and tier, with no StoreKit calls for
            // the popup; it reaches AI search only in the `-debugAI` sample,
            // which is frozen and in memory. Without it, a flag that shows
            // sample content in Settings (`-debugAI`, `-debugOpenSettings`,
            // `-debugEvents`, `-debugSeedLink`, `-debugFeed`, `-debugGoogle`,
            // `-debugGoogleReadOnly`) gives the gate Subscribed on the AI
            // tier (task 220), said here, never by a default in the app;
            // `-debugSubscription live` keeps the real state with them.
            let showsSettingsSample = showAI
                || defaults.bool(forKey: "debugOpenSettings")
                || defaults.bool(forKey: "debugEvents")
                || defaults.string(forKey: "debugSeedLink") != nil
                || defaults.bool(forKey: "debugFeed")
                || defaults.bool(forKey: "debugGoogle")
                || googleReadOnly
                || defaults.string(forKey: "debugAccount") != nil
            let debugSubscription = SubscriptionRules.debugGateStanding(
                named: defaults.string(forKey: SubscriptionDebug.key),
                showsSettingsSample: showsSettingsSample
            )
            let subscription = subscriptionWiring(
                debugState: debugSubscription,
                showAI: showAI,
                realStore: StoreKitSubscriptionStore(),
                storefront: StoreKitStorefront(),
                offerAvailable: !defaults.bool(forKey: SubscriptionDebug.productUnavailableKey)
            )
            subscription.real.start()
            let aiSubscription = subscription.ai
            let savedProblem = SavedModel.Problem.debugNamed(defaults.string(forKey: "debugSavedProblem"))
            let sample = debugSamples(
                feed: feed,
                saved: saved,
                subscription: aiSubscription,
                showFeed: defaults.bool(forKey: "debugFeed") || showAI,
                showSaved: defaults.bool(forKey: "debugSaved"),
                showAI: showAI,
                savedProblem: savedProblem,
                savedNotesFull: defaults.bool(forKey: "debugSavedNotesFull"),
                aiAsksConfirmation: defaults.bool(forKey: "debugAIConfirmation"),
                aiFromOtherPhone: defaults.bool(forKey: "debugAIFromOtherPhone")
            )
            // With `-debugAI` the real Keychain is never used, even when the
            // samples could not be built: the fallback holds a fake session
            // in memory and sends nothing.
            let ai = sample.ai ?? (showAI
                ? AISearchModel.debugFallback(feed: sample.feed, context: container.mainContext, subscription: aiSubscription)
                : AISearchModel(context: container.mainContext, feed: sample.feed, subscription: aiSubscription, zone: zone))
            // `-debugAccount signedIn|signedOut|setupSheet|deleted|endedUnconfirmed`: a frozen
            // account sample (a fake session in memory, Subscribed on the AI
            // tier, no Apple sheet, nothing sent); `setupSheet` opens the
            // sheet offered after a purchase (Settings must be open:
            // `-debugOpenSettings YES`), `deleted` shows the notes after a
            // deletion. `-debugAccountDelete YES` with `signedIn` shows the
            // deletion confirmation when the Subscription section appears.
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
                    showingSetup: named == "setupSheet",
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
                account = liveAccount(subscription: subscription, google: liveGoogle, ai: ai)
                sync = SyncEngine(context: container.mainContext, transport: SeasignAPI())
                wireSync(sync, subscription: subscription.real, account: account, models: SyncedModels(
                    today: today, lists: lists, events: live, feed: feed, saved: saved, ai: ai, listen: listen.model
                ))
            }
            RemotePushRelay.shared.attach(google)
            return .ready(container, today, lists, events, google, sample.feed, sample.saved, ai, subscription, account, sync, listen)
            #else
            // Listens for StoreKit transactions from launch, as Apple asks,
            // so purchases made elsewhere and unfinished ones are finished.
            let subscription = productionSubscription(realStore: StoreKitSubscriptionStore(), storefront: StoreKitStorefront())
            subscription.real.start()
            let ai = AISearchModel(
                context: container.mainContext,
                feed: feed,
                subscription: subscription.ai,
                zone: zone
            )
            let account = liveAccount(subscription: subscription, google: liveGoogle, ai: ai)
            let sync = SyncEngine(context: container.mainContext, transport: SeasignAPI())
            wireSync(sync, subscription: subscription.real, account: account, models: SyncedModels(
                today: today, lists: lists, events: live, feed: feed, saved: saved, ai: ai, listen: listen.model
            ))
            RemotePushRelay.shared.attach(liveGoogle)
            return .ready(container, today, lists, live, liveGoogle, feed, saved, ai, subscription, account, sync, listen)
            #endif
        } catch {
            return .storeUnreadable
        }
    }

    /// The account (task 14) on the real Keychain, the real subscription and
    /// Apple's sheet, wired to AI search (each change to the session makes
    /// it read the Keychain again; its 401 ends the session here), to the
    /// gate (a confirmed purchase offers Sign in with Apple or links the
    /// purchase) and to Google (device token, deletion, unwatch).
    @MainActor
    static func liveAccount(subscription: SubscriptionWiring, google: GoogleCalendarModel, ai: AISearchModel) -> AccountModel {
        let account = AccountModel(
            apple: SystemAppleSignIn(),
            subscription: subscription.real,
            purchaseLink: { await StoreKitStorefront.currentPurchaseLink() }
        )
        account.google = google
        account.onSessionChange = { [weak ai] in ai?.refreshSessionStatus() }
        account.onAIRefusalMayBeStale = { [weak ai] in ai?.forgetServerRefusal() }
        ai.sessionEnded = { [weak account] in account?.sessionDidEnd() }
        subscription.gate.afterPurchase = { [weak account] in await account?.purchaseCompleted() }
        wireGooglePush(subscription: subscription.real, account: account, google: google)
        return account
    }

    /// Google Calendar push follows the REAL subscription (never the gate's
    /// debug state) and the account's session (task 238, plan
    /// `plans/2026-11-24-account-and-subscription.md`): allowed while
    /// Subscribed (either tier) and signed in, paused (channels stopped)
    /// while free or lapsed, or signed out whatever the subscription
    /// (Unknown included), held (nothing sent) otherwise: the subscription
    /// Unknown with a session stored or unreadable, or the Keychain
    /// unreadable while Subscribed (`GooglePushPermit.from`). The first
    /// permit is only noted (this runs inside
    /// `App.init`, before the app has finished launching, so nothing is
    /// asked of the system here): the relay's launch acts on it. Set again,
    /// acting, after every subscription read that lands and every change to
    /// the session.
    @MainActor
    static func wireGooglePush(subscription: any SubscriptionSource, account: AccountModel, google: GoogleCalendarModel) {
        let update: @MainActor (SubscriptionState, Bool) -> Void = { [weak account, weak google] state, acting in
            guard let account, let google else { return }
            google.setPushPermit(GooglePushPermit.from(state: state, session: account.sessionStatus), acting: acting)
        }
        subscription.whenJudged { access in update(access.state, true) }
        account.onSessionStatusChange = { [weak subscription] _ in
            guard let subscription else { return }
            update(subscription.access.state, true)
        }
        update(subscription.access.state, false)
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

    /// Sync (task 237) follows the REAL subscription (never the gate's debug
    /// state) and the account's session, like Google push: allowed while
    /// Subscribed (either tier) and signed in, paused while free, lapsed or
    /// signed out, held otherwise (`SyncPermit.from`). The account's own
    /// `onSessionStatusChange` (Google push's, task 238) is kept and called
    /// first. What sync knew about the server, pending deletions included,
    /// is kept for the account at a sign-out or a 401 and continued at a
    /// sign-in to that same account; a sign-in to another (or an unknown)
    /// account, a revoke or an account deletion wipes it
    /// (`SyncEngine.forget`); a 401 on a sync request ends the session
    /// through the account;
    /// a link answered 200 ends a 403 pause; nothing starts while a link is
    /// under way. AI search only reads the AI mode and interests a pull took
    /// (`AISearchModel.reloadFromStore`): nothing here sends, starts or
    /// permits a search (THE HARD RULE). The engine sends nothing until
    /// Today's active scene says the app is in the foreground.
    @MainActor
    static func wireSync(_ sync: SyncEngine, subscription: any SubscriptionSource, account: AccountModel, models: SyncedModels) {
        sync.forgetIfSignedOut(account.sessionStatus)
        sync.onSessionEnded = { [weak account] in account?.sessionDidEnd() }
        sync.linkPending = { [weak account] in account?.isLinking ?? false }
        account.onSyncAccountChange = { [weak sync] change in sync?.forget(change) ?? true }
        account.onSubscriptionLinked = { [weak sync] in sync?.subscriptionLinked() }
        let update: @MainActor (SubscriptionState) -> Void = { [weak account, weak sync] state in
            guard let account, let sync else { return }
            sync.setPermit(SyncPermit.from(state: state, session: account.sessionStatus))
        }
        subscription.whenJudged { access in update(access.state) }
        let previous = account.onSessionStatusChange
        account.onSessionStatusChange = { [weak subscription] status in
            previous?(status)
            guard let subscription else { return }
            update(subscription.access.state)
        }
        update(subscription.access.state)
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

    /// The subscription's parts: the real model (StoreKit in the app), the
    /// gate on Settings, and the source AI search obeys.
    struct SubscriptionWiring {
        let real: SubscriptionModel
        let gate: UpgradeModel
        let ai: any SubscriptionSource
    }

    /// The production wiring (task 217): one real model, starting Unknown
    /// with nothing answered, read by both the gate and AI search, so the
    /// hard rule (no AI unless a fresh read says Subscribed) holds in every
    /// build. Nothing here defaults to Subscribed.
    static func productionSubscription(realStore: any SubscriptionStore, storefront: any SubscriptionStorefront) -> SubscriptionWiring {
        let real = SubscriptionModel(store: realStore)
        return SubscriptionWiring(real: real, gate: UpgradeModel(subscription: real, storefront: storefront), ai: real)
    }

    #if DEBUG
    /// The DEBUG wiring: the production one, then `debugState` (if any) on
    /// the gate only. AI search keeps the real model, so a debug state never
    /// decides AI search on the user's store and real Keychain; only the
    /// `-debugAI` sample (`showAI`: frozen, in memory, sends nothing) gets a
    /// fixed model in that state (Subscribed on the AI tier when none is
    /// named, said here for the frozen sample only).
    static func subscriptionWiring(
        debugState: SubscriptionStanding?,
        showAI: Bool,
        realStore: any SubscriptionStore,
        storefront: any SubscriptionStorefront = DebugStorefront(),
        offerAvailable: Bool = true
    ) -> SubscriptionWiring {
        let production = productionSubscription(realStore: realStore, storefront: storefront)
        if debugState != nil || !offerAvailable {
            production.gate.setDebugState(debugState, offerAvailable: offerAvailable)
        }
        guard showAI else { return production }
        let sample = SubscriptionModel(store: FixedSubscriptionStore(standing: debugState ?? .ai))
        sample.start()
        return SubscriptionWiring(real: production.real, gate: production.gate, ai: sample)
    }

    /// The DEBUG feed, saved and AI samples share one store in memory. With
    /// any flag on, Saved uses that store too (empty unless `showSaved`),
    /// so saving a sample headline never writes into the user's own store.
    /// The AI sample also keeps its settings and its fake session token in
    /// memory, so the user's store and the real Keychain are not touched;
    /// if the feed sample cannot be built, the AI model is still the frozen
    /// in-memory fallback, never one on the real Keychain. `ai` is nil only
    /// when `showAI` is off or no in-memory store could be made.
    /// A Saved problem (`savedProblem`) also puts Saved on that store, and
    /// is shown there.
    static func debugSamples(
        feed: FeedModel,
        saved: SavedModel,
        subscription: any SubscriptionSource,
        showFeed: Bool,
        showSaved: Bool,
        showAI: Bool,
        savedProblem: SavedModel.Problem? = nil,
        savedNotesFull: Bool = false,
        aiAsksConfirmation: Bool = false,
        aiFromOtherPhone: Bool = false,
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
                    feed: sampleFeed, context: context, subscription: subscription,
                    asksConfirmation: aiAsksConfirmation, fromOtherPhone: aiFromOtherPhone
                )
            } else {
                ai = AISearchModel.debugFallback(feed: sampleFeed, context: context, subscription: subscription)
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
