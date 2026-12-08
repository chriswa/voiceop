import Foundation
import VoiceOperatorAudio

/// Hands-free's tones, played by the engine so the Ring/Silent switch does not
/// silence them, and the haptic each suggests. The same tones as the Mac's
/// (`SoundEffect` in Voice Operator) and Spaceterm's phone (`cues.ts`), at the
/// speed they are played: half their written length.
@MainActor
enum Cues {
    /// `(frequency Hz, seconds)`, 0 Hz a rest.
    private static let tones: [String: [(Double, Double)]] = [
        "ready": [(440, 0.08), (0, 0.03), (659, 0.08), (0, 0.03), (880, 0.18)],
        "dictationStart": [(659, 0.08), (0, 0.03), (988, 0.12)],
        "alwaysListening": [(988, 0.08), (0, 0.03), (659, 0.12)],
        "splitAttention": [(784, 0.06), (0, 0.05), (784, 0.06), (0, 0.05), (1047, 0.20)],
        "error": [(330, 0.12), (0, 0.04), (262, 0.2)],
        // "Operator, dictate …": a high sparkle, rising, a note left hanging; and its answer home.
        "dictationKept": [(2093, 0.07), (0, 0.02), (2349, 0.07), (0, 0.02), (2637, 0.07), (0, 0.02), (2349, 0.2)],
        "dictationCopied": [(2349, 0.07), (0, 0.02), (1976, 0.07), (0, 0.02), (2349, 0.07), (0, 0.02), (2093, 0.2)],
    ]
    private static let haptics: [String: String] = ["dictationStart": "tap", "alwaysListening": "double", "splitAttention": "triple"]
    private static let speedup = 2.0

    static func play(_ name: String, on engine: VoiceAudioEngine) {
        if let tone = tones[name] {
            let segments = tone.map { [$0.0, $0.1 / speedup] }
            engine.handle(command: "cue", body: ["name": name, "segments": segments, "gain": 0.2])
        }
        if let pattern = haptics[name] { engine.handle(command: "haptic", body: ["pattern": pattern]) }
    }
}
