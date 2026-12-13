import XCTest
@testable import VoiceOperator

/// "Speech" is a 200 Hz tone at about −20 dBFS, "quiet" a room's hiss, and
/// "roar" loud white noise. The fake speech detector tells them apart as the
/// real one does: loud and tonal is speech, loud and hissing is not.
/// Ported from Spaceterm's `src/mobile/hands-free.test.ts`.
private enum Sound {
    static let rate = 16_000
    nonisolated(unsafe) static var seed: Int = 7
    static func noise() -> Double {
        seed = (seed * 16807) % 2147483647
        return Double(seed) / 2147483647 * 2 - 1
    }
    static func quiet(_ ms: Int) -> [Int16] { (0..<(ms * rate / 1000)).map { _ in Int16(noise() * 10) } }
    static func roar(_ ms: Int) -> [Int16] { (0..<(ms * rate / 1000)).map { _ in Int16(noise() * 8000) } }
    static func speech(_ ms: Int) -> [Int16] {
        (0..<(ms * rate / 1000)).map { Int16(sin(2 * Double.pi * 200 * Double($0) / Double(rate)) * 4000) }
    }
}

private final class FakeDetector: FrameScorer {
    let name = "fake"
    func score(_ frame: [Int16]) throws -> Float {
        var crossings = 0
        var energy = 0.0
        for i in frame.indices {
            energy += Double(frame[i]) * Double(frame[i])
            if i > 0, (frame[i] >= 0) != (frame[i - 1] >= 0) { crossings += 1 }
        }
        let loud = (energy / Double(frame.count)).squareRoot() > 500
        return loud && Double(crossings) / Double(frame.count) < 0.15 ? 0.95 : 0.03
    }
    func reset() {}
}

private final class Harness {
    /// What Apple's model "hears" in each check, numbered from 0.
    var heard: (Int) -> String = { _ in "Control, what is Kevin doing?" }
    var transcript = "Control, what is Kevin doing?"
    /// The word timings each dictation's transcript comes with.
    var words: [TranscribedWord]?
    /// Hold checks until `answerChecks`: the Mac taking its time.
    var slowChecks = false
    /// Transcriptions that never answer: a stuck provider.
    var stuckTranscriptions = false
    var state = HandsFreeEngine.SourceState()

    var checks: [Int] = []
    var events: [HandsFreeEngine.Outgoing] = []
    var records: [(String, [String: Any])] = []
    var dictations: [FakeDictation] = []
    private var heldChecks: [() -> Void] = []
    private var queued: [() -> Void] = []
    private var timers: [FakeTimer] = []
    private var clock = 1_000_000.0
    var engine: HandsFreeEngine!
    /// turn-1-mini's stand-in, when a test wants one.
    var miniFactory: (() -> HandsFreeEngine.ContinuousTurn)?
    /// What counts as our own voice, heard through it.
    var isEcho: (String) -> Bool = { _ in false }
    /// Each change to the user's attention the engine made, for other sources to follow.
    var focusChanges: [String?] = []
    /// Each lock or unlock the engine made, for other sources to follow.
    var lockChanges: [Bool] = []
    /// Operator's commands and lock changes, in the order the engine told of them.
    var told: [String] = []

    final class FakeDictation: HandsFreeEngine.Dictation {
        let backlogSeconds: Double
        var finished = false
        var cancelled = false
        /// Samples fed after the backlog.
        var appended = 0
        let text: () -> String
        let run: (@escaping () -> Void) -> Void
        /// The word timings the transcript comes with.
        var words: [TranscribedWord]?
        init(backlog: Int, text: @escaping () -> String, run: @escaping (@escaping () -> Void) -> Void) {
            backlogSeconds = Double(backlog) / Double(Sound.rate)
            self.text = text
            self.run = run
        }
        func append(_ pcm: [Int16]) { appended += pcm.count }
        func finish(_ done: @escaping (Result<Transcript, Error>) -> Void) {
            finished = true
            let text = text()
            run { [words] in done(.success(Transcript(text: text, words: words))) }
        }
        func cancel() { cancelled = true }
    }

    final class FakeTimer: HandsFreeEngine.Timer {
        let due: Double
        let block: () -> Void
        var cancelled = false
        init(due: Double, block: @escaping () -> Void) { self.due = due; self.block = block }
        func cancel() { cancelled = true }
    }

    init(justTurnedOn: Bool = false, configure: (Harness) -> Void = { _ in }) {
        // Every harness hears the same noise, whatever ran before it: timings are compared across harnesses.
        Sound.seed = 7
        configure(self)
        let deps = HandsFreeEngine.Deps(
            check: { [unowned self] clip, done in
                let n = checks.count
                checks.append(clip.count)
                let answer = HandsFreeEngine.CheckAnswer.heard(heard(n))
                if slowChecks { heldChecks.append { done(answer) } } else { queued.append { done(answer) } }
            },
            beginDictation: { [unowned self] _, backlog in
                let d = FakeDictation(backlog: backlog.count, text: { [unowned self] in transcript },
                                      run: { [unowned self] in if !stuckTranscriptions { queued.append($0) } })
                d.words = words
                dictations.append(d)
                return d
            },
            after: { [unowned self] ms, block in
                let timer = FakeTimer(due: clock + ms, block: block)
                timers.append(timer)
                return timer
            },
            now: { [unowned self] in clock },
            emit: { [unowned self] in events.append($0) },
            record: { [unowned self] kind, detail in records.append((kind, detail)) },
            log: { _ in },
            continuousTurn: { [unowned self] in miniFactory?() },
            isEcho: { [unowned self] in isEcho($0) },
            focusChanged: { [unowned self] in focusChanges.append($0) },
            lockChanged: { [unowned self] in lockChanges.append($0); told.append("lock:\($0)") },
            operatorCommanded: { [unowned self] in told.append("command:\($0.name)") })
        engine = HandsFreeEngine(owner: "spaceterm", words: ["control", "patrol"], scorer: FakeDetector(), deps: deps)
        engine.sourceState = { [unowned self] in state }
        engine.sourceStarted()
        settle()
        if !justTurnedOn {
            // Split attention: a consumer's word needed.
            engine.setFocus(nil, why: "test")
            events.removeAll()
            records.removeAll()
            focusChanges.removeAll()
        }
    }

    /// One utterance: what the check hears at its start, and the whole transcript.
    func say(_ text: String, start: String? = nil) {
        heard = { _ in start ?? text }
        transcript = text
        hear(Sound.quiet(1000), Sound.speech(1500), Sound.quiet(3500))
    }

    /// Feed audio in microphone-sized blocks, running what the engine's
    /// dependencies answered between them.
    func hear(_ parts: [Int16]...) {
        for part in parts {
            var i = 0
            while i < part.count {
                engine.push(Array(part[i..<min(i + 1600, part.count)]))
                clock += 100
                settle()
                i += 1600
            }
        }
    }

    func settle() {
        while !queued.isEmpty {
            let next = queued.removeFirst()
            next()
        }
        let due = timers.filter { !$0.cancelled && $0.due <= clock }
        timers.removeAll { timer in due.contains { $0 === timer } }
        for timer in due { timer.block() }
        if !queued.isEmpty { settle() }
    }

    /// Audio delivered all at once: the clock does not move while it arrives (a stalled stream catching up).
    func hearBurst(_ part: [Int16]) {
        var i = 0
        while i < part.count {
            engine.push(Array(part[i..<min(i + 1600, part.count)]))
            settle()
            i += 1600
        }
    }

    /// Let `ms` pass with no audio.
    func elapse(_ ms: Double) {
        clock += ms
        settle()
    }

    func answerChecks() {
        let held = heldChecks
        heldChecks.removeAll()
        for answer in held { answer() }
        settle()
    }

    var cues: [String] {
        events.compactMap { if case .cue(let cue) = $0.event { return cue.rawValue }; return nil }
    }
    /// Cues and who they went to: nil is the source's owner.
    var cueTargets: [String?] {
        events.compactMap { if case .cue = $0.event { return $0.client }; return nil }
    }
    var transcripts: [(text: String, interrupted: Bool, command: HandsFreePhrases.Command?, body: String, trigger: String?,
                       client: String?)] {
        events.compactMap {
            if case .transcript(let text, let trigger, let body, let interrupted, _, let command, _) = $0.event {
                return (text, interrupted, command, body, trigger, $0.client)
            }
            return nil
        }
    }
    var timings: [HandsFreeEngine.TranscriptTiming?] {
        events.compactMap { if case .transcript(_, _, _, _, _, _, let timing) = $0.event { return timing }; return nil }
    }
    var cutIns: [Int] { events.compactMap { if case .cutIn(let ms) = $0.event { return ms }; return nil } }
    var ducks: [Bool] { events.compactMap { if case .duck(let on) = $0.event { return on }; return nil } }
    var phase: HandsFreeEngine.Phase { engine.phase }
    var lastState: (conversation: Bool, focus: String?)? {
        for e in events.reversed() {
            if case .state(_, let c, _, _, let focus, _) = e.event { return (c, focus) }
        }
        return nil
    }
    var conversation: Bool { lastState?.conversation ?? false }
    /// Each change in why it stands aside, as the states sent said it ("-" for listening).
    var standingAside: [String] {
        var out: [String] = []
        for e in events {
            guard case .state(_, _, _, let aside, _, _) = e.event else { continue }
            let now = aside?.rawValue ?? "-"
            if out.last != now { out.append(now) }
        }
        return out
    }
    func recorded(_ kind: String) -> [[String: Any]] { records.filter { $0.0 == kind }.map(\.1) }
}

final class HandsFreeEngineTests: XCTestCase {
    private func harness(justTurnedOn: Bool = false, _ configure: (Harness) -> Void = { _ in }) -> Harness {
        Harness(justTurnedOn: justTurnedOn, configure: configure)
    }

    func testDeafSourceIsRecordedAfterFiveSeconds() {
        let h = harness(justTurnedOn: true)
        h.elapse(5000)
        XCTAssertEqual(h.recorded("deaf").count, 1)
        let heard = harness(justTurnedOn: true)
        heard.hear(Sound.quiet(100))
        heard.elapse(5000)
        XCTAssertEqual(heard.recorded("deaf").count, 0)
    }

    func testTriggerSaidStraightThroughIsDictatedFromItsFirstSyllableAndEndedByQuiet() {
        let h = harness()
        XCTAssertEqual(h.phase, .listening)
        h.hear(Sound.quiet(1500), Sound.speech(1500))
        XCTAssertEqual(h.checks.count, 1)
        XCTAssertEqual(h.phase, .hearing)
        XCTAssertGreaterThan(h.dictations[0].backlogSeconds, 1)
        h.hear(Sound.speech(1500), Sound.quiet(3500))
        XCTAssertEqual(h.transcripts.map(\.text), ["Control, what is Kevin doing?"])
        XCTAssertEqual(h.transcripts.first?.body, "what is Kevin doing?")
        XCTAssertEqual(h.transcripts.first?.trigger, "control")
        // Split attention still: the next words need "Control" too, and the cue says so.
        XCTAssertEqual(h.cues, ["dictationStart", "splitAttention"])
        XCTAssertEqual(h.cueTargets, [nil, nil], "the source's owner plays them")
        XCTAssertEqual(HandsFreeEngine.Cue.dictationStart.haptic, "tap")
        XCTAssertEqual(HandsFreeEngine.Cue.alwaysListening.haptic, "double")
        XCTAssertEqual(HandsFreeEngine.Cue.splitAttention.haptic, "triple")
        XCTAssertEqual(h.phase, .listening)
    }

    func testTurnOneMiniEndsTheTurnHalfASecondAfterItCrosses() {
        let h = harness()
        h.miniFactory = { FakeMini() }
        h.hear(Sound.quiet(1500), Sound.speech(2000), Sound.quiet(500))
        XCTAssertEqual(h.recorded("mini-ending").last?["outcome"] as? String, "crossed")
        XCTAssertEqual(h.transcripts.count, 0, "crossed, but held")
        h.hear(Sound.quiet(700))
        XCTAssertEqual(h.transcripts.count, 1)
        let ended = h.recorded("mini-ending").last
        XCTAssertEqual(ended?["outcome"] as? String, "ended")
        XCTAssertGreaterThanOrEqual(ended?["afterMs"] as? Int ?? 0, 500)
        XCTAssertEqual(h.recorded("ended").last?["reason"] as? String, "mini")
    }

    func testSpeechInTheHalfSecondCancelsTurnOneMinisEnding() {
        let h = harness()
        h.miniFactory = { FakeMini() }
        h.hear(Sound.quiet(1500), Sound.speech(2000), Sound.quiet(450))
        XCTAssertEqual(h.recorded("mini-ending").last?["outcome"] as? String, "crossed")
        h.hear(Sound.speech(800))
        XCTAssertEqual(h.recorded("mini-ending").last?["outcome"] as? String, "cancelled")
        XCTAssertEqual(h.phase, .hearing)
        XCTAssertEqual(h.transcripts.count, 0)
        h.hear(Sound.quiet(1500))
        XCTAssertEqual(h.recorded("ended").last?["reason"] as? String, "mini")
        XCTAssertEqual(h.recorded("mini-ending").last?["cancelledBefore"] as? Int, 1)
    }

    func testWaitsThroughAnUnfinishedPauseUntilPatienceRunsOut() {
        let h = harness()
        h.hear(Sound.quiet(1500), Sound.speech(2500), Sound.quiet(1000), Sound.speech(1500), Sound.quiet(1000))
        XCTAssertEqual(h.transcripts.count, 0)
        XCTAssertEqual(h.phase, .hearing)
        h.hear(Sound.quiet(2500))
        XCTAssertEqual(h.transcripts.count, 1)
    }

    /// turn-1-mini's stand-in: low while it hears speech, climbing through silence.
    private final class FakeMini: HandsFreeEngine.ContinuousTurn {
        var quiet = 0
        func push(_ pcm: [Int16]) throws -> [Float] {
            var out: [Float] = []
            for frame in stride(from: 0, to: pcm.count - 319, by: 320) {
                let loud = pcm[frame..<frame + 320].contains { abs(Int($0)) > 1000 }
                quiet = loud ? 0 : quiet + 1
                // Its threshold about 180 ms into a silence, whatever the threshold.
                out.append(min(1, Float(quiet) / 9 * Float(TurnOneMini.threshold)))
            }
            return out
        }
    }

    func testTurnOneMiniIsShownAndRecordedPerPause() {
        let h = harness()
        h.miniFactory = { FakeMini() }
        h.hear(Sound.quiet(1500), Sound.speech(2000), Sound.quiet(650))
        var gauge: HandsFreeEngine.Gauge?
        for e in h.events.reversed() { if case .gauge(let g) = e.event { gauge = g; break } }
        XCTAssertNotNil(gauge?.mini)
        XCTAssertGreaterThan(gauge?.miniPeak ?? 0, TurnOneMini.threshold, "it climbed through the pause")
        XCTAssertEqual(gauge?.miniThreshold, TurnOneMini.threshold)
        XCTAssertEqual(h.transcripts.count, 0, "crossed, and held")
        h.hear(Sound.speech(500))
        let pause = h.recorded("pause").last
        XCTAssertEqual(pause?["outcome"] as? String, "resumed")
        XCTAssertGreaterThan(pause?["miniPeak"] as? Double ?? 0, TurnOneMini.threshold)
        XCTAssertNotNil(pause?["silenceMs"])
        XCTAssertNotNil(pause?["miniCrossedMs"], "when it first reached its threshold")
        XCTAssertLessThan(pause?["miniCrossedMs"] as? Int ?? .max, pause?["miniPeakMs"] as? Int ?? 0)
        h.hear(Sound.quiet(4000))
        XCTAssertEqual(h.recorded("pause").last?["outcome"] as? String, "mini")
    }

    func testRecordsWhenEachDictationsSpeechStartedAndEndedAndTheGapBetweenThem() {
        let h = harness { $0.heard = { _ in "Control, more" } }
        h.miniFactory = { FakeMini() }
        h.hear(Sound.quiet(1500), Sound.speech(2000), Sound.quiet(1200))
        let ended = h.recorded("ended").last
        XCTAssertEqual(ended?["reason"] as? String, "mini")
        XCTAssertEqual(Double(ended?["speechMs"] as? Int ?? 0), 2000, accuracy: 250)
        // Straight on again, in the window: the gap says the last one was ended too early.
        h.hear(Sound.quiet(1200), Sound.speech(1500), Sound.quiet(1200))
        let started = h.recorded("started").last
        XCTAssertEqual(started?["previousEndedBy"] as? String, "mini")
        XCTAssertEqual(Double(started?["gapFromPreviousMs"] as? Int ?? 0), 2400, accuracy: 300, "the 1.2 s pause that ended it, then 1.2 s")
        XCTAssertNil(h.recorded("started").first?["gapFromPreviousMs"])
    }

    func testNotTheTriggerWordStartsNothing() {
        let h = harness { $0.heard = { _ in "It is under control" } }
        h.hear(Sound.quiet(1500), Sound.speech(1500), Sound.quiet(800))
        XCTAssertEqual(h.checks.count, 1)
        XCTAssertEqual(h.dictations.count, 0)
        XCTAssertEqual(h.cues, [], "ignored, silently: they are talking to someone else")
    }

    func testWhatWasHeardInsteadOfTheTriggerGoesToTheClients() {
        let h = harness { $0.heard = { _ in "Cod, what is Kevin doing?" } }
        h.hear(Sound.quiet(1500), Sound.speech(1500), Sound.quiet(800))
        let missed = h.events.compactMap { e -> (String, Bool, Bool)? in
            if case .notTrigger(let heard, let throughEcho, let echo) = e.event { return (heard, throughEcho, echo) }
            return nil
        }
        XCTAssertEqual(missed.map(\.0), ["Cod, what is Kevin doing?"])
        XCTAssertEqual(missed.first?.1, false)
        XCTAssertEqual(h.events.first { if case .notTrigger = $0.event { return true }; return false }?.client, nil,
                       "every client on the source: it was nobody's trigger word")
    }

    func testThroughOurVoiceWhatWasHeardIsSentMarked() {
        let h = harness {
            $0.heard = { _ in "Control is waiting" }
            $0.isEcho = { _ in true }
        }
        h.state.voiceOperatorSpeaking = true
        h.state.throughEcho = true
        h.hear(Sound.quiet(1500), Sound.speech(1500), Sound.quiet(800))
        XCTAssertTrue(h.events.contains { $0.event == .notTrigger(heard: "Control is waiting", throughEcho: true, echo: true) })
    }

    func testChecksOnlySpeechAfterAQuietSpell() {
        let h = harness { $0.heard = { _ in "Something else" } }
        h.hear(Sound.quiet(1500), Sound.speech(3000), Sound.quiet(400), Sound.speech(2000), Sound.quiet(300),
               Sound.speech(1000), Sound.quiet(400))
        XCTAssertEqual(h.checks.count, 1)
    }

    func testDeafWhileTheSourceSaysSoAndNeedsAQuietSpellAfter() {
        let h = harness()
        h.state.deaf = .init(why: "playing", cause: .speech)
        h.hear(Sound.quiet(1500), Sound.speech(1500), Sound.quiet(800))
        XCTAssertEqual(h.checks, [])
        h.state.deaf = nil
        h.hear(Sound.speech(1500), Sound.quiet(800))
        XCTAssertEqual(h.checks, [])
        h.hear(Sound.quiet(1000), Sound.speech(1500))
        XCTAssertEqual(h.checks.count, 1)
    }

    func testTellsTheClientWhileItStandsAsideAndWhy() {
        let h = harness()
        h.hear(Sound.quiet(500))
        h.state.deaf = .init(why: "Voice Operator speaking on speakers", cause: .speech)
        h.hear(Sound.quiet(1000))
        h.state.deaf = nil
        h.hear(Sound.quiet(500))
        h.state.deaf = .init(why: "a Fn dictation", cause: .dictation)
        h.hear(Sound.quiet(500))
        h.state.deaf = nil
        h.hear(Sound.quiet(500))
        XCTAssertEqual(h.standingAside, ["speech", "-", "dictation", "-"])
        // Sent on change: one state each way, not one a frame.
        XCTAssertEqual(h.events.filter { if case .state = $0.event { return true }; return false }.count, 4)
    }

    func testStandingAsideGoesOnTheWire() {
        let aside = HandsFreeService.wire(.state(phase: .listening, conversation: false, checking: false, standingAside: .speech))
        XCTAssertEqual(aside["standingAside"] as? String, "speech")
        let listening = HandsFreeService.wire(.state(phase: .listening, conversation: false, checking: false))
        XCTAssertTrue(listening["standingAside"] is NSNull)
    }

    func testFocusGoesOnTheWire() {
        let always = HandsFreeService.wire(.state(phase: .listening, conversation: true, checking: false, focus: "spaceterm"))
        XCTAssertEqual(always["focus"] as? String, "spaceterm")
        XCTAssertEqual(always["conversation"] as? Bool, true)
        let split = HandsFreeService.wire(.state(phase: .listening, conversation: false, checking: false))
        XCTAssertTrue(split["focus"] is NSNull)
        XCTAssertNil(split["closesAt"])
        XCTAssertNil(split["pending"])
    }

    func testTheTriggerAloneWaitsForMoreThenSendsIt() {
        let h = harness { $0.transcript = "Control." }
        h.hear(Sound.quiet(1500), Sound.speech(500), Sound.quiet(2500))
        XCTAssertFalse(h.dictations[0].finished)
        h.hear(Sound.quiet(3000))
        XCTAssertTrue(h.dictations[0].finished)
        XCTAssertEqual(h.transcripts.map(\.text), ["Control."])
    }

    func testHearsTheTriggerInALoudRoom() {
        let h = harness()
        h.hear(Sound.roar(1500), Sound.speech(600), Sound.roar(800))
        XCTAssertEqual(h.checks.count, 1)
        XCTAssertEqual(h.dictations.count, 1)
    }

    func testAfterTheTriggerAloneTheTurnModelDoesNotEndThePause() {
        let h = harness { $0.transcript = "Control. What is Kevin doing?" }
        h.miniFactory = { FakeMini() }
        h.hear(Sound.quiet(1500), Sound.speech(600), Sound.quiet(3000))
        XCTAssertEqual(h.phase, .hearing, "turn-1-mini does not end it after the trigger word alone")
        h.hear(Sound.speech(1500), Sound.quiet(1200))
        XCTAssertEqual(h.transcripts.count, 1)
        XCTAssertEqual(h.recorded("ended").last?["reason"] as? String, "mini")
    }

    func testRecordsVerdictsNeverWords() {
        let h = harness { $0.heard = { _ in "nope" } }
        h.hear(Sound.quiet(1500), Sound.speech(1500), Sound.quiet(300), Sound.speech(800), Sound.quiet(800))
        XCTAssertEqual(h.recorded("speech").compactMap { $0["verdict"] as? String }, ["checked", "after-speech"])
        XCTAssertEqual(h.recorded("check").first?["match"] as? Bool, false)
        XCTAssertFalse(h.records.contains { $0.1.values.contains { ($0 as? String) == "nope" } })
    }

    func testListensThroughTheClientsVoiceDucksItAndCutsItOff() {
        let h = harness()
        h.state.clientSpeaking = true
        h.hear(Sound.quiet(1500), Sound.speech(1500))
        XCTAssertEqual(h.ducks.first, true)
        XCTAssertEqual(h.cutIns.count, 1)
        h.state.clientSpeaking = false
        h.hear(Sound.speech(1000), Sound.quiet(3500))
        XCTAssertEqual(h.transcripts.first?.interrupted, true)
    }

    func testRecordsPerReplyHowMuchOfTheClientsVoiceGotPastEchoCancellation() {
        // In the conversation window, where any words cut the client off.
        let h = harness(justTurnedOn: true) { $0.heard = { _ in "I hadn't finished." } }
        h.state.clientSpeaking = true
        h.hear(Sound.quiet(700), Sound.speech(1500), Sound.quiet(500))
        h.state.clientSpeaking = false
        h.hear(Sound.quiet(100))
        let echo = h.recorded("echo").first
        XCTAssertEqual(echo?["ducks"] as? Int, 1)
        XCTAssertEqual(echo?["cutIns"] as? Int, 1)
        XCTAssertGreaterThan(echo?["speechPercent"] as? Int ?? 0, 40)
        XCTAssertEqual(Double(echo?["firstSpeechMs"] as? Int ?? 0), 700, accuracy: 70)
        // In a call it is cut off as they begin, before the check; what they said is recorded after.
        let interrupt = h.recorded("interrupt").first
        XCTAssertEqual(interrupt?["mode"] as? String, "call")
        XCTAssertEqual(h.recorded("interrupt-checked").first?["heard"] as? String, "I hadn't finished.")
        XCTAssertEqual(Double(interrupt?["intoReplyMs"] as? Int ?? 0), 700, accuracy: 100)
        // A reply heard in silence: nothing got past.
        h.state.clientSpeaking = true
        h.hear(Sound.quiet(1000))
        h.state.clientSpeaking = false
        h.hear(Sound.quiet(100))
        XCTAssertEqual(h.recorded("echo").last?["speechPercent"] as? Int, 0)
        XCTAssertNil(h.recorded("echo").last?["firstSpeechMs"])
    }

    func testDatesTheCutToWhenTheyBeganTalking() {
        let h = harness { $0.slowChecks = true }
        h.state.clientSpeaking = true
        h.hear(Sound.quiet(1500), Sound.speech(1000))
        h.hear(Sound.speech(2000))
        XCTAssertEqual(h.cutIns, [])
        h.answerChecks()
        XCTAssertEqual(h.cutIns.count, 1)
        XCTAssertGreaterThanOrEqual(h.cutIns[0], 2900)
        XCTAssertLessThanOrEqual(h.cutIns[0], 3200)
    }

    func testCutsOffVoiceOperatorsSpeechToo_withNothingToDuck() {
        let h = harness { $0.slowChecks = true }
        h.state.voiceOperatorSpeaking = true
        h.hear(Sound.quiet(1500), Sound.speech(2000))
        h.answerChecks()
        XCTAssertEqual(h.cutIns.count, 1)
        XCTAssertGreaterThanOrEqual(h.cutIns[0], 1900)
        XCTAssertEqual(h.ducks, [])
    }

    func testCutInGoesToTheConsumerVoiceOperatorIsSpeakingFor() {
        let h = harness { $0.transcript = "Jarvis, hold on."; $0.heard = { _ in "Jarvis" } }
        h.engine.addClient("home", words: ["jarvis"])
        h.state.voiceOperatorSpeaking = true
        h.state.speakingClient = "home"
        h.hear(Sound.quiet(1500), Sound.speech(1500), Sound.quiet(3500))
        let targets = h.events.compactMap { if case .cutIn = $0.event { return $0.client ?? "owner" }; return nil }
        XCTAssertEqual(targets, ["home"], "home's voice was playing, so home is the one cut off")
        XCTAssertEqual(h.transcripts.map(\.client), ["home"])
        XCTAssertEqual(h.transcripts.map(\.interrupted), [true])
    }

    func testCutInForAConsumerNoLongerConnectedGoesToTheOwner() {
        let h = harness { $0.slowChecks = true }
        h.state.voiceOperatorSpeaking = true
        h.state.speakingClient = "gone"
        h.hear(Sound.quiet(1500), Sound.speech(2000))
        h.answerChecks()
        let targets = h.events.compactMap { if case .cutIn = $0.event { return $0.client ?? "owner" }; return nil }
        XCTAssertEqual(targets, ["owner"])
    }

    func testDucksForAnyoneSpeakingAndBackUpWhenItWasNotForTheClient() {
        let h = harness { $0.heard = { _ in "Something else" } }
        h.state.clientSpeaking = true
        h.hear(Sound.quiet(1500), Sound.speech(1500), Sound.quiet(1000))
        XCTAssertEqual(h.ducks, [true, false])
        XCTAssertEqual(h.cutIns, [])
    }

    func testCutOffThenNothingCaughtTheClientIsToldAndCarriesOn() {
        let h = harness { $0.transcript = "Control." }
        h.state.clientSpeaking = true
        h.hear(Sound.quiet(1500), Sound.speech(600), Sound.quiet(500))
        h.state.clientSpeaking = false
        h.hear(Sound.quiet(6000))
        XCTAssertEqual(h.cutIns.count, 1)
        XCTAssertEqual(h.transcripts.first?.interrupted, true)
    }

    // MARK: Attention

    func testAddressedWordsDoNotOpenAlwaysListening() {
        let h = harness()
        XCTAssertFalse(h.conversation)
        h.hear(Sound.quiet(1500), Sound.speech(1500), Sound.quiet(3500))
        XCTAssertEqual(h.transcripts.count, 1)
        XCTAssertFalse(h.conversation, "split attention: the next words need \"Control\" too")
        XCTAssertEqual(h.focusChanges, [])
    }

    func testHandsFreeComesOnAlwaysListeningToItsOwner() {
        let h = harness(justTurnedOn: true) { $0.heard = { _ in "What is Kevin doing?" }; $0.transcript = "What is Kevin doing?" }
        XCTAssertTrue(h.conversation)
        XCTAssertEqual(h.lastState?.focus, "spaceterm")
        XCTAssertEqual(h.focusChanges, ["spaceterm"], "for every other source to follow")
        XCTAssertEqual(h.cues.first, "ready")
        h.hear(Sound.quiet(1000), Sound.speech(1500), Sound.quiet(3500))
        XCTAssertEqual(h.transcripts.map(\.text), ["What is Kevin doing?"])
        XCTAssertNil(h.transcripts.first?.trigger)
        XCTAssertEqual(h.cues.last, "alwaysListening")
    }

    func testAlwaysListeningNeverLapsesByItself() {
        let h = harness(justTurnedOn: true)
        h.hear(Sound.quiet(60_000))
        h.elapse(600_000)
        XCTAssertTrue(h.conversation)
        XCTAssertEqual(h.cues, ["ready"])
    }

    func testSplitAttentionNeverOpensByItself() {
        let h = harness()
        for _ in 0..<3 { h.hear(Sound.quiet(1500), Sound.speech(1500), Sound.quiet(3500)) }
        h.elapse(600_000)
        XCTAssertFalse(h.conversation)
        XCTAssertEqual(h.cues.filter { $0 != "dictationStart" }, ["splitAttention", "splitAttention", "splitAttention"])
    }

    func testOperatorCallGivesTheAgentTheFocusWithItsCue() {
        let h = harness()
        h.engine.addClient(OperatorAgent.name, words: ["operator"])
        h.heard = { _ in "Operator, call Control." }
        h.transcript = "Operator, call Control."
        h.hear(Sound.quiet(1500), Sound.speech(1500), Sound.quiet(3500))
        XCTAssertTrue(h.conversation)
        XCTAssertEqual(h.focusChanges, ["spaceterm"])
        XCTAssertTrue(h.transcripts.isEmpty, "a command, not words for anyone")
        XCTAssertEqual(h.cues.last, "alwaysListening")
    }

    func testOperatorHangUpGoesToSplitAttentionWithItsCue() {
        let h = harness(justTurnedOn: true)
        h.engine.addClient(OperatorAgent.name, words: ["operator"])
        h.heard = { _ in "Operator, hang up" }
        h.transcript = "Operator, hang up."
        h.hear(Sound.quiet(1500), Sound.speech(1500), Sound.quiet(6000))
        XCTAssertFalse(h.conversation)
        XCTAssertEqual(h.focusChanges, ["spaceterm", nil])
        XCTAssertEqual(h.cues.last, "splitAttention")
        XCTAssertEqual(h.phase, .listening, "hands-free stays on")
    }

    func testBarePhrasesAreJustWords() {
        // December 7: every phrase that moves attention is said to Operator; bare, they are words.
        let h = harness(justTurnedOn: true) { $0.heard = { _ in "Stop listening" }; $0.transcript = "Stop listening." }
        h.hear(Sound.quiet(1000), Sound.speech(1200), Sound.quiet(3500))
        XCTAssertEqual(h.transcripts.last?.text, "Stop listening.")
        XCTAssertNil(h.transcripts.last?.command)
        XCTAssertTrue(h.conversation, "still always listening")
    }

    func testInSplitAttentionSpeechWithoutAWordIsIgnoredSilently() {
        let h = harness()
        notAddressed(h)
        notAddressed(h)
        XCTAssertEqual(h.cues, [])
        XCTAssertEqual(h.dictations.count, 0)
        XCTAssertEqual(h.recorded("not-addressed").count, 2)
        XCTAssertEqual(h.events.filter { if case .notTrigger = $0.event { return true }; return false }.count, 2,
                       "the client is still told of each")
    }

    func testAConsumerMovesAttentionWithoutACue() {
        let h = harness()
        h.engine.setFocus("spaceterm", why: "test")
        XCTAssertTrue(h.conversation)
        h.engine.setFocus(nil, why: "test")
        XCTAssertFalse(h.conversation)
        XCTAssertEqual(h.cues, [])
        XCTAssertEqual(h.focusChanges, [], "said from outside: not passed back out")
    }

    func testAttentionStaysThroughAStalledOrStoppedSource() {
        let h = harness()
        inConversation(h)
        h.engine.sourceStopped(final: false)
        h.elapse(60_000)
        XCTAssertTrue(h.conversation)
        h.engine.sourceStopped(final: true)
        XCTAssertEqual(h.engine.focus, "spaceterm", "attention is the user's, not the source's")
    }

    func testADropoutMidDictationIsPausedAndTheResentAudioFinishesItAsOne() {
        let h = harness()
        inConversation(h)
        h.transcript = "Is the build done yet, and did the tests pass?"
        h.hear(Sound.quiet(1000), Sound.speech(1500))
        XCTAssertEqual(h.phase, .hearing)
        let before = h.transcripts.count
        let dictations = h.dictations.count
        h.engine.sourcePaused()
        h.elapse(20_000)
        XCTAssertEqual(h.transcripts.count, before, "nothing sent while the link is down")
        XCTAssertFalse(h.dictations.last!.finished)
        h.engine.sourceStarted(reopened: true)
        // The phone sends the rest again, at once.
        h.hearBurst(Sound.speech(1500))
        h.hear(Sound.quiet(3500))
        XCTAssertEqual(h.dictations.count, dictations, "one dictation, not two")
        XCTAssertEqual(h.transcripts.dropFirst(before).map(\.text), ["Is the build done yet, and did the tests pass?"])
    }

    func testAPausedDictationThatNeverComesBackIsSentAsItWas() {
        let h = harness()
        inConversation(h)
        h.transcript = "Is the build"
        h.hear(Sound.quiet(1000), Sound.speech(1500))
        let before = h.transcripts.count
        h.engine.sourcePaused()
        h.engine.sourceStopped(final: true)
        h.settle()
        XCTAssertEqual(h.transcripts.dropFirst(before).map(\.text), ["Is the build"])
    }

    func testInACallSpeechCutsTheVoiceOffAtOnceBeforeAnyCheck() {
        let h = harness { $0.slowChecks = true; $0.heard = { _ in "Wait, no." }; $0.transcript = "Wait, no." }
        h.engine.setFocus("spaceterm", why: "test")
        XCTAssertTrue(h.conversation)
        h.state.clientSpeaking = true
        h.hear(Sound.quiet(1000), Sound.speech(400))
        XCTAssertEqual(h.cutIns.count, 1, "cut off within a word's worth of speech, the check not yet asked")
        XCTAssertLessThanOrEqual(h.cutIns[0], 400)
        h.state.clientSpeaking = false
        h.hear(Sound.speech(1100))
        h.answerChecks()
        h.hear(Sound.quiet(3500))
        XCTAssertEqual(h.cutIns.count, 1, "not cut again when the check comes back")
        XCTAssertEqual(h.transcripts.last?.text, "Wait, no.")
        XCTAssertEqual(h.transcripts.last?.interrupted, true)
    }

    func testInACallACutForNoWordsTellsTheVoiceToCarryOn() {
        let h = harness { $0.heard = { _ in "" } }
        h.engine.setFocus("spaceterm", why: "test")
        XCTAssertTrue(h.conversation)
        let before = h.transcripts.count
        h.state.clientSpeaking = true
        h.hear(Sound.quiet(1000), Sound.speech(400), Sound.quiet(1500))
        XCTAssertEqual(h.cutIns.count, 1)
        let told = h.transcripts.dropFirst(before)
        XCTAssertEqual(told.map(\.text), [""])
        XCTAssertEqual(told.map(\.interrupted), [true])
    }

    func testInSplitAttentionStraySpeechDoesNotCutTheVoiceOff() {
        let h = harness { $0.slowChecks = true; $0.heard = { _ in "Excuse me, sorry." } }
        XCTAssertFalse(h.conversation)
        h.state.clientSpeaking = true
        h.hear(Sound.quiet(1500), Sound.speech(1500))
        XCTAssertEqual(h.cutIns, [], "nothing before the check")
        h.answerChecks()
        h.hear(Sound.quiet(1000))
        XCTAssertEqual(h.cutIns, [], "no name: not for anyone")
    }

    func testWordsAlwaysListeningCutTheClientsVoiceOff() {
        let h = harness { $0.heard = { $0 == 0 ? "Control, what" : "No, stop." } }
        inConversation(h)
        h.state.clientSpeaking = true
        h.transcript = "No, stop."
        h.hear(Sound.quiet(1000), Sound.speech(1500))
        h.state.clientSpeaking = false
        h.hear(Sound.quiet(3500))
        XCTAssertEqual(h.cutIns.count, 1)
        XCTAssertEqual(h.transcripts.last?.text, "No, stop.")
        XCTAssertEqual(h.transcripts.last?.interrupted, true)
    }

    // MARK: - Word timings

    private let someWords = [TranscribedWord(word: "Control,", startMs: 0, endMs: 300),
                             TranscribedWord(word: "go", startMs: 400, endMs: 700)]

    func testATranscriptCarriesItsWordsDatedFromTheBacklogsFirstSample() throws {
        let h = harness { $0.words = someWords }
        h.hear(Sound.quiet(1500), Sound.speech(1500), Sound.quiet(3500))
        let timing = try XCTUnwrap(h.timings.first ?? nil)
        XCTAssertEqual(timing.words, someWords)
        // Audio arrives in real time and the harness's clock (1,000,000) first ticks after the first 100 ms, so
        // the speech, 1500 ms in, was at 1,001,400; the backlog starts just before it.
        XCTAssertLessThanOrEqual(timing.startedAt, 1_001_400)
        XCTAssertGreaterThan(timing.startedAt, 1_001_400 - 1000)
    }

    func testAudioThatStallsThenCatchesUpIsDatedByTheStreamNotItsArrival() throws {
        // The same audio twice: once in real time, once with the speech held up 2 s and then delivered at once.
        let steady = harness { $0.words = someWords }
        steady.hear(Sound.quiet(1000), Sound.speech(1500), Sound.quiet(3500))
        let stalled = harness { $0.words = someWords }
        stalled.hear(Sound.quiet(1000))
        stalled.elapse(2000)
        stalled.hearBurst(Sound.speech(1500))
        stalled.hear(Sound.quiet(3500))
        let a = try XCTUnwrap(steady.timings.first ?? nil), b = try XCTUnwrap(stalled.timings.first ?? nil)
        // It was 2000 ms late, minus the 1500 ms of audio the burst caught up, and later arrivals pinned that down.
        XCTAssertEqual(b.startedAt - a.startedAt, 500, accuracy: 1)
    }

    func testADictationThatLostAudioHasNoWordTimings() {
        let h = harness { $0.words = someWords }
        h.hear(Sound.quiet(1000), Sound.speech(2000))
        XCTAssertEqual(h.phase, .hearing)
        h.engine.gap()
        h.hear(Sound.speech(500), Sound.quiet(3500))
        XCTAssertEqual(h.transcripts.count, 1)
        XCTAssertNil(h.timings.first ?? nil)
    }

    func testNoWordTimingsWhenTheProviderHasNone() {
        let h = harness()
        h.hear(Sound.quiet(1000), Sound.speech(1500), Sound.quiet(3500))
        XCTAssertEqual(h.timings.count, 1)
        XCTAssertNil(h.timings.first ?? nil)
    }

    func testTheTranscriptOnTheWireCarriesItsWordsOnlyWhenTimed() {
        let bare = HandsFreeService.wire(.transcript(text: "hi", trigger: nil, body: "hi", interrupted: false, reason: "mini"))
        XCTAssertNil(bare["words"])
        XCTAssertNil(bare["startedAt"])
        XCTAssertTrue(bare["command"] is NSNull)
        XCTAssertEqual(bare["body"] as? String, "hi")
        let quiet = HandsFreeService.wire(.transcript(text: "Control, stop talking", trigger: "control", body: "stop talking",
                                                      interrupted: false, reason: "mini", command: .quiet))
        XCTAssertEqual(quiet["command"] as? String, "quiet")
        XCTAssertEqual(quiet["trigger"] as? String, "control")
        let timing = HandsFreeEngine.TranscriptTiming(startedAt: 5_000, words: [TranscribedWord(word: "hi", startMs: 40, endMs: 120)])
        let timed = HandsFreeService.wire(.transcript(text: "hi", trigger: nil, body: "hi", interrupted: false, reason: "mini", timing: timing))
        XCTAssertEqual(timed["startedAt"] as? Double, 5_000)
        let word = (timed["words"] as? [[String: Any]])?.first
        XCTAssertEqual(word?["word"] as? String, "hi")
        XCTAssertEqual(word?["startMs"] as? Int, 40)
        XCTAssertEqual(word?["endMs"] as? Int, 120)
    }

    private func inConversation(_ h: Harness) {
        h.hear(Sound.quiet(1500), Sound.speech(1500), Sound.quiet(3500))
        XCTAssertEqual(h.transcripts.count, 1)
        h.engine.setFocus("spaceterm", why: "test")
        XCTAssertTrue(h.conversation)
    }

    func testInTheWindowAnyWordsStartADictation() {
        let h = harness { $0.heard = { $0 == 0 ? "Control, what" : "Yes, and tell Evan" } }
        inConversation(h)
        h.transcript = "Yes, and tell Evan too."
        h.hear(Sound.quiet(1000), Sound.speech(1500), Sound.quiet(3500))
        XCTAssertEqual(h.transcripts.map(\.text).last, "Yes, and tell Evan too.")
    }

    func testIgnoresACoughInTheWindow() {
        let h = harness { $0.heard = { $0 == 0 ? "Control, what" : "Hmm." } }
        inConversation(h)
        h.hear(Sound.quiet(1000), Sound.speech(400), Sound.quiet(2000))
        XCTAssertEqual(h.checks.count, 2)
        XCTAssertEqual(h.dictations.count, 1)
    }

    func testAShortYesIsTheWholeAnswer() {
        let h = harness { $0.heard = { $0 == 0 ? "Control, what" : "Yes." } }
        inConversation(h)
        h.miniFactory = { FakeMini() }
        h.transcript = "Yes."
        h.hear(Sound.quiet(1000), Sound.speech(500), Sound.quiet(1200))
        XCTAssertEqual(h.transcripts.last?.text, "Yes.")
        XCTAssertEqual(h.recorded("ended").last?["reason"] as? String, "mini")
    }

    // MARK: Quiet phrases

    /// Speech heard in split attention that does not start with a consumer's word.
    private func notAddressed(_ h: Harness) {
        h.heard = { _ in "Sure, I can look" }
        h.hear(Sound.quiet(1000), Sound.speech(1500), Sound.quiet(3500))
    }







    // MARK: Turned off on purpose

    func testStopMidDictationSendsItsTranscriptThenStops() {
        let h = harness()
        h.hear(Sound.quiet(1500), Sound.speech(1500))
        XCTAssertEqual(h.phase, .hearing)
        var eventsWhenDone: Int?
        h.engine.stop { eventsWhenDone = h.events.count }
        h.settle()
        XCTAssertEqual(h.transcripts.map(\.text), ["Control, what is Kevin doing?"])
        let transcriptAt = h.events.firstIndex { if case .transcript = $0.event { return true }; return false }
        XCTAssertNotNil(eventsWhenDone)
        XCTAssertLessThan(transcriptAt!, eventsWhenDone!)
        XCTAssertEqual(h.recorded("ended").last?["reason"] as? String, "stopped")
        XCTAssertFalse(h.dictations[0].cancelled)
        XCTAssertEqual(h.phase, .off)
        // Audio after the stop is not dictated, and starts nothing.
        let appended = h.dictations[0].appended
        h.hear(Sound.speech(1500), Sound.quiet(3500))
        XCTAssertEqual(h.dictations[0].appended, appended)
        XCTAssertEqual(h.dictations.count, 1)
        XCTAssertEqual(h.transcripts.count, 1)
    }

    func testStopWhileListeningStopsAtOnce() {
        let h = harness()
        h.hear(Sound.quiet(1500))
        var done = false
        h.engine.stop { done = true }
        XCTAssertTrue(done)
        XCTAssertEqual(h.transcripts.count, 0)
        XCTAssertEqual(h.phase, .off)
    }

    func testStopGivesUpOnAStuckTranscription() {
        let h = harness { $0.stuckTranscriptions = true }
        h.hear(Sound.quiet(1500), Sound.speech(1500))
        var done = false
        h.engine.stop { done = true }
        h.elapse(HandsFreeEngine.stopTimeoutMs - 100)
        XCTAssertFalse(done)
        h.elapse(200)
        XCTAssertTrue(done)
        XCTAssertTrue(h.dictations[0].cancelled)
        XCTAssertEqual(h.transcripts.count, 0)
        XCTAssertEqual(h.phase, .off)
    }

    func testALostSourceMidDictationSendsWhatWasSaid() {
        // December 7: the phone app replaced mid-dictation, and 11 s of words were dropped.
        for final in [true, false] {
            let h = harness()
            h.hear(Sound.quiet(1500), Sound.speech(1500))
            XCTAssertEqual(h.phase, .hearing)
            h.engine.sourceStopped(final: final)
            h.settle()
            XCTAssertFalse(h.dictations[0].cancelled, "final: \(final)")
            XCTAssertTrue(h.dictations[0].finished, "final: \(final)")
            XCTAssertEqual(h.transcripts.count, 1, "final: \(final)")
            XCTAssertEqual(h.recorded("ended").last?["reason"] as? String, "source-lost")
            XCTAssertEqual(h.phase, .off)
        }
    }

    // MARK: Several clients on one source

    func testTheTriggerWordPicksTheClient() {
        let h = harness { $0.heard = { _ in "Jarvis, lights" }; $0.transcript = "Jarvis, lights on." }
        h.engine.addClient("home", words: ["jarvis"])
        h.hear(Sound.quiet(1500), Sound.speech(1500), Sound.quiet(3500))
        XCTAssertEqual(h.transcripts.map(\.client), ["home"])
        XCTAssertEqual(h.transcripts.first?.trigger, "jarvis")
        XCTAssertEqual(h.transcripts.first?.body, "lights on.")
        XCTAssertEqual(h.cueTargets.last, .some(nil), "the cue is the source's owner's to play")
    }

    func testAnAliasIsTheSameConsumer() {
        let h = harness { $0.heard = { _ in "Patrol, what is" }; $0.transcript = "Patrol, what is Kevin doing?" }
        h.hear(Sound.quiet(1500), Sound.speech(1500), Sound.quiet(3500))
        XCTAssertEqual(h.transcripts.map(\.client), ["spaceterm"])
        XCTAssertEqual(h.transcripts.first?.trigger, "control", "the trigger word, whichever word was said")
        XCTAssertEqual(h.transcripts.first?.body, "what is Kevin doing?")
    }

    func testAlwaysListeningToOneAnotherConsumersWordGoesToItAndTheFocusFollows() {
        let h = harness(justTurnedOn: true) { $0.heard = { _ in "Jarvis, lights" }; $0.transcript = "Jarvis, lights on." }
        h.engine.addClient("home", words: ["jarvis"])
        h.hear(Sound.quiet(1500), Sound.speech(1500), Sound.quiet(3500))
        XCTAssertEqual(h.transcripts.map(\.client), ["home"])
        XCTAssertEqual(h.engine.focus, "home", "always listening follows whoever was last spoken to by name")
        XCTAssertEqual(h.cues.last, "alwaysListening")
        h.heard = { _ in "What is Kevin doing" }
        h.transcript = "What is Kevin doing?"
        h.hear(Sound.quiet(1500), Sound.speech(1500), Sound.quiet(3500))
        XCTAssertEqual(h.transcripts.last?.client, "home", "everything else to the focus")
    }

    func testSpeakingToOperatorLeavesTheFocusWhereItWas() {
        let h = harness(justTurnedOn: true) { $0.heard = { _ in "Operator, list agents" }; $0.transcript = "Operator, list agents." }
        h.engine.addClient(OperatorAgent.name, words: ["operator"])
        h.hear(Sound.quiet(1500), Sound.speech(1500), Sound.quiet(3500))
        XCTAssertEqual(h.transcripts.map(\.client), [OperatorAgent.name])
        XCTAssertEqual(h.engine.focus, "spaceterm")
    }


    func testAConsumerLeavingTakesItsFocusWithIt() {
        let h = harness()
        h.engine.addClient("home", words: ["jarvis"])
        h.engine.setFocus("home", why: "test")
        h.engine.removeClient("home")
        XCTAssertNil(h.engine.focus)
        h.engine.removeClient("spaceterm")
        XCTAssertEqual(h.engine.clients, ["spaceterm"], "the owner is never removed: its source ends with it")
    }

    // MARK: Through our own voice (the echo experiment)

    func testThroughOurVoiceWordsInTheWindowInterruptWithoutTheTriggerWord() {
        let h = harness { $0.heard = { $0 == 0 ? "Control, what" : "Yes, and tell Evan" } }
        inConversation(h)
        h.state.voiceOperatorSpeaking = true
        h.state.throughEcho = true
        h.hear(Sound.quiet(1000), Sound.speech(1500), Sound.quiet(800))
        XCTAssertEqual(h.dictations.count, 2, "words without the trigger in the window interrupt through our own voice")
        XCTAssertEqual(h.cutIns.count, 1)
        XCTAssertEqual(h.recorded("check").last?["throughEcho"] as? Bool, true)
    }

    func testThroughOurVoiceSpeechThatIsNotForTheClientGetsNoCue() {
        let h = harness { $0.heard = { _ in "It is under control" } }
        h.state.voiceOperatorSpeaking = true
        h.state.throughEcho = true
        h.hear(Sound.quiet(1500), Sound.speech(1500), Sound.quiet(800))
        XCTAssertEqual(h.checks.count, 1)
        XCTAssertEqual(h.cues, [])
    }

    func testThroughOurVoiceTheTriggerWordCutsIn() {
        let h = harness { $0.heard = { _ in "Control, stop" } }
        h.state.voiceOperatorSpeaking = true
        h.state.throughEcho = true
        h.hear(Sound.quiet(1500), Sound.speech(1500))
        XCTAssertEqual(h.cutIns.count, 1)
        XCTAssertEqual(h.recorded("interrupt").first?["throughEcho"] as? Bool, true)
    }

    func testThroughOurVoiceWhatItJustSaidIsEcho() {
        let h = harness {
            $0.heard = { _ in "Control is waiting" }
            $0.isEcho = { $0 == "Control is waiting" }
        }
        h.state.voiceOperatorSpeaking = true
        h.state.throughEcho = true
        h.hear(Sound.quiet(1500), Sound.speech(1500), Sound.quiet(800))
        XCTAssertEqual(h.cutIns, [])
        XCTAssertEqual(h.dictations.count, 0)
        XCTAssertEqual(h.recorded("echo-rejected").count, 1)
        XCTAssertEqual(h.cues, [])
    }

    func testWithoutTheExperimentWhatItJustSaidIsNotAsked() {
        // A headset: the echo check is the experiment's alone.
        let h = harness {
            $0.heard = { _ in "Control is waiting" }
            $0.isEcho = { _ in XCTFail("asked whether it was echo without the experiment"); return true }
        }
        h.state.voiceOperatorSpeaking = true
        h.hear(Sound.quiet(1500), Sound.speech(1500))
        XCTAssertEqual(h.cutIns.count, 1)
        XCTAssertTrue(h.recorded("echo-rejected").isEmpty)
    }

    func testThroughOurVoiceTheReplyIsRecordedAsEchoWithNothingToDuck() {
        let h = harness { $0.heard = { _ in "Something else" } }
        h.state.voiceOperatorSpeaking = true
        h.state.throughEcho = true
        h.hear(Sound.quiet(700), Sound.speech(1500), Sound.quiet(500))
        h.state = .init()
        h.hear(Sound.quiet(100))
        let echo = h.recorded("echo").first
        XCTAssertEqual(echo?["throughEcho"] as? Bool, true)
        XCTAssertGreaterThan(echo?["speechPercent"] as? Int ?? 0, 40)
        XCTAssertEqual(h.ducks, [])
    }
}

final class HandsFreeVoicesTests: XCTestCase {
    func testAssignsAVoiceOfTheKindNobodyElseHas() {
        let voices = HandsFreeVoices()
        let pool = HandsFreeVoices.pools["female"]!
        var given: Set<String> = []
        for i in 0..<pool.count {
            let voice = voices.assign("agent\(i)", kind: "female")!
            XCTAssertTrue(pool.contains(voice))
            XCTAssertFalse(given.contains(voice), "no reuse while any is free")
            given.insert(voice)
        }
        XCTAssertNotNil(voices.assign("one-too-many", kind: "female"), "reuses once all are taken")
        XCTAssertNil(voices.assign("x", kind: "robot"))
        XCTAssertEqual(voices.assign("agent1", kind: "bf_lily"), "bf_lily", "a voice asked for by name is given")
        XCTAssertNil(voices.assign("x", kind: "zz_nobody"))
        voices.release("agent0")
        XCTAssertNil(voices.voice(for: "agent0"))
    }

    func testSpeechTakesTheClientsVoiceWhenItNamesNone() throws {
        let body = Data(#"{"text":"Hello.","client":"juniper"}"#.utf8)
        let parts = try SpeechRequestBody.parts(from: body, defaultVoice: "bf_emma").get()
        XCTAssertEqual(parts.map(\.voice), ["bf_emma"])
        XCTAssertEqual(SpeechHTTPService.speakingClient(body), "juniper")
        let named = try SpeechRequestBody.parts(from: Data(#"{"text":"Hi.","voice":"am_adam"}"#.utf8), defaultVoice: "bf_emma").get()
        XCTAssertEqual(named.map(\.voice), ["am_adam"])
    }
}

final class OperatorAgentTests: XCTestCase {
    func testListingAgentsNeedsNoModel() {
        XCTAssertEqual(OperatorAgent.immediateReply("list agents", names: ["Juniper", "Desmond"]), "Juniper and Desmond.")
        XCTAssertEqual(OperatorAgent.immediateReply("Who's here?", names: ["Juniper"]), "Just Juniper.")
        XCTAssertEqual(OperatorAgent.immediateReply("list the agents", names: []), "No agents are listening.")
        XCTAssertEqual(OperatorAgent.namesSentence(["A", "B", "C"]), "A, B and C.")
        XCTAssertNil(OperatorAgent.immediateReply("what is Juniper working on?", names: ["Juniper"]))
        XCTAssertEqual(OperatorAgent.immediateReply("who has my attention?", names: ["Juniper"], attention: "Juniper"),
                       "Juniper has your attention.")
        XCTAssertEqual(OperatorAgent.immediateReply("who has my attention right now", names: [], attention: nil),
                       "Nobody. Start with a name, or say always listening.")
    }

    func testOnlyOperatorByNameTurnsHandsFreeOff() {
        XCTAssertFalse(OperatorAgent.turnsHandsFreeOff("stop listening", command: "stop-listening", addressed: true),
                       "'stop listening' is split attention, even said to Operator")
        XCTAssertTrue(OperatorAgent.turnsHandsFreeOff("turn off hands-free", command: nil, addressed: true))
        XCTAssertTrue(OperatorAgent.turnsHandsFreeOff("Hands-free off.", command: nil, addressed: true))
        XCTAssertFalse(OperatorAgent.turnsHandsFreeOff("Go to sleep.", command: nil, addressed: true), "only the two phrases")
        XCTAssertFalse(OperatorAgent.turnsHandsFreeOff("stop listening", command: "stop-listening", addressed: false),
                       "plain 'stop listening' is split attention")
        XCTAssertFalse(OperatorAgent.turnsHandsFreeOff("list agents", command: nil, addressed: true))
    }

    func testThePromptCarriesEveryDescription() {
        let prompt = OperatorAgent.prompt("what's Juniper doing?", agents: [("Juniper", "A2UI decision cards"), ("Desmond", nil)])
        XCTAssertTrue(prompt.contains("- Juniper: A2UI decision cards"))
        XCTAssertTrue(prompt.contains("- Desmond: (no description)"))
        XCTAssertTrue(prompt.hasSuffix("The user said to you: what's Juniper doing?"))
    }

    // MARK: - Operator's lock

    private func withOperator(justTurnedOn: Bool = true) -> Harness {
        let h = Harness(justTurnedOn: justTurnedOn)
        h.engine.addClient(OperatorAgent.name, words: ["operator"])
        return h
    }

    func testOperatorLockLocksIntoSplitAttention() {
        let h = withOperator()
        XCTAssertTrue(h.conversation, "always listening to begin with")
        h.say("Operator, lock.")
        XCTAssertTrue(h.engine.locked)
        XCTAssertFalse(h.conversation)
        XCTAssertNil(h.engine.focus)
        XCTAssertEqual(h.lockChanges, [true])
        XCTAssertEqual(h.cues.last, "splitAttention")
        // Operator is not asked about "lock"; every other consumer is told to go quiet.
        XCTAssertEqual(h.transcripts.map(\.client), ["spaceterm"])
        XCTAssertEqual(h.transcripts.first?.command, .quiet)
        XCTAssertEqual(h.recorded("lock").last?["locked"] as? Bool, true)
    }

    func testReplayedAudioPlaysNoCuesButItsWordsStillGo() {
        let h = withOperator()
        h.events.removeAll(); h.records.removeAll()
        h.engine.catchingUp = true
        h.say("Operator, ping")
        XCTAssertTrue(h.cues.isEmpty, "no cues for held audio: \(h.cues)")
        XCTAssertEqual(h.transcripts.map(\.client), ["operator"], "the words still reach their consumer")
        XCTAssertEqual(h.recorded("cue-skipped-late").count, 2, "the start and the mode, both held")
        h.engine.catchingUp = false
        h.events.removeAll()
        h.say("Operator, ping")
        XCTAssertFalse(h.cues.isEmpty, "caught up: cues again")
    }

    func testTheLockButtonLocksAsSayingItDoesAndNeverUnlocks() {
        let h = withOperator()
        h.engine.lockByButton()
        XCTAssertTrue(h.engine.locked)
        XCTAssertNil(h.engine.focus)
        XCTAssertEqual(h.lockChanges, [true])
        XCTAssertEqual(h.cues.last, "splitAttention")
        XCTAssertEqual(h.transcripts.first?.command, .quiet, "the others go quiet, as for the words")
        h.engine.lockByButton()
        XCTAssertTrue(h.engine.locked, "a second tap leaves it locked")
        XCTAssertEqual(h.lockChanges, [true])
    }

    func testEveryWayOfSayingLockLocks() {
        for phrase in ["Operator, end conversation.", "Operator, stop.", "Operator, stop conversation.", "Operator, stop listening.", "Operator, speak only.", "Operator, shutdown."] {
            let h = withOperator()
            h.say(phrase)
            XCTAssertTrue(h.engine.locked, phrase)
        }
    }

    func testLockedEverythingButWhatIsSaidToOperatorIsDropped() {
        let h = withOperator()
        h.say("Operator, lock.")
        let dictations = h.dictations.count
        // A consumer's word, a bare unlock, a quiet phrase: not even dictated.
        for text in ["Control, what is Kevin doing?", "Unlock.", "Stop talking.", "Always listening."] {
            h.say(text)
        }
        XCTAssertEqual(h.dictations.count, dictations)
        XCTAssertTrue(h.engine.locked)
        // Operator by name is heard: a question for it is answered, nothing reaches an agent.
        h.say("Operator, what's Kevin doing?")
        XCTAssertEqual(h.transcripts.last?.client, OperatorAgent.name)
        XCTAssertTrue(h.engine.locked)
        h.say("Okay Operator, unlock.")
        XCTAssertFalse(h.engine.locked)
        XCTAssertFalse(h.conversation, "unlocked into split attention")
        XCTAssertEqual(h.lockChanges, [true, false])
        XCTAssertEqual(h.cues.last, "splitAttention")
        // And a consumer's word works again.
        h.say("Control, what is Kevin doing?")
        XCTAssertEqual(h.transcripts.last?.client, "spaceterm")
    }

    func testLockedNoVoiceIsCutOff() {
        let h = withOperator()
        h.say("Operator, lock.")
        h.state.clientSpeaking = true
        h.say("Control, stop.")
        h.say("Operator, unlock.")
        XCTAssertEqual(h.cutIns, [])
        XCTAssertFalse(h.engine.locked)
    }

    func testOnlyOperatorLocks() {
        let h = withOperator()
        h.say("Control, lock.")
        h.say("Lock.")
        XCTAssertFalse(h.engine.locked)
        XCTAssertEqual(h.lockChanges, [])
    }

    func testALockFromAnotherSourceIsFollowedWithoutPassingItBack() {
        let h = withOperator()
        h.engine.setLocked(true, why: "test")
        XCTAssertTrue(h.engine.locked)
        XCTAssertFalse(h.conversation)
        XCTAssertEqual(h.lockChanges, [])
        // Attention set from outside while locked does not open it up.
        h.engine.setFocus("spaceterm", why: "test")
        XCTAssertFalse(h.conversation)
    }

    func testARestoredSourceComesBackToItsAttention() {
        let split = withOperator()
        split.engine.sourceStopped(final: true)
        split.engine.setFocus("spaceterm", why: "test")
        split.engine.sourceStarted(restoring: .init(focus: nil, locked: false))
        XCTAssertNil(split.engine.focus, "split attention, not the always listening a fresh start gives")
        let locked = withOperator()
        locked.engine.sourceStopped(final: true)
        locked.engine.sourceStarted(restoring: .init(focus: nil, locked: true))
        XCTAssertTrue(locked.engine.locked)
        XCTAssertEqual(locked.lockChanges, [true])
        let fresh = withOperator()
        fresh.engine.sourceStopped(final: true)
        fresh.engine.setFocus(nil, why: "test")
        fresh.engine.sourceStarted()
        XCTAssertEqual(fresh.engine.focus, "spaceterm", "a fresh start is always listening")
    }

    func testWhatIsSaidWithTheCallGoesToTheAgentCalled() {
        let h = withOperator()
        h.engine.setFocus(nil, why: "test")
        h.say("Operator call control. Is the build done?")
        XCTAssertEqual(h.engine.focus, "spaceterm")
        let sent = h.transcripts.filter { $0.client == "spaceterm" }
        XCTAssertEqual(sent.map(\.text), ["Is the build done?"])
        XCTAssertEqual(sent.first?.body, "Is the build done?")
        XCTAssertTrue(h.transcripts.allSatisfy { $0.client != OperatorAgent.name }, "Operator is not asked")
        XCTAssertEqual(h.told, ["command:call"])
    }

    func testTellPassesTheMessageOnAndLeavesAttentionWhereItWas() {
        let h = withOperator()
        h.engine.setFocus(nil, why: "test")
        h.say("Operator, tell Control that the build is done.")
        XCTAssertNil(h.engine.focus)
        XCTAssertEqual(h.transcripts.filter { $0.client == "spaceterm" }.map(\.text), ["The build is done."])
        XCTAssertEqual(h.told, ["command:tell"])
    }

    func testOperatorsCommandIsToldBeforeTheLockSoItsAnswerComesFirst() {
        let h = withOperator()
        h.say("Operator, call Control.")
        h.say("Operator, hang up.")
        h.say("Operator, lock.")
        h.say("Operator, hang up.")
        h.say("Operator, unlock.")
        XCTAssertEqual(h.told, ["command:call", "command:hang-up", "command:lock", "lock:true", "command:hang-up", "command:unlock", "lock:false"],
                       "every command but call and tell is answered while locked")
    }

    func testLockedTheMicrophoneStillHearsOperatorButNotCallOrTell() {
        let h = withOperator()
        h.say("Operator, stop listening.")
        XCTAssertTrue(h.engine.locked)
        let before = h.transcripts.count
        h.say("Operator, call Control.")
        h.say("Operator, tell Control that it is done.")
        XCTAssertNil(h.engine.focus, "no call through a locked microphone")
        XCTAssertTrue(h.transcripts.dropFirst(before).allSatisfy { $0.client == OperatorAgent.name || $0.text.isEmpty },
                      "nothing reaches an agent")
        h.say("Operator, what's the battery?")
        XCTAssertEqual(h.transcripts.last?.client, OperatorAgent.name, "a question for Operator is heard")
        h.say("Operator, listen only.")
        XCTAssertFalse(h.engine.locked)
    }

    func testStopTalkingQuietsTheAgentsAndLeavesTheMicrophone() {
        let h = withOperator()
        h.engine.setFocus("spaceterm", why: "test")
        h.say("Operator, stop talking.")
        XCTAssertFalse(h.engine.locked)
        XCTAssertEqual(h.engine.focus, "spaceterm", "attention is left where it was")
        XCTAssertEqual(h.transcripts.filter { $0.command == .quiet }.map(\.client), ["spaceterm"])
        h.say("Operator, unlock.")
        XCTAssertNil(h.engine.focus, "unlock: split attention")
    }

    func testSpeakOnlyLocksTheMicrophoneWithoutQuietingAnyone() {
        let h = withOperator()
        h.say("Operator, speak only.")
        XCTAssertTrue(h.engine.locked)
        XCTAssertTrue(h.transcripts.allSatisfy { $0.command != .quiet })
    }

    func testEverythingHeardIsToldToTheSourceWithWhatBecameOfIt() {
        let h = withOperator(justTurnedOn: false)
        func heard() -> [String] {
            h.events.compactMap { if case .heard(_, let outcome, let client) = $0.event, $0.client == nil { return "\(outcome):\(client ?? "-")" }; return nil }
        }
        h.say("Sure, I can look")                       // split attention, no name: ignored
        h.say("Control, what is Kevin doing?")          // sent
        h.say("Operator, lock.")                        // a command
        h.say("Control, what is Kevin doing?")          // locked
        h.say("Operator, unlock.")
        XCTAssertEqual(heard(), ["ignored:-", "sent:spaceterm", "command:lock", "locked:-", "command:unlock"])
    }
}
