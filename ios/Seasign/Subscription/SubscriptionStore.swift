import StoreKit

/// Where `SubscriptionModel` reads the subscription from: StoreKit in the
/// app, a fixed answer in tests and with `-debugSubscription`.
protocol SubscriptionStore: Sendable {
    /// One read of the subscription.
    func read() async -> SubscriptionReading
    /// Yields whenever the subscription may have changed. Runs until the
    /// stream's consumer stops.
    func changes() -> AsyncStream<Void>
}

/// The live store: StoreKit 2. Both products are in one subscription
/// group, so either one's `subscription.status` is the group's status; the
/// base product's is asked first.
struct StoreKitSubscriptionStore: SubscriptionStore {
    var productIDs = SubscriptionRules.productIDs
    /// Finishes a verified transaction from `Transaction.updates`:
    /// `Transaction.finish()`. A seam so tests on every runtime can see the
    /// listener finish it (StoreKit's unfinished list is not reliable on
    /// every runtime; the storefront has the same seam, task 220).
    var finish: @Sendable (Transaction) async -> Void = { await $0.finish() }

    func read() async -> SubscriptionReading {
        do {
            let products = try await Product.products(for: productIDs)
            let subscription = productIDs.lazy.compactMap { id in products.first { $0.id == id }?.subscription }.first
            guard let subscription else { return .failed }
            let statuses = try await subscription.status
            // `Transaction.all` is read only when there is no status, to tell
            // Free from a status call that answered empty.
            guard !statuses.isEmpty else { return .noStatus(hasHistory: await hasHistory()) }
            return .statuses(statuses.map(Self.fact))
        } catch {
            return .failed
        }
    }

    /// Transaction updates (purchases, renewals, refunds, and unfinished
    /// transactions once at launch) and subscription status updates.
    /// Verified transactions are finished here, as Apple asks once the
    /// purchase is delivered. Neither stream fired when Xcode's test
    /// environment expired a subscription (task 215); whether a real expiry
    /// reaches a running app is not verified.
    func changes() -> AsyncStream<Void> {
        AsyncStream { [finish] continuation in
            let transactions = Task.detached {
                for await result in Transaction.updates {
                    if case .verified(let transaction) = result {
                        await finish(transaction)
                    }
                    continuation.yield()
                }
            }
            let statuses = Task.detached {
                for await _ in Product.SubscriptionInfo.Status.updates {
                    continuation.yield()
                }
            }
            continuation.onTermination = { _ in
                transactions.cancel()
                statuses.cancel()
            }
        }
    }

    /// Any transaction for either product, verified or not, current or not.
    private func hasHistory() async -> Bool {
        for await result in Transaction.all {
            let transaction = switch result {
            case .verified(let transaction), .unverified(let transaction, _): transaction
            }
            if productIDs.contains(transaction.productID) { return true }
        }
        return false
    }

    /// One status entry. The dates and the product come from the
    /// transaction only when it verified; an unverified entry never counts
    /// as subscribed anyway. The status's transaction is the latest for the
    /// group, so after an upgrade it is the product upgraded to (task 229).
    private static func fact(_ status: Product.SubscriptionInfo.Status) -> RenewalFact {
        let transaction: Transaction? = if case .verified(let transaction) = status.transaction { transaction } else { nil }
        return RenewalFact(
            renewalState: status.state,
            isVerified: transaction != nil && isVerified(status.renewalInfo),
            expirationDate: transaction?.expirationDate,
            revocationDate: transaction?.revocationDate,
            productID: transaction?.productID
        )
    }

    private static func isVerified<T>(_ result: VerificationResult<T>) -> Bool {
        if case .verified = result { return true }
        return false
    }
}

#if DEBUG
/// A store that always gives the same reading: tests, and the DEBUG
/// `-debugSubscription` argument. Its `changes()` yields `pokes` and ends.
struct FixedSubscriptionStore: SubscriptionStore {
    var reading: SubscriptionReading
    var pokes = 0

    init(reading: SubscriptionReading, pokes: Int = 0) {
        self.reading = reading
        self.pokes = pokes
    }

    /// A store whose reading gives `standing`.
    init(standing: SubscriptionStanding) {
        self.init(reading: Self.reading(for: standing))
    }

    func read() async -> SubscriptionReading {
        reading
    }

    func changes() -> AsyncStream<Void> {
        AsyncStream { continuation in
            for _ in 0..<pokes { continuation.yield() }
            continuation.finish()
        }
    }

    /// A reading the rules turn into `standing`. Subscribed has no default
    /// tier: the caller says `base` or `ai`.
    static func reading(for standing: SubscriptionStanding) -> SubscriptionReading {
        switch standing {
        case .free: .noStatus(hasHistory: false)
        // Far from any clock a test or a screenshot uses.
        case .base: subscribed(productID: SubscriptionTier.base.productID)
        case .ai: subscribed(productID: SubscriptionTier.ai.productID)
        case .lapsed: .statuses([RenewalFact(renewalState: .expired, isVerified: true, expirationDate: .distantPast, productID: SubscriptionTier.ai.productID)])
        case .unknown: .failed
        }
    }

    /// An active, verified entry for `productID` (any string: tests use a
    /// product this build does not know).
    static func subscribed(productID: String) -> SubscriptionReading {
        .statuses([RenewalFact(renewalState: .subscribed, isVerified: true, expirationDate: .distantFuture, productID: productID)])
    }
}
#endif
