import SwiftUI

/// Task 260 (`plans/2026-12-01-free-app-own-ai-key.md`, "Added later on
/// 2026-12-01"): an account is needed before changing settings. Pure: the
/// session in, what opens out.
///
/// Every way into Settings opens `SettingsCover`, which shows Settings only
/// while a session is present; with no session it shows the sign-in prompt
/// (`AccountPromptView`), and while the Keychain cannot be read a note and
/// Try again, never Settings and never Apple's sheet. The zip code stays free:
/// the zip prompt on Today opens the zip code alone (`ZipCodeSheet`) for
/// anyone without a session, and so does the prompt's "Change zip code".
enum SettingsGate {
    /// What a way into Settings shows now.
    enum Decision: Equatable, Sendable {
        /// Settings, everything usable.
        case settings
        /// No session: the sign-in prompt.
        case signIn
        /// The Keychain cannot be read now: the person may be signed in, so
        /// nothing is offered and nothing opens until it can be read.
        case unreadable
    }

    static func decision(for session: SessionStatus) -> Decision {
        switch session {
        case .present: .settings
        case .absent: .signIn
        case .unknown: .unreadable
        }
    }

    /// Where a tap on a way into Settings goes.
    enum Route: Equatable, Sendable {
        /// `SettingsCover`: Settings or the prompt, by the session.
        case cover
        /// The zip code alone (free).
        case zipSheet
    }

    /// The zip prompt opens Settings with a session and the zip code alone
    /// otherwise (as before 2026-12-01, with the session in place of the
    /// subscription); every other way in opens the cover, which decides.
    static func route(_ entry: SettingsEntry, session: SessionStatus) -> Route {
        switch entry {
        case .zipPrompt: session == .present ? .cover : .zipSheet
        default: .cover
        }
    }

    /// Why the cover is up: a way into Settings, or the prompt on first open.
    enum Origin: Equatable, Sendable {
        case wayIntoSettings
        case firstOpen
    }

    /// What the cover shows. A first-open prompt never turns into Settings:
    /// once a session is present it closes (`close`).
    enum Screen: Equatable, Sendable {
        case settings
        case prompt(PromptKind)
        case close
    }

    enum PromptKind: Equatable, Sendable {
        /// From a way into Settings, no session.
        case locked
        /// On first open, no session.
        case firstOpen
        /// The Keychain cannot be read now.
        case unreadable
    }

    static func screen(origin: Origin, session: SessionStatus) -> Screen {
        switch (decision(for: session), origin) {
        case (.settings, .wayIntoSettings): .settings
        case (.settings, .firstOpen): .close
        case (.signIn, .wayIntoSettings): .prompt(.locked)
        case (.signIn, .firstOpen): .prompt(.firstOpen)
        case (.unreadable, _): .prompt(.unreadable)
        }
    }
}

/// Every way into Settings (task 260), so a test can go over all of them.
/// Listen and Lists have none (their notes only say "in Settings").
enum SettingsEntry: CaseIterable, Sendable {
    /// The settings button in Today's top row.
    case settingsButton
    /// "Add your calendar... ↑" in Today's events box.
    case calendarPrompt
    /// "Follow sites in Settings to see headlines here /" on Today's plate.
    case followSitesPrompt
    /// "Set your zip code" in the events box (no zip saved).
    case zipPrompt
    /// The day screen's "Open Settings" (adding an event that needs Google).
    case dayOpenSettings
    /// `-debugOpenSettings YES` (Debug builds).
    case debugOpenSettings
}

/// The prompt to create an account on first open (task 260): once per
/// install, only when the Keychain says no session is stored, never while
/// another cover or sheet is up and never in the background. Done once the
/// person has answered it (Not now, the close mark, or a sign-in), or once a
/// session has been seen on this phone, so signing out later never brings
/// it back. Kept in `UserDefaults`, as `LegacyLLMKey` keeps its flag; a
/// person who updates from an earlier build has no flag, so sees it once.
enum FirstOpenPrompt {
    static let doneKey = "accountPromptDone"

    static func isDone(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: doneKey)
    }

    static func markDone(_ defaults: UserDefaults = .standard) {
        guard !isDone(defaults) else { return }
        defaults.set(true, forKey: doneKey)
    }

    /// Where the flag is kept: the app's `UserDefaults`; tests put their own
    /// in the environment (`\.firstOpenPromptDefaults`).
    struct Defaults: @unchecked Sendable {
        let value: UserDefaults
        static let standard = Defaults(value: .standard)
    }

    /// Whether to show it now. `coverOpen`: any cover or sheet over Today;
    /// `todayShowing`: Today is the page on screen.
    static func shows(session: SessionStatus, done: Bool, coverOpen: Bool, appActive: Bool, todayShowing: Bool) -> Bool {
        session == .absent && !done && !coverOpen && appActive && todayShowing
    }
}

extension EnvironmentValues {
    /// Where the first-open prompt's flag is kept (`FirstOpenPrompt`).
    @Entry var firstOpenPromptDefaults: FirstOpenPrompt.Defaults = .standard
}

/// Every string the prompt and the zip code sheet show (task 260), marked
/// as in the task's notes.
enum AccountPromptWords {
    /// Reused: the Account section's title (approved, task 257).
    static let title = AccountWords.sectionTitle
    /// New, for approval: the first-open prompt's headline.
    static let firstOpenHeadline = "Create your Seasign account."
    /// Reused: the user's own line from the 2026-11-24 gate.
    static let lockedHeadline = "You need an account to update settings."
    /// New, for approval: what an account gives.
    static let whatItKeeps = "Your account keeps your settings, calendars, sites and lists on all your devices."
    /// New, for approval: under the first-open prompt's line.
    static let later = "You can create it later from Settings."
    /// New, for approval: the Keychain cannot be read now.
    static let unreadableHeadline = "Your sign-in can't be read on this iPhone right now."
    /// New, for approval: modelled on the approved line for the key.
    static let unreadableHint = "If it has just restarted, unlock it and try again."
    /// The user's own words (2026-12-01).
    static let notNow = "Not now"
    /// Reused (approved 2026-11-30).
    static let changeZip = "Change zip code"
    /// Reused (approved 2026-11-30): the zip code sheet's title.
    static let zipTitle = "Zip code"
    /// Reused.
    static let tryAgain = AccountWords.tryAgain
}

/// The sign-in prompt (task 260), in the HUD's look: the headline, what an
/// account keeps, the account's notes (a deletion, an ended session),
/// Apple's button with the same action as Settings' Account section
/// (`AccountModel.signIn`, which runs sync's owner check before the first
/// cycle), and Not now. The locked variant also offers the zip code, which
/// is free. While the Keychain cannot be read it shows a note and Try again,
/// and no Apple button.
struct AccountPromptView: View {
    let kind: SettingsGate.PromptKind
    /// Not now: closes the cover.
    var close: () -> Void

    @Environment(AccountModel.self) private var account
    @State private var changingZip = false

    var body: some View {
        SheetScaffold(title: AccountPromptWords.title) {
            switch kind {
            case .firstOpen, .locked:
                Text(verbatim: kind == .firstOpen ? AccountPromptWords.firstOpenHeadline : AccountPromptWords.lockedHeadline)
                    .hudText(.itemTitle)
                    .foregroundStyle(Palette.white)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                HUDNote(text: AccountPromptWords.whatItKeeps)
                if kind == .firstOpen {
                    HUDNote(text: AccountPromptWords.later)
                }
                // What a deletion or an ended session said: Settings is gone
                // the moment the session goes, so the notes show here.
                AccountSignedOutNotes()
                AccountSignInContent(line: nil)
            case .unreadable:
                Text(verbatim: AccountPromptWords.unreadableHeadline)
                    .hudText(.itemTitle)
                    .foregroundStyle(Palette.white)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                HUDNote(text: AccountPromptWords.unreadableHint)
                Button {
                    // Read again: a session found opens Settings in place
                    // (`SettingsCover`); none found shows the sign-in prompt.
                    account.refreshSession()
                } label: {
                    Text(caps: AccountPromptWords.tryAgain)
                }
                .buttonStyle(.hudFilled)
            }

            HUDRule()

            VStack(alignment: .leading, spacing: 4) {
                if kind != .firstOpen {
                    link(AccountPromptWords.changeZip) { changingZip = true }
                }
                link(AccountPromptWords.notNow) { close() }
            }
        }
        .sheet(isPresented: $changingZip) {
            ZipCodeSheet()
        }
    }

    private func link(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(caps: title)
        }
        .buttonStyle(.hudLink)
    }
}

/// The zip code alone, from the zip prompt on Today and the prompt's
/// "Change zip code": free, no account needed. The same section and save
/// path as Settings (`ZipCodeSection`).
struct ZipCodeSheet: View {
    var body: some View {
        SheetScaffold(title: AccountPromptWords.zipTitle) {
            ZipCodeSection(showsHeader: false)
        }
        .presentationDetents([.medium, .large])
    }
}
