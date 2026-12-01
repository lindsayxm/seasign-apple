import AVFoundation
import Foundation
import Testing

@testable import Seasign

/// Session calls as they reach `AVAudioSession`, in order, with whether each
/// ran on the main thread. The first call can be held until `release()`.
final class RecordedSessionCalls: AudioSessionCalls, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    private var onMain: [Bool] = []
    private let gate = DispatchSemaphore(value: 0)
    private var holding: Bool

    init(holdsFirstCall: Bool = false) {
        holding = holdsFirstCall
    }

    var log: [String] { lock.withLock { entries } }
    var anyOnMainThread: Bool { lock.withLock { onMain.contains(true) } }

    func release() { gate.signal() }

    func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions) throws {
        record("category \(category.rawValue.replacingOccurrences(of: "AVAudioSessionCategory", with: "").lowercased())")
    }

    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {
        record(active ? "on" : "off")
    }

    private func record(_ entry: String) {
        let hold = lock.withLock { () -> Bool in
            entries.append(entry)
            onMain.append(Thread.isMainThread)
            defer { holding = false }
            return holding
        }
        if hold { gate.wait() }
    }
}

/// A speaker session whose activation waits for the test (task 252).
@MainActor
final class HeldSpeakerAudio: SpeakerAudio {
    var log: [String] = []
    private var held: [CheckedContinuation<Void, Never>] = []

    var waiting: Int { held.count }

    func activatePlayback() async throws {
        log.append("asked")
        await withCheckedContinuation { held.append($0) }
        log.append("on")
    }

    func deactivate() {
        log.append("off")
    }

    func releaseFirst() {
        guard !held.isEmpty else { return }
        held.removeFirst().resume()
    }
}

/// Task 252 items 3 and 4: every audio session call (the podcast player's,
/// the microphone's, the reading aloud's) goes through one serial queue off
/// the main thread, in the order it was asked.
@Suite(.serialized) @MainActor struct AudioSessionOrderTests {
    private func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<500 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    /// Item 4: a podcast's activation still queued when the microphone
    /// starts runs before the microphone's record category, never after it.
    @Test func aQueuedPodcastActivationRunsBeforeTheMicrophonesRecordCategory() async throws {
        let calls = RecordedSessionCalls(holdsFirstCall: true)
        let podcast = SystemListenAudioSession(calls: calls)
        var answers: [Bool] = []
        podcast.activate { answers.append($0) }
        // The podcast's activation is under way (held in its first call).
        #expect(await eventually { calls.log == ["category playback"] })
        let microphone = SystemListenerAudio(calls: calls)
        let started = Task { try await microphone.activateRecord() }
        // Given every chance to overtake: on one queue it cannot.
        try await Task.sleep(for: .milliseconds(150))
        #expect(calls.log == ["category playback"])
        calls.release()
        try await started.value
        #expect(calls.log == ["category playback", "on", "category record", "on"])
        #expect(await eventually { answers == [true] })
        #expect(!calls.anyOnMainThread)
    }

    /// A deactivation asked after an activation runs after it, whoever
    /// asked each (the reading aloud's stop after the player's play, say).
    @Test func aDeactivationAskedAfterAnActivationRunsAfterIt() async throws {
        let calls = RecordedSessionCalls(holdsFirstCall: true)
        let speaker = SystemSpeakerAudio(calls: calls)
        let reading = Task { try await speaker.activatePlayback() }
        #expect(await eventually { calls.log == ["category playback"] })
        SystemListenAudioSession(calls: calls).deactivate()
        SystemListenerAudio(calls: calls).deactivate()
        calls.release()
        try await reading.value
        #expect(await eventually { calls.log.count == 4 })
        #expect(calls.log == ["category playback", "on", "off", "off"])
        #expect(!calls.anyOnMainThread)
    }

    /// Item 3: the speaker asks for the session off the main thread and
    /// reads only once it is on; a stop while the session is still being
    /// turned on gives it back right behind it, and the reading that was
    /// stopped neither speaks nor turns off a newer reading's session.
    @Test func aReadingStoppedWhileItsSessionTurnsOnLeavesTheNextOneAlone() async throws {
        let audio = HeldSpeakerAudio()
        let synthesizer = FakeSynthesizer()
        let speaker = SystemSpeechSpeaker(audio: audio, synthesizer: synthesizer)

        let first = Task { await speaker.speak("one", voiceIdentifier: nil) }
        #expect(await eventually { audio.waiting == 1 })
        #expect(!synthesizer.isSpeaking)
        // Stopped while its session is being turned on: given back at once.
        speaker.stop()
        #expect(audio.log == ["asked", "off"])
        // A newer reading asks for the session again.
        let second = Task { await speaker.speak("two", voiceIdentifier: nil) }
        #expect(await eventually { audio.waiting == 2 })
        audio.releaseFirst()
        #expect(await first.value == .stopped)
        #expect(!synthesizer.isSpeaking)
        #expect(audio.log == ["asked", "off", "asked", "on"])
        audio.releaseFirst()
        #expect(await eventually { synthesizer.isSpeaking })
        #expect(audio.log == ["asked", "off", "asked", "on", "on"])
        synthesizer.finish()
        #expect(await second.value == .finished)
        #expect(audio.log == ["asked", "off", "asked", "on", "on", "off"])
    }

    /// The speaker's real session (on the queue): on before the reading,
    /// off after it, never on the main thread.
    @Test func theSpeakersSessionTurnsOnBeforeTheReadingAndOffAfter() async throws {
        let calls = RecordedSessionCalls()
        let synthesizer = FakeSynthesizer()
        let speaker = SystemSpeechSpeaker(audio: SystemSpeakerAudio(calls: calls), synthesizer: synthesizer)
        let reading = Task { await speaker.speak("hello", voiceIdentifier: nil) }
        #expect(await eventually { synthesizer.isSpeaking })
        #expect(calls.log == ["category playback", "on"])
        synthesizer.finish()
        #expect(await reading.value == .finished)
        #expect(await eventually { calls.log.count == 3 })
        #expect(calls.log == ["category playback", "on", "off"])
        #expect(!calls.anyOnMainThread)
    }
}
