import SwiftUI

/// The Listen part of Settings (task 250): the links with Remove, a field to
/// paste another, and the explanation of the two kinds (the user's approved
/// wording, `ListenWords`). Behind the subscription like Sites: adding is
/// `SettingsAction.addListenLink` (locked when read-only), Remove is
/// `.removeListenLink` (usable when read-only). At most 20 links are added
/// here; sync can leave more (task 252), listed with Remove and a note.
///
/// Names come from YouTube and from feeds and are shown only verbatim;
/// labels that include one are built as plain `String`s.
struct ListenSettingsSection: View {
    /// Optional, so Settings hosted without Listen (older tests) still draws.
    @Environment(ListenModel.self) private var model: ListenModel?
    @Environment(\.sheetScroll) private var scroll

    @State private var link = ""
    @State private var isChecking = false
    @State private var problem: ListenModel.AddProblem?
    /// The link the remove dialog asks about, as plain values.
    @State private var removing: ListenEntry?
    @FocusState private var focused: Bool

    var body: some View {
        if let model {
            content(model)
        }
    }

    private func content(_ model: ListenModel) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HUDSectionHeader(title: ListenWords.sectionTitle)

            // Every stored link (task 252: sync can leave more than 20),
            // each with Remove; one past the first 20 says it is not in use.
            ForEach(model.allLinks) { entry in
                row(entry, model: model)
            }

            if model.canAdd {
                addForm(model)
                    .settingsAction(.addListenLink)
            } else {
                HUDNote(text: ListenWords.limitReached)
            }

            HUDNote(text: ListenWords.pasteNote)
            HUDNote(text: ListenWords.podcastNote)
            HUDNote(text: ListenWords.youtubeNote)
        }
        .confirmationDialog(
            Text(verbatim: ListenWords.removeTitle),
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            titleVisibility: .visible,
            presenting: removing
        ) { entry in
            Button(role: .destructive) {
                model.remove(id: entry.id)
            } label: {
                Text(verbatim: "Remove " + entry.name)
            }
        } message: { _ in
            Text(verbatim: ListenWords.removeMessage)
        }
    }

    private func row(_ entry: ListenEntry, model: ListenModel) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(caps: entry.name)
                        .hudText(.rowName)
                        .foregroundStyle(Palette.white)
                        .lineLimit(2)
                    Text(caps: Self.kindLabel(entry))
                        .hudText(.detail)
                        .foregroundStyle(Palette.dimText)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Button {
                    removing = entry
                } label: {
                    Text(caps: "Remove")
                }
                .buttonStyle(.hudLink(minWidth: 44, alignment: .trailing))
                .accessibilityLabel("Remove " + entry.name)
                .settingsAction(.removeListenLink)
            }
            if !model.isInUse(entry.id) {
                HUDNote(text: ListenModel.notInUseNote, warning: true)
            } else if let line = Self.statusText(model.status(for: entry.id), title: model.row(for: entry.id)?.title) {
                HUDNote(text: line, warning: model.status(for: entry.id)?.problem != nil)
            }
            HUDRule()
        }
    }

    /// The kind under a link's name.
    static func kindLabel(_ entry: ListenEntry) -> String {
        switch entry.kind {
        case .podcast: ListenWords.kindPodcast
        case .youtubeChannel: ListenWords.kindYouTube
        case .youtubePlaylist: entry.opensInMusic ? ListenWords.kindYouTubeMusic : ListenWords.kindYouTube
        }
    }

    /// How the last read of a link went: not read yet, the server's reason,
    /// or the row's title (the newest video or episode, the playlist's
    /// name); nothing for a link read with no title.
    static func statusText(_ status: ListenState.Status?, title: String?) -> String? {
        guard let status else { return ListenWords.notReadYet }
        if let problem = status.problem { return problem.message }
        return title.flatMap { $0.isEmpty ? nil : $0 }
    }

    private func addForm(_ model: ListenModel) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 0) {
                Text(caps: ListenWords.fieldLabel)
                    .hudText(.label)
                    .foregroundStyle(Palette.dimText)
                    .accessibilityHidden(true)
                TextField("", text: $link, prompt: Text(verbatim: ListenWords.fieldPrompt).foregroundStyle(Palette.rule))
                    .hudField()
                    .frame(minHeight: 44)
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .focused($focused)
                    .onSubmit { add(model) }
                    .accessibilityLabel(ListenWords.fieldLabel)
                HUDRule(accent: true)
            }

            if let problem {
                HUDNote(text: problem.message, warning: true)
            }

            Button {
                add(model)
            } label: {
                Text(caps: isChecking ? ListenWords.checking : ListenWords.addButton)
            }
            .buttonStyle(.hudFilled)
            .disabled(!canAdd)
            .id(Self.addButtonID)
        }
        .padding(.top, 8)
        .onChange(of: link) { problem = nil }
        .onChange(of: focused) { _, isFocused in
            if isFocused { revealAddButton() }
        }
    }

    static let addButtonID = "listen-add-link"

    /// Task 252 (from task 250's live check): with links in the list the
    /// keyboard covered Add link, and the system scrolls only the field
    /// itself into view. Return submits (`onSubmit`); this also brings the
    /// field, its underline and the button to the middle of the screen,
    /// which is above the keyboard on every iPhone, as the lists do
    /// (`DoGetView.reveal`: scrolling to the bottom edge is not reliable,
    /// on iOS 27 that edge is measured under the keyboard).
    private func revealAddButton() {
        guard let scroll else { return }
        Task { @MainActor in
            // Wait for the keyboard to be in place.
            try? await Task.sleep(for: .milliseconds(300))
            guard focused else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                scroll.scrollTo(Self.addButtonID, anchor: .center)
            }
        }
    }

    private var canAdd: Bool {
        !isChecking && !link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func add(_ model: ListenModel) {
        guard canAdd else { return }
        isChecking = true
        problem = nil
        let typed = link
        Task {
            do {
                try await model.add(link: typed)
                link = ""
                focused = false
            } catch let addProblem as ListenModel.AddProblem {
                problem = addProblem
            } catch {
                problem = .unavailable
            }
            isChecking = false
        }
    }
}
