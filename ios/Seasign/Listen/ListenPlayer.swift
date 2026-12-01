import Foundation
import Observation

/// What the audio output tells the player.
enum ListenAudioEvent: Equatable, Sendable {
    /// The position now, in seconds.
    case time(Double)
    /// The item's length became known.
    case duration(Double)
    /// The output started or stopped making sound (AVPlayer pauses itself
    /// when headphones are pulled out, for one).
    case playing(Bool)
    case ended
    case failed
}

/// One audio item at a time (`AVPlayer` in the app, a fake in tests).
@MainActor
protocol ListenAudioOutput: AnyObject {
    var onEvent: ((ListenAudioEvent) -> Void)? { get set }
    func load(_ url: URL)
    func play()
    func pause()
    func seek(to seconds: Double)
    /// Drops the item and every observer.
    func unload()
}

/// The app's audio session as the player uses it.
@MainActor
protocol ListenAudioSession: AnyObject {
    /// The playback category (spoken audio), on. Set on every play: the
    /// voice features leave the shared session in their own state. The
    /// system work runs off the main thread (AVAudioSession reports a hang
    /// risk when it is called there; seen live, task 250) and `done` comes
    /// back on the main actor with whether the session is on.
    func activate(_ done: @escaping @MainActor @Sendable (Bool) -> Void)
    /// Off, other apps told they may resume. Done after any activation
    /// asked before it.
    func deactivate()
}

/// Lock-screen and Control Center controls.
enum ListenRemoteCommand: Equatable, Sendable {
    case play, pause, toggle, skipBack, skipForward
}

/// What the lock screen shows.
struct ListenNowPlayingInfo: Equatable, Sendable {
    var title: String
    var show: String
    var elapsed: Double
    var duration: Double?
    var isPlaying: Bool
}

/// `MPNowPlayingInfoCenter` and `MPRemoteCommandCenter` in the app, a fake in
/// tests. Attached on the first play, detached on stop, so nothing claims
/// the lock screen at launch.
@MainActor
protocol ListenNowPlaying: AnyObject {
    func attach(_ handler: @escaping @MainActor (ListenRemoteCommand) -> Void)
    func show(_ info: ListenNowPlayingInfo)
    func detach()
}

/// Interruptions (a call) and route changes (headphones pulled out) from the
/// audio session, observed only while an episode is loaded.
@MainActor
protocol ListenSessionEvents: AnyObject {
    func start(_ handler: @escaping @MainActor (ListenSessionEvent) -> Void)
    func stop()
}

enum ListenSessionEvent: Equatable, Sendable {
    /// Another app or a call took the audio (the session is no longer active).
    case interrupted
    /// The output in use went away (headphones pulled out).
    case routeLost
    /// The media services restarted: the player must be made again.
    case servicesReset
}

/// The podcast player (task 250): one episode at a time over one audio
/// output, play / pause, skip back 15 and forward 30, a position, stop, and
/// the lock-screen controls.
///
/// It never starts by itself: only `play(_:)`, `resume()` (a row, the
/// player's own button or the lock screen's) start sound. An interruption,
/// a lost route, the microphone or a reading aloud pause it and it stays
/// paused. The output, the session, the now-playing entry and the observers
/// exist only while an episode is loaded.
@MainActor
@Observable
final class ListenPlayer {
    enum Phase: Equatable, Sendable {
        case idle
        case loading
        case playing
        case paused
        case failed
    }

    nonisolated static let backInterval: Double = 15
    nonisolated static let forwardInterval: Double = 30

    private(set) var episode: ListenEpisode?
    private(set) var phase: Phase = .idle
    /// Seconds into the episode.
    private(set) var elapsed: Double = 0
    /// The episode's length: the item's once known, else the feed's.
    private(set) var duration: Double?

    @ObservationIgnored private let makeOutput: @MainActor () -> any ListenAudioOutput
    @ObservationIgnored private let session: any ListenAudioSession
    @ObservationIgnored private let nowPlaying: any ListenNowPlaying
    @ObservationIgnored private let sessionEvents: any ListenSessionEvents
    @ObservationIgnored private var output: (any ListenAudioOutput)?
    @ObservationIgnored private var sessionActive = false
    @ObservationIgnored private var attached = false
    /// Counts activations asked for; an answer for an older one is ignored.
    @ObservationIgnored private var activation = 0

    init(
        makeOutput: @escaping @MainActor () -> any ListenAudioOutput,
        session: any ListenAudioSession,
        nowPlaying: any ListenNowPlaying,
        sessionEvents: any ListenSessionEvents
    ) {
        self.makeOutput = makeOutput
        self.session = session
        self.nowPlaying = nowPlaying
        self.sessionEvents = sessionEvents
    }

    /// Whether this link's episode is the one loaded.
    func isLoaded(_ linkID: UUID) -> Bool {
        episode?.linkID == linkID && phase != .idle
    }

    var isPlaying: Bool { phase == .playing || phase == .loading }

    // MARK: Controls

    /// A row was tapped: the same episode toggles; another one replaces
    /// what is loaded and plays from the start.
    func play(_ next: ListenEpisode) {
        if let episode, episode.audioURL == next.audioURL, phase != .failed, phase != .idle {
            toggle()
            return
        }
        unloadOutput()
        episode = next
        elapsed = 0
        duration = next.durationSeconds.map(Double.init)
        let output = makeOutput()
        output.onEvent = { [weak self] event in self?.handle(event) }
        self.output = output
        attachSystem()
        output.load(next.audioURL)
        phase = .loading
        start()
    }

    func toggle() {
        if isPlaying { pause() } else { resume() }
    }

    func resume() {
        guard episode != nil, output != nil, phase == .paused else { return }
        start()
    }

    func pause() {
        guard phase == .playing || phase == .loading else { return }
        output?.pause()
        phase = .paused
        publish()
    }

    /// Ends the episode: the output, the session, the lock-screen entry and
    /// the observers go.
    func stop() {
        unloadOutput()
        episode = nil
        phase = .idle
        elapsed = 0
        duration = nil
        detachSystem()
    }

    /// Skips by `seconds` (negative: back), held inside the episode.
    func skip(by seconds: Double) {
        guard let output, phase != .idle, phase != .failed else { return }
        var target = max(0, elapsed + seconds)
        if let duration, duration > 0 { target = min(target, duration) }
        elapsed = target
        output.seek(to: target)
        publish()
    }

    /// The microphone or a reading aloud is about to use the audio session
    /// (`ListenAudioHandoff`): pause, and stay paused.
    func yieldToOtherAudio() {
        pause()
    }

    /// The link of the loaded episode was removed.
    func linkRemoved(_ id: UUID) {
        if episode?.linkID == id { stop() }
    }

    // MARK: Events

    func handle(_ command: ListenRemoteCommand) {
        switch command {
        case .play: resume()
        case .pause: pause()
        case .toggle: toggle()
        case .skipBack: skip(by: -Self.backInterval)
        case .skipForward: skip(by: Self.forwardInterval)
        }
    }

    func handle(_ event: ListenSessionEvent) {
        switch event {
        case .interrupted, .routeLost:
            // The output too, even when AVPlayer's own pause already
            // arrived and the phase reads paused.
            if phase == .paused { output?.pause() }
            pause()
        case .servicesReset:
            // The player and the session are no longer usable.
            stop()
        }
    }

    private func handle(_ event: ListenAudioEvent) {
        guard episode != nil else { return }
        switch event {
        case .time(let seconds):
            if seconds.isFinite, seconds >= 0 { elapsed = seconds }
        case .duration(let seconds):
            if seconds.isFinite, seconds > 0 {
                duration = seconds
                publish()
            }
        case .playing(let playing):
            if playing, phase == .loading {
                phase = .playing
                publish()
            } else if playing, phase == .paused {
                // Sound that nobody asked for (the output resuming on its
                // own after an interruption): it never starts by itself.
                output?.pause()
            } else if !playing, phase == .playing {
                // The output stopped on its own (headphones pulled out).
                phase = .paused
                publish()
            }
        case .ended:
            stop()
        case .failed:
            unloadOutput()
            phase = .failed
            detachSystem()
        }
    }

    // MARK: System

    /// Asks for the session, and plays once it is on, unless the episode was
    /// paused, stopped or replaced meanwhile.
    private func start() {
        activation += 1
        let token = activation
        // Counted as on from the ask: a stop deactivates, and the session
        // does that after the activation (one queue, in order).
        sessionActive = true
        if phase == .paused { phase = .playing }
        publish()
        session.activate { [weak self] isOn in self?.activated(isOn, token: token) }
    }

    private func activated(_ isOn: Bool, token: Int) {
        guard token == activation, episode != nil else { return }
        guard isOn else {
            // Without the playback session nothing would be heard.
            unloadOutput()
            phase = .failed
            detachSystem()
            return
        }
        guard phase == .playing || phase == .loading else { return }
        output?.play()
    }

    private func attachSystem() {
        guard !attached else { return }
        attached = true
        nowPlaying.attach { [weak self] command in self?.handle(command) }
        sessionEvents.start { [weak self] event in self?.handle(event) }
    }

    private func detachSystem() {
        if attached {
            attached = false
            nowPlaying.detach()
            sessionEvents.stop()
        }
        if sessionActive {
            sessionActive = false
            session.deactivate()
        }
    }

    private func unloadOutput() {
        output?.onEvent = nil
        output?.unload()
        output = nil
    }

    private func publish() {
        guard attached, let episode else { return }
        nowPlaying.show(ListenNowPlayingInfo(
            title: episode.title,
            show: episode.show,
            elapsed: elapsed,
            duration: duration,
            isPlaying: phase == .playing
        ))
    }
}

/// The voice features (adding an event by voice, task 172) and the podcast
/// share the app's one audio session. The microphone sets it to recording
/// and the reading aloud to spoken playback, and a category change inside
/// the app posts no interruption, so the podcast is paused before either
/// starts (`ListenPausingListener`, `ListenPausingSpeaker`) and stays paused.
@MainActor
enum ListenAudioHandoff {
    /// The app's player, set at launch (`SeasignApp`).
    static weak var player: ListenPlayer?

    static func otherAudioWillStart() {
        player?.yieldToOtherAudio()
    }
}

/// A speech listener that pauses the podcast before the microphone starts.
@MainActor
final class ListenPausingListener: SpeechListening {
    private let inner: any SpeechListening
    private let beforeAudio: @MainActor () -> Void

    init(_ inner: any SpeechListening, beforeAudio: @escaping @MainActor () -> Void = { ListenAudioHandoff.otherAudioWillStart() }) {
        self.inner = inner
        self.beforeAudio = beforeAudio
    }

    func availability() -> SpeechAvailability { inner.availability() }
    func requestPermission() async -> SpeechAvailability { await inner.requestPermission() }
    func start(contextualStrings: [String]) async throws -> AsyncStream<SpeechEvent> {
        // Paused first, so a podcast activation still queued answers into a
        // paused player and is ignored; the microphone's session is queued
        // behind it (`AudioSessionQueue`, task 252).
        beforeAudio()
        return try await inner.start(contextualStrings: contextualStrings)
    }
    func finish() { inner.finish() }
    func stop() { inner.stop() }
}

/// A speaker that pauses the podcast before reading aloud.
@MainActor
final class ListenPausingSpeaker: SpeechSpeaking {
    private let inner: any SpeechSpeaking
    private let beforeAudio: @MainActor () -> Void

    init(_ inner: any SpeechSpeaking, beforeAudio: @escaping @MainActor () -> Void = { ListenAudioHandoff.otherAudioWillStart() }) {
        self.inner = inner
        self.beforeAudio = beforeAudio
    }

    func speak(_ text: String, voiceIdentifier: String?) async -> SpeakOutcome {
        beforeAudio()
        return await inner.speak(text, voiceIdentifier: voiceIdentifier)
    }
    func stop() { inner.stop() }
}
