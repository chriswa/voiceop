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
        // The link to the Mac dropped while hands-free was on: a hollow fifth, falling twice; and
        // back: the same rising. Low and soft, unlike the trombone of a restart.
        "linkLost": [(587, 0.1), (0, 0.04), (392, 0.1), (0, 0.04), (294, 0.24)],
        "linkBack": [(294, 0.1), (0, 0.04), (392, 0.1), (0, 0.04), (587, 0.24)],
        // Out of reach of the Mac too long, and the user talking: nothing said now is kept. Loud and
        // harsh, a siren's two notes three times, to stop them wasting their breath.
        "offlineAlarm": [(1175, 0.24), (0, 0.04), (784, 0.24), (0, 0.04), (1175, 0.24), (0, 0.04), (784, 0.24),
                         (0, 0.04), (1175, 0.24), (0, 0.04), (784, 0.36)],
        // Voice Operator on the Mac is restarting: the Mac's own cue, a trombone falling.
        "restarting": [(523, 0.16), (0, 0.05), (466, 0.16), (0, 0.05), (415, 0.16), (0, 0.05), (392, 0.42)],
        // "Operator, dictate …": a high sparkle, rising, a note left hanging; and its answer home.
        "dictationKept": [(2093, 0.07), (0, 0.02), (2349, 0.07), (0, 0.02), (2637, 0.07), (0, 0.02), (2349, 0.2)],
        "dictationCopied": [(2349, 0.07), (0, 0.02), (1976, 0.07), (0, 0.02), (2349, 0.07), (0, 0.02), (2093, 0.2)],
    ]
    /// Louder than the rest (0.2).
    private static let gains: [String: Double] = ["offlineAlarm": 0.7]
    private static let haptics: [String: String] = ["offlineAlarm": "triple", "linkLost": "double", "dictationStart": "tap", "alwaysListening": "double", "splitAttention": "triple"]
    private static let speedup = 2.0

    /// Spaceterm's thinking sonar (`echoNotes`, thinking-cue.ts): B4 five times, each half the one
    /// before, then quiet to make one 2.5 s tick — looped by the engine as its pending tone.
    static func sonar(_ on: Bool, on engine: VoiceAudioEngine) {
        guard on else {
            engine.handle(command: "pending-tone", body: ["on": false])
            return
        }
        let gains = [0.05625, 0.028125, 0.0140625, 0.00703125, 0.003515625]
        let peak = gains[0]
        var segments: [[Double]] = []
        for (index, gain) in gains.enumerated() {
            if index > 0 { segments.append([0, 0.06, 0]) }
            segments.append([494, 0.24, gain / peak])
        }
        let echo = Double(gains.count) * 0.24 + Double(gains.count - 1) * 0.06
        segments.append([0, 2.5 - echo, 0])
        engine.handle(command: "pending-tone", body: ["on": true, "name": "sonar", "segments": segments, "gain": peak])
    }

    static func play(_ name: String, on engine: VoiceAudioEngine) {
        if let tone = tones[name] {
            let segments = tone.map { [$0.0, $0.1 / speedup] }
            engine.handle(command: "cue", body: ["name": name, "segments": segments, "gain": gains[name] ?? 0.2])
        }
        if let pattern = haptics[name] { engine.handle(command: "haptic", body: ["pattern": pattern]) }
    }
}
