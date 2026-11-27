import StoreKit

/// Where the person stands with the monthly subscription
/// (`plans/2026-11-24-account-and-subscription.md`, "The three states", plus
/// Unknown for when StoreKit cannot say).
///
/// HARD RULE (`memory/decisions/2026-11-24-subscription-gate-and-ai-lapse-rule.md`):
/// no AI, nothing that costs money, unless the state is `subscribed`.
/// `unknown` counts as not subscribed. Ask `allowsPaidFeatures`, never
/// compare against the other cases. Since task 229 AI search also needs the
/// `ai` tier (`SubscriptionTier`): ask `AIRule.mayRun`, never this alone.
enum SubscriptionState: String, Sendable, CaseIterable {
    /// No subscription ever bought on this Apple account.
    case free
    /// An active subscription.
    case subscribed
    /// Had one; now expired, refunded, revoked, or a renewal failed (grace
    /// period and billing retry count as lapsed: the user, 2026-11-24).
    case lapsed
    /// StoreKit did not answer, answered with something this build does not
    /// know, or answered with data that did not verify.
    case unknown

    /// True only for `subscribed`. The one question every paid feature asks.
    var allowsPaidFeatures: Bool {
        self == .subscribed
    }
}

/// Which of the two products a subscriber has (task 229,
/// `plans/2026-11-27-two-tiers-and-own-ai-key.md`): `base` is Settings, own
/// sites, calendars and sync; `ai` adds AI search. Read from the verified
/// transaction's product ID; a product this build does not know has no tier.
enum SubscriptionTier: String, Sendable, CaseIterable {
    case base
    case ai

    /// The tier of one of our two products, nil for any other product ID.
    init?(productID: String) {
        switch productID {
        case SubscriptionRules.productID: self = .base
        case SubscriptionRules.aiProductID: self = .ai
        default: return nil
        }
    }

    /// The App Store product that gives this tier.
    var productID: String {
        switch self {
        case .base: SubscriptionRules.productID
        case .ai: SubscriptionRules.aiProductID
        }
    }
}

/// The state and tier together, as one judged read gives them: the five
/// ways the app can stand with the subscription. Subscribed always has a
/// tier; nothing else has one.
enum SubscriptionStanding: String, Sendable, CaseIterable {
    case free
    /// Subscribed to the 2.99 product: no AI search.
    case base
    /// Subscribed to the 5.99 product: AI search allowed.
    case ai
    case lapsed
    case unknown

    var state: SubscriptionState {
        switch self {
        case .free: .free
        case .base, .ai: .subscribed
        case .lapsed: .lapsed
        case .unknown: .unknown
        }
    }

    /// The tier, only while subscribed.
    var tier: SubscriptionTier? {
        switch self {
        case .base: .base
        case .ai: .ai
        case .free, .lapsed, .unknown: nil
        }
    }

    /// Subscribed with `tier`; without one, Subscribed cannot be told apart
    /// from a product this build does not know, so it is Unknown.
    init(state: SubscriptionState, tier: SubscriptionTier?) {
        switch state {
        case .free: self = .free
        case .lapsed: self = .lapsed
        case .unknown: self = .unknown
        case .subscribed:
            switch tier {
            case .base: self = .base
            case .ai: self = .ai
            case nil: self = .unknown
            }
        }
    }
}

/// The subscription state together with whether the person has signed in.
/// Signing in arrives in phase C; until then `isSignedIn` is always false.
/// It is a separate input so the account step adds to these rules rather
/// than rewriting them.
struct SubscriptionAccess: Equatable, Sendable {
    var state: SubscriptionState
    /// The subscriber's tier; nil whenever `state` is not `subscribed`.
    var tier: SubscriptionTier?
    var isSignedIn: Bool
    /// Subscribed entries disagreed on the tier, so the read was judged
    /// `base` (task 220, from task 229's review): the person may hold an
    /// active AI subscription, so nothing may be sold to them
    /// (`UpgradeModel.mayBuy`). Only ever true for `subscribed` on `base`.
    var tierInDoubt: Bool

    /// No default tier: every caller says which (task 229). A tier given
    /// with a state other than `subscribed` is dropped.
    init(state: SubscriptionState, tier: SubscriptionTier?, isSignedIn: Bool, tierInDoubt: Bool = false) {
        self.state = state
        self.tier = state == .subscribed ? tier : nil
        self.isSignedIn = isSignedIn
        self.tierInDoubt = tierInDoubt && state == .subscribed && tier == .base
    }

    init(standing: SubscriptionStanding, isSignedIn: Bool, tierInDoubt: Bool = false) {
        self.init(state: standing.state, tier: standing.tier, isSignedIn: isSignedIn, tierInDoubt: tierInDoubt)
    }

    /// True only for `subscribed` (either tier), whatever `isSignedIn`
    /// says. Settings and everything paid except AI search ask this; AI
    /// search asks `AIRule.mayRun`, which also needs the `ai` tier.
    var allowsPaidFeatures: Bool {
        state.allowsPaidFeatures
    }

    /// Paid, but has not finished Sign in with Apple ("account not
    /// finished" in the plan).
    var accountNotFinished: Bool {
        state == .subscribed && !isSignedIn
    }
}

/// One entry of StoreKit's subscription status for our group, reduced to
/// what the rules need.
struct RenewalFact: Equatable, Sendable {
    var renewalState: Product.SubscriptionInfo.RenewalState
    /// Both the transaction and the renewal info passed StoreKit's
    /// verification.
    var isVerified: Bool
    /// The verified transaction's expiry, nil when it has none or did not
    /// verify.
    var expirationDate: Date?
    /// The verified transaction's revocation (refund), nil when none.
    var revocationDate: Date?
    /// The verified transaction's product (the latest transaction for the
    /// group: after an upgrade, the product upgraded to), nil when it did
    /// not verify. Decides the tier.
    var productID: String?
}

/// What one read of StoreKit gave.
enum SubscriptionReading: Equatable, Sendable {
    /// The group's status list, as StoreKit gave it.
    case statuses([RenewalFact])
    /// StoreKit's status list was empty; `hasHistory` is whether any
    /// transaction for either product is on record (read only in this case).
    case noStatus(hasHistory: Bool)
    /// The product did not load or the status call threw.
    case failed
}

enum SubscriptionRules {
    /// The 2.99 product, no AI search (App Store Connect, set up by the
    /// user in phase D). Level 2 of the subscription group.
    static let productID = "technology.artisan.seasign.monthly"
    /// The 5.99 product with AI search (task 229), in the same subscription
    /// group at the higher level of service (level 1), so buying it while
    /// on the 2.99 product is an upgrade.
    static let aiProductID = "technology.artisan.seasign.ai.monthly"
    /// Both, in the order the popup offers them.
    static let productIDs = [productID, aiProductID]

    /// One renewal state as the app sees it (table in
    /// `memory/notes/2026-11-24-storekit-research.md`).
    /// `RenewalState` is a struct, so anything a later StoreKit adds lands
    /// in `default`: not subscribed.
    static func state(for renewalState: Product.SubscriptionInfo.RenewalState) -> SubscriptionState {
        switch renewalState {
        case .subscribed: .subscribed
        case .inGracePeriod, .inBillingRetryPeriod, .expired, .revoked: .lapsed
        default: .unknown
        }
    }

    /// One status entry at `now`. A `subscribed` renewal state is not taken
    /// on StoreKit's word alone: StoreKit went on answering "subscribed" in a
    /// running process after the subscription expired (task 215), so the
    /// verified transaction must also be unrevoked and unexpired.
    /// - unverified: `unknown`;
    /// - `subscribed` with a revocation date: `lapsed` (refunded or revoked);
    /// - `subscribed` with no expiry date: `unknown` (an auto-renewable
    ///   subscription always has one, so this cannot be checked);
    /// - `subscribed` with the expiry at or before `now`: `lapsed`;
    /// - `subscribed` otherwise: `subscribed`;
    /// - any other state: as `state(for:)`, whatever the dates say.
    /// A phone clock set back defeats the expiry check; phase B's server
    /// check is the answer to that.
    static func state(of fact: RenewalFact, now: Date) -> SubscriptionState {
        guard fact.isVerified else { return .unknown }
        let state = state(for: fact.renewalState)
        guard state == .subscribed else { return state }
        if fact.revocationDate != nil { return .lapsed }
        guard let expiry = fact.expirationDate else { return .unknown }
        return expiry > now ? .subscribed : .lapsed
    }

    /// The state from one read of StoreKit at `now` (`standing(from:now:)`
    /// without the tier).
    static func state(from reading: SubscriptionReading, now: Date) -> SubscriptionState {
        standing(from: reading, now: now).state
    }

    /// One entry's state and tier at `now`. A Subscribed entry takes its
    /// tier from its verified transaction's product ID; a product this build
    /// does not know is Unknown (fails closed for everything, AI included;
    /// task 229's choice: the brief only demanded no AI).
    static func standing(of fact: RenewalFact, now: Date) -> SubscriptionStanding {
        let state = state(of: fact, now: now)
        guard state == .subscribed else { return SubscriptionStanding(state: state, tier: nil) }
        return SubscriptionStanding(state: .subscribed, tier: fact.productID.flatMap(SubscriptionTier.init(productID:)))
    }

    /// The state and tier from one read of StoreKit at `now`. Fails closed:
    /// - a failed read is `unknown`;
    /// - no status and no history is `free`; no status but some history is
    ///   `unknown` (StoreKit's status call answers an empty list when it
    ///   errors, task 215's experiment, so empty alone is not proof of Free);
    /// - each entry is judged by `standing(of:now:)`;
    /// - any `unknown` entry makes it `unknown`;
    /// - entries that all agree on the state give that state;
    /// - `subscribed` beside `lapsed` is `unknown`. Family Sharing is off,
    ///   so StoreKit should give one entry for the group (a returning
    ///   subscriber is one entry, task 215's test; an upgrade is one entry,
    ///   task 229's experiment); two that disagree cannot be told apart on
    ///   the phone (a stale "subscribed" beside a fresh "revoked" looks just
    ///   like this), so nothing paid is allowed;
    /// - subscribed entries that disagree on the tier are `base`: never AI
    ///   on a doubt.
    static func standing(from reading: SubscriptionReading, now: Date) -> SubscriptionStanding {
        switch reading {
        case .failed:
            return .unknown
        case .noStatus(let hasHistory):
            return hasHistory ? .unknown : .free
        case .statuses(let facts):
            let standings = Set(facts.map { standing(of: $0, now: now) })
            let states = Set(standings.map(\.state))
            guard states.count == 1, let only = states.first else { return .unknown }
            guard only == .subscribed else { return SubscriptionStanding(state: only, tier: nil) }
            return standings == [.ai] ? .ai : .base
        }
    }

    /// Whether `reading` is Subscribed with entries that disagree on the
    /// tier (judged `base` by `standing(from:now:)`; task 220). Then the
    /// person may already hold the AI product: nothing is sold.
    static func tiersDisagree(in reading: SubscriptionReading, now: Date) -> Bool {
        guard case .statuses(let facts) = reading else { return false }
        return Set(facts.map { standing(of: $0, now: now) }) == [.base, .ai]
    }

    #if DEBUG
    /// The standing a DEBUG launch argument names (`-debugSubscription
    /// base`), or nil. `subscribed`, the name before task 229, is `ai`, so
    /// older launch commands keep the gate as it was; it reaches only the
    /// gate and the frozen `-debugAI` sample, never AI search.
    static func debugNamed(_ name: String?) -> SubscriptionStanding? {
        if name == "subscribed" { return .ai }
        return name.flatMap(SubscriptionStanding.init(rawValue:))
    }

    /// The gate's DEBUG standing at launch (task 220): the one named by
    /// `-debugSubscription` (or the persistent Debug chips, same key);
    /// `live` names none, the real state; with no name, `ai` when a launch
    /// flag that shows sample content in Settings is on
    /// (`showsSettingsSample`: `-debugAI`, `-debugOpenSettings`,
    /// `-debugEvents`, `-debugSeedLink`, `-debugFeed`, `-debugGoogle`,
    /// `-debugGoogleReadOnly`), so a tap on settings shows the sample
    /// instead of the upgrade popup; nil otherwise. It sets the gate only,
    /// never AI search on the user's store (`SeasignApp.subscriptionWiring`).
    static func debugGateStanding(named name: String?, showsSettingsSample: Bool) -> SubscriptionStanding? {
        if name == "live" { return nil }
        return debugNamed(name) ?? (showsSettingsSample ? .ai : nil)
    }
    #endif
}
