import Foundation

/**
 * What the microphone may put in the stream's buffer while Voice Operator is out of reach
 * (2026-12-10). Words the link dropped under are kept and sent when it comes back — the stream
 * keeps `HandsFreeStream.bufferSeconds` — but only words the user started while the link was
 * there, or had been within `graceSeconds`: past that, new speech is dropped, and the app sounds
 * an alarm, so the user stops talking to no one.
 *
 * Speech is told from quiet on the phone by loudness against a noise floor it follows (Voice
 * Operator's own detector is on the Mac, out of reach): the start of a phrase, and its end after
 * `endSeconds` of quiet. Opt-in: an app that does not use it buffers everything, as before.
 */
public struct OfflineGate {
    /// Audio starting this long after the Mac was last heard from is still taken.
    public static let graceSeconds: Double = 10
    /// Acks come every second of audio: heard from within this, the link is up.
    public static let contactSeconds: Double = 3
    /// Quiet this long ends a phrase.
    public static let endSeconds: Double = 3
    /// The alarm again, at most this often, while the user keeps talking.
    public static let alarmEverySeconds: Double = 5
    /// Louder than the noise floor by this, and than `minimumDb`, is speech.
    public static let speechOverFloorDb: Double = 12
    public static let minimumDb: Double = -50

    public enum Verdict: Equatable {
        case keep
        /// Not taken; `alarm`: sound it now.
        case drop(alarm: Bool)
    }

    /// The level quiet sits at, dBFS.
    private(set) var floorDb: Double = -60
    private var lastSpeech: Date?
    /// A phrase under way, and whether it began while it could be taken.
    private var phrase: (started: Date, kept: Bool)?
    private var lastAlarm: Date?

    public init() {}

    /// For each captured chunk (16-bit mono). `lastContact`: when the Mac was last heard from
    /// (`HandsFreeStream.lastContact`), or when hands-free came on if it has not been yet.
    public mutating func admit(_ pcm16: Data, now: Date, lastContact: Date?) -> Verdict {
        let speech = isSpeech(Self.levelDb(pcm16))
        if speech { lastSpeech = now }
        if phrase != nil, !speech, let last = lastSpeech, now.timeIntervalSince(last) >= Self.endSeconds { phrase = nil }
        let away = lastContact.map { now.timeIntervalSince($0) } ?? .infinity
        let inGrace = away <= Self.graceSeconds
        if speech, phrase == nil { phrase = (now, inGrace) }
        // Up, or not gone long: everything, as ever.
        if away <= Self.contactSeconds || inGrace {
            if phrase != nil { phrase?.kept = true }
            return .keep
        }
        // Gone too long: the phrase the link dropped under goes on being kept; anything new is not.
        if let phrase, phrase.kept { return .keep }
        guard phrase != nil else { return .drop(alarm: false) }
        let alarm = lastAlarm.map { now.timeIntervalSince($0) >= Self.alarmEverySeconds } ?? true
        if alarm { lastAlarm = now }
        return .drop(alarm: alarm)
    }

    private mutating func isSpeech(_ db: Double) -> Bool {
        // The floor drops at once to anything quieter, and rises slowly (about 1 dB a second at
        // 10 chunks a second), so speech does not lift it but a noisier room does in time.
        if db < floorDb { floorDb = db } else { floorDb = min(db, floorDb + 0.1) }
        return db > max(floorDb + Self.speechOverFloorDb, Self.minimumDb)
    }

    /// RMS level of 16-bit little-endian mono samples, dBFS (-120 for silence).
    public static func levelDb(_ pcm16: Data) -> Double {
        let count = pcm16.count / 2
        guard count > 0 else { return -120 }
        var sum = 0.0
        pcm16.withUnsafeBytes { raw in
            for i in 0..<count {
                let v = Double(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32768
                sum += v * v
            }
        }
        let rms = (sum / Double(count)).squareRoot()
        return rms > 0 ? max(-120, 20 * log10(rms)) : -120
    }
}
