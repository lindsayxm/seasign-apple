import Foundation
import Testing

@testable import Seasign

// Task 250: the podcast player over fakes. No AVPlayer, no audio session,
// no lock screen: nothing here makes a sound.

@MainActor
final class FakeAudioOutput: ListenAudioOutput {
    var onEvent: ((ListenAudioEvent) -> Void)?
    var calls: [String] = []
    func load(_ url: URL) { calls.append("load " + url.absoluteString) }
    func play() { calls.append("play") }
    func pause() { calls.append("pause") }
    func seek(to seconds: Double) { calls.append("seek \(Int(seconds))") }
    func unload() { calls.append("unload") }
}

/// Answers an activation at once, unless `holds`: then the answer waits for
/// `answer(_:)`, as the real session's does while it works off the main
/// thread.
@MainActor
final class FakeAudioSession: ListenAudioSession {
    var calls: [String] = []
    var fails = false
    var holds = false
    private var waiting: [@MainActor @Sendable (Bool) -> Void] = []
    func activate(_ done: @escaping @MainActor @Sendable (Bool) -> Void) {
        calls.append("activate")
        if holds { waiting.append(done) } else { done(!fails) }
    }
    func deactivate() { calls.append("deactivate") }
    /// Answers the oldest activation still waiting.
    func answer(_ isOn: Bool = true) {
        guard !waiting.isEmpty else { return }
        waiting.removeFirst()(isOn)
    }
}

@MainActor
final class FakeNowPlaying: ListenNowPlaying {
    var handler: (@MainActor (ListenRemoteCommand) -> Void)?
    var shown: [ListenNowPlayingInfo] = []
    var attaches = 0
    var detaches = 0
    func attach(_ handler: @escaping @MainActor (ListenRemoteCommand) -> Void) {
        attaches += 1
        self.handler = handler
    }
    func show(_ info: ListenNowPlayingInfo) { shown.append(info) }
    func detach() {
        detaches += 1
        handler = nil
    }
}

@MainActor
final class FakeSessionEvents: ListenSessionEvents {
    var handler: (@MainActor (ListenSessionEvent) -> Void)?
    var starts = 0
    var stops = 0
    func start(_ handler: @escaping @MainActor (ListenSessionEvent) -> Void) {
        starts += 1
        self.handler = handler
    }
    func stop() {
        stops += 1
        handler = nil
    }
}

@MainActor
final class PauseProbeListener: SpeechListening {
    var log: [String] = []
    func availability() -> SpeechAvailability { .ready }
    func requestPermission() async -> SpeechAvailability { .ready }
    func start(contextualStrings: [String]) throws -> AsyncStream<SpeechEvent> {
        log.append("start")
        return AsyncStream { $0.finish() }
    }
    func finish() {}
    func stop() {}
}

@MainActor
final class PauseProbeSpeaker: SpeechSpeaking {
    var log: [String] = []
    func speak(_ text: String, voiceIdentifier: String?) async -> SpeakOutcome {
        log.append("speak")
        return .finished
    }
    func stop() {}
}

@Suite @MainActor struct ListenPlayerTests {
    private let outputs = Box<[FakeAudioOutput]>([])
    private let session = FakeAudioSession()
    private let nowPlaying = FakeNowPlaying()
    private let events = FakeSessionEvents()

    final class Box<T> {
        var value: T
        init(_ value: T) { self.value = value }
    }

    private func player() -> ListenPlayer {
        let outputs = outputs
        return ListenPlayer(
            makeOutput: {
                let output = FakeAudioOutput()
                outputs.value.append(output)
                return output
            },
            session: session,
            nowPlaying: nowPlaying,
            sessionEvents: events
        )
    }

    private func episode(_ name: String = "a", duration: Int? = 600) -> ListenEpisode {
        ListenEpisode(
            linkID: ListenLink.id(canonical: "https://feeds.example.com/" + name),
            show: "Show " + name, title: "Episode " + name,
            audioURL: URL(string: "https://media.example.com/\(name).mp3")!,
            durationSeconds: duration
        )
    }

    /// Nothing is made, activated or claimed until the first play.
    @Test func nothingStartsByItself() {
        let player = player()
        #expect(player.phase == .idle)
        #expect(outputs.value.isEmpty)
        #expect(session.calls.isEmpty)
        #expect(nowPlaying.attaches == 0)
        #expect(events.starts == 0)
        // Commands and events with nothing loaded do nothing.
        player.resume()
        player.toggle()
        player.skip(by: 30)
        player.handle(.play)
        player.handle(.interrupted)
        player.yieldToOtherAudio()
        #expect(player.phase == .idle)
        #expect(outputs.value.isEmpty)
        #expect(session.calls.isEmpty)
    }

    @Test func aTapLoadsActivatesAndPlaysThenTheOutputSaysPlaying() throws {
        let player = player()
        player.play(episode())
        let output = try #require(outputs.value.first)
        #expect(output.calls == ["load https://media.example.com/a.mp3", "play"])
        #expect(session.calls == ["activate"])
        #expect(nowPlaying.attaches == 1)
        #expect(events.starts == 1)
        #expect(player.phase == .loading)
        #expect(player.duration == 600)

        output.onEvent?(.playing(true))
        output.onEvent?(.duration(612))
        output.onEvent?(.time(42))
        #expect(player.phase == .playing)
        #expect(player.elapsed == 42)
        #expect(player.duration == 612)
        let info = try #require(nowPlaying.shown.last)
        #expect(info.title == "Episode a")
        #expect(info.show == "Show a")
        #expect(info.isPlaying)
        #expect(info.duration == 612)
    }

    @Test func pauseResumeAndTheSameRowToggles() throws {
        let player = player()
        player.play(episode())
        let output = try #require(outputs.value.first)
        output.onEvent?(.playing(true))
        player.play(episode())
        #expect(player.phase == .paused)
        #expect(output.calls.last == "pause")
        #expect(nowPlaying.shown.last?.isPlaying == false)
        player.play(episode())
        #expect(player.phase == .playing)
        #expect(output.calls.last == "play")
        // The session is set again on every play: voice may have changed it.
        #expect(session.calls == ["activate", "activate"])
        #expect(outputs.value.count == 1)
    }

    /// AVPlayer's own pause can arrive before the interruption, and the
    /// output may start again when it ends: the output is paused again and
    /// the player stays paused.
    @Test func anOutputThatResumesOnItsOwnIsPausedAgain() throws {
        let player = player()
        player.play(episode())
        let output = try #require(outputs.value.first)
        output.onEvent?(.playing(true))
        output.onEvent?(.playing(false))
        #expect(player.phase == .paused)
        let pausesBefore = output.calls.filter { $0 == "pause" }.count
        events.handler?(.interrupted)
        output.onEvent?(.playing(true))
        #expect(output.calls.filter { $0 == "pause" }.count == pausesBefore + 2)
        #expect(player.phase == .paused)
        #expect(nowPlaying.shown.last?.isPlaying == false)
    }

    @Test func anotherEpisodeReplacesTheOneLoaded() throws {
        let player = player()
        player.play(episode("a"))
        let first = try #require(outputs.value.first)
        player.play(episode("b"))
        #expect(first.calls.last == "unload")
        #expect(outputs.value.count == 2)
        #expect(player.episode?.title == "Episode b")
        #expect(player.elapsed == 0)
        #expect(nowPlaying.attaches == 1)
    }

    /// A call, headphones pulled out, the microphone or a reading aloud
    /// pause it, and it stays paused: nothing resumes it but a tap.
    @Test func interruptionsAndOtherAudioPauseAndItStaysPaused() throws {
        let player = player()
        player.play(episode())
        let output = try #require(outputs.value.first)
        output.onEvent?(.playing(true))

        events.handler?(.interrupted)
        #expect(player.phase == .paused)
        output.onEvent?(.time(10))
        #expect(player.phase == .paused)

        player.resume()
        output.onEvent?(.playing(true))
        events.handler?(.routeLost)
        #expect(player.phase == .paused)

        player.resume()
        player.yieldToOtherAudio()
        #expect(player.phase == .paused)

        // AVPlayer pausing itself (headphones out) is followed.
        player.resume()
        output.onEvent?(.playing(false))
        #expect(player.phase == .paused)
        #expect(output.calls.filter { $0 == "play" }.count == 4)
    }

    @Test func theLockScreenControlsPlayPauseAndSkip() throws {
        let player = player()
        player.play(episode(duration: 100))
        let output = try #require(outputs.value.first)
        output.onEvent?(.playing(true))
        output.onEvent?(.time(50))
        let command = try #require(nowPlaying.handler)
        command(.pause)
        #expect(player.phase == .paused)
        command(.play)
        #expect(player.phase == .playing)
        command(.toggle)
        #expect(player.phase == .paused)
        command(.skipBack)
        #expect(player.elapsed == 35)
        command(.skipForward)
        command(.skipForward)
        #expect(player.elapsed == 95)
        command(.skipForward)
        #expect(player.elapsed == 100, "held inside the episode")
        player.skip(by: -500)
        #expect(player.elapsed == 0)
        #expect(output.calls.suffix(5) == ["seek 35", "seek 65", "seek 95", "seek 100", "seek 0"])
    }

    @Test func stopLetsGoOfEverything() throws {
        let player = player()
        player.play(episode())
        let output = try #require(outputs.value.first)
        player.stop()
        #expect(output.calls.last == "unload")
        #expect(output.onEvent == nil)
        #expect(session.calls == ["activate", "deactivate"])
        #expect(nowPlaying.detaches == 1)
        #expect(events.stops == 1)
        #expect(player.episode == nil)
        #expect(player.phase == .idle)
        // A late event from the old output changes nothing.
        output.onEvent?(.playing(true))
        #expect(player.phase == .idle)
    }

    @Test func theEndAResetAndARemovedLinkStop() throws {
        let player = player()
        player.play(episode("a"))
        try #require(outputs.value.last).onEvent?(.ended)
        #expect(player.phase == .idle)

        player.play(episode("a"))
        events.handler?(.servicesReset)
        #expect(player.phase == .idle)

        player.play(episode("a"))
        player.linkRemoved(episode("b").linkID)
        #expect(player.phase == .loading)
        player.linkRemoved(episode("a").linkID)
        #expect(player.phase == .idle)
    }

    @Test func aFailureShowsAndATapTriesAgain() throws {
        let player = player()
        player.play(episode())
        try #require(outputs.value.first).onEvent?(.failed)
        #expect(player.phase == .failed)
        #expect(player.episode != nil)
        #expect(session.calls.last == "deactivate")
        player.toggle()
        #expect(player.phase == .failed, "the panel's button is off; a row tap loads again")
        player.play(episode())
        #expect(player.phase == .loading)
        #expect(outputs.value.count == 2)

        session.fails = true
        player.stop()
        player.play(episode())
        #expect(player.phase == .failed)
        #expect(outputs.value.last?.calls.contains("play") == false)
    }

    // The session answers later (off the main thread in the app): nothing
    // plays before it is on, and what happened meanwhile wins.

    @Test func nothingPlaysBeforeTheSessionIsOn() throws {
        session.holds = true
        let player = player()
        player.play(episode())
        let output = try #require(outputs.value.first)
        #expect(output.calls == ["load https://media.example.com/a.mp3"])
        #expect(player.phase == .loading)
        session.answer()
        #expect(output.calls.last == "play")
        // Resuming waits for the session again.
        output.onEvent?(.playing(true))
        player.pause()
        player.resume()
        #expect(player.phase == .playing)
        #expect(output.calls.last == "pause")
        session.answer()
        #expect(output.calls.last == "play")
    }

    @Test func aPauseOrAnInterruptionWhileTheSessionStartsKeepsItPaused() throws {
        session.holds = true
        let player = player()
        player.play(episode())
        let output = try #require(outputs.value.first)
        player.pause()
        session.answer()
        #expect(player.phase == .paused)
        #expect(!output.calls.contains("play"))

        player.resume()
        events.handler?(.interrupted)
        session.answer()
        #expect(player.phase == .paused)
        #expect(!output.calls.contains("play"))

        // A later stop still turns the session off.
        player.stop()
        #expect(session.calls.last == "deactivate")
    }

    @Test func aStopWhileTheSessionStartsPlaysNothingAndTurnsItOff() throws {
        session.holds = true
        let player = player()
        player.play(episode())
        let output = try #require(outputs.value.first)
        player.stop()
        session.answer()
        #expect(!output.calls.contains("play"))
        #expect(player.phase == .idle)
        // Asked in this order, so the session ends off.
        #expect(session.calls == ["activate", "deactivate"])
    }

    @Test func onlyTheLatestEpisodePlaysWhenTheSessionAnswers() throws {
        session.holds = true
        let player = player()
        player.play(episode("a"))
        player.play(episode("b"))
        let first = try #require(outputs.value.first)
        let second = try #require(outputs.value.last)
        session.answer()
        #expect(!second.calls.contains("play"), "the answer to the first ask is ignored")
        session.answer()
        #expect(!first.calls.contains("play"))
        #expect(second.calls.last == "play")
        #expect(player.episode?.title == "Episode b")
    }

    @Test func aSessionThatWillNotStartFailsTheEpisode() throws {
        session.holds = true
        let player = player()
        player.play(episode())
        let output = try #require(outputs.value.first)
        session.answer(false)
        #expect(player.phase == .failed)
        #expect(!output.calls.contains("play"))
        #expect(output.calls.last == "unload")
        #expect(nowPlaying.detaches == 1)
    }

    /// The microphone and the reading aloud pause the podcast first.
    @Test func theVoiceFeaturesPauseThePodcastBeforeTheyStart() async throws {
        let player = player()
        player.play(episode())
        try #require(outputs.value.first).onEvent?(.playing(true))
        let order = Box<[String]>([])
        let inner = PauseProbeListener()
        let listener = ListenPausingListener(inner) {
            order.value.append("pause while \(player.phase)")
            player.yieldToOtherAudio()
        }
        _ = try await listener.start(contextualStrings: [])
        #expect(order.value == ["pause while playing"])
        #expect(inner.log == ["start"])
        #expect(player.phase == .paused)

        player.resume()
        let speakerInner = PauseProbeSpeaker()
        let speaker = ListenPausingSpeaker(speakerInner) { player.yieldToOtherAudio() }
        _ = await speaker.speak("Hello", voiceIdentifier: nil)
        #expect(player.phase == .paused)
        #expect(speakerInner.log == ["speak"])
    }

    /// The app-wide hand-off reaches the player set at launch.
    @Test func theHandOffPausesTheAppsPlayer() throws {
        let previous = ListenAudioHandoff.player
        defer { ListenAudioHandoff.player = previous }
        let player = player()
        ListenAudioHandoff.player = player
        player.play(episode())
        try #require(outputs.value.first).onEvent?(.playing(true))
        ListenAudioHandoff.otherAudioWillStart()
        #expect(player.phase == .paused)
    }

    /// The wiring: removing the playing link stops it.
    @Test func removingTheLinkInSettingsStopsItsEpisode() async throws {
        let previous = ListenAudioHandoff.player
        defer { ListenAudioHandoff.player = previous }
        let stub = ListenStub()
        stub.resolve("https://feeds.example.com/show.rss", listenResolvePodcast)
        let model = ListenModel(api: SeasignAPI(serverURL: URL(string: "https://example.test")!, transport: stub), context: try inMemoryContext())
        let wiring = ListenWiring.wired(model: model, player: player())
        try await model.add(link: "https://feeds.example.com/show.rss")
        let entry = try #require(model.links.first)
        guard case .play(let episode) = model.tap(entry) else {
            Issue.record("expected play")
            return
        }
        #expect(episode.audioURL.absoluteString == "https://media.example.com/42.mp3")
        #expect(episode.durationSeconds == 3725)
        wiring.player.play(episode)
        model.remove(id: entry.id)
        #expect(wiring.player.phase == .idle)
    }
}
