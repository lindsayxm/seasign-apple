#if DEBUG
import Foundation
import SwiftData

extension ListenModel {
    /// Debug-only (`-debugListen YES`): the three starter links with rows as
    /// a refresh would leave them, held in a store in memory (`context`, or
    /// a new one), for screenshots without the network. The titles are
    /// samples, not the shows' real newest episodes. Nothing is fetched and
    /// the user's own store is not touched. `-debugListenProblem YES` marks
    /// the channel as not read just now, and the whole refresh as failed.
    static func sample(now: Date = Date(), context: ModelContext? = nil, showsProblem: Bool = false) throws -> ListenModel {
        let context = try context ?? ModelContext(SeasignSchema.inMemoryContainer())
        var state = ListenState(refreshedAt: now)
        let titles = [
            "Sample episode: what the night sky holds this month",
            "Sample video: a conversation about sleep",
            "hum@n_3l3m3nts",
        ]
        for (index, starter) in StarterContent.listenLinks.enumerated() {
            let link = ListenLink(
                kind: starter.kind, canonical: starter.canonical, opensIn: starter.opensIn,
                name: starter.name, createdAt: now.addingTimeInterval(Double(index))
            )
            context.insert(link)
            let url: String = switch starter.kind {
            case .podcast: "https://example.com/episodes/sample"
            case .youtubeChannel: "https://www.youtube.com/watch?v=aaaaaaaaaaa"
            case .youtubePlaylist: "https://music.youtube.com/playlist?list=" + starter.canonical
            }
            state.rows[link.id] = ListenRow(
                name: starter.name, title: titles[index], url: url,
                audioUrl: starter.kind == .podcast ? "https://example.com/episodes/sample.mp3" : nil,
                durationSeconds: starter.kind == .podcast ? 3525 : nil
            )
            let failed = showsProblem && starter.kind == .youtubeChannel
            state.statuses[link.id] = .init(problem: failed ? .timeout : nil, checkedAt: now)
        }
        state.lastRefreshFailed = showsProblem
        try context.save()
        ListenStore(context: context).setState(state, now: now)
        let model = ListenModel(context: context, now: { now })
        model.isFrozen = true
        return model
    }
}

extension ListenPlayer {
    /// Debug-only (`-debugListenPlayer YES`, with `-debugListen`): the
    /// sample podcast's episode loaded and paused 12 minutes in, on a silent
    /// output: no AVPlayer, no session, no lock-screen entry.
    static func debugSample(model: ListenModel) -> ListenPlayer {
        let output = SilentOutput()
        let player = ListenPlayer(
            makeOutput: { output },
            session: SilentSession(),
            nowPlaying: SilentNowPlaying(),
            sessionEvents: SilentSessionEvents()
        )
        if let podcast = model.links.first(where: { $0.kind == .podcast }),
           case .play(let episode) = model.tap(podcast) {
            player.play(episode)
            output.onEvent?(.playing(true))
            output.onEvent?(.duration(3525))
            output.onEvent?(.time(723))
            player.pause()
        }
        return player
    }

    /// A player that never makes a sound, for `-debugListen` without
    /// `-debugListenPlayer`: rows can be tapped in screenshots safely.
    static func silent() -> ListenPlayer {
        ListenPlayer(
            makeOutput: { SilentOutput() },
            session: SilentSession(),
            nowPlaying: SilentNowPlaying(),
            sessionEvents: SilentSessionEvents()
        )
    }

    private final class SilentOutput: ListenAudioOutput {
        var onEvent: ((ListenAudioEvent) -> Void)?
        func load(_ url: URL) {}
        func play() {}
        func pause() {}
        func seek(to seconds: Double) {}
        func unload() {}
    }

    private final class SilentSession: ListenAudioSession {
        func activate(_ done: @escaping @MainActor @Sendable (Bool) -> Void) { done(true) }
        func deactivate() {}
    }

    private final class SilentNowPlaying: ListenNowPlaying {
        func attach(_ handler: @escaping @MainActor (ListenRemoteCommand) -> Void) {}
        func show(_ info: ListenNowPlayingInfo) {}
        func detach() {}
    }

    private final class SilentSessionEvents: ListenSessionEvents {
        func start(_ handler: @escaping @MainActor (ListenSessionEvent) -> Void) {}
        func stop() {}
    }
}
#endif
