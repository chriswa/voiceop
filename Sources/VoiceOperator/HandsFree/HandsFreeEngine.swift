import Foundation

/// Hands-free mode, for one audio source: start talking with a consumer's
/// trigger word — "Control, what's Kevin doing?" — and just keep going, and
/// stop when you are done.
///
/// Ported from Spaceterm's `src/mobile/hands-free.ts`, which ran on the phone
/// and in Spaceterm's desktop renderer until hands-free moved here (see
/// `docs/hands-free-plan.md`). What it does is unchanged; where it does it is not.
/// A source is the Mac's microphone or a client's stream (a phone, through the
/// iOS SDK), and every decision about what it hears is made here, so a client
/// only carries audio, draws what it is told, and acts on transcripts.
///
/// What the source hears goes through `WakeListener`, scored frame by frame by
/// the speech detector (Silero), so music or a noisy room is not speech. When
/// someone starts talking with nobody talking just before, the first second of
/// it is checked with Apple's on-device model for a leading trigger word or
/// alias of one of the consumers listening here (a client: every registered one
/// listens on every source). Only the word said first counts. On a match a
/// dictation opens through the
/// user's transcription provider, fed everything said since the first syllable
/// out of the listener's buffer, then live — so nothing waits on the check.
///
/// It ends at a pause, when the turn model (turn-1-mini, `TurnOneMini`) says the
/// speaker has finished and the quiet holds (`checkMiniEnding`), or when a pause
/// outlasts a patience that grows with how long they have been talking
/// (`UtteranceEndpointer`). The transcript goes to the consumer it was
/// addressed to, word and all, with its `body` — the words after it.
///
/// **Attention** is one of two modes, the user's across every source
/// (`focus`): **always listening** to one consumer, which hears everything
/// said without its word — except words addressed to another consumer, which
/// go there — or **split attention** (no focus), where only words that begin
/// with a consumer's word go anywhere, and everything else is ignored, silently.
/// Hands-free starts always listening to the consumer that turned it on.
/// Nothing changes it on a clock: only a command (`HandsFreePhrases.Command`) —
/// "<word>, always listening" (or "always listen", or "sidebar"), "stop
/// listening", or a quiet phrase ("stop talking", "let me turn this off", …,
/// heard even in split attention without a word, and sent to every consumer) —
/// or a consumer saying so (`setFocus`). As each utterance's words are
/// transcribed, the source's owner is given the cue for the mode the user is
/// now in: `alwaysListening` or `splitAttention`, so they always know whether
/// the next words need a consumer's word.
///
/// It does not listen while the source says it is playing on a device without
/// echo cancellation (`HandsFreeSourceState.deaf`), nor while a Fn dictation has
/// the Mac's microphone. Speech over the client's own voice — playing with echo
/// cancellation, or Voice Operator's — turns that voice down (`duck`), and once
/// the check says it was for the client, cuts it off (`cutIn`), dated to when
/// the user began talking.
///
/// Not thread-safe: every call is made on one queue (`HandsFreeService`), and
/// every dependency answers back on it.
final class HandsFreeEngine: @unchecked Sendable {
    enum Phase: String, Sendable { case off, listening, hearing, sending }

    /// A cue the source's owner plays (or makes felt) its own way.
    enum Cue: String, Sendable {
        /// Hands-free is on and listening.
        case ready
        /// A dictation began — a consumer's word, or words while always listening, were heard.
        case dictationStart
        /// An utterance's words are transcribed, and the user is always listening:
        /// the next words need no consumer's word. Also a command into it.
        case alwaysListening
        /// An utterance's words are transcribed, and the user is in split
        /// attention: the next words need a consumer's word. Also a command into it.
        case splitAttention
        /// A dictation failed.
        case error

        /// The haptic it suggests, where the client can make one.
        var haptic: String? {
            switch self {
            case .dictationStart: return "tap"
            case .alwaysListening: return "double"
            case .splitAttention: return "triple"
            default: return nil
            }
        }
    }

    /// Everything the engine tells its clients. Each goes to one consumer
    /// (`HandsFreeEngine.Outgoing.client`) or, for what concerns the source,
    /// to its owner (nil).
    enum Event: Equatable {
        /// What hands-free is doing. `conversation`: always listening, to
        /// `focus` (nil: split attention). `checking`: speech is being checked.
        /// `standingAside`: listening, but not to the microphone, and why.
        case state(phase: Phase, conversation: Bool, checking: Bool, standingAside: StandAside? = nil,
                   focus: String? = nil, locked: Bool = false)
        /// The end-of-dictation gauge, as data points the client animates from.
        case gauge(Gauge)
        case cue(Cue)
        /// Turn the client's voice down for someone talking over it, or back up.
        case duck(Bool)
        /// Speech that needed the trigger word did not start with it: what Apple's
        /// model heard, for a client that shows it. `throughEcho`: heard while our
        /// own voice played (`SourceState.throughEcho`), so most likely that voice;
        /// `echo`: it matched what that voice just said. Sent whether or not the
        /// speech is ignored.
        case notTrigger(heard: String, throughEcho: Bool, echo: Bool)
        /// Everything heard on this source and what became of it, ignored or not, for a raw history
        /// (the phone app's, 2026-12-07): `outcome` is `sent` (to `client`), `command` (`client` the
        /// command's name), `ignored`, `echo`, or `locked` (dropped while locked).
        case heard(text: String, outcome: String, client: String?)
        /// The user cut the owner's voice off: they began talking `msAgo`
        /// milliseconds ago, which is as far as they heard it.
        case cutIn(msAgo: Int)
        /// What was dictated, its consumer's word included. Empty when nothing
        /// was caught. `trigger`: the consumer's trigger word, when the words
        /// were addressed to it with it (or an alias); nil when said without
        /// one. `body`: the words after it — what the consumer acts on.
        /// `interrupted`: it cut the consumer's voice off. `command`: a phrase
        /// hands-free acted on itself, not words for the consumer.
        /// `timing`: its words, when the provider gives timings and no audio
        /// was lost from the middle of it.
        case transcript(text: String, trigger: String?, body: String, interrupted: Bool, reason: String,
                        command: HandsFreePhrases.Command? = nil, timing: TranscriptTiming? = nil)
    }

    /// A hands-free transcript's words: their times are ms from the dictation's
    /// first sample, which was made at wall-clock ms `startedAt`.
    struct TranscriptTiming: Equatable, Sendable {
        let startedAt: Double
        let words: [TranscribedWord]
    }

    /// Why hands-free is not listening to its source while it says it is:
    /// `speech`, our own voice playing where the microphone hears it (Voice
    /// Operator on the Mac's speakers, the client's voice on the phone's);
    /// `sound`, the client's other sound (a cue); `dictation`, a Fn dictation
    /// has the Mac's microphone.
    enum StandAside: String, Sendable { case speech, sound, dictation }

    /// What may end the dictation, as the client draws it: quiet since
    /// `quietSince` (wall ms; nil while they talk) ends it at `patienceMs`;
    /// `mini` is turn-1-mini's latest answer, `miniPeak` its highest since
    /// this pause began (nil while they talk), and `miniThreshold` the answer
    /// that ends the dictation.
    struct Gauge: Equatable, Sendable {
        var quietSince: Double?
        var patienceMs: Double?
        var mini: Double?
        var miniPeak: Double?
        var miniThreshold: Double = TurnOneMini.threshold
    }

    /// A streaming end-of-turn model, fed every sample of a dictation in order:
    /// P(end of turn) per 20 ms frame. turn-1-mini (`TurnOneMini.Stream`).
    protocol ContinuousTurn: AnyObject {
        func push(_ pcm: [Int16]) throws -> [Float]
    }

    struct Outgoing: Equatable {
        /// The consumer it is for; nil for the source's owner.
        let client: String?
        let event: Event
    }

    /// A dictation as the engine drives it: fed audio, finished or cancelled once.
    /// `finish` answers on the engine's queue.
    protocol Dictation: AnyObject {
        func append(_ pcm: [Int16])
        func finish(_ done: @escaping (Result<Transcript, Error>) -> Void)
        func cancel()
    }

    /// What the words-check made of a clip: what Apple's model heard, or why it
    /// could not say.
    enum CheckAnswer { case heard(String), failed(String) }

    /// A timer the engine can cancel.
    protocol Timer { func cancel() }

    struct Deps {
        /// What was said in the clip (16 kHz s16le mono).
        var check: (_ clip: [Int16], _ done: @escaping (CheckAnswer) -> Void) -> Void
        /// Open a dictation for `client`, fed `backlog` first.
        var beginDictation: (_ client: String, _ backlog: [Int16]) -> Dictation
        /// Run `block` on the engine's queue after `ms`.
        var after: (_ ms: Double, _ block: @escaping () -> Void) -> Timer
        /// Wall clock, ms since 1970: for the gauge and window data points.
        var now: () -> Double
        var emit: (Outgoing) -> Void
        /// For the decision record: what was heard and decided.
        var record: (_ kind: String, _ detail: [String: Any]) -> Void
        var log: (String) -> Void
        /// A fresh turn-1-mini stream for a dictation, or nil while it is unavailable.
        var continuousTurn: () -> ContinuousTurn? = { nil }
        /// Whether what was heard through our own voice is that voice: words it just said (`RecentSpeech`).
        var isEcho: (_ heard: String) -> Bool = { _ in false }
        /// A command here changed the user's attention (`focus`): for every other source to follow.
        var focusChanged: (_ focus: String?) -> Void = { _ in }
        /// A command here locked or unlocked hands-free (`locked`): for every other source to follow.
        var lockChanged: (_ locked: Bool) -> Void = { _ in }
        /// One of Operator's commands is about to be acted on (not one dropped while locked): for its
        /// spoken answer ("Control here.", "Disconnected.", "Locked.", "Unlocked.").
        var operatorCommanded: (_ command: HandsFreePhrases.OperatorCommand) -> Void = { _ in }
    }

    struct Deaf {
        var why: String
        var cause: StandAside
    }

    /// What the host knows that the audio does not say, read every frame.
    struct SourceState {
        /// Not listening: Voice Operator's own voice is playing on speakers, the
        /// client is playing without echo cancellation, or a Fn dictation has
        /// the microphone. The reason, for the record, and for the client.
        var deaf: Deaf?
        /// The client's voice playing on the source's device, with echo
        /// cancellation: it is turned down for anyone speaking, and can be cut off.
        var clientSpeaking = false
        /// Voice Operator speaking for a client (on the Mac): cut off by the
        /// trigger word too, and holding the window open.
        var voiceOperatorSpeaking = false
        /// The consumer whose speech Voice Operator is playing (`POST /v1/speech`
        /// with `client`), when it said; nil for the owner's or anyone's untagged.
        /// A cut-in goes to it, not the owner.
        var speakingClient: String?
        /// The echo experiment (`EchoExperiment`): our own voice is playing, or
        /// ringing out, where the microphone hears it, and is listened through
        /// rather than stood aside for. Only the trigger word counts then, even
        /// in the conversation window; what matches what was just said is
        /// echo; nothing heard gets a cue.
        var throughEcho = false
    }

    // MARK: - Tunables beyond `HandsFreeTuning`

    /// Frames without speech (about half a second) before a voice turned down
    /// for someone talking comes back up.
    static let unduckFrames = 16
    /// Listening this long with no audio at all is recorded: the client shows
    /// hands-free on, so nothing else would say it is deaf.
    static let deafAfterMs: Double = 5000
    /// While listening, how often to record the room: how loud, and how much
    /// of it was speech — the first report this soon, so even a short try says
    /// what the source heard.
    static let levelsReportMs: Double = 30_000
    static let firstLevelsMs: Double = 5_000

    let tuning: HandsFreeTuning
    private let deps: Deps
    private var scorer: FrameScorer
    private let framer = Framer()
    private let listener: WakeListener
    /// Consumers listening on this source, and their words: the trigger word first, then its aliases.
    private(set) var consumers: [String: [String]] = [:]
    /// The consumer that turned it on: whose source it is, whose voice plays on
    /// it, and who is given its state and cues.
    private(set) var owner: String
    var sourceState: () -> SourceState = { SourceState() }

    private(set) var phase: Phase = .off
    private var live = false
    /// The consumer the user is always listening to; nil in split attention.
    private(set) var focus: String?
    /// Operator's lock: every word dropped but "Operator, unlock" (`HandsFreePhrases.OperatorCommand`). Split
    /// attention while it holds, whatever `focus` says; unlocking leaves split attention.
    private(set) var locked = false
    /// Always listening, to a consumer listening here, and not locked.
    private var conversation: Bool { !locked && (focus.map { consumers[$0] != nil } ?? false) }
    private var checking = 0
    /// Why the listener stands aside, while it does.
    private var standingAside: StandAside?
    /// Listening through our own voice (`SourceState.throughEcho`), as of the last frame.
    private var throughEcho = false
    private var ducked = false
    /// In a call, the client's voice was cut off as soon as the user spoke, before any check
    /// (`trackPlayback`): whose voice, and when. The check that follows does not cut it again.
    private var earlyCut: (speaker: String, at: Double)?
    /// In a call, this much speech over the client's voice cuts it off: about a word's worth, so a
    /// click or a breath does not.
    static let earlyCutFrames = Int((250 / HandsFreeAudio.frameMs).rounded(.up))
    private var speechRun = 0
    private var quietRun = 0
    /// Speech without a consumer's word that may be a quiet phrase, watched until it ends.
    /// The dictation under way.
    private var utterance: Utterance?
    /// A dictation that has ended and is being transcribed: at most one, as nothing starts while `sending`.
    private var transcribing: Utterance?
    /// Turned off on purpose (`stop`): what runs once the dictation in flight has sent its transcript, and the
    /// timer that gives up on it.
    private var stopping: (done: () -> Void, timer: Timer)?
    private var lastState: Event?
    private var lastGauge: Event?
    private var heardSamples = 0
    private var deafTimer: Timer?
    /// The room since the last levels report.
    private var levels = (frames: 0, speechFrames: 0, sumDb: 0.0, maxDb: -120.0)
    private var firstLevels = true

    /// One pause in a dictation, as the record keeps it: what turn-1-mini made
    /// of it, and what came of it — they carried on (`resumed`), or it ended
    /// the dictation (`mini`, `silence`, …). The data that says where its
    /// threshold belongs on this user's speech.
    private struct PauseRecord {
        let talkMs: Int
        let wakeWordOnly: Bool
        /// Dictation audio when the pause was reported, in samples.
        let at: Int
        var miniAtPause: Double?
        var miniPeak: Double?
        /// When the peak was reached, ms into the pause.
        var miniPeakMs: Int?
        /// When turn-1-mini first reached its threshold, ms into the pause: when it would have ended the turn.
        var miniCrossedMs: Int?
    }

    private final class Utterance {
        let client: String
        /// It began with the consumer's word, rather than being said always listening without one.
        let addressed: Bool
        let dictation: Dictation
        let endpointer: UtteranceEndpointer
        let interrupted: Bool
        /// Samples dictated so far, the backlog included: where in the dictation a pause or an ending is.
        var samples: Int
        /// Wall ms of the first syllable (the backlog's start, not the check's
        /// answer): the earliest any frame's arrival allows, so that audio arriving
        /// late or in a burst does not date the dictation late (`heard`).
        var startedAt: Double = 0
        /// Samples of the source since the first syllable, this dictation's and any after it while it is transcribed.
        var sourceSamples: Int
        /// Audio was lost from the middle (`gap`): its words after that would be dated early, so it has none.
        var lostAudio = false
        var backstop: Timer?
        var ended = false
        /// turn-1-mini on this dictation, its latest answer, and its highest since the pause began.
        var mini: ContinuousTurn?
        var miniLatest: Double?
        var miniPeak: Double?
        /// The pause under way, for its line in the record once it ends.
        var pause: PauseRecord?
        /// turn-1-mini crossed its threshold in this silence: where (dictation audio, in samples), at
        /// what answer, how far into the quiet. The dictation ends `miniHoldMs` later unless they speak.
        var miniEnding: (at: Int, p: Double, quietMs: Double)?
        /// Endings cancelled by speech, in this dictation.
        var miniCancels = 0
        init(client: String, addressed: Bool, dictation: Dictation, endpointer: UtteranceEndpointer,
             interrupted: Bool, samples: Int) {
            self.client = client
            self.addressed = addressed
            self.dictation = dictation
            self.endpointer = endpointer
            self.interrupted = interrupted
            self.samples = samples
            self.sourceSamples = samples
        }

        /// A frame of the source arrived. Audio can be delivered late but never
        /// early, so the first syllable was at the latest this long ago.
        func heard(_ count: Int, at now: Double) {
            sourceSamples += count
            startedAt = min(startedAt, now - HandsFreeAudio.ms(samples: sourceSamples))
        }
    }

    /// `words`: the owner's trigger word, then its aliases, lowercased.
    init(owner: String, words: [String], scorer: FrameScorer, tuning: HandsFreeTuning = .standard, deps: Deps) {
        self.owner = owner
        self.tuning = tuning
        self.deps = deps
        self.scorer = scorer
        consumers[owner] = words
        let record = deps.record
        listener = WakeListener(tuning: tuning) { sighting in
            record("speech", ["verdict": sighting.verdict.rawValue, "durationMs": sighting.durationMs,
                              "noSpeechBeforeMs": sighting.noSpeechBeforeMs, "peakDb": sighting.peakDb])
        }
    }

    // MARK: - Driving it

    /// Swap the speech detector — Silero once it has loaded, loudness before.
    func setScorer(_ scorer: FrameScorer) {
        self.scorer = scorer
        listener.resume()
        deps.record("detector", ["name": scorer.name])
    }

    /// Another consumer listens on this source too: every registered one does.
    func addClient(_ client: String, words: [String]) { consumers[client] = words }

    /// A consumer stops listening here. Its dictation, if any, is cancelled.
    /// The owner is never removed this way: its source ends with it.
    func removeClient(_ client: String) {
        guard client != owner else { return }
        consumers[client] = nil
        if utterance?.client == client { end(.lost) }
        if focus == client { setFocus(nil, why: "\(client) left") }
    }

    var clients: [String] { Array(consumers.keys) }

    /// The user's attention, as a consumer or another source says it is now:
    /// always listening to `next`, or split attention (nil). No cue: what a
    /// command changes is cued where it was said.
    func setFocus(_ next: String?, why: String) {
        guard next != focus else { return }
        focus = next
        listener.setConversation(conversation)
        deps.log(next.map { "always listening to \($0) (\(why))" } ?? "split attention (\(why)): a consumer's word from here")
        deps.record("attention", ["focus": next.map { $0 as Any } ?? NSNull(), "why": why])
        publishState()
    }

    /// Locked or unlocked, as another source or the host says it is now. No cue.
    func setLocked(_ on: Bool, why: String) {
        guard on != locked else { return }
        locked = on
        listener.setConversation(conversation)
        deps.log(on ? "microphone locked (\(why)): nothing heard but what is said to Operator" : "microphone unlocked (\(why))")
        deps.record("lock", ["locked": on, "why": why])
        publishState()
    }

    /// The lock, changed by a command here: split attention either way, for every other source to follow.
    private func changeLock(_ on: Bool, why: String) {
        changeFocus(nil, why: why)
        let was = locked
        setLocked(on, why: why)
        if locked != was { deps.lockChanged(locked) }
    }

    /// The user's attention and lock, as a source lost a moment ago left them (`HandsFreeService`).
    struct Attention: Equatable {
        var focus: String?
        var locked: Bool
    }

    /// A change made here — a command, or the source coming on — for every other source to follow.
    private func changeFocus(_ next: String?, why: String) {
        let was = focus
        setFocus(next, why: why)
        if focus != was { deps.focusChanged(focus) }
    }

    /// The source is delivering audio. Turning it on starts it always
    /// listening to its owner, so the first words need no trigger word;
    /// `reopened` (a stalled source back) leaves attention as it was;
    /// `restoring` puts back what a source lost a moment ago had (a phone call
    /// took the phone away), instead of always listening.
    func sourceStarted(reopened: Bool = false, restoring: Attention? = nil) {
        guard !live, stopping == nil else { return }
        live = true
        firstLevels = true
        levels = (0, 0, 0, -120)
        framer.reset()
        scorer.reset()
        listener.resume()
        if phase == .off { setPhase(.listening) }
        deps.log("listening for \(consumers.values.flatMap { $0 }.sorted().map { "\"\($0)\"" }.joined(separator: ", "))")
        deps.record("source", ["listening": true])
        if let restoring, !reopened {
            changeFocus(restoring.focus, why: "restored: the source was lost a moment ago")
            if restoring.locked != locked {
                setLocked(restoring.locked, why: "restored: the source was lost a moment ago")
                deps.lockChanged(locked)
            }
            emit(nil, .cue(.ready))
        } else if !reopened {
            changeFocus(owner, why: "hands-free on")
            emit(nil, .cue(.ready))
        }
        let heardBefore = heardSamples
        deafTimer?.cancel()
        deafTimer = deps.after(Self.deafAfterMs) { [weak self] in
            guard let self, self.live, self.heardSamples == heardBefore else { return }
            self.deps.log("no audio from the source in \(Int(Self.deafAfterMs / 1000))s of listening")
            self.deps.record("deaf", ["afterMs": Self.deafAfterMs])
        }
        publishState()
    }

    /// The source stopped delivering: turned off (`final`), or stalled. A
    /// dictation under way is lost. Attention is the user's, and stays as it is.
    func sourceStopped(final: Bool) {
        guard live || final else { return }
        live = false
        if final { stopping?.timer.cancel(); stopping = nil }
        deafTimer?.cancel()
        // What was said before it went is sent (December 7: a phone app replaced mid-dictation lost
        // 11 s of words); `stop` does the same on purpose, and only an empty one is dropped.
        if utterance != nil { end(.sourceLost) }
        if phase == .listening { setPhase(.off) }
        deps.record("source", ["listening": false])
        publishState()
    }

    /// The source's link dropped and may come back (a phone's stream, kept for a resume): listening
    /// stops, but a dictation under way is kept open, not sent, so the audio the client sends again
    /// on resuming finishes it as one (December 8: a dropout split a dictation, and in split
    /// attention its tail, with no name, was ignored). `sourceStarted(reopened: true)` picks it
    /// up; `sourceStopped(final: true)`, when it is not coming back, sends what there is.
    func sourcePaused() {
        guard live else { return }
        live = false
        deafTimer?.cancel()
        deps.record("source", ["listening": false, "paused": true, "dictating": utterance != nil])
        if phase == .listening { setPhase(.off) }
        publishState()
    }

    /// Turned off on purpose (a client's `stop`): a dictation under way ends
    /// right there, as if the speaker had finished, and `done` runs once its
    /// transcript has gone out — or after `stopTimeoutMs`, the dictation then
    /// dropped — and the source has stopped for good. Nothing pushed after this
    /// is heard. With no dictation under way, `done` runs at once. A source
    /// that is lost (`sourceStopped`) sends what it had too, without waiting.
    func stop(then done: @escaping () -> Void) {
        if let first = stopping?.done {
            stopping?.done = { first(); done() }
            return
        }
        live = false
        deafTimer?.cancel()
        if utterance != nil { end(.stopped) }
        guard let pending = transcribing else {
            sourceStopped(final: true)
            done()
            return
        }
        deps.log("turned off mid-dictation: sending it first")
        let timer = deps.after(Self.stopTimeoutMs) { [weak self, weak pending] in
            guard let self, self.stopping != nil else { return }
            self.deps.log("turned off: the dictation's transcript took over \(Int(Self.stopTimeoutMs / 1000))s — dropped")
            if let pending, self.transcribing === pending {
                pending.dictation.cancel()
                self.transcribing = nil   // its answer, if it comes, is not sent
                self.finishedDictation()
            }
            self.stopped()
        }
        stopping = (done, timer)
    }

    /// How long a `stop` waits for the dictation it ended to be transcribed.
    static let stopTimeoutMs: Double = 10_000

    /// A `stop`'s wait is over: the source stops for good, then its `done`.
    private func stopped() {
        guard let stopping else { return }
        self.stopping = nil
        stopping.timer.cancel()
        sourceStopped(final: true)
        stopping.done()
    }

    /// The source skipped audio (a stream resuming after a gap): speech in the
    /// gap is not to be acted on, so listening starts afresh, as after a cue.
    func gap() {
        framer.reset()
        listener.resume()
        utterance?.lostAudio = true
    }

    /// 16 kHz s16le mono, in arrival order.
    func push(_ pcm: [Int16]) {
        guard live else { return }
        heardSamples += pcm.count
        for frame in framer.frames(pcm) {
            let p: Float
            do {
                p = try scorer.score(frame)
            } catch {
                deps.log("speech detector failed (\(error)); using loudness")
                deps.record("detector", ["name": "loudness", "failed": "\(error)"])
                scorer = EnergyScorer()
                listener.resume()
                continue
            }
            noteLevels(frame, p: p)
            routeFrame(ScoredFrame(pcm: frame, p: p))
            publishState()
        }
    }

    private func noteLevels(_ frame: [Int16], p: Float) {
        let db = levelDb(frame)
        levels.frames += 1
        if p >= 0.5 { levels.speechFrames += 1 }
        levels.sumDb += db
        levels.maxDb = max(levels.maxDb, db)
        let seconds = Double(levels.frames) * HandsFreeAudio.frameMs
        guard seconds >= (firstLevels ? Self.firstLevelsMs : Self.levelsReportMs) else { return }
        let report: [String: Any] = [
            "detector": scorer.name, "seconds": Int(seconds / 1000),
            "speechPercent": 100 * levels.speechFrames / max(1, levels.frames),
            "meanDb": Int((levels.sumDb / Double(max(1, levels.frames))).rounded()), "maxDb": Int(levels.maxDb.rounded()),
            "phase": phase.rawValue,
        ]
        deps.record("levels", report)
        if levels.maxDb <= -119 {
            // Exact zeros: a microphone that is off (a closed lid) or muted, not a quiet room.
            deps.log("the source is sending only digital silence — a closed lid, or a muted input?")
            deps.record("silent-input", ["seconds": Int(seconds / 1000)])
        }
        if firstLevels {
            deps.log("first \(report["seconds"] ?? 0)s heard: \(report["speechPercent"] ?? 0)% speech, mean \(report["meanDb"] ?? 0) dB, "
                     + "peak \(report["maxDb"] ?? 0) dB (\(scorer.name))")
        }
        firstLevels = false
        levels = (0, 0, 0, -120)
    }

    /// How far the quiet has got towards ending the dictation (0…1), nil with none.
    var endSilence: Double? { utterance.map { $0.endpointer.silence() } }

    // MARK: - Frames

    private func routeFrame(_ frame: ScoredFrame) {
        (utterance ?? transcribing)?.heard(frame.pcm.count, at: deps.now())
        let state = sourceState()
        throughEcho = state.throughEcho
        trackPlayback(frame, speaking: state.clientSpeaking, echoing: state.throughEcho,
                      speaker: state.speakingClient.flatMap { consumers[$0] != nil ? $0 : nil } ?? owner)
        if phase == .hearing, let utterance {
            utterance.dictation.append(frame.pcm)
            utterance.samples += frame.pcm.count
            feedMini(utterance, frame.pcm)
            for event in utterance.endpointer.push([frame]) {
                switch event {
                case .ended(let reason): end(reason == .silence ? .silence : .tooLong)
                case .resumed:
                    closePause(utterance, outcome: "resumed")
                    utterance.miniPeak = nil
                case .pause(let talkMs, let wakeWordOnly):
                    // The pause's line: what turn-1-mini says from here on.
                    utterance.pause = PauseRecord(talkMs: talkMs, wakeWordOnly: wakeWordOnly, at: utterance.samples,
                                                  miniAtPause: utterance.miniLatest, miniPeak: utterance.miniLatest,
                                                  miniPeakMs: utterance.miniLatest == nil ? nil : Int(tuning.pauseCheckMs))
                    utterance.miniPeak = utterance.miniLatest
                    if wakeWordOnly {
                        // "Control." and a breath: the turn model would call that finished. Wait for the rest.
                        deps.log("pause after the trigger word alone: waiting for the rest")
                    }
                }
                if self.utterance == nil { break }
            }
            if let utterance = self.utterance { checkMiniEnding(utterance) }
            publishGauge()
            return
        }
        guard phase == .listening else { return }
        if let deaf = state.deaf {
            // Deaf to the trigger word until this ends.
            if standingAside == nil { deps.record("stood-aside", ["why": deaf.why]) }
            standingAside = deaf.cause
                return
        }
        if standingAside != nil {
            standingAside = nil
            deps.record("listening-again", [:])
            listener.resume()
        }
        for candidate in listener.push([frame]) {
            // Always listening any words will do; otherwise they must start with a consumer's word.
            // Through our own voice too: any words interrupt, and what leaks through is told from the user
            // by `deps.isEcho` (its words are a run of what was just said), not by needing the trigger word.
            let window = conversation
            let throughEcho = state.throughEcho
            deps.log("speech after \(candidate.noSpeechBeforeMs)ms without speech — checking its start "
                     + (window ? "for words" : "for a trigger word"))
            let overVoice = state.clientSpeaking || state.voiceOperatorSpeaking
            checking += 1
            deps.check(candidate.clip) { [weak self] answer in
                self?.checked(candidate, window: window, overVoice: overVoice, throughEcho: throughEcho, answer: answer)
            }
        }
    }

    private func checked(_ candidate: WakeCandidate, window: Bool, overVoice: Bool, throughEcho: Bool = false,
                         answer: CheckAnswer) {
        checking -= 1
        publishState()
        let heard: String
        switch answer {
        case .heard(let words): heard = words
        case .failed(let error):
            deps.log("cannot check the trigger word: \(error)")
            heard = ""
        }
        let verdict = HandsFreePhrases.judge(heard, consumers: consumers)
        // A call's voice already cut off as they began: this check is for those words.
        let early = earlyCut.flatMap { deps.now() - $0.at < 5_000 ? $0 : nil }
        earlyCut = nil
        // Always listening, words for another consumer go to it; the rest to the focus.
        let client: String? = window ? (verdict.addressee ?? focus ?? owner) : verdict.addressee
        var match = window ? verdict.words : client != nil
        // Locked: only Operator, by name, is heard at all — for "Operator, unlock". Nothing else is told.
        let lockedOut = locked && verdict.addressee != OperatorAgent.name
        if lockedOut {
            match = false
            deps.record("locked-out", ["heard": heard])
        }
        var echoRejected = false
        if match, throughEcho, deps.isEcho(heard) {
            echoRejected = true
            deps.log("\"\(heard)\" is what our own voice just said: echo, not the user")
            deps.record("echo-rejected", ["heard": heard])
            match = false
        }
        deps.log(match
            ? (window ? "words, always listening: dictating from its start"
                      : "it is for \(verdict.addressee ?? ""): dictating from its start")
            : (window ? "not words (a cough, filler, nothing)" : "not a consumer's word"))
        var checkDetail: [String: Any] = ["match": match, "mode": window ? "speech" : "wake-word",
                                          "wakeWord": verdict.addressee != nil, "noSpeechBeforeMs": candidate.noSpeechBeforeMs,
                                          "spokeMs": candidate.spokeMs, "overVoice": overVoice]
        if throughEcho { checkDetail["throughEcho"] = true }
        deps.record("check", checkDetail)
        if !match, !window, !lockedOut, phase == .listening, live {
            emit(nil, .notTrigger(heard: heard, throughEcho: throughEcho, echo: echoRejected))
        }
        if !match, !heard.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // Only the second or so its check heard: speech for nobody is not transcribed further.
            emit(nil, .heard(text: heard, outcome: lockedOut ? "locked" : echoRejected ? "echo" : "ignored", client: nil))
        }
        // Through our own voice, nothing that was not for a consumer counts: it was most likely that voice.
        if !match, !window, !lockedOut, phase == .listening, live, !throughEcho { notAddressed() }
        if early != nil { deps.record("interrupt-checked", ["heard": heard, "match": match]) }
        if let early, !match {
            // Cut off for a cough, or nothing: its consumer is told no words came, and carries on.
            deps.log("cut the client's voice off, then heard no words: it carries on")
            deps.record("empty-interruption", ["early": true])
            emit(early.speaker == owner ? nil : early.speaker,
                 .transcript(text: "", trigger: nil, body: "", interrupted: true, reason: "lost"))
        }
        guard match, let client, phase == .listening, live else {
            unduckIfDone()
            publishState()
            return
        }
        // Said over a voice on this source — the owner's, or a consumer's Voice Operator speaks for: cut it off, dated to when they began.
        let state = sourceState()
        // Locked, nobody's voice is cut off: "Operator, unlock" is said over it.
        let interrupting = early != nil || (!locked && (state.clientSpeaking || state.voiceOperatorSpeaking))
        // Whose voice it is: a consumer Voice Operator is speaking for, else the owner's.
        let speaker = early?.speaker ?? state.speakingClient.flatMap { consumers[$0] != nil ? $0 : nil } ?? owner
        if interrupting, early == nil {
            // From the first syllable, in audio heard — so a check that took a while costs none of it.
            let msAgo = Int(listener.msSince(candidate.start).rounded())
            deps.log("\(window ? "words" : "the trigger word") over the client's voice: cutting it off as of \(msAgo)ms ago")
            var detail: [String: Any] = ["mode": window ? "speech" : "wake-word", "cutInMsAgo": msAgo, "heard": heard]
            if throughEcho { detail["throughEcho"] = true }
            // How far into the reply they began: echo leaking through cancellation starts early, and the same each time.
            if let e = echo { detail["intoReplyMs"] = max(0, Int(Double(e.frames) * HandsFreeAudio.frameMs) - msAgo) }
            echo?.cutIns += 1
            if speaker != owner { detail["speaker"] = speaker }
            deps.record("interrupt", detail)
            // To whoever's voice it was: the owner's, unless Voice Operator was speaking for another consumer.
            emit(speaker == owner ? nil : speaker, .cutIn(msAgo: msAgo))
        }
        // Only words for the consumer that was speaking interrupted it.
        respond(candidate, client: client, addressed: verdict.addressee != nil,
                interrupted: interrupting && client == speaker)
    }

    // MARK: - Dictation

    private func respond(_ candidate: WakeCandidate, client: String, addressed: Bool, interrupted: Bool) {
        setPhase(.hearing)
        emit(nil, .cue(.dictationStart))
        let backlog = listener.audioSince(candidate.start)
        let backlogMs = HandsFreeAudio.ms(samples: backlog.count)
        let dictation = deps.beginDictation(client, backlog)
        let endpointer = UtteranceEndpointer(tuning: tuning, alreadyMs: backlogMs,
                                             alreadySpokeMs: Double(candidate.spokeMs), wakeWordStart: addressed)
        let utterance = Utterance(client: client, addressed: addressed, dictation: dictation, endpointer: endpointer,
                                  interrupted: interrupted, samples: backlog.count)
        utterance.startedAt = deps.now() - backlogMs
        recordStart(utterance)
        utterance.mini = deps.continuousTurn()
        feedMini(utterance, backlog)
        self.utterance = utterance
        utterance.backstop = deps.after(tuning.maxUtteranceMs + 10_000) { [weak self, weak utterance] in
            guard let self, let utterance, self.utterance === utterance else { return }
            self.end(.lost)
        }
        publishGauge()
    }

    /// `mini`: turn-1-mini said they had finished, and they stayed quiet `miniHoldMs`.
    /// `stopped`: turned off on purpose mid-dictation (`stop`).
    /// `sourceLost`: the source went mid-dictation — a phone's stream dropped (the app replaced, the
    /// network gone), the Mac's microphone stalled — and what was heard up to then is sent, not dropped.
    private enum EndReason: String { case mini, silence, tooLong = "too-long", lost, stopped, sourceLost = "source-lost" }

    /// After turn-1-mini first reaches its threshold in a silence, how long the
    /// quiet must go on before the dictation ends: speech in it cancels the ending.
    static let miniHoldMs: Double = 500

    private func end(_ reason: EndReason) {
        guard let utterance, !utterance.ended else { return }
        utterance.ended = true
        utterance.backstop?.cancel()
        closePause(utterance, outcome: reason.rawValue)
        self.utterance = nil
        // When the speech itself ended: the quiet that ended it is not part of it.
        let speechEndedAt = deps.now() - utterance.endpointer.quietMs
        deps.record("ended", ["reason": reason.rawValue, "client": utterance.client,
                              "startedAt": Self.iso(utterance.startedAt), "speechEndedAt": Self.iso(speechEndedAt),
                              "speechMs": Int(speechEndedAt - utterance.startedAt)])
        lastDictation = (speechEndedAt, reason.rawValue)
        if reason == .lost {
            deps.log("the source stopped mid-dictation")
            utterance.dictation.cancel()
            if utterance.interrupted { carryOn(utterance) }
            finishedDictation()
            return
        }
        setPhase(.sending)
        publishGauge(keepingTurn: utterance)
        transcribing = utterance
        utterance.dictation.finish { [weak self] result in
            guard let self, self.transcribing === utterance else { return }
            self.transcribing = nil
            switch result {
            case .success(let transcript):
                self.transcribed(utterance, transcript, reason: reason.rawValue)
            case .failure(let error):
                self.deps.log("dictation failed: \(error)")
                self.emit(nil, .cue(.error))
                if utterance.interrupted { self.carryOn(utterance) }
            }
            self.finishedDictation()
            self.stopped()
        }
    }

    /// An utterance's words: Operator's command acted on here (`HandsFreePhrases.OperatorCommand`),
    /// anything else to its consumer — nothing while locked — then the cue for the mode the user is now in.
    private func transcribed(_ utterance: Utterance, _ transcript: Transcript, reason: String) {
        let text = transcript.text
        let words = consumers[utterance.client] ?? []
        let body = HandsFreePhrases.body(text, words: words)
        // Said to the consumer with its word: whether Apple's model heard it first, or the transcript has it.
        let addressed = utterance.addressed || body != text.trimmingCharacters(in: .whitespacesAndNewlines)
        let command = utterance.client == OperatorAgent.name
            ? HandsFreePhrases.operatorCommand(text, operatorWords: words, consumers: consumers) : nil
        deps.log("\(text.count) chars to \(utterance.client) (ended on \(reason)"
                 + (utterance.interrupted ? ", having cut it off" : "") + (command.map { ", \($0.name)" } ?? "") + ")")
        if let command {
            emit(nil, .heard(text: text, outcome: locked && command.reachesAgent ? "locked" : "command", client: command.name))
            operatorCommand(command, utterance)
            return
        }
        // Locked, nothing reaches the agents; what is said to Operator still does.
        if locked, utterance.client != OperatorAgent.name {
            emit(nil, .heard(text: text, outcome: "locked", client: utterance.client))
            deps.log("\(text.count) chars dropped: locked")
            deps.record("dropped-locked", ["client": utterance.client, "chars": text.count])
            deps.record("transcribed", ["client": utterance.client, "addressed": addressed, "locked": true])
            cueMode()
            return
        }
        let timing = utterance.lostAudio ? nil : transcript.words.map {
            TranscriptTiming(startedAt: utterance.startedAt, words: $0)
        }
        let trigger = addressed ? words.first : nil
        // Always listening follows whoever the user last spoke to by name — but not Operator,
        // which answers and leaves the conversation where it was.
        if addressed, focus != nil, focus != utterance.client, utterance.client != OperatorAgent.name {
            changeFocus(utterance.client, why: "spoken to by name")
        }
        emit(utterance.client, .transcript(text: text, trigger: trigger, body: body, interrupted: utterance.interrupted,
                                           reason: reason, command: nil, timing: timing))
        if !text.isEmpty { emit(nil, .heard(text: text, outcome: "sent", client: utterance.client)) }
        deps.record("transcribed", ["client": utterance.client, "addressed": addressed, "command": NSNull()])
        cueMode()
    }

    /// One of Operator's commands. While the microphone is locked, all but those with words for an
    /// agent (call, tell) count. The speaker going off tells every consumer to go quiet — their
    /// voices cut off. Operator is not asked; the host does the speaker (`operatorCommanded`).
    private func operatorCommand(_ command: HandsFreePhrases.OperatorCommand, _ utterance: Utterance) {
        perform(command, client: utterance.client)
        deps.record("transcribed", ["client": utterance.client, "addressed": true, "command": command.name, "locked": locked])
        cueMode()
    }

    /// The phone app's lock button (2026-12-10): "Operator, lock" without the words — the same
    /// lock, speaker off and cue, for every source. Only ever locks; already locked, nothing.
    func lockByButton() {
        guard !locked else { return }
        deps.record("lock-button", [:])
        perform(.lock, client: owner)
        cueMode()
    }

    private func perform(_ command: HandsFreePhrases.OperatorCommand, client: String) {
        if locked, command.reachesAgent {
            deps.log("\"\(command.name)\" dropped: locked")
            deps.record("dropped-locked", ["client": client, "command": command.name])
        } else {
            // Before the change, so the host knows a lock is spoken for before it hears of the lock.
            deps.operatorCommanded(command)
            switch command {
            case .call(let client, let message):
                changeFocus(client, why: "\"Operator, call\"")
                // Said in the same breath: for the agent called, as if said to it.
                if let message { relay(message, to: client, why: "call") }
            case .tell(let client, let message):
                relay(message, to: client, why: "tell")
            case .hangUp: changeFocus(nil, why: "\"Operator, hang up\"")
            case .lock, .stopTalking, .stopListening, .speakOnly, .listenOnly, .unlock:
                let why = "\"Operator, \(command.name.replacingOccurrences(of: "-", with: " "))\""
                if let micLocked = command.micLocked {
                    // Unlocked: split attention. A change only the speaker sees leaves attention be.
                    if micLocked != locked || command == .unlock { changeLock(micLocked, why: why) }
                }
                if command.speakerOn == false {
                    for other in consumers.keys.sorted() where other != OperatorAgent.name {
                        emit(other, .transcript(text: "", trigger: nil, body: "", interrupted: false, reason: "lock", command: .quiet))
                    }
                }
            }
        }
    }

    /// Words Operator was asked to pass on, to `client` as if said to it.
    private func relay(_ message: String, to client: String, why: String) {
        emit(client, .transcript(text: message, trigger: nil, body: message, interrupted: false,
                                 reason: why, command: nil, timing: nil))
        emit(nil, .heard(text: message, outcome: "sent", client: client))
        deps.log("\(message.count) chars passed on (\(why)) to \(client)")
    }

    /// The cue for the mode the user is in: whether the next words need a consumer's word.
    private func cueMode() {
        emit(nil, .cue(conversation ? .alwaysListening : .splitAttention))
    }

    private func finishedDictation() {
        guard utterance == nil else { return }
        setPhase(live ? .listening : .off)
        listener.resume()
        publishGauge()
        publishState()
    }

    /// Cut off, then nothing caught: the client is told there are no words, so
    /// its voice can say it had not finished and carry on.
    private func carryOn(_ utterance: Utterance) {
        deps.log("cut the client's voice off, then caught nothing: it carries on")
        deps.record("empty-interruption", [:])
        emit(utterance.client, .transcript(text: "", trigger: nil, body: "", interrupted: true, reason: "lost"))
    }

    /// Feed turn-1-mini the dictation's audio; keep its latest answer, and its
    /// highest since the pause began. A model that fails is dropped for the
    /// rest of the dictation.
    private func feedMini(_ utterance: Utterance, _ pcm: [Int16]) {
        guard let mini = utterance.mini, !pcm.isEmpty else { return }
        let probs: [Float]
        do { probs = try mini.push(pcm) } catch {
            deps.log("turn-1-mini failed: \(error)")
            utterance.mini = nil
            return
        }
        guard let last = probs.last else { return }
        utterance.miniLatest = Double(last)
        // The first frame at or over its threshold in this pause, timed to its own 20 ms frame.
        if var pause = utterance.pause, pause.miniCrossedMs == nil,
           let i = probs.firstIndex(where: { Double($0) >= TurnOneMini.threshold }) {
            let endMs = HandsFreeAudio.ms(samples: utterance.samples - pause.at) + tuning.pauseCheckMs
            pause.miniCrossedMs = max(0, Int(endMs) - (probs.count - 1 - i) * 20)
            utterance.pause = pause
        }
        if utterance.pause != nil, let top = probs.max().map(Double.init), top > (utterance.miniPeak ?? -1) {
            utterance.miniPeak = top
            if var pause = utterance.pause {
                pause.miniPeak = top
                pause.miniPeakMs = Int(HandsFreeAudio.ms(samples: utterance.samples - pause.at)) + Int(tuning.pauseCheckMs)
                utterance.pause = pause
            }
        }
    }

    /// The last dictation's end, for the next one's `started` line.
    private var lastDictation: (speechEndedAt: Double, endedBy: String)?

    /// A dictation's first syllable, and how soon after the last one's speech
    /// ended — a gap of a second or two after one turn-1-mini ended (`mini`)
    /// says it ended the turn too early: they had not finished.
    private func recordStart(_ utterance: Utterance) {
        var detail: [String: Any] = ["client": utterance.client, "startedAt": Self.iso(utterance.startedAt),
                                     "backlogMs": Int(HandsFreeAudio.ms(samples: utterance.samples))]
        if let last = lastDictation {
            detail["gapFromPreviousMs"] = Int(utterance.startedAt - last.speechEndedAt)
            detail["previousEndedBy"] = last.endedBy
        }
        deps.record("started", detail)
    }

    private static func iso(_ ms: Double) -> String {
        ISO8601DateFormatter.withFractions.string(from: Date(timeIntervalSince1970: ms / 1000))
    }

    /// turn-1-mini decides when the dictation ends: the first time in a silence
    /// its answer reaches its threshold (`TurnOneMini.threshold`; 0.5 on trial
    /// for now), the dictation ends `miniHoldMs` later — unless speech comes back
    /// first, which cancels the ending and listening goes on. After the trigger
    /// word alone the ending waits: "Control." and a breath is not the end.
    /// The silence timeout stays the fallback. Every crossing, ending and
    /// cancellation is recorded (`mini-ending`).
    private func checkMiniEnding(_ utterance: Utterance) {
        let quiet = utterance.endpointer.quietMs
        if let ending = utterance.miniEnding {
            let heldMs = HandsFreeAudio.ms(samples: utterance.samples - ending.at)
            if quiet == 0 {
                utterance.miniEnding = nil
                utterance.miniCancels += 1
                deps.log(String(format: "turn-1-mini's ending cancelled: speech again %.0f ms after it crossed", heldMs))
                deps.record("mini-ending", ["outcome": "cancelled", "p": ending.p, "crossedAtQuietMs": Int(ending.quietMs),
                                            "afterMs": Int(heldMs)])
            } else if heldMs >= Self.miniHoldMs {
                if utterance.pause?.wakeWordOnly == true { return }
                deps.log(String(format: "turn-1-mini: finished (%.2f at %.0f ms of quiet, held %.0f ms)",
                                ending.p, ending.quietMs, heldMs))
                deps.record("mini-ending", ["outcome": "ended", "p": ending.p, "crossedAtQuietMs": Int(ending.quietMs),
                                            "afterMs": Int(heldMs), "cancelledBefore": utterance.miniCancels])
                end(.mini)
            }
        } else if quiet > 0, let p = utterance.miniLatest, p >= TurnOneMini.threshold {
            utterance.miniEnding = (utterance.samples, p, quiet)
            deps.log(String(format: "turn-1-mini crossed %.2f (%.2f) %.0f ms into the quiet: ending in %.0f ms unless they speak",
                            TurnOneMini.threshold, p, quiet, Self.miniHoldMs))
            deps.record("mini-ending", ["outcome": "crossed", "p": p, "crossedAtQuietMs": Int(quiet)])
        }
    }

    /// The pause is over — they carried on, or the dictation ended: its line in the record.
    private func closePause(_ utterance: Utterance, outcome: String) {
        guard let pause = utterance.pause else { return }
        utterance.pause = nil
        var detail: [String: Any] = [
            "talkMs": pause.talkMs, "outcome": outcome, "wakeWordOnly": pause.wakeWordOnly,
            "silenceMs": Int(HandsFreeAudio.ms(samples: utterance.samples - pause.at)) + Int(tuning.pauseCheckMs),
            "miniThreshold": TurnOneMini.threshold,
        ]
        if let p = pause.miniAtPause { detail["miniAtPause"] = p }
        if let p = pause.miniPeak { detail["miniPeak"] = p }
        if let ms = pause.miniPeakMs { detail["miniPeakMs"] = ms }
        if let ms = pause.miniCrossedMs { detail["miniCrossedMs"] = ms }
        deps.record("pause", detail)
    }

    // MARK: - Words for nobody

    /// Speech in split attention that did not begin with a consumer's word:
    /// ignored, silently — the user is talking to someone else.
    private func notAddressed() {
        deps.record("not-addressed", [:])
    }

    // MARK: - The client's voice

    /// Every frame while the client's voice plays with echo cancellation:
    /// anyone speaking turns it down at once, and quiet brings it back once no
    /// check is pending. `echoing`: listening through our own voice
    /// (`SourceState.throughEcho`) — recorded as a reply's echo, and turned down
    /// only if it is the client's (`speaking`).
    private func trackPlayback(_ frame: ScoredFrame, speaking: Bool, echoing: Bool = false, speaker: String? = nil) {
        guard speaking || echoing else {
            if let echo { recordEcho(echo) }
            echo = nil
            setDuck(false)
            speechRun = 0
            quietRun = 0
            return
        }
        if echoing, echo == nil { echo = Echo(throughEcho: true) }
        guard speaking else {
            setDuck(false)
            speechRun = 0
            quietRun = 0
            noteEcho(frame)
            return
        }
        if frame.p >= SpeechGate.start {
            speechRun += 1
            quietRun = 0
        } else {
            speechRun = 0
            if frame.p < SpeechGate.stop { quietRun += 1 }
        }
        // Through echo cancellation the volume is not turned down: what sounds like speech is mostly leak,
        // and a duck that comes and goes with it is the pumping. The check cuts the voice off if it was them.
        if !ducked, !echoing, speechRun >= SpeechGate.startFrames { setDuck(true) }
        // In a call everything said is for the agent: its voice stops the moment the user is heard
        // speaking, as the Fn key stops it on the Mac. Not through our own voice (that may be the
        // voice itself, which the check tells apart), nor in split attention, where it waits for
        // the check to hear a name: someone walking past must not cut it off.
        if conversation, !echoing, phase == .listening, live, earlyCut == nil, speechRun >= Self.earlyCutFrames {
            let speaker = speaker ?? owner
            let msAgo = Int((Double(speechRun) * HandsFreeAudio.frameMs).rounded())
            earlyCut = (speaker, deps.now())
            echo?.cutIns += 1
            deps.log("speech over the client's voice in a call: cutting it off at once, as of \(msAgo)ms ago")
            var detail: [String: Any] = ["mode": "call", "cutInMsAgo": msAgo]
            if let e = echo { detail["intoReplyMs"] = max(0, Int(Double(e.frames) * HandsFreeAudio.frameMs) - msAgo) }
            if echoing { detail["throughEcho"] = true }
            if speaker != owner { detail["speaker"] = speaker }
            deps.record("interrupt", detail)
            emit(speaker == owner ? nil : speaker, .cutIn(msAgo: msAgo))
        }
        unduckIfDone()
        noteEcho(frame)
    }

    /// What the source heard while the client's voice played through echo
    /// cancellation, one reply at a time: how much of it still sounded like
    /// speech, how loud, and how soon — the record that says whether
    /// interrupting by voice can work on this device, and why the client's
    /// voice was cut off when nobody spoke. Spaceterm's page kept it as
    /// `hands-free-echo` before hands-free moved here.
    private struct Echo {
        var frames = 0
        var speechFrames = 0
        var run = 0
        var longestRun = 0
        /// Frames into the reply when speech was first heard.
        var firstSpeechFrame: Int?
        var sumDb = 0.0
        var maxDb = -120.0
        var ducks = 0
        var cutIns = 0
        /// Heard through the echo experiment, not a headset's or the phone's own cancellation alone.
        var throughEcho = false
    }
    private var echo: Echo?

    private func noteEcho(_ frame: ScoredFrame) {
        var e = echo ?? Echo()
        let db = levelDb(frame.pcm)
        e.frames += 1
        e.sumDb += db
        e.maxDb = max(e.maxDb, db)
        if frame.p >= SpeechGate.start {
            e.speechFrames += 1
            e.run += 1
            e.longestRun = max(e.longestRun, e.run)
            if e.firstSpeechFrame == nil { e.firstSpeechFrame = e.frames - 1 }
        } else {
            e.run = 0
        }
        echo = e
    }

    private func recordEcho(_ e: Echo) {
        let ms = { (frames: Int) in Int((Double(frames) * HandsFreeAudio.frameMs).rounded()) }
        var detail: [String: Any] = [
            "seconds": (Double(e.frames) * HandsFreeAudio.frameMs / 100).rounded() / 10,
            "speechPercent": 100 * e.speechFrames / max(1, e.frames),
            "longestSpeechMs": ms(e.longestRun),
            "micMeanDb": Int((e.sumDb / Double(max(1, e.frames))).rounded()),
            "micMaxDb": Int(e.maxDb.rounded()),
            "ducks": e.ducks, "cutIns": e.cutIns,
        ]
        if let first = e.firstSpeechFrame { detail["firstSpeechMs"] = ms(first) }
        if e.throughEcho { detail["throughEcho"] = true }
        deps.record("echo", detail)
        if e.speechFrames > 0 {
            deps.log("the client's voice played \(detail["seconds"] ?? 0)s through echo cancellation: "
                     + "\(detail["speechPercent"] ?? 0)% still sounded like speech, the first at "
                     + "\(detail["firstSpeechMs"] ?? 0)ms, peak \(detail["micMaxDb"] ?? 0) dB")
        }
    }

    private func setDuck(_ on: Bool) {
        guard ducked != on else { return }
        ducked = on
        if on { echo?.ducks += 1 }
        emit(nil, .duck(on))
        deps.record("duck", ["on": on])
    }

    /// Back up once they have been quiet a while — unless what they said is
    /// still being decided.
    private func unduckIfDone() {
        if ducked, quietRun >= Self.unduckFrames, checking == 0 { setDuck(false) }
    }

    // MARK: - Telling the clients

    private func setPhase(_ next: Phase) {
        guard phase != next else { return }
        deps.record("phase", ["from": phase.rawValue, "to": next.rawValue])
        phase = next
        publishState()
    }

    /// The state, sent only when it changed.
    private func publishState() {
        let aside = phase == .listening && live ? standingAside : nil
        let state = Event.state(phase: phase, conversation: conversation, checking: checking > 0, standingAside: aside,
                                focus: focus, locked: locked)
        guard state != lastState else { return }
        lastState = state
        emit(nil, state)
    }

    /// The gauge, sent only when a data point changed: the quiet starting or
    /// ending, the patience moving by more than a frame's worth, a turn answer.
    private func publishGauge(keepingTurn ended: Utterance? = nil) {
        /// To two places: the client draws it, it need not hear every flicker.
        func round(_ p: Double?) -> Double? { p.map { ($0 * 100).rounded() / 100 } }
        var gauge = Gauge()
        if let utterance {
            let quiet = utterance.endpointer.quietMs
            gauge.quietSince = quiet > 0 ? (deps.now() - quiet).rounded() : nil
            gauge.patienceMs = utterance.endpointer.patienceMs.rounded()
            gauge.mini = round(utterance.miniLatest)
            gauge.miniPeak = round(utterance.miniPeak)
            if case .gauge(let last)? = lastGauge,
               (last.quietSince == nil) == (gauge.quietSince == nil),
               last.mini == gauge.mini, last.miniPeak == gauge.miniPeak,
               abs((last.patienceMs ?? 0) - (gauge.patienceMs ?? 0)) < HandsFreeAudio.frameMs * 4 {
                return
            }
        } else if let ended {
            // Sending: what ended it stays shown.
            gauge.mini = round(ended.miniLatest)
            gauge.miniPeak = round(ended.miniPeak)
        }
        let event = Event.gauge(gauge)
        guard event != lastGauge else { return }
        lastGauge = event
        emit(nil, event)
    }

    /// Held audio a resumed stream is replaying (`HandsFreeService` sets it until the backlog is in):
    /// its cues would play late, in a burst, about words said long ago (December 12), so they are
    /// not sent. Transcripts and commands go as ever.
    var catchingUp = false {
        didSet {
            guard catchingUp != oldValue else { return }
            deps.record("catching-up", ["on": catchingUp])
        }
    }

    private func emit(_ client: String?, _ event: Event) {
        if catchingUp, case .cue(let cue) = event {
            deps.record("cue-skipped-late", ["cue": cue.rawValue])
            return
        }
        deps.emit(Outgoing(client: client, event: event))
    }
}
