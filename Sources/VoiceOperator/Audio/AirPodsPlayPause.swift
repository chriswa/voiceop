import AppKit
import AVFoundation

/// A press on the AirPods while Voice Operator holds their microphone (hands-free listening,
/// voice processing on) is, to macOS, "mute the microphone" for this app, not play/pause: with
/// no handler for it, macOS turned the press down with its rejection chime, and the music
/// player never heard it. Here the press is taken and passed on as the keyboard's play/pause
/// key (to whatever plays media, as that key would), and the microphone stays unmuted: Voice
/// Operator keeps listening.
@MainActor
enum AirPodsPlayPause {
    private static var lastForward: Date?

    static func install() {
        do {
            // Called on AudioSession's own queue, not the main thread: the closure mustn't be
            // main-actor isolated (Swift traps on the isolation check), so it only hops over.
            try AVAudioApplication.shared.setInputMuteStateChangeHandler(Self.muteGesture)
            Log.log("airpods press: handled while the microphone is held (forwarded as play/pause)")
        } catch {
            Log.log("airpods press: couldn't take the mute gesture: \(error)")
        }
    }

    /// Only a request to mute is a press: we always put the mic back to unmuted, so every press
    /// asks for `true`. Opening the mic (launch, a device change) reports `false` and our own
    /// unmute echoes `false`, and neither is a press.
    private nonisolated static let muteGesture: @Sendable (Bool) -> Bool = { muted in
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                if muted { forward() } else { Log.log("airpods press: mute state false reported (not a press)") }
            }
        }
        return true
    }

    private static func forward() {
        // Our own unmute below may come back through the handler: one press is one play/pause.
        if let last = lastForward, Date().timeIntervalSince(last) < 0.6 { return }
        lastForward = Date()
        try? AVAudioApplication.shared.setInputMuted(false)
        Log.log("airpods press: forwarded as play/pause")
        postPlayPause()
    }

    /// The media play key, down and up, as the keyboard sends it (NX_KEYTYPE_PLAY = 16).
    private static func postPlayPause() {
        for down in [true, false] {
            let state = down ? 0xa : 0xb
            let event = NSEvent.otherEvent(with: .systemDefined, location: .zero,
                                           modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(state << 8)),
                                           timestamp: 0, windowNumber: 0, context: nil,
                                           subtype: 8, data1: (16 << 16) | (state << 8), data2: -1)
            event?.cgEvent?.post(tap: .cghidEventTap)
        }
    }
}
