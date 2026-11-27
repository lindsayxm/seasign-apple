import Foundation
import Testing

@testable import Seasign

/// A store that answers its set reading, or, while `hangs` is on, waits
/// until the reading task is cancelled and then answers `.failed`: what
/// `StoreKitSubscriptionStore.read()` does when a StoreKit call throws
/// `CancellationError` (it turns any thrown error into `.failed`).
final class CancellableSubscriptionStore: SubscriptionStore, @unchecked Sendable {
    private let lock = NSLock()
    private var current: SubscriptionReading
    private var hanging = false
    private var waiting: [CheckedContinuation<SubscriptionReading, Never>] = []
    private var startedHanging = 0

    init(_ reading: SubscriptionReading) {
        current = reading
    }

    var reading: SubscriptionReading {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }

    /// Reads wait for cancellation while this is on.
    var hangs: Bool {
        get { lock.withLock { hanging } }
        set { lock.withLock { hanging = newValue } }
    }

    /// How many reads are waiting or have waited for cancellation.
    var hangingReads: Int { lock.withLock { startedHanging } }

    func read() async -> SubscriptionReading {
        let answer: SubscriptionReading? = lock.withLock { hanging ? nil : current }
        if let answer { return answer }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let cancelled: Bool = lock.withLock {
                    startedHanging += 1
                    if Task.isCancelled { return true }
                    waiting.append(continuation)
                    return false
                }
                if cancelled { continuation.resume(returning: .failed) }
            }
        } onCancel: {
            let resumed = lock.withLock {
                let all = waiting
                waiting = []
                return all
            }
            for continuation in resumed { continuation.resume(returning: .failed) }
        }
    }

    func changes() -> AsyncStream<Void> {
        AsyncStream { $0.finish() }
    }
}

/// A store whose every read waits until the test answers that read by its
/// number (0 for the first), or until its task is cancelled, which answers
/// `.failed` as `StoreKitSubscriptionStore` does. Reads can be answered in
/// any order (task 220: a cancelled newest read beside an older one).
final class GatedSubscriptionStore: SubscriptionStore, @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [Int: CheckedContinuation<SubscriptionReading, Never>] = [:]
    private var started = 0

    /// How many reads have started.
    var reads: Int { lock.withLock { started } }

    /// Whether read `number` is still waiting.
    func isWaiting(_ number: Int) -> Bool { lock.withLock { waiting[number] != nil } }

    /// Answers read `number` with `reading`.
    func answer(_ number: Int, with reading: SubscriptionReading) {
        let continuation = lock.withLock { waiting.removeValue(forKey: number) }
        continuation?.resume(returning: reading)
    }

    func read() async -> SubscriptionReading {
        let number = lock.withLock {
            defer { started += 1 }
            return started
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let cancelled: Bool = lock.withLock {
                    if Task.isCancelled { return true }
                    waiting[number] = continuation
                    return false
                }
                if cancelled { continuation.resume(returning: .failed) }
            }
        } onCancel: {
            let continuation = lock.withLock { waiting.removeValue(forKey: number) }
            continuation?.resume(returning: .failed)
        }
    }

    func changes() -> AsyncStream<Void> {
        AsyncStream { $0.finish() }
    }
}

/// A read whose task is cancelled (the popup closed while its `.task` was
/// reading) must not replace the state already held, and must never be
/// taken as an answer that allows anything (task 217 review).
@Suite @MainActor struct SubscriptionCancelledReadTests {
    /// Starts `body` in a task, waits until the store has a read waiting,
    /// cancels the task and returns what the task returned.
    private func cancelMidRead<T: Sendable>(
        _ store: CancellableSubscriptionStore,
        _ body: @escaping @MainActor () async -> T
    ) async -> T {
        let before = store.hangingReads
        let task = Task { @MainActor in await body() }
        #expect(await pollUntil { store.hangingReads > before })
        task.cancel()
        return await task.value
    }

    @Test(arguments: [SubscriptionStanding.ai, .base, .free, .lapsed])
    func aCancelledReadKeepsTheStateAlreadyHeld(_ standing: SubscriptionStanding) async {
        let store = CancellableSubscriptionStore(FixedSubscriptionStore.reading(for: standing))
        let model = SubscriptionModel(store: store)
        await model.refresh()
        #expect(model.standing == standing)

        store.hangs = true
        let returned = await cancelMidRead(store) { await model.refresh() }
        #expect(model.standing == standing)
        #expect(model.hasAnswered)
        // The caller of a cancelled read is never told anything paid is
        // allowed, nor given a tier (task 229).
        #expect(returned.state == .unknown)
        #expect(returned.tier == nil)
        #expect(!returned.allowsPaidFeatures)
        #expect(!AIRule.mayRun(returned))
    }

    /// Fail-closed is kept: a first read that is cancelled leaves the
    /// starting Unknown, with nothing answered.
    @Test func aCancelledFirstReadLeavesTheStartingUnknown() async {
        let store = CancellableSubscriptionStore(FixedSubscriptionStore.reading(for: .ai))
        store.hangs = true
        let model = SubscriptionModel(store: store)
        let returned = await cancelMidRead(store) { await model.refresh() }
        #expect(model.state == .unknown)
        #expect(!model.hasAnswered)
        #expect(returned.state == .unknown)
    }

    /// The popup closed during the read it started: the gate still says
    /// what it said (a subscriber is not pushed to the Unknown popup).
    @Test func closingThePopupMidReadKeepsTheGate() async {
        let store = CancellableSubscriptionStore(FixedSubscriptionStore.reading(for: .ai))
        let model = SubscriptionModel(store: store)
        await model.refresh()
        let gate = UpgradeModel(subscription: model, storefront: ScriptedStorefront())
        store.hangs = true
        await cancelMidRead(store) { await gate.opened() }
        #expect(gate.decision == .settings)
        #expect(gate.state == .subscribed)
    }

    /// A later read that is not cancelled still lands as usual.
    @Test func aReadAfterACancelledOneLands() async {
        let store = CancellableSubscriptionStore(FixedSubscriptionStore.reading(for: .ai))
        let model = SubscriptionModel(store: store)
        await model.refresh()
        store.hangs = true
        _ = await cancelMidRead(store) { await model.refresh() }
        store.hangs = false
        store.reading = FixedSubscriptionStore.reading(for: .lapsed)
        #expect(await model.refresh().state == .lapsed)
        #expect(model.state == .lapsed)
    }

    /// A cancelled newest read with an older one still in flight (task
    /// 220): the cancelled one is no answer and changes nothing; the older
    /// one, when it lands, is used, since no read that started after it
    /// was used.
    @Test func aCancelledNewestReadLetsTheOlderOneLand() async {
        let store = GatedSubscriptionStore()
        let model = SubscriptionModel(store: store)
        let launch = Task { await model.refresh() }
        #expect(await pollUntil { store.isWaiting(0) })
        store.answer(0, with: FixedSubscriptionStore.reading(for: .ai))
        _ = await launch.value
        #expect(model.standing == .ai)

        let older = Task { await model.refresh() }
        #expect(await pollUntil { store.isWaiting(1) })
        let newest = Task { await model.refresh() }
        #expect(await pollUntil { store.isWaiting(2) })
        newest.cancel()
        let cancelled = await newest.value
        #expect(cancelled.state == .unknown)
        #expect(cancelled.tier == nil)
        #expect(!AIRule.mayRun(cancelled))
        #expect(model.standing == .ai)

        store.answer(1, with: FixedSubscriptionStore.reading(for: .lapsed))
        let landed = await older.value
        #expect(landed.state == .lapsed)
        #expect(model.state == .lapsed)
        #expect(!AIRule.mayRun(model.access))
    }

    /// The same, with a third read that lands before the older one: the
    /// older answer, now staler than one already used, is not taken.
    @Test func anOlderReadThatLandsAfterANewerOneIsIgnoredAfterACancel() async {
        let store = GatedSubscriptionStore()
        let model = SubscriptionModel(store: store)
        let older = Task { await model.refresh() }
        #expect(await pollUntil { store.isWaiting(0) })
        let cancelledRead = Task { await model.refresh() }
        #expect(await pollUntil { store.isWaiting(1) })
        cancelledRead.cancel()
        #expect(await cancelledRead.value.state == .unknown)
        #expect(!model.hasAnswered)

        let newest = Task { await model.refresh() }
        #expect(await pollUntil { store.isWaiting(2) })
        store.answer(2, with: FixedSubscriptionStore.reading(for: .base))
        #expect(await newest.value.tier == .base)

        store.answer(0, with: FixedSubscriptionStore.reading(for: .ai))
        // The older read's caller is told the state judged by the newer read.
        #expect(await older.value == SubscriptionAccess(standing: .base, isSignedIn: false))
        #expect(model.standing == .base)
        #expect(!AIRule.mayRun(model.access))
    }
}
