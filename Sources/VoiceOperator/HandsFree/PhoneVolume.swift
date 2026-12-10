import Foundation
import os

/// "Operator, volume …" (2026-12-10): the phone's system volume, read and set by voice through
/// Voice Operator's phone app. The app reports `{"type":"volume","level":0.5}` on the speaker
/// connection whenever it changes (and on connecting), and answers `get-volume` / `set-volume`
/// with the level iOS says after the change — so what Operator says is what the phone did, not
/// what was asked for.
///
/// iOS reads it publicly (`AVAudioSession.outputVolume`) but sets it only through `MPVolumeView`'s
/// slider, which Apple does not support: if the phone ignores the slider, Operator says so.
enum PhoneVolume {
    /// What was asked: the level, or to change it.
    enum Request: Equatable {
        case query
        /// By this many points (negative: down).
        case by(Int)
        /// To this percentage.
        case to(Int)
    }

    /// Points "up" and "down" move it.
    static let step = 10
    /// "Down" stops here, so the answer is still heard; "volume zero" goes lower.
    static let downFloor = 5

    // MARK: - What the user said

    /// The volume request in Operator's words, if they are one: "volume", "what's the volume",
    /// "volume up", "turn the volume down", "louder", "volume 40%", "set the volume to forty percent",
    /// "turn it up 20", "max volume".
    static func request(_ body: String) -> Request? {
        let words = tokens(body)
        let volume = words.contains("volume")
        let up = words.contains { ["up", "louder", "higher", "raise", "increase"].contains($0) }
        let down = words.contains { ["down", "quieter", "softer", "lower", "decrease", "reduce"].contains($0) }
        if !volume {
            // Without the word: only short, unmistakable asks ("louder", "turn it down a bit").
            let bare = words.filter { !["please", "a", "bit", "little", "the", "operator", "okay", "ok", "hey"].contains($0) }
            let louder: Set<[String]> = [["louder"], ["turn", "it", "up"], ["turn", "up"]]
            let quieter: Set<[String]> = [["quieter"], ["softer"], ["turn", "it", "down"], ["turn", "down"]]
            if louder.contains(bare) { return .by(step) }
            if quieter.contains(bare) { return .by(-step) }
            if bare.first == "turn", bare.count >= 3, let n = number(in: bare) {
                if bare.contains("up") { return .by(n) }
                if bare.contains("down") { return .by(-n) }
            }
            return nil
        }
        if words.contains(where: { ["max", "maximum", "full", "all"].contains($0) }) && !down { return .to(100) }
        if words.contains("half") { return .to(50) }
        if let n = number(in: words) {
            // "Turn the volume up 20%": by; "volume 40", "set the volume to 40": to.
            if up && !words.contains("to") { return .by(n) }
            if down && !words.contains("to") { return .by(-n) }
            return .to(min(n, 100))
        }
        if up && !down { return .by(step) }
        if down && !up { return .by(-step) }
        return .query
    }

    /// Lowercased words, digits kept: "40%" → "40", "forty-five" → "forty", "five".
    static func tokens(_ text: String) -> [String] {
        let kept = text.lowercased().unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
        return String(kept).split(whereSeparator: \.isWhitespace).map(String.init)
    }

    private static let units = ["zero": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7,
                                "eight": 8, "nine": 9, "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13,
                                "fourteen": 14, "fifteen": 15, "sixteen": 16, "seventeen": 17, "eighteen": 18,
                                "nineteen": 19]
    private static let tens = ["twenty": 20, "thirty": 30, "forty": 40, "fifty": 50, "sixty": 60, "seventy": 70,
                               "eighty": 80, "ninety": 90]

    /// The first number said, in digits or words ("forty five", "a hundred").
    static func number(in words: [String]) -> Int? {
        for (i, word) in words.enumerated() {
            if let n = Int(word) { return n }
            if word == "hundred" { return 100 }
            if let t = tens[word] {
                if i + 1 < words.count, let u = units[words[i + 1]], u < 10 { return t + u }
                return t
            }
            // "one" is too often not a number ("turn this one up"); a number before "percent" is.
            if let u = units[word], word != "one" || (i + 1 < words.count && ["percent", "hundred"].contains(words[i + 1])) {
                if i + 1 < words.count, words[i + 1] == "hundred" { return u * 100 }
                return u
            }
        }
        return nil
    }

    /// Where a request takes the level: within 0…100; "down" not below `downFloor` unless already.
    static func target(_ request: Request, from current: Int) -> Int? {
        switch request {
        case .query: return nil
        case .to(let n): return max(0, min(100, n))
        case .by(let n) where n >= 0: return min(100, current + n)
        case .by(let n): return max(min(current, downFloor), current + n)
        }
    }

    // MARK: - The phone's word

    struct Level: Equatable, Sendable {
        /// 0…100.
        var percent: Int
        var at: Date
    }

    private static let last = OSAllocatedUnfairLock<Level?>(initialState: nil)
    private static let waiting = OSAllocatedUnfairLock<[String: CheckedContinuation<Int?, Never>]>(initialState: [:])

    static var now: Level? { last.withLock { $0 } }

    static func percent(_ level: Double) -> Int { Int((level * 100).rounded()) }

    /// The phone app's `{"type":"volume","level":0.5,"id":…}`; `id` answers a `get-volume`/`set-volume`.
    static func phoneReported(level: Double, id: String?) {
        guard (0...1).contains(level) else { return }
        let value = percent(level)
        last.withLock { $0 = Level(percent: value, at: Date()) }
        guard let id, let waiter = waiting.withLock({ $0.removeValue(forKey: id) }) else { return }
        waiter.resume(returning: value)
    }

    /// Sends `message` (with a fresh `id`) to the phone and waits for its answer: the level, or nil
    /// if the phone isn't connected or didn't answer in `timeout`.
    private static func ask(_ message: [String: Any], timeout: TimeInterval = 2.5) async -> Int? {
        let id = UUID().uuidString
        var message = message
        message["id"] = id
        return await withCheckedContinuation { continuation in
            waiting.withLock { $0[id] = continuation }
            guard HandsFreeService.shared.toAnyPhoneSpeaker(message) else {
                waiting.withLock { $0.removeValue(forKey: id) }?.resume(returning: nil)
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                waiting.withLock { $0.removeValue(forKey: id) }?.resume(returning: nil)
            }
        }
    }

    /// Does what was asked and says what came of it.
    static func perform(_ request: Request) async -> String {
        guard let current = await ask(["type": "get-volume"]) else {
            return "I can't reach the phone's volume. The phone app needs to be connected, with hands-free on."
        }
        guard let target = target(request, from: current) else { return "Volume is \(current)%." }
        if target == current {
            return current == 100 ? "Volume is already at the maximum." : "Volume is already \(current)%."
        }
        Log.log("phone volume: \(current)% → \(target)% asked")
        guard let now = await ask(["type": "set-volume", "level": Double(target) / 100]) else {
            return "I asked the phone for \(target)%, but it didn't answer."
        }
        Log.log("phone volume: the phone says \(now)%")
        if abs(now - target) <= 3 { return "Volume \(now)%." }
        if now == current { return "The phone didn't change its volume. It's still \(now)%." }
        return "I asked for \(target)%, and the phone is at \(now)%."
    }
}
