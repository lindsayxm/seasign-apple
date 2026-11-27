import Foundation
import StoreKit
import StoreKitTest
import Testing

@testable import Seasign

private final class TestBundleMarker {}

/// The live store against Xcode's local StoreKit test environment
/// (`Seasign.storekit`, in the test bundle only). There is one test
/// environment per simulator, so these run one at a time, and each clears
/// its transactions when it ends: a later `simctl launch` of the app on the
/// same simulator sees whatever is left (task 215, experiment 2).
@Suite(.serialized) @MainActor struct StoreKitSubscriptionTests {
    /// The 2.99 product (`base`).
    static let productID = SubscriptionRules.productID
    /// The 5.99 product (`ai`), task 229.
    static let aiProductID = SubscriptionRules.aiProductID

    func withSession(_ body: (SKTestSession, StoreKitSubscriptionStore) async throws -> Void) async throws {
        // `Bundle.main` is the host app; the file is in the test bundle.
        let url = try #require(Bundle(for: TestBundleMarker.self).url(forResource: "Seasign", withExtension: "storekit"))
        let session = try SKTestSession(contentsOf: url)
        // The environment outlives a run, so nothing is left over from one.
        await Self.reset(session)
        session.disableDialogs = true
        do {
            try await body(session, StoreKitSubscriptionStore())
        } catch {
            await Self.reset(session)
            throw error
        }
        await Self.reset(session)
    }

    /// No simulated errors, no transactions, default settings.
    static func reset(_ session: SKTestSession) async {
        try? await session.setSimulatedError(nil, forAPI: .loadProducts)
        try? await session.setSimulatedError(nil, forAPI: .subscriptionStatus)
        // Task 217's purchase and restore tests.
        try? await session.setSimulatedError(nil, forAPI: .purchase)
        try? await session.setSimulatedError(nil, forAPI: .verification)
        try? await session.setSimulatedError(nil, forAPI: .appStoreSync)
        session.askToBuyEnabled = false
        session.clearTransactions()
        session.resetToDefaultState()
    }

    private func state(_ store: StoreKitSubscriptionStore) async -> SubscriptionState {
        SubscriptionRules.state(from: await store.read(), now: Date())
    }

    private func standing(_ store: StoreKitSubscriptionStore) async -> SubscriptionStanding {
        SubscriptionRules.standing(from: await store.read(), now: Date())
    }

    /// StoreKit takes a moment to report a change (on iOS 18 the status
    /// straight after a purchase is still empty), so each check waits.
    private func becomes(_ expected: SubscriptionState, _ store: StoreKitSubscriptionStore) async -> Bool {
        await pollUntil { await state(store) == expected }
    }

    private func becomesStanding(_ expected: SubscriptionStanding, _ store: StoreKitSubscriptionStore) async -> Bool {
        await pollUntil { await standing(store) == expected }
    }

    /// Two monthly products in one group (task 229): 2.99 at level 2 and
    /// 5.99 at level 1, the higher level of service, so 2.99 to 5.99 is an
    /// upgrade.
    @Test func theTestFileHasBothProductsInOneGroup() async throws {
        try await withSession { _, _ in
            let products = try await Product.products(for: SubscriptionRules.productIDs)
            #expect(products.count == 2)
            let base = try #require(products.first { $0.id == Self.productID })
            let ai = try #require(products.first { $0.id == Self.aiProductID })
            #expect(base.price == Decimal(string: "2.99"))
            #expect(ai.price == Decimal(string: "5.99"))
            for product in [base, ai] {
                #expect(product.type == .autoRenewable)
                #expect(product.subscription?.subscriptionPeriod.unit == .month)
                #expect(product.subscription?.subscriptionPeriod.value == 1)
                #expect(product.subscription?.introductoryOffer == nil)
            }
            #expect(base.subscription?.subscriptionGroupID == ai.subscription?.subscriptionGroupID)
            #expect(ai.subscription?.groupLevel == 1)
            #expect(base.subscription?.groupLevel == 2)
        }
    }

    @Test func buyingTheBaseProductGivesTheBaseTier() async throws {
        try await withSession { session, store in
            let transaction = try await session.buyProduct(identifier: Self.productID)
            await transaction.finish()
            #expect(await becomesStanding(.base, store))
        }
    }

    @Test func buyingTheAIProductGivesTheAITier() async throws {
        try await withSession { session, store in
            let transaction = try await session.buyProduct(identifier: Self.aiProductID)
            await transaction.finish()
            #expect(await becomesStanding(.ai, store))
        }
    }

    /// 2.99 then 5.99: the upgrade takes effect at once, one status entry
    /// whose transaction is the AI product, the same original transaction,
    /// and the 2.99 transaction marked upgraded (task 229's experiment).
    @Test func upgradingFromBaseToAIGivesTheAITier() async throws {
        try await withSession { session, store in
            let base = try await session.buyProduct(identifier: Self.productID)
            await base.finish()
            #expect(await becomesStanding(.base, store))
            let ai = try await session.buyProduct(identifier: Self.aiProductID)
            await ai.finish()
            #expect(await becomesStanding(.ai, store))
            guard case .statuses(let facts) = await store.read() else {
                Issue.record("no status list")
                return
            }
            #expect(facts.count == 1)
            #expect(facts.first?.productID == Self.aiProductID)
            #expect(ai.originalID == base.originalID)
            // On iOS 18.3 the 2.99 transaction is marked upgraded a moment
            // after the AI one is reported (failed once without the wait,
            // task 220).
            #expect(await pollUntil {
                (try? await Transaction.latest(for: Self.productID)?.payloadValue)?.isUpgraded == true
            })
        }
    }

    /// Each tier lapses the same way: a purchase dated 40 days ago and not
    /// renewed is Lapsed with no tier, so AI search is off.
    @Test(arguments: [SubscriptionRules.productID, SubscriptionRules.aiProductID])
    func eachTierLapses(_ productID: String) async throws {
        try await withSession { session, store in
            let transaction = try await session.buyProduct(
                identifier: productID,
                options: [.purchaseDate(Date().addingTimeInterval(-40 * 86_400), renewalBehavior: .cancelImmediately)]
            )
            await transaction.finish()
            #expect(await becomesStanding(.lapsed, store))
            let model = SubscriptionModel(store: store)
            await model.refresh()
            #expect(model.tier == nil)
            #expect(!AIRule.mayRun(model.access))
        }
    }

    /// A refund of either tier is Lapsed; for the AI tier that ends AI search.
    @Test(arguments: [SubscriptionRules.productID, SubscriptionRules.aiProductID])
    func eachTierIsLapsedByARefund(_ productID: String) async throws {
        try await withSession { session, store in
            let transaction = try await session.buyProduct(identifier: productID)
            await transaction.finish()
            #expect(await becomes(.subscribed, store))
            try session.refundTransaction(identifier: UInt(transaction.id))
            #expect(await becomesStanding(.lapsed, store))
            let model = SubscriptionModel(store: store)
            await model.refresh()
            #expect(!AIRule.mayRun(model.access))
        }
    }

    /// A refund of the upgrade (the AI transaction) is Lapsed, not a step
    /// back to the 2.99 tier with AI left on.
    @Test func refundingTheUpgradeEndsAI() async throws {
        try await withSession { session, store in
            let base = try await session.buyProduct(identifier: Self.productID)
            await base.finish()
            #expect(await becomesStanding(.base, store))
            let ai = try await session.buyProduct(identifier: Self.aiProductID)
            await ai.finish()
            #expect(await becomesStanding(.ai, store))
            try session.refundTransaction(identifier: UInt(ai.id))
            // Lapsed, not a step back to the 2.99 tier (task 229 review).
            #expect(await becomesStanding(.lapsed, store))
            let model = SubscriptionModel(store: store)
            await model.refresh()
            #expect(model.standing == .lapsed)
            #expect(!AIRule.mayRun(model.access))
        }
    }

    @Test func aFreshSessionIsFree() async throws {
        try await withSession { _, store in
            #expect(await state(store) == .free)
        }
    }

    @Test func buyingGivesSubscribed() async throws {
        try await withSession { session, store in
            let transaction = try await session.buyProduct(identifier: Self.productID)
            await transaction.finish()
            #expect(await becomes(.subscribed, store))
        }
    }

    /// An expired subscription: bought 40 days ago and not renewed, so it
    /// was never active in this run. `expireSubscription` is not used: in
    /// this suite StoreKit went on reporting the subscription as active
    /// after it (status, entitlements and latest transaction alike) with no
    /// update, in every run on iOS 27.2 (task 215's log).
    @Test func expiryGivesLapsed() async throws {
        try await withSession { session, store in
            let transaction = try await session.buyProduct(
                identifier: Self.productID,
                options: [.purchaseDate(Date().addingTimeInterval(-40 * 86_400), renewalBehavior: .cancelImmediately)]
            )
            await transaction.finish()
            #expect(try #require(transaction.expirationDate) < Date())
            #expect(await becomes(.lapsed, store))
        }
    }

    /// The case the clock check is for: StoreKit answering "subscribed"
    /// for a transaction whose expiry has passed. First StoreKit's own,
    /// current "subscribed" answer, judged at a time after that
    /// transaction's expiry (the model's clock moved past it): Lapsed. Then
    /// after `expireSubscription`, which StoreKit often goes on answering as
    /// "subscribed" in a process that read it as active (experiment 1), and
    /// sometimes reports at once: Lapsed either way.
    ///
    /// Task 220: this test used to require the stale answer after
    /// `expireSubscription`; on iOS 18.3 StoreKit reported the expiry
    /// straight away in 1 of 2 runs (Lapsed before the clock moved), which
    /// is StoreKit's timing, not the rule's. The first part now pins the
    /// clock check on a real "subscribed" answer every run.
    @Test func aStaleSubscribedAnswerPastItsExpiryIsLapsed() async throws {
        try await withSession { session, store in
            let clock = SubscriptionTestClock(Date())
            let model = SubscriptionModel(store: store, now: { clock.now })
            let transaction = try await session.buyProduct(identifier: Self.productID)
            await transaction.finish()
            #expect(await pollUntil {
                await model.refresh()
                return model.state == .subscribed
            })
            let expiry = try #require(transaction.expirationDate)

            // StoreKit says subscribed; the clock says its expiry is past.
            clock.now = expiry.addingTimeInterval(1)
            await model.refresh()
            guard case .statuses(let facts) = await store.read() else {
                Issue.record("no status list")
                return
            }
            #expect(facts.map(\.renewalState) == [.subscribed])
            #expect(model.state == .lapsed)
            #expect(!model.allowsPaidFeatures)
            #expect(!AIRule.mayRun(model.access))

            // Back before the expiry it is Subscribed again: the clock decided.
            clock.now = expiry.addingTimeInterval(-60)
            await model.refresh()
            #expect(model.state == .subscribed)

            // After `expireSubscription`, stale or not, past the expiry: Lapsed.
            try session.expireSubscription(productIdentifier: Self.productID)
            clock.now = expiry.addingTimeInterval(1)
            await model.refresh()
            #expect(model.state == .lapsed)
            #expect(model.allowsPaidFeatures == false)
        }
    }

    /// A subscription that simply runs out while the process watches (auto
    /// renew off, one renewal every two seconds) is read as Lapsed on the
    /// real clock. StoreKit reports this expiry itself (renewal state 2),
    /// unlike `expireSubscription`, though on iOS 18.3 a moment after the
    /// expiry date.
    @Test func aSubscriptionThatRunsOutWhileTheProcessWatchesIsLapsed() async throws {
        try await withSession { session, store in
            session.timeRate = .oneRenewalEveryTwoSeconds
            let transaction = try await session.buyProduct(identifier: Self.productID)
            await transaction.finish()
            try session.disableAutoRenewForTransaction(identifier: UInt(transaction.id))
            #expect(await becomes(.subscribed, store))
            let expiry = try #require(transaction.expirationDate)
            #expect(expiry.timeIntervalSinceNow < 10)
            #expect(await pollUntil(timeout: .seconds(15)) {
                guard Date() > expiry else { return false }
                return await state(store) == .lapsed
            })
            // What StoreKit itself reported: expired (renewal state 2). On
            // iOS 27.2 it already says so when the model reads Lapsed; on
            // iOS 18.3 it still said subscribed at that moment (the clock
            // check read Lapsed first) and expired a moment later (task 216),
            // so this waits for it.
            #expect(await pollUntil(timeout: .seconds(10)) {
                guard case .statuses(let facts) = await store.read() else { return false }
                return facts.map(\.renewalState) == [.expired]
            })
        }
    }

    /// A returning subscriber (expired, then bought again) is one status
    /// entry, Subscribed: the several-entries rule does not lock them out.
    @Test func resubscribingAfterAnExpiryGivesSubscribed() async throws {
        try await withSession { session, store in
            let old = try await session.buyProduct(
                identifier: Self.productID,
                options: [.purchaseDate(Date().addingTimeInterval(-40 * 86_400), renewalBehavior: .cancelImmediately)]
            )
            await old.finish()
            let new = try await session.buyProduct(identifier: Self.productID)
            await new.finish()
            #expect(await becomes(.subscribed, store))
            guard case .statuses(let facts) = await store.read() else {
                Issue.record("no status list")
                return
            }
            #expect(facts.count == 1)
        }
    }

    @Test func aRefundGivesLapsed() async throws {
        try await withSession { session, store in
            let transaction = try await session.buyProduct(identifier: Self.productID)
            await transaction.finish()
            #expect(await becomes(.subscribed, store))
            try session.refundTransaction(identifier: UInt(transaction.id))
            #expect(await becomes(.lapsed, store))
        }
    }

    /// No purchase here: with products failing, the host app's listener
    /// could not finish one, and an unfinished transaction left in this
    /// process confused `theListenerFinishesTransactions` (task 215's log).
    @Test func aProductThatWillNotLoadIsUnknown() async throws {
        try await withSession { session, store in
            try await session.setSimulatedError(.generic(.networkError(URLError(.notConnectedToInternet))), forAPI: .loadProducts)
            #expect(await store.read() == .failed)
            #expect(await state(store) == .unknown)
            try await session.setSimulatedError(nil, forAPI: .loadProducts)
        }
    }

    /// A failing status call answers an empty list rather than throwing
    /// (experiment 1). With a purchase on record that must not read as Free.
    @Test func aStatusErrorAfterAPurchaseIsUnknownNotFree() async throws {
        try await withSession { session, store in
            let transaction = try await session.buyProduct(identifier: Self.productID)
            await transaction.finish()
            #expect(await becomes(.subscribed, store))
            try await session.setSimulatedError(.generic(.networkError(URLError(.notConnectedToInternet))), forAPI: .subscriptionStatus)
            #expect(await state(store) == .unknown)
            try await session.setSimulatedError(nil, forAPI: .subscriptionStatus)
        }
    }

    /// The model's listener: a purchase and a refund made outside the app
    /// reach it without a manual refresh.
    @Test func theListenerFollowsAPurchaseAndARefund() async throws {
        try await withSession { session, store in
            let model = SubscriptionModel(store: store)
            model.start()
            #expect(await pollUntil { model.state == .free })

            let transaction = try await session.buyProduct(identifier: Self.productID)
            #expect(await pollUntil { model.state == .subscribed })
            #expect(model.allowsPaidFeatures)

            try session.refundTransaction(identifier: UInt(transaction.id))
            #expect(await pollUntil { model.state == .lapsed })
            #expect(model.allowsPaidFeatures == false)

            await model.stop()
        }
    }

    /// The listener finishes what it is told about, as Apple asks.
    /// Only on iOS 26 and later: on iOS 18.3 `Transaction.unfinished` was
    /// empty straight after a session purchase that nothing had finished yet,
    /// so it cannot show finishing there, and `SKTestTransaction` has no
    /// finished flag (task 215's log).
    @Test(.enabled(if: Self.unfinishedIsReliable))
    func theListenerFinishesTransactions() async throws {
        try await withSession { session, store in
            let model = SubscriptionModel(store: store)
            model.start()
            // Its first read done, the listener is running before the purchase.
            #expect(await pollUntil { model.state == .free })
            let transaction = try await session.buyProduct(identifier: Self.productID)
            #expect(await pollUntil { await Self.isUnfinished(transaction) == false })
            await model.stop()
        }
    }

    nonisolated static var unfinishedIsReliable: Bool {
        if #available(iOS 26, *) { true } else { false }
    }

    /// Whether this purchase is still unfinished. Matched on ID and purchase
    /// date: IDs start again at 0 after `clearTransactions`, and an earlier
    /// test's transaction whose finishing failed (under a simulated error)
    /// stays in this process's unfinished list.
    static func isUnfinished(_ transaction: Transaction) async -> Bool {
        for await result in Transaction.unfinished {
            if let other = try? result.payloadValue,
               other.id == transaction.id, other.purchaseDate == transaction.purchaseDate {
                return true
            }
        }
        return false
    }
}
