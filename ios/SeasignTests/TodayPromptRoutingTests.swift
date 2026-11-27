import Foundation
import SwiftUI
import Testing

@testable import Seasign

/// Task 220: where the events box's two prompts go. "Add your calendar...
/// ↑" opens Settings through the gate (Settings for a subscriber, the
/// upgrade popup for anyone else; the user's decision), no longer the day
/// screen; the zip prompt opens Settings for a subscriber and the free zip
/// sheet for anyone else.
@Suite(.serialized) @MainActor struct TodayPromptRoutingTests {
    private let size = CGSize(width: 402, height: 874)

    @Test func theZipPromptGoesToSettingsOnlyForASubscriber() {
        #expect(SettingsGate.zipPromptRoute(for: .subscribed) == .settings)
        for state in [SubscriptionState.free, .lapsed, .unknown] {
            #expect(SettingsGate.zipPromptRoute(for: state) == .zipSheet, "\(state)")
        }
    }

    @Test func theLayoutMarksTheCalendarPromptRow() {
        let calendar = TodayOverlayLayout(size: size, labels: [], showsZipPrompt: false, showsCalendarPrompt: true)
        #expect(calendar.calendarPromptIndex == 0)
        #expect(calendar.promptIndex == nil)
        let zip = TodayOverlayLayout(size: size, labels: [], showsZipPrompt: true, showsCalendarPrompt: true)
        #expect(zip.calendarPromptIndex == nil)
        #expect(zip.promptIndex == 0)
        let none = TodayOverlayLayout(size: size, labels: [], showsZipPrompt: false, showsCalendarPrompt: false)
        #expect(none.calendarPromptIndex == nil)
    }

    /// Through the view: the calendar prompt is a button VoiceOver names as
    /// the row says, and activating it runs the Settings action, not the
    /// day screen's.
    @Test func theCalendarPromptOpensSettingsNotTheDay() async throws {
        var settings = 0
        var day = 0
        let layout = TodayOverlayLayout(size: size, labels: [], showsZipPrompt: false, showsCalendarPrompt: true)
        let hosted = HostedView(
            EventsColumn(layout: layout, zipPrompt: nil, calendarPrompt: { settings += 1 }, openDay: { day += 1 }),
            size: size
        )
        defer { hosted.close() }
        await hosted.settle()
        let prompt = try #require(hosted.element("Add your calendar in Settings"))
        #expect(prompt.traits.contains(.button))
        #expect(prompt.object.accessibilityHint == "Opens Settings")
        _ = prompt.object.accessibilityActivate()
        await hosted.settle()
        #expect(settings == 1)
        #expect(day == 0)
        // The rest of the box still opens the day screen.
        let box = try #require(hosted.element("Today's calendar"))
        _ = box.object.accessibilityActivate()
        await hosted.settle()
        #expect(day == 1)
        #expect(settings == 1)
    }

    @Test func theZipPromptRunsItsOwnAction() async throws {
        var zip = 0
        let layout = TodayOverlayLayout(size: size, labels: [], showsZipPrompt: true, showsCalendarPrompt: false)
        let hosted = HostedView(
            EventsColumn(layout: layout, zipPrompt: { zip += 1 }, calendarPrompt: { Issue.record("calendar prompt ran") }, openDay: {}),
            size: size
        )
        defer { hosted.close() }
        await hosted.settle()
        // True for both routes: Settings (a subscriber) or the zip sheet.
        #expect(EventsColumn.zipPromptLabel == "Set your zip code")
        #expect(hosted.element("Set your zip code in Settings") == nil)
        let prompt = try #require(hosted.element("Set your zip code"))
        _ = prompt.object.accessibilityActivate()
        await hosted.settle()
        #expect(zip == 1)
        #expect(hosted.element("Add your calendar in Settings") == nil)
    }
}
