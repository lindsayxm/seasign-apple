import SwiftUI

/// The podcast player above Listen's rows while an episode is loaded: the
/// show and episode, the position (elapsed / length), and Back 15, Play or
/// Pause, Forward 30 and Stop. The lock screen and Control Center have the
/// same controls (`SystemListenNowPlaying`).
struct ListenPlayerPanel: View {
    @Environment(ListenPlayer.self) private var player
    @Environment(\.hudAccent) private var accent

    var body: some View {
        if let episode = player.episode {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: ListenRowText.text(name: episode.show, title: episode.title))
                    .hudText(.rowName)
                    .foregroundStyle(accent)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(Text(verbatim: ListenRowText.accessibility(name: episode.show, title: episode.title)))

                status

                HStack(spacing: 16) {
                    Button {
                        player.skip(by: -ListenPlayer.backInterval)
                    } label: {
                        Text(caps: ListenWords.back15)
                    }
                    .buttonStyle(.hudLink(minWidth: 44))
                    .accessibilityLabel(ListenWords.back15Spoken)
                    .disabled(!canSeek)

                    Button {
                        player.toggle()
                    } label: {
                        Text(caps: player.isPlaying ? ListenWords.pause : ListenWords.play)
                    }
                    .buttonStyle(.hudFilled)
                    .disabled(player.phase == .failed)

                    Button {
                        player.skip(by: ListenPlayer.forwardInterval)
                    } label: {
                        Text(caps: ListenWords.forward30)
                    }
                    .buttonStyle(.hudLink(minWidth: 44))
                    .accessibilityLabel(ListenWords.forward30Spoken)
                    .disabled(!canSeek)

                    Spacer(minLength: 0)

                    Button {
                        player.stop()
                    } label: {
                        Text(caps: ListenWords.stop)
                    }
                    .buttonStyle(.hudLink(minWidth: 44, alignment: .trailing))
                }
                HUDRule(accent: true)
                    .padding(.top, 4)
            }
        }
    }

    @ViewBuilder
    private var status: some View {
        switch player.phase {
        case .failed:
            HUDNote(text: ListenWords.playFailed, warning: true)
        case .loading:
            HUDNote(text: ListenWords.loading)
        case .playing, .paused, .idle:
            Text(verbatim: ListenWords.position(player.elapsed, of: player.duration))
                .hudText(.detail)
                .monospacedDigit()
                .foregroundStyle(Palette.dimText)
                .accessibilityLabel(Text(verbatim: ListenWords.positionSpoken(player.elapsed, of: player.duration)))
        }
    }

    private var canSeek: Bool {
        player.phase == .playing || player.phase == .paused
    }
}
