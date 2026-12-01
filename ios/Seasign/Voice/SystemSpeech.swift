import AVFoundation
import Foundation
import Speech

// The real recognizer and speaker for `VoiceEntryModel` (task 172). Kept
// thin: everything that decides anything is in the model and tested there.
// Their audio session calls run on `AudioSessionQueue`, off the main thread
// and in one order with the podcast player's (task 252).
// The Simulator cannot exercise either reliably; they are checked by the
// user on a phone.
//
// Swift 6: the authorization handler, the recognition result handler and
// the audio tap run off the main actor. Their closures are made in
// `nonisolated` static functions, so they carry no main-actor isolation
// (which would trap at run time), and they only touch Sendable things: the
// stream's continuation and the request, whose `append` Apple's own sample
// calls from the tap.

/// The audio session as the microphone uses it (task 252), behind a
/// protocol so its clean-up and order are tested without sound.
@MainActor
protocol ListenerAudio: AnyObject {
    /// The record category (measurement mode), on; answers once it is, on
    /// `AudioSessionQueue` after every session call asked before it (a
    /// podcast's activation included). Throws when it could not be turned on.
    func activateRecord() async throws
    /// The session off, other audio told it can resume; queued after every
    /// session call asked before it.
    func deactivate()
}

@MainActor
final class SystemListenerAudio: ListenerAudio {
    private let calls: any AudioSessionCalls

    init(calls: any AudioSessionCalls = SystemAudioSessionCalls()) {
        self.calls = calls
    }

    func activateRecord() async throws {
        let calls = calls
        let isOn = await AudioSessionQueue.run {
            do {
                try calls.setCategory(.record, mode: .measurement, options: [])
                try calls.setActive(true, options: .notifyOthersOnDeactivation)
                return true
            } catch {
                return false
            }
        }
        if !isOn { throw SpeechFailure.unavailable }
    }

    func deactivate() {
        let calls = calls
        AudioSessionQueue.enqueue { try? calls.setActive(false, options: .notifyOthersOnDeactivation) }
    }
}

/// English (US) speech recognised on the phone only.
@MainActor
final class SystemSpeechListener: SpeechListening {
    private let locale = Locale(identifier: "en-US")
    private let audio: any ListenerAudio
    /// Kept while a task runs, as Apple's samples keep theirs.
    private var recognizer: SFSpeechRecognizer?
    private var engine: AVAudioEngine?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var continuation: AsyncStream<SpeechEvent>.Continuation?
    private var observers: [NSObjectProtocol] = []
    /// True from the moment the record session is asked for until it is
    /// given back: a `stop()` while the activation is still queued gives it
    /// back right behind it (task 252).
    private var sessionActive = false
    /// Bumped by every `start` and `stop()`: a start whose session answers
    /// after a newer start or a stop does not go on.
    private var attempt = 0

    init(audio: any ListenerAudio = SystemListenerAudio()) {
        self.audio = audio
    }

    func availability() -> SpeechAvailability {
        // On-device recognition first, before any prompt: `requiresOnDeviceRecognition`
        // is honoured only when the recognizer supports it, so without it
        // the mic stays off and nothing is asked.
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.supportsOnDeviceRecognition else {
            return .unsupported
        }
        switch SFSpeechRecognizer.authorizationStatus() {
        case .notDetermined: return .needsPermission
        case .denied: return .speechDenied
        case .restricted: return .restricted
        case .authorized: break
        @unknown default: return .restricted
        }
        switch AVAudioApplication.shared.recordPermission {
        case .undetermined: return .needsPermission
        case .denied: return .micDenied
        case .granted: break
        @unknown default: return .micDenied
        }
        return recognizer.isAvailable ? .ready : .busy
    }

    func requestPermission() async -> SpeechAvailability {
        if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            _ = await Self.requestSpeechAuthorization()
        }
        if SFSpeechRecognizer.authorizationStatus() == .authorized,
           AVAudioApplication.shared.recordPermission == .undetermined {
            _ = await AVAudioApplication.requestRecordPermission()
        }
        return availability()
    }

    private nonisolated static func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }

    func start(contextualStrings: [String]) async throws -> AsyncStream<SpeechEvent> {
        stop()
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.supportsOnDeviceRecognition,
              recognizer.isAvailable
        else { throw SpeechFailure.unavailable }

        // The record session first, off the main thread (task 252: the same
        // Hang Risk the podcast player logged), and the microphone only once
        // it is on. Marked as asked before it is queued, so a `stop()` while
        // it is queued gives it back right behind it.
        attempt += 1
        let mine = attempt
        sessionActive = true
        do {
            try await audio.activateRecord()
        } catch {
            // Nothing was turned on: nothing to give back (as before). A
            // stop or a newer start meanwhile already settled the session.
            if mine == attempt { sessionActive = false }
            throw SpeechFailure.unavailable
        }
        // Stopped, or started again, while the session was being turned on:
        // that `stop()` gave it back; this start goes no further.
        guard mine == attempt else { throw SpeechFailure.unavailable }

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        // A zero format (no input route) would raise an exception in installTap.
        guard format.sampleRate > 0, format.channelCount > 0 else {
            releaseSession()
            throw SpeechFailure.unavailable
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.addsPunctuation = false
        request.taskHint = .dictation
        request.contextualStrings = Array(contextualStrings.prefix(ContextualNames.limit))

        let (stream, continuation) = AsyncStream.makeStream(of: SpeechEvent.self)
        input.installTap(onBus: 0, bufferSize: 1024, format: format, block: Self.tap(request))
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            releaseSession()
            throw SpeechFailure.unavailable
        }
        self.engine = engine
        self.request = request
        self.continuation = continuation
        self.recognizer = recognizer
        task = recognizer.recognitionTask(with: request, resultHandler: Self.results(continuation))
        observeInterruptions(continuation)
        return stream
    }

    func finish() {
        stopCapture()
        request?.endAudio()
    }

    func stop() {
        attempt += 1
        stopCapture()
        request?.endAudio()
        task?.cancel()
        task = nil
        request = nil
        recognizer = nil
        continuation?.finish()
        continuation = nil
        releaseSession()
    }

    private func stopCapture() {
        guard let engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        self.engine = nil
    }

    private func releaseSession() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        guard sessionActive else { return }
        sessionActive = false
        audio.deactivate()
    }

    private func observeInterruptions(_ continuation: AsyncStream<SpeechEvent>.Continuation) {
        let session = AVAudioSession.sharedInstance()
        let name: NSNotification.Name
        if #available(iOS 27.0, *) {
            name = AVAudioSession.didBecomeInactiveNotification
        } else {
            name = AVAudioSession.interruptionNotification
        }
        observers.append(NotificationCenter.default.addObserver(forName: name, object: session, queue: nil, using: Self.interrupted(continuation)))
        observers.append(NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: nil,
            using: Self.interrupted(continuation)
        ))
    }

    private nonisolated static func interrupted(_ continuation: AsyncStream<SpeechEvent>.Continuation) -> @Sendable (Notification) -> Void {
        { _ in
            continuation.yield(.failed(.interrupted))
            continuation.finish()
        }
    }

    private nonisolated static func tap(_ request: SFSpeechAudioBufferRecognitionRequest) -> AVAudioNodeTapBlock {
        { buffer, _ in
            request.append(buffer)
        }
    }

    private nonisolated static func results(
        _ continuation: AsyncStream<SpeechEvent>.Continuation
    ) -> (SFSpeechRecognitionResult?, (any Error)?) -> Void {
        { result, error in
            if let result {
                let words = result.bestTranscription.formattedString
                if result.isFinal {
                    continuation.yield(.final(words))
                    continuation.finish()
                } else {
                    continuation.yield(.partial(words))
                }
            } else if let error {
                // Only the kind of error goes on, never the error itself.
                continuation.yield(.failed(SpeechFailure(recognizerError: error)))
                continuation.finish()
            }
        }
    }
}

extension SpeechFailure {
    /// An error from the recognition task, as the model needs it (task 179).
    /// Apple's table of the errors a task may give
    /// (`SFSpeechRecognitionTask.error`) lists `kAFAssistantErrorDomain`
    /// 1110 as "Failed to recognize any speech": silence. Everything else
    /// (1101 "Connection to speech process was invalidated", `kLSRErrorDomain`
    /// 102 "Assets are not installed", and the rest) is a recognizer that
    /// could not do its job. Only the domain and code are compared; nothing
    /// is logged.
    nonisolated init(recognizerError error: any Error) {
        let error = error as NSError
        self = error.domain == "kAFAssistantErrorDomain" && error.code == 1110 ? .noSpeech : .unavailable
    }
}

/// The audio session as the speaker uses it (task 172), behind a protocol
/// so the speaker's clean-up is tested without sound.
@MainActor
protocol SpeakerAudio: AnyObject {
    /// The playback category (the ring switch does not silence it), other
    /// audio ducked, and the session on; answers once it is (task 252: on
    /// `AudioSessionQueue`, after every session call asked before it).
    func activatePlayback() async throws
    /// The session off, other audio told it can resume; queued after every
    /// session call asked before it.
    func deactivate()
}

/// What the speaker needs from `AVSpeechSynthesizer`, so tests can hold a
/// reading and end it.
@MainActor
protocol SpeechSynthesizing: AnyObject {
    var delegate: (any AVSpeechSynthesizerDelegate)? { get set }
    var isSpeaking: Bool { get }
    func speak(_ utterance: AVSpeechUtterance)
    @discardableResult func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool
}

extension AVSpeechSynthesizer: SpeechSynthesizing {}

@MainActor
final class SystemSpeakerAudio: SpeakerAudio {
    private let calls: any AudioSessionCalls

    init(calls: any AudioSessionCalls = SystemAudioSessionCalls()) {
        self.calls = calls
    }

    func activatePlayback() async throws {
        let calls = calls
        let isOn = await AudioSessionQueue.run {
            do {
                try calls.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
                try calls.setActive(true, options: [])
                return true
            } catch {
                return false
            }
        }
        if !isOn { throw SpeechFailure.unavailable }
    }

    func deactivate() {
        let calls = calls
        AudioSessionQueue.enqueue { try? calls.setActive(false, options: .notifyOthersOnDeactivation) }
    }
}

/// Reads aloud with `AVSpeechSynthesizer`, in the playback category so
/// the record session from listening never silences it, and gives the
/// audio back when it ends.
@MainActor
final class SystemSpeechSpeaker: SpeechSpeaking {
    private let synthesizer: any SpeechSynthesizing
    private let audio: any SpeakerAudio
    private let delegate = SpeakerDelegate()
    private var sessionActive = false
    /// Bumped by every reading and every `stop()`: a reading that is no
    /// longer the current one leaves the audio session alone when it returns.
    private var current = 0

    init(audio: any SpeakerAudio = SystemSpeakerAudio(), synthesizer: any SpeechSynthesizing = AVSpeechSynthesizer()) {
        self.audio = audio
        self.synthesizer = synthesizer
        synthesizer.delegate = delegate
    }

    func speak(_ text: String, voiceIdentifier: String?) async -> SpeakOutcome {
        stop()
        current += 1
        let reading = current
        // Marked as asked before the activation is queued (task 252), so a
        // `stop()` while it is queued gives the session back right behind it.
        sessionActive = true
        do {
            try await audio.activatePlayback()
        } catch {
            // Nothing was turned on: nothing to give back (as before).
            guard reading == current else { return .stopped }
            sessionActive = false
            return .failed
        }
        // Stopped or replaced while the session was being turned on: that
        // `stop()` gave it back, and a newer run may have it now.
        guard reading == current else { return .stopped }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = VoiceChoice.voice(for: voiceIdentifier)
        // Bounded: if neither callback comes (no output route, say), the
        // reading counts as failed and no answer is listened for.
        let limit = Duration.seconds(4) + .milliseconds(120 * text.count)
        let wait = delegate.expect(utterance)
        synthesizer.speak(utterance)
        let outcome = await PushDeadline.race(wait, deadline: limit, fallback: .failed)
        // Stopped or replaced while it waited: `stop()` already gave the
        // audio back, and a newer run (the microphone, another reading) may
        // have the session now, which turning it off would cut.
        guard reading == current else { return .stopped }
        if outcome == .failed { synthesizer.stopSpeaking(at: .immediate) }
        release()
        return outcome
    }

    /// Stops the reading and gives the audio back at once, before anything
    /// newer can start.
    func stop() {
        current += 1
        delegate.cancelWaiting()
        if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
        release()
    }

    private func release() {
        guard sessionActive else { return }
        sessionActive = false
        audio.deactivate()
    }

    /// The synthesizer's callbacks, which may come on any thread.
    private final class SpeakerDelegate: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var utterance: ObjectIdentifier?
        private var continuation: CheckedContinuation<SpeakOutcome, Never>?
        private var early: SpeakOutcome?

        /// A task that ends when `utterance` finishes or is cancelled.
        func expect(_ utterance: AVSpeechUtterance) -> Task<SpeakOutcome, Never> {
            let abandoned = lock.withLock { () -> CheckedContinuation<SpeakOutcome, Never>? in
                defer {
                    self.utterance = ObjectIdentifier(utterance)
                    early = nil
                    continuation = nil
                }
                return continuation
            }
            // A wait from an earlier reading that never heard back.
            abandoned?.resume(returning: .stopped)
            return Task {
                await withCheckedContinuation { continuation in
                    let ready = lock.withLock { () -> SpeakOutcome? in
                        if let early { return early }
                        self.continuation = continuation
                        return nil
                    }
                    if let ready { continuation.resume(returning: ready) }
                }
            }
        }

        func cancelWaiting() {
            resolve(nil, .stopped)
        }

        private func resolve(_ utterance: AVSpeechUtterance?, _ outcome: SpeakOutcome) {
            let waiting = lock.withLock { () -> CheckedContinuation<SpeakOutcome, Never>? in
                if let utterance, self.utterance != ObjectIdentifier(utterance) { return nil }
                guard self.utterance != nil else { return nil }
                self.utterance = nil
                defer { continuation = nil }
                if continuation == nil { early = outcome }
                return continuation
            }
            waiting?.resume(returning: outcome)
        }

        func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
            resolve(utterance, .finished)
        }

        func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
            resolve(utterance, .stopped)
        }
    }
}
