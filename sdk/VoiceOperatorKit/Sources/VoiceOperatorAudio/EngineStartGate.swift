import Foundation

/**
 * Whether the audio engine may be started now. Pure, and built on every
 * platform, so it is tested off the phone; `VoiceAudioEngine` asks it before
 * every start, restart in place and stall restart.
 *
 * A phone call is the one that matters (December 7 2026: three calls in an
 * evening, and each time the app was gone by the time the call ended, and
 * hands-free with it). A call takes the microphone and empties the route — no
 * inputs at all — and iOS announces that as a configuration change and a
 * stall, each of which started the engine again within a second. Nothing can
 * start during a call, and touching the input node with no input under it is
 * not an error Swift can catch. So the engine waits out the call and is
 * started again when it ends (`VoiceAudioEngine.callsChanged`).
 */
public enum EngineStartGate {
    public enum Wait: String, Equatable, Sendable {
        /// A phone or FaceTime call is in progress; the call ending starts it.
        case call = "the call ends"
        /// The page's own microphone (WebKit's) is open; its closing starts it.
        case pageMicrophone = "the page's microphone closes"
    }

    /// What a start has to wait for, if anything. A call first: it outlasts the page's microphone.
    public static func wait(callInProgress: Bool, pageMicrophoneOpen: Bool) -> Wait? {
        if callInProgress { return .call }
        if pageMicrophoneOpen { return .pageMicrophone }
        return nil
    }

    /// An input format the engine can tap: a sample rate and at least one channel. A route with no
    /// input (a call has the microphone) can report a rate with no channels.
    public static func tappable(sampleRate: Double, channels: UInt32) -> Bool {
        sampleRate > 0 && channels > 0
    }

    /// Whether calls changing should start the engine again: none left in progress, and it is wanted but down.
    public static func restartAfterCalls(anyInProgress: Bool, wanted: Bool, running: Bool) -> Bool {
        !anyInProgress && wanted && !running
    }
}
