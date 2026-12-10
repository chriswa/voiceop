import Foundation

/// What hands-free makes of the words it hears: which consumer they are
/// addressed to (a leading trigger word or alias), whether they were words at
/// all rather than a cough or filler, and whether they were one of the phrases
/// hands-free acts on itself, without waiting for any consumer (`OperatorCommand`).
///
/// Spaceterm used to judge all of this itself, behind `/v1/wake-word`
/// (`src/server/hands-free.ts`, `src/shared/control-shutdown.ts`); it moved here
/// with the rest of hands-free so that every consumer gets the same answers.
enum HandsFreePhrases {
    /// Sounds Apple's model writes down as words that are not anyone saying
    /// anything: filler, and what it hears in a cough or a breath. Speech made
    /// only of these does not start a dictation in always listening.
    static let ignoredWords: [String] = ["hmm", "hm", "mm", "mmm", "mhm", "uh", "um", "er", "ah", "uh-huh"]

    /// Lowercased words, punctuation dropped (apostrophes and hyphens kept; a
    /// curly apostrophe is a straight one).
    static func spokenWords(_ text: String) -> [String] {
        let kept = text.lowercased().replacingOccurrences(of: "\u{2019}", with: "'").unicodeScalars.map { scalar -> Character in
            CharacterSet.letters.contains(scalar) || CharacterSet.decimalDigits.contains(scalar)
                || scalar == "'" || scalar == "-" ? Character(scalar) : " "
        }
        return String(kept).split(whereSeparator: \.isWhitespace).map(String.init)
    }

    /// `words` with every ignored word or phrase ("thank you") taken out,
    /// wherever it falls. Longer phrases are tried first.
    static func withoutIgnored(_ words: [String], ignored: [String] = ignoredWords) -> [String] {
        let phrases = ignored.map(spokenWords).filter { !$0.isEmpty }.sorted { $0.count > $1.count }
        var out: [String] = []
        var i = 0
        while i < words.count {
            if let phrase = phrases.first(where: { phrase in
                phrase.indices.allSatisfy { i + $0 < words.count && words[i + $0] == phrase[$0] }
            }) {
                i += phrase.count
            } else {
                out.append(words[i])
                i += 1
            }
        }
        return out
    }

    // MARK: - Who it is for

    /// Whether `spoken` (one spoken word, lowercased) is one of a consumer's
    /// `words` — its trigger word and aliases, lowercased. "Control's", as
    /// dictation writes "Control is", counts as "control".
    static func isWord(_ spoken: String, of words: [String]) -> Bool {
        let spoken = spoken.hasSuffix("'s") ? String(spoken.dropLast(2)) : spoken
        return words.contains(spoken)
    }

    /// The consumer the words are addressed to, if any: the one whose trigger
    /// word or alias they begin with — the first word only, or the second after
    /// a greeting (`leadIns`): "Control, what's Kevin doing" and "Hey Control"
    /// count; "under control" and "controller" do not.
    /// `consumers`: each consumer's words, by name.
    static func addressee(of heard: String, among consumers: [String: [String]]) -> String? {
        let spoken = spokenWords(heard)
        guard let first = spoken.first else { return nil }
        if let found = consumers.keys.sorted().first(where: { isWord(first, of: consumers[$0] ?? []) }) { return found }
        // "Hey Control, …": a greeting first is passed over (2026-12-06).
        guard leadIns.contains(first), spoken.count > 1 else { return nil }
        return consumers.keys.sorted().first { isWord(spoken[1], of: consumers[$0] ?? []) }
    }

    /// Words said before a consumer's word that do not stop it counting as the first: "Hey Control".
    static let leadIns: Set<String> = ["hey", "hi", "okay", "ok"]

    /// How many leading words of `spoken` address one of `words`: 1 for the word itself, 2 for a
    /// lead-in then the word ("hey control"), 0 when it is not addressed to them.
    static func addressingWords(_ spoken: [String], words: [String]) -> Int {
        guard let first = spoken.first else { return 0 }
        if isWord(first, of: words) { return 1 }
        if leadIns.contains(first), spoken.count > 1, isWord(spoken[1], of: words) { return 2 }
        return 0
    }

    /// `text` with a leading word of `words` taken off, with the punctuation
    /// after it ("Control, what's Kevin doing?" → "what's Kevin doing?"); as it
    /// was when it does not begin with one. Empty when the word was all of it.
    static func body(_ text: String, words: [String]) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let count = addressingWords(spokenWords(trimmed), words: words)
        guard count > 0 else { return trimmed }
        return after(count, wordsOf: trimmed)
    }

    /// `text` past its first `count` words (as `spokenWords` counts them) and the separators after
    /// them, as written.
    static func after(_ count: Int, wordsOf text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Past the words as written, then any separators after them.
        let scalars = Array(trimmed.unicodeScalars)
        let isWordScalar = { (s: Unicode.Scalar) in
            CharacterSet.letters.contains(s) || CharacterSet.decimalDigits.contains(s) || s == "'" || s == "\u{2019}" || s == "-"
        }
        var i = 0
        for _ in 0..<count {
            while i < scalars.count, !isWordScalar(scalars[i]) { i += 1 }
            while i < scalars.count, isWordScalar(scalars[i]) { i += 1 }
        }
        while i < scalars.count, !isWordScalar(scalars[i]) { i += 1 }
        var rest = String.UnicodeScalarView()
        rest.append(contentsOf: scalars[i...])
        return String(rest)
    }

    // MARK: - What hands-free acts on itself: Operator's commands

    /// Every phrase that moves the user's attention is said to Operator, like a
    /// telephone operator (2026-12-07), so each works in every mode — "Operator"
    /// is a name, heard in split attention too — and nothing said to someone in
    /// the room sets one off. Only the whole utterance counts, a lead-in allowed
    /// before the name or the phrase ("Okay Operator, hang up"). The one
    /// exception is "call": "Operator, call Control, the build is broken" calls
    /// Control and gives it the rest, said in one breath (2026-12-08: a minute's
    /// message after "Operator, call Control" went to Operator and was lost).
    ///
    /// - `call(client)`: "Operator, call Control" — a line to that consumer:
    ///   always listening to it (the phone app's handset).
    /// - `hangUp`: "Operator, hang up", "disconnect", "end call" — back to split
    ///   attention (the walkie-talkie).
    ///
    /// The microphone and the speaker are two settings (2026-12-08). Stopped
    /// three ways, and only "Operator, unlock" brings both back:
    /// - `lock`: "Operator, lock", "stop", "stop conversation", "end
    ///   conversation", "shutdown" — the microphone locked and the speaker off.
    /// - `stopTalking`: the speaker off; the microphone as it was.
    /// - `stopListening`: the microphone locked; the speaker as it was.
    /// - `speakOnly`: "speak only", "speaking only" — speaker on, microphone locked.
    /// - `listenOnly`: "listen only", "listening only" — microphone on, speaker off.
    /// - `unlock`: both back, in split attention.
    /// A locked microphone hears nothing for the agents, but everything said
    /// to Operator; the speaker off, speech is refused, not held (it goes stale),
    /// and every consumer is told to go quiet.
    enum OperatorCommand: Equatable, Sendable {
        /// The consumer called, and what was said to it after its name, if anything.
        case call(String, message: String? = nil)
        /// "Operator, tell Control (that) …" / "ask Control …": the message to that consumer, and the
        /// user's attention left where it was (2026-12-08: "tell Control" went to Operator, which
        /// could only say it couldn't).
        case tell(String, message: String)
        case hangUp
        case lock
        case stopTalking
        case stopListening
        case speakOnly
        case listenOnly
        case unlock

        var name: String {
            switch self {
            case .call: "call"
            case .tell: "tell"
            case .hangUp: "hang-up"
            case .lock: "lock"
            case .stopTalking: "stop-talking"
            case .stopListening: "stop-listening"
            case .speakOnly: "speak-only"
            case .listenOnly: "listen-only"
            case .unlock: "unlock"
            }
        }

        /// What it leaves the microphone and the speaker as; nil, unchanged.
        var micLocked: Bool? {
            switch self {
            case .lock, .stopListening, .speakOnly: true
            case .listenOnly, .unlock: false
            default: nil
            }
        }

        var speakerOn: Bool? {
            switch self {
            case .lock, .stopTalking, .listenOnly: false
            case .speakOnly, .unlock: true
            default: nil
            }
        }

        /// Words for an agent: nothing an agent hears gets past a locked microphone.
        var reachesAgent: Bool {
            switch self {
            case .call, .tell: true
            default: false
            }
        }
    }

    /// What a consumer is told when the user locks: go quiet — its voice cut off — as the
    /// transcript's `command`.
    enum Command: String, Sendable {
        case quiet
    }

    static let hangUpPhrases: [[String]] = [["hang", "up"], ["disconnect"], ["end", "call"], ["end", "the", "call"]]
    static let lockPhrases: [[String]] = [
        // "Operator locking." as dictation wrote it (December 8); "locked" the same way.
        ["lock"], ["locking"], ["locked"],
        ["stop"], ["stop", "conversation"], ["stop", "the", "conversation"],
        ["end", "conversation"], ["end", "the", "conversation"],
        // "End conversation" as dictation often writes it.
        ["and", "conversation"], ["and", "the", "conversation"],
        // "shutdown", "shut down" and "shut-down" are how dictation writes it.
        ["shutdown"], ["shut", "down"],
    ]
    static let stopTalkingPhrases: [[String]] = [["stop", "talking"]]
    static let stopListeningPhrases: [[String]] = [["stop", "listening"]]
    static let speakOnlyPhrases: [[String]] = [["speak", "only"], ["speaking", "only"]]
    static let listenOnlyPhrases: [[String]] = [["listen", "only"], ["listening", "only"]]
    static let unlockPhrases: [[String]] = [["unlock"], ["unlocking"], ["unlocked"]]

    /// Lowercased letters-only words, "lemme" as dictation sometimes writes "let me".
    static func phraseWords(_ text: String) -> [String] {
        let kept = text.lowercased().unicodeScalars.map { CharacterSet.letters.contains($0) ? Character($0) : " " }
        return String(kept).split(whereSeparator: \.isWhitespace).flatMap { word -> [String] in
            word == "lemme" ? ["let", "me"] : [String(word)]
        }
    }

    /// A word said before a phrase that does not stop the phrase being all of
    /// the utterance: a greeting (`leadIns`) or filler (`ignoredWords`), as in
    /// "Operator, okay, hang up". One only, and only before more words.
    static let phraseLeadIns: Set<String> = leadIns.union(ignoredWords.filter { $0.allSatisfy(\.isLetter) })

    /// `said` (`phraseWords`) with one leading `phraseLeadIns` word dropped.
    static func withoutLeadIn(_ said: [String]) -> [String] {
        guard said.count > 1, let first = said.first, phraseLeadIns.contains(first) else { return said }
        return Array(said.dropFirst())
    }

    /// The command `text` — a whole transcript — gives Operator, if it is said to Operator by name
    /// (`operatorWords`). `consumers`: every consumer's words, by name, for "call …".
    static func operatorCommand(_ text: String, operatorWords: [String],
                                consumers: [String: [String]] = [:]) -> OperatorCommand? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard addressingWords(spokenWords(trimmed), words: operatorWords) > 0 else { return nil }
        let said = withoutLeadIn(phraseWords(body(trimmed, words: operatorWords)))
        if lockPhrases.contains(said) { return .lock }
        if stopTalkingPhrases.contains(said) { return .stopTalking }
        if stopListeningPhrases.contains(said) { return .stopListening }
        if speakOnlyPhrases.contains(said) { return .speakOnly }
        if listenOnlyPhrases.contains(said) { return .listenOnly }
        if unlockPhrases.contains(said) { return .unlock }
        if hangUpPhrases.contains(said) { return .hangUp }
        return call(body(trimmed, words: operatorWords), consumers: consumers)
    }

    /// Courtesy after "call Control" that is no message for it.
    static let callCourtesies: Set<String> = ["please", "thanks", "thank", "you"]

    static let relayVerbs: Set<String> = ["call", "tell", "ask"]

    /// "call Control" (a lead-in allowed before it), and whatever follows the name: a message for it,
    /// unless it is only filler or courtesy ("call Control please"). "tell Control …" and "ask
    /// Control …" the same, but only with a message, and a "that" after the name dropped.
    private static func call(_ body: String, consumers: [String: [String]]) -> OperatorCommand? {
        var words = spokenWords(body)
        var skipped = 0
        if words.count > 2, phraseLeadIns.contains(words[0]), relayVerbs.contains(words[1]) {
            words.removeFirst()
            skipped = 1
        }
        guard words.count >= 2, relayVerbs.contains(words[0]),
              let client = consumers.keys.sorted().first(where: { $0 != OperatorAgent.name && isWord(words[1], of: consumers[$0] ?? []) })
        else { return nil }
        let verb = words[0]
        var rest = Array(words.dropFirst(2))
        var taken = skipped + 2
        if verb != "call", rest.first == "that" {
            rest.removeFirst()
            taken += 1
        }
        let meant = withoutIgnored(rest).filter { !callCourtesies.contains($0) && !phraseLeadIns.contains($0) }
        guard !meant.isEmpty else { return verb == "call" ? .call(client) : nil }
        var message = after(taken, wordsOf: body)
        if let first = message.first, first.isLowercase { message = first.uppercased() + message.dropFirst() }
        return verb == "call" ? .call(client, message: message) : .tell(client, message: message)
    }

    /// What follows "dictate" in words said to Operator ("Operator, dictate see you at six" has the
    /// body "dictate see you at six"), for the clipboard; nil when they do not start with it. A
    /// lead-in before it is allowed; its first letter is capitalised unless the word is cased
    /// oddly ("iPhone"). As Spaceterm's `dictatedText`, which this replaces for the phone app.
    static func dictated(_ body: String) -> String? {
        var text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if let first = spokenWords(text).first, phraseLeadIns.contains(first),
           let range = text.range(of: #"^\W*\w+[\s,.!?:;…—–-]*"#, options: .regularExpression) {
            text = String(text[range.upperBound...])
        }
        guard let range = text.range(of: #"^dictate\b[\s,.!?:;…—–-]*"#, options: [.regularExpression, .caseInsensitive]) else { return nil }
        let rest = String(text[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = rest.first, first.isLowercase else { return rest }
        let second = rest.dropFirst().first
        if let second, second.isUppercase { return rest }
        return first.uppercased() + rest.dropFirst()
    }

    /// What can be said, for a screen to list (the phone app's): Operator's phrases, to be read at
    /// a glance. Kept beside the phrases it lists.
    static let spokenGuide: [[String: String]] = [
        // Synonyms share a row.
        ["group": "operator", "say": "Operator, call …"],
        ["group": "operator", "say": "Operator, tell …  ·  ask …"],
        ["group": "operator", "say": "Operator, hang up  ·  disconnect  ·  end call"],
        ["group": "operator", "say": "Operator, lock  ·  stop  ·  stop conversation  ·  end conversation  ·  shutdown"],
        ["group": "operator", "say": "Operator, stop talking"],
        ["group": "operator", "say": "Operator, stop listening"],
        ["group": "operator", "say": "Operator, speak only  ·  speaking only"],
        ["group": "operator", "say": "Operator, listen only  ·  listening only"],
        ["group": "operator", "say": "Operator, unlock"],
        ["group": "operator", "say": "Operator, dictate …"],
        ["group": "operator", "say": "Operator, power  ·  battery"],
        ["group": "operator", "say": "Operator, volume  ·  volume up  ·  volume down  ·  volume 40%"],
        ["group": "operator", "say": "Operator, ping  ·  mic check"],
        ["group": "operator", "say": "Operator, who's here?"],
        ["group": "operator", "say": "Operator, who has my attention?"],
        ["group": "operator", "say": "Operator, turn off hands-free"],
    ]

    /// What a check of a candidate clip came to.
    struct Verdict: Equatable, Sendable {
        /// The consumer it was addressed to, if any.
        var addressee: String?
        /// Real words, filler aside — what always listening needs.
        var words: Bool
    }

    static func judge(_ heard: String, consumers: [String: [String]]) -> Verdict {
        Verdict(addressee: addressee(of: heard, among: consumers),
                words: !withoutIgnored(spokenWords(heard)).isEmpty)
    }
}
