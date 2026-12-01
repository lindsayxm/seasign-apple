import SwiftUI

/// The AI search part of Settings: the Use My List / Let AI Search pill, the
/// line that interests go to Anthropic, the interests, Search now, and what
/// the last search found or what went wrong with it. Since task 230 there is
/// no key, provider or cap here: AI search runs on Seasign's own Claude key,
/// one search a day, counted by the server.
///
/// The first time the pill is moved to Let AI Search the person confirms
/// once that their interests go to Anthropic (`AISharingNotice`); declining
/// leaves it on Use My List.
struct AISettingsSection: View {
    @Environment(AISearchModel.self) private var model
    /// The gate, for the 5.99 plan's line and ADD AI SEARCH (task 229). It
    /// decides only what is shown to a 2.99 subscriber; whether AI search
    /// runs is `model`'s (`AIRule`).
    @Environment(UpgradeModel.self) private var gate
    /// For the note that the interests are too long to sync (task 247).
    @Environment(SyncEngine.self) private var sync: SyncEngine?

    @State private var interestsDraft = ""
    @State private var confirming = false
    @FocusState private var focus: Field?

    private enum Field {
        case interests
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HUDSectionHeader(title: "AI search")

            PillToggle(
                label: "AI search",
                left: "Use My List",
                right: "Let AI Search",
                // Use My List while AI search cannot be in effect, whatever is stored.
                isRight: model.shownMode == .aiSearch
            ) { right in
                // Interests typed with the keyboard still up count.
                commitInterests()
                // The confirmation only when AI search could turn on right
                // after it: not with no interest (task 238).
                if right, model.asksConfirmationToTurnOn {
                    confirming = true
                } else {
                    model.setMode(right ? .aiSearch : .myList)
                }
            }

            if let upsell = gate.aiPlanUpsell {
                // A 2.99 subscriber: the 5.99 plan's line with its own price,
                // in place of the rule's priceless message.
                AIPlanUpsellView(upsell: upsell)
            } else if let reason = model.precondition.message {
                note(reason, warning: model.shownMode == .myList)
            } else if let confirmHere = model.confirmHereLine {
                // Let AI Search came from another phone; this one has not
                // confirmed (task 254). Text only.
                note(confirmHere, warning: model.shownMode == .myList)
            }
            note("With Let AI Search enabled, articles are added to your feed based on your interests. This helps find information on new or emerging topics not yet on your radar.")
            note(AISharingNotice.line)

            interestsField
            searchNowRow

            if let problem = model.problem {
                HUDNote(text: problem.message, warning: true)
                if let next = model.nextSearchLine {
                    HUDNote(text: next, warning: true)
                }
            } else if let result = model.resultLine {
                note(result)
            }

            note("AI search runs once a day.")
        }
        .onAppear {
            interestsDraft = model.interestsText
            // A Keychain that could not be read before may be readable now.
            model.refreshSessionStatus()
            #if DEBUG
            if model.debugShowsConfirmation { confirming = true }
            #endif
        }
        .onDisappear {
            commitInterests()
        }
        .onChange(of: focus) { previous, _ in
            if previous == .interests { commitInterests() }
        }
        .onChange(of: model.interestsText) { previous, current in
            // Interests sync took from the account (task 247) replace the
            // draft when it held what was stored, so leaving Settings never
            // writes the older text back over them. A draft the person is
            // changing stays theirs.
            if interestsDraft == previous { interestsDraft = current }
        }
        .onChange(of: interestsDraft) { _, draft in
            // Kept as typed while there is at least one interest, so the pill
            // and Search now see it at once. An empty field (cleared to
            // retype) is committed only when editing ends, so AI search is
            // not switched off halfway through.
            if !InterestList.parse(draft).interests.isEmpty { commitInterests() }
        }
        // An alert, not a confirmation dialog: on iOS 26 a dialog shows as a
        // popover with no visible way to say no.
        .alert(
            Text(verbatim: AISharingNotice.title),
            isPresented: $confirming
        ) {
            Button {
                model.confirmSharing()
            } label: {
                Text(verbatim: AISharingNotice.confirm)
            }
            Button(role: .cancel) {
                // Nothing is stored: the pill stays on Use My List and the
                // question is asked again next time.
            } label: {
                Text(verbatim: AISharingNotice.decline)
            }
        } message: {
            Text(verbatim: AISharingNotice.message)
        }
    }

    // MARK: Interests

    private var interestsField: some View {
        let parsed = InterestList.parse(interestsDraft)
        return VStack(alignment: .leading, spacing: 6) {
            label("Interests, separated by commas")
            TextField(
                "",
                text: $interestsDraft,
                prompt: Text(verbatim: "New Tech, Scientific Breakthroughs").foregroundStyle(Palette.rule),
                axis: .vertical
            )
            .hudField()
            .lineLimit(1...6)
            .textInputAutocapitalization(.never)
            .submitLabel(.done)
            .focused($focus, equals: .interests)
            .onSubmit { commitInterests() }
            .frame(minHeight: 44)
            .accessibilityLabel("Interests, separated by commas")
            HUDRule(accent: true)
            if let trimmed = parsed.trim.message {
                note(trimmed, warning: true)
            } else if !parsed.interests.isEmpty {
                note(parsed.interests.count == 1 ? "1 interest" : "\(parsed.interests.count) interests")
            }
            if sync?.interestsTooLong == true {
                note(SyncWords.interestsTooLong, warning: true)
            }
        }
    }

    private func commitInterests() {
        model.setInterests(interestsDraft)
    }

    private var searchNowRow: some View {
        Button {
            commitInterests()
            Task { await model.searchNow() }
        } label: {
            Text(caps: model.isSearching ? "Searching" : model.isCheckingSubscription ? "Checking" : "Search now")
        }
        .buttonStyle(.hudLink)
        .disabled(!model.canSearchNow)
        .accessibilityHint("Runs today's AI search now, or shows its results if it has run.")
    }

    // MARK: Parts

    private func label(_ text: String) -> some View {
        Text(caps: text)
            .hudText(.label)
            .foregroundStyle(Palette.dimText)
            .accessibilityHidden(true)
    }

    private func note(_ text: String, warning: Bool = false) -> some View {
        HUDNote(text: text, warning: warning)
    }
}
