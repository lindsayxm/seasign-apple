import Foundation
import Observation

/// The gate on Settings and its upgrade popup (task 217). It reads the real
/// subscription (`SubscriptionModel` in the app) and decides with
/// `SettingsGate`; it loads the product, runs the purchase and Restore
/// Purchases through a `SubscriptionStorefront`, and says what happened.
///
/// It never decides AI search: AI search reads the subscription model
/// itself (`SeasignApp.subscriptionWiring`). In DEBUG a debug state set
/// here (`-debugSubscription`, or the Debug subscription control) changes
/// the gate and Settings only.
@MainActor @Observable
final class UpgradeModel {
    /// The real subscription.
    let subscription: any SubscriptionSource
    @ObservationIgnored private let storefront: any SubscriptionStorefront
    /// After a purchase, how often and how far apart the subscription is
    /// read again until it says Subscribed (on iOS 18.3 the first status
    /// read straight after a purchase was still empty, task 215).
    @ObservationIgnored private let confirmReads: Int
    @ObservationIgnored private let confirmDelay: Duration
    /// How long a read may take before the popup stops saying "Checking"
    /// (task 220): a first read that has not landed by then shows the
    /// Unknown popup, and TRY AGAIN that has not finished by then can be
    /// tapped again. StoreKit's calls have no deadline of their own.
    @ObservationIgnored private let patience: Duration

    private(set) var offer: OfferStatus = .loading
    /// A read the popup started has taken longer than `patience` with no
    /// read landed yet: the popup shows Unknown (fail closed) instead of
    /// the checking line.
    private(set) var checkTookTooLong = false
    /// Numbers TRY AGAIN taps, so the patience timer of an older tap does
    /// not end a newer one's wait.
    @ObservationIgnored private var tryAgainCount = 0
    /// What is running: the popup's buttons wait while it is set.
    private(set) var busy: Busy?
    /// TRY AGAIN re-reads still running, including ones whose wait has
    /// outlasted `patience` (`busy` is then cleared so TRY AGAIN can be
    /// tapped again).
    private(set) var rereadsInFlight = 0
    /// The newest TRY AGAIN tap has no read landed since it: nothing is
    /// bought meanwhile, the answer on screen is the one being checked again
    /// (task 220's review). Any read started at or after that tap that lands
    /// ends it (`refreshSubscription`), so a TRY AGAIN read that never
    /// returns does not block buying for the rest of the session (task 14,
    /// from task 220's re-review).
    private(set) var newestRereadRunning = false
    /// A line about the last purchase or restore.
    private(set) var note: UpgradeNote?
    /// Called after a purchase, an upgrade or a restore that a read has
    /// confirmed Subscribed, once the buttons are free again (task 14: the
    /// account offers Sign in with Apple, or links the purchase when signed
    /// in). Never for a debug state: a debug purchase buys nothing.
    @ObservationIgnored var afterPurchase: (@MainActor () async -> Void)?

    enum Busy: Equatable {
        case checking, restoring
        /// Buying this tier's product.
        case purchasing(SubscriptionTier)
    }

    #if DEBUG
    /// DEBUG: the state and tier the gate uses instead of the real one, or
    /// nil. It never reaches AI search, a StoreKit purchase or a restore.
    private(set) var debugState: SubscriptionStanding?
    @ObservationIgnored private let debugStorefront: DebugStorefront
    #endif

    init(
        subscription: any SubscriptionSource,
        storefront: any SubscriptionStorefront,
        confirmReads: Int = 6,
        confirmDelay: Duration = .milliseconds(500),
        patience: Duration = .seconds(5)
    ) {
        self.subscription = subscription
        self.storefront = storefront
        self.confirmReads = max(1, confirmReads)
        self.confirmDelay = confirmDelay
        self.patience = patience
        #if DEBUG
        debugStorefront = DebugStorefront()
        #endif
    }

    /// The state and tier the gate and Settings go by (the AI section's
    /// 5.99 line included). Never what AI search goes by: that reads the
    /// subscription itself, through `AIRule`.
    var standing: SubscriptionStanding {
        #if DEBUG
        if let debugState { return debugState }
        #endif
        let access = subscription.access
        return SubscriptionStanding(state: access.state, tier: access.tier)
    }

    /// The state the gate goes by.
    var state: SubscriptionState { standing.state }

    /// The subscriber's tier, nil unless Subscribed.
    var tier: SubscriptionTier? { standing.tier }

    /// The real read's Subscribed entries disagree on the tier (task 220):
    /// judged `base`, but the person may hold the AI product, so nothing is
    /// sold. A debug standing is never in doubt.
    var tierInDoubt: Bool {
        #if DEBUG
        if debugState != nil { return false }
        #endif
        return subscription.access.tierInDoubt
    }

    /// Whether the state is an answer (a read has landed, or a debug state is set).
    var hasAnswered: Bool {
        #if DEBUG
        if debugState != nil { return true }
        #endif
        return subscription.hasAnswered
    }

    var decision: SettingsGate.Decision {
        SettingsGate.decision(for: state)
    }

    /// What Settings allows now (read-only unless Subscribed).
    var settingsAccess: SettingsAccess {
        SettingsAccess(state: state)
    }

    /// The popup's kind, or nil while no read has landed (the checking
    /// line). A first read slower than `patience` gives the starting
    /// Unknown's popup: TRY AGAIN, VIEW SETTINGS (read-only) and nothing to
    /// buy (`mayBuy` still waits for an answer).
    var popupKind: SettingsGate.PopupKind? {
        guard hasAnswered || checkTookTooLong else { return nil }
        switch decision {
        case .settings: return nil
        case .popup(let kind): return kind
        }
    }

    var content: UpgradePopupContent {
        // Subscribed has no popup; if one is still on screen it shows the
        // checking line until the cover switches to Settings.
        UpgradePopupContent.make(kind: popupKind, offer: offer)
    }

    /// The AI section's 5.99 line and ADD AI SEARCH, for a 2.99 subscriber.
    var aiPlanUpsell: AIPlanUpsell? {
        AIPlanUpsell.make(standing: standing, offer: offer, tierInDoubt: tierInDoubt)
    }

    // MARK: Reading

    /// Reads the subscription again (the app coming to the foreground, the
    /// popup opening, TRY AGAIN, after a purchase or restore). A read that
    /// started at or after the newest TRY AGAIN tap and lands (not
    /// cancelled) ends the block on buying (task 14, from task 220's
    /// re-review): a TRY AGAIN whose read never returns no longer blocks
    /// buying once any newer read has landed. A read started before the tap
    /// never ends it.
    func refreshSubscription() async {
        let startedAfterTap = tryAgainCount
        await subscription.refresh()
        if !Task.isCancelled, startedAfterTap == tryAgainCount { newestRereadRunning = false }
    }

    /// The popup opened: read the subscription again and load the product.
    /// If no read has landed after `patience`, the popup shows Unknown.
    func opened() async {
        note = nil
        let watch = Task { [weak self, patience] in
            try? await Task.sleep(for: patience)
            guard !Task.isCancelled, let self, !self.hasAnswered else { return }
            self.checkTookTooLong = true
        }
        defer { watch.cancel() }
        async let read: Void = refreshSubscription()
        async let load: Void = loadOffer()
        _ = await (read, load)
    }

    /// TRY AGAIN (the popup, and read-only Settings on Unknown): reads the
    /// subscription again and reloads the product. The button waits while
    /// it runs, but no longer than `patience`: a read that never returns
    /// does not leave it disabled for good (task 220). A later tap starts
    /// another read; the subscription model keeps the newest answer.
    func tryAgain() async {
        guard busy == nil else { return }
        busy = .checking
        note = nil
        offer = .loading
        tryAgainCount += 1
        rereadsInFlight += 1
        newestRereadRunning = true
        let tap = tryAgainCount
        defer {
            rereadsInFlight -= 1
            // A newer tap's read is still the one that counts.
            if tryAgainCount == tap { newestRereadRunning = false }
        }
        let watch = Task { [weak self, patience] in
            try? await Task.sleep(for: patience)
            guard !Task.isCancelled, let self, self.tryAgainCount == tap, self.busy == .checking else { return }
            self.busy = nil
        }
        defer { watch.cancel() }
        await opened()
        if tryAgainCount == tap, busy == .checking { busy = nil }
    }

    func loadOffer() async {
        offer = OfferStatus(await activeStorefront.loadOffers())
    }

    // MARK: Purchase and restore

    /// Whether buying `tier` is allowed now (task 229): either tier for Free
    /// or Lapsed; the AI tier also for a 2.99 subscriber (an upgrade). Never
    /// for Unknown (it may be a subscriber), an AI subscriber, a subscriber
    /// whose tier is not known or in doubt (entries that disagree, task
    /// 220), before any read has landed, or while the newest TRY AGAIN
    /// re-read is still running.
    func mayBuy(_ tier: SubscriptionTier) -> Bool {
        guard hasAnswered, !tierInDoubt, !newestRereadRunning else { return false }
        switch standing {
        case .free, .lapsed: return true
        case .base: return tier == .ai
        case .ai, .unknown: return false
        }
    }

    /// SUBSCRIBE, WITH AI SEARCH and ADD AI SEARCH. Runs the purchase only
    /// when `mayBuy(tier)` and that tier's product loaded; the storefront
    /// gives every purchase a new purchase token. On a verified purchase
    /// reads the subscription until it says Subscribed on that tier (for
    /// an upgrade the state was already Subscribed, so it waits for the AI
    /// tier), which opens Settings (`decision`). Cancel changes nothing.
    func upgrade(to tier: SubscriptionTier, _ perform: @escaping PurchasePerformer) async {
        guard busy == nil, mayBuy(tier), offer.offer(for: tier) != nil else { return }
        busy = .purchasing(tier)
        note = nil
        var confirmed = false
        let outcome = await activeStorefront.purchase(tier, perform)
        switch outcome {
        case .purchased:
            #if DEBUG
            if debugState != nil { debugState = tier == .ai ? .ai : .base }
            #endif
            confirmed = await readUntil(bought: tier)
            note = confirmed ? nil : .purchaseNotConfirmed
        case .cancelled:
            break
        case .pending:
            note = .purchasePending
        case .unverified:
            note = .purchaseUnverified
        case .failed(let nothingCharged):
            note = .purchaseFailed(nothingCharged: nothingCharged)
        }
        busy = nil
        if confirmed { await purchaseConfirmed() }
    }

    /// Hands a confirmed purchase or restore to `afterPurchase`, unless the
    /// gate is on a debug state.
    private func purchaseConfirmed() async {
        #if DEBUG
        if debugState != nil { return }
        #endif
        await afterPurchase?()
    }

    /// RESTORE PURCHASES: `AppStore.sync()` (on this tap only), then reads
    /// the subscription. Subscribed opens Settings; Free or Lapsed says none
    /// was found; a failed sync or an Unknown state says it could not be
    /// checked, never that there is none.
    func restore() async {
        guard busy == nil else { return }
        busy = .restoring
        note = nil
        switch await activeStorefront.restore() {
        case .synced:
            if !(await readUntilSubscribed()) {
                note = state == .unknown ? .restoreFailed : .restoreFoundNothing
            }
        case .failed:
            await refreshSubscription()
            if state != .subscribed { note = .restoreFailed }
        }
        busy = nil
        if state == .subscribed { await purchaseConfirmed() }
    }

    /// Reads until the state is Subscribed, at most `confirmReads` times.
    private func readUntilSubscribed() async -> Bool {
        await readUntil { $0.state == .subscribed }
    }

    /// Reads until the purchase of `tier` shows: Subscribed on the AI tier
    /// after buying it, Subscribed on either after buying the 2.99 tier.
    private func readUntil(bought tier: SubscriptionTier) async -> Bool {
        await readUntil { tier == .ai ? $0 == .ai : $0.state == .subscribed }
    }

    private func readUntil(_ done: (SubscriptionStanding) -> Bool) async -> Bool {
        #if DEBUG
        // A debug state does not change by waiting.
        if debugState != nil {
            await refreshSubscription()
            return done(standing)
        }
        #endif
        for attempt in 0..<confirmReads {
            if attempt > 0 { try? await Task.sleep(for: confirmDelay) }
            await refreshSubscription()
            if done(standing) { return true }
        }
        return false
    }

    private var activeStorefront: any SubscriptionStorefront {
        #if DEBUG
        if debugState != nil { return debugStorefront }
        #endif
        return storefront
    }

    // MARK: DEBUG

    #if DEBUG
    /// Sets the debug state (nil: the real one) and reloads the offer from
    /// the storefront that now applies. It never touches AI search.
    func setDebugState(_ state: SubscriptionStanding?, offerAvailable: Bool? = nil) {
        debugState = state
        if let offerAvailable { debugStorefront.offerAvailable = offerAvailable }
        note = nil
        offer = .loading
        Task { await loadOffer() }
    }

    /// The DEBUG storefront, for tests.
    var debugStorefrontForTests: DebugStorefront { debugStorefront }
    #endif
}

#if DEBUG
/// DEBUG: the persistent subscription state for the gate (task 217). One
/// `UserDefaults` key serves the `-debugSubscription` launch argument and
/// the Debug subscription control in Settings and on the popup, like the
/// Debug scene's keys. Release builds have neither.
enum SubscriptionDebug {
    static let key = "debugSubscription"
    /// `-debugProductUnavailable YES`: the debug storefront has no product.
    static let productUnavailableKey = "debugProductUnavailable"

    /// Stores `state` for later launches (nil: Live).
    static func persist(_ state: SubscriptionStanding?, in defaults: UserDefaults = .standard) {
        if let state {
            defaults.set(state.rawValue, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }
}
#endif
