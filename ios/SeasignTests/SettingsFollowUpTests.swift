import Foundation
import Security
import SwiftData
import SwiftUI
import Testing

@testable import Seasign

/// Follow-ups from task 257's review, done in task 258: the zip editor and
/// the accent rule lost their only tests with the subscription gate's
/// suite, and the Account section drew its header alone while the Keychain
/// could not be read. Also the AI section as the person sees it (task 258).

/// The zip code editor (`ZipEditor`): digits only, five at most, saved
/// through `TodayModel.saveZip`, an unknown zip refused with its problem.
@Suite @MainActor struct ZipEditorTests {
    @Test func digitsOnlyFiveAtMost() throws {
        let today = TodayModel(api: stubbedSkyAPI(), context: try inMemoryContext())
        today.clearZip()
        let editor = ZipEditor(model: today)
        #expect(editor.text == "")
        editor.type("1a0-0019")
        #expect(editor.text == "10001")
        editor.type("123456789")
        #expect(editor.text == "12345")
        editor.type("zip")
        #expect(editor.text == "")
    }

    @Test func canSaveOnlyFiveNewDigits() throws {
        let today = TodayModel(api: stubbedSkyAPI(), context: try inMemoryContext())
        today.clearZip()
        let editor = ZipEditor(model: today)
        editor.type("1000")
        #expect(!editor.canSave)
        editor.type("10001")
        #expect(editor.canSave)
    }

    @Test func savesAndRefusesAnUnknownZip() async throws {
        let today = TodayModel(api: stubbedSkyAPI(), context: try inMemoryContext())
        today.clearZip()
        let editor = ZipEditor(model: today)
        editor.type("10001")
        #expect(await editor.save())
        #expect(today.zip == "10001")
        // The saved zip again: nothing to save.
        #expect(!editor.canSave)
        #expect(!(await editor.save()))

        editor.type("99999")
        #expect(!(await editor.save()))
        #expect(editor.problem == .unknown)
        #expect(today.zip == "10001")
        // A change clears the problem.
        editor.type("9999")
        #expect(editor.problem == nil)

        editor.remove()
        #expect(today.zip == nil)
        #expect(editor.text == "")
    }
}

/// The accent line under a field turns grey with the field (task 220).
@Suite struct HUDRuleTests {
    @Test func aDisabledFieldsRuleIsGrey() {
        #expect(HUDRule.usesAccent(accent: true, isEnabled: true))
        #expect(!HUDRule.usesAccent(accent: true, isEnabled: false))
        #expect(!HUDRule.usesAccent(accent: false, isEnabled: true))
        #expect(!HUDRule.usesAccent(accent: false, isEnabled: false))
    }
}

/// The Account section never shows its header alone.
@Suite(.serialized) @MainActor struct AccountSectionHeaderTests {
    private func locked() -> AccountHarness {
        let store = InMemorySessionTokenStore(.sample)
        store.setFailure(KeychainFailure(status: errSecInteractionNotAllowed))
        let h = AccountHarness(store: store)
        h.account.refreshSession()
        return h
    }

    @Test func theSectionHasContentUnlessTheKeychainCannotBeRead() {
        #expect(AccountHarness().account.sectionHasContent)
        #expect(AccountHarness(token: .sample).account.sectionHasContent)
        #expect(AccountModel.sample(signedIn: false, deleted: true).sectionHasContent)
        let h = locked()
        #expect(h.account.sessionStatus == .unknown)
        #expect(!h.account.isSignedIn && !h.account.offersSignIn)
        #expect(!h.account.sectionHasContent)
    }

    private func host(_ account: AccountModel) async -> HostedView {
        let hosted = HostedView(AccountSettingsSection().environment(account))
        await hosted.settle()
        return hosted
    }

    @Test func noHeaderAloneWhileTheKeychainCannotBeRead() async {
        let hosted = await host(locked().account)
        defer { hosted.close() }
        let labels = hosted.elements().map(\.label)
        #expect(!labels.contains { $0.localizedCaseInsensitiveCompare(AccountWords.sectionTitle) == .orderedSame }, "\(labels)")
    }

    /// The control: signed out, the header shows with the offer.
    @Test func theHeaderShowsWithTheOffer() async {
        let hosted = await host(AccountModel.sample(signedIn: false))
        defer { hosted.close() }
        let labels = hosted.elements().map(\.label)
        #expect(labels.contains { $0.localizedCaseInsensitiveCompare(AccountWords.sectionTitle) == .orderedSame }, "\(labels)")
    }
}

/// The AI section as hosted (task 258): exactly two providers, the cap,
/// the key part, and the set-up line on a phone without its own setup.
@Suite(.serialized) @MainActor struct AISettingsSectionTests {
    private func host(fromOtherPhone: Bool = false) async throws -> HostedView {
        let context = try inMemoryContext()
        let feed = try FeedModel.sample(context: context)
        let ai = AISearchModel.sample(feed: feed, context: context, fromOtherPhone: fromOtherPhone)
        let hosted = HostedView(AISettingsSection().environment(ai))
        await hosted.settle()
        return hosted
    }

    @Test func theSectionOffersTwoProvidersTheCapAndTheKey() async throws {
        let hosted = try await host()
        defer { hosted.close() }
        let labels = hosted.elements().map(\.label)
        let providers = labels.filter { $0.hasPrefix("Provider ") }
        #expect(Set(providers) == ["Provider Anthropic", "Provider OpenAI"], "\(labels)")
        #expect(labels.contains { $0.localizedCaseInsensitiveContains("searches per day") }, "\(labels)")
        #expect(hosted.control("Replace API key") != nil)
        #expect(hosted.control("Remove API key") != nil)
        #expect(labels.contains("AI search sends your interests to Anthropic."))
        #expect(labels.contains("2 of 3 searches used today"))
        // No wording of the subscription era.
        for gone in ["AI search runs once a day.", "AI search needs the plan with AI search."] {
            #expect(!labels.contains(gone))
        }
        #expect(!labels.contains { $0.localizedCaseInsensitiveContains("subscription") })
    }

    @Test func aPhoneWithoutItsOwnSetupSaysWhatToDo() async throws {
        let hosted = try await host(fromOtherPhone: true)
        defer { hosted.close() }
        let labels = hosted.elements().map(\.label)
        #expect(labels.contains(AISetUpHereNotice.chooseProvider), "\(labels)")
        #expect(labels.contains("Choose a provider to add its API key."))
        #expect(!labels.contains { $0.hasPrefix("API key for") })
    }
}
