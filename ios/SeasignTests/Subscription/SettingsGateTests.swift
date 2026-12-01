import Foundation
import StoreKit
import SwiftData
import SwiftUI
import Testing

@testable import Seasign

/// A storefront the tests script: what the offer, a purchase and a restore
/// answer, and what a purchase or restore does to the subscription store.
@MainActor
final class ScriptedStorefront: SubscriptionStorefront {
    var offers = StoreOffers(base: StoreOffer(displayPrice: "$2.99"), ai: StoreOffer(displayPrice: "$5.99"))
    var purchaseOutcome: PurchaseOutcome = .purchased
    var restoreOutcome: RestoreOutcome = .synced
    /// Runs when a purchase or restore answers (e.g. the store now says Subscribed).
    var afterPurchase: () -> Void = {}
    var afterRestore: () -> Void = {}
    private(set) var loads = 0
    private(set) var purchases = 0
    /// The tier of each purchase asked for, in order.
    private(set) var purchasedTiers: [SubscriptionTier] = []
    private(set) var restores = 0

    func loadOffers() async -> StoreOffers {
        loads += 1
        return offers
    }

    func purchase(_ tier: SubscriptionTier, _ perform: PurchasePerformer) async -> PurchaseOutcome {
        purchases += 1
        purchasedTiers.append(tier)
        afterPurchase()
        return purchaseOutcome
    }

    func restore() async -> RestoreOutcome {
        restores += 1
        afterRestore()
        return restoreOutcome
    }
}

/// A store that answers its readings in order, then the last one again.
final class SequenceSubscriptionStore: SubscriptionStore, @unchecked Sendable {
    private let lock = NSLock()
    private let readings: [SubscriptionReading]
    private var count = 0

    init(_ readings: [SubscriptionReading]) {
        self.readings = readings
    }

    var reads: Int { lock.withLock { count } }

    func read() async -> SubscriptionReading {
        lock.withLock {
            count += 1
            return readings[min(count, readings.count) - 1]
        }
    }

    func changes() -> AsyncStream<Void> {
        AsyncStream { $0.finish() }
    }
}

/// The gate on Settings (task 217): the decision for each state, the
/// locked default, the popup's content, purchase and restore through the
/// storefront seam, the read-only rule, the free zip code and the DEBUG
/// state. The StoreKit versions of purchase and restore are in
/// `StoreKitPurchaseTests` (`StoreKitSubscriptionTests`, serialized).
@Suite @MainActor struct SettingsGateTests {
    nonisolated static let bothOffers = OfferStatus.available(StoreOffers(base: StoreOffer(displayPrice: "$2.99"), ai: StoreOffer(displayPrice: "$5.99")))
    private static let refused: PurchasePerformer = { _, _ in throw CancellationError() }

    /// A gate over the real `SubscriptionModel`, whose store first answers `standing`.
    private func gate(
        _ state: SubscriptionStanding,
        read: Bool = true,
        storefront: ScriptedStorefront = ScriptedStorefront()
    ) async -> (UpgradeModel, ScriptedSubscriptionStore, ScriptedStorefront) {
        let store = ScriptedSubscriptionStore(FixedSubscriptionStore.reading(for: state))
        let model = SubscriptionModel(store: store)
        if read { await model.refresh() }
        let gate = UpgradeModel(subscription: model, storefront: storefront, confirmReads: 3, confirmDelay: .milliseconds(10))
        return (gate, store, storefront)
    }

    // MARK: The decision

    @Test func theGateDecidesForEachState() {
        #expect(SettingsGate.decision(for: .subscribed) == .settings)
        #expect(SettingsGate.decision(for: .free) == .popup(.free))
        #expect(SettingsGate.decision(for: .lapsed) == .popup(.lapsed))
        #expect(SettingsGate.decision(for: .unknown) == .popup(.unknown))
    }

    /// Both tiers open Settings in full: the 2.99 tier is Settings, own
    /// sites, calendars and sync (task 229).
    @Test(arguments: SubscriptionStanding.allCases)
    func theGateModelFollowsTheRealSubscription(_ standing: SubscriptionStanding) async {
        let (gate, _, _) = await gate(standing)
        #expect(gate.standing == standing)
        #expect(gate.tier == standing.tier)
        #expect(gate.decision == SettingsGate.decision(for: standing.state))
        #expect(gate.settingsAccess.isReadOnly == (standing.state != .subscribed))
    }

    /// The production default is locked: before any read the state is the
    /// starting Unknown, the gate shows the popup (its checking line),
    /// Settings would be read-only, and the environment's default is
    /// read-only too.
    @Test func theProductionDefaultIsLocked() {
        let wiring = SeasignApp.productionSubscription(realStore: HeldSubscriptionStore(), storefront: ScriptedStorefront())
        #expect(wiring.gate.state == .unknown)
        #expect(!wiring.gate.hasAnswered)
        #expect(wiring.gate.decision == .popup(.unknown))
        #expect(wiring.gate.popupKind == nil)
        #expect(wiring.gate.content.headline == UpgradeWords.checkingHeadline)
        #expect(wiring.gate.content.buttons == [.changeZip])
        #expect(wiring.gate.settingsAccess == .readOnly)
        #expect(EnvironmentValues().settingsAccess == .readOnly)
        #if DEBUG
        #expect(wiring.gate.debugState == nil)
        #endif
    }

    /// The re-read when the popup opens can open Settings: a subscriber who
    /// taps before the first read landed sees the checking line, then
    /// Settings.
    @Test func openingThePopupReadsAgainAndLoadsTheProduct() async {
        let (gate, store, storefront) = await gate(.ai, read: false)
        #expect(gate.decision == .popup(.unknown))
        await gate.opened()
        #expect(store.reads == 1)
        #expect(storefront.loads == 1)
        #expect(gate.decision == .settings)
        #expect(gate.offer == Self.bothOffers)
        #expect(storefront.restores == 0)
        #expect(storefront.purchases == 0)
    }

    @Test func comingBackToTheForegroundReadsAgain() async {
        let (gate, store, _) = await gate(.lapsed)
        store.reading = FixedSubscriptionStore.reading(for: .base)
        await gate.refreshSubscription()
        #expect(gate.decision == .settings)
    }

    // MARK: The popup's content

    /// Both prices, each the product's own, in the approved wording (task 229).
    @Test func theFreePopup() {
        let content = UpgradePopupContent.make(kind: .free, offer: Self.bothOffers)
        #expect(content.headline == "You need an account to update settings.")
        #expect(content.showsDescription)
        #expect(content.renewalLine == "Renews monthly until you cancel.")
        #expect(!content.storeUnreachable)
        #expect(content.showsTerms)
        #expect(content.buttons == [.subscribe(price: "$2.99"), .subscribeWithAI(price: "$5.99"), .restorePurchases, .changeZip])
        #expect(UpgradeWords.description == "A subscription lets you choose your own sites, connect your calendars and keep everything in sync across your devices. Add AI search to find new articles on your interests.")
        #expect(UpgradeWords.subscribe("$2.99") == "Subscribe — $2.99 a month")
        #expect(UpgradeWords.subscribeWithAI("$5.99") == "With AI search — $5.99 a month")
    }

    /// The lapsed popup offers both too, with the products' own prices in
    /// whatever currency they come (never a hard-coded one).
    @Test func theLapsedPopup() {
        let offers = OfferStatus.available(StoreOffers(base: StoreOffer(displayPrice: "2,99 €"), ai: StoreOffer(displayPrice: "5,99 €")))
        let content = UpgradePopupContent.make(kind: .lapsed, offer: offers)
        #expect(content.headline == "Your subscription isn't active.")
        #expect(content.showsDescription)
        #expect(content.renewalLine == "Renews monthly until you cancel.")
        #expect(content.showsTerms)
        #expect(content.buttons == [
            .subscribe(price: "2,99 €"), .subscribeWithAI(price: "5,99 €"),
            .restorePurchases, .viewSettings, .manageSubscription, .changeZip,
        ])
        #expect(UpgradeWords.subscribeWithAI("5,99 €") == "With AI search — 5,99 € a month")
    }

    /// Only one product loaded: only its button, never a price for the other.
    @Test func oneProductLoadedOffersOnlyThatOne() {
        let baseOnly = UpgradePopupContent.make(kind: .free, offer: .available(StoreOffers(base: StoreOffer(displayPrice: "$2.99"), ai: nil)))
        #expect(baseOnly.buttons == [.subscribe(price: "$2.99"), .restorePurchases, .changeZip])
        let aiOnly = UpgradePopupContent.make(kind: .free, offer: .available(StoreOffers(base: nil, ai: StoreOffer(displayPrice: "$5.99"))))
        #expect(aiOnly.buttons == [.subscribeWithAI(price: "$5.99"), .restorePurchases, .changeZip])
        #expect(OfferStatus(StoreOffers(base: nil, ai: nil)) == .unavailable)
    }

    /// Unknown never claims there is no subscription and never offers to
    /// buy; it offers VIEW SETTINGS (task 220, the user's decision).
    @Test(arguments: [OfferStatus.loading, .unavailable, SettingsGateTests.bothOffers])
    func theUnknownPopup(_ offer: OfferStatus) {
        let content = UpgradePopupContent.make(kind: .unknown, offer: offer)
        #expect(content.headline == "We couldn't check your subscription. Check your connection and try again.")
        #expect(!content.showsDescription)
        #expect(content.renewalLine == nil)
        #expect(!content.buttons.contains { $0.isPurchase })
        #expect(content.buttons == [.tryAgain, .restorePurchases, .viewSettings, .changeZip])
    }

    /// Free stays popup-only, and the checking line has no VIEW SETTINGS.
    @Test(arguments: [OfferStatus.loading, .unavailable, SettingsGateTests.bothOffers])
    func onlyLapsedAndUnknownOfferViewSettings(_ offer: OfferStatus) {
        #expect(!UpgradePopupContent.make(kind: .free, offer: offer).buttons.contains(.viewSettings))
        #expect(!UpgradePopupContent.make(kind: nil, offer: offer).buttons.contains(.viewSettings))
        #expect(UpgradePopupContent.make(kind: .lapsed, offer: offer).buttons.contains(.viewSettings))
        #expect(UpgradePopupContent.make(kind: .unknown, offer: offer).buttons.contains(.viewSettings))
    }

    /// The hard rule on Unknown's read-only Settings (task 220): VIEW
    /// SETTINGS unlocks nothing that sends or costs money. AI search stays
    /// locked and off, there is no AI plan line or purchase, and only the
    /// read-only rule's usable controls work.
    @Test func unknownsReadOnlySettingsOpensNoAIPath() async {
        let (gate, _, storefront) = await gate(.unknown)
        await gate.loadOffer()
        #expect(gate.content.buttons.contains(.viewSettings))
        #expect(gate.settingsAccess == .readOnly)
        #expect(!gate.settingsAccess.allows(.aiSearch))
        #expect(!gate.settingsAccess.allows(.followSite))
        #expect(!gate.settingsAccess.allows(.connectGoogle))
        #expect(gate.settingsAccess.allows(.changeHUDColour))
        #expect(gate.aiPlanUpsell == nil)
        #expect(!AIRule.mayRun(gate.subscription.access))
        for tier in SubscriptionTier.allCases {
            #expect(!gate.mayBuy(tier))
            await gate.upgrade(to: tier, Self.refused)
        }
        #expect(storefront.purchases == 0)
    }

    /// Free never sees Settings, even read-only: Settings on screen goes
    /// back to the popup when a read says Free; Lapsed and Unknown keep it.
    @Test func onlyFreeLeavesSettings() {
        #expect(SettingsGate.leavesSettings(for: .free))
        #expect(!SettingsGate.leavesSettings(for: .lapsed))
        #expect(!SettingsGate.leavesSettings(for: .unknown))
        #expect(!SettingsGate.leavesSettings(for: .subscribed))
    }

    /// A first read that never lands (StoreKit has no deadline) does not
    /// leave the popup on "Checking" for ever: after the patience it shows
    /// the Unknown popup, with TRY AGAIN and VIEW SETTINGS and nothing to buy.
    @Test func aFirstReadThatNeverLandsShowsUnknown() async {
        let store = CancellableSubscriptionStore(FixedSubscriptionStore.reading(for: .ai))
        store.hangs = true
        let model = SubscriptionModel(store: store)
        let gate = UpgradeModel(subscription: model, storefront: ScriptedStorefront(), patience: .milliseconds(50))
        #expect(gate.popupKind == nil)
        #expect(gate.content.headline == UpgradeWords.checkingHeadline)
        let opening = Task { await gate.opened() }
        #expect(await pollUntil { gate.popupKind == .unknown })
        #expect(!gate.hasAnswered)
        #expect(gate.content.buttons == [.tryAgain, .restorePurchases, .viewSettings, .changeZip])
        #expect(gate.settingsAccess == .readOnly)
        #expect(!gate.mayBuy(.base) && !gate.mayBuy(.ai))
        opening.cancel()
        await opening.value
        // A read that lands later is used as usual.
        store.hangs = false
        await gate.tryAgain()
        #expect(gate.decision == .settings)
    }

    /// A first read that lands in time never shows Unknown.
    @Test func aQuickFirstReadNeverShowsUnknown() async throws {
        let (gate, _, _) = await gate(.free, read: false)
        await gate.opened()
        try await Task.sleep(for: .milliseconds(30))
        #expect(!gate.checkTookTooLong)
        #expect(gate.popupKind == .free)
    }

    /// TRY AGAIN whose read never returns frees its button after the
    /// patience, so it can be tapped again; the older tap's end does not
    /// free the newer one's wait.
    @Test func tryAgainDoesNotStayBusyForEver() async {
        // Each read waits for its own answer or its own cancellation.
        let store = GatedSubscriptionStore()
        let model = SubscriptionModel(store: store)
        let launch = Task { await model.refresh() }
        #expect(await pollUntil { store.isWaiting(0) })
        store.answer(0, with: .failed)
        _ = await launch.value
        // Long enough for the polls (50 ms apart) to see the button busy.
        let gate = UpgradeModel(subscription: model, storefront: ScriptedStorefront(), patience: .milliseconds(500))
        #expect(gate.popupKind == .unknown)
        let first = Task { await gate.tryAgain() }
        #expect(await pollUntil { gate.busy == .checking })
        #expect(store.isWaiting(1))
        #expect(await pollUntil { gate.busy == nil })
        #expect(store.isWaiting(1))
        // A second tap starts another read.
        let second = Task { await gate.tryAgain() }
        #expect(await pollUntil { store.isWaiting(2) })
        #expect(gate.busy == .checking)
        // The first tap ending does not free the second one's wait.
        first.cancel()
        await first.value
        #expect(gate.busy == .checking)
        store.answer(2, with: .failed)
        await second.value
        #expect(gate.busy == nil)
        #expect(gate.popupKind == .unknown)
    }

    /// Nothing is bought while a re-read started by TRY AGAIN is running,
    /// even once its wait has outlasted the patience and freed the button
    /// (task 220's review): a Free popup whose products had failed to load
    /// gets them on TRY AGAIN while the subscription read hangs; SUBSCRIBE
    /// does nothing until that read lands.
    @Test func nothingIsBoughtWhileATryAgainReadIsRunning() async {
        let store = GatedSubscriptionStore()
        let model = SubscriptionModel(store: store)
        let launch = Task { await model.refresh() }
        #expect(await pollUntil { store.isWaiting(0) })
        store.answer(0, with: FixedSubscriptionStore.reading(for: .free))
        _ = await launch.value
        let storefront = ScriptedStorefront()
        storefront.offers = StoreOffers(base: nil, ai: nil)
        // Cancelled, so a purchase that does start reads nothing afterwards
        // (every read of this store waits for the test).
        storefront.purchaseOutcome = .cancelled
        let gate = UpgradeModel(subscription: model, storefront: storefront, patience: .milliseconds(100))
        await gate.loadOffer()
        #expect(gate.offer == .unavailable)
        #expect(gate.mayBuy(.base))

        storefront.offers = StoreOffers(base: StoreOffer(displayPrice: "$2.99"), ai: StoreOffer(displayPrice: "$5.99"))
        let retry = Task { await gate.tryAgain() }
        #expect(await pollUntil { store.isWaiting(1) })
        // The patience runs out: the button is free, the products loaded,
        // the popup still shows the earlier Free answer.
        #expect(await pollUntil { gate.busy == nil && gate.offer == Self.bothOffers })
        #expect(gate.popupKind == .free)
        #expect(gate.rereadsInFlight == 1)
        #expect(!gate.mayBuy(.base) && !gate.mayBuy(.ai))
        await gate.upgrade(to: .base, Self.refused)
        await gate.upgrade(to: .ai, Self.refused)
        #expect(storefront.purchases == 0)

        // Once the read lands, buying is possible again on its answer.
        store.answer(1, with: FixedSubscriptionStore.reading(for: .free))
        await retry.value
        #expect(gate.rereadsInFlight == 0)
        #expect(gate.mayBuy(.base))
        await gate.upgrade(to: .base, Self.refused)
        #expect(storefront.purchases == 1)
    }

    /// Task 14 (from task 220's re-review): a TRY AGAIN read that never
    /// returns does not block buying for the rest of the session. A newer
    /// TRY AGAIN whose read lands (Free) frees it; nothing is bought while
    /// the newest re-read is still in flight.
    @Test func aHungReadDoesNotBlockBuyingOnceANewerOneLands() async {
        let store = GatedSubscriptionStore()
        let model = SubscriptionModel(store: store)
        let launch = Task { await model.refresh() }
        #expect(await pollUntil { store.isWaiting(0) })
        store.answer(0, with: FixedSubscriptionStore.reading(for: .free))
        _ = await launch.value
        let storefront = ScriptedStorefront()
        storefront.purchaseOutcome = .cancelled
        let gate = UpgradeModel(subscription: model, storefront: storefront, patience: .milliseconds(100))
        await gate.loadOffer()
        #expect(gate.mayBuy(.base))

        // The first TRY AGAIN's read hangs; its patience frees the button.
        let hung = Task { await gate.tryAgain() }
        #expect(await pollUntil { store.isWaiting(1) })
        #expect(await pollUntil { gate.busy == nil })
        #expect(!gate.mayBuy(.base))

        // A newer TRY AGAIN: blocked while its own read runs, free once it lands.
        let newer = Task { await gate.tryAgain() }
        #expect(await pollUntil { store.isWaiting(2) })
        #expect(!gate.mayBuy(.base))
        store.answer(2, with: FixedSubscriptionStore.reading(for: .free))
        await newer.value
        #expect(gate.rereadsInFlight == 1)
        #expect(gate.popupKind == .free)
        #expect(gate.mayBuy(.base) && gate.mayBuy(.ai))
        await gate.upgrade(to: .base, Self.refused)
        #expect(storefront.purchases == 1)

        // The old read landing late changes nothing.
        store.answer(1, with: FixedSubscriptionStore.reading(for: .free))
        await hung.value
        #expect(gate.rereadsInFlight == 0)
        #expect(gate.mayBuy(.base))
    }

    /// The lead's case (task 220's re-review): the Free popup has no TRY
    /// AGAIN once the products load, so the hung read is followed by another
    /// kind of read (the app coming to the foreground). That one landing
    /// Free frees buying.
    @Test func aHungReadIsClearedByAnyNewerReadThatLands() async {
        let store = GatedSubscriptionStore()
        let model = SubscriptionModel(store: store)
        let launch = Task { await model.refresh() }
        #expect(await pollUntil { store.isWaiting(0) })
        store.answer(0, with: FixedSubscriptionStore.reading(for: .free))
        _ = await launch.value
        let storefront = ScriptedStorefront()
        storefront.purchaseOutcome = .cancelled
        let gate = UpgradeModel(subscription: model, storefront: storefront, patience: .milliseconds(100))
        await gate.loadOffer()

        let hung = Task { await gate.tryAgain() }
        #expect(await pollUntil { store.isWaiting(1) })
        #expect(await pollUntil { gate.busy == nil })
        #expect(!gate.mayBuy(.base))

        let foreground = Task { await gate.refreshSubscription() }
        #expect(await pollUntil { store.isWaiting(2) })
        #expect(!gate.mayBuy(.base))
        store.answer(2, with: FixedSubscriptionStore.reading(for: .free))
        await foreground.value
        #expect(gate.mayBuy(.base))
        await gate.upgrade(to: .base, Self.refused)
        #expect(storefront.purchases == 1)

        store.answer(1, with: FixedSubscriptionStore.reading(for: .free))
        await hung.value
    }

    /// A read that started BEFORE the TRY AGAIN tap does not end the block
    /// when it lands; one started after does.
    @Test func aReadStartedBeforeTheTapDoesNotClearIt() async {
        let store = GatedSubscriptionStore()
        let model = SubscriptionModel(store: store)
        let launch = Task { await model.refresh() }
        #expect(await pollUntil { store.isWaiting(0) })
        store.answer(0, with: FixedSubscriptionStore.reading(for: .free))
        _ = await launch.value
        let storefront = ScriptedStorefront()
        storefront.purchaseOutcome = .cancelled
        let gate = UpgradeModel(subscription: model, storefront: storefront, patience: .milliseconds(100))
        await gate.loadOffer()

        let early = Task { await gate.refreshSubscription() }
        #expect(await pollUntil { store.isWaiting(1) })
        let hung = Task { await gate.tryAgain() }
        #expect(await pollUntil { store.isWaiting(2) })
        store.answer(1, with: FixedSubscriptionStore.reading(for: .free))
        await early.value
        #expect(await pollUntil { gate.busy == nil })
        #expect(!gate.mayBuy(.base))
        await gate.upgrade(to: .base, Self.refused)
        #expect(storefront.purchases == 0)

        let later = Task { await gate.refreshSubscription() }
        #expect(await pollUntil { store.isWaiting(3) })
        store.answer(3, with: FixedSubscriptionStore.reading(for: .free))
        await later.value
        #expect(gate.mayBuy(.base))

        store.answer(2, with: FixedSubscriptionStore.reading(for: .free))
        await hung.value
    }

    /// No product, no price: never a hard-coded one, and nothing to buy.
    @Test(arguments: [SettingsGate.PopupKind.free, .lapsed])
    func aProductThatWillNotLoadShowsNoPrice(_ kind: SettingsGate.PopupKind) {
        let content = UpgradePopupContent.make(kind: kind, offer: .unavailable)
        #expect(content.renewalLine == nil)
        #expect(content.storeUnreachable)
        #expect(!content.buttons.contains { $0.isPurchase })
        #expect(content.buttons.first == .tryAgain)
        #expect(content.buttons.contains(.restorePurchases))
        let loading = UpgradePopupContent.make(kind: kind, offer: .loading)
        #expect(loading.renewalLine == nil)
        #expect(!loading.storeUnreachable)
        #expect(!loading.buttons.contains { $0.isPurchase })
    }

    @Test func theStoreUnreachableLine() {
        #expect(UpgradeWords.storeUnreachable == "The App Store can't be reached right now. Try again in a moment.")
        #expect(UpgradeWords.termsURL.absoluteString == "https://artisan.technology/seasign-terms")
    }

    @Test func tryAgainReloadsTheProducts() async {
        let storefront = ScriptedStorefront()
        storefront.offers = StoreOffers(base: nil, ai: nil)
        let (gate, _, _) = await gate(.free, storefront: storefront)
        await gate.loadOffer()
        #expect(gate.offer == .unavailable)
        storefront.offers = StoreOffers(base: StoreOffer(displayPrice: "$2.99"), ai: StoreOffer(displayPrice: "$5.99"))
        await gate.tryAgain()
        #expect(gate.offer == Self.bothOffers)
        #expect(gate.content.buttons.first == .subscribe(price: "$2.99"))
    }

    // MARK: The AI section for a 2.99 subscriber (task 229)

    /// A 2.99 subscriber sees the approved line with the AI product's own
    /// price and ADD AI SEARCH; nobody else sees either.
    @Test func theAIPlanLineIsForTheBaseTierOnly() {
        let upsell = AIPlanUpsell.make(standing: .base, offer: Self.bothOffers)
        #expect(upsell?.line == "AI search is part of the $5.99 plan.")
        #expect(upsell?.showsAddAISearch == true)
        #expect(upsell?.storeUnreachable == false)
        let euro = OfferStatus.available(StoreOffers(base: nil, ai: StoreOffer(displayPrice: "5,99 €")))
        #expect(AIPlanUpsell.make(standing: .base, offer: euro)?.line == "AI search is part of the 5,99 € plan.")
        for standing in SubscriptionStanding.allCases where standing != .base {
            #expect(AIPlanUpsell.make(standing: standing, offer: Self.bothOffers) == nil, "\(standing)")
        }
        #expect(UpgradeWords.addAISearch == "Add AI search")
    }

    /// Without the AI product's price: no price at all and no button.
    @Test func theAIPlanLineWithoutTheProductHasNoPrice() {
        let none = AIPlanUpsell.make(standing: .base, offer: .unavailable)
        #expect(none?.line == UpgradeWords.aiPlanLineWithoutPrice)
        #expect(none?.line.contains("$") == false)
        #expect(none?.showsAddAISearch == false)
        #expect(none?.storeUnreachable == true)
        let baseOnly = AIPlanUpsell.make(standing: .base, offer: .available(StoreOffers(base: StoreOffer(displayPrice: "$2.99"), ai: nil)))
        #expect(baseOnly?.showsAddAISearch == false)
        #expect(baseOnly?.line.contains("$2.99") == false)
        let loading = AIPlanUpsell.make(standing: .base, offer: .loading)
        #expect(loading?.storeUnreachable == false)
        #expect(loading?.showsAddAISearch == false)
    }

    /// ADD AI SEARCH buys the AI product (an upgrade) and the gate waits for
    /// the AI tier: the state was Subscribed already, so a read that still
    /// says `base` is not taken as done.
    @Test func addAISearchUpgradesAndWaitsForTheAITier() async {
        let base = FixedSubscriptionStore.reading(for: .base)
        let store = SequenceSubscriptionStore([base, base, base, FixedSubscriptionStore.reading(for: .ai)])
        let model = SubscriptionModel(store: store)
        await model.refresh()
        let storefront = ScriptedStorefront()
        let gate = UpgradeModel(subscription: model, storefront: storefront, confirmReads: 3, confirmDelay: .milliseconds(1))
        await gate.loadOffer()
        #expect(gate.aiPlanUpsell?.showsAddAISearch == true)
        await gate.upgrade(to: .ai, Self.refused)
        #expect(storefront.purchasedTiers == [.ai])
        #expect(store.reads == 4)
        #expect(gate.standing == .ai)
        #expect(gate.note == nil)
        #expect(gate.aiPlanUpsell == nil)
    }

    /// Status entries that disagree on the tier (task 220, from task 229's
    /// review): `base` for AI search, and nothing is sold, since the person
    /// may hold an active AI subscription. Settings is still open.
    @Test func entriesThatDisagreeOnTheTierSellNothing() async {
        let reading = SubscriptionReading.statuses([
            RenewalFact(renewalState: .subscribed, isVerified: true, expirationDate: .distantFuture, productID: SubscriptionRules.aiProductID),
            RenewalFact(renewalState: .subscribed, isVerified: true, expirationDate: .distantFuture, productID: SubscriptionRules.productID),
        ])
        let store = ScriptedSubscriptionStore(reading)
        let model = SubscriptionModel(store: store)
        await model.refresh()
        let storefront = ScriptedStorefront()
        let gate = UpgradeModel(subscription: model, storefront: storefront)
        await gate.loadOffer()
        #expect(gate.standing == .base)
        #expect(gate.tierInDoubt)
        #expect(gate.decision == .settings)
        #expect(!AIRule.mayRun(model.access))
        #expect(gate.aiPlanUpsell == nil)
        for tier in SubscriptionTier.allCases {
            #expect(!gate.mayBuy(tier))
            await gate.upgrade(to: tier, Self.refused)
        }
        #expect(storefront.purchases == 0)
        // A later read that agrees clears the doubt.
        store.reading = FixedSubscriptionStore.reading(for: .base)
        await gate.refreshSubscription()
        #expect(!gate.tierInDoubt)
        #expect(gate.mayBuy(.ai))
        #expect(gate.aiPlanUpsell?.showsAddAISearch == true)
    }

    @Test func anUpgradeTheStoreNeverConfirmsSaysSo() async {
        let (gate, store, _) = await gate(.base)
        await gate.loadOffer()
        let before = store.reads
        await gate.upgrade(to: .ai, Self.refused)
        #expect(store.reads == before + 3)
        #expect(gate.standing == .base)
        #expect(gate.note == .purchaseNotConfirmed)
    }

    // MARK: Purchase

    /// Either tier, from Free or Lapsed: the purchase asks for that tier's
    /// product and the tier read back is the one bought.
    @Test(arguments: [SubscriptionStanding.free, .lapsed], SubscriptionTier.allCases)
    func aPurchaseUnlocksSettings(_ standing: SubscriptionStanding, _ tier: SubscriptionTier) async {
        let (gate, store, storefront) = await gate(standing)
        storefront.afterPurchase = { store.reading = FixedSubscriptionStore.reading(for: tier == .ai ? .ai : .base) }
        await gate.loadOffer()
        await gate.upgrade(to: tier, Self.refused)
        #expect(storefront.purchasedTiers == [tier])
        #expect(gate.decision == .settings)
        #expect(gate.tier == tier)
        #expect(gate.note == nil)
        #expect(gate.busy == nil)
    }

    /// StoreKit may report the new subscription a moment late (iOS 18.3):
    /// the gate reads again until it does.
    @Test func aPurchaseReportedLateStillUnlocks() async {
        // The launch read, then two reads after the purchase still say Free;
        // the third says Subscribed.
        let free = FixedSubscriptionStore.reading(for: .free)
        let store = SequenceSubscriptionStore([free, free, free, FixedSubscriptionStore.reading(for: .base)])
        let model = SubscriptionModel(store: store)
        await model.refresh()
        let gate = UpgradeModel(subscription: model, storefront: ScriptedStorefront(), confirmReads: 3, confirmDelay: .milliseconds(1))
        await gate.loadOffer()
        await gate.upgrade(to: .base, Self.refused)
        #expect(store.reads == 4)
        #expect(gate.decision == .settings)
        #expect(gate.note == nil)
    }

    @Test func aPurchaseTheStoreNeverConfirmsSaysSo() async {
        let (gate, store, _) = await gate(.free)
        await gate.loadOffer()
        let before = store.reads
        await gate.upgrade(to: .base, Self.refused)
        #expect(store.reads == before + 3)
        #expect(gate.decision == .popup(.free))
        #expect(gate.note == .purchaseNotConfirmed)
    }

    @Test(arguments: [
        (PurchaseOutcome.cancelled, UpgradeNote?.none),
        (.pending, .purchasePending),
        (.failed(nothingCharged: true), .purchaseFailed(nothingCharged: true)),
        (.failed(nothingCharged: false), .purchaseFailed(nothingCharged: false)),
        (.unverified, .purchaseUnverified),
    ])
    func aPurchaseThatDidNotGoThroughChangesNothing(_ outcome: PurchaseOutcome, _ note: UpgradeNote?) async {
        let storefront = ScriptedStorefront()
        storefront.purchaseOutcome = outcome
        let (gate, store, _) = await gate(.free, storefront: storefront)
        await gate.loadOffer()
        await gate.upgrade(to: .base, Self.refused)
        #expect(gate.state == .free)
        #expect(gate.decision == .popup(.free))
        #expect(gate.note == note)
        #expect(store.reading == FixedSubscriptionStore.reading(for: .free))
    }

    @Test func thePurchaseWordsAreHonest() {
        #expect(UpgradeNote.purchasePending.text == "Your purchase is waiting for approval.")
        #expect(UpgradeNote.purchaseFailed(nothingCharged: true).text == "The purchase didn't go through. Nothing was charged.")
        // Only said where it is certain.
        #expect(!UpgradeNote.purchaseFailed(nothingCharged: false).text.contains("charged"))
        #expect(!UpgradeNote.purchaseUnverified.text.contains("Nothing was charged"))
    }

    /// Who may buy what, refused by the model itself, not only by the
    /// buttons (task 229): either tier from Free or Lapsed; only the AI tier
    /// from the 2.99 tier (an upgrade); nothing from Unknown (it may be a
    /// subscriber) or from the AI tier (a subscriber must not buy twice).
    @Test(arguments: SubscriptionStanding.allCases, SubscriptionTier.allCases)
    func whoMayBuyWhat(_ standing: SubscriptionStanding, _ tier: SubscriptionTier) async {
        let allowed = switch standing {
        case .free, .lapsed: true
        case .base: tier == .ai
        case .ai, .unknown: false
        }
        let (gate, _, storefront) = await gate(standing)
        await gate.loadOffer()
        #expect(gate.offer == Self.bothOffers)
        #expect(gate.mayBuy(tier) == allowed)
        await gate.upgrade(to: tier, Self.refused)
        #expect(storefront.purchases == (allowed ? 1 : 0), "\(standing) \(tier)")
        #expect(gate.busy == nil)
        if !allowed { #expect(gate.note == nil) }
    }

    /// Before any read has landed the state is the starting Unknown: no purchase either.
    @Test func noPurchaseBeforeTheFirstRead() async {
        let (gate, _, storefront) = await gate(.free, read: false)
        await gate.loadOffer()
        for tier in SubscriptionTier.allCases {
            #expect(!gate.mayBuy(tier))
            await gate.upgrade(to: tier, Self.refused)
        }
        #expect(storefront.purchases == 0)
    }

    /// A tier whose product did not load cannot be bought, even when the
    /// other one did.
    @Test func noPurchaseWithoutThatTiersProduct() async {
        let storefront = ScriptedStorefront()
        storefront.offers = StoreOffers(base: StoreOffer(displayPrice: "$2.99"), ai: nil)
        let (gate, _, _) = await gate(.free, storefront: storefront)
        await gate.loadOffer()
        await gate.upgrade(to: .ai, Self.refused)
        #expect(storefront.purchases == 0)
        storefront.offers = StoreOffers(base: nil, ai: nil)
        await gate.loadOffer()
        await gate.upgrade(to: .base, Self.refused)
        #expect(storefront.purchases == 0)
    }

    /// The thrown-error mapping of the live storefront.
    @Test func thrownPurchaseErrors() {
        #expect(StoreKitStorefront.outcome(of: StoreKitError.userCancelled) == .cancelled)
        #expect(StoreKitStorefront.outcome(of: Product.PurchaseError.purchaseNotAllowed) == .failed(nothingCharged: true))
        #expect(StoreKitStorefront.outcome(of: StoreKitError.networkError(URLError(.notConnectedToInternet))) == .failed(nothingCharged: false))
        #expect(StoreKitStorefront.outcome(of: URLError(.timedOut)) == .failed(nothingCharged: false))
    }

    // MARK: Restore

    @Test func aRestoreThatFindsTheSubscriptionOpensSettings() async {
        let (gate, store, storefront) = await gate(.lapsed)
        storefront.afterRestore = { store.reading = FixedSubscriptionStore.reading(for: .base) }
        await gate.restore()
        #expect(storefront.restores == 1)
        #expect(gate.decision == .settings)
        #expect(gate.note == nil)
    }

    @Test(arguments: [SubscriptionStanding.free, .lapsed])
    func aRestoreThatFindsNothingSaysSo(_ state: SubscriptionStanding) async {
        let (gate, _, _) = await gate(state)
        await gate.restore()
        #expect(gate.decision == .popup(state == .free ? .free : .lapsed))
        #expect(gate.note == .restoreFoundNothing)
        #expect(gate.note?.text == "No active subscription was found for this Apple Account.")
    }

    /// A failed or cancelled sync, or a state that can't be read afterwards,
    /// never says there is no subscription.
    @Test func aRestoreThatCouldNotCheckSaysSo() async {
        let storefront = ScriptedStorefront()
        storefront.restoreOutcome = .failed
        let (gate, _, _) = await gate(.free, storefront: storefront)
        await gate.restore()
        #expect(gate.note == .restoreFailed)

        let (unknown, _, _) = await self.gate(.unknown)
        await unknown.restore()
        #expect(unknown.note == .restoreFailed)
        #expect(!UpgradeNote.restoreFailed.text.contains("No active subscription"))
    }

    // MARK: Read-only Settings

    /// The read-only rule as a table: what stays usable without a
    /// subscription, and that everything works when Subscribed.
    @Test func theReadOnlyRule() {
        // The HUD colour is usable: the user's exception of 2026-11-27
        // (task 220) to "only the zip code changes without a subscription".
        let usable: Set<SettingsAction> = [
            .changeZip, .changeHUDColour, .disconnectGoogle, .removeCalendarLink,
            .removeSite, .removeListenLink, .refreshHeadlines, .restorePurchases, .manageSubscription,
            // Task 14: a lapsed person can always sign out and delete the account.
            .signOut, .deleteAccount,
        ]
        let locked: Set<SettingsAction> = [
            .connectGoogle, .chooseGoogleCalendars, .chooseNewEventsCalendar,
            .addCalendarLink, .followSite, .addListenLink, .aiSearch, .chooseVoice,
        ]
        #expect(usable.union(locked) == Set(SettingsAction.allCases))
        #expect(usable.isDisjoint(with: locked))
        for state in SubscriptionState.allCases {
            let access = SettingsAccess(state: state)
            for action in SettingsAction.allCases {
                let expected = state == .subscribed || usable.contains(action)
                #expect(access.allows(action) == expected, "\(state) \(action)")
            }
        }
    }

    /// The accent line under a field turns grey with the field (task 220).
    @Test func aDisabledFieldsRuleIsGrey() {
        #expect(HUDRule.usesAccent(accent: true, isEnabled: true))
        #expect(!HUDRule.usesAccent(accent: true, isEnabled: false))
        #expect(!HUDRule.usesAccent(accent: false, isEnabled: true))
    }

    /// Settings opened while Subscribed turns read-only when a later read
    /// says Lapsed, and editable again on renewal.
    @Test func settingsAccessFollowsTheState() async {
        let (gate, store, _) = await gate(.ai)
        #expect(gate.settingsAccess == .full)
        store.reading = FixedSubscriptionStore.reading(for: .lapsed)
        await gate.refreshSubscription()
        #expect(gate.settingsAccess == .readOnly)
        #expect(gate.settingsAccess.allows(.removeSite))
        #expect(!gate.settingsAccess.allows(.followSite))
        #expect(UpgradeWords.readOnlyNote(gate.state).hasPrefix("Your subscription isn't active"))
        #expect(gate.settingsAccess.allows(.changeHUDColour))
        #expect(!gate.settingsAccess.allows(.aiSearch))
        store.reading = FixedSubscriptionStore.reading(for: .base)
        await gate.refreshSubscription()
        #expect(gate.settingsAccess == .full)
    }

    // MARK: The zip code, free

    @Test(arguments: [SettingsGate.PopupKind?.none, .free, .lapsed, .unknown])
    func everyPopupOffersTheZipCode(_ kind: SettingsGate.PopupKind?) {
        for offer in [OfferStatus.loading, .unavailable, Self.bothOffers] {
            #expect(UpgradePopupContent.make(kind: kind, offer: offer).buttons.last == .changeZip)
        }
    }

    /// A Free person changes the zip from the popup's sheet: the same
    /// editor and save path as Settings, with no subscription asked.
    @Test func theZipChangesWhileFree() async throws {
        let (gate, _, _) = await gate(.free)
        #expect(gate.settingsAccess.allows(.changeZip))
        let today = TodayModel(api: stubbedSkyAPI(), context: try inMemoryContext())
        let editor = ZipEditor(model: today)
        editor.type("1a0-0019")
        #expect(editor.text == "10001")
        #expect(editor.canSave)
        #expect(await editor.save())
        #expect(today.zip == "10001")
        #expect(gate.state == .free)

        editor.type("99999")
        #expect(!(await editor.save()))
        #expect(editor.problem == .unknown)
        #expect(today.zip == "10001")
    }

    // MARK: DEBUG

    #if DEBUG
    /// A debug state changes the gate only: AI search keeps the real model
    /// (`SubscriptionWiringTests`), and the purchase and restore go to the
    /// debug storefront, never StoreKit's.
    @Test func aDebugPurchaseSucceedsWithoutTheStore() async {
        let (gate, store, storefront) = await gate(.unknown)
        gate.setDebugState(.free)
        await gate.loadOffer()
        #expect(gate.decision == .popup(.free))
        #expect(gate.offer == .available(StoreOffers(base: StoreOffer(displayPrice: DebugStorefront.samplePrice), ai: StoreOffer(displayPrice: DebugStorefront.sampleAIPrice))))
        await gate.upgrade(to: .base, Self.refused)
        #expect(gate.decision == .settings)
        #expect(gate.debugState == .base)
        #expect(gate.debugStorefrontForTests.purchases == 1)
        #expect(storefront.purchases == 0)
        // The real subscription is untouched.
        #expect(gate.subscription.access.state == .unknown)
        #expect(store.reading == .failed)

        await gate.restore()
        #expect(storefront.restores == 0)
        #expect(gate.debugStorefrontForTests.restores == 1)
    }

    /// ADD AI SEARCH under a debug `base` stays on the debug storefront and
    /// changes the debug state only; the real model gets no tier from it.
    @Test func aDebugAddAISearchNeverReachesTheStoreOrTheRealModel() async {
        let (gate, store, storefront) = await gate(.unknown)
        gate.setDebugState(.base)
        await gate.loadOffer()
        #expect(gate.aiPlanUpsell?.line == "AI search is part of the \(DebugStorefront.sampleAIPrice) plan.")
        await gate.upgrade(to: .ai, Self.refused)
        #expect(gate.debugState == .ai)
        #expect(gate.debugStorefrontForTests.purchasedTiers == [.ai])
        #expect(storefront.purchases == 0)
        #expect(gate.subscription.access.tier == nil)
        #expect(!AIRule.mayRun(gate.subscription.access))
        #expect(store.reading == .failed)
    }

    @Test func aDebugStateWithNoProductShowsTheUnreachableLine() async {
        let (gate, _, storefront) = await gate(.unknown)
        gate.setDebugState(.free, offerAvailable: false)
        await gate.loadOffer()
        #expect(gate.offer == .unavailable)
        #expect(gate.content.storeUnreachable)
        #expect(storefront.loads == 0)
    }

    @Test func liveGoesBackToTheRealState() async {
        let (gate, _, _) = await gate(.lapsed)
        gate.setDebugState(.ai)
        #expect(gate.decision == .settings)
        gate.setDebugState(nil)
        #expect(gate.decision == .popup(.lapsed))
    }

    /// The launch's debug standing for the gate (task 220): a flag that
    /// shows sample content in Settings gives `ai` unless a state is named;
    /// `live` keeps the real state. It is the gate's only: the wiring keeps
    /// AI search on the real model (`SubscriptionWiringTests`).
    @Test func sampleFlagsGiveTheGateASubscriptionUnlessOneIsNamed() {
        #expect(SubscriptionRules.debugGateStanding(named: nil, showsSettingsSample: true) == .ai)
        #expect(SubscriptionRules.debugGateStanding(named: nil, showsSettingsSample: false) == nil)
        #expect(SubscriptionRules.debugGateStanding(named: "live", showsSettingsSample: true) == nil)
        #expect(SubscriptionRules.debugGateStanding(named: "lapsed", showsSettingsSample: true) == .lapsed)
        #expect(SubscriptionRules.debugGateStanding(named: "unknown", showsSettingsSample: false) == .unknown)
        #expect(SubscriptionRules.debugGateStanding(named: "subscribed", showsSettingsSample: false) == .ai)
        let store = ScriptedSubscriptionStore(.failed)
        let wiring = SeasignApp.subscriptionWiring(
            debugState: SubscriptionRules.debugGateStanding(named: nil, showsSettingsSample: true),
            showAI: false,
            realStore: store
        )
        #expect(wiring.gate.decision == .settings)
        #expect(wiring.ai === wiring.real)
        #expect(!AIRule.mayRun(wiring.ai.access))
    }

    /// The persisted key, in a suite of its own (never the user's defaults).
    @Test func theDebugStateIsKeptUnderOneKey() throws {
        let suite = "SettingsGateTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        SubscriptionDebug.persist(.base, in: defaults)
        #expect(SubscriptionRules.debugNamed(defaults.string(forKey: SubscriptionDebug.key)) == .base)
        SubscriptionDebug.persist(nil, in: defaults)
        #expect(defaults.string(forKey: SubscriptionDebug.key) == nil)
        #expect(SubscriptionDebug.key == "debugSubscription")
    }
    #endif
}
