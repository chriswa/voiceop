import Foundation
import os

/// Voice Operator's own hands-free consumer, "Operator": the user asks it which
/// agents are listening, by voice. Registered like any client (its trigger word
/// is "operator"), but in-process: `HandsFreeService` hands it what it would
/// send a connection, on the service's queue.
///
/// - "Operator, list agents" (or "who's here") is answered at once, with no
///   model: just the other consumers' names.
/// - "Operator, dictate …" keeps the rest for the clipboard, where the user is
///   (`HandsFreeService.keepDictation`), and says nothing.
/// - Anything else goes to Haiku (`ClaudeSummarizer.askHaiku`) with every
///   consumer's description, for a sentence or two back.
///
/// It speaks where the user is (`UserSpeech`) — the Mac, or Voice Operator's
/// phone app — in its own voice, tagged as itself, so a cut-in over it reaches it
/// and it stops.
final class OperatorAgent: HandsFreeClientLink, @unchecked Sendable {
    static let name = "operator"
    /// How Apple's model hears "Operator" often enough to count as it: "Operators." (December 7).
    static let aliases = ["operators"]

    /// The other consumers, by spoken name, and what each said it is for. Read on the service's queue.
    var agents: () -> [(name: String, description: String?)] = { [] }
    /// The spoken name of the consumer the user is always listening to; nil in split attention.
    var attention: () -> String? = { nil }
    /// Words "Operator, dictate …" kept for the clipboard, where the user is (set by `HandsFreeService`).
    var keepDictation: (String) -> Void = { _ in }
    /// Turns hands-free off on every source (set by `HandsFreeService`, run on its queue).
    var turnOffHandsFree: () -> Void = {}
    /// The voice `HandsFreeVoices` gave it.
    var voice = KokoroSynthesizer.defaultVoiceID
    private let job = OSAllocatedUnfairLock<String?>(initialState: nil)
    /// Answers being worked out (Haiku asked, the reply not yet handed to speech): a restart waits
    /// for them, or the question is lost with the process (2026-12-08).
    private static let thinking = OSAllocatedUnfairLock(initialState: 0)
    static var isThinking: Bool { thinking.withLock { $0 > 0 } }
    /// Called (on any thread) when the last answer being worked out has been handed to speech.
    nonisolated(unsafe) static var onIdle: (@Sendable () -> Void)?

    func isPlaying(tailMs: Double) -> Bool { false }

    func send(_ message: [String: Any]) {
        switch message["type"] as? String {
        case "transcript":
            let body = (message["body"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            // "Operator, turn off hands-free" turns hands-free off altogether.
            if Self.turnsHandsFreeOff(body, command: message["command"] as? String, addressed: message["trigger"] is String) {
                speak("Hands-free off.")
                turnOffHandsFree()
                return
            }
            if let dictated = HandsFreePhrases.dictated(body) {
                if !dictated.isEmpty { keepDictation(dictated) }
                return
            }
            if let command = message["command"] as? String {
                if command == "quiet" { stop(heardUntil: nil) }
                return
            }
            answer(body, agents: agents(), attention: attention())
        case "cut-in":
            stop(heardUntil: (message["at"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) })
        default:
            break
        }
    }

    private func answer(_ question: String, agents: [(name: String, description: String?)], attention: String?) {
        if question.isEmpty { speak("Yes?"); return }
        if Self.isMicCheck(question) { speak("Mic check."); return }
        if let reply = Self.immediateReply(question, names: agents.map(\.name), attention: attention) {
            speak(reply)
            return
        }
        // "Operator, power" / "battery": the phone's and the AirPods' levels, no model.
        if DeviceBattery.isAsked(question) {
            Task { [weak self] in self?.speak(DeviceBattery.report(phone: DeviceBattery.phoneNow, airPods: DeviceBattery.airPodsNow())) }
            return
        }
        // "Operator, volume …": the phone's system volume, read or set, no model.
        if let request = PhoneVolume.request(question) {
            Task { [weak self] in
                let reply = await PhoneVolume.perform(request)
                await self?.say(reply)
            }
            return
        }
        Self.thinking.withLock { $0 += 1 }
        Task { [weak self] in
            defer {
                let idle = Self.thinking.withLock { count -> Bool in count -= 1; return count == 0 }
                if idle { Self.onIdle?() }
            }
            // Thinking: the sonar on the phone app, as for Control, until the answer plays.
            UserSpeech.working()
            // The batteries, for a question that asks after them some other way ("is my phone charged?").
            let devices = DeviceBattery.report(phone: DeviceBattery.phoneNow, airPods: DeviceBattery.airPodsNow())
            let prompt = Self.prompt(question, agents: agents, devices: devices)
            let reply = await ClaudeSummarizer.askHaiku(prompt, tag: "voiceop-operator")
            // Awaited, so the speech job exists before a waiting restart sees nothing thinking.
            await self?.say(reply ?? "Sorry, I couldn't get an answer just now.")
        }
    }

    /// "Operator, turn off hands-free" or "Operator, hands-free off" — nothing else: hands-free
    /// off — only when Operator is addressed by name. Not "stop listening": that is split attention,
    /// which a name gets you out of; off can't be undone by voice.
    static func turnsHandsFreeOff(_ body: String, command: String?, addressed: Bool) -> Bool {
        guard addressed else { return false }
        let q = body.lowercased().replacingOccurrences(of: "-", with: " ")
        return q.contains("hands free off") || q.contains("turn off hands free")
    }

    /// "Operator, ping" or "mic check" — as dictation writes it: "mike check", "MIC check",
    /// "M-I-C check", "M-I-K-E check", "microphone check" — and nothing else: answered "Mic check."
    static func isMicCheck(_ question: String) -> Bool {
        let said = HandsFreePhrases.withoutLeadIn(HandsFreePhrases.phraseWords(question))
        let mic: Set<[String]> = [["mic"], ["mike"], ["mick"], ["m", "i", "c"], ["m", "i", "k", "e"], ["microphone"]]
        if said == ["ping"] { return true }
        guard said.last == "check" || said.last == "checks" || said.last == "checking" else { return false }
        return mic.contains(Array(said.dropLast()))
    }

    /// What needs no model: listing who is here, and who has the user's attention.
    static func immediateReply(_ question: String, names: [String], attention: String? = nil) -> String? {
        let q = question.lowercased()
        if q.contains("attention") || q.contains("who am i talking to") || q.contains("who's listening to me") {
            return attention.map { "\($0) has your attention." }
                ?? "Nobody. Start with a name, or say always listening."
        }
        let listing = (q.contains("list") && q.contains("agent")) || q.contains("who's here") || q.contains("who is here")
            || q.contains("who's listening") || q.contains("who is listening")
        guard listing else { return nil }
        return namesSentence(names)
    }

    static func namesSentence(_ names: [String]) -> String {
        switch names.count {
        case 0: return "No agents are listening."
        case 1: return "Just \(names[0])."
        default: return names.dropLast().joined(separator: ", ") + " and \(names.last!)."
        }
    }

    static func prompt(_ question: String, agents: [(name: String, description: String?)], devices: String? = nil) -> String {
        let list = agents.isEmpty ? "(none)" : agents.map { "- \($0.name): \($0.description ?? "(no description)")" }
            .joined(separator: "\n")
        return """
        You are Operator, the voice of a speech service that several AI agents use to talk to the user. \
        Your answer is read aloud, so: one or two short spoken sentences, plain words, no markdown, no lists. \
        You can tell the user about the agents below — who they are and what each is working on — and \
        about their devices' batteries. Summarize; if there is more detail than fits, say they can ask \
        for more. If the question is about neither, say briefly that you only know which agents are \
        listening and how the batteries are.

        <agents>
        \(list)
        </agents>
        \(devices.map { "\n<batteries>\n\($0)\n</batteries>\n" } ?? "")

        The user said to you: \(question)
        """
    }

    private func speak(_ text: String) {
        Task { [weak self] in await self?.say(text) }
    }

    /// Wherever the user is: the phone app's speaker, or the Mac's (`UserSpeech`).
    private func say(_ text: String) async {
        let outcome = await UserSpeech.speak(parts: [.init(text: text, voice: voice)], client: Self.name)
        job.withLock { $0 = UserSpeech.id(outcome) }
    }

    private func stop(heardUntil: Date?) {
        guard let id = job.withLock({ id in defer { id = nil }; return id }) else { return }
        Task {
            if DeviceSpeech.owns(id) {
                _ = await DeviceSpeech.shared.cancel(id: id, heardUntil: heardUntil.map { $0.timeIntervalSince1970 * 1000 })
            } else {
                _ = await SpeechJobManager.shared.cancel(id: id, heardUntil: heardUntil)
            }
        }
    }
}
