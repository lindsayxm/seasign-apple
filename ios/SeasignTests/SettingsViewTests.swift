import SwiftData
import SwiftUI
import Testing
import UIKit

@testable import Seasign

/// One accessibility element of a hosted SwiftUI view, as VoiceOver finds
/// it. Main-actor: UIKit's accessibility properties are.
@MainActor
struct HostedElement {
    let object: NSObject
    var label: String { object.accessibilityLabel ?? "" }
    var traits: UIAccessibilityTraits { object.accessibilityTraits }
    var isEnabled: Bool { !traits.contains(.notEnabled) }
}

/// Hosts SwiftUI views in a window and reads their accessibility elements,
/// so a test can see the view wiring itself (task 220; moved here by task
/// 257): what is disabled,
/// what a button does when VoiceOver activates it. The window is tall, so
/// a whole page lays out without scrolling.
@MainActor
final class HostedView {
    let window: UIWindow
    let controller: UIViewController

    /// SwiftUI builds its accessibility elements only while an
    /// accessibility client is on. Test bundle only: the system's
    /// accessibility library is asked to turn automation on, as UI tests do.
    private static let accessibilityOn: Bool = {
        guard let library = dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW) else { return false }
        typealias Setter = @convention(c) (Int32) -> Void
        var done = false
        for name in ["_AXSSetAutomationEnabled", "_AXSApplicationAccessibilitySetEnabled"] {
            if let symbol = dlsym(library, name) {
                unsafeBitCast(symbol, to: Setter.self)(1)
                done = true
            }
        }
        return done
    }()

    init(_ view: some View, size: CGSize = CGSize(width: 393, height: 9000)) {
        _ = Self.accessibilityOn
        controller = UIHostingController(rootView: view)
        window = UIWindow(frame: CGRect(origin: .zero, size: size))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.frame = window.bounds
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
    }

    /// Lets SwiftUI finish its updates (state changes, `.task`).
    func settle() async {
        for _ in 0..<5 {
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Every accessibility element, depth first: the whole window, so a
    /// cover or sheet the hosted view presents is read too (task 260).
    func elements() -> [HostedElement] {
        var found: [HostedElement] = []
        var seen = Set<ObjectIdentifier>()
        func visit(_ object: NSObject) {
            guard seen.insert(ObjectIdentifier(object)).inserted else { return }
            if object.isAccessibilityElement {
                found.append(HostedElement(object: object))
            }
            if let children = object.accessibilityElements as? [NSObject] {
                children.forEach(visit)
            } else {
                let count = object.accessibilityElementCount()
                if count != NSNotFound, count > 0 {
                    for index in 0..<count {
                        if let child = object.accessibilityElement(at: index) as? NSObject { visit(child) }
                    }
                }
            }
            if let view = object as? UIView {
                view.subviews.forEach(visit)
            }
        }
        visit(window)
        return found
    }

    /// The first element whose label is `label`.
    func element(_ label: String) -> HostedElement? {
        elements().first { $0.label == label }
    }

    /// The control labelled `label`, in any case: a button or adjustable
    /// element first, then anything but plain text (a section's own label
    /// can say the same words as its control).
    func control(_ label: String) -> HostedElement? {
        let matches = elements().filter { $0.label.caseInsensitiveCompare(label) == .orderedSame }
        return matches.first { $0.traits.contains(.button) || $0.traits.contains(.adjustable) }
            ?? matches.first { !$0.traits.contains(.staticText) }
            ?? matches.first
    }

    func close() {
        window.isHidden = true
        window.rootViewController = nil
    }
}


/// Task 257: the app is free, so Settings has no read-only mode: every
/// control is usable. Since task 260 Settings is shown only with a session
/// (`SettingsCover`); without one the sign-in prompt shows instead
/// (`AccountGateTests`).
@Suite(.serialized) @MainActor struct SettingsViewTests {
    /// Settings through its cover over sample models in memory (frozen
    /// samples: nothing is sent), with the account `signedIn` or not.
    private func host(signedIn: Bool) async throws -> HostedView {
        let context = try inMemoryContext()
        // A colour chosen, so Default has something to undo.
        SkyStore(context: context).setHUDColour(hue: 200, lightness: 0.2)
        let today = TodayModel(api: stubbedSkyAPI(), context: context)
        let feed = try FeedModel.sample(context: context)
        let events = try EventsModel.sample()
        let google = try GoogleCalendarModel.sample()
        let ai = AISearchModel.sample(feed: feed, context: context)
        let listen = try ListenModel.sample(context: context)
        let view = SettingsCover()
            .environment(\.firstOpenPromptDefaults, FirstOpenPrompt.Defaults(value: UserDefaults(suiteName: "seasign.tests.settings." + UUID().uuidString)!))
            .environment(today)
            .environment(feed)
            .environment(events)
            .environment(google)
            .environment(ai)
            .environment(listen)
            .environment(AccountModel.sample(signedIn: signedIn))
            .modelContext(context)
        let hosted = HostedView(view)
        await hosted.settle()
        return hosted
    }

    /// The controls the old read-only Settings locked (task 220), and the
    /// ones it left usable. (Follow site waits for an address, so it is not
    /// listed.)
    static let controls = [
        "Web page address", "Category", "Calendar link",
        "Personal", "Holidays", "New events go to", "Change voice", "AI search",
        "Link", "Default HUD color", "Disconnect Google", "Refresh headlines now",
    ]

    /// Signed in: every control is usable.
    @Test func signedInEveryControlIsUsable() async throws {
        let hosted = try await host(signedIn: true)
        defer { hosted.close() }
        let elements = hosted.elements()
        #expect(!elements.isEmpty, "no accessibility elements were found")
        for label in Self.controls {
            let element = try #require(hosted.control(label), "\(label) not found")
            #expect(element.isEnabled, "\(label) should be usable")
        }
        let chips = elements.filter { $0.label.hasPrefix("Use category ") }
        #expect(!chips.isEmpty)
        #expect(chips.filter { !$0.isEnabled }.isEmpty)
        for remove in elements.filter({ $0.label.hasPrefix("Remove ") }) {
            #expect(remove.isEnabled, "\(remove.label)")
        }
        // Nothing of the old gate is on screen.
        for gone in ["Subscription", "Restore purchases", "Manage subscription", "Try again"] {
            #expect(hosted.control(gone) == nil, "\(gone) is still shown")
        }
    }

    /// Not signed in: none of Settings' controls, and none of its Remove
    /// buttons; the prompt with Apple's button (its label is Apple's own,
    /// "Continue with Apple") instead.
    @Test func signedOutNoSettingsControlIsShown() async throws {
        let hosted = try await host(signedIn: false)
        defer { hosted.close() }
        let elements = hosted.elements()
        #expect(!elements.isEmpty, "no accessibility elements were found")
        for label in Self.controls + ["Zip code", "Sign out", "Delete account"] {
            #expect(hosted.control(label) == nil, "\(label) is shown without a session")
        }
        #expect(elements.filter { $0.label.hasPrefix("Remove ") || $0.label.hasPrefix("Use category ") }.isEmpty)
        #expect(hosted.element(AccountPromptWords.lockedHeadline) != nil)
        let apple = try #require(hosted.control("Continue with Apple"), "\(elements.map(\.label))")
        #expect(apple.isEnabled)
    }

    /// Signed in: Sign out and Delete account, usable, and no Apple button.
    @Test func signedInTheAccountSectionOffersSignOutAndDelete() async throws {
        let hosted = try await host(signedIn: true)
        defer { hosted.close() }
        let labels = hosted.elements().map(\.label)
        #expect(labels.contains(AccountWords.signedIn))
        let signOut = try #require(hosted.control(AccountWords.signOut))
        let delete = try #require(hosted.control(AccountWords.deleteAccount))
        #expect(signOut.isEnabled)
        #expect(delete.isEnabled)
        #expect(hosted.control("Continue with Apple") == nil)
    }
}
