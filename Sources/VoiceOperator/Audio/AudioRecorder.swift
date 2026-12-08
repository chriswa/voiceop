import Accelerate
import AVFoundation

/// Captures the default input device to 16 kHz mono s16le — the format
/// recognition expects. Audio is converted *live* in the tap (AVAudioConverter from the
/// hardware format) and accumulated in memory, so callers can read partial audio
/// mid-recording: that is what lets the arbiter upload packets while the user is
/// still talking. `stop()` hands back the accumulated
/// samples; the arbiter decides whether they are kept for history/retry.
///
/// `onFirstAudio` fires the moment the first buffer with real frames arrives.
/// That instant — not `start()` returning — is when the microphone is genuinely
/// live, so it is both what the "safe to talk" chirp waits for and the number to
/// look at when words go missing from the front of a dictation.
///
/// Requires the Microphone entitlement + user grant at runtime. Emits capture
/// diagnostics (input format, peak level, frame count) to `Log` so silent-audio
/// problems ("you" hallucinations from Whisper) are easy to spot.
final class AudioRecorder: @unchecked Sendable {
    /// The ASR wire format: 16 kHz mono 16-bit PCM (2 bytes per sample).
    static let asrSampleRate = 16_000

    /// Replaced, never mutated in place, when another engine in this process
    /// has played audio since it was built — see `replaceEngineIfStale`.
    /// Written only on `engineQueue`, under `lock`; read without the lock only
    /// on `engineQueue`.
    private var engine = AVAudioEngine()

    /// Bumped by `noteOutputEngineStarted()`; compared against
    /// `engineBuiltAtOutputStart` to tell whether `engine` has gone stale.
    private static let outputStartsLock = NSLock()
    nonisolated(unsafe) private static var outputStarts = 0
    private var engineBuiltAtOutputStart = 0
    /// `engine`'s input was pointed at the Mac's own microphone (`applyInputChoiceOnQueue`).
    /// A fresh engine follows the system's default input again.
    private var engineOnMacMicrophone = false

    /// Whether a microphone opened now would be the Mac's own, under a headset
    /// (`AudioPreferences.macMicrophoneWithHeadsets`): then the headset does not switch.
    static var willUseMacMicrophone: Bool {
        AudioPreferences.macMicrophoneWithHeadsets && OutputDevice.isWireless && OutputDevice.builtInMicrophone() != nil
    }

    /// Every touch of the engine graph — tap install/removal, start, stop — runs
    /// here, and nowhere else. Three reasons, and the last two are the important
    /// ones:
    ///
    ///  1. `AVAudioEngine.start()` blocks until the input device is actually
    ///     running, which on an idle built-in microphone is routinely 700–1000 ms
    ///     (measured on a 2019 Intel MacBook Pro; the tail reaches 4 s). It cannot
    ///     be on the main thread — see `start()`.
    ///  2. Because it is *serial*, a stop always executes after the start it
    ///     follows even when that start is still parked in the driver, and the
    ///     next dictation's tap install always executes after that stop. Ordering
    ///     the graph mutations any other way lets a new recording's tap be torn
    ///     down by the previous recording's stop.
    ///  3. It is shared with `NarrationDucker`, whose Voice Processing I/O graph
    ///     owns the same input device — see `AudioGraphQueue`.
    private let engineQueue = AudioGraphQueue.shared

    /// Everything the audio-tap thread and the main thread share. `AVAudioConverter`
    /// is not thread-safe and `stop()` flushes it from the main thread, so it lives
    /// under the same lock as the buffer it writes into.
    private let lock = NSLock()
    private var converter: AVAudioConverter?
    private var inputSampleRate: Double = 0
    /// Converted s16le@16k bytes captured so far.
    private var captured = Data()
    /// Bumped by every `start()`. A tap callback still unwinding on the audio
    /// thread when the next recording begins carries the old value and is
    /// dropped — otherwise its buffer would be prepended to the new recording
    /// and its `sawFirstAudio` write would suppress the new "safe to talk" cue.
    private var generation = 0
    private var sawFirstAudio = false
    /// The first buffer that is not digital silence has arrived (`onFirstSound`).
    private var sawFirstSound = false
    private var firstSoundHandler: (@Sendable () -> Void)?
    private var meteringStartByte = 0
    private var trace: DictationTrace?
    private var firstAudioHandler: (@Sendable () -> Void)?
    private var startFailureHandler: (@Sendable (String) -> Void)?
    /// The bus format the live tap is delivering, recorded when the tap was
    /// installed. Held here rather than captured into a queue block:
    /// `AVAudioFormat` is not `Sendable`, and this class already takes
    /// responsibility for its own state via `lock`. Only reported; the converter
    /// follows the buffers themselves (`converterLocked`).
    private var tapFormat: AVAudioFormat?

    /// Whether the capture graph is held open between dictations — the "Keep
    /// Microphone Always On" preference (`AudioPreferences`).
    ///
    /// A Bluetooth headset renegotiates its codec every time an input stream
    /// opens or closes, so an AirPods user pays a stall *and* an audible drop in
    /// playback quality at both ends of every dictation. Holding the input open
    /// costs a permanently lit microphone indicator and leaves the headset in its
    /// voice profile for good; in exchange the switch simply never happens.
    private var alwaysOn = false
    /// Whether tap buffers are being kept. False between dictations, including
    /// while the always-on tap is running — that audio is dropped on the audio
    /// thread without ever reaching the converter.
    private var capturing = false
    /// Bumped every time the tap is installed or removed. A buffer still
    /// unwinding from a tap we have since torn down carries an older value and is
    /// dropped, the way `generation` retires a stale *recording's* buffers.
    /// The two are separate because with the microphone held open one tap serves
    /// every dictation, so tap identity no longer tracks recording identity.
    private var tapNumber = 0
    /// Whether the tap is installed and the device running *right now*. Written
    /// on `engineQueue` once the graph has actually changed; read by `start()` to
    /// decide whether it can skip the device wake-up entirely.
    private var micIsOpen = false

    /// Rebuilds attempted inside the current `rebuildWindow`, and when that
    /// window opened. The burst limiter that stops us fighting a device
    /// something else keeps moving.
    private var rebuildCount = 0
    private var rebuildWindowStart: Date?
    /// Set when the limiter has given up: the preference is still on, but we have
    /// stopped rebuilding the graph for configuration changes. Cleared whenever
    /// `setAlwaysOn` turns the hold back on, which is what an AirPod going back
    /// in the ear does (via `AppCoordinator.applyMicrophonePolicy`).
    private var holdSuspended = false

    /// Hands-free's ear on the microphone: every tap buffer, recording or not,
    /// converted to 16 kHz s16le with its own converter and handed over on the
    /// audio thread. While set, the microphone is held open as if always-on.
    /// A recording beside it is unaffected — the two never share a converter
    /// or a buffer. See `setListener`. With each buffer, the host time of its
    /// first sample, for lining it up with what was playing (`MacEchoPath`).
    private var listener: (@Sendable (Data, UInt64) -> Void)?
    private var listenerConverter: AVAudioConverter?
    /// The listener's first buffer has been logged (raw and converted levels).
    private var listenerSawAudio = false

    /// What the open microphone has delivered since it was opened, for the
    /// stall watchdog — see `checkDelivery`.
    private var delivery = DeliveryWatch()
    /// The current recording's share of what `delivery` sees, for its trace line.
    private var recordingDelivery = RecordingDelivery()
    /// The watchdog has reported a stall that no buffer has yet answered.
    private var deliveryStalled = false
    /// A recording's engine stalled: it is swapped for a fresh one once that
    /// recording stops, never under it.
    private var replaceAfterStop = false
    /// Stall rebuilds inside the current `stallWindow`, and when it opened.
    private var stallRebuilds = 0
    private var stallWindowStart: Date?
    /// Out of stall rebuilds: the watchdog says so once and stops. Re-armed by
    /// anything that wants the microphone afresh — `start()`, `setListener`,
    /// `setAlwaysOn`.
    private var stallGaveUp = false
    private var deliveryHandler: (@Sendable (Delivery) -> Void)?
    private var watchdog: DispatchSourceTimer?

    /// Duration (seconds) of the most recently stopped clip.
    private(set) var lastDurationSeconds: Double = 0
    /// Peak amplitude and RMS energy of the most recently stopped clip (0…1).
    /// Used to skip transcription when the user said nothing (silence gate).
    private(set) var lastPeak: Float = 0
    private(set) var lastRMS: Float = 0

    enum RecorderError: Error { case alreadyRecording, notRecording, conversionFailed }

    private(set) var isRecording = false

    init() {
        engineBuiltAtOutputStart = Self.outputStartCount
        // Build the input node now, on the graph queue ahead of anything else
        // queued there, so it never comes into being while `NarrationDucker`'s
        // Voice Processing I/O graph holds the microphone or is letting it go.
        // An input node built then is broken for the life of its engine: it
        // claims the built-in microphone's usual 1 channel, delivers 3 channels
        // of near-silence, and every dictation fails until the app restarts. The
        // first dictation after a launch used to build it, so barging in on
        // speech that began right after a launch could do this.
        engineQueue.async { [engine] in _ = engine.inputNode }
        NotificationCenter.default.addObserver(
            self, selector: #selector(configurationChanged),
            name: .AVAudioEngineConfigurationChange, object: engine)
        let timer = DispatchSource.makeTimerSource(queue: engineQueue)
        timer.schedule(deadline: .now() + Self.watchdogInterval, repeating: Self.watchdogInterval)
        timer.setEventHandler { [weak self] in self?.checkDelivery() }
        timer.resume()
        watchdog = timer
    }

    // MARK: - Engines that go stale

    /// Another `AVAudioEngine` in this process has started playing — the speech
    /// player. Called by it, from any thread.
    ///
    /// **A capture engine built before that can no longer open AirPods.**
    /// Measured (2026-10-13, macOS 26, AirPods, a standalone probe with no Voice
    /// Operator code in it): an engine's input runs through Core Audio's
    /// `CADefaultDeviceAggregate` at 48 kHz and leaves the headset in its music
    /// profile, dictation after dictation. Once a second engine has played
    /// anything to the AirPods, starting that *same* capture engine instead drops
    /// the headset into its 24 kHz call profile; the engine then dies in a
    /// configuration change and can never start again at 24 kHz (-10868,
    /// `InitializeActiveNodesInInputChain`). Every rebuild re-opens the device,
    /// re-triggers the switch and dies again: the microphone indicator flickers,
    /// nothing is captured, and every dictation fails until the app restarts. A
    /// brand-new engine built after the playback opens the AirPods normally.
    static func noteOutputEngineStarted() {
        outputStartsLock.lock(); outputStarts += 1; outputStartsLock.unlock()
    }

    private static var outputStartCount: Int {
        outputStartsLock.lock(); defer { outputStartsLock.unlock() }; return outputStarts
    }

    /// Build the replacement engine now, off the dictation's critical path,
    /// rather than inside the next dictation's start. Constructing one costs
    /// about a second (measured 0.9–1.1 s, almost all of it in the first
    /// `inputNode` access) — a second the user would otherwise spend waiting
    /// for the "safe to talk" cue. Call it once the speech player is gone.
    func replaceEngineIfStale() {
        engineQueue.async { [weak self] in self?.replaceEngineIfStaleOnQueue() }
    }

    /// Swap in a fresh engine if `engine` has gone stale (see
    /// `noteOutputEngineStarted`) and the output is a Bluetooth headset — the
    /// only place the stale engine is known to fail. Elsewhere the old engine
    /// keeps working and costs nothing to keep, and it is still marked stale
    /// should a headset become the output later. Only with the microphone shut:
    /// a running tap is never pulled out from under a recording.
    /// **engineQueue only.**
    private func replaceEngineIfStaleOnQueue() {
        let starts = Self.outputStartCount
        lock.lock()
        let open = micIsOpen
        lock.unlock()
        guard !open, starts != engineBuiltAtOutputStart, OutputDevice.isWireless else { return }
        let ms = installFreshEngine()
        Log.log(String(format: "recorder: rebuilt the capture engine after speech playback (%.0f ms) — %@",
                       ms, OutputDevice.summary))
    }

    /// Swap `engine` for a brand-new one, returning how long that took in
    /// milliseconds. Only with the microphone shut. **engineQueue only.**
    private func installFreshEngine() -> Double {
        let began = Date()
        let starts = Self.outputStartCount
        let fresh = AVAudioEngine()
        // The slow part. Done before the swap so `start()`, which reads the input
        // format on the caller's thread, never meets an engine that has not paid it.
        _ = fresh.inputNode
        let old = engine
        NotificationCenter.default.removeObserver(self, name: .AVAudioEngineConfigurationChange, object: old)
        NotificationCenter.default.addObserver(
            self, selector: #selector(configurationChanged),
            name: .AVAudioEngineConfigurationChange, object: fresh)
        lock.lock()
        engine = fresh
        engineBuiltAtOutputStart = starts
        engineOnMacMicrophone = false
        lock.unlock()
        return Date().timeIntervalSince(began) * 1000
    }

    deinit {
        watchdog?.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    /// Fired once per recording, on the audio thread, when the first buffer
    /// containing frames arrives. Set it before `start()`.
    /// `block` once the microphone has closed (or stayed open) after `stop()`:
    /// queued behind the teardown `stop()` queued. On the recorder's queue.
    func afterMicClosed(_ block: @escaping @Sendable () -> Void) {
        engineQueue.async { block() }
    }

    /// Fired once per recording, on the audio thread, when the first buffer
    /// that is not exact zeros arrives. A Bluetooth headset's microphone hands
    /// over zeros while its link is still coming up — AirPods switching into
    /// their call profile — so this, not `onFirstAudio`, is when it can hear.
    var onFirstSound: (@Sendable () -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return firstSoundHandler }
        set { lock.lock(); firstSoundHandler = newValue; lock.unlock() }
    }

    var onFirstAudio: (@Sendable () -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return firstAudioHandler }
        set { lock.lock(); firstAudioHandler = newValue; lock.unlock() }
    }

    /// Fired **on the main thread** if the audio device fails to come up. `start()`
    /// only validates the graph synchronously; the device is spun up afterwards,
    /// so this is the only way a caller learns that the microphone never opened.
    /// `isRecording` is already back to false by the time it runs. Carries a
    /// rendered reason rather than the `Error` itself, which is not `Sendable`.
    var onStartFailed: (@Sendable (String) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return startFailureHandler }
        set { lock.lock(); startFailureHandler = newValue; lock.unlock() }
    }

    /// What the stall watchdog saw, delivered **on the main thread**. See
    /// `checkDelivery`.
    enum Delivery: Sendable, Equatable {
        /// The open microphone stopped handing over audio. A recording in
        /// progress is expected to be stopped at once: the fresh engine comes
        /// after it. With no recording, a fresh engine is already on its way.
        case stalled
        /// Audio is arriving again after a stall.
        case resumed
        /// Fresh engines did not bring a held microphone back; the watchdog has
        /// stopped trying until something wants the microphone afresh.
        case gaveUp
    }

    var onDelivery: (@Sendable (Delivery) -> Void)? {
        get { lock.withLock { deliveryHandler } }
        set { lock.withLock { deliveryHandler = newValue } }
    }

    /// The recording currently being captured. A tap buffer or a queued graph
    /// mutation carrying an older value belongs to a recording that has since
    /// been stopped, and is dropped.
    private var currentGeneration: Int {
        lock.lock(); defer { lock.unlock() }; return generation
    }

    /// Exclude the next `seconds` of audio from the peak/RMS measurement, counting
    /// from whatever has been captured *right now*.
    ///
    /// The "safe to talk" cue plays once capture is live rather than before it, so
    /// the microphone hears it. Left in the measurement it would read as voice
    /// energy and defeat the silence gate entirely — every stray tap of the
    /// trigger key would look like speech. Anchoring to the live byte count rather
    /// than to a fixed offset from sample zero keeps this correct no matter how
    /// long CoreAudio took to deliver that first buffer. The audio itself is
    /// untouched: this only narrows what the gate *measures*.
    func excludeFromMetering(seconds: Double) {
        lock.lock(); defer { lock.unlock() }
        meteringStartByte = captured.count + Int(seconds * Double(Self.asrSampleRate)) * 2
    }

    /// Bytes of converted audio available so far (thread-safe; grows while
    /// recording). 1 second of audio = `asrSampleRate * 2` bytes.
    var capturedByteCount: Int {
        lock.lock(); defer { lock.unlock() }
        return captured.count
    }

    /// Copy of captured bytes starting at `offset`, at most `maxCount` long
    /// (clamped to what's available; thread-safe).
    func capturedData(offset: Int, maxCount: Int) -> Data {
        lock.lock(); defer { lock.unlock() }
        guard offset < captured.count else { return Data() }
        return captured.subdata(in: offset..<min(offset + maxCount, captured.count))
    }

    /// Begin capturing.
    ///
    /// Returns as soon as the capture graph is *configured* — a millisecond or
    /// two. The audio device itself is spun up on `engineQueue`, because
    /// `AVAudioEngine.start()` blocks for as long as the hardware takes to wake,
    /// and on a built-in microphone that has gone idle that is routinely
    /// 700–1000 ms.
    ///
    /// It must not block, because this is called straight out of the trigger
    /// key's event-tap callback. Blocking here freezes key handling for the whole
    /// wake-up: the key-*up* that ends a push-to-talk, and the second press of a
    /// double-tap, both queue behind it and are then handled a second late — at
    /// which point `HotkeyMonitor` reads a 20 ms tap as a one-second hold and
    /// stops the dictation the user was trying to lock on. macOS also disables an
    /// event tap whose callback is that slow. (This is what
    /// "the Fn key does nothing for a second, then beeps on and straight off" was.)
    ///
    /// Nothing downstream needs the device to be live before this returns: the
    /// tap is installed ahead of the start, `onFirstAudio` reports the instant
    /// samples genuinely begin, and the upload pump only ever sends what has
    /// actually been captured. Failure is reported later via `onStartFailed`.
    func start(trace: DictationTrace? = nil) throws {
        guard !isRecording else { throw RecorderError.alreadyRecording }
        let auth = AVCaptureDevice.authorizationStatus(for: .audio)
        if auth != .authorized {
            Log.log("recorder: mic not authorized (status \(auth.rawValue)) — capture will be silent")
        }
        // Nothing here touches the engine: that is `engineQueue`'s alone (see
        // `init`). The converter is built from the first buffer the tap hands
        // over (`converterLocked`), so there is no format to ask the node for.
        lock.lock()
        generation += 1
        let recording = generation
        // A fresh dictation deserves a fresh rebuild budget: whatever the device
        // was doing earlier is over as far as we know, and a headset that flapped
        // an hour ago must not be why this dictation gives up on its microphone.
        rebuildCount = 0
        rebuildWindowStart = nil
        rearmWatchdogLocked()
        converter = nil
        captured = Data()
        sawFirstAudio = false
        sawFirstSound = false
        meteringStartByte = 0
        recordingDelivery = RecordingDelivery()
        capturing = true
        self.trace = trace
        let alreadyOpen = micIsOpen
        lock.unlock()
        isRecording = true

        // Always-on: the microphone is already live and its tap starts feeding
        // this recording on its very next buffer — no device wake-up, and on
        // Bluetooth no codec renegotiation. That is the whole point of the
        // preference, and it is why none of the graph work below runs. (The first
        // buffer can be up to one buffer-length old, which only ever helps: it is
        // the audio immediately *before* the key went down.)
        if alreadyOpen {
            trace?.mark("engine-live")
            return
        }

        engineQueue.async { [weak self] in
            guard let self else { return }
            // Stopped while we were queued (or while a previous start was still
            // blocked in the driver). Don't wake a device nobody is listening to.
            self.lock.lock()
            let stale = recording != self.generation
            self.lock.unlock()
            guard !stale else { return }

            var failure = self.openMic(trace: trace)
            // -10868, the engine whose input went away under it: on December 7 the AirPods moved to
            // the phone (Voice Operator's phone app took their microphone) and every Fn dictation
            // failed so until the app restarted. A brand-new engine is what the restart gave it.
            if let reason = failure, reason.contains("-10868") {
                let ms = self.installFreshEngine()
                Log.log(String(format: "recorder: the capture engine cannot start (-10868) — built a fresh one (%.0f ms), "
                               + "trying again — %@", ms, OutputDevice.summary))
                trace?.note("fresh engine after -10868")
                failure = self.openMic(trace: trace)
            }
            if let reason = failure {
                Log.log("recorder: engine start failed — \(reason)")
                trace?.note("engine start failed: \(reason)")
                self.reportStartFailure(reason, generation: recording)
            }
        }
    }

    // MARK: - Holding the microphone open

    /// Whether hands-free is listening (`setListener`).
    var hasListener: Bool { lock.withLock { listener != nil } }

    /// Hand every buffer the microphone delivers to `handler`, as 16 kHz s16le
    /// mono, until called with nil. Holds the microphone open meanwhile, whatever
    /// the always-on preference says, and a dictation records alongside as usual.
    func setListener(_ handler: (@Sendable (Data, UInt64) -> Void)?) {
        lock.lock()
        let had = listener != nil
        listener = handler
        listenerConverter = nil
        listenerSawAudio = false
        holdSuspended = false
        rebuildCount = 0
        rebuildWindowStart = nil
        rearmWatchdogLocked()
        let recording = capturing
        let keep = alwaysOn
        lock.unlock()
        guard (handler != nil) != had, !recording else { return }
        Log.log("recorder: hands-free \(handler != nil ? "holds the microphone open" : "lets the microphone go")")
        if handler != nil { openMicAfterSettling() } else if !keep { engineQueue.async { [weak self] in self?.closeMic() } }
    }

    /// Whether the microphone is held open between dictations.
    var isAlwaysOn: Bool {
        lock.lock(); defer { lock.unlock() }; return alwaysOn
    }

    /// Turn the always-open microphone on or off.
    ///
    /// Applied immediately when idle. Flipped *during* a dictation it only
    /// records the wish — the graph must not be rebuilt under a live recording —
    /// and `stop()` reconciles, so turning it on mid-dictation keeps the device
    /// up afterwards and turning it off releases it.
    func setAlwaysOn(_ on: Bool) {
        lock.lock()
        guard on != alwaysOn else { lock.unlock(); return }
        alwaysOn = on
        // A fresh decision deserves a fresh budget: whatever made us stand down
        // last time (AirPods out, music fighting us for the device) is over as
        // far as we know, so the limiter starts again from zero.
        holdSuspended = false
        rebuildCount = 0
        rebuildWindowStart = nil
        rearmWatchdogLocked()
        let recording = capturing
        let listening = listener != nil
        lock.unlock()
        Log.log("recorder: always-on microphone \(on ? "enabled" : "disabled")")
        guard !recording, !listening else { return }
        if on { openMicAfterSettling() } else { engineQueue.async { [weak self] in self?.closeMic() } }
    }

    /// How long to let the audio system settle before opening the microphone in
    /// response to a device change, and how many times to try again after that.
    private static let deviceSettle: DispatchTimeInterval = .milliseconds(400)
    private static let openAttempts = 8

    /// How many rebuilds we will attempt in `rebuildWindow` seconds before
    /// concluding that something else is moving the device faster than we can
    /// follow, and standing down.
    ///
    /// **Calibrated against the slow flap, not the fast one.** Music playing
    /// through the same headset trades the device back and forth on a ~3.4 s
    /// cycle (v0.1.32, 2026-09-06) — far too slow to look like a burst, and the
    /// first values here (4 in 10 s) never tripped on it while it cut the user's
    /// audio indefinitely. A genuine device change is isolated, and reconnecting
    /// a headset re-arms this through `setAlwaysOn` anyway, so the budget can be
    /// this small without costing anything real.
    private static let rebuildWindow: TimeInterval = 30
    private static let maxRebuildsPerWindow = 2

    /// Open the microphone once the hardware has stopped moving.
    ///
    /// **The delay is the fix for a crash** (v0.1.24, 2026-09-05: `abort()` inside
    /// `installTapOnBus:`, one second after AirPods reconnected). Opening the
    /// instant the default *output* device changed meant reading the input node's
    /// format while the *input* device was still switching underneath it, and
    /// `installTap` raises an ObjC exception — which Swift cannot catch, so it
    /// takes the process with it — when the format it is handed disagrees with
    /// the bus's real one. Waiting is only half the answer; `openMic` no longer
    /// hands it a format at all.
    private func openMicAfterSettling() {
        engineQueue.asyncAfter(deadline: .now() + Self.deviceSettle) { [weak self] in
            self?.openMicNow()
        }
    }

    /// Bring the microphone up against whatever the current default input device
    /// is, provided anything still wants it open — the preference, or a dictation
    /// that has begun since this was queued. That second case is not theoretical:
    /// a device change tears the graph down and queues a rebuild here, and if the
    /// user presses the trigger key in that window their `start()` sees the
    /// microphone as already open and does no graph work of its own. This is then
    /// the only thing that can hand them a live tap. **engineQueue only.**
    private func openMicNow(attemptsLeft: Int = openAttempts, freshEngineTried: Bool = false) {
        lock.lock()
        let wanted = alwaysOn || capturing || listener != nil
        lock.unlock()
        guard wanted else { return }

        let failure = openMic(trace: nil)
        // The engine that can never start again on AirPods (`noteOutputEngineStarted`): -10868, every
        // retry the same, until the app restarts — even when it was built fresh after the last speech
        // (October 29, 22:55, two dictations lost after hands-free let the AirPods' microphone go). A
        // brand-new engine is what a restart gave it, so build one here, once per open, and try that.
        if let failure, failure.contains("-10868"), !freshEngineTried {
            let ms = installFreshEngine()
            Log.log(String(format: "recorder: the capture engine cannot start (-10868) — built a fresh one (%.0f ms), "
                           + "trying again — %@", ms, OutputDevice.summary))
            openMicNow(attemptsLeft: attemptsLeft, freshEngineTried: true)
            return
        }
        guard let reason = failure else {
            lock.lock(); let format = tapFormat; lock.unlock()
            Log.log(String(format: "recorder: microphone held open (%.0f Hz, %d ch)",
                           format?.sampleRate ?? 0, format?.channelCount ?? 0))
            return
        }
        // A device that is still arriving reports no usable format for a moment.
        // Keep asking rather than leaving the microphone shut until the next
        // dictation wakes it — that stall is the whole thing this avoids.
        guard attemptsLeft > 1 else {
            Log.log("recorder: gave up holding the microphone open — \(reason)")
            return
        }
        if attemptsLeft == Self.openAttempts {
            Log.log("recorder: microphone not ready yet (\(reason)) — retrying")
        }
        engineQueue.asyncAfter(deadline: .now() + Self.deviceSettle) { [weak self] in
            self?.openMicNow(attemptsLeft: attemptsLeft - 1, freshEngineTried: freshEngineTried)
        }
    }

    /// Install the tap and spin the device up, returning a rendered failure
    /// reason or nil.
    ///
    /// Idempotent: with the tap already installed it only makes sure the engine
    /// is running, so a dictation's start and the always-on path can both call it
    /// without ever racing a double `installTap` (both run here, serially).
    ///
    /// **Every precondition here is one that `installTap` would otherwise answer
    /// with `abort()`.** It raises an ObjC exception, which no Swift `do/catch`
    /// can contain, so the alternative to checking is losing the process — and
    /// with it whatever the user was dictating. Hence: a validated bus format, a
    /// nil format on the call itself (meaning "the bus's own", which cannot
    /// disagree with itself the way a format read a moment earlier can), and a
    /// `removeTap` first so a second install is impossible even if `micIsOpen`
    /// were ever wrong. **engineQueue only.**
    private func openMic(trace: DictationTrace?) -> String? {
        replaceEngineIfStaleOnQueue()
        applyInputChoiceOnQueue()
        let input = engine.inputNode
        lock.lock()
        let alreadyInstalled = micIsOpen
        lock.unlock()
        if !alreadyInstalled {
            // The format the tap will actually be handed. Read here only to be
            // checked and remembered — a device still switching underneath us
            // reports 0 Hz / 0 channels, and installing against that aborts.
            let bus = input.outputFormat(forBus: 0)
            guard bus.sampleRate > 0, bus.channelCount > 0 else {
                return String(format: "input bus not ready (%.0f Hz, %d ch)",
                              bus.sampleRate, bus.channelCount)
            }
            lock.lock()
            tapFormat = bus
            tapNumber += 1
            let tap = tapNumber
            lock.unlock()
            input.removeTap(onBus: 0)
            input.installTap(onBus: 0, bufferSize: 4096, format: nil) { [weak self] buffer, when in
                self?.handleTap(buffer, tap: tap, hostTime: when.isHostTimeValid ? when.hostTime : mach_absolute_time())
            }
        }
        // The watchdog's clock for a freshly opened microphone starts here.
        defer {
            lock.withLock {
                guard micIsOpen, !alreadyInstalled else { return }
                delivery.opened(at: Self.uptime())
            }
        }
        if engine.isRunning {
            lock.lock(); micIsOpen = true; lock.unlock()
            return nil
        }
        engine.prepare()
        trace?.mark("engine-prepare")
        do {
            try engine.start()
            trace?.mark("engine-start")
            lock.lock(); micIsOpen = true; lock.unlock()
            // Now that we record, take the AirPods' presses (see AirPodsPlayPause).
            DispatchQueue.main.async { MainActor.assumeIsolated { AirPodsPlayPause.arm() } }
            return nil
        } catch {
            input.removeTap(onBus: 0)
            lock.lock(); micIsOpen = false; tapNumber += 1; lock.unlock()
            return "\(error)"
        }
    }

    /// Point the engine's input at the Mac's own microphone while a headset is the
    /// output and the preference says so; back on the system's default input (a
    /// fresh engine) when either stops being true. Only with the microphone shut.
    /// **engineQueue only.**
    private func applyInputChoiceOnQueue() {
        lock.lock()
        let open = micIsOpen
        let onMac = engineOnMacMicrophone
        lock.unlock()
        guard !open else { return }
        let mac = Self.willUseMacMicrophone ? OutputDevice.builtInMicrophone() : nil
        if let mac, !onMac {
            engine.stop()
            guard let unit = engine.inputNode.audioUnit else { return }
            var device = mac
            let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                              &device, UInt32(MemoryLayout<AudioObjectID>.size))
            if status == noErr {
                lock.withLock { engineOnMacMicrophone = true }
                Log.log("recorder: recording from the Mac's own microphone while \(OutputDevice.summary) plays")
            } else {
                Log.log("recorder: could not switch to the Mac's own microphone (\(status)) — using the default input")
            }
        } else if mac == nil, onMac {
            let ms = installFreshEngine()
            Log.log(String(format: "recorder: back on the default input (%.0f ms) — %@", ms, OutputDevice.summary))
        }
    }

    /// The Mac-microphone preference changed: a held-open microphone is
    /// reopened on the right input; otherwise the next dictation picks it up.
    func inputChoiceChanged() {
        engineQueue.async { [weak self] in
            guard let self else { return }
            let held = self.lock.withLock { self.micIsOpen && !self.capturing }
            guard held else { return }
            self.closeMic()
            self.openMicNow()
        }
    }

    /// Tear the tap down and release the device. **engineQueue only.**
    private func closeMic() {
        lock.lock()
        let wasOpen = micIsOpen
        micIsOpen = false
        tapNumber += 1
        lock.unlock()
        if wasOpen { engine.inputNode.removeTap(onBus: 0) }
        engine.stop()
    }

    /// The input hardware changed under a running graph — AirPods connecting, a
    /// dock being unplugged, the headset flipping profiles, another engine in
    /// this process releasing Voice Processing I/O. AVAudioEngine tears its graph
    /// down when this happens, so the tap has to be rebuilt against the new
    /// format or it silently stays shut.
    ///
    /// **This fires mid-dictation too, and rebuilding then is not optional.** The
    /// tap is already dead by the time we hear about it: a recording left alone
    /// keeps only the audio captured before the change and takes in nothing
    /// afterwards, which reaches the user as a dictation that transcribes half a
    /// sentence — or, when the change lands during the opening moments, as one
    /// that never chirps, records nothing and pastes nothing. Rebuilding costs a
    /// few hundred milliseconds of audio; not rebuilding costs the rest of the
    /// dictation. The captured bytes survive the rebuild, so what was said before
    /// the change still reaches the transcript.
    @objc private func configurationChanged() {
        engineQueue.async { [weak self] in self?.handleConfigurationChange() }
    }

    /// **engineQueue only** — it reads the graph, and hopping here also means the
    /// decision is made after any open or close already queued ahead of it.
    private func handleConfigurationChange() {
        lock.lock()
        let recording = capturing
        // `holdSuspended` says we have stopped chasing the device around for the
        // *hold*. A recording still needs its microphone either way.
        guard recording || ((alwaysOn || listener != nil) && !holdSuspended) else { lock.unlock(); return }
        lock.unlock()

        // **The rebuild must not answer its own notification.** Bringing the
        // microphone up pulls a Bluetooth headset into its voice profile, and
        // that is itself a configuration change — which, rebuilt for, reopens the
        // microphone and changes the configuration again. AVAudioEngine stops the
        // engine before posting, so a graph that is still running is not one that
        // needs rebuilding, and testing that answers the question directly rather
        // than guessing at it from how recently we last opened the device.
        guard !engine.isRunning else { return }

        // Past that, the changes are real but may still be unwinnable: music
        // playing through the same headset pulls it back to its media profile as
        // fast as we pull it into the voice one. Rebuilding into that fight is
        // what cuts the user's audio every few seconds, so we count the attempts
        // and stand down rather than keep trying. The budget is per dictation as
        // well as per window — `start()` re-arms it — so a headset that flapped
        // an hour ago never costs someone their next dictation.
        lock.lock()
        let now = Date()
        if let start = rebuildWindowStart, now.timeIntervalSince(start) < Self.rebuildWindow {
            rebuildCount += 1
        } else {
            rebuildWindowStart = now
            rebuildCount = 1
        }
        let standDown = rebuildCount > Self.maxRebuildsPerWindow
        // Only the hold stands down. A recording gets the same budget but keeps
        // the device it already has, and says so.
        if standDown, !recording { holdSuspended = true }
        let trace = self.trace
        lock.unlock()

        if standDown {
            // Deliberately loud either way: the user is about to start paying for
            // something the app normally hides from them, and a dictation that has
            // stopped capturing must say so rather than quietly come back short.
            if recording {
                Log.log("recorder: WARNING the audio device changed \(Self.maxRebuildsPerWindow + 1) times in "
                        + "\(Int(Self.rebuildWindow))s — no longer rebuilding the capture graph. This "
                        + "dictation keeps only the audio captured so far.")
                trace?.note("device kept changing — capture abandoned")
            } else {
                Log.log("recorder: the audio device changed \(Self.maxRebuildsPerWindow + 1) times in "
                        + "\(Int(Self.rebuildWindow))s — releasing the held-open microphone instead of "
                        + "rebuilding it again. Dictation will wake it on demand; it is held open again "
                        + "the next time the output device changes.")
                closeMic()
            }
            return
        }

        Log.log("recorder: audio configuration changed — rebuilding the "
                + (recording ? "capture graph mid-dictation" : "held-open microphone"))
        trace?.note("device changed — capture graph rebuilt")
        closeMic()
        openMicAfterSettling()
    }

    // MARK: - Stall watchdog

    /// How often the watchdog looks. How long it waits is `DeliveryWatch`'s.
    private static let watchdogInterval: DispatchTimeInterval = .milliseconds(100)
    /// Fresh engines the watchdog will build for a held microphone in
    /// `stallWindow` before giving up.
    private static let stallWindow: TimeInterval = 30
    private static let maxStallRebuildsPerWindow = 2

    /// The microphone is open, something wants its audio, and it has run dry
    /// for longer than `DeliveryWatch` allows.
    ///
    /// **Core Audio can stop feeding a running engine without saying so.** No
    /// `AVAudioEngineConfigurationChange`, `isRunning` still true, the tap simply
    /// never called again — seen on the EPOS BTD 800 when another process opened
    /// and closed the same input (2026-10-26). Hands-free went deaf while still
    /// showing itself listening, and the engine stayed that way: re-opening it
    /// for each dictation delivered nothing, or a couple of seconds and then
    /// nothing, until the app restarted. A new engine is what the restart fixed.
    ///
    /// During a recording the stall is only reported (`.stalled`): the owner
    /// stops the recording there and then, so the user hears about it while
    /// they are still talking, and `stop()` builds the fresh engine. Without
    /// one, the held microphone is rebuilt here on a fresh engine, at most
    /// `maxStallRebuildsPerWindow` times in `stallWindow` before `.gaveUp`.
    /// **engineQueue only.**
    private func checkDelivery() {
        lock.lock()
        let wanted = capturing || listener != nil || alwaysOn
        let (silentFor, limit) = delivery.silence(at: Self.uptime(), recording: capturing)
        guard micIsOpen, wanted, !stallGaveUp, silentFor >= limit else { lock.unlock(); return }
        let what = [capturing ? "dictating" : nil, listener != nil ? "hands-free" : nil,
                    alwaysOn ? "always-on" : nil].compactMap { $0 }.joined(separator: ", ")
        let trace = self.trace
        let handler = deliveryHandler

        if capturing {
            // Once per recording; its owner is stopping it.
            guard !replaceAfterStop else { lock.unlock(); return }
            replaceAfterStop = true
            deliveryStalled = true
            lock.unlock()
            Log.log(String(format: "recorder: WARNING the microphone has delivered no audio for %.2fs (%@) — "
                           + "stopping the dictation; a fresh capture engine follows. %@",
                           silentFor, what, OutputDevice.summary))
            trace?.note(String(format: "microphone stalled after %.2fs silent", silentFor))
            Self.deliver(.stalled, to: handler)
            return
        }

        let date = Date()
        if let start = stallWindowStart, date.timeIntervalSince(start) < Self.stallWindow {
            stallRebuilds += 1
        } else {
            stallWindowStart = date
            stallRebuilds = 1
        }
        let giveUp = stallRebuilds > Self.maxStallRebuildsPerWindow
        if giveUp { stallGaveUp = true }
        let firstReport = !deliveryStalled
        deliveryStalled = true
        lock.unlock()

        if giveUp {
            Log.log(String(format: "recorder: WARNING the microphone has delivered no audio for %.1fs (%@) and "
                           + "%d fresh engines in %ds did not bring it back — giving up until something "
                           + "wants it afresh. %@", silentFor, what, Self.maxStallRebuildsPerWindow,
                           Int(Self.stallWindow), OutputDevice.summary))
            Self.deliver(.gaveUp, to: handler)
            return
        }
        Log.log(String(format: "recorder: WARNING the microphone has delivered no audio for %.2fs (%@) — "
                       + "rebuilding it on a fresh engine. %@", silentFor, what, OutputDevice.summary))
        if firstReport { Self.deliver(.stalled, to: handler) }
        replaceEngine()
        openMicNow()
    }

    /// Our own speech just stopped playing. **On the EPOS BTD 800 that is what
    /// killed a held microphone** (2026-10-26, from the system audio log): about
    /// 0.1 s after a reply finished, Core Audio stopped both of the device's
    /// streams, and restarting them failed for the aggregate our input runs
    /// through, which never delivered again. A held microphone is watched
    /// closely for a while after it (`DeliveryWatch.speechEnded`), so it is
    /// rebuilt before the user starts their answer.
    /// From any thread.
    func speechEnded() {
        let now = Self.uptime()
        let open = lock.withLock {
            delivery.speechEnded(at: now)
            return micIsOpen
        }
        if open { Log.log("recorder: speech ended with the microphone open — watching it closely") }
    }

    /// Close the microphone and swap in a brand-new engine. **engineQueue only.**
    private func replaceEngine() {
        closeMic()
        let ms = installFreshEngine()
        Log.log(String(format: "recorder: fresh capture engine built (%.0f ms)", ms))
    }

    /// A fresh reason to want the microphone gets a fresh watchdog budget.
    /// **The caller must already hold `lock`.**
    private func rearmWatchdogLocked() {
        stallGaveUp = false
        stallRebuilds = 0
        stallWindowStart = nil
    }

    /// Seconds on the monotonic clock the watchdog keeps time by.
    private static func uptime() -> TimeInterval {
        Double(DispatchTime.now().uptimeNanoseconds) / 1e9
    }

    private static func deliver(_ delivery: Delivery, to handler: (@Sendable (Delivery) -> Void)?) {
        guard let handler else { return }
        DispatchQueue.main.async { handler(delivery) }
    }

    /// Hand a failed device start back to the caller on the main thread, unless a
    /// newer recording has already superseded this one.
    private func reportStartFailure(_ reason: String, generation: Int) {
        let handler = onStartFailed
        DispatchQueue.main.async { [weak self] in
            guard let self, self.currentGeneration == generation, self.isRecording else { return }
            self.isRecording = false
            handler?(reason)
        }
    }

    /// One tap buffer. Runs on the audio thread; the first-audio callback is
    /// invoked outside the lock and must get off this thread promptly.
    private func handleTap(_ buffer: AVAudioPCMBuffer, tap: Int, hostTime: UInt64) {
        lock.lock()
        // Dropped here: buffers from a tap we have since torn down, and — while
        // the microphone is held open between dictations — every buffer that
        // belongs to no recording at all. Neither reaches the converter.
        guard tap == tapNumber else { lock.unlock(); return }
        if buffer.frameLength > 0 {
            let seconds = Double(buffer.frameLength) / buffer.format.sampleRate
            let now = Self.uptime()
            let dry = delivery.delivered(seconds, at: now)
            if capturing { recordingDelivery.buffer(seconds, dry: dry, at: now) }
            if deliveryStalled {
                deliveryStalled = false
                trace?.note("microphone audio resumed")
                Log.log("recorder: microphone audio resumed")
                Self.deliver(.resumed, to: deliveryHandler)
            }
        }
        // Handed over outside the lock, after the recording has had the buffer.
        let listener = self.listener
        let heard = listener == nil ? Data() : convertForListenerLocked(buffer)
        if listener != nil, !listenerSawAudio, buffer.frameLength > 0 {
            listenerSawAudio = true
            let converted = Self.levels(pcm16: heard)
            Log.log(Self.firstBufferSummary(buffer) + String(format: " → hands-free %d bytes, peak %.4f", heard.count, converted.peak))
        }
        defer { if let listener, !heard.isEmpty { listener(heard, hostTime) } }
        guard capturing else { lock.unlock(); return }
        let isFirstAudio = !sawFirstAudio && buffer.frameLength > 0
        if isFirstAudio { sawFirstAudio = true }
        let trace = self.trace
        let handler = isFirstAudio ? firstAudioHandler : nil
        let isFirstSound = !sawFirstSound && Self.hasSound(buffer)
        if isFirstSound { sawFirstSound = true }
        let soundHandler = isFirstSound ? firstSoundHandler : nil
        converterLocked(for: buffer.format)
        convertAndStoreLocked(buffer)
        lock.unlock()

        if isFirstAudio {
            trace?.mark("audio")
            // The level of the very first buffer *as the device handed it over*,
            // before conversion. When a dictation comes back silent this is the
            // line that says which half is at fault: a raw peak of exactly zero
            // is a microphone feeding us digital silence (a graph that never
            // really came up, an input muted by something else), while a healthy
            // raw peak against a silent transcript points at the conversion or
            // the upload instead.
            trace?.note(Self.firstBufferSummary(buffer))
            handler?()
        }
        if isFirstSound {
            if !isFirstAudio { trace?.mark("sound") }
            soundHandler?()
        }
    }

    /// Anything but exact zeros in the first channel.
    private static func hasSound(_ buffer: AVAudioPCMBuffer) -> Bool {
        guard buffer.frameLength > 0 else { return false }
        guard let channel = buffer.floatChannelData else { return true }
        var peak: Float = 0
        vDSP_maxmgv(channel[0], 1, &peak, vDSP_Length(buffer.frameLength))
        return peak > 0
    }

    /// Stops recording and returns the finished clip as 16 kHz mono PCM16, so
    /// callers needing the samples do not have to race a subsequent `start()`
    /// for them. Nothing is written to disk: keeping the clip is the caller's
    /// decision.
    func stop() throws -> Data {
        guard isRecording else { throw RecorderError.notRecording }
        isRecording = false

        lock.lock()
        // Retire this recording *before* draining. The graph is torn down
        // asynchronously — possibly behind a start still blocked in the driver —
        // so tap buffers can still be in flight; the bump makes `handleTap` drop
        // them rather than append audio past the flush.
        generation += 1
        capturing = false
        convertAndStoreLocked(nil)     // flush the converter's resampling tail
        converter = nil
        let delivered = recordingDelivery.summary(dryAtStop: delivery.dry(at: Self.uptime()))
        trace?.note(Self.deliveryNote(delivered))
        trace = nil
        let keepOpen = alwaysOn || listener != nil
        if !keepOpen { tapFormat = nil }
        let samples = captured
        let meteringStart = meteringStartByte
        lock.unlock()

        // Queued rather than immediate, so it lands after this recording's own
        // start and before the next one's. Worst case the device stays up for the
        // remainder of a slow wake-up, which costs nothing but a moment of the
        // microphone-in-use indicator.
        //
        // With the microphone held open there is nothing to tear down — the tap
        // stays installed and `capturing`, cleared above, is what stops its audio
        // being kept. Opening rather than skipping covers the preference having
        // been turned on *during* this dictation.
        engineQueue.async { [weak self] in
            guard let self else { return }
            let stalled = self.lock.withLock {
                defer {
                    // Nobody is left waiting for this microphone to come back.
                    if self.replaceAfterStop, !keepOpen { self.deliveryStalled = false }
                    self.replaceAfterStop = false
                }
                return self.replaceAfterStop
            }
            if stalled { self.replaceEngine() }
            if keepOpen { self.openMicNow() } else { self.closeMic() }
        }

        lastDurationSeconds = Double(samples.count / 2) / Double(Self.asrSampleRate)
        (lastPeak, lastRMS) = Self.levels(pcm16: samples, from: meteringStart)
        Log.log(String(format: "recorder: stopped — %.2fs, peak %.4f, rms %.4f (metered from %.2fs), ",
                       lastDurationSeconds, lastPeak, lastRMS,
                       Double(meteringStart / 2) / Double(Self.asrSampleRate)) + Self.deliveryNote(delivered))

        return samples
    }

    /// How well the microphone kept up with one recording, for its trace and
    /// `stopped` lines: the longest dry spell against the stall limit, and the
    /// audio missing between its first and last buffers. Logging only.
    private static func deliveryNote(_ summary: RecordingDelivery.Summary?) -> String {
        guard let summary else { return "delivery: no audio" }
        return String(format: "delivery: longest gap %.2fs of %.2fs allowed, %.1f%% short (%.2fs of %.2fs)",
                      summary.longestDry, DeliveryWatch.stallAfter, summary.shortfallPercent,
                      summary.delivered, summary.expected)
    }

    /// RMS of the opening `bins × binMS` of a clip, one value per bin (0…1).
    ///
    /// This is the empirical answer to "did I lose my first words": if the first
    /// two or three bins are ~0 and speech only appears later, capture was still
    /// warming up when the user started talking. Logged once per dictation.
    static func leadingLevelProfile(pcm16: Data, binMS: Int = 50, bins: Int = 10) -> [Float] {
        let samplesPerBin = Self.asrSampleRate * binMS / 1000
        let bytesPerBin = samplesPerBin * 2
        var profile: [Float] = []
        var offset = 0
        while profile.count < bins, offset + bytesPerBin <= pcm16.count {
            let bin = Data(pcm16[pcm16.startIndex + offset ..< pcm16.startIndex + offset + bytesPerBin])
            profile.append(bin.withUnsafeBytes { raw -> Float in
                let samples = raw.bindMemory(to: Int16.self)
                guard !samples.isEmpty else { return 0 }
                var sum = 0.0
                for sample in samples { sum += Double(sample) * Double(sample) }
                return Float((sum / Double(samples.count)).squareRoot() / 32768)
            })
            offset += bytesPerBin
        }
        return profile
    }

    /// Format and un-converted level of a recording's first tap buffer, for the
    /// trace line. Scans one buffer per dictation.
    private static func firstBufferSummary(_ buffer: AVAudioPCMBuffer) -> String {
        var rawPeak: Float = 0
        if let channels = buffer.floatChannelData {
            for i in 0..<Int(buffer.frameLength) { rawPeak = max(rawPeak, abs(channels[0][i])) }
        }
        return String(format: "first buffer %.0fHz/%dch raw-peak=%.4f",
                      buffer.format.sampleRate, buffer.format.channelCount, rawPeak)
    }

    /// One tap buffer being handed to the converter's input block. The block is
    /// `@Sendable` but `convert()` calls it synchronously on the current thread,
    /// so single-threaded mutation of `fed` is safe.
    private final class ConverterInput: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer?
        var fed = false
        init(_ buffer: AVAudioPCMBuffer?) { self.buffer = buffer }
    }

    /// The ASR wire format, as `AVAudioConverter` wants it.
    private static let asrFormat = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                                 sampleRate: Double(asrSampleRate),
                                                 channels: 1, interleaved: true)!

    /// Make sure the converter is built for the format the tap is delivering:
    /// built on a recording's first buffer, and rebuilt when the format changes.
    /// A held-open tap outlives any one input device, so a headset swapped
    /// mid-capture would otherwise have its samples reinterpreted at the old
    /// rate — audible as a chipmunked or slurred transcript rather than as an
    /// error. **The caller must already hold `lock`.**
    private func converterLocked(for format: AVAudioFormat) {
        if let current = converter,
           format.sampleRate == current.inputFormat.sampleRate,
           format.channelCount == current.inputFormat.channelCount { return }
        guard let built = AVAudioConverter(from: format, to: Self.asrFormat) else {
            Log.log(String(format: "recorder: ERROR cannot build a %.0fHz/%dch → 16kHz converter",
                           format.sampleRate, format.channelCount))
            return
        }
        if let current = converter {
            Log.log(String(format: "recorder: input format changed mid-capture %.0fHz/%dch → %.0fHz/%dch — converter rebuilt",
                           current.inputFormat.sampleRate, current.inputFormat.channelCount,
                           format.sampleRate, format.channelCount))
        }
        converter = built
        inputSampleRate = format.sampleRate
    }

    /// One tap buffer for the listener, through its own converter, rebuilt
    /// whenever the tap's format changes. **The caller must already hold `lock`.**
    private func convertForListenerLocked(_ buffer: AVAudioPCMBuffer) -> Data {
        let format = buffer.format
        if listenerConverter.map({ $0.inputFormat.sampleRate != format.sampleRate
                                   || $0.inputFormat.channelCount != format.channelCount }) ?? true {
            guard let out = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(Self.asrSampleRate),
                                          channels: 1, interleaved: true) else { return Data() }
            listenerConverter = AVAudioConverter(from: format, to: out)
        }
        guard let converter = listenerConverter else { return Data() }
        let input = ConverterInput(buffer)
        var heard = Data()
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * Double(Self.asrSampleRate) / format.sampleRate) + 64
        while true {
            guard let out = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity) else { break }
            var error: NSError?
            let status = converter.convert(to: out, error: &error) { _, status in
                if input.fed { status.pointee = .noDataNow; return nil }
                input.fed = true
                status.pointee = .haveData
                return input.buffer
            }
            if error != nil { break }
            if out.frameLength > 0, let ch = out.int16ChannelData { heard.append(Data(bytes: ch[0], count: Int(out.frameLength) * 2)) }
            if status != .haveData { break }
        }
        return heard
    }

    /// Convert one captured buffer (or, with nil, drain the converter at end of
    /// stream) to s16le@16k and append it to `captured`.
    ///
    /// **The caller must already hold `lock`.** `AVAudioConverter` is not
    /// thread-safe and this runs from both the tap thread and `stop()`'s
    /// end-of-stream flush, so those two must not overlap.
    private func convertAndStoreLocked(_ buffer: AVAudioPCMBuffer?) {
        guard let converter else { return }
        let input = ConverterInput(buffer)
        let inputBlock: AVAudioConverterInputBlock = { _, status in
            guard let buffer = input.buffer else { status.pointee = .endOfStream; return nil }
            if input.fed { status.pointee = .noDataNow; return nil }
            input.fed = true
            status.pointee = .haveData
            return buffer
        }
        let inFrames = Double(buffer?.frameLength ?? 4096)
        let capacity = AVAudioFrameCount(inFrames * Double(Self.asrSampleRate) / inputSampleRate) + 64
        while true {
            guard let out = AVAudioPCMBuffer(pcmFormat: converter.outputFormat,
                                             frameCapacity: capacity) else { return }
            var convError: NSError?
            let status = converter.convert(to: out, error: &convError, withInputFrom: inputBlock)
            if let convError { Log.log("recorder: conversion failed \(convError)"); return }
            if out.frameLength > 0, let ch = out.int16ChannelData {
                captured.append(Data(bytes: ch[0], count: Int(out.frameLength) * 2))
            }
            // .haveData = output buffer filled, more may remain — keep draining.
            if status != .haveData { return }
        }
    }

    /// Peak amplitude and RMS energy (0…1) of the converted PCM from `offset`
    /// onwards. Measured on the s16 data we actually send rather than on the raw
    /// float tap buffers, so the numbers describe the audio the server sees.
    ///
    /// A clip no longer than the lead-in reads as silent, which is the right
    /// answer: all it can contain is the start cue.
    static func levels(pcm16: Data, from offset: Int = 0) -> (peak: Float, rms: Float) {
        let start = min(offset, pcm16.count) & ~1        // stay on a sample boundary
        guard pcm16.count - start >= 2 else { return (0, 0) }
        let body = Data(pcm16[pcm16.startIndex + start ..< pcm16.endIndex])
        return body.withUnsafeBytes { raw -> (Float, Float) in
            let samples = raw.bindMemory(to: Int16.self)
            guard !samples.isEmpty else { return (0, 0) }
            var peak: Float = 0
            var sumSquares = 0.0
            for sample in samples {
                let value = Float(sample) / 32768
                peak = max(peak, abs(value))
                sumSquares += Double(value) * Double(value)
            }
            return (peak, Float((sumSquares / Double(samples.count)).squareRoot()))
        }
    }

    /// Transcode any input to 16 kHz mono 16-bit little-endian WAV via afconvert.
    /// (Used by the `--asr-test` debug path for `say`-generated AIFFs; live
    /// capture converts in-process instead.)
    static func convertToASRWav(from src: URL, to dst: URL) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
        p.arguments = ["-f", "WAVE", "-d", "LEI16@16000", "-c", "1",
                       src.path, dst.path]
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0,
              FileManager.default.fileExists(atPath: dst.path) else {
            throw RecorderError.conversionFailed
        }
    }
}
