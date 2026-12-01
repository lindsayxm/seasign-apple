import AVFoundation
import Foundation
import MediaPlayer

// The real parts under `ListenPlayer` (task 250): AVPlayer, the audio
// session, the lock screen's now-playing entry and remote commands, and the
// session's notifications. Kept thin: what decides anything is in
// `ListenPlayer` and `ListenSessionRule` and tested there with fakes; the
// unit tests play no audio.
//
// Swift 6: the observers' callbacks may come on any thread. Their closures
// are made in `nonisolated` static functions (the pattern of
// `SystemSpeech.swift`), so they carry no main-actor isolation that would
// trap at run time, and they hop to the main actor before touching the
// player.

/// Which session notifications pause the podcast (pure, tested).
enum ListenSessionRule {
    /// iOS 18: an interruption that began (a call, another app's audio).
    static func event(interruptionType raw: UInt?) -> ListenSessionEvent? {
        guard let raw, let type = AVAudioSession.InterruptionType(rawValue: raw) else { return nil }
        return type == .began ? .interrupted : nil
    }

    /// The output in use went away (headphones pulled out); every other
    /// route change (headphones plugged in, a category change) plays on.
    static func event(routeChangeReason raw: UInt?) -> ListenSessionEvent? {
        guard let raw, let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return nil }
        return reason == .oldDeviceUnavailable ? .routeLost : nil
    }
}

/// `AVPlayer` with one item, reporting time every half second, whether it is
/// making sound, its length, its end and a failure.
@MainActor
final class SystemListenAudioOutput: ListenAudioOutput {
    var onEvent: ((ListenAudioEvent) -> Void)?

    private let player = AVPlayer()
    private var timeToken: Any?
    private var observations: [NSKeyValueObservation] = []
    private var observers: [NSObjectProtocol] = []

    init() {
        // A podcast is spoken audio; no video, no AirPlay video.
        player.allowsExternalPlayback = false
    }

    func load(_ url: URL) {
        unload()
        let item = AVPlayerItem(url: url)
        player.replaceCurrentItem(with: item)
        let sink = Self.sink(self)
        timeToken = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main,
            using: Self.timeHandler(sink)
        )
        observations.append(player.observe(\.timeControlStatus, options: [.new], changeHandler: Self.statusHandler(sink)))
        observations.append(item.observe(\.status, options: [.new], changeHandler: Self.itemHandler(sink)))
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: nil,
            using: Self.notified(sink, .ended)
        ))
        observers.append(center.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: nil,
            using: Self.notified(sink, .failed)
        ))
    }

    func play() { player.play() }
    func pause() { player.pause() }

    func seek(to seconds: Double) {
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600))
    }

    func unload() {
        player.pause()
        if let timeToken { player.removeTimeObserver(timeToken) }
        timeToken = nil
        for observation in observations { observation.invalidate() }
        observations = []
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        player.replaceCurrentItem(with: nil)
    }

    /// Re-reads the player on the main actor, so a late callback reports
    /// the state now and not the one that triggered it.
    fileprivate func report(_ kind: Kind) {
        switch kind {
        case .time:
            let seconds = player.currentTime().seconds
            if seconds.isFinite { onEvent?(.time(seconds)) }
        case .status:
            switch player.timeControlStatus {
            case .playing: onEvent?(.playing(true))
            case .paused: onEvent?(.playing(false))
            default: break
            }
        case .item:
            guard let item = player.currentItem else { return }
            switch item.status {
            case .readyToPlay:
                let seconds = item.duration.seconds
                if seconds.isFinite, seconds > 0 { onEvent?(.duration(seconds)) }
            case .failed:
                onEvent?(.failed)
            default:
                break
            }
        case .ended:
            onEvent?(.ended)
        case .failed:
            onEvent?(.failed)
        }
    }

    fileprivate enum Kind: Sendable { case time, status, item, ended, failed }

    /// A main-actor hop to this output, held weakly.
    fileprivate struct Sink: Sendable {
        weak var output: SystemListenAudioOutput?

        func send(_ kind: Kind) {
            Task { @MainActor [output] in output?.report(kind) }
        }
    }

    private nonisolated static func sink(_ output: SystemListenAudioOutput) -> Sink {
        Sink(output: output)
    }

    private nonisolated static func timeHandler(_ sink: Sink) -> @Sendable (CMTime) -> Void {
        { _ in sink.send(.time) }
    }

    private nonisolated static func statusHandler(_ sink: Sink) -> @Sendable (AVPlayer, NSKeyValueObservedChange<AVPlayer.TimeControlStatus>) -> Void {
        { _, _ in sink.send(.status) }
    }

    private nonisolated static func itemHandler(_ sink: Sink) -> @Sendable (AVPlayerItem, NSKeyValueObservedChange<AVPlayerItem.Status>) -> Void {
        { _, _ in sink.send(.item) }
    }

    private nonisolated static func notified(_ sink: Sink, _ kind: Kind) -> @Sendable (Notification) -> Void {
        { _ in sink.send(kind) }
    }
}

/// The shared audio session in the playback category, spoken audio mode, so
/// a podcast plays with the ring switch on silent and the screen locked
/// (the `audio` background mode, approved by the user on 2026-11-30).
///
/// The calls run on `AudioSessionQueue`, never the main thread: on the main
/// thread `setCategory` and `setActive` logged an "AVAudioSession Hang Risk"
/// runtime issue on every play, resume and stop (task 250's live check).
/// The queue is the one the microphone and the reading aloud use too (task
/// 252), so a stop's deactivation runs after the activation before it, and
/// an activation still queued when the microphone starts runs before the
/// microphone's `setCategory(.record)`, never after it.
@MainActor
final class SystemListenAudioSession: ListenAudioSession {
    private let calls: any AudioSessionCalls

    init(calls: any AudioSessionCalls = SystemAudioSessionCalls()) {
        self.calls = calls
    }

    func activate(_ done: @escaping @MainActor @Sendable (Bool) -> Void) {
        AudioSessionQueue.enqueue(Self.activation(calls, done))
    }

    func deactivate() {
        let calls = calls
        AudioSessionQueue.enqueue { try? calls.setActive(false, options: .notifyOthersOnDeactivation) }
    }

    private nonisolated static func activation(_ calls: any AudioSessionCalls, _ done: @escaping @MainActor @Sendable (Bool) -> Void) -> @Sendable () -> Void {
        {
            var isOn = true
            do {
                try calls.setCategory(.playback, mode: .spokenAudio, options: [])
                try calls.setActive(true, options: [])
            } catch {
                isOn = false
            }
            let answer = isOn
            Task { @MainActor in done(answer) }
        }
    }
}

/// The lock screen and Control Center: the episode's title and show, its
/// position, and play, pause, skip back 15 and skip forward 30.
@MainActor
final class SystemListenNowPlaying: ListenNowPlaying {
    private var targets: [(MPRemoteCommand, Any)] = []

    func attach(_ handler: @escaping @MainActor (ListenRemoteCommand) -> Void) {
        detach()
        let center = MPRemoteCommandCenter.shared()
        center.skipBackwardCommand.preferredIntervals = [NSNumber(value: ListenPlayer.backInterval)]
        center.skipForwardCommand.preferredIntervals = [NSNumber(value: ListenPlayer.forwardInterval)]
        let pairs: [(MPRemoteCommand, ListenRemoteCommand)] = [
            (center.playCommand, .play),
            (center.pauseCommand, .pause),
            (center.togglePlayPauseCommand, .toggle),
            (center.skipBackwardCommand, .skipBack),
            (center.skipForwardCommand, .skipForward),
        ]
        let relay = Relay(handler: handler)
        for (command, value) in pairs {
            command.isEnabled = true
            targets.append((command, command.addTarget(handler: Self.target(relay, value))))
        }
    }

    func show(_ info: ListenNowPlayingInfo) {
        var values: [String: Any] = [
            MPMediaItemPropertyTitle: info.title,
            MPMediaItemPropertyArtist: info.show,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: info.elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: info.isPlaying ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        if let duration = info.duration { values[MPMediaItemPropertyPlaybackDuration] = duration }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = values
    }

    func detach() {
        for (command, token) in targets {
            command.removeTarget(token)
            command.isEnabled = false
        }
        targets = []
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    /// Holds the player's handler for the command callbacks.
    private final class Relay: Sendable {
        let handler: @MainActor (ListenRemoteCommand) -> Void
        init(handler: @escaping @MainActor (ListenRemoteCommand) -> Void) {
            self.handler = handler
        }
    }

    private nonisolated static func target(_ relay: Relay, _ command: ListenRemoteCommand) -> (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus {
        { _ in
            Task { @MainActor in relay.handler(command) }
            return .success
        }
    }
}

/// The session's interruptions, route changes and media-services resets,
/// observed while an episode is loaded.
@MainActor
final class SystemListenSessionEvents: ListenSessionEvents {
    private var observers: [NSObjectProtocol] = []

    func start(_ handler: @escaping @MainActor (ListenSessionEvent) -> Void) {
        stop()
        let session = AVAudioSession.sharedInstance()
        let center = NotificationCenter.default
        let relay = Relay(handler: handler)
        if #available(iOS 27.0, *) {
            observers.append(center.addObserver(
                forName: AVAudioSession.didBecomeInactiveNotification, object: session, queue: nil,
                using: Self.always(relay, .interrupted)
            ))
        } else {
            observers.append(center.addObserver(
                forName: AVAudioSession.interruptionNotification, object: session, queue: nil,
                using: Self.interruption(relay)
            ))
        }
        observers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: session, queue: nil,
            using: Self.routeChange(relay)
        ))
        observers.append(center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: nil,
            using: Self.always(relay, .servicesReset)
        ))
    }

    func stop() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
    }

    private final class Relay: Sendable {
        let handler: @MainActor (ListenSessionEvent) -> Void
        init(handler: @escaping @MainActor (ListenSessionEvent) -> Void) {
            self.handler = handler
        }

        func send(_ event: ListenSessionEvent?) {
            guard let event else { return }
            Task { @MainActor in self.handler(event) }
        }
    }

    private nonisolated static func always(_ relay: Relay, _ event: ListenSessionEvent) -> @Sendable (Notification) -> Void {
        { _ in relay.send(event) }
    }

    private nonisolated static func interruption(_ relay: Relay) -> @Sendable (Notification) -> Void {
        { note in
            relay.send(ListenSessionRule.event(interruptionType: note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt))
        }
    }

    private nonisolated static func routeChange(_ relay: Relay) -> @Sendable (Notification) -> Void {
        { note in
            relay.send(ListenSessionRule.event(routeChangeReason: note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt))
        }
    }
}

extension ListenPlayer {
    /// The app's player over AVPlayer and the system's session and lock
    /// screen. Nothing is created or claimed until the first play.
    static func system() -> ListenPlayer {
        ListenPlayer(
            makeOutput: { SystemListenAudioOutput() },
            session: SystemListenAudioSession(),
            nowPlaying: SystemListenNowPlaying(),
            sessionEvents: SystemListenSessionEvents()
        )
    }
}
