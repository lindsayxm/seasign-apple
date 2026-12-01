import AVFoundation
import Foundation

/// The two audio session calls the app makes, behind a protocol so their
/// order is tested without sound (task 252).
protocol AudioSessionCalls: Sendable {
    func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions) throws
    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws
}

/// The shared `AVAudioSession`.
struct SystemAudioSessionCalls: AudioSessionCalls {
    func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions) throws {
        try AVAudioSession.sharedInstance().setCategory(category, mode: mode, options: options)
    }

    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {
        try AVAudioSession.sharedInstance().setActive(active, options: options)
    }
}

/// One serial queue for every audio session call the app makes: the podcast
/// player's (`SystemListenAudioSession`), the microphone's
/// (`SystemListenerAudio`) and the reading aloud's (`SystemSpeakerAudio`).
///
/// Never the main thread: there `setCategory` and `setActive` log an
/// "AVAudioSession Hang Risk" runtime issue (task 250's live check). One
/// queue for all three keeps the calls in the order they were asked: a
/// podcast's activation still queued when the microphone starts runs before
/// the microphone's `setCategory(.record)`, never after it (task 252 item
/// 4), and a deactivation asked after an activation runs after it.
enum AudioSessionQueue {
    nonisolated static let queue = DispatchQueue(label: "technology.artisan.seasign.audio-session", qos: .userInitiated)

    /// Runs `work` on the queue, after everything asked before it, and
    /// answers once it has run. On the main actor, so `work` is queued at
    /// the call itself, before anything is awaited: a deactivation the main
    /// actor asks for after this call always runs after `work` (a
    /// nonisolated async function would first hop to another executor, and
    /// a deactivation asked meanwhile could overtake it).
    @MainActor
    static func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: work()) }
        }
    }

    /// Asks for `work` on the queue, after everything asked before it,
    /// without waiting.
    nonisolated static func enqueue(_ work: @escaping @Sendable () -> Void) {
        queue.async(execute: work)
    }
}
