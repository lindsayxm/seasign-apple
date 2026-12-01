import Foundation
import SwiftUI

/// What tapping settings does (task 217, `plans/2026-11-24-account-and-subscription.md`,
/// "The upgrade flow"). Pure: the state in, the screen out.
///
/// Subscribed opens Settings; Free, Lapsed and Unknown show the upgrade
/// popup. Unknown never opens Settings (fail closed): a state the app cannot
/// determine is not Subscribed.
enum SettingsGate {
    /// The popup's three kinds.
    enum PopupKind: Equatable, Sendable {
        case free, lapsed, unknown
    }

    enum Decision: Equatable, Sendable {
        case settings
        case popup(PopupKind)
    }

    static func decision(for state: SubscriptionState) -> Decision {
        switch state {
        case .subscribed: .settings
        case .free: .popup(.free)
        case .lapsed: .popup(.lapsed)
        case .unknown: .popup(.unknown)
        }
    }

    /// Where the zip prompt on Today goes (task 220).
    enum ZipPromptRoute: Equatable, Sendable {
        /// Settings, through the gate: a subscriber.
        case settings
        /// The zip code sheet alone: the zip is free, so anyone who is not
        /// Subscribed (before the first read too) changes it without
        /// passing the upgrade popup.
        case zipSheet
    }

    static func zipPromptRoute(for state: SubscriptionState) -> ZipPromptRoute {
        state == .subscribed ? .settings : .zipSheet
    }

    /// Whether Settings that is on screen (opened while Subscribed, or by
    /// VIEW SETTINGS) goes back to the popup when the state changes to
    /// `state` (task 220). Only Free does: Free never sees Settings, even
    /// read-only (the user's decision of 2026-11-27); Lapsed and Unknown
    /// keep the read-only Settings they are in.
    static func leavesSettings(for state: SubscriptionState) -> Bool {
        state == .free
    }
}

// MARK: Read-only Settings

/// Everything in Settings that can be done, for the read-only rule.
enum SettingsAction: CaseIterable, Sendable {
    case changeZip
    case changeHUDColour
    case connectGoogle
    case chooseGoogleCalendars
    case chooseNewEventsCalendar
    case disconnectGoogle
    case addCalendarLink
    case removeCalendarLink
    case followSite
    case removeSite
    /// Task 250: adding a Listen link (locked when read-only, like
    /// following a site) and removing one (usable, like removing a site).
    case addListenLink
    case removeListenLink
    case refreshHeadlines
    case aiSearch
    case chooseVoice
    case restorePurchases
    case manageSubscription
    /// Task 14: signing out and deleting the account.
    case signOut
    case deleteAccount
}

/// What Settings allows: everything while Subscribed; otherwise read-only,
/// where everything stays visible and only the zip code, the HUD colour,
/// removing, a free headline refresh and the subscription's own controls
/// work, and so do signing out and deleting the account. The HUD colour is the user's exception (2026-11-27, task 220): a
/// lapsed subscriber may change it; it is stored on the phone and sends
/// nothing. Removing costs nothing, and a lapsed person must never be
/// trapped with data they want gone. Read-only Settings is what Lapsed and
/// Unknown see (VIEW SETTINGS); Free never sees Settings.
/// Fails closed: the environment's default is read-only.
struct SettingsAccess: Equatable, Sendable {
    var isReadOnly: Bool

    static let full = SettingsAccess(isReadOnly: false)
    static let readOnly = SettingsAccess(isReadOnly: true)

    init(isReadOnly: Bool) {
        self.isReadOnly = isReadOnly
    }

    /// Read-only for anything but Subscribed (the hard rule's question).
    init(state: SubscriptionState) {
        isReadOnly = !state.allowsPaidFeatures
    }

    /// What stays usable when read-only.
    static let usableWhenReadOnly: Set<SettingsAction> = [
        .changeZip,
        .changeHUDColour,
        .disconnectGoogle,
        .removeCalendarLink,
        .removeSite,
        .removeListenLink,
        .refreshHeadlines,
        .restorePurchases,
        .manageSubscription,
        // A lapsed or unchecked person must always be able to leave (task
        // 14; deleting needs only a session on the server, never a
        // subscription).
        .signOut,
        .deleteAccount,
    ]

    func allows(_ action: SettingsAction) -> Bool {
        !isReadOnly || Self.usableWhenReadOnly.contains(action)
    }
}

extension EnvironmentValues {
    /// What Settings allows; read-only unless the gate says otherwise.
    @Entry var settingsAccess: SettingsAccess = .readOnly
}

extension View {
    /// Disables this control when Settings does not allow `action`
    /// (`\.settingsAccess`). The one way a Settings section applies the
    /// read-only rule.
    func settingsAction(_ action: SettingsAction) -> some View {
        modifier(SettingsActionGate(action: action))
    }
}

private struct SettingsActionGate: ViewModifier {
    let action: SettingsAction
    @Environment(\.settingsAccess) private var access

    func body(content: Content) -> some View {
        content.disabled(!access.allows(action))
    }
}

// MARK: The popup's content

/// A button on the upgrade popup.
enum PopupButton: Equatable, Sendable {
    /// SUBSCRIBE — <base price> A MONTH: the 2.99 tier.
    case subscribe(price: String)
    /// WITH AI SEARCH — <AI price> A MONTH: the 5.99 tier.
    case subscribeWithAI(price: String)
    case tryAgain
    case restorePurchases
    case viewSettings
    case manageSubscription
    case changeZip

    /// A button that buys, either tier.
    var isPurchase: Bool {
        switch self {
        case .subscribe, .subscribeWithAI: true
        default: false
        }
    }
}

/// The App Store's offer for one product, as the popup needs it.
struct StoreOffer: Equatable, Sendable {
    /// The product's own localized price ("$2.99"); never hard-coded.
    var displayPrice: String
}

/// Both products' offers (task 229); either is nil when it did not load.
struct StoreOffers: Equatable, Sendable {
    var base: StoreOffer?
    var ai: StoreOffer?

    func offer(for tier: SubscriptionTier) -> StoreOffer? {
        switch tier {
        case .base: base
        case .ai: ai
        }
    }
}

/// Whether the products loaded. `available` has at least one; with
/// neither it is `unavailable`.
enum OfferStatus: Equatable, Sendable {
    case loading
    case available(StoreOffers)
    case unavailable

    init(_ offers: StoreOffers) {
        self = offers.base == nil && offers.ai == nil ? .unavailable : .available(offers)
    }

    /// `tier`'s offer, when it loaded.
    func offer(for tier: SubscriptionTier) -> StoreOffer? {
        guard case .available(let offers) = self else { return nil }
        return offers.offer(for: tier)
    }
}

/// What the popup shows, from its kind and the offers. Pure. `kind` nil is
/// "no read has landed yet": only the checking line and the zip code. A
/// first read that takes longer than `UpgradeModel`'s patience is shown as
/// `.unknown` (with TRY AGAIN), not as checking for ever (task 220).
struct UpgradePopupContent: Equatable {
    var headline: String
    var showsDescription = false
    /// The renewal terms, only beside a loaded product's price.
    var renewalLine: String?
    /// The App Store could not be reached for either product.
    var storeUnreachable = false
    var showsTerms = false
    var buttons: [PopupButton]

    static func make(kind: SettingsGate.PopupKind?, offer: OfferStatus) -> UpgradePopupContent {
        guard let kind else {
            return UpgradePopupContent(headline: UpgradeWords.checkingHeadline, buttons: [.changeZip])
        }
        switch kind {
        case .unknown:
            // No claim that the person has no subscription, and nothing to
            // buy: a paying customer must not be pushed to buy twice. VIEW
            // SETTINGS opens the read-only Settings a lapsed subscriber sees,
            // so someone offline can still remove a calendar link or
            // disconnect Google (the user's decision, 2026-11-27).
            return UpgradePopupContent(headline: UpgradeWords.unknownHeadline, buttons: [.tryAgain, .restorePurchases, .viewSettings, .changeZip])
        case .free, .lapsed:
            var content = UpgradePopupContent(
                headline: kind == .free ? UpgradeWords.freeHeadline : UpgradeWords.lapsedHeadline,
                showsDescription: true,
                showsTerms: true,
                buttons: []
            )
            switch offer {
            case .available(let offers):
                // Each button only with its own product's price; one that
                // did not load is left out rather than priced by hand.
                if let base = offers.base { content.buttons.append(.subscribe(price: base.displayPrice)) }
                if let ai = offers.ai { content.buttons.append(.subscribeWithAI(price: ai.displayPrice)) }
                content.renewalLine = UpgradeWords.renewalLine
            case .unavailable:
                content.storeUnreachable = true
                content.buttons.append(.tryAgain)
            case .loading:
                break
            }
            content.buttons.append(.restorePurchases)
            if kind == .lapsed {
                content.buttons += [.viewSettings, .manageSubscription]
            }
            content.buttons.append(.changeZip)
            return content
        }
    }
}

/// What the AI section of Settings shows a 2.99 subscriber (task 229): the
/// 5.99 plan's line with its own price, and ADD AI SEARCH, which buys the
/// AI product (an upgrade). Pure. Nil for anyone else.
struct AIPlanUpsell: Equatable {
    var line: String
    /// The AI product's price did not load: no button, and the line has no price.
    var storeUnreachable: Bool
    var showsAddAISearch: Bool

    /// `tierInDoubt`: entries that disagree on the tier (judged `base`);
    /// the person may hold the AI product already, so nothing is offered.
    static func make(standing: SubscriptionStanding, offer: OfferStatus, tierInDoubt: Bool = false) -> AIPlanUpsell? {
        guard standing == .base, !tierInDoubt else { return nil }
        switch offer.offer(for: .ai) {
        case .some(let ai):
            return AIPlanUpsell(line: UpgradeWords.aiPlanLine(ai.displayPrice), storeUnreachable: false, showsAddAISearch: true)
        case nil:
            // Still loading is not "unreachable".
            return AIPlanUpsell(line: UpgradeWords.aiPlanLineWithoutPrice, storeUnreachable: offer != .loading, showsAddAISearch: false)
        }
    }
}

/// A line the popup shows after an action.
enum UpgradeNote: Equatable, Sendable {
    case purchasePending
    case purchaseFailed(nothingCharged: Bool)
    case purchaseUnverified
    case purchaseNotConfirmed
    case restoreFoundNothing
    case restoreFailed

    var text: String {
        switch self {
        case .purchasePending: UpgradeWords.purchasePending
        case .purchaseFailed(true): UpgradeWords.purchaseFailedNothingCharged
        case .purchaseFailed(false): UpgradeWords.purchaseFailed
        case .purchaseUnverified: UpgradeWords.purchaseUnverified
        case .purchaseNotConfirmed: UpgradeWords.purchaseNotConfirmed
        case .restoreFoundNothing: UpgradeWords.restoreFoundNothing
        case .restoreFailed: UpgradeWords.restoreFailed
        }
    }

    /// Shown as a problem (the white "!"), or as a plain note.
    var isProblem: Bool {
        switch self {
        case .purchasePending, .purchaseNotConfirmed: false
        default: true
        }
    }
}

/// Every string the gate, the popup, the zip sheet and read-only Settings
/// show, in one place (task 217). The first line of the Free popup is the
/// user's own; the rest was approved by the user on 2026-11-30.
enum UpgradeWords {
    // The popup
    static let popupTitle = "Subscription"
    static let freeHeadline = "You need an account to update settings."
    static let lapsedHeadline = "Your subscription isn't active."
    static let unknownHeadline = "We couldn't check your subscription. Check your connection and try again."
    static let checkingHeadline = "Checking your subscription…"
    /// Approved by the user on 2026-11-27.
    static let description = "A subscription lets you choose your own sites, connect your calendars and keep everything in sync across your devices. Add AI search to find new articles on your interests."
    static let renewalLine = "Renews monthly until you cancel."
    static let storeUnreachable = "The App Store can't be reached right now. Try again in a moment."
    static let terms = "Terms and privacy"
    static let termsURL = URL(string: "https://artisan.technology/seasign-terms")!

    // Buttons (shown in capitals). The two purchase buttons are the user's
    // approved wording (2026-11-27); the price is always the product's own.
    static func subscribe(_ displayPrice: String) -> String {
        "Subscribe — \(displayPrice) a month"
    }
    static func subscribeWithAI(_ displayPrice: String) -> String {
        "With AI search — \(displayPrice) a month"
    }
    static let purchasing = "Purchasing"
    static let tryAgain = "Try again"
    static let checking = "Checking"
    static let restorePurchases = "Restore purchases"
    static let restoring = "Restoring"
    static let viewSettings = "View settings"
    static let manageSubscription = "Manage subscription"
    static let changeZip = "Change zip code"

    // After a purchase or a restore
    static let purchasePending = "Your purchase is waiting for approval."
    static let purchaseFailedNothingCharged = "The purchase didn't go through. Nothing was charged."
    static let purchaseFailed = "The purchase didn't go through. Try again in a moment."
    static let purchaseUnverified = "The App Store's answer couldn't be verified, so nothing was unlocked. If you were charged, tap Restore purchases."
    static let purchaseNotConfirmed = "Your purchase went through, but the App Store hasn't confirmed it yet. Tap Restore purchases in a moment."
    static let restoreFoundNothing = "No active subscription was found for this Apple Account."
    static let restoreFailed = "Your purchases couldn't be checked. Check your connection and try again."

    // The AI section, for a 2.99 subscriber (task 229)
    /// The user's approved line, with the AI product's own price.
    static func aiPlanLine(_ displayPrice: String) -> String {
        "AI search is part of the \(displayPrice) plan."
    }
    /// For when the AI product's price did not load, so no price is shown
    /// (the user's wording, 2026-11-30).
    static let aiPlanLineWithoutPrice = "AI search needs the plan with AI search."
    static let addAISearch = "Add AI search"

    // The zip code sheet
    static let zipTitle = "Zip code"

    // Settings
    static let settingsSection = "Subscription"
    /// Approved by the user as drafted (2026-11-27), so left as it is: the
    /// Lapsed line does not list the HUD colour, which the user unlocked
    /// the same day (task 220).
    static func readOnlyNote(_ state: SubscriptionState) -> String {
        switch state {
        case .lapsed:
            "Your subscription isn't active, so these settings are read-only. You can still change your zip code, remove calendars, sites and Google, and restore or manage your subscription."
        case .unknown:
            "We couldn't check your subscription, so these settings are read-only for now."
        case .free, .subscribed:
            "These settings need a subscription, so they are read-only."
        }
    }
}
