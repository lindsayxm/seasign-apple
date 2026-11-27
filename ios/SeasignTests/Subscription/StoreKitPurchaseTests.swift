import Foundation
import StoreKit
import StoreKitTest
import Testing

@testable import Seasign

/// UPGRADE NOW and RESTORE PURCHASES (task 217) against Xcode's local
/// StoreKit test environment, through the live `StoreKitStorefront` and the
/// real `SubscriptionModel` over `StoreKitSubscriptionStore`. An extension
/// of `StoreKitSubscriptionTests`, so it shares that suite's one-at-a-time
/// run and its clean start and end: there is one test environment per
/// simulator. The app's purchase goes through SwiftUI's `PurchaseAction`;
/// here it is `Product.purchase(options:)`, the same call underneath with no
/// scene, given the storefront's options (the purchase token) unchanged.
extension StoreKitSubscriptionTests {
    private static let buy: PurchasePerformer = { product, options in try await product.purchase(options: options) }

    /// A performer that keeps the options each purchase was given.
    @MainActor
    private final class OptionsLog {
        var all: [Set<Product.PurchaseOption>] = []
        var performer: PurchasePerformer {
            { [self] product, options in
                all.append(options)
                return try await product.purchase(options: options)
            }
        }
    }

    /// The transactions the storefront finished, through its seam, each
    /// then finished for real (task 220: seen on every runtime, where
    /// `Transaction.unfinished` is reliable only from iOS 26).
    @MainActor
    private final class FinishLog {
        var ids: [UInt64] = []
        var finish: @MainActor (Transaction) async -> Void {
            { [self] transaction in
                ids.append(transaction.id)
                await transaction.finish()
            }
        }
    }

    private func storeKitGate(finishing log: FinishLog? = nil) -> UpgradeModel {
        UpgradeModel(
            subscription: SubscriptionModel(store: StoreKitSubscriptionStore()),
            storefront: log.map { StoreKitStorefront(finish: $0.finish) } ?? StoreKitStorefront(),
            // StoreKit can take a moment to report a purchase (iOS 18.3).
            confirmReads: 20,
            confirmDelay: .milliseconds(250)
        )
    }

    /// Any transaction for the product on record.
    private static func hasTransaction() async -> Bool {
        for await result in Transaction.all {
            if (try? result.payloadValue)?.productID == productID { return true }
        }
        return false
    }

    @Test func storeKitPurchaseUnlocksSettingsAndFinishesTheTransaction() async throws {
        try await withSession { _, _ in
            let log = FinishLog()
            let gate = storeKitGate(finishing: log)
            await gate.opened()
            #expect(gate.state == .free)
            #expect(gate.offer == .available(StoreOffers(base: StoreOffer(displayPrice: "$2.99"), ai: StoreOffer(displayPrice: "$5.99"))))
            #expect(gate.content.buttons.prefix(2) == [.subscribe(price: "$2.99"), .subscribeWithAI(price: "$5.99")])

            await gate.upgrade(to: .base, Self.buy)
            #expect(gate.decision == .settings)
            #expect(gate.standing == .base)
            #expect(gate.note == nil)
            // On every runtime: the purchase code finished this purchase.
            let latest = try #require(await Transaction.latest(for: Self.productID)).payloadValue
            #expect(log.ids == [latest.id])
            if Self.unfinishedIsReliable {
                // Finished by the purchase code itself, not by a listener
                // (none runs here). Matched on this purchase's ID and date:
                // a time window also caught an earlier test's transaction.
                // StoreKit's unfinished list can lag the finish a moment
                // (failed once on iOS 27.2 in task 220's runs; the finish
                // itself had been called, `log.ids`), so this waits.
                let bought = try #require(await Transaction.latest(for: Self.productID)).payloadValue
                #expect(await pollUntil { await Self.isUnfinished(bought) == false })
            }
        }
    }

    /// A thrown cancel changes nothing and says nothing.
    @Test func storeKitPurchaseCancelledChangesNothing() async throws {
        try await withSession { session, _ in
            let gate = storeKitGate()
            await gate.opened()
            try await session.setSimulatedError(.generic(.userCancelled), forAPI: .purchase)
            await gate.upgrade(to: .base, Self.buy)
            #expect(gate.note == nil)
            #expect(gate.decision == .popup(.free))
            #expect(!(await Self.hasTransaction()))
        }
    }

    @Test func storeKitPurchaseAskToBuyIsPending() async throws {
        try await withSession { session, _ in
            session.askToBuyEnabled = true
            let gate = storeKitGate()
            await gate.opened()
            await gate.upgrade(to: .base, Self.buy)
            #expect(gate.note == .purchasePending)
            #expect(gate.decision == .popup(.free))
        }
    }

    /// A purchase error stops it before anything is bought: no transaction,
    /// and the popup may say nothing was charged.
    @Test func storeKitPurchaseNotAllowedChargesNothing() async throws {
        try await withSession { session, _ in
            let gate = storeKitGate()
            await gate.opened()
            try await session.setSimulatedError(.purchase(.purchaseNotAllowed), forAPI: .purchase)
            await gate.upgrade(to: .base, Self.buy)
            #expect(gate.note == .purchaseFailed(nothingCharged: true))
            #expect(gate.decision == .popup(.free))
            #expect(!(await Self.hasTransaction()))
        }
    }

    /// A network failure is worded without the claim.
    @Test func storeKitPurchaseNetworkFailureIsNeutral() async throws {
        try await withSession { session, _ in
            let gate = storeKitGate()
            await gate.opened()
            try await session.setSimulatedError(.generic(.networkError(URLError(.notConnectedToInternet))), forAPI: .purchase)
            await gate.upgrade(to: .base, Self.buy)
            #expect(gate.note == .purchaseFailed(nothingCharged: false))
            #expect(gate.decision == .popup(.free))
        }
    }

    /// A transaction that does not verify unlocks nothing and is not
    /// finished. StoreKit's unfinished list cannot show that here (with a
    /// simulated verification error the transaction stayed in
    /// `Transaction.unfinished` even when the code was changed to finish it,
    /// task 217 rework, iOS 27.2); the storefront's finish seam can (task
    /// 220): it is never called.
    @Test func storeKitPurchaseUnverifiedUnlocksNothing() async throws {
        try await withSession { session, _ in
            let log = FinishLog()
            let gate = storeKitGate(finishing: log)
            await gate.opened()
            try await session.setSimulatedError(.verification(.invalidSignature), forAPI: .verification)
            await gate.upgrade(to: .base, Self.buy)
            #expect(gate.note == .purchaseUnverified)
            #expect(gate.decision != .settings)
            #expect(log.ids.isEmpty)
        }
    }

    /// Restore: a subscription bought elsewhere (the session's purchase, as
    /// on another device) is found and opens Settings.
    @Test(.timeLimit(.minutes(1)))
    func storeKitRestoreFindsASubscription() async throws {
        try await withSession { session, _ in
            let gate = storeKitGate()
            await gate.opened()
            #expect(gate.state == .free)
            let transaction = try await session.buyProduct(identifier: Self.productID)
            await transaction.finish()
            await gate.restore()
            #expect(gate.decision == .settings)
            #expect(gate.note == nil)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func storeKitRestoreWithNothingSaysSo() async throws {
        try await withSession { _, _ in
            let gate = storeKitGate()
            await gate.opened()
            await gate.restore()
            #expect(gate.note == .restoreFoundNothing)
            #expect(gate.decision == .popup(.free))
        }
    }

    /// A cancelled App Store sign-in (or any sync error) says it could not
    /// be checked, not that there is nothing.
    @Test func storeKitRestoreCancelledCouldNotCheck() async throws {
        try await withSession { session, _ in
            let gate = storeKitGate()
            await gate.opened()
            try await session.setSimulatedError(.generic(.userCancelled), forAPI: .appStoreSync)
            await gate.restore()
            #expect(gate.note == .restoreFailed)
        }
    }

    // MARK: Two tiers and the purchase token (task 229)

    /// WITH AI SEARCH from Free buys the AI product through the app's own
    /// path: the gate reads the AI tier back, and AI search's rule says yes.
    @Test func storeKitPurchaseOfTheAITier() async throws {
        try await withSession { _, _ in
            let gate = storeKitGate()
            await gate.opened()
            await gate.upgrade(to: .ai, Self.buy)
            #expect(gate.standing == .ai)
            #expect(gate.note == nil)
            #expect(AIRule.mayRun(gate.subscription.access))
        }
    }

    /// ADD AI SEARCH on the 2.99 tier is an upgrade, through the gate: the
    /// AI tier is read back at once.
    @Test func storeKitUpgradeFromBaseToAI() async throws {
        try await withSession { _, _ in
            let gate = storeKitGate()
            await gate.opened()
            await gate.upgrade(to: .base, Self.buy)
            #expect(gate.standing == .base)
            #expect(!AIRule.mayRun(gate.subscription.access))
            #expect(gate.aiPlanUpsell?.line == "AI search is part of the $5.99 plan.")
            await gate.upgrade(to: .ai, Self.buy)
            #expect(gate.standing == .ai)
            #expect(gate.note == nil)
            #expect(AIRule.mayRun(gate.subscription.access))
            #expect(gate.aiPlanUpsell == nil)
        }
    }

    /// Every purchase through the gate carries a new random purchase token,
    /// and the token and the transaction's IDs are read back from the
    /// current verified transaction (for the later link call). The upgrade
    /// gets a token of its own, and the read-back follows the AI transaction.
    @Test func everyPurchaseCarriesATokenThatIsReadBack() async throws {
        try await withSession { _, _ in
            #expect(await StoreKitStorefront.currentPurchaseLink() == nil)
            let log = OptionsLog()
            let gate = storeKitGate()
            await gate.opened()

            await gate.upgrade(to: .base, log.performer)
            #expect(gate.standing == .base)
            let first = try #require(await StoreKitStorefront.currentPurchaseLink())
            let firstToken = try #require(first.appAccountToken)
            #expect(first.productID == Self.productID)
            #expect(log.all == [[.appAccountToken(firstToken)]])
            let bought = try #require(await Transaction.latest(for: Self.productID)).payloadValue
            #expect(first.transactionID == bought.id)
            #expect(first.originalTransactionID == bought.originalID)

            await gate.upgrade(to: .ai, log.performer)
            #expect(gate.standing == .ai)
            let second = try #require(await StoreKitStorefront.currentPurchaseLink())
            let secondToken = try #require(second.appAccountToken)
            #expect(second.productID == Self.aiProductID)
            #expect(secondToken != firstToken)
            #expect(log.all.count == 2)
            #expect(log.all.last == [.appAccountToken(secondToken)])
            #expect(second.originalTransactionID == first.originalTransactionID)
            #expect(second.transactionID != first.transactionID)
        }
    }

    /// An expired subscription has no current transaction to link, even
    /// if StoreKit still lists it (task 220, from task 229's review): a
    /// purchase dated 40 days ago and not renewed gives none; an active
    /// one gives none once the time passed is after its expiry, which is
    /// the function's own check, whatever StoreKit lists.
    @Test func anExpiredPurchaseHasNoLink() async throws {
        try await withSession { session, _ in
            let old = try await session.buyProduct(
                identifier: Self.aiProductID,
                options: [.purchaseDate(Date().addingTimeInterval(-40 * 86_400), renewalBehavior: .cancelImmediately)]
            )
            await old.finish()
            #expect(try #require(old.expirationDate) < Date())
            #expect(await StoreKitStorefront.currentPurchaseLink() == nil)

            let current = try await session.buyProduct(identifier: Self.aiProductID)
            await current.finish()
            let expiry = try #require(current.expirationDate)
            #expect(await pollUntil { await StoreKitStorefront.currentPurchaseLink()?.transactionID == current.id })
            #expect(await StoreKitStorefront.currentPurchaseLink(now: expiry.addingTimeInterval(-1))?.transactionID == current.id)
            #expect(await StoreKitStorefront.currentPurchaseLink(now: expiry) == nil)
            #expect(await StoreKitStorefront.currentPurchaseLink(now: expiry.addingTimeInterval(1)) == nil)
        }
    }

    /// A refunded subscription has no current transaction to link.
    @Test func aRefundedPurchaseHasNoLink() async throws {
        try await withSession { session, store in
            let gate = storeKitGate()
            await gate.opened()
            await gate.upgrade(to: .ai, Self.buy)
            let link = try #require(await StoreKitStorefront.currentPurchaseLink())
            try session.refundTransaction(identifier: UInt(link.transactionID))
            #expect(await pollUntil { await StoreKitStorefront.currentPurchaseLink() == nil })
            _ = store
        }
    }
}
