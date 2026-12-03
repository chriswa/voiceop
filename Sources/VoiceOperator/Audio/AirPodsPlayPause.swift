import AppKit
import AVFoundation

/// AirPods presses while Voice Operator holds their microphone, passed on to the music player.
///
/// With the AirPods microphone open, macOS treats a press as "mute the microphone" for the app
/// that is recording, not as play/pause, and only delivers it to a recording app that has
/// opted in by registering an input-mute handler. Without one, audiomxd logs "no recording
/// audio apps found that are opted in to input muting", macOS plays its rejection chime, and
/// the music player never hears the press.
///
/// So the handler is registered every time the capture engine starts (registering at launch,
/// before anything records, left the app not opted in), and each press is passed on as the
/// keyboard's media keys, counted the way the AirPods count them when music plays: one press
/// play/pause, two next track, three previous track. The microphone stays unmuted: Voice
/// Operator keeps listening.
@MainActor
enum AirPodsPlayPause {
    /// The first call after registering is macOS syncing the state, not a press.
    private static var awaitingSync = false
    private static var presses = 0
    private static var settle: DispatchWorkItem?
    /// How long after a press another one still counts as part of it.
    static let window: TimeInterval = 0.45

    /// Silence played to the output while armed. Experiment: macOS seemed to drop the app's
    /// opt-in once its session fell back from play-and-record to record only (the output
    /// stopping); a silent output keeps it play-and-record.
    private static var keepalive: AVAudioEngine?

    private static func keepOutputRunning() {
        if let keepalive, keepalive.isRunning { return }
        let engine = AVAudioEngine()
        let format = engine.outputNode.inputFormat(forBus: 0)
        let silence = AVAudioSourceNode(renderBlock: Self.renderSilence)
        engine.attach(silence)
        engine.connect(silence, to: engine.mainMixerNode, format: format)
        do {
            try engine.start()
            keepalive = engine
            Log.log("airpods press: silent output running (keeps the session play-and-record)")
        } catch {
            Log.log("airpods press: silent output failed: \(error)")
        }
    }

    /// Runs on the audio thread: not main-actor isolated (Swift traps on the isolation check).
    nonisolated(unsafe) private static let renderSilence: AVAudioSourceNodeRenderBlock = { @Sendable _, _, _, abl in
        for buffer in UnsafeMutableAudioBufferListPointer(abl) {
            if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
        }
        return noErr
    }

    private static var observer: NSObjectProtocol?

    /// Call once capture is running (and again whenever it starts afresh).
    static func arm() {
        keepOutputRunning()
        // The handler alone isn't the opt-in: audiomxd also wants the app to observe the
        // input-mute notification (that sets PrefersBluetoothAccessoryMutingMacOS for it),
        // or it reports "no recording audio apps found that are opted in to input muting".
        if observer == nil {
            observer = NotificationCenter.default.addObserver(forName: AVAudioApplication.inputMuteStateChangeNotification,
                                                              object: AVAudioApplication.shared, queue: .main) { note in
                let muted = (note.userInfo?[AVAudioApplication.muteStateKey] as? NSNumber)?.boolValue
                Log.log("airpods press: mute notification (muted \(muted.map(String.init(describing:)) ?? "?"))")
            }
        }
        do {
            awaitingSync = true
            // Called on AudioSession's own queue: the closure must not be main-actor isolated
            // (Swift traps on the isolation check), so it only hops over.
            try AVAudioApplication.shared.setInputMuteStateChangeHandler(Self.muteGesture)
            Log.log("airpods press: armed (presses go to the music player while the microphone is held)")
        } catch {
            Log.log("airpods press: couldn't take the mute gesture: \(error)")
        }
    }

    private nonisolated static let muteGesture: @Sendable (Bool) -> Bool = { muted in
        DispatchQueue.main.async { MainActor.assumeIsolated { gesture(muted) } }
        return true
    }

    private static func gesture(_ muted: Bool) {
        if awaitingSync {
            awaitingSync = false
            Log.log("airpods press: initial mute state \(muted) (not a press)")
            if muted { unmute() }
            return
        }
        // Our own unmute comes back as `false`: every press asks for `true`.
        guard muted else { return }
        unmute()
        presses += 1
        settle?.cancel()
        let work = DispatchWorkItem { MainActor.assumeIsolated { finish() } }
        settle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + window, execute: work)
    }

    private static func unmute() {
        try? AVAudioApplication.shared.setInputMuted(false)
    }

    private static func finish() {
        let n = presses
        presses = 0
        // NX_KEYTYPE_PLAY 16, NX_KEYTYPE_NEXT 17, NX_KEYTYPE_PREVIOUS 18.
        let (key, name) = n >= 3 ? (18, "previous track") : n == 2 ? (17, "next track") : (16, "play/pause")
        Log.log("airpods press: \(n) press(es) → \(name)")
        post(key)
    }

    /// A media key, down and up, as the keyboard sends it.
    private static func post(_ key: Int) {
        for down in [true, false] {
            let state = down ? 0xa : 0xb
            let event = NSEvent.otherEvent(with: .systemDefined, location: .zero,
                                           modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(state << 8)),
                                           timestamp: 0, windowNumber: 0, context: nil,
                                           subtype: 8, data1: (key << 16) | (state << 8), data2: -1)
            event?.cgEvent?.post(tap: .cghidEventTap)
        }
    }
}
