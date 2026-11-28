import StoreKit
import SwiftUI

/// "Finish setting up your account" (task 14, plan "The upgrade flow"): at
/// the top of Settings while a subscriber has no session on this phone
/// (`AccountModel.offersSignIn`). Nothing for anyone else.
struct AccountSetupRow: View {
    @Environment(AccountModel.self) private var account

    var body: some View {
        if account.offersSignIn {
            VStack(alignment: .leading, spacing: 10) {
                HUDSectionHeader(title: AccountWords.finishTitle)
                AccountSetupContent()
            }
            // Signing in is never read-only: it is offered only to a subscriber.
            .environment(\.settingsAccess, .full)
        }
    }
}

/// The sheet offered straight after a purchase: the same content as the row,
/// and Not now, which leaves the row in Settings.
struct AccountSetupSheet: View {
    @Environment(AccountModel.self) private var account

    var body: some View {
        SheetScaffold(title: AccountWords.finishTitle) {
            AccountSetupContent()
            Button {
                account.notNow()
            } label: {
                Text(caps: AccountWords.notNow)
            }
            .buttonStyle(.hudLink)
        }
        .presentationDetents([.medium, .large])
        .onChange(of: account.offersSignIn) { _, offers in
            if !offers { account.notNow() }
        }
    }
}

/// The line, Apple's button and the last note.
private struct AccountSetupContent: View {
    @Environment(AccountModel.self) private var account

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HUDNote(text: AccountWords.setupLine)
            AppleSignInButton {
                Task { await account.signIn() }
            }
            .frame(height: 44)
            .frame(maxWidth: 375)
            .disabled(account.busy != nil)
            .opacity(account.busy == .signingIn ? 0.5 : 1)
            .accessibilityHint(AccountWords.setupLine)
            if account.busy == .signingIn {
                HUDNote(text: AccountWords.signingIn + "…")
            }
            if let note = account.note {
                HUDNote(text: note.text, warning: true)
            }
        }
    }
}

/// The signed-in part of Settings' Subscription section: who is signed in,
/// Sign out and Delete account, and what a deletion said. Usable when
/// Settings is read-only (a lapsed person must be able to leave).
struct AccountSubscriptionRows: View {
    @Environment(AccountModel.self) private var account
    /// Sync (task 237), for the note shown once when the account had no
    /// room for some of this phone's rows. Optional so a view hosted
    /// without it still works.
    @Environment(SyncEngine.self) private var sync: SyncEngine?
    @State private var confirmingDeletion = false
    @State private var managing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if account.isSignedIn {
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
                    if note.offersLinkAgain {
                        Button {
                            Task { await account.linkNow() }
                        } label: {
                            Text(caps: account.busy == .linking ? UpgradeWords.checking : AccountWords.tryAgain)
                        }
                        .buttonStyle(.hudLink)
                        .disabled(account.busy != nil)
                    }
                }
                Button {
                    Task { await account.signOut() }
                } label: {
                    Text(caps: account.busy == .signingOut ? AccountWords.signingOut : AccountWords.signOut)
                }
                .buttonStyle(.hudLink)
                .disabled(account.busy != nil)
                .settingsAction(.signOut)
                Button {
                    confirmingDeletion = true
                } label: {
                    Text(caps: account.busy == .deleting ? AccountWords.deleting : AccountWords.deleteAccount)
                }
                .buttonStyle(.hudLink)
                .disabled(account.busy != nil)
                .settingsAction(.deleteAccount)
            } else if let note = account.note, note.isAboutEndedSession, !account.offersSignIn {
                HUDNote(text: note.text, warning: true)
            }
            if let deletion = account.deletion {
                HUDNote(text: AccountWords.deleted)
                if !deletion.appleAccessRevoked {
                    HUDNote(text: AccountWords.appleAccessStillOn, warning: true)
                }
                if deletion.subscriptionMayRenew {
                    HUDNote(text: AccountWords.subscriptionMayRenew, warning: true)
                    Button {
                        managing = true
                    } label: {
                        Text(caps: UpgradeWords.manageSubscription)
                    }
                    .buttonStyle(.hudLink)
                }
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
        .manageSubscriptionsSheet(isPresented: $managing)
    }
}
