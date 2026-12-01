import SwiftUI

/// The Account section of Settings (task 257: accounts are free). Signed
/// out: the line, Sign in with Apple and the last note
/// (`AccountModel.offersSignIn`). Signed in: who is signed in, sync's notes,
/// Sign out and Delete account. What a deletion said shows first. With
/// nothing to show (the Keychain cannot be read now) not even the header
/// shows. Since task 260 Settings is on screen only while signed in
/// (`SettingsCover`): when the session goes, the cover shows the sign-in
/// prompt at once, with the same notes and button.
struct AccountSettingsSection: View {
    @Environment(AccountModel.self) private var account
    /// Sync (task 237), for the note shown once when the account had no
    /// room for some of this phone's rows. Optional so a view hosted
    /// without it still works.
    @Environment(SyncEngine.self) private var sync: SyncEngine?
    @State private var confirmingDeletion = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // No header alone: while the Keychain cannot be read there may be
            // nothing under it (`AccountModel.sectionHasContent`).
            if account.sectionHasContent {
                HUDSectionHeader(title: AccountWords.sectionTitle)
            }
            // What a deletion said comes first: then the offer to sign in
            // again (task 257).
            AccountSignedOutNotes()
            if account.isSignedIn {
                signedInRows
            } else if account.offersSignIn {
                AccountSignInContent()
            }
        }
        .onAppear {
            account.refreshSession()
            #if DEBUG
            if account.debugShowsDeletionConfirmation, account.isSignedIn { confirmingDeletion = true }
            #endif
        }
        // An alert, as for AI search's confirmation: on iOS 26 a
        // confirmation dialog shows as a popover with no visible way to say no.
        .alert(Text(verbatim: AccountWords.confirmTitle), isPresented: $confirmingDeletion) {
            Button(role: .destructive) {
                Task { await account.deleteAccount() }
            } label: {
                Text(verbatim: AccountWords.confirmDelete)
            }
            Button(role: .cancel) {
                // Nothing is deleted and Apple is not asked.
            } label: {
                Text(verbatim: AccountWords.confirmCancel)
            }
        } message: {
            Text(verbatim: AccountWords.confirmMessage)
        }
    }

    @ViewBuilder
    private var signedInRows: some View {
        HUDNote(text: AccountWords.signedIn)
        if let sync, let table = sync.limitNote {
            HUDNote(text: SyncWords.limitNote(table), warning: true)
            Button {
                sync.dismissLimitNote()
            } label: {
                Text(caps: SyncWords.ok)
            }
            .buttonStyle(.hudLink)
        }
        if let sync {
            ForEach(SyncTable.cycleOrder.filter { sync.heldTooLong[$0] != nil }, id: \.self) { table in
                HUDNote(text: SyncWords.tooLong(table, sync.heldTooLong[table] ?? 0), warning: true)
            }
        }
        if let note = account.note {
            HUDNote(text: note.text, warning: true)
        }
        Button {
            Task { await account.signOut() }
        } label: {
            Text(caps: account.busy == .signingOut ? AccountWords.signingOut : AccountWords.signOut)
        }
        .buttonStyle(.hudLink)
        .disabled(account.busy != nil)
        Button {
            confirmingDeletion = true
        } label: {
            Text(caps: account.busy == .deleting ? AccountWords.deleting : AccountWords.deleteAccount)
        }
        .buttonStyle(.hudLink)
        .disabled(account.busy != nil)
    }
}

/// What a deletion said, and the note about an ended session once signed
/// out: in Settings' Account section and on the sign-in prompt (task 260),
/// where they show once Settings has closed.
struct AccountSignedOutNotes: View {
    @Environment(AccountModel.self) private var account

    var body: some View {
        if let deletion = account.deletion {
            HUDNote(text: AccountWords.deleted)
            if !deletion.appleAccessRevoked {
                HUDNote(text: AccountWords.appleAccessStillOn, warning: true)
            }
        }
        if !account.isSignedIn, let note = account.note, note.isAboutEndedSession {
            HUDNote(text: note.text, warning: true)
        }
    }
}

/// The line, Apple's button and the last note, for anyone not signed in:
/// in Settings' Account section, and on the sign-in prompt (task 260) with
/// the prompt's own lines above it (`line` nil). One action for both:
/// `AccountModel.signIn`.
struct AccountSignInContent: View {
    var line: String? = AccountWords.setupLine

    @Environment(AccountModel.self) private var account

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let line {
                HUDNote(text: line)
            }
            AppleSignInButton {
                Task { await account.signIn() }
            }
            .frame(height: 44)
            .frame(maxWidth: 375)
            .disabled(account.busy != nil)
            .opacity(account.busy == .signingIn ? 0.5 : 1)
            .accessibilityHint(line ?? AccountPromptWords.whatItKeeps)
            if account.busy == .signingIn {
                HUDNote(text: AccountWords.signingIn + "…")
            }
            if let note = account.note, !note.isAboutEndedSession {
                HUDNote(text: note.text, warning: true)
            }
        }
    }
}
