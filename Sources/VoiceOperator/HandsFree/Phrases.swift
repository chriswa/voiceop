import Foundation

/// What hands-free makes of the words it hears: which consumer they are
/// addressed to (a leading trigger word or alias), whether they were words at
/// all rather than a cough or filler, and whether they were one of the phrases
/// hands-free acts on itself, without waiting for any consumer (`Command`).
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
        // Past the addressing words as written, then any separators after them.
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

    // MARK: - What hands-free acts on itself

    /// A phrase hands-free acts on the moment the words are transcribed,
    /// without asking any consumer. Only the phrase on its own counts, never
    /// words inside a longer request, with or without a consumer's word first.
    ///
    /// - `alwaysListening`: "always listening", "always listen" or "sidebar"
    ///   — the consumer they are said to gets the always-listening focus.
    /// - `stopListening`: back to split attention.
    /// - `quiet`: "stop talking", "stop (the) conversation", "end (the)
    ///   conversation", "shutdown", "let me turn this off", "let me turn this
    ///   thing off" ("and conversation" as dictation writes "end conversation") — the consumer is told to go quiet (to every consumer, said
    ///   without a word), and attention goes back to split. Said without a
    ///   consumer's word, these are heard even in split attention.
    enum Command: String, Sendable {
        case alwaysListening = "always-listening"
        case stopListening = "stop-listening"
        case quiet
    }

    static let alwaysListeningPhrases: [[String]] = [["always", "listening"], ["always", "listen"], ["sidebar"], ["side", "bar"]]
    static let stopListeningPhrases: [[String]] = [["stop", "listening"]]
    static let quietPhrases: [[String]] = [
        ["stop", "talking"], ["stop", "conversation"], ["stop", "the", "conversation"],
        ["end", "conversation"], ["end", "the", "conversation"],
        // "End conversation" as dictation often writes it (2026-12-07); Spaceterm's list has it too.
        ["and", "conversation"], ["and", "the", "conversation"],
        // "shutdown", "shut down" and "shut-down" are how dictation writes it.
        ["shutdown"], ["shut", "down"],
        ["let", "me", "turn", "this", "off"], ["let", "me", "turn", "this", "thing", "off"],
    ]

    /// Lowercased letters-only words, "lemme" as dictation sometimes writes "let me".
    static func phraseWords(_ text: String) -> [String] {
        let kept = text.lowercased().unicodeScalars.map { CharacterSet.letters.contains($0) ? Character($0) : " " }
        return String(kept).split(whereSeparator: \.isWhitespace).flatMap { word -> [String] in
            word == "lemme" ? ["let", "me"] : [String(word)]
        }
    }

    /// A word said before a phrase that does not stop the phrase being all of
    /// the utterance: a greeting (`leadIns`) or filler (`ignoredWords`), as in
    /// "Okay, stop listening" or "Um, stop talking" (2026-12-07). One only, and
    /// only before more words: "Okay" alone stays "okay".
    static let phraseLeadIns: Set<String> = leadIns.union(ignoredWords.filter { $0.allSatisfy(\.isLetter) })

    /// `said` (`phraseWords`) with one leading `phraseLeadIns` word dropped.
    static func withoutLeadIn(_ said: [String]) -> [String] {
        guard said.count > 1, let first = said.first, phraseLeadIns.contains(first) else { return said }
        return Array(said.dropFirst())
    }

    /// The command `text` — a whole transcript — is, if any. A leading word of
    /// `words` (the consumer's it was said to) is allowed, and a lead-in
    /// before the phrase (`withoutLeadIn`) with or without one.
    static func command(_ text: String, words: [String] = []) -> Command? {
        let said = withoutLeadIn(phraseWords(body(text, words: words)))
        if alwaysListeningPhrases.contains(said) { return .alwaysListening }
        if stopListeningPhrases.contains(said) { return .stopListening }
        if quietPhrases.contains(said) { return .quiet }
        return nil
    }

    /// Operator's lock (2026-12-07), a level above split attention: "Operator,
    /// lock" drops every word but "Operator, unlock" until it is said. Said to
    /// Operator by name only — a bare "unlock" is just words, which a lock
    /// drops — and, like a command, only as the whole utterance, a lead-in
    /// allowed before the name or the word ("Okay Operator, unlock").
    enum Lock: String, Sendable {
        case lock, unlock
    }

    /// The lock `text` — a whole transcript — asks for, if it is said to Operator (`operatorWords`).
    static func lock(_ text: String, operatorWords: [String]) -> Lock? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard addressingWords(spokenWords(trimmed), words: operatorWords) > 0 else { return nil }
        switch withoutLeadIn(phraseWords(body(trimmed, words: operatorWords))) {
        case ["lock"]: return .lock
        case ["unlock"]: return .unlock
        default: return nil
        }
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

    /// What can be said, for a screen to list (the phone app's): each phrase as said, and what it
    /// does. `{name}` stands for a consumer's word. Kept beside the phrases it describes.
    static let spokenGuide: [[String: String]] = [
        ["say": "{name}, …", "does": "Talk to that agent. In split attention, every request starts with its name."],
        ["say": "Always listening  ·  sidebar", "does": "Everything you say goes to the agent you last named, no name needed."],
        ["say": "Stop listening", "does": "Split attention: only words that start with a name are heard."],
        ["say": "Stop talking  ·  end conversation  ·  shutdown  ·  let me turn this off",
         "does": "The agent goes quiet at once, and you are in split attention. Works without a name."],
        ["say": "Operator, lock", "does": "Ignore everything until \"Operator, unlock\" — for stray voices."],
        ["say": "Operator, unlock", "does": "Back to split attention."],
        ["say": "Operator, dictate …", "does": "Keep the words for the clipboard instead of sending them to anyone."],
        ["say": "Operator, who's here?", "does": "Which agents are listening, and their names."],
        ["say": "Operator, who has my attention?", "does": "Who your words go to without a name."],
        ["say": "Operator, turn off hands-free", "does": "Hands-free off on every device."],
        ["say": "Okay / hey / um before any of these", "does": "Ignored: \"Okay, stop listening\" works."],
    ]

    /// A burst heard in split attention, without a consumer's word, against
    /// the quiet phrases said without one: `.whole` — a phrase and nothing
    /// else; `.start` — the start of one, as the first second of it may be all
    /// that was heard, so the whole burst is worth checking once it ends:
    /// "stop", "end" or "shut", or at least "let me". Nil otherwise.
    enum WakeFreeQuiet: String, Sendable { case whole, start }

    static func wakeFreeQuiet(_ heard: String) -> WakeFreeQuiet? {
        let words = withoutLeadIn(phraseWords(heard))
        guard !words.isEmpty else { return nil }
        if quietPhrases.contains(words) { return .whole }
        // "Let" alone starts too much that is not "let me turn this off".
        if words == ["let"] { return nil }
        // Nor "and", which starts far more than "and conversation".
        if words == ["and"] { return nil }
        return quietPhrases.contains { $0.count > words.count && Array($0.prefix(words.count)) == words } ? .start : nil
    }

    /// What a check of a candidate clip came to.
    struct Verdict: Equatable, Sendable {
        /// The consumer it was addressed to, if any.
        var addressee: String?
        /// Real words, filler aside — what always listening needs.
        var words: Bool
        var quiet: WakeFreeQuiet?
    }

    static func judge(_ heard: String, consumers: [String: [String]]) -> Verdict {
        Verdict(addressee: addressee(of: heard, among: consumers),
                words: !withoutIgnored(spokenWords(heard)).isEmpty,
                quiet: wakeFreeQuiet(heard))
    }
}
