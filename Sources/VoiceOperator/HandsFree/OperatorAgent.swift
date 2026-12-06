import Foundation
import os

/// Voice Operator's own hands-free consumer, "Operator": the user asks it which
/// agents are listening, by voice. Registered like any client (its trigger word
/// is "operator"), but in-process: `HandsFreeService` hands it what it would
/// send a connection, on the service's queue.
///
/// - "Operator, list agents" (or "who's here") is answered at once, with no
///   model: just the other consumers' names.
/// - Anything else goes to Haiku (`ClaudeSummarizer.askHaiku`) with every
///   consumer's description, for a sentence or two back.
///
/// It speaks on the Mac in its own voice, tagged as itself, so a cut-in over it
/// reaches it and it stops.
final class OperatorAgent: HandsFreeClientLink, @unchecked Sendable {
    static let name = "operator"

    /// The other consumers, by spoken name, and what each said it is for. Read on the service's queue.
    var agents: () -> [(name: String, description: String?)] = { [] }
    /// The spoken name of the consumer the user is always listening to; nil in split attention.
    var attention: () -> String? = { nil }
    /// Turns hands-free off on every source (set by `HandsFreeService`, run on its queue).
    var turnOffHandsFree: () -> Void = {}
    /// The voice `HandsFreeVoices` gave it.
    var voice = KokoroSynthesizer.defaultVoiceID
    private let job = OSAllocatedUnfairLock<String?>(initialState: nil)

    func isPlaying(tailMs: Double) -> Bool { false }

    func send(_ message: [String: Any]) {
        switch message["type"] as? String {
        case "transcript":
            let body = (message["body"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            // "Operator, stop listening" (said to Operator by name) turns hands-free off altogether;
            // plain "stop listening" stays what it was, split attention.
            if Self.turnsHandsFreeOff(body, command: message["command"] as? String, addressed: message["trigger"] is String) {
                speak("Hands-free off.")
                turnOffHandsFree()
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
        if let reply = Self.immediateReply(question, names: agents.map(\.name), attention: attention) {
            speak(reply)
            return
        }
        let prompt = Self.prompt(question, agents: agents)
        Task { [weak self] in
            let reply = await ClaudeSummarizer.askHaiku(prompt, tag: "voiceop-operator")
            self?.speak(reply ?? "Sorry, I couldn't get an answer just now.")
        }
    }

    /// "Operator, stop listening", "Operator, turn off hands-free", "Operator, hands-free off",
    /// "Operator, go to sleep": hands-free off — only when Operator is addressed by name.
    static func turnsHandsFreeOff(_ body: String, command: String?, addressed: Bool) -> Bool {
        guard addressed else { return false }
        if command == "stop-listening" { return true }
        let q = body.lowercased().replacingOccurrences(of: "-", with: " ")
        return q.contains("hands free off") || q.contains("turn off hands free") || q.contains("stop hands free")
            || q.contains("go to sleep")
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

    static func prompt(_ question: String, agents: [(name: String, description: String?)]) -> String {
        let list = agents.isEmpty ? "(none)" : agents.map { "- \($0.name): \($0.description ?? "(no description)")" }
            .joined(separator: "\n")
        return """
        You are Operator, the voice of a speech service that several AI agents use to talk to the user. \
        Your answer is read aloud, so: one or two short spoken sentences, plain words, no markdown, no lists. \
        You can only tell the user about the agents below — who they are and what each is working on. \
        Summarize; if there is more detail than fits, say they can ask for more. If the question is not \
        about the agents, say briefly that you only know which agents are listening.

        <agents>
        \(list)
        </agents>

        The user said to you: \(question)
        """
    }

    private func speak(_ text: String) {
        let voice = voice
        Task { [weak self] in
            let result = await SpeechJobManager.shared.enqueue(parts: [.init(text: text, voice: voice)], client: Self.name)
            self?.job.withLock { $0 = result?.id }
        }
    }

    private func stop(heardUntil: Date?) {
        guard let id = job.withLock({ id in defer { id = nil }; return id }) else { return }
        Task { _ = await SpeechJobManager.shared.cancel(id: id, heardUntil: heardUntil) }
    }
}
