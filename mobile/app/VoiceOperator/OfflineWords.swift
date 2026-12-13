import AVFoundation
import Foundation
import Speech

/// Whether a phrase said out of reach of the Mac has real words in it, by on-device speech
/// recognition (December 12): the offline alarm sounds for words, not for traffic. One task per
/// phrase, fed the same 16 kHz chunks the microphone gives hands-free; `onWords` with what it has
/// heard so far, each time that grows. Never sends audio off the phone (`requiresOnDeviceRecognition`).
@MainActor
final class OfflineWords {
    /// Words that don't count as talking.
    static let filler: Set<String> = ["um", "uh", "hmm", "mm", "er", "ah", "oh", "uhh", "umm", "hm", "mhm"]

    /// Nil when it can be used; else why not, for the record (the alarm then goes on loudness alone).
    private(set) var unavailable: String? = "not checked yet"
    var onWords: ((String) -> Void)?

    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

    var running: Bool { task != nil }

    /// Asks for permission if it has not been asked (only in front: iOS shows a prompt), and works
    /// out whether recognition on this phone can be used.
    func prepare(askIfNeeded: Bool) {
        let status = SFSpeechRecognizer.authorizationStatus()
        if status == .notDetermined, askIfNeeded {
            SFSpeechRecognizer.requestAuthorization { _ in
                DispatchQueue.main.async { MainActor.assumeIsolated { self.prepare(askIfNeeded: false) } }
            }
            return
        }
        guard status == .authorized else {
            unavailable = "speech recognition not allowed (\(status.rawValue))"
            return
        }
        let made = SFSpeechRecognizer(locale: Locale.current) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
        guard let made else { unavailable = "no recognizer for \(Locale.current.identifier)"; return }
        guard made.supportsOnDeviceRecognition else { unavailable = "no on-device recognition for \(made.locale.identifier)"; return }
        recognizer = made
        unavailable = nil
    }

    /// A chunk of the phrase (16-bit mono, 16 kHz): starts the phrase's task if none is running.
    func feed(_ pcm16: Data) {
        guard unavailable == nil, let recognizer else { return }
        if task == nil { start(recognizer) }
        let count = pcm16.count / 2
        guard count > 0, let request, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else { return }
        buffer.frameLength = AVAudioFrameCount(count)
        let out = buffer.floatChannelData![0]
        pcm16.withUnsafeBytes { raw in
            for i in 0..<count {
                out[i] = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32768
            }
        }
        request.append(buffer)
    }

    /// The phrase is over (quiet, or the Mac back): its task ends.
    func end() {
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
    }

    private func start(_ recognizer: SFSpeechRecognizer) {
        let made = SFSpeechAudioBufferRecognitionRequest()
        made.requiresOnDeviceRecognition = true
        made.shouldReportPartialResults = true
        made.taskHint = .dictation
        request = made
        var heard = ""
        task = recognizer.recognitionTask(with: made) { [weak self] result, _ in
            guard let text = result?.bestTranscription.formattedString else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.request === made, text != heard else { return }
                    heard = text
                    self.onWords?(text)
                }
            }
        }
    }

    /// Whether `text` has a word that isn't filler.
    static func hasWords(_ text: String) -> Bool {
        text.lowercased().split(whereSeparator: { !$0.isLetter && $0 != "'" }).contains { !filler.contains(String($0)) }
    }
}
