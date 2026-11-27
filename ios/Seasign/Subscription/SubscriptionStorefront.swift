import StoreKit

/// How a purchase ended, as the popup needs it.
enum PurchaseOutcome: Equatable, Sendable {
    /// A verified transaction, finished.
    case purchased
    /// The person cancelled: nothing changes, nothing is said.
    case cancelled
    /// Waiting for approval (Ask to Buy); it arrives on `Transaction.updates`.
    case pending
    /// StoreKit returned a transaction that did not verify: nothing is
    /// unlocked and it is not finished.
    case unverified
    /// It did not go through. `nothingCharged` only where that is certain:
    /// a `Product.PurchaseError` is raised before any purchase is made.
    case failed(nothingCharged: Bool)
}

/// How Restore Purchases ended.
enum RestoreOutcome: Equatable, Sendable {
    /// `AppStore.sync()` finished; read the subscription again to see what it found.
    case synced
    /// It threw: a network problem, or the App Store sign-in was cancelled.
    case failed
}

/// Starts the App Store's purchase for a product with the given options. In
/// the app this is SwiftUI's `PurchaseAction` (Apple's choice for SwiftUI
/// apps, which puts the confirmation in the right scene); in tests
/// `Product.purchase(options:)`. The storefront always passes the options
/// (the purchase token among them); a performer must hand them on.
typealias PurchasePerformer = @MainActor (Product, Set<Product.PurchaseOption>) async throws -> Product.PurchaseResult

/// What the server's link call (phase C) needs from this phone's purchase:
/// the current verified transaction's IDs and its purchase token. The token
/// is a secret that ties the purchase to an account; it is never logged,
/// stored by the app or shown.
struct PurchaseLink: Equatable, Sendable {
    var transactionID: UInt64
    var originalTransactionID: UInt64
    var productID: String
    /// The `appAccountToken` the purchase was made with; nil for a purchase
    /// made without one (outside the app), which the server refuses.
    var appAccountToken: UUID?
}

/// Where the popup gets the products and makes the purchase and restore.
@MainActor
protocol SubscriptionStorefront: AnyObject {
    /// Both products' offers; either is nil when it cannot be loaded.
    func loadOffers() async -> StoreOffers
    /// Runs the purchase of `tier`'s product and handles its result itself:
    /// verifies it and finishes a verified transaction (a purchase made on
    /// this phone comes back only in the result, not on
    /// `Transaction.updates`). Every purchase carries a new random purchase
    /// token (`Product.PurchaseOption.appAccountToken`). Buying `ai` while on
    /// `base` is an upgrade: both are in one group, `ai` at the higher level.
    func purchase(_ tier: SubscriptionTier, _ perform: PurchasePerformer) async -> PurchaseOutcome
    /// `AppStore.sync()`. Only ever on the person's tap: it can show an App
    /// Store sign-in.
    func restore() async -> RestoreOutcome
}

/// The live storefront: StoreKit 2.
@MainActor
final class StoreKitStorefront: SubscriptionStorefront {
    private var products: [SubscriptionTier: Product] = [:]
    private let sync: @MainActor () async throws -> Void
    /// Makes each purchase's token: a new random UUID every time.
    private let makeToken: @MainActor () -> UUID
    /// Finishes a verified transaction: `Transaction.finish()`. A seam so
    /// tests on every runtime can see the purchase code finish it (task
    /// 220: StoreKit's unfinished list is not reliable before iOS 26).
    private let finish: @MainActor (Transaction) async -> Void

    init(
        sync: @escaping @MainActor () async throws -> Void = { try await AppStore.sync() },
        makeToken: @escaping @MainActor () -> UUID = { UUID() },
        finish: @escaping @MainActor (Transaction) async -> Void = { await $0.finish() }
    ) {
        self.sync = sync
        self.makeToken = makeToken
        self.finish = finish
    }

    func loadOffers() async -> StoreOffers {
        do {
            let loaded = try await Product.products(for: SubscriptionRules.productIDs)
            products = [:]
            for tier in SubscriptionTier.allCases {
                products[tier] = loaded.first { $0.id == tier.productID }
            }
        } catch {
            products = [:]
        }
        return StoreOffers(
            base: products[.base].map { StoreOffer(displayPrice: $0.displayPrice) },
            ai: products[.ai].map { StoreOffer(displayPrice: $0.displayPrice) }
        )
    }

    func purchase(_ tier: SubscriptionTier, _ perform: PurchasePerformer) async -> PurchaseOutcome {
        if products[tier] == nil { _ = await loadOffers() }
        // Never asked of the App Store, so nothing can have been charged.
        guard let product = products[tier] else { return .failed(nothingCharged: true) }
        // A new token for every purchase, upgrades included (task 229); the
        // server links a purchase only with the token in Apple's answer.
        let options: Set<Product.PurchaseOption> = [.appAccountToken(makeToken())]
        do {
            return await Self.outcome(of: try await perform(product, options), finish: finish)
        } catch {
            return Self.outcome(of: error)
        }
    }

    func restore() async -> RestoreOutcome {
        do {
            try await sync()
            return .synced
        } catch {
            return .failed
        }
    }

    /// The current verified transaction of either product, for the link
    /// call: from `Transaction.currentEntitlements` (active subscriptions
    /// only; an upgraded, refunded or revoked transaction is not there), the
    /// AI product first. Nil when there is none. Unverified transactions are
    /// never used, nor one whose expiry is not later than `now` or that has
    /// none (task 220, from task 229's review: StoreKit can go on listing an
    /// expired subscription in a running process, task 215).
    static func currentPurchaseLink(now: Date = Date()) async -> PurchaseLink? {
        var found: [SubscriptionTier: Transaction] = [:]
        for await result in Transaction.currentEntitlements {
            guard case .verified(let transaction) = result,
                  let tier = SubscriptionTier(productID: transaction.productID),
                  !transaction.isUpgraded,
                  transaction.revocationDate == nil,
                  let expiry = transaction.expirationDate, expiry > now
            else { continue }
            found[tier] = transaction
        }
        guard let transaction = found[.ai] ?? found[.base] else { return nil }
        return PurchaseLink(
            transactionID: transaction.id,
            originalTransactionID: transaction.originalID,
            productID: transaction.productID,
            appAccountToken: transaction.appAccountToken
        )
    }

    /// Verifies the result and finishes a verified transaction. An
    /// unverified one is neither trusted nor finished.
    static func outcome(
        of result: Product.PurchaseResult,
        finish: @MainActor (Transaction) async -> Void = { await $0.finish() }
    ) async -> PurchaseOutcome {
        switch result {
        case .success(.verified(let transaction)):
            await finish(transaction)
            return .purchased
        case .success(.unverified):
            return .unverified
        case .pending:
            return .pending
        case .userCancelled:
            return .cancelled
        @unknown default:
            return .failed(nothingCharged: false)
        }
    }

    /// A thrown cancel is a cancel; a `Product.PurchaseError` (product
    /// unavailable, purchases not allowed, and the like) stops the purchase
    /// before it is made; anything else (network, system) is not certain.
    static func outcome(of error: any Error) -> PurchaseOutcome {
        if let error = error as? StoreKitError, case .userCancelled = error { return .cancelled }
        if error is Product.PurchaseError { return .failed(nothingCharged: true) }
        return .failed(nothingCharged: false)
    }
}

#if DEBUG
/// DEBUG: the storefront behind a debug subscription state. It never calls
/// StoreKit: the offers are sample prices (or none, with
/// `-debugProductUnavailable YES`), a purchase succeeds at once and Restore
/// finds whatever the debug state says.
@MainActor
final class DebugStorefront: SubscriptionStorefront {
    var offerAvailable: Bool
    /// What the next purchase answers (tests and screenshots).
    var purchaseOutcome: PurchaseOutcome = .purchased
    private(set) var purchases = 0
    /// The tier of each purchase asked for, in order (tests).
    private(set) var purchasedTiers: [SubscriptionTier] = []
    private(set) var restores = 0

    /// The sample offers' prices, for screenshots only.
    static let samplePrice = "$2.99"
    static let sampleAIPrice = "$5.99"

    init(offerAvailable: Bool = true) {
        self.offerAvailable = offerAvailable
    }

    func loadOffers() async -> StoreOffers {
        guard offerAvailable else { return StoreOffers(base: nil, ai: nil) }
        return StoreOffers(base: StoreOffer(displayPrice: Self.samplePrice), ai: StoreOffer(displayPrice: Self.sampleAIPrice))
    }

    func purchase(_ tier: SubscriptionTier, _ perform: PurchasePerformer) async -> PurchaseOutcome {
        purchases += 1
        purchasedTiers.append(tier)
        return purchaseOutcome
    }

    func restore() async -> RestoreOutcome {
        restores += 1
        return .synced
    }
}
#endif
