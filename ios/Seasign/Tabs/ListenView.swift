import SwiftUI

/// LISTEN, the fourth main page (design v12; task 250, plan
/// `plans/2026-11-30-listen.md`): one text row per link, "name - title"
/// (the newest video, the playlist's name, the newest episode), in the order
/// the links were added, with thin rules between, like Saved's rows. The
/// cached rows show at once; the rows are read again when Listen appears
/// (and at launch and on return to the foreground, `MainTabsView`), at most
/// every 30 minutes (`ListenRefreshRule`).
///
/// A YouTube row opens its address (the YouTube or YouTube Music app takes
/// its universal links; otherwise the browser). A podcast row plays its
/// newest episode here (`ListenPlayer`); the player sits above the rows
/// while an episode is loaded. Links are added and removed in Settings ›
/// Listen. Text from YouTube and from feeds is shown only verbatim.
struct ListenView: View {
    @Environment(ListenModel.self) private var model
    @Environment(ListenPlayer.self) private var player
    @Environment(\.hudAccent) private var accent
    @Environment(\.openURL) private var openURL

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                Text(caps: ListenWords.sectionTitle)
                    .hudText(.title)
                    .foregroundStyle(accent)
                    .frame(minHeight: 44)
                    .accessibilityAddTraits(.isHeader)

                if model.state.lastRefreshFailed, !model.links.isEmpty {
                    HUDNote(text: ListenWords.refreshFailed, warning: true)
                        .padding(.top, 12)
                }

                if player.episode != nil {
                    ListenPlayerPanel()
                        .padding(.top, 16)
                }

                if model.links.isEmpty {
                    HUDNote(text: ListenWords.empty)
                        .padding(.top, 36)
                } else {
                    ForEach(Array(model.links.enumerated()), id: \.element.id) { index, entry in
                        row(entry, isLast: index == model.links.count - 1)
                    }
                    .padding(.top, 20)
                }
            }
            // Saved's header row: 20 in from the sides, 8 under the status bar.
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 40)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Palette.hudPlate.ignoresSafeArea())
        .statusBarCover(Palette.hudPlate)
        .preferredColorScheme(.dark)
        .task { await model.refresh() }
    }

    private func row(_ entry: ListenEntry, isLast: Bool) -> some View {
        let row = model.row(for: entry.id)
        let tap = model.tap(entry)
        let loaded = player.isLoaded(entry.id)
        let problem = model.status(for: entry.id)?.problem
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                act(tap)
            } label: {
                Text(verbatim: ListenRowText.text(name: entry.name, title: row?.title))
                    .hudText(.itemTitle)
                    .lineSpacing(4)
                    .foregroundStyle(loaded ? accent : Palette.white)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(tap == .nothing)
            .accessibilityLabel(Text(verbatim: ListenRowText.accessibility(name: entry.name, title: row?.title)))
            .accessibilityHint(Text(verbatim: hint(tap, loaded: loaded)))

            if problem != nil {
                HUDNote(text: ListenWords.rowFailed)
                    .padding(.top, 4)
            }

            if !isLast {
                HUDRule()
                    .padding(.top, 14)
                    .padding(.bottom, 14)
            }
        }
    }

    private func act(_ tap: ListenTap) {
        switch tap {
        case .play(let episode):
            player.play(episode)
        case .open(let url, _):
            openURL(url)
        case .nothing:
            break
        }
    }

    private func hint(_ tap: ListenTap, loaded: Bool) -> String {
        ListenHint.text(tap, loaded: loaded, playing: player.isPlaying)
    }
}

/// The VoiceOver hint of a row: whether it plays here or opens YouTube.
enum ListenHint {
    static func text(_ tap: ListenTap, loaded: Bool, playing: Bool) -> String {
        switch tap {
        case .play:
            guard loaded else { return ListenWords.hintPlays }
            return playing ? ListenWords.hintPauses : ListenWords.hintResumes
        case .open(_, .youtube): return ListenWords.hintYouTube
        case .open(_, .youtubeMusic): return ListenWords.hintYouTubeMusic
        case .open(_, .page): return ListenWords.hintPage
        case .nothing: return ListenWords.hintNothing
        }
    }
}
