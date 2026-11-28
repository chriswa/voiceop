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
    /// word or alias they begin with — the first word only: "Control, what's
    /// Kevin doing" counts; "under control" and "controller" do not.
    /// `consumers`: each consumer's words, by name.
    static func addressee(of heard: String, among consumers: [String: [String]]) -> String? {
        guard let first = spokenWords(heard).first else { return nil }
        return consumers.keys.sorted().first { isWord(first, of: consumers[$0] ?? []) }
    }

    /// `text` with a leading word of `words` taken off, with the punctuation
    /// after it ("Control, what's Kevin doing?" → "what's Kevin doing?"); as it
    /// was when it does not begin with one. Empty when the word was all of it.
    static func body(_ text: String, words: [String]) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = spokenWords(trimmed).first, isWord(first, of: words) else { return trimmed }
        // Past the first word as written, then any separators after it.
        let scalars = Array(trimmed.unicodeScalars)
        let isWordScalar = { (s: Unicode.Scalar) in
            CharacterSet.letters.contains(s) || CharacterSet.decimalDigits.contains(s) || s == "'" || s == "\u{2019}" || s == "-"
        }
        var i = 0
        while i < scalars.count, !isWordScalar(scalars[i]) { i += 1 }
        while i < scalars.count, isWordScalar(scalars[i]) { i += 1 }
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
    ///   thing off" — the consumer is told to go quiet (to every consumer, said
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

    /// The command `text` — a whole transcript — is, if any. A leading word of
    /// `words` (the consumer's it was said to) is allowed.
    static func command(_ text: String, words: [String] = []) -> Command? {
        let said = phraseWords(body(text, words: words))
        if alwaysListeningPhrases.contains(said) { return .alwaysListening }
        if stopListeningPhrases.contains(said) { return .stopListening }
        if quietPhrases.contains(said) { return .quiet }
        return nil
    }

    /// A burst heard in split attention, without a consumer's word, against
    /// the quiet phrases said without one: `.whole` — a phrase and nothing
    /// else; `.start` — the start of one, as the first second of it may be all
    /// that was heard, so the whole burst is worth checking once it ends:
    /// "stop", "end" or "shut", or at least "let me". Nil otherwise.
    enum WakeFreeQuiet: String, Sendable { case whole, start }

    static func wakeFreeQuiet(_ heard: String) -> WakeFreeQuiet? {
        let words = phraseWords(heard)
        guard !words.isEmpty else { return nil }
        if quietPhrases.contains(words) { return .whole }
        // "Let" alone starts too much that is not "let me turn this off".
        if words == ["let"] { return nil }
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
