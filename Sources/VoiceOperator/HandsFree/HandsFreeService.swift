import AppKit
import Foundation
import os
import Network

/// Hands-free as a service: clients — consumers — connect, register a trigger
/// word and any aliases, and turn hands-free on — on the Mac's microphone, or on
/// a stream of audio they send (a phone, through Voice Operator's iOS SDK).
/// Nothing listens until a client asks, and nothing outlives the connection
/// that asked. Every registered consumer listens on every source: words
/// addressed to it with its word go to it, wherever they were said.
///
/// The protocol is newline-delimited JSON over a Unix socket in Application
/// Support (`hands-free.sock`, named in `speech-service.json` as
/// `hands_free_socket`); DESIGN.md "Hands-free" has it in full. In short:
///
/// - A **control** connection says `hello` with its client name, trigger
///   word and `aliases` (each one word; no two consumers may share a word),
///   then `start` (`source: "mac"`) or `stop`. It may say `playing` while it
///   plays sound of its own on the Mac, which hands-free does not listen
///   through, and `attention` (`listening`: `always` or `split`) to move the
///   user's attention itself.
/// - A **stream** connection says `hello` with `role: "stream"` for a client
///   already registered, then `start` (or `resume` after a dropout), `audio`,
///   `playing`, and `stop`. It is the phone's whole session.
/// - A **speaker** connection says `hello` with `role: "speaker"` and a
///   device name, for speech played on that device (`DeviceSpeech`): it is
///   sent `sentence`s and `ended`, and says `progress`. No trigger word or
///   control connection needed.
/// - Voice Operator sends each session's `state`, `gauge`, `cue`, `duck`,
///   `cut-in` and `session-ended` to the connection that started it (the
///   source's owner), and `ack`s stream audio. A `transcript` goes to the
///   consumer it is for: on the source's connection when that is the owner,
///   on its control connection when it is another consumer.
///
/// One session per client: starting one ends the client's other. The Mac's
/// microphone is held by one client at a time: a client starting hands-free
/// there takes it from whoever had it (`session-ended {why: "taken", by}`).
/// A stream is its own source.
///
/// Every call into the engines happens on `queue`.
final class HandsFreeService: @unchecked Sendable {
    static let shared = HandsFreeService()
    static let protocolVersion = 1
    static let socketURL = HistoryStore.supportDir.appendingPathComponent("hands-free.sock")
    /// A stream that drops is kept this long for the client to `resume` it.
    /// As long as the phone app keeps unacked audio (`HandsFreeStream.bufferSeconds`), so a dropout
    /// up to that long loses nothing.
    static let resumeWindowMs: Double = 300_000
    /// Audio a resumed stream replays from before this far back is not acted on
    /// unless a dictation was under way: it is history, not the user talking now.
    static let lateAudioMs: Double = 2_000
    /// Voice Operator's own playback reaching the microphone on speakers: after
    /// it stops, hands-free stays deaf this much longer (the room's ring-out).
    static let playbackTailMs: Double = HandsFreeTuning.standard.playbackTailMs

    let queue = DispatchQueue(label: "com.voiceop.hands-free")
    /// Operator's lock went on or off (on `queue`): the app mutes speech while it holds.
    var onLockChanged: ((Bool) -> Void)?
    /// The speaker went off ("Operator, stop talking", "lock", "listen only") or came back on
    /// ("unlock", "speak only"), called on `queue`: the host refuses speech while it is off.
    var onSpeakerChanged: ((Bool) -> Void)?
    /// Whether speech for the user may play: off, it is refused (stale by the time it could play).
    /// Any thread.
    var speakerOn: Bool { speaker.withLock { $0 } }
    private let speaker = OSAllocatedUnfairLock(initialState: true)

    /// What the rest of the app tells hands-free, from any thread.
    let host = Host()
    /// The microphone, handed in by `AppCoordinator`: `setListener` on
    /// `AudioRecorder`, through the arbiter.
    var setMicrophoneListener: (@Sendable ((@Sendable (Data, UInt64) -> Void)?) -> Void)?
    /// Whether anything is being dictated hands-free right now — a restart waits.
    var isBusy: Bool { busyLock.withLock { busyCount > 0 } }
    /// Called (on any thread) when the last busy session goes idle.
    var onIdle: (@Sendable () -> Void)?
    /// Whether hands-free is taking the user's words down on any source (`hearing` or `sending`),
    /// each change numbered in the order it was made: speech waits for them.
    var onDictating: (@Sendable (_ dictating: Bool, _ order: Int) -> Void)?
    private var dictatingOrder = 0
    /// Hands-free on the Mac's microphone as the menu-bar icon shows it, on each change; nil when off.
    /// `order` goes up by one each time, for a receiver that hops threads and may see them out of order.
    var onMacLook: (@Sendable (HandsFreeLook?, _ order: Int) -> Void)?
    private var macLook: HandsFreeLook?
    private var macLookOrder = 0

    private var listener: NWListener?
    /// Voice Operator's phone app's way in, over Tailscale (`PhoneLink`); nil until Tailscale is up.
    private var phoneListener: NWListener?
    private var phoneListenerHost: String?
    private var connections: [ObjectIdentifier: Connection] = [:]
    /// Registered clients by name: their control connection and trigger word.
    private var clients: [String: Client] = [:]
    private var mac: MacSource?
    private var streams: [String: StreamSession] = [:]
    /// turn-1-mini, which ends dictations: loaded at start, then set here on `queue`.
    private let miniLoader = TurnOneMini.Loader()
    private var miniModel: TurnOneMini.Model?
    private let record = HandsFreeRecord.shared
    private let busyLock = NSLock()
    private var busyCount = 0
    private var busySessions: Set<String> = []

    private struct Client {
        let name: String
        /// The trigger word, then its aliases: lowercased, one word each.
        let words: [String]
        let connection: HandsFreeClientLink
        /// What it is for, in its own words (`hello` / `describe`): for Operator to tell the user.
        var description: String?
        /// While it owns the Mac's microphone, its cues go to it to play (`cues {to: "client"}`, as
        /// Spaceterm wants when a phone holds the audio); otherwise Voice Operator plays them itself.
        var cuesToSelf = false
    }

    /// When the cue Voice Operator is playing for the Mac's microphone ends: not listened through, like a client's sound.
    private var macCueEnds: Date?

    /// Hands-free turns itself off after this long with nothing said to any consumer — in split
    /// attention, speech without a consumer's word doesn't count (2026-12-06).
    static let idleLimit: TimeInterval = 10 * 60
    /// When each source last carried words to a consumer (or was turned on), by session key.
    private var lastHeard: [String: Date] = [:]
    /// The user's attention and lock as a stream lost without being turned off
    /// left them — a phone call took the phone away — by client and device: a
    /// stream started again by the same within `restoreWindow` comes back to
    /// them, not to always listening. Turning hands-free off forgets it.
    private var lostAttention: [String: (attention: HandsFreeEngine.Attention, at: Date)] = [:]
    /// As long as a phone call, and then some.
    static let restoreWindow: TimeInterval = 2 * 60 * 60
    /// The Mac's microphone was turned off for idleness: clients shouldn't turn it straight back on
    /// by themselves (`/v1/status` `idleOff`); an explicit `start` clears it.
    private var idleOff = false
    private var idleTimer: DispatchSourceTimer?

    /// Voice Operator's own consumer, "Operator" (`OperatorAgent`).
    private let operatorAgent = OperatorAgent()

    // MARK: - Host state

    /// Flags the main actor sets as dictation, speech and the output device change.
    final class Host: @unchecked Sendable {
        private let lock = NSLock()
        private var _fnDictating = false
        private var _speaking = false
        private var _speechEndedAt: Date?
        private var _speechStartedAt: Date?
        private var _speakers = false
        private var _route = AudioRoute.unsure
        private var _echoExperiment = false

        var fnDictating: Bool {
            get { lock.withLock { _fnDictating } }
            set { lock.withLock { _fnDictating = newValue } }
        }
        /// Voice Operator speaking.
        var speaking: Bool {
            get { lock.withLock { _speaking } }
            set {
                lock.withLock {
                    if _speaking && !newValue { _speechEndedAt = Date() }
                    if !_speaking && newValue { _speechStartedAt = Date() }
                    _speaking = newValue
                }
            }
        }
        /// The output is the Mac's speakers, which the microphone hears.
        var speakers: Bool {
            get { lock.withLock { _speakers } }
            set { lock.withLock { _speakers = newValue } }
        }
        /// Where the Mac's sound goes (`OutputDevice.route`): for the client's button.
        var route: AudioRoute {
            get { lock.withLock { _route } }
            set { lock.withLock { _route = newValue } }
        }
        /// The echo experiment's checkbox (`EchoExperiment.isOn`). Tell hands-free with `setupChanged`.
        var echoExperiment: Bool {
            get { lock.withLock { _echoExperiment } }
            set { lock.withLock { _echoExperiment = newValue } }
        }
        /// Voice Operator has been speaking at least `ms`, or is not speaking:
        /// past the start of a reply, which echo cancellation is not trusted with.
        func speechSettled(afterMs ms: Double) -> Bool {
            lock.withLock {
                guard _speaking, let started = _speechStartedAt else { return true }
                return Date().timeIntervalSince(started) * 1000 >= ms
            }
        }
        /// Voice Operator speaking, or stopped within `tailMs`.
        func speakingOrRinging(tailMs: Double) -> Bool {
            lock.withLock {
                _speaking || (_speechEndedAt.map { Date().timeIntervalSince($0) * 1000 < tailMs } ?? false)
            }
        }
    }

    // MARK: - Lifecycle

    func start() throws {
        Conversation.shared.onAppend = { [weak self] entry in
            var message = entry.wire
            message["type"] = "conversation-entry"
            self?.toEveryPhoneSpeakerLater(message)
        }
        let path = Self.socketURL.path
        try? FileManager.default.removeItem(atPath: path)
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .unix(path: path)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] nw in
            guard let self else { return }
            let connection = Connection(nw, queue: queue)
            queue.async { self.accept(connection) }
        }
        listener.stateUpdateHandler = { state in
            if case .ready = state { Log.log("hands-free: listening on \(path)") }
            if case let .failed(error) = state { Log.log("hands-free: socket failed: \(error)") }
        }
        listener.start(queue: queue)
        self.listener = listener
        queue.async { [weak self] in self?.startPhoneListener() }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 30, repeating: 30)
        timer.setEventHandler { [weak self] in
            self?.dropIdleSessions()
            self?.startPhoneListener()
        }
        timer.resume()
        idleTimer = timer
        // Operator answers on the Mac's speakers, which service mode never plays on.
        if !ServiceMode.isService {
            queue.async { [self] in
                operatorAgent.agents = { [weak self] in
                    guard let self else { return [] }
                    return clients.values.filter { $0.name != OperatorAgent.name }.sorted { $0.name < $1.name }
                        .map { (name: $0.words[0].capitalized, description: $0.description) }
                }
                operatorAgent.turnOffHandsFree = { [weak self] in self?.turnOffByUser() }
                operatorAgent.keepDictation = { [weak self] text in self?.keepDictation(text) }
                operatorAgent.attention = { [weak self] in
                    guard let self, let focus = engines.first?.focus else { return nil }
                    return clients[focus]?.words.first?.capitalized ?? focus
                }
                if register(OperatorAgent.name, trigger: OperatorAgent.name, aliases: OperatorAgent.aliases, link: operatorAgent) == nil {
                    operatorAgent.voice = HandsFreeVoices.shared.assign(OperatorAgent.name, kind: "male") ?? operatorAgent.voice
                }
            }
        }
        Task { [miniLoader, queue] in
            let model = await miniLoader.model()
            queue.async { [weak self] in self?.miniModel = model }
        }
    }

    /// A cue for every phone app streaming hands-free (Voice Operator's own, client `operator`), by
    /// the name its `Cues` knows it: "restarting", as the Mac plays it.
    func cueOnPhones(_ name: String) {
        queue.async { [self] in
            for session in streams.values where session.client == OperatorAgent.name {
                session.connection?.send(["type": "cue", "name": name])
            }
        }
    }

    /// Voice Operator is quitting — usually to restart: `restarting` tells
    /// clients it is not their doing, so they may wait for it to come back.
    func stop() {
        queue.sync {
            for session in Array(streams.values) { end(session, why: "restarting") }
            if let mac { stopMac(mac.engine.owner, why: "restarting") }
            listener?.cancel()
            listener = nil
        }
        try? FileManager.default.removeItem(at: Self.socketURL)
    }

    /// The Mac's microphone stopped delivering audio, or came back — the
    /// recorder's stall watchdog (`AudioRecorder.Delivery`). While it is
    /// stalled the source is not live, so clients see hands-free stop listening
    /// rather than an idle button over a deaf microphone; a watchdog that has
    /// given up ends the session. From any thread.
    func microphoneDelivery(_ delivery: AudioRecorder.Delivery) {
        queue.async { [self] in
            guard let mac else { return }
            switch delivery {
            case .stalled:
                Log.log("hands-free: the Mac's microphone stalled — not listening until its audio is back")
                mac.engine.sourceStopped(final: false)
            case .resumed:
                mac.engine.sourceStarted(reopened: true)
            case .gaveUp:
                stopMac(mac.engine.owner, why: "microphone")
            }
        }
    }

    /// For `/v1/status`: sessions by client.
    func snapshot() -> [String: Any] {
        queue.sync {
            var sessions: [[String: Any]] = []
            if let mac {
                sessions.append(["client": mac.engine.owner, "source": "mac", "phase": mac.engine.phase.rawValue])
            }
            for session in streams.values {
                sessions.append(["client": session.client, "source": "stream", "device": session.device,
                                 "phase": session.engine.phase.rawValue, "connected": session.connection != nil,
                                 "route": session.route?.rawValue ?? "unknown"])
            }
            let focus = mac?.engine.focus ?? streams.values.first?.engine.focus
            return ["clients": clients.keys.sorted(), "sessions": sessions, "focus": focus.map { $0 as Any } ?? NSNull(),
                    "echoExperiment": host.echoExperiment,
                    "macRoute": host.route.rawValue, "idleOff": idleOff]
        }
    }

    // MARK: - Connections

    /// Listen for the phone app on the Mac's Tailscale address, once Tailscale is up; again when
    /// the address changes or the listener failed. On `queue`, every 30 s.
    private func startPhoneListener() {
        guard !ServiceMode.isService else { return }
        let host = PhoneLink.tailscaleAddress()
        if let phoneListener, host == phoneListenerHost, phoneListener.state != .cancelled { return }
        phoneListener?.cancel()
        phoneListener = nil
        phoneListenerHost = nil
        guard let host, let port = NWEndpoint.Port(rawValue: PhoneLink.port) else { return }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: port)
        parameters.allowLocalEndpointReuse = true
        guard let listener = try? NWListener(using: parameters) else {
            Log.log("hands-free: cannot listen for the phone app on \(host):\(PhoneLink.port)")
            return
        }
        listener.newConnectionHandler = { [weak self] nw in
            guard let self else { return }
            let connection = Connection(nw, queue: queue)
            connection.authenticated = false
            queue.async { self.accept(connection) }
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            switch state {
            case .ready: Log.log("hands-free: listening for the phone app on \(host):\(PhoneLink.port)")
            case .failed(let error):
                Log.log("hands-free: the phone app's listener failed: \(error)")
                self?.queue.async {
                    guard let self, self.phoneListener === listener else { return }
                    self.phoneListener?.cancel()
                    self.phoneListener = nil
                }
            default: break
            }
        }
        listener.start(queue: queue)
        phoneListener = listener
        phoneListenerHost = host
    }

    /// "Operator, dictate …": on the phone, its app keeps the words for its copy button (iOS lets
    /// no app set the clipboard from the background); at the Mac, the clipboard. On `queue`.
    private func keepDictation(_ text: String) {
        if case .phone(let device) = UserWhereabouts.shared.place,
           let session = streams.values.first(where: { $0.client == OperatorAgent.name && $0.device == device }),
           let connection = session.connection {
            connection.send(["type": "dictation-kept", "text": text])
            Log.log("hands-free: \(text.count) chars dictated, kept on \(device)")
            return
        }
        DispatchQueue.main.async {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
        DispatchQueue.main.async { SoundEffect.dictationKept.play() }
        Log.log("hands-free: \(text.count) chars dictated, on the Mac's clipboard")
    }

    /// Each of Operator's commands answered aloud, where the user is (2026-12-07): the agent called
    /// says it is there in its own voice ("Earwig here."), and Operator says "Disconnected.",
    /// "Unlocked." and the like. Confirmations follow the speaker: one that leaves it off is the
    /// cue alone (2026-12-08). The speaker is set here, before the engine acts. On `queue`.
    private func announce(_ command: HandsFreePhrases.OperatorCommand) {
        let operatorVoice = operatorAgent.voice
        if let on = command.speakerOn { setSpeaker(on, why: "\"Operator, \(command.name.replacingOccurrences(of: "-", with: " "))\"") }
        /// Said once speech is given back (the host unmutes on the main thread).
        func sayOnceUnmuted(_ text: String) {
            Task {
                for _ in 0..<15 where await SpeechJobManager.shared.isMuted { try? await Task.sleep(for: .milliseconds(100)) }
                await UserSpeech.speakAndWait(parts: [.init(text: text, voice: operatorVoice)], client: OperatorAgent.name)
            }
        }
        switch command {
        case .call(let client, _):
            let name = clients[client]?.words.first?.capitalized ?? client.capitalized
            let voice = HandsFreeVoices.shared.voice(for: client) ?? KokoroSynthesizer.defaultVoiceID
            Task { await UserSpeech.speakAndWait(parts: [.init(text: "\(name) here.", voice: voice)], client: client) }
        case .tell:
            // The agent answers for itself.
            break
        case .hangUp:
            Task { await UserSpeech.speakAndWait(parts: [.init(text: "Disconnected.", voice: operatorVoice)], client: OperatorAgent.name) }
        case .lock, .stopTalking, .listenOnly:
            // The speaker is off: the cue says it.
            break
        case .stopListening:
            if speakerOn { sayOnceUnmuted("Not listening.") }
        case .speakOnly:
            sayOnceUnmuted("Speak only.")
        case .unlock:
            sayOnceUnmuted("Unlocked.")
        }
    }

    /// The link that pairs the phone app with this Mac, if Tailscale is up.
    func pairingURL() -> URL? {
        guard let host = PhoneLink.tailscaleAddress() else { return nil }
        return PhoneLink.pairingURL(host: host, token: PhoneLink.token(), name: Foundation.Host.current().localizedName ?? "Mac")
    }

    private func accept(_ connection: Connection) {
        connections[ObjectIdentifier(connection)] = connection
        connection.onMessage = { [weak self, weak connection] message in
            guard let self, let connection else { return }
            self.handle(message, from: connection)
        }
        connection.onClose = { [weak self, weak connection] in
            guard let self, let connection else { return }
            self.closed(connection)
        }
        connection.start()
    }

    private func handle(_ message: [String: Any], from connection: Connection) {
        guard let type = message["type"] as? String else {
            connection.send(["type": "error", "error": "no_type"])
            return
        }
        // The phone app's connections, over Tailscale, say the token before anything else.
        if !connection.authenticated {
            if type == "auth", let given = message["token"] as? String, PhoneLink.matches(given, token: PhoneLink.token()) {
                connection.authenticated = true
                connection.send(["type": "authenticated"])
            } else {
                Log.log("hands-free: a phone connection without the token — closed")
                connection.send(["type": "refused", "error": "auth", "detail": "say {\"type\":\"auth\",\"token\":…} first"])
                connection.close()
            }
            return
        }
        if type == "info" { connection.send(info(running: message["version"] as? String)); return }
        if type == "battery" {
            let level = (message["level"] as? NSNumber)?.doubleValue ?? -1
            Log.log("hands-free: \(connection.device.isEmpty ? "a phone" : connection.device)'s battery: \(level)")
            DeviceBattery.phoneReported(level: level, charging: message["charging"] as? Bool ?? false)
            return
        }
        if type == "volume" {
            let level = (message["level"] as? NSNumber)?.doubleValue ?? -1
            Log.log("hands-free: \(connection.device.isEmpty ? "a phone" : connection.device)'s volume: \(level)")
            PhoneVolume.phoneReported(level: level, id: message["id"] as? String)
            return
        }
        // The phone app's lock button: "Operator, lock" on that phone's stream, or any source if it has none.
        if type == "lock" {
            let engine = streams.values.first(where: { $0.device == connection.device })?.engine ?? engines.first
            Log.log("hands-free: \(connection.device.isEmpty ? "a phone" : connection.device)'s lock button — \(engine == nil ? "nothing is listening" : "locked")")
            engine?.lockByButton()
            return
        }
        // The phone app's own record, line by line (its Documents/events.jsonl): kept here too, so what
        // the phone did can be pieced together with the phone out of reach (December 10).
        if type == "phone-event" {
            if let event = message["event"] as? [String: Any] { PhoneEventLog.append(device: connection.device, event) }
            return
        }
        // The phone app's transcript: the latest of what passed between the user and the agents.
        if type == "conversation" {
            connection.send(["type": "conversation", "entries": Conversation.shared.recent().map(\.wire)])
            return
        }
        if type == "install-update" { installUpdate(for: connection); return }
        // The phone app, once hands-free Siri started is listening: Operator says so, where the user is.
        if type == "operator-say", message["what"] as? String == "listening" {
            let voice = operatorAgent.voice
            Log.log("hands-free: \(connection.device.isEmpty ? "a phone" : connection.device) is listening (Siri): Operator says so")
            Task { _ = await UserSpeech.speak(parts: [.init(text: "Listening.", voice: voice)], client: OperatorAgent.name) }
            return
        }
        if type == "hello" { hello(message, from: connection); return }
        guard let role = connection.role else {
            connection.send(["type": "error", "error": "hello_first"])
            return
        }
        switch (role, type) {
        case (.control, "start"):
            guard (message["source"] as? String ?? "mac") == "mac" else {
                connection.send(["type": "error", "error": "unknown_source"])
                return
            }
            if let cues = message["cues"] as? String { clients[connection.client]?.cuesToSelf = cues == "client" }
            startMac(connection.client)
        case (.control, "cues"):
            // Where the Mac's microphone's cues play, while this client owns it: "client" or "mac".
            clients[connection.client]?.cuesToSelf = message["to"] as? String == "client"
        case (.control, "stop"):
            stopClient(connection.client, why: "off", finishing: true)
        case (.control, "attention"):
            setAttention(message, by: connection.client, reply: connection)
        case (.control, "describe"):
            clients[connection.client]?.description = Self.description(message)
        case (.stream, "attention"):
            setAttention(message, by: connection.client, reply: connection)
        case (.control, "playing"):
            connection.playing = message["on"] as? Bool ?? false
            if !connection.playing { connection.playingEndedAt = Date() }
        case (.stream, "start"):
            startStream(on: connection, message)
        case (.stream, "resume"):
            resumeStream(on: connection, message)
        case (.stream, "audio"):
            streamAudio(on: connection, message)
        case (.stream, "playing"):
            guard let session = connection.session else { return }
            let wasSpeech = session.playing && session.speech
            session.playing = message["on"] as? Bool ?? false
            session.speech = message["speech"] as? Bool ?? session.playing
            session.echoCancelled = message["echoCancelled"] as? Bool ?? false
            if !wasSpeech, session.playing, session.speech { session.speechStartedAt = Date() }
            if !session.playing {
                session.playingEndedAt = Date()
                session.endedOnSpeech = wasSpeech
            }
        case (.stream, "route"):
            guard let session = connection.session else { return }
            session.route = (message["route"] as? String).flatMap(AudioRoute.init(rawValue:))
            session.voiceProcessing = message["voiceProcessing"] as? Bool ?? false
            sendSetup(session)
        case (.stream, "stop"):
            if let session = connection.session { stop(session) }
        case (.speaker, "progress"):
            guard let token = connection.speaker, let id = message["id"] as? String, let index = message["index"] as? Int,
                  let event = message["event"] as? String else { return }
            DeviceSpeech.shared.progress(token, id: id, index: index, event: event)
        default:
            connection.send(["type": "error", "error": "unknown_type", "detail": type])
        }
    }

    /// `{"type":"attention","listening":"always"|"split"}`: a consumer moves
    /// the user's attention itself — always listening to it, or split
    /// attention — as when the user typed "stop talking" to it. No cue: the
    /// user did not say it here.
    private func setAttention(_ message: [String: Any], by client: String, reply: Connection) {
        let focus: String?
        switch message["listening"] as? String {
        case "always": focus = client
        case "split": focus = nil
        default:
            reply.send(["type": "error", "error": "unknown_attention", "detail": "\(message["listening"] ?? "none")"])
            return
        }
        follow(focus, why: "\(client) said so", except: nil)
    }

    /// A consumer finished speaking. In split attention the user can't simply answer — their next
    /// words need a name — so say so, radio style, in its voice: "Juniper out." (2026-12-06)
    func finishedSpeaking(_ client: String) {
        queue.async { [self] in
            // Not Operator: it answers and is done, and "Unlocked." needs no "Operator out."
            guard client != OperatorAgent.name, let registered = clients[client], !engines.isEmpty,
                  engines.first?.focus == nil else { return }
            let name = registered.words.first?.capitalized ?? client
            let voice = HandsFreeVoices.shared.voice(for: client) ?? KokoroSynthesizer.defaultVoiceID
            // Where the user is, as the reply was (`UserSpeech`).
            Task { _ = await UserSpeech.speak(parts: [.init(text: "\(name) out.", voice: voice)], client: client, signOff: true) }
        }
    }

    /// A consumer's speech has played to the user for a while, uncut (`SpeechJobManager.heardFor`):
    /// while always listening, the user's attention goes to it, as if they had addressed it —
    /// their next words without a name answer it. Not Operator, which never holds attention.
    func spokeToUser(_ client: String) {
        queue.async { [self] in
            guard client != OperatorAgent.name, clients[client] != nil,
                  let focus = engines.first?.focus, focus != client else { return }
            follow(client, why: "\(client) spoke to the user", except: nil)
        }
    }

    /// Every source follows the user's attention, which is theirs, not a source's.
    private func follow(_ focus: String?, why: String, except source: HandsFreeEngine?) {
        for engine in engines where engine !== source { engine.setFocus(focus, why: why) }
    }

    private var engines: [HandsFreeEngine] { (mac.map { [$0.engine] } ?? []) + streams.values.map(\.engine) }

    /// Where Voice Operator's own hands-free starts (the phone app's, or Ctrl+Fn's): what a
    /// moment-ago lost stream left (`lostAttention`: a phone call took it away), else split attention
    /// — turning hands-free on always starts there (2026-12-07) — locked if another source is.
    private func initialAttention(lost: HandsFreeEngine.Attention?, for engine: HandsFreeEngine) -> HandsFreeEngine.Attention {
        if let lost { return lost }
        let locked = engines.contains { $0 !== engine && $0.locked }
        // A fresh start is a clean slate: the speaker too, which a lock (or "stop talking") left off —
        // or the microphone came back unlocked with speech still refused, "Listen only" (December 10).
        if !locked, !speakerOn { setSpeaker(true, why: "hands-free turned on afresh") }
        return .init(focus: nil, locked: locked)
    }

    /// The same, not waiting to know whether it went: safe from `queue` itself (Operator runs there).
    func toPhoneSpeakerLater(_ message: [String: Any]) {
        guard case .phone(let device) = UserWhereabouts.shared.speechTarget else { return }
        queue.async { [self] in
            connections.values.first(where: {
                $0.role == .speaker && $0.client == UserSpeech.phoneClient && $0.device == device
            })?.send(message)
        }
    }

    /// A message for the phone app's speaker connection — the sonar while an agent thinks — if the
    /// user is on the phone and it is connected. Whether it went. From any thread but `queue`.
    func toPhoneSpeaker(_ message: [String: Any]) -> Bool {
        guard case .phone(let device) = UserWhereabouts.shared.speechTarget else { return false }
        return queue.sync {
            guard let speaker = connections.values.first(where: {
                $0.role == .speaker && $0.client == UserSpeech.phoneClient && $0.device == device
            }) else { return false }
            speaker.send(message)
            return true
        }
    }

    /// Every phone app's speaker connection, whoever the user is on: each new transcript entry.
    /// From any thread.
    func toEveryPhoneSpeakerLater(_ message: [String: Any]) {
        queue.async { [self] in
            for speaker in connections.values where speaker.role == .speaker && speaker.client == UserSpeech.phoneClient {
                speaker.send(message)
            }
        }
    }

    /// A message for a phone app's speaker connection whether or not the user is on the phone —
    /// "Operator, volume …" at the Mac — preferring the phone the user is on. Whether it went.
    /// From any thread but `queue`.
    func toAnyPhoneSpeaker(_ message: [String: Any]) -> Bool {
        let preferred: String? = if case .phone(let device) = UserWhereabouts.shared.speechTarget { device } else { nil }
        return queue.sync {
            let speakers = connections.values.filter { $0.role == .speaker && $0.client == UserSpeech.phoneClient }
            guard let speaker = speakers.first(where: { $0.device == preferred }) ?? speakers.first else { return false }
            speaker.send(message)
            return true
        }
    }

    /// `{"type":"info"}`, from any authenticated connection: who is listening, under which words,
    /// what can be said, and where the user's attention is — for the phone app's screen.
    /// The phone app asked for the staged update (`PhoneUpdate`): installed and opened again by the
    /// Mac. The app is replaced under the connection, so only a failure is answered. On `queue`.
    private func installUpdate(for connection: Connection) {
        guard let staged = PhoneUpdate.staged() else {
            connection.send(["type": "install-failed", "detail": "no update is staged"])
            return
        }
        connection.send(["type": "install-started", "version": staged.version])
        let queue = self.queue
        PhoneUpdate.install(staged) { [weak connection] failure in
            guard let failure else { return }
            queue.async { connection?.send(["type": "install-failed", "detail": failure]) }
        }
    }

    private func info(running: String? = nil) -> [String: Any] {
        let agents: [[String: Any]] = clients.values.sorted { $0.name < $1.name }.map { client in
            var agent: [String: Any] = ["client": client.name, "words": client.words,
                                        "name": client.words.first?.capitalized ?? client.name]
            if let description = client.description { agent["description"] = description }
            return agent
        }
        let engine = engines.first
        return ["type": "info", "agents": agents, "phrases": HandsFreePhrases.spokenGuide,
                "attention": ["focus": engine?.focus.map { $0 as Any } ?? NSNull(), "locked": engine?.locked ?? false,
                              "speaker": speakerOn,
                              "on": !engines.isEmpty],
                "user": UserWhereabouts.shared.snapshot(),
                "update": PhoneUpdate.offer(PhoneUpdate.staged(), running: running).map { ["version": $0.version] as Any } ?? NSNull()]
    }

    private func hello(_ message: [String: Any], from connection: Connection) {
        func refuse(_ error: String, _ detail: String) {
            connection.send(["type": "refused", "error": error, "detail": detail])
            connection.close()
        }
        guard connection.role == nil else { refuse("already_said_hello", "one hello per connection"); return }
        guard let version = message["protocol"] as? Int, version == Self.protocolVersion else {
            refuse("protocol", "this Voice Operator speaks hands-free protocol \(Self.protocolVersion)")
            return
        }
        guard let name = message["client"] as? String, !name.isEmpty, name.count <= 64 else {
            refuse("invalid_client", "a client name of 1–64 characters")
            return
        }
        if message["role"] as? String == "speaker" {
            guard let device = message["device"] as? String, !device.isEmpty, device.count <= 128 else {
                refuse("invalid_device", "a device name of 1–128 characters")
                return
            }
            connection.role = .speaker
            connection.client = name
            connection.device = device
            let queue = self.queue
            connection.speaker = DeviceSpeech.shared.connect(client: name, device: device) { [weak connection] message in
                queue.async { connection?.send(message) }
            }
            if name == UserSpeech.phoneClient { UserWhereabouts.shared.phoneSpeakerConnected(device) }
            connection.send(["type": "welcome", "protocol": Self.protocolVersion])
            return
        }
        if message["role"] as? String == "stream" {
            guard clients[name] != nil else { refuse("no_client", "\(name) has no control connection"); return }
            connection.role = .stream
            connection.client = name
            connection.device = message["device"] as? String ?? "stream"
            connection.send(["type": "welcome", "protocol": Self.protocolVersion])
            return
        }
        let voiceKind = message["voice"] as? String
        if let voiceKind, !HandsFreeVoices.isValid(voiceKind) {
            refuse("invalid_voice", "voice: \"female\", \"male\", or a voice's name (GET /v1/voices)")
            return
        }
        if let refusal = register(name, trigger: message["trigger"] as? String, aliases: message["aliases"],
                                  link: connection) {
            refuse(refusal.error, refusal.detail)
            return
        }
        clients[name]?.description = Self.description(message)
        connection.role = .control
        connection.client = name
        var welcome: [String: Any] = ["type": "welcome", "protocol": Self.protocolVersion]
        if let voiceKind, let voice = HandsFreeVoices.shared.assign(name, kind: voiceKind) {
            welcome["voice"] = voice
            Log.log("hands-free: \(name) speaks as \(voice)")
        }
        connection.send(welcome)
        // Whether speech will be refused, before the consumer finds out by trying.
        connection.send(["type": "speaker", "on": speakerOn])
    }

    /// The speaker on or off, for everyone: the host's refusal, every consumer told, and off, what
    /// is playing on a device stopped and the phone's sonar silenced. On `queue`.
    private func setSpeaker(_ on: Bool, why: String) {
        let changed = speaker.withLock { current -> Bool in
            defer { current = on }
            return current != on
        }
        guard changed else { return }
        Log.log("hands-free: speaker \(on ? "on" : "off") (\(why))")
        record.write("speaker", ["on": on, "why": why])
        onSpeakerChanged?(on)
        for client in clients.values { client.connection.send(["type": "speaker", "on": on]) }
        // And the phone app's screen.
        for connection in connections.values where connection.role == .speaker { connection.send(["type": "speaker", "on": on]) }
        if !on {
            DeviceSpeech.shared.stopAll(why: why)
            toPhoneSpeakerLater(["type": "pending-tone", "on": false])
        }
    }

    /// A consumer's `description`: what it is for, told to the user by Operator. Not limited here —
    /// clients are asked to keep it under about 1000 characters, and Operator summarizes.
    private static func description(_ message: [String: Any]) -> String? {
        guard let text = (message["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return text
    }

    struct Refusal: Error, Equatable {
        let error: String
        let detail: String
    }

    /// A control client's registration: refused for a trigger word or alias
    /// that is not one word, a name already connected, or a word — trigger or
    /// alias — another client has. The consumer listens on every source from
    /// here on, those already listening included.
    private func register(_ name: String, trigger: String?, aliases: Any?, link: HandsFreeClientLink) -> Refusal? {
        let words: [String]
        switch Self.words(trigger: trigger, aliases: aliases) {
        case .success(let valid): words = valid
        case .failure(let refusal): return refusal
        }
        guard clients[name] == nil else { return Refusal(error: "client_taken", detail: "\(name) is already connected") }
        for other in clients.values {
            if let shared = words.first(where: other.words.contains) {
                return Refusal(error: "trigger_taken", detail: "\"\(shared)\" belongs to \(other.name)")
            }
        }
        clients[name] = Client(name: name, words: words, connection: link)
        for engine in engines { engine.addClient(name, words: words) }
        Log.log("hands-free: \(name) registered \(words.map { "\"\($0)\"" }.joined(separator: ", "))")
        return nil
    }

    /// A registration's words, the trigger word first: each one spoken word,
    /// lowercased, without repeats.
    static func words(trigger: String?, aliases: Any?) -> Result<[String], Refusal> {
        guard let trigger = trigger.map(HandsFreePhrases.spokenWords), trigger.count == 1 else {
            return .failure(Refusal(error: "invalid_trigger", detail: "a trigger word: one word"))
        }
        var words = trigger
        if let aliases {
            guard let list = aliases as? [String] else {
                return .failure(Refusal(error: "invalid_alias", detail: "aliases: a list of words"))
            }
            for alias in list {
                let spoken = HandsFreePhrases.spokenWords(alias)
                guard spoken.count == 1 else {
                    return .failure(Refusal(error: "invalid_alias", detail: "\"\(alias)\": an alias is one word"))
                }
                if !words.contains(spoken[0]) { words.append(spoken[0]) }
            }
        }
        return .success(words)
    }

    private func closed(_ connection: Connection) {
        connections[ObjectIdentifier(connection)] = nil
        switch connection.role {
        case .control:
            guard clients[connection.client]?.connection === connection as HandsFreeClientLink else { return }
            Log.log("hands-free: \(connection.client) disconnected")
            stopClient(connection.client, why: "disconnected")
            clients[connection.client] = nil
            HandsFreeVoices.shared.release(connection.client)
            for engine in engines { engine.removeClient(connection.client) }
        case .stream:
            if let session = connection.session { suspend(session) }
        case .speaker:
            if let token = connection.speaker { DeviceSpeech.shared.disconnect(token) }
            if connection.client == UserSpeech.phoneClient,
               !connections.values.contains(where: { $0.role == .speaker && $0.client == UserSpeech.phoneClient }) {
                UserWhereabouts.shared.phoneSpeakerConnected(nil)
            }
        case nil:
            break
        }
    }

    /// `finishing`: turned off on purpose, so a dictation under way is finished and sent first (`HandsFreeEngine.stop`).
    private func stopClient(_ client: String, why: String, finishing: Bool = false) {
        if let engine = mac?.engine, engine.owner == client {
            if finishing {
                engine.stop { [weak self] in self?.stopMac(client, why: why) }
            } else {
                stopMac(client, why: why)
            }
        }
        for session in streams.values where session.client == client {
            if finishing { stop(session) } else { end(session, why: why) }
        }
    }

    // MARK: - The Mac's microphone

    private final class MacSource {
        let engine: HandsFreeEngine
        init(engine: HandsFreeEngine) { self.engine = engine }
    }

    private func startMac(_ client: String) {
        guard let registered = clients[client] else { return }
        // Service mode never opens the Mac's microphone: streams only.
        if ServiceMode.isService {
            registered.connection.send(["type": "session-ended", "why": "no-microphone",
                                        "detail": "this is a headless service: stream audio instead"])
            return
        }
        // One session per client.
        for session in streams.values where session.client == client { end(session, why: "replaced") }
        if let mac {
            guard mac.engine.owner != client else { return }
            // The Mac's microphone is one client's at a time: whoever had it is told who took it.
            stopMac(mac.engine.owner, why: "taken", by: client)
            Log.log("hands-free: \(client) took the Mac's microphone")
        }
        let engine = makeEngine(owner: client, words: registered.words, sessionKey: "mac") { [weak self] outgoing in
            if case .transcript(let text, _, _, _, _, _, _) = outgoing.event, !text.isEmpty {
                UserWhereabouts.shared.here(.mac, why: "words on the Mac's microphone")
            }
            self?.deliverMac(outgoing)
        }
        engine.sourceState = { [weak self] in self?.macState() ?? .init() }
        mac = MacSource(engine: engine)
        registered.connection.send(["type": "session", "source": "mac"])
        idleOff = false
        lastHeard["mac"] = Date()
        Log.log("hands-free: \(client) turned it on, on the Mac's microphone")
        let queue = self.queue
        setMicrophoneListener?({ [weak self, weak engine] data, hostTime in
            queue.async {
                guard let self, let engine, self.mac?.engine === engine else { return }
                engine.push(self.macAudio(Self.samples(data), hostTime: hostTime))
            }
        })
        if client == OperatorAgent.name {
            UserWhereabouts.shared.here(.mac, why: "hands-free on the Mac")
            engine.sourceStarted(restoring: initialAttention(lost: nil, for: engine))
        } else {
            engine.sourceStarted()
        }
        sendMacSetup()
    }

    private func stopMac(_ client: String, why: String, by taker: String? = nil) {
        guard let mac, mac.engine.owner == client else { return }
        // The engine's last word (`state` off) goes before the session's end, not after it.
        mac.engine.sourceStopped(final: true)
        var ended: [String: Any] = ["type": "session-ended", "why": why]
        if let taker { ended["by"] = taker }
        clients[client]?.connection.send(ended)
        self.mac = nil
        setBusy("mac", false)
        setMacLook(nil)
        setMicrophoneListener?(nil)
        Log.log("hands-free: off on the Mac's microphone (\(why))")
    }

    private func macState() -> HandsFreeEngine.SourceState {
        var state = HandsFreeEngine.SourceState()
        let speaking = host.speaking
        state.voiceOperatorSpeaking = speaking
        if speaking { state.speakingClient = SpeechJobManager.speakingClient.withLock { $0 } }
        if host.fnDictating {
            state.deaf = .init(why: "a Fn dictation", cause: .dictation)
        } else if host.speakers, host.speakingOrRinging(tailMs: Self.playbackTailMs) {
            if host.echoExperiment, host.speechSettled(afterMs: EchoExperiment.settleMs) {
                // The echo experiment: listened through, the echo canceller taking Voice Operator out (`macAudio`).
                state.throughEcho = true
            } else if host.echoExperiment {
                state.deaf = .init(why: "the start of Voice Operator's speech on speakers", cause: .speech)
            } else {
                // Without a headset the microphone hears Voice Operator, and would take it for the user.
                state.deaf = .init(why: "Voice Operator speaking on speakers", cause: .speech)
            }
        } else if let playing = clients.values.first(where: { $0.connection.isPlaying(tailMs: Self.playbackTailMs) }) {
            state.deaf = .init(why: "\(playing.name) playing", cause: .sound)
        } else if let ends = macCueEnds, Date().timeIntervalSince(ends) * 1000 < Self.playbackTailMs {
            state.deaf = .init(why: "Voice Operator's cue", cause: .sound)
        }
        return state
    }

    /// The Mac's microphone's cues, played here (2026-12-06): every consumer hears the same
    /// tones, and a consumer that plays them elsewhere asks for them (`cuesToSelf`).
    private func playMacCue(_ cue: HandsFreeEngine.Cue) {
        let effect: SoundEffect
        switch cue {
        case .ready: effect = .handsFreeReady
        case .dictationStart: effect = .handsFreeDictationStart
        case .alwaysListening: effect = .handsFreeAlwaysListening
        case .splitAttention: effect = .handsFreeSplitAttention
        case .error: effect = .captureFailed
        }
        macCueEnds = Date().addingTimeInterval(effect.duration)
        DispatchQueue.main.async { effect.play() }
    }

    /// The Mac's microphone as hands-free hears it: through the echo canceller
    /// while the echo experiment is on and Voice Operator plays on the speakers
    /// the microphone hears; otherwise as it came, the canceller let go.
    private var macEcho: MacEchoPath?

    private func macAudio(_ pcm: [Int16], hostTime: UInt64) -> [Int16] {
        guard host.echoExperiment, host.speakers else {
            macEcho = nil
            return pcm
        }
        let path: MacEchoPath
        if let macEcho { path = macEcho } else {
            path = MacEchoPath()
            macEcho = path
            Log.log("hands-free: the Mac's microphone goes through the echo canceller (echo experiment, \(OutputDevice.summary))")
        }
        // Each reply, and its ring-out, kept whole for the record (`EchoDiagnostics`).
        let ringing = host.speakingOrRinging(tailMs: Self.playbackTailMs)
        if ringing, path.diagnostics == nil { path.diagnostics = EchoDiagnostics() }
        let out = path.process(pcm, hostTime: hostTime)
        if let diagnostics = path.diagnostics, !ringing || diagnostics.full {
            path.diagnostics = nil
            diagnostics.report(health: EchoReference.shared.health, resets: path.resets, output: OutputDevice.formatSummary)
        }
        return out
    }

    private func setMacLook(_ look: HandsFreeLook?) {
        guard look != macLook else { return }
        macLook = look
        macLookOrder += 1
        onMacLook?(look, macLookOrder)
    }

    private func deliverMac(_ outgoing: HandsFreeEngine.Outgoing) {
        guard let owner = mac?.engine.owner else { return }
        if case .cue(let cue) = outgoing.event, outgoing.client == nil, clients[owner]?.cuesToSelf != true {
            playMacCue(cue)
            return
        }
        clients[outgoing.client ?? owner]?.connection.send(Self.wire(outgoing.event))
        if case .state(let phase, let conversation, _, _, _, _) = outgoing.event {
            setBusy("mac", phase == .hearing || phase == .sending)
            switch phase {
            case .off: setMacLook(nil)
            case .listening: setMacLook(conversation ? .conversation : .waiting)
            case .hearing: setMacLook(.hearing)
            case .sending: setMacLook(.sending)
            }
        }
    }

    // MARK: - Streams

    private func startStream(on connection: Connection, _ message: [String: Any]) {
        let client = connection.client
        guard let registered = clients[client] else {
            connection.send(["type": "session-ended", "why": "no_client"])
            return
        }
        let rate = message["sampleRate"] as? Int ?? HandsFreeAudio.sampleRate
        guard (message["codec"] as? String ?? "pcm16") == "pcm16", let resampler = PCM16Resampler(inputRate: rate) else {
            connection.send(["type": "session-ended", "why": "unsupported_audio"])
            return
        }
        // One session per client.
        if mac?.engine.owner == client { stopMac(client, why: "replaced") }
        for other in streams.values where other.client == client { end(other, why: "replaced") }
        let id = UUID().uuidString.lowercased()
        var session: StreamSession?
        // Voice Operator's own phone app streams as Operator: the device's source, no consumer's. Its
        // words go to whichever consumer they are for, Operator's own included, never back to the phone.
        let deviceOwned = client == OperatorAgent.name
        let device = connection.device
        let engine = makeEngine(owner: client, words: registered.words, sessionKey: id) { [weak self] outgoing in
            guard let self, let session else { return }
            if deviceOwned, case .transcript(let text, _, _, _, _, _, _) = outgoing.event, !text.isEmpty {
                UserWhereabouts.shared.here(.phone(device), why: "words on the phone")
            }
            // The owner's on its stream; another consumer's words on its control connection.
            // Cut in over the phone's voice: stopped here at once, whoever it was for.
            if deviceOwned, case .cutIn(let msAgo) = outgoing.event {
                DeviceSpeech.shared.cutIn(device: device, heardUntil: Date().timeIntervalSince1970 * 1000 - Double(msAgo))
            }
            if let target = outgoing.client, target != session.client || deviceOwned {
                self.clients[target]?.connection.send(Self.wire(outgoing.event))
            } else {
                session.connection?.send(Self.wire(outgoing.event))
            }
            if case .state(let phase, _, _, _, _, _) = outgoing.event {
                self.setBusy(id, phase == .hearing || phase == .sending)
            }
        }
        let created = StreamSession(id: id, client: client, device: connection.device, engine: engine, resampler: resampler)
        session = created
        engine.sourceState = { [weak self, weak created] in
            guard let self, let created else { return .init() }
            return self.streamState(created)
        }
        streams[id] = created
        connection.session = created
        created.connection = connection
        connection.send(["type": "session", "source": "stream", "session": id])
        lastHeard[id] = Date()
        Log.log("hands-free: \(client) turned it on, streaming from \(connection.device)")
        let lost = lostAttention.removeValue(forKey: Self.lostKey(client, connection.device))
        let restoring = lost.flatMap { Date().timeIntervalSince($0.at) < Self.restoreWindow ? $0.attention : nil }
        if let restoring {
            Log.log("hands-free: \(connection.device) was lost a moment ago — back to \(restoring.locked ? "locked" : restoring.focus.map { "always listening to \($0)" } ?? "split attention")")
        }
        if deviceOwned {
            let attention = initialAttention(lost: restoring, for: engine)
            UserWhereabouts.shared.here(.phone(device), why: "hands-free on the phone")
            engine.sourceStarted(restoring: attention)
        } else {
            engine.sourceStarted(restoring: restoring)
        }
        sendSetup(created)
    }

    private func resumeStream(on connection: Connection, _ message: [String: Any]) {
        guard let id = message["session"] as? String, let session = streams[id], session.client == connection.client else {
            connection.send(["type": "session-ended", "why": "lost"])
            return
        }
        session.expiry?.cancel()
        session.expiry = nil
        session.connection?.session = nil
        session.connection = connection
        connection.session = session
        let away = session.droppedAt.map { Date().timeIntervalSince($0) * 1000 } ?? 0
        session.droppedAt = nil
        Log.log(String(format: "hands-free: %@ resumed its stream after %.1fs", session.device, away / 1000))
        connection.send(["type": "resumed", "session": id, "at": session.received])
        sendSetup(session)
        session.engine.sourceStarted(reopened: true)
        if away > Self.lateAudioMs, session.engine.phase != .hearing { session.engine.gap() }
        // The phone says how far its audio goes (`head`): until that much is in, what arrives is
        // held audio, replayed, and its cues are not played (older apps say nothing: cues as ever).
        if let head = message["head"] as? Int, head > session.received {
            session.catchUpUntil = head
            session.engine.catchingUp = true
            Log.log(String(format: "hands-free: %@ replaying %.1fs of held audio — its cues not played",
                           session.device, Double(head - session.received) / Double(HandsFreeAudio.sampleRate)))
        } else {
            session.catchUpUntil = nil
            session.engine.catchingUp = false
        }
    }

    private func streamAudio(on connection: Connection, _ message: [String: Any]) {
        guard let session = connection.session, let encoded = message["data"] as? String,
              let bytes = Data(base64Encoded: encoded) else { return }
        let converted = session.resampler.convert(bytes)
        var pcm = Self.samples(converted)
        if let at = message["at"] as? Int {
            if at + pcm.count <= session.received { return }   // already had it
            if at < session.received { pcm.removeFirst(session.received - at) }
            if at > session.received {
                // A hole the client could not fill: what was in it is gone.
                session.engine.gap()
                session.received = at
            }
        }
        session.received += pcm.count
        session.engine.push(pcm)
        if let until = session.catchUpUntil, session.received >= until {
            session.catchUpUntil = nil
            session.engine.catchingUp = false
        }
        if session.received - session.lastAck >= HandsFreeAudio.sampleRate {
            session.lastAck = session.received
            connection.send(["type": "ack", "at": session.received])
        }
    }

    private func streamState(_ session: StreamSession) -> HandsFreeEngine.SourceState {
        var state = HandsFreeEngine.SourceState()
        state.voiceOperatorSpeaking = host.speaking
        let ringing = session.playing
            || (session.playingEndedAt.map { Date().timeIntervalSince($0) * 1000 < Self.playbackTailMs } ?? false)
        if ringing, !session.echoCancelled {
            let speech = session.playing ? session.speech : session.endedOnSpeech
            let speaking = session.playing && session.speech
            if speech, echoExperimentActive(session) {
                // The echo experiment: the phone's own echo cancellation trusted, past the start of each reply.
                if speaking, let started = session.speechStartedAt,
                   Date().timeIntervalSince(started) * 1000 < EchoExperiment.settleMs {
                    state.deaf = .init(why: "the start of \(session.device)'s speech", cause: .speech)
                } else {
                    state.throughEcho = true
                    state.clientSpeaking = speaking
                }
            } else {
                state.deaf = .init(why: "\(session.device) playing", cause: speech ? .speech : .sound)
            }
        } else if session.playing, session.speech {
            state.clientSpeaking = true
        }
        // The phone app's voice is a consumer's (December 8: cut-ins went to the phone app, which
        // ignores them, so Control talked on): whose, for the cut-in to reach it.
        if session.client == OperatorAgent.name, state.clientSpeaking {
            state.speakingClient = DeviceSpeech.shared.speakingClient(device: session.device)
        }
        return state
    }

    /// The stream's connection dropped: keep the session `resumeWindowMs` for
    /// the client to come back to.
    private func suspend(_ session: StreamSession) {
        guard streams[session.id] != nil else { return }
        session.connection = nil
        session.droppedAt = Date()
        session.engine.sourcePaused()
        Log.log("hands-free: \(session.device)'s stream dropped — waiting \(Int(Self.resumeWindowMs / 1000))s for it")
        let expiry = DispatchWorkItem { [weak self, weak session] in
            guard let self, let session, session.connection == nil else { return }
            self.end(session, why: "lost")
        }
        session.expiry = expiry
        queue.asyncAfter(deadline: .now() + .milliseconds(Int(Self.resumeWindowMs)), execute: expiry)
    }

    /// The client turned it off: a dictation under way is finished and its transcript sent before `session-ended`.
    private func stop(_ session: StreamSession) {
        guard streams[session.id] != nil else { return }
        session.engine.stop { [weak self, weak session] in
            guard let self, let session else { return }
            self.end(session, why: "off")
        }
    }

    private static func lostKey(_ client: String, _ device: String) -> String { "\(client)\u{1F}\(device)" }

    private func end(_ session: StreamSession, why: String) {
        guard streams.removeValue(forKey: session.id) != nil else { return }
        // The phone app's hands-free turned off, not lost or replaced: speech for the user back to the Mac.
        if session.client == OperatorAgent.name, why != "lost", why != "replaced",
           UserWhereabouts.shared.place == .phone(session.device) {
            UserWhereabouts.shared.here(.mac, why: "hands-free off on the phone (\(why))")
        }
        let key = Self.lostKey(session.client, session.device)
        if why == "lost" {
            lostAttention[key] = (.init(focus: session.engine.focus, locked: session.engine.locked), Date())
        } else {
            lostAttention[key] = nil
        }
        session.expiry?.cancel()
        session.engine.sourceStopped(final: true)
        session.connection?.send(["type": "session-ended", "why": why])
        session.connection?.session = nil
        setBusy(session.id, false)
        Log.log("hands-free: off on \(session.device) (\(why))")
    }

    // MARK: - Setup: where the sound goes, and the echo experiment

    /// The route or the echo experiment's checkbox changed: tell every
    /// session's client, for its button. From any thread.
    func setupChanged() {
        queue.async { [self] in
            if mac != nil { sendMacSetup() } else { macEcho = nil }
            for session in streams.values { sendSetup(session) }
        }
    }

    /// `off`: the checkbox is off. `standby`: on, but not acting here (a headset, or a route it cannot
    /// tell). `active`: listening through our own voice on this source when it plays.
    private func echoExperimentWord(active: Bool) -> String {
        host.echoExperiment ? (active ? "active" : "standby") : "off"
    }

    private func echoExperimentActive(_ session: StreamSession) -> Bool {
        host.echoExperiment && session.route == .open && session.voiceProcessing
    }

    private func sendMacSetup() {
        guard let mac else { return }
        let route = host.route
        let message: [String: Any] = ["type": "setup", "route": route.rawValue,
                                      "echoExperiment": echoExperimentWord(active: host.speakers)]
        clients[mac.engine.owner]?.connection.send(message)
    }

    private func sendSetup(_ session: StreamSession) {
        session.connection?.send(["type": "setup", "route": session.route?.rawValue ?? NSNull(),
                                  "echoExperiment": echoExperimentWord(active: echoExperimentActive(session))])
    }

    // MARK: - Engines

    private func makeEngine(owner: String, words: [String], sessionKey: String,
                            emit: @escaping (HandsFreeEngine.Outgoing) -> Void) -> HandsFreeEngine {
        let queue = self.queue
        let record = self.record
        var deps = HandsFreeEngine.Deps(
            check: { clip, done in
                let pcm = Self.data(clip)
                let done = Unchecked(done)
                Task {
                    let answer: HandsFreeEngine.CheckAnswer
                    do {
                        let result = try await WakeWordCheck.check(pcm: pcm, sampleRate: HandsFreeAudio.sampleRate,
                                                                   word: words[0], match: .speech)
                        answer = .heard(result.heard)
                        record.write("check", ["heard": result.heard, "elapsedMs": result.elapsedMs, "source": sessionKey],
                                     clip: pcm, label: "check")
                    } catch {
                        answer = .failed("\(error)")
                    }
                    queue.async { done.value(answer) }
                }
            },
            beginDictation: { client, backlog in
                HandsFreeTranscription(client: client, backlog: backlog, queue: queue, record: record)
            },
            after: { ms, block in
                let item = DispatchWorkItem(block: block)
                queue.asyncAfter(deadline: .now() + .milliseconds(Int(ms.rounded())), execute: item)
                return WorkItemTimer(item: item)
            },
            now: { Date().timeIntervalSince1970 * 1000 },
            emit: { [weak self] outgoing in
                // Words that reached a consumer keep hands-free on (`idleLimit`).
                if case .transcript(let text, _, _, _, _, _, _) = outgoing.event, !text.isEmpty { self?.lastHeard[sessionKey] = Date() }
                // Words an agent was sent, for the phone app's transcript (`Conversation`).
                if case .heard(let text, "sent", let client?) = outgoing.event { Conversation.shared.userSaid(text, to: client) }
                emit(outgoing)
            },
            record: { kind, detail in
                var detail = detail
                detail["source"] = sessionKey
                record.write(kind, detail)
            },
            log: { Log.log("hands-free: \($0)") },
            continuousTurn: { [weak self] in self?.miniModel?.stream() },
            isEcho: { RecentSpeech.shared.isEcho($0) })
        var engineRef: HandsFreeEngine?
        deps.focusChanged = { [weak self] focus in
            guard let self, let engine = engineRef else { return }
            self.follow(focus, why: "said on another source", except: engine)
        }
        deps.lockChanged = { [weak self] locked in
            guard let self, let engine = engineRef else { return }
            for other in self.engines where other !== engine { other.setLocked(locked, why: "said on another source") }
            self.onLockChanged?(locked)
        }
        deps.operatorCommanded = { [weak self] command in self?.announce(command) }
        let engine = HandsFreeEngine(owner: owner, words: words, scorer: EnergyScorer(), deps: deps)
        engineRef = engine
        for other in clients.values where other.name != owner { engine.addClient(other.name, words: other.words) }
        // The lock is the user's, as attention is: a source coming on while another is locked starts locked.
        if engines.contains(where: \.locked) { engine.setLocked(true, why: "locked on another source") }
        if let url = SileroVAD.bundledModelURL() {
            do { engine.setScorer(try SileroVAD(modelURL: url)) } catch {
                Log.log("hands-free: speech detector unavailable (\(error)) — using loudness, which hears music as speech")
            }
        } else {
            Log.log("hands-free: no speech detector in the bundle — using loudness, which hears music as speech")
        }
        return engine
    }

    /// The user said "Operator, stop listening": every source off, and (as after idling) clients
    /// don't turn the Mac's microphone back on by themselves. The words just said finish first.
    /// Ctrl+Fn on the Mac: hands-free on its microphone off if it is on, else on — as Voice
    /// Operator's own source, Operator's, like the phone app's: words go to whichever consumer they
    /// are for, and attention starts where it was (`initialAttention`). From any thread.
    func toggleMacByUser() {
        queue.async { [self] in
            if let mac {
                Log.log("hands-free: Ctrl+Fn — off on the Mac")
                stopClient(mac.engine.owner, why: "user", finishing: true)
            } else {
                Log.log("hands-free: Ctrl+Fn — on, on the Mac")
                idleOff = false
                startMac(OperatorAgent.name)
            }
        }
    }

    private func turnOffByUser() {
        queue.asyncAfter(deadline: .now() + 1.5) { [self] in
            Log.log("hands-free: the user turned it off (\"Operator, stop listening\")")
            if let mac {
                idleOff = true
                stopMac(mac.engine.owner, why: "user")
            }
            for session in Array(streams.values) { end(session, why: "user") }
        }
    }

    /// Turn off any hands-free source that has carried nothing to a consumer for `idleLimit`,
    /// unless it is taking words down right now.
    private func dropIdleSessions() {
        let now = Date()
        let busy = busyLock.withLock { busySessions }
        func stale(_ key: String) -> Bool {
            !busy.contains(key) && now.timeIntervalSince(lastHeard[key] ?? now) > Self.idleLimit
        }
        if let mac, stale("mac") {
            Log.log("hands-free: nothing said to anyone for \(Int(Self.idleLimit / 60)) minutes: off on the Mac's microphone")
            idleOff = true
            stopMac(mac.engine.owner, why: "idle")
        }
        for session in Array(streams.values) where stale(session.id) {
            Log.log("hands-free: nothing said to anyone for \(Int(Self.idleLimit / 60)) minutes: off on \(session.device)")
            end(session, why: "idle")
        }
    }

    private func setBusy(_ key: String, _ busy: Bool) {
        let change: (idle: Bool, dictating: (Bool, Int)?) = busyLock.withLock {
            let had = busySessions.contains(key)
            guard had != busy else { return (false, nil) }
            let before = busyCount > 0
            if busy { busySessions.insert(key) } else { busySessions.remove(key) }
            busyCount = busySessions.count
            let now = busyCount > 0
            guard now != before else { return (false, nil) }
            dictatingOrder += 1
            return (!now, (now, dictatingOrder))
        }
        if let (dictating, order) = change.dictating { onDictating?(dictating, order) }
        if change.idle { onIdle?() }
    }

    private final class WorkItemTimer: HandsFreeEngine.Timer {
        let item: DispatchWorkItem
        init(item: DispatchWorkItem) { self.item = item }
        func cancel() { item.cancel() }
    }

    // MARK: - Wire format

    static func wire(_ event: HandsFreeEngine.Event) -> [String: Any] {
        func opt(_ value: Double?) -> Any { value.map { $0 } ?? NSNull() }
        switch event {
        case .state(let phase, let conversation, let checking, let standingAside, let focus, let locked):
            return ["type": "state", "phase": phase.rawValue, "conversation": conversation, "checking": checking,
                    "standingAside": standingAside.map { $0.rawValue as Any } ?? NSNull(),
                    "focus": focus.map { $0 as Any } ?? NSNull(), "locked": locked]
        case .gauge(let g):
            return ["type": "gauge", "quietSince": opt(g.quietSince), "patienceMs": opt(g.patienceMs),
                    "mini": opt(g.mini), "miniPeak": opt(g.miniPeak), "miniThreshold": g.miniThreshold]
        case .cue(let cue):
            var message: [String: Any] = ["type": "cue", "name": cue.rawValue]
            if let haptic = cue.haptic { message["haptic"] = haptic }
            return message
        case .duck(let on):
            return ["type": "duck", "on": on]
        case .notTrigger(let heard, let throughEcho, let echo):
            return ["type": "not-trigger", "heard": heard, "throughEcho": throughEcho, "echo": echo]
        case .heard(let text, let outcome, let client):
            return ["type": "heard", "text": text, "outcome": outcome, "client": client.map { $0 as Any } ?? NSNull()]
        case .cutIn(let msAgo):
            return ["type": "cut-in", "msAgo": msAgo, "at": Date().timeIntervalSince1970 * 1000 - Double(msAgo)]
        case .transcript(let text, let trigger, let body, let interrupted, let reason, let command, let timing):
            var message: [String: Any] = ["type": "transcript", "text": text, "trigger": trigger.map { $0 as Any } ?? NSNull(),
                                          "body": body, "interrupted": interrupted, "reason": reason,
                                          "command": command.map { $0.rawValue as Any } ?? NSNull()]
            if let timing {
                message["startedAt"] = timing.startedAt
                message["words"] = timing.words.map { ["word": $0.word, "startMs": $0.startMs, "endMs": $0.endMs] as [String: Any] }
            }
            return message
        }
    }

    static func samples(_ data: Data) -> [Int16] {
        data.withUnsafeBytes { raw in
            (0..<(raw.count / 2)).map { raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self) }
        }
    }

    static func data(_ samples: [Int16]) -> Data {
        samples.withUnsafeBufferPointer { Data(buffer: $0) }
    }
}

/// A stream session: one client's audio from one device, and its engine.
fileprivate final class StreamSession {
    let id: String
    let client: String
    let device: String
    let engine: HandsFreeEngine
    var connection: Connection?
    let resampler: PCM16Resampler
    /// 16 kHz samples received: the next `audio` should start here.
    var received = 0
    var lastAck = 0
    /// Replaying held audio up to here (the phone's `head` on resuming): cues held till then.
    var catchUpUntil: Int?
    var playing = false
    var speech = false
    var echoCancelled = false
    /// What ended when `playing` last went off was the client's voice: its tail is speech too.
    var endedOnSpeech = false
    var playingEndedAt: Date?
    /// When the client's voice last began to play: the start of a reply, which the echo experiment does not listen to.
    var speechStartedAt: Date?
    /// Where the device's sound goes, and whether its echo cancellation is on (`route`); nil until it says.
    var route: AudioRoute?
    var voiceProcessing = false
    var expiry: DispatchWorkItem?
    var droppedAt: Date?
    init(id: String, client: String, device: String, engine: HandsFreeEngine, resampler: PCM16Resampler) {
        self.id = id
        self.client = client
        self.device = device
        self.engine = engine
        self.resampler = resampler
    }
}

// MARK: - A dictation

/// One hands-free dictation through the user's transcription provider: opened
/// as the trigger word is heard, fed the backlog from the first syllable and
/// then live audio, committed when the engine decides they have finished. Like
/// `RemoteTranscriptionManager`, it shares nothing with `AudioArbiter` but the
/// provider and `TranscriptionLeg`: no paste, no cues, no muting, no
/// interrupting speech — the engine decides what happens to the client's voice.
final class HandsFreeTranscription: HandsFreeEngine.Dictation, @unchecked Sendable {
    static let streamOpenGrace: Duration = .seconds(2)

    private let leg: TranscriptionLeg
    private let queue: DispatchQueue
    private let record: HandsFreeRecord
    private let client: String
    private var pcm = Data()
    private var done = false

    init(client: String, backlog: [Int16], queue: DispatchQueue, record: HandsFreeRecord,
         provider: any TranscriptionProvider = TranscriptionProviders.primary) {
        self.client = client
        self.queue = queue
        self.record = record
        let trace = DictationTrace("hands-free")
        leg = TranscriptionLeg(provider: provider, target: DictationTarget(name: client), trace: trace,
                               logPrefix: "hands-free")
        append(backlog)
    }

    func append(_ samples: [Int16]) {
        guard !done, !samples.isEmpty else { return }
        let data = HandsFreeService.data(samples)
        pcm.append(data)
        leg.append(data)
    }

    func finish(_ completion: @escaping (Result<Transcript, Error>) -> Void) {
        guard !done else { return }
        done = true
        let clip = WAVFile(sampleRate: HandsFreeAudio.sampleRate, samples: pcm).data
        let seconds = Double(pcm.count / 2) / Double(HandsFreeAudio.sampleRate)
        leg.trace.note(String(format: "%.1fs audio", seconds))
        let leg = self.leg, queue = self.queue, record = self.record, client = self.client
        let completion = Unchecked(completion)
        Task {
            do {
                let outcome = try await leg.finish(tail: Data(), openGrace: Self.streamOpenGrace, clip: { clip })
                leg.trace.note("\(outcome.text.count) chars")
                leg.trace.flush()
                record.write("dictation", ["client": client, "text": outcome.text, "seconds": seconds])
                DictationCorpus.shared.record(.init(source: .handsFree, outcome: outcome, seconds: seconds,
                                                    mic: OutputDevice.defaultInputName), keeping: clip)
                queue.async { completion.value(.success(outcome.transcript)) }
            } catch {
                leg.trace.note("failed: \(TranscriptionFailure.message(for: error))")
                leg.trace.flush()
                record.write("dictation", ["client": client, "error": "\(error)", "seconds": seconds])
                queue.async { completion.value(.failure(error)) }
            }
        }
    }

    func cancel() {
        guard !done else { return }
        done = true
        leg.trace.note("cancelled")
        leg.trace.flush()
        leg.cancel()
    }
}

/// A value handed across to the service's queue, where it is used: the
/// engine's callbacks are confined to that queue, not `Sendable`.
struct Unchecked<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

// MARK: - A connection

/// Where a control client's messages go, and whether it is playing sound of
/// its own on the Mac: a socket `Connection`.
/// Called on the service's queue.
protocol HandsFreeClientLink: AnyObject {
    func send(_ message: [String: Any])
    func isPlaying(tailMs: Double) -> Bool
}

/// One client connection: newline-delimited JSON both ways. Confined to the
/// service's queue.
fileprivate final class Connection: HandsFreeClientLink, @unchecked Sendable {
    enum Role { case control, stream, speaker }

    let nw: NWConnection
    let queue: DispatchQueue
    var role: Role?
    var client = ""
    var device = ""
    /// The control connection's own sound playing on the Mac.
    var playing = false
    var playingEndedAt: Date?
    /// A stream connection's session.
    weak var session: StreamSession?
    /// A speaker connection's device, as `DeviceSpeech` knows it.
    var speaker: Int?
    var onMessage: (([String: Any]) -> Void)?
    var onClose: (() -> Void)?
    /// Said the token, or needs none: a Unix-socket connection is this user's own; the phone
    /// app's, over Tailscale, starts false (`PhoneLink`).
    var authenticated = true
    private var buffer = Data()
    private var closed = false

    init(_ nw: NWConnection, queue: DispatchQueue) {
        self.nw = nw
        self.queue = queue
    }

    func start() {
        nw.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.finish()
            default: break
            }
        }
        nw.start(queue: queue)
        receive()
    }

    func isPlaying(tailMs: Double) -> Bool {
        playing || (playingEndedAt.map { Date().timeIntervalSince($0) * 1000 < tailMs } ?? false)
    }

    func send(_ message: [String: Any]) {
        guard !closed, var data = try? JSONSerialization.data(withJSONObject: message) else { return }
        data.append(0x0A)
        nw.send(content: data, completion: .contentProcessed { [weak self] error in
            if error != nil { self?.close() }
        })
    }

    func close() {
        nw.cancel()
        finish()
    }

    private func finish() {
        guard !closed else { return }
        closed = true
        onClose?()
    }

    private func receive() {
        nw.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] chunk, _, complete, error in
            guard let self else { return }
            if let chunk { self.buffer.append(chunk) }
            while let newline = self.buffer.firstIndex(of: 0x0A) {
                let line = self.buffer[self.buffer.startIndex..<newline]
                self.buffer.removeSubrange(self.buffer.startIndex...newline)
                guard !line.isEmpty else { continue }
                if let message = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] {
                    self.onMessage?(message)
                } else {
                    self.send(["type": "error", "error": "bad_json"])
                }
            }
            if self.buffer.count > 4 << 20 {
                self.send(["type": "error", "error": "line_too_long"])
                self.close()
                return
            }
            if complete || error != nil { self.close(); return }
            self.receive()
        }
    }
}
