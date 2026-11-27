import SwiftUI

/// Settings: the zip code the Today scene follows (`ZipCodeSection`), the HUD colour
/// (`HUDColourSettingsSection`), Google Calendar (`GoogleSettingsSection`), the calendar links (`CalendarSettingsSection`), the followed sites (`SitesSettingsSection`)
/// AI search (`AISettingsSection`), the read-aloud voice (`VoiceSettingsSection`)
/// and the subscription (`SubscriptionSettingsSection`).
/// Drawn in the HUD's look (design v12): `SheetScaffold` and `HUDForm`.
///
/// Opened only through the gate (`SettingsCover`, task 217), which sets
/// `\.settingsAccess`: read-only unless Subscribed. Each control that the
/// read-only rule covers says which `SettingsAction` it is
/// (`.settingsAction(_:)`); the note at the top says why.
struct SettingsView: View {
    @Environment(UpgradeModel.self) private var gate
    @Environment(\.settingsAccess) private var access

    var body: some View {
        SheetScaffold(title: "Settings") {
            if access.isReadOnly {
                HUDNote(text: UpgradeWords.readOnlyNote(gate.state), warning: true)
                if gate.state == .unknown {
                    // Unknown is not an answer: read again from here (task
                    // 220). A read that says Subscribed unlocks Settings in
                    // place. Not covered by any `.settingsAction`.
                    Button {
                        Task { await gate.tryAgain() }
                    } label: {
                        Text(caps: gate.busy == .checking ? UpgradeWords.checking : UpgradeWords.tryAgain)
                    }
                    .buttonStyle(.hudLink)
                    .disabled(gate.busy != nil)
                }
            }
            ZipCodeSection()
            // Usable when read-only too (the user's exception, 2026-11-27).
            HUDColourSettingsSection()
                .settingsAction(.changeHUDColour)
            GoogleSettingsSection()
            CalendarSettingsSection()
            SitesSettingsSection()
            // Disabled when read-only; AI search itself also needs the AI
            // tier, a session and the one-time confirmation (`AIRule`).
            AISettingsSection()
                .settingsAction(.aiSearch)
                #if DEBUG
                .debugScrollsIntoView(when: "ai")
                #endif
            VoiceSettingsSection()
                .settingsAction(.chooseVoice)
            SubscriptionSettingsSection()
            #if DEBUG
            DebugSceneSection()
            DebugSubscriptionSection()
            #endif
        }
    }
}

#if DEBUG
extension View {
    /// Debug-only: `-debugSettingsSection <name>` scrolls Settings to the
    /// section marked with that name when it opens, for screenshots taken
    /// with launch arguments alone.
    func debugScrollsIntoView(when name: String) -> some View {
        let wanted = UserDefaults.standard.string(forKey: "debugSettingsSection") == name
        return id("debugSettingsSection." + name)
            .background {
                if wanted {
                    ScrollViewReader { proxy in
                        Color.clear.onAppear {
                            DispatchQueue.main.async {
                                proxy.scrollTo("debugSettingsSection." + name, anchor: .top)
                            }
                        }
                    }
                }
            }
    }
}

/// Debug-only: forces the scene's time of day, moon phase and weather. The
/// values live in `UserDefaults`, which launch arguments can also set; see
/// `SceneDebugOverride`.
private struct DebugSceneSection: View {
    @AppStorage(SceneDebugOverride.timeKey) private var time = ""
    @AppStorage(SceneDebugOverride.moonKey) private var moon = ""
    @AppStorage(SceneDebugOverride.weatherKey) private var weather = ""

    private static let moons: [(label: String, value: String)] = [
        ("New", "0"), ("Waxing", "0.35"), ("Full", "0.5"), ("Waning", "0.65"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HUDSectionHeader(title: "Debug scene")

            picker("Time", selection: $time, options: SceneDebugOverride.Time.allCases.map { ($0.rawValue, $0.rawValue) })
            picker("Moon", selection: $moon, options: Self.moons.map { ($0.label, $0.value) })
            picker("Weather", selection: $weather, options: SceneDebugOverride.Weather.allCases.map { ($0.rawValue, $0.rawValue) })

            HUDNote(text: "Debug builds only. Live uses the real clock and the zip's weather.")
        }
    }

    private func picker(_ title: String, selection: Binding<String>, options: [(label: String, value: String)]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(caps: title)
                .hudText(.label)
                .foregroundStyle(Palette.dimText)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach([(label: "Live", value: "")] + options, id: \.value) { option in
                        let selected = selection.wrappedValue == option.value
                        Button {
                            selection.wrappedValue = option.value
                        } label: {
                            Text(caps: option.label)
                        }
                        .buttonStyle(.hudChip(selected: selected))
                        .accessibilityLabel("\(title) \(option.label)")
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }
        }
    }
}
#endif
