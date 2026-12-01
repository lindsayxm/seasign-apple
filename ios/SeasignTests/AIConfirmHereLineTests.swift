import Foundation
import Security
import SwiftData
import Testing

@testable import Seasign

/// Task 254, reworked by task 258: a phone whose stored choice is Let AI
/// Search (pulled from another phone by sync, task 247) but which cannot
/// search here because this phone's own provider, key or confirmation is
/// missing shows one line saying what to do here (`AISetUpHereNotice`,
/// replacing `AIConfirmHereNotice`), and sends nothing. The line is text
/// only: it turns nothing on.
@Suite @MainActor struct AIConfirmHereLineTests {
    private let stub = DiscoverStub()
    private let feedStub = FeedStub()

    /// A phone that took Let AI Search and interests from another phone,
    /// signed in, with `provider` chosen here (or none), its key (or none),
    /// and confirmed here (or not).
    private func pulledPhone(
        session: InMemorySessionTokenStore = InMemorySessionTokenStore(.sample),
        provider: AIKeyProvider? = .anthropic,
        key: Bool = true,
        confirmed: Bool = false
    ) throws -> (ai: AISearchModel, feed: FeedModel, keys: InMemoryKeyStore) {
        let context = try inMemoryContext()
        let settings = SkyStore(context: context).settings()
        settings.aiModeRaw = AIMode.aiSearch.rawValue
        settings.aiInterestsText = "tide pools, new telescopes"
        settings.aiProviderRaw = provider?.rawValue
        settings.aiConfirmedProvidersRaw = confirmed ? provider?.rawValue : nil
        try context.save()
        let feed = FeedModel(api: stubbedFeedAPI(feedStub), context: context)
        let keys = InMemoryKeyStore(key && provider != nil ? [provider!: APIKey(typed: fakeKey)!] : [:])
        let ai = AISearchModel(
            api: stubbedDiscoverAPI(stub, session: session),
            context: context,
            keyStore: keys,
            sessionStore: session,
            feed: feed
        )
        ai.setAppActive(true)
        return (ai, feed, keys)
    }

    private func nothingRuns(_ phone: (ai: AISearchModel, feed: FeedModel, keys: InMemoryKeyStore)) async {
        #expect(!phone.ai.isActive)
        #expect(phone.ai.shownMode == .myList)
        #expect(!phone.ai.canSearchNow)
        #expect(!phone.feed.showsAI)
        await phone.ai.searchNow()
        await phone.ai.refreshIfDue()
        #expect(stub.count == 0)
        #expect(phone.ai.mode == .aiSearch)
    }

    /// No provider here: choose one and add its key.
    @Test func noProviderHereAsksForOne() async throws {
        let phone = try pulledPhone(provider: nil, key: false)
        #expect(phone.ai.setUpHereLine == "To use Let AI Search on this iPhone, choose a provider and add your API key below.")
        await nothingRuns(phone)
    }

    /// A provider but no key here: add the key.
    @Test func noKeyHereAsksForIt() async throws {
        let phone = try pulledPhone(key: false, confirmed: true)
        #expect(phone.ai.setUpHereLine == "To use Let AI Search on this iPhone, add your API key below.")
        await nothingRuns(phone)
        // Adding the key here turns it on (the confirmation was given here
        // before), and the line goes.
        try phone.ai.saveKey(fakeKey)
        #expect(phone.ai.isActive)
        #expect(phone.ai.setUpHereLine == nil)
    }

    /// Provider and key, not confirmed here: the line of task 254; the pill
    /// still asks the confirmation, and confirming turns it on.
    @Test func notConfirmedHereAsksToTurnItOn() async throws {
        let phone = try pulledPhone()
        #expect(phone.ai.precondition == .ready)
        #expect(phone.ai.setUpHereLine == "Turn on Let AI Search on this iPhone to use it here.")
        await nothingRuns(phone)
        #expect(phone.ai.asksConfirmationToTurnOn)
        #expect(!phone.ai.setMode(.aiSearch))
        #expect(phone.ai.confirmSharing(for: .anthropic))
        #expect(phone.ai.isActive)
        #expect(phone.ai.setUpHereLine == nil)
    }

    /// The same state reached by a pull while the app runs
    /// (`reloadFromStore`), not at launch.
    @Test func aPullWhileRunningShowsTheLine() throws {
        let context = try inMemoryContext()
        let feed = FeedModel(api: stubbedFeedAPI(feedStub), context: context)
        let session = InMemorySessionTokenStore(.sample)
        let ai = AISearchModel(
            api: stubbedDiscoverAPI(stub, session: session),
            context: context,
            keyStore: InMemoryKeyStore(),
            sessionStore: session,
            feed: feed
        )
        #expect(ai.setUpHereLine == nil)
        let settings = SkyStore(context: context).settings()
        settings.aiInterestsText = "tide pools"
        settings.aiModeRaw = AIMode.aiSearch.rawValue
        try context.save()
        ai.reloadFromStore()
        #expect(ai.setUpHereLine == AISetUpHereNotice.chooseProvider)
        #expect(!ai.isActive && !feed.showsAI && !ai.canSearchNow)
        #expect(stub.count == 0)
    }

    /// Signed out, or a Keychain that cannot be read: no set-up line; their
    /// own line says to sign in or to wait.
    @Test func aSignedOutOrUnreadablePhoneKeepsItsOwnLine() async throws {
        let signedOut = try pulledPhone(session: InMemorySessionTokenStore(nil), confirmed: true)
        #expect(signedOut.ai.precondition == .signInNeeded)
        #expect(signedOut.ai.setUpHereLine == nil)
        #expect(signedOut.ai.precondition.message == "AI search needs you to sign in.")
        await nothingRuns(signedOut)

        let unreadable = InMemorySessionTokenStore(.sample)
        unreadable.setFailure(KeychainFailure(status: errSecInteractionNotAllowed))
        let locked = try pulledPhone(session: unreadable, confirmed: true)
        #expect(locked.ai.precondition == .sessionUnreadable)
        #expect(locked.ai.setUpHereLine == nil)
        #expect(locked.ai.precondition.message != nil)

        let lockedKey = try pulledPhone(confirmed: true)
        lockedKey.keys.setFailure(KeychainFailure(status: errSecInteractionNotAllowed))
        lockedKey.ai.refreshKeyStatus()
        #expect(lockedKey.ai.precondition == .keyUnreadable)
        #expect(lockedKey.ai.setUpHereLine == nil)
    }

    /// Everything here, Use My List stored, or no interests: no line.
    @Test func otherStatesShowNoLine() throws {
        let ready = try pulledPhone(confirmed: true)
        #expect(ready.ai.isActive)
        #expect(ready.ai.setUpHereLine == nil)

        let onMyList = try pulledPhone(key: false)
        onMyList.ai.setInterests("")
        // Let AI Search with no interest reads as Use My List (task 247).
        #expect(onMyList.ai.mode == .myList)
        #expect(onMyList.ai.setUpHereLine == nil)
        #expect(onMyList.ai.precondition == .needsKeyAndInterests)
    }
}
