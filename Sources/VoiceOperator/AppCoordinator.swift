import AppKit
import AVFoundation

@MainActor
final class AppCoordinator: NSObject, NSApplicationDelegate {
    private let menuBar = MenuBarController()
    private let arbiter = AudioArbiter()
    private let hotkey = HotkeyMonitor()
    private let speechService = SpeechHTTPService()
    /// Watches the default output device, for the "only when using AirPods" rule.
    private let outputWatcher = OutputDeviceWatcher()
    private lazy var restart = RestartCoordinator(
        isBusy: { [unowned self] in
            self.arbiter.isDictating || self.arbiter.isSpeaking
                || RemoteTranscriptionManager.shared.activity.active > 0
                || HandsFreeService.shared.isBusy || DeviceSpeech.shared.isSpeaking
                || OperatorAgent.isThinking
        })
    /// The local Kokoro server's launchd agent. Like a restart, anything that
    /// stops the server waits until nothing is being dictated or spoken.
    private lazy var kokoro = KokoroService(
        isBusy: { [unowned self] in self.arbiter.isDictating || self.arbiter.isSpeaking })
    private let kokoroSetup = KokoroSetupWindow()
    /// The llama.cpp server behind "Clean Up Transcripts".
    private lazy var cleanupServer = CleanupServer(
        isBusy: { [unowned self] in self.arbiter.isDictating || self.arbiter.isSpeaking })
    /// What the setup window last showed, so a later health change doesn't
    /// re-open a window the user closed.
    private var kokoroSetupShown: KokoroService.Phase?
    private var currentStatus: OperatorStatus = .idle
    /// Speech was muted by "Operator, lock", so unlocking unmutes it.
    private var speechMutedByLock = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        Log.log("Voice Operator launching — \(BuildInfo.summary)")
        // No HTTP cache on disk for anything on `URLSession.shared`: it would keep
        // request and response bodies (spoken text, audio) in ~/Library/Caches.
        URLCache.shared = URLCache(memoryCapacity: 0, diskCapacity: 0)
        TerminationSignal.routeSIGTERMToGracefulQuit()
        LaunchAtLogin.enableByDefaultOnce()
        AVCaptureDevice.requestAccess(for: .audio) { granted in Log.log("mic access request → granted=\(granted)") }
        arbiter.onStatus = { [weak self] in self?.currentStatus = $0; self?.menuBar.update(status: $0) }
        arbiter.onTranscriptStyle = { [weak self] in self?.menuBar.update(style: $0) }
        arbiter.onStreamHealth = { [weak self] in self?.menuBar.update(streamHealth: $0) }
        arbiter.onHistoryChanged = { [weak self] in self?.menuBar.refreshHistory() }
        SubscriberSocket.dictation(active: false)
        arbiter.onDictationBegan = {
            HandsFreeService.shared.host.fnDictating = true
            SubscriberSocket.dictation(active: true)
            Task { await SpeechJobManager.shared.beginDictation() }
            DeviceSpeech.shared.hold("fn", true)
        }
        arbiter.onDictationEnded = { [weak self] in
            HandsFreeService.shared.host.fnDictating = false
            SubscriberSocket.dictation(active: false)
            Task { await SpeechJobManager.shared.endDictation() }
            DeviceSpeech.shared.hold("fn", false)
            // A restart asked for mid-dictation has been waiting for exactly this.
            self?.restart.attempt()
        }
        speechService.snapshot = { [unowned self] in
            .init(status: currentStatus, dictating: arbiter.isDictating,
                  speaking: arbiter.isSpeaking || DeviceSpeech.shared.isSpeaking, restart: restart.state,
                  stream: arbiter.streamHealth,
                  remoteTranscriptions: RemoteTranscriptionManager.shared.activity.active)
        }
        // The last remote transcription finishing is a third way to become idle.
        RemoteTranscriptionManager.shared.activity.onIdle = { [weak self] in
            Task { @MainActor in self?.restart.attempt() }
        }
        HandsFreeService.shared.onIdle = { [weak self] in
            Task { @MainActor in self?.restart.attempt() }
        }
        // Operator working out an answer holds a restart, as a dictation does.
        OperatorAgent.onIdle = { [weak self] in
            Task { @MainActor in self?.restart.attempt() }
        }
        // Speech playing on a phone holds a restart as speech here does.
        DeviceSpeech.shared.onIdle = { [weak self] in
            Task { @MainActor in self?.restart.attempt() }
        }
        speechService.requestRestart = { [unowned self] in restart.request(source: .http) }
        arbiter.onCommand = { [weak self] text, context in self?.routeCommand(text, context: context) }
        Task { @MainActor [weak self] in
            guard let self else { return }
            await SpeechJobManager.shared.configure(
                play: { [weak self] request, onStart, onSynthesized in
                    await self?.arbiter.playSentence(request,
                                                     onStart: onStart, onSynthesized: onSynthesized) ?? .failed
                },
                prefetch: { [weak self] text, voice in await self?.arbiter.prefetchSentence(text: text, voiceID: voice) },
                halt: { [weak self] heardUntil in await MainActor.run { self?.arbiter.haltSpeech(heardUntil: heardUntil) } },
                spokenPosition: { [weak self] in await MainActor.run { self?.arbiter.spokenPosition() } },
                onSpeechActivity: { [weak self] active in
                    Task { @MainActor in
                        self?.arbiter.setSpeechActive(active)
                        HandsFreeService.shared.host.speaking = self?.arbiter.isSpeaking ?? false
                        // Speech going quiet is one of the two ways the app becomes
                        // idle, so it is one of the two places a restart that has
                        // been waiting gets to fire.
                        if !active { self?.restart.attempt() }
                    }
                })
        }

        menuBar.sttHistoryProvider = { [weak self] in self?.arbiter.sttHistory ?? [] }
        menuBar.commandHistoryProvider = { [weak self] in self?.arbiter.commandHistory ?? [] }
        menuBar.onRetrySTT = { [weak self] in self?.arbiter.retrySTT(id: $0) }
        menuBar.onCopySTT = { [weak self] in self?.arbiter.copySTT(id: $0) }
        menuBar.onRetryCommand = { [weak self] in self?.arbiter.retryCommand(id: $0) }
        menuBar.onCopyCommand = { [weak self] in self?.arbiter.copyCommand(id: $0) }
        menuBar.onCopyRawSTT = { [weak self] in self?.arbiter.copyRawSTT(id: $0) }
        menuBar.onCopyRawCommand = { [weak self] in self?.arbiter.copyRawCommand(id: $0) }
        menuBar.onMenuOpenChanged = { [weak self] open in
            self?.hotkey.chordsSuppressed = open
            if open, TranscriptionPreferences.cleanup, let server = self?.cleanupServer {
                Task { await server.refreshHealth() }
            }
        }
        menuBar.onSpeakClipboard = { [weak self] in self?.arbiter.speakClipboard() }
        menuBar.onSummarizeClipboard = { [weak self] in self?.arbiter.summarizeClipboard() }
        menuBar.onMuteSpeech = { [weak self] muted in
            if muted { self?.arbiter.haltSpeech() }
            Task { await SpeechJobManager.shared.setMuted(muted) }
        }
        arbiter.onSpeechIdle = { [weak self] in
            HandsFreeService.shared.host.speaking = false
            self?.restart.attempt()
        }
        menuBar.onRestart = { [unowned self] in restart.request(source: .menu) }
        wireTextToSpeechMenu()
        wireCleanup()
        menuBar.launchAtLoginState = { LaunchAtLogin.isEnabled }
        menuBar.onToggleLaunchAtLogin = { LaunchAtLogin.toggle() }
        arbiter.wordOverlay.placement = OverlayPreferences.placement
        menuBar.wordOverlayPlacement = { OverlayPreferences.placement }
        menuBar.onSetWordOverlay = { [weak self] placement in
            OverlayPreferences.placement = placement
            self?.arbiter.wordOverlay.placement = placement
            self?.arbiter.wordOverlay.previewPlacement()
            Log.log("word overlay: \(placement.rawValue)")
        }
        arbiter.muter.isEnabled = AudioPreferences.muteSystemAudioWhileDictating
        menuBar.muteSystemAudioState = { AudioPreferences.muteSystemAudioWhileDictating }
        menuBar.onToggleMuteSystemAudio = { [weak self] in
            AudioPreferences.muteSystemAudioWhileDictating.toggle()
            let on = AudioPreferences.muteSystemAudioWhileDictating
            self?.arbiter.muter.isEnabled = on
            Log.log("mute system audio while dictating: \(on ? "enabled" : "disabled")")
            return on
        }
        menuBar.typeInsteadOfPasteState = { PastePreferences.technique == .keystrokes }
        menuBar.onToggleTypeInsteadOfPaste = {
            let typing = PastePreferences.technique != .keystrokes
            PastePreferences.technique = typing ? .keystrokes : .clipboard
            Log.log("paste technique: \(PastePreferences.technique.rawValue)")
            return typing
        }
        menuBar.retypeClipboardState = { [unowned self] in arbiter.retypeClipboardNext }
        menuBar.onToggleRetypeClipboard = { [unowned self] in
            arbiter.retypeClipboardNext.toggle()
            Log.log("retype-clipboard: \(arbiter.retypeClipboardNext ? "armed" : "disarmed") (menu)")
            return arbiter.retypeClipboardNext
        }
        menuBar.keepMicOpenState = { [unowned self] in shouldKeepMicrophoneOpen }
        menuBar.onToggleKeepMicOpen = { [unowned self] in
            AudioPreferences.keepMicrophoneOpen.toggle()
            applyMicrophonePolicy(reason: "menu")
            return shouldKeepMicrophoneOpen
        }
        menuBar.keepMicOpenForWirelessState = { AudioPreferences.keepMicrophoneOpenForWireless }
        menuBar.onToggleKeepMicOpenForWireless = { [unowned self] in
            AudioPreferences.keepMicrophoneOpenForWireless.toggle()
            applyMicrophonePolicy(reason: "menu")
            return AudioPreferences.keepMicrophoneOpenForWireless
        }
        menuBar.macMicrophoneWithHeadsetsState = { AudioPreferences.macMicrophoneWithHeadsets }
        menuBar.onToggleMacMicrophoneWithHeadsets = { [unowned self] in
            AudioPreferences.macMicrophoneWithHeadsets.toggle()
            Log.log("recorder: the Mac's own microphone with headsets \(AudioPreferences.macMicrophoneWithHeadsets ? "on" : "off") (menu)")
            arbiter.macMicrophoneChoiceChanged()
            return AudioPreferences.macMicrophoneWithHeadsets
        }
        menuBar.echoExperimentState = { EchoExperiment.isOn }
        menuBar.onToggleEchoExperiment = {
            EchoExperiment.isOn.toggle()
            let on = EchoExperiment.isOn
            HandsFreeService.shared.host.echoExperiment = on
            HandsFreeService.shared.setupChanged()
            if !on { EchoReference.shared.clear() }
            Log.log("hands-free: echo experiment \(on ? "ON — listening through our own voice on speakers" : "off — standing aside for our own voice, as always")")
            HandsFreeRecord.shared.write("echo-experiment", ["on": on])
            return on
        }
        // AirPods arriving or leaving is what drives the rule; recompute on every
        // output change rather than sampling it at dictation time, so the headset
        // is already in the profile it will stay in before the key is pressed.
        outputWatcher.onChange = { [weak self] in
            HandsFreeService.shared.host.speakers = OutputDevice.isSpeakers
            HandsFreeService.shared.host.route = OutputDevice.route
            HandsFreeService.shared.setupChanged()
            MainActor.assumeIsolated {
                self?.applyMicrophonePolicy(reason: "output device changed")
                self?.arbiter.outputDeviceChanged()
            }
        }
        outputWatcher.start()
        // Opening a headset's microphone at launch makes it switch profile, and its sound drops
        // out while it does: speech, and the launch cue, wait until the devices are still.
        if shouldKeepMicrophoneOpen {
            let watch = DeviceSettleWatch()
            Task { await SpeechJobManager.shared.holdForStartup(true) }
            startupSettling = true
            watch.whenQuiet(quiet: 0.6, atLeast: 1.5, cap: 6) { [weak self] settled in
                Log.log("launch: microphone \(settled ? "settled" : "still changing at the cap") — \(watch.summary)")
                watch.stop()
                Task { await SpeechJobManager.shared.holdForStartup(false) }
                guard let self else { return }
                self.startupSettling = false
                let waiting = self.afterStartupSettles
                self.afterStartupSettles = []
                waiting.forEach { $0() }
            }
        }
        applyMicrophonePolicy(reason: "launch")
        menuBar.tapToToggleState = { HotkeyPreferences.tapToToggle }
        menuBar.onToggleTapToToggle = { [weak self] in
            HotkeyPreferences.tapToToggle.toggle()
            let on = HotkeyPreferences.tapToToggle
            self?.hotkey.tapToToggle = on
            Log.log("hotkey mode: \(on ? "tap-to-toggle" : "hold / double-tap-lock")")
            return on
        }

        hotkey.onStart = { [weak self] mode, trace in self?.arbiter.beginDictation(mode: mode, trace: trace) }
        hotkey.onStop = { [weak self] in self?.arbiter.endDictation(context: Self.frontmostContext()) }
        UserWhereabouts.shared.onChange = { [weak self] place in
            DispatchQueue.main.async {
                self?.applyMicrophonePolicy(reason: "the user is on the \(place.description)")
                self?.menuBar.speechOnPhone = UserWhereabouts.shared.speechTarget != .mac
            }
        }
        // The speaker off ("Operator, stop talking", "lock", "listen only") silences speech, as Mute
        // Speech does — refused, not held — and back on gives it back, unless it was muted before,
        // which is the user's own.
        HandsFreeService.shared.onSpeakerChanged = { [weak self] on in
            let locked = !on
            DispatchQueue.main.async {
                guard let self else { return }
                if locked {
                    self.speechMutedByLock = !self.menuBar.isSpeechMuted
                    self.menuBar.setSpeechMuted(true)
                } else if self.speechMutedByLock {
                    self.speechMutedByLock = false
                    self.menuBar.setSpeechMuted(false)
                }
            }
        }
        // Ctrl+Fn turns hands-free on the Mac's microphone on or off; its key-up ends nothing.
        arbiter.onHandsFreeChord = { [weak self] in
            self?.hotkey.dictationEndedElsewhere()
            HandsFreeService.shared.toggleMacByUser()
        }
        // The microphone stalled: a dictation stops there and then, before the
        // user loses any more of what they are saying (see AudioRecorder.checkDelivery).
        arbiter.onMicrophoneDelivery = { [weak self] delivery in
            HandsFreeService.shared.microphoneDelivery(delivery)
            guard let self, delivery == .stalled,
                  self.arbiter.endDictation(context: Self.frontmostContext(), micStalled: true) else { return }
            self.hotkey.dictationEndedElsewhere()
        }
        hotkey.onCycleStyle = { [weak self] in self?.arbiter.cycleTranscriptStyle() }
        hotkey.onRepaste = { [weak self] in self?.arbiter.repasteLast(using: .clipboard) }
        hotkey.onRetype = { [weak self] in self?.arbiter.retypeLast() }
        hotkey.onToggleMute = { [weak self] in self?.menuBar.toggleNarrationMute() }
        hotkey.onSpeakClipboard = { [weak self] in self?.arbiter.speakClipboard() }
        hotkey.onSummarizeClipboard = { [weak self] in self?.arbiter.summarizeClipboard() }
        hotkey.onCycleOverlayPlacement = { [weak self] in self?.menuBar.cycleWordOverlay() }
        hotkey.onFasterSpeech = { [weak self] in self?.arbiter.adjustSpeechRate(by: 0.2) }
        hotkey.onSlowerSpeech = { [weak self] in self?.arbiter.adjustSpeechRate(by: -0.2) }
        hotkey.onRewindSpeech = { [weak self] in self?.arbiter.rewindSpeech(seconds: 3) }
        hotkey.onForwardSpeech = { [weak self] in self?.arbiter.skipSpeechAhead(seconds: 3) }
        menuBar.onFasterSpeech = hotkey.onFasterSpeech
        menuBar.onSlowerSpeech = hotkey.onSlowerSpeech
        menuBar.onRewindSpeech = hotkey.onRewindSpeech
        menuBar.onForwardSpeech = hotkey.onForwardSpeech
        arbiter.onPlaybackControlsChanged = { [weak self] in
            guard let self else { return }
            self.arbiter.wordOverlay.playbackRate = self.arbiter.speechRate
            self.hotkey.setPlaybackControls(canAdjust: self.arbiter.canAdjustSpeech,
                                           canRewind: self.arbiter.canRewindSpeech)
            self.menuBar.updatePlayback(rate: self.arbiter.speechRate,
                                        canAdjust: self.arbiter.canAdjustSpeech,
                                        canRewind: self.arbiter.canRewindSpeech)
        }
        arbiter.onPlaybackControlsChanged?()
        hotkey.tapToToggle = HotkeyPreferences.tapToToggle
        installHotkeyWhenTrusted()
        watchSecureInput()
        do { try speechService.start() } catch { Log.log("speech HTTP start failed: \(error)") }
        startHandsFree()
        // Load Parakeet now, so the first dictation of the session doesn't pay for it.
        arbiter.prewarm()
        menuBar.update(status: .idle)
        // The mirror of the restart cue: after a cooperative restart the two play
        // back to back, so the gap between "going down" and "back up" is audible
        // rather than something you have to check the menu for.
        if startupSettling { afterStartupSettles.append { SoundEffect.launched.play() } } else { SoundEffect.launched.play() }
    }

    /// Launch is waiting for a held-open headset microphone to settle (see `applyMicrophonePolicy(reason: "launch")`).
    private var startupSettling = false
    private var afterStartupSettles: [() -> Void] = []

    /// Hands-free (`HandsFreeService`): nothing listens until a client connects
    /// and asks, but the socket is there from launch.
    private func startHandsFree() {
        let handsFree = HandsFreeService.shared
        handsFree.host.speakers = OutputDevice.isSpeakers
        handsFree.host.route = OutputDevice.route
        handsFree.host.echoExperiment = EchoExperiment.isOn
        let arbiter = self.arbiter
        handsFree.setMicrophoneListener = { handler in arbiter.setHandsFreeListener(handler) }
        let menuBar = self.menuBar
        handsFree.onMacLook = { look, _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { menuBar.update(handsFree: look) } }
        }
        // While hands-free takes the user's words down — at the Mac or on a phone — speech waits for
        // them, here and on the phone alike, as for a Fn dictation.
        handsFree.onDictating = { dictating, order in
            DeviceSpeech.shared.hold("hands-free", dictating, order: order)
            Task { await SpeechJobManager.shared.setHandsFreeHearing(dictating, order: order) }
        }
        do { try handsFree.start() } catch { Log.log("hands-free: could not start: \(error)") }
    }

    /// The Text to Speech submenu: the local Kokoro service.
    private func wireTextToSpeechMenu() {
        kokoro.onChange = { [weak self] in
            self?.menuBar.refreshTTSMenu()
            self?.updateKokoroSetupWindow()
        }
        kokoroSetup.onCancel = { [unowned self] in kokoro.cancel() }
        kokoroSetup.onShowLog = { [unowned self] in menuBar.onShowKokoroLog?() }
        kokoroSetup.detailProvider = { [unowned self] in kokoro.lastLogLine() }
        menuBar.ttsMenuState = { [unowned self] in
            TTSMenuState.make(phase: kokoro.phase,
                              installed: kokoro.isInstalled,
                              updateAvailable: kokoro.updateAvailable, canCancel: kokoro.canCancel,
                              health: kokoro.health)
        }
        menuBar.onTTSMenuOpened = { [unowned self] in
            Task { await kokoro.refreshHealth(); menuBar.refreshTTSMenu() }
        }
        menuBar.onInstallKokoro = { [unowned self] in kokoro.install() }
        menuBar.onCancelKokoroInstall = { [unowned self] in kokoro.cancel() }
        menuBar.onUpdateKokoro = { [unowned self] in kokoro.update() }
        menuBar.onRestartKokoro = { [unowned self] in kokoro.restart() }
        menuBar.onUninstallKokoro = { [unowned self] in
            guard TTSDialogs.confirmUninstall() else { return }
            kokoro.uninstall()
        }
        menuBar.onShowKokoroLog = { [unowned self] in
            let log = kokoro.paths.log
            guard FileManager.default.fileExists(atPath: log.path) else {
                TTSDialogs.showError("No Kokoro log yet", detail: "\(log.path) appears once Kokoro is installed.")
                return
            }
            NSWorkspace.shared.open(log)
        }
        // No prompt: install (or update) on its own, with the setup window up.
        kokoro.autoStart()
    }

    /// "Clean Up Transcripts" in the Transcription submenu, and its server.
    private func wireCleanup() {
        cleanupServer.onChange = { [weak self] in self?.menuBar.refreshCleanupMenu() }
        menuBar.cleanupMenuState = { [unowned self] in
            CleanupMenuState.make(enabled: TranscriptionPreferences.cleanup, phase: cleanupServer.phase,
                                  modelPresent: cleanupServer.hasModel, downloaded: cleanupServer.isDownloaded,
                                  healthy: cleanupServer.healthy)
        }
        menuBar.onToggleCleanup = { [unowned self] in
            TranscriptionPreferences.cleanup.toggle()
            let on = TranscriptionPreferences.cleanup
            Log.log("transcription: clean-up \(on ? "on" : "off")")
            if on { cleanupServer.enable() } else { cleanupServer.disable() }
            menuBar.refreshCleanupMenu()
        }
        menuBar.onDeleteCleanupModel = { [unowned self] in cleanupServer.delete() }
        menuBar.onShowCleanupInstructions = { NSWorkspace.shared.open(CleanupServer.instructions) }
        // The agent exists exactly while the checkbox is on, whatever left it
        // behind (`--cleanup-test`, a crash between the two).
        if TranscriptionPreferences.cleanup { cleanupServer.enable() }
        else if cleanupServer.isEnabled { cleanupServer.disable() }
    }

    /// The setup window follows installs only; the menu's status line covers
    /// the quick actions (restart, update, uninstall).
    private func updateKokoroSetupWindow() {
        guard kokoro.action == .install else { return }
        if case .working = kokoro.phase {} else if kokoro.phase == kokoroSetupShown { return }
        kokoroSetupShown = kokoro.phase
        switch kokoro.phase {
        case .working(let step):
            kokoroSetup.show(.working(step: step, progress: kokoro.progress ?? 0, cancellable: kokoro.canCancel))
        case .idle:
            kokoroSetup.show(.done)
        case .failed(let reason):
            kokoroSetup.show(.failed(reason))
        }
    }

    /// Whether the microphone should be held open right now: the AirPods rule's
    /// answer when that rule is on, the manual checkbox's otherwise. One place
    /// decides, so the menu's checkmark and the recorder can never disagree.
    private var shouldKeepMicrophoneOpen: Bool {
        // On the phone, the AirPods' microphone is the phone's to have: holding it here kept them on
        // the Mac, and the phone app's hands-free heard silence (December 7).
        guard UserWhereabouts.shared.place == .mac else { return false }
        return AudioPreferences.keepMicrophoneOpenForWireless
            ? OutputDevice.isWireless
            : AudioPreferences.keepMicrophoneOpen
    }

    /// Push that decision into the recorder. Cheap and idempotent — `setAlwaysOn`
    /// ignores a value it is already at — so every input that can change the
    /// answer (either checkbox, an output-device change, launch) just calls this.
    private func applyMicrophonePolicy(reason: String) {
        let wanted = shouldKeepMicrophoneOpen
        guard wanted != arbiter.microphoneAlwaysOn else { return }
        Log.log("microphone: \(wanted ? "holding open" : "releasing between dictations") "
                + "— \(reason), output \(OutputDevice.summary)")
        arbiter.microphoneAlwaysOn = wanted
    }

    /// Every way out of the process ends here — menu quit, the restart paths,
    /// and SIGTERM (see `TerminationSignal`) — so this is where the system output
    /// is unmuted and the discovery file stops pointing at a pid about to die.
    func applicationWillTerminate(_ notification: Notification) {
        outputWatcher.stop()
        arbiter.prepareForTermination()
        HandsFreeService.shared.stop()
        speechService.stop()
        Log.log("quit: teardown finished")
    }

    private func routeCommand(_ text: String, context: DictationContext) {
        Log.log("command: captured frontmost bundleID=\(context.bundleIdentifier ?? "(none)")")
        SubscriberSocket.voiceCommand(text) { delivered, route in
            Log.log(route.map { "command: \(text.count)-char transcript to \($0) — \(delivered ? "delivered" : "unreachable")" }
                    ?? "command: no subscriber takes commands (PUT /v1/subscribers/<name>)")
            guard !delivered else { return }
            Task { @MainActor in SoundEffect.unrecognized.play() }
        }
    }
    private static func frontmostContext() -> DictationContext {
        DictationContext(bundleIdentifier: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
    }

    /// Watch secure event input and report every transition.
    ///
    /// While it is on, none of the ⌘⌃ chord shortcuts can reach us — see
    /// `SecureInput`. Nothing here can change that; what it can do is make the
    /// cause legible, in the log and in the menu, instead of leaving half the
    /// app mysteriously dead.
    private var secureInputTimer: Timer?
    private var secureInputWasEnabled: Bool?
    private func watchSecureInput() {
        func check() {
            let enabled = SecureInput.isEnabled
            guard enabled != secureInputWasEnabled else { return }
            secureInputWasEnabled = enabled
            Log.log(enabled
                ? "secure input: \(SecureInput.description) — ⌘⌃ shortcuts cannot reach Voice Operator until it is turned off (dictation is unaffected)"
                : "secure input: off — ⌘⌃ shortcuts are working again")
            menuBar.update(secureInputHolder: enabled ? SecureInput.holderName : nil)
        }
        check()
        secureInputTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
            MainActor.assumeIsolated { check() }
        }
    }

    private var trustPollTimer: Timer?
    private func installHotkeyWhenTrusted() {
        func ready() -> Bool { AXIsProcessTrusted() && HotkeyMonitor.inputMonitoringGranted() }
        func install() { Log.log(hotkey.start() ? "hotkey tap installed" : "hotkey tap failed") }
        if ready() { install(); return }
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        HotkeyMonitor.requestInputMonitoring()
        trustPollTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, ready() else { return }
                self.trustPollTimer?.invalidate(); self.trustPollTimer = nil; install()
            }
        }
    }
}
