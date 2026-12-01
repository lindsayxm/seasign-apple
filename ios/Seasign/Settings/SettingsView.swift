import SwiftUI

/// Settings: the zip code the Today scene follows (`ZipCodeSection`), the HUD colour
/// (`HUDColourSettingsSection`), Google Calendar (`GoogleSettingsSection`), the calendar links (`CalendarSettingsSection`), the followed sites (`SitesSettingsSection`), the Listen links (`ListenSettingsSection`),
/// AI search (`AISettingsSection`), the read-aloud voice (`VoiceSettingsSection`)
/// and the account (`AccountSettingsSection`: Sign in with Apple, or the
/// signed-in rows).
/// Drawn in the HUD's look (design v12): `SheetScaffold` and `HUDForm`.
///
/// Since task 257 the app is free: every section is open, with no
/// read-only mode. Since task 260 an account is needed to see it at all:
/// it is built only by `SettingsCover` (it is private to this file), which
/// shows it only while a session is present.
private struct SettingsView: View {
    var body: some View {
        SheetScaffold(title: "Settings") {
            ZipCodeSection()
            HUDColourSettingsSection()
            GoogleSettingsSection()
            CalendarSettingsSection()
            SitesSettingsSection()
            ListenSettingsSection()
                #if DEBUG
                .debugScrollsIntoView(when: "listen")
                #endif
            AISettingsSection()
                #if DEBUG
                .debugScrollsIntoView(when: "ai")
                #endif
            VoiceSettingsSection()
            AccountSettingsSection()
                #if DEBUG
                .debugScrollsIntoView(when: "account")
                #endif
            #if DEBUG
            DebugSceneSection()
            #endif
        }
    }
}

/// What every way into Settings opens (task 260): the settings button, the
/// calendar prompt and "Follow sites" on Today, the zip prompt while signed
/// in, the day screen's Open Settings and `-debugOpenSettings`; and the
/// first-open prompt (`origin: .firstOpen`). What shows follows the session
/// as it is now (`SettingsGate.screen`), not as it was when the cover
/// opened: a sign-in turns the prompt into Settings in place (or closes the
/// first-open prompt), and a sign-out, a 401 or a deletion turns Settings
/// into the prompt at once, so no control stays on screen without a session.
/// The Keychain is read again as the cover appears.
struct SettingsCover: View {
    var origin: SettingsGate.Origin = .wayIntoSettings

    @Environment(AccountModel.self) private var account
    /// Where "first open is done" is kept (`FirstOpenPrompt`).
    @Environment(\.firstOpenPromptDefaults) private var firstOpen
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let screen = SettingsGate.screen(origin: origin, session: account.sessionStatus)
        Group {
            switch screen {
            case .settings:
                SettingsView()
                    // Signed in on this phone: signing out later never
                    // brings the first-open prompt back.
                    .onAppear { FirstOpenPrompt.markDone(firstOpen.value) }
            case .prompt(let kind):
                AccountPromptView(kind: kind) { dismiss() }
                    // Answered (Not now, the close mark, a sign-in): the
                    // first-open prompt is not shown again. Any sign-in
                    // prompt counts, so one declined from the settings button
                    // is not followed by the first-open one.
                    .onDisappear {
                        if kind != .unreadable { FirstOpenPrompt.markDone(firstOpen.value) }
                    }
            case .close:
                // The first-open prompt after a sign-in: it closes.
                Palette.hudPlate.ignoresSafeArea()
            }
        }
        .onAppear {
            account.refreshSession()
            // Already signed in when the first-open prompt came up.
            if SettingsGate.screen(origin: origin, session: account.sessionStatus) == .close { dismiss() }
        }
        .onChange(of: screen) { _, now in
            if now == .close { dismiss() }
        }
    }
}

#if DEBUG
extension View {
    /// Debug-only: marks a section that `-debugSettingsSection <name>`
    /// scrolls to when Settings opens (`SheetScaffold`), for screenshots
    /// taken with launch arguments alone.
    func debugScrollsIntoView(when name: String) -> some View {
        id("debugSettingsSection." + name)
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
