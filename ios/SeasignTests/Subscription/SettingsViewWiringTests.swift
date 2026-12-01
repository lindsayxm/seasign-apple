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
/// so a test can see the view wiring itself (task 220): what is disabled,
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

    /// Every accessibility element, depth first.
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
        visit(controller.view)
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

/// The view wiring of read-only Settings (task 220, item 5 of task 217's
/// reviews): each control's `.settingsAction` tag, seen through what
/// VoiceOver finds, not only the rule table. Read-only (Lapsed or Unknown)
/// disables exactly the locked controls; the usable ones (the HUD colour
/// among them, the user's exception) stay enabled; Subscribed enables all.
@Suite(.serialized) @MainActor struct SettingsViewWiringTests {
    /// Settings over sample models in memory (no requests: the samples hold
    /// no token or links that are asked for here), the gate on `standing`.
    private func host(_ standing: SubscriptionStanding) async throws -> (HostedView, ModelContext) {
        let (hosted, context, _, _) = try await host(standing, cover: false)
        return (hosted, context)
    }

    /// Settings, or with `cover` the whole `SettingsCover` (popup and
    /// Settings, as every way into Settings opens it), on `standing`.
    private func host(_ standing: SubscriptionStanding, cover: Bool) async throws -> (HostedView, ModelContext, ScriptedSubscriptionStore, UpgradeModel) {
        let context = try inMemoryContext()
        // A colour chosen, so Default has something to undo.
        SkyStore(context: context).setHUDColour(hue: 200, lightness: 0.2)
        let store = ScriptedSubscriptionStore(FixedSubscriptionStore.reading(for: standing))
        let subscription = SubscriptionModel(store: store)
        await subscription.refresh()
        let gate = UpgradeModel(subscription: subscription, storefront: ScriptedStorefront())
        let today = TodayModel(api: stubbedSkyAPI(), context: context)
        let feed = try FeedModel.sample(context: context)
        let events = try EventsModel.sample()
        let google = try GoogleCalendarModel.sample()
        let ai = AISearchModel.sample(feed: feed, context: context, subscription: subscription)
        // Listen's three sample links (task 250), frozen: nothing is asked.
        let listen = try ListenModel.sample(context: context)
        let root: AnyView = cover
            ? AnyView(SettingsCover())
            : AnyView(SettingsView().environment(\.settingsAccess, gate.settingsAccess))
        let view = root
            .environment(gate)
            .environment(today)
            .environment(feed)
            .environment(events)
            .environment(google)
            .environment(ai)
            .environment(listen)
            // Signed in (a frozen sample: nothing sent), so Sign out and
            // Delete account are on screen (task 14).
            .environment(AccountModel.sample(signedIn: true))
            .modelContext(context)
        let hosted = HostedView(view)
        await hosted.settle()
        return (hosted, context, store, gate)
    }

    /// Labels of controls that the read-only rule leaves usable, as
    /// VoiceOver finds them in the samples.
    private static func usableLabels(_ elements: [HostedElement]) -> [String] {
        ["Default HUD color", "Disconnect Google", "Restore purchases", "Manage subscription", "Refresh headlines now", "Sign out", "Delete account"]
            + elements.map(\.label).filter { $0.hasPrefix("Remove ") }
    }

    /// Labels of locked controls: following a site, adding a calendar
    /// link, the Google calendar switches (the sample's "Personal" and
    /// "Holidays"), New events go to, the voice, and the AI section's pill,
    /// locked whole (the hard rule; since task 230 the section has no key;
    /// its multi-line interests field reports no "not enabled" trait to
    /// VoiceOver, so the pill stands for the section). Not pinned here: Connect Google (the sample is
    /// connected, so it is not shown).
    private static let lockedLabels = [
        "Web page address", "Category", "Follow site", "Calendar link",
        "Personal", "Holidays", "New events go to", "Change voice", "AI search",
        // Task 250: pasting a Listen link (its Remove is usable, above).
        "Link",
    ]

    @Test(arguments: [SubscriptionStanding.lapsed, .unknown])
    func readOnlySettingsDisablesOnlyTheLockedControls(_ standing: SubscriptionStanding) async throws {
        let (hosted, _) = try await host(standing)
        defer { hosted.close() }
        let elements = hosted.elements()
        #expect(!elements.isEmpty, "no accessibility elements were found")

        let removes = elements.filter { $0.label.hasPrefix("Remove ") }
        #expect(!removes.isEmpty)
        // Each Listen link's Remove is there and usable (task 250).
        for starter in StarterContent.listenLinks {
            let remove = try #require(hosted.control("Remove " + starter.name), "Remove \(starter.name) not found")
            #expect(remove.isEnabled)
        }
        for label in Self.usableLabels(elements) {
            let element = try #require(hosted.control(label), "\(label) not found")
            #expect(element.isEnabled, "\(label) should be usable read-only")
        }
        for label in Self.lockedLabels {
            let element = try #require(hosted.control(label), "\(label) not found")
            #expect(!element.isEnabled, "\(label) should be locked read-only")
        }
        // The Google calendar switches and the category chips are locked.
        let chips = elements.filter { $0.label.hasPrefix("Use category ") }
        #expect(!chips.isEmpty)
        let usableChips = chips.filter(\.isEnabled)
        #expect(usableChips.isEmpty)
        // The HUD colour's two VoiceOver elements are adjustable, not locked.
        for label in ["HUD color hue", "HUD color lightness"] {
            let element = try #require(hosted.element(label))
            #expect(element.traits.contains(.adjustable))
            #expect(element.isEnabled)
        }
    }

    @Test(arguments: [SubscriptionStanding.base, .ai])
    func subscribedSettingsEnablesEverything(_ standing: SubscriptionStanding) async throws {
        let (hosted, _) = try await host(standing)
        defer { hosted.close() }
        let elements = hosted.elements()
        for label in Self.usableLabels(elements) + ["Web page address", "Category", "Calendar link", "Personal", "Holidays", "New events go to", "Change voice", "Link"] {
            let element = try #require(hosted.control(label), "\(label) not found")
            #expect(element.isEnabled, "\(label) should be usable")
        }
        let chips = elements.filter { $0.label.hasPrefix("Use category ") }
        let lockedChips = chips.filter { !$0.isEnabled }
        #expect(!chips.isEmpty)
        #expect(lockedChips.isEmpty)
    }

    /// Read-only Settings on Unknown has its own TRY AGAIN (task 220);
    /// Lapsed, a definite answer, does not.
    @Test func tryAgainIsInReadOnlySettingsOnlyOnUnknown() async throws {
        let (unknown, _) = try await host(.unknown)
        let tryAgain = try #require(unknown.control("Try again"))
        #expect(tryAgain.isEnabled)
        unknown.close()
        let (lapsed, _) = try await host(.lapsed)
        #expect(lapsed.control("Try again") == nil)
        lapsed.close()
    }

    /// Through the cover: Unknown's VIEW SETTINGS opens read-only Settings,
    /// and a read that then says Free goes back to the popup (Free never
    /// sees Settings).
    @Test func viewSettingsOnUnknownThenFreeGoesBackToThePopup() async throws {
        let (hosted, _, store, gate) = try await host(.unknown, cover: true)
        defer { hosted.close() }
        let view = try #require(hosted.control("View settings"))
        _ = view.object.accessibilityActivate()
        await hosted.settle()
        #expect(hosted.control("Change zip code") == nil)
        #expect(hosted.control("HUD color hue") != nil)
        #expect(hosted.control("Web page address")?.isEnabled == false)

        store.reading = FixedSubscriptionStore.reading(for: .free)
        await gate.refreshSubscription()
        await hosted.settle()
        #expect(hosted.control("HUD color hue") == nil)
        #expect(hosted.control("Change zip code") != nil)
        #expect(hosted.control("View settings") == nil)
    }

    /// The user's exception, through the view: on read-only Settings a
    /// VoiceOver swipe on the hue changes the stored HUD colour.
    @Test func aLapsedSubscriberChangesTheHUDColourWithVoiceOver() async throws {
        let (hosted, context) = try await host(.lapsed)
        defer { hosted.close() }
        let hue = try #require(hosted.element("HUD color hue"))
        #expect(SkyStore(context: context).hudHue == 200)
        hue.object.accessibilityIncrement()
        await hosted.settle()
        #expect(SkyStore(context: context).hudHue == 210)
    }
}
