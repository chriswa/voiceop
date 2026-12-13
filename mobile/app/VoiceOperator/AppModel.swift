import AVFoundation
import Foundation
import Network
import UIKit
import VoiceOperatorAudio
import VoiceOperatorHandsFree

/**
 * Voice Operator on the phone: the microphone, hands-free and speech for the
 * user, straight to Voice Operator on the Mac (2026-12-07). Two connections,
 * each Voice Operator's hands-free protocol over Tailscale:
 *
 * - the **stream**, hands-free's audio, as Voice Operator's own source
 *   (client `operator`): what is heard goes to whichever agent it is for;
 * - the **speaker**, speech for the user while they are on the phone
 *   (client `voiceoperator`), which also keeps the app awake in the background
 *   (`SpeakerSession` holds the engine up) — and answers `info`, for the
 *   screen's agents and phrases.
 *
 * Main actor only; `shared` because the Siri intent and the URL handler reach it.
 */
@MainActor
final class AppModel: ObservableObject, VoiceAudioEngineHost {
    static let shared = AppModel()

    struct Agent: Identifiable, Equatable {
        var id: String { client }
        let client: String
        let name: String
        let words: [String]
        let description: String?
    }

    /// One thing hands-free heard on this phone and what became of it (Voice Operator's `heard`).
    struct Heard: Identifiable, Codable, Equatable {
        var id: Date { at }
        let at: Date
        let text: String
        /// `sent`, `command`, `ignored`, `echo`, `locked`.
        let outcome: String
        /// The agent it went to (`sent`, `locked`), or the command's name (`command`).
        let client: String?
    }

    /// One message between the user and an agent (Voice Operator's `Conversation`).
    struct ConversationEntry: Identifiable, Equatable {
        var id: String { "\(at)-\(from)" }
        /// Milliseconds since 1970.
        let at: Double
        let from: String
        let to: String
        let text: String
        let unheard: Bool
        var fromUser: Bool { from == "user" }
        var date: Date { Date(timeIntervalSince1970: at / 1000) }

        init?(_ o: [String: Any]) {
            guard let at = (o["at"] as? NSNumber)?.doubleValue, let from = o["from"] as? String,
                  let to = o["to"] as? String, let text = o["text"] as? String else { return nil }
            self.at = at; self.from = from; self.to = to; self.text = text
            unheard = o["unheard"] as? Bool ?? false
        }
    }

    struct Phrase: Identifiable, Equatable {
        var id: String { say }
        let say: String
        /// `control` (attention and quiet) or `operator`.
        let group: String
    }

    @Published private(set) var mac: PairedMac?
    @Published private(set) var streamConnected = false
    @Published private(set) var speakerConnected = false
    @Published private(set) var handsFreeOn = false
    /// Voice Operator's hands-free phase on this stream: off, listening, hearing, sending.
    @Published private(set) var phase = "off"
    @Published private(set) var focus: String?
    @Published private(set) var locked = false
    /// Voice Operator's speaker: off, speech for the user is refused ("Operator, stop talking").
    @Published private(set) var speakerOn = true
    @Published private(set) var agents: [Agent] = []
    @Published private(set) var phrases: [Phrase] = []
    /// What passed between the user and the agents, oldest first: the transcript page.
    @Published private(set) var conversation: [ConversationEntry] = []
    @Published private(set) var userPlace = ""
    @Published private(set) var lastDictation: String? = LastDictation.text
    /// The last ten things heard here, newest first, everything included: a raw history.
    @Published private(set) var heardHistory: [Heard] = AppModel.loadHistory()
    /// Why hands-free is not listening just now, while on: `speech` (our voice playing where the
    /// microphone hears it), `sound`, `dictation`; nil while it listens.
    @Published private(set) var standingAside: String?
    /// Where this phone's sound goes, as iOS says: `BluetoothHFP`/`BluetoothA2DPOutput` (AirPods),
    /// `Speaker`, `Receiver` (the earpiece), `Headphones`, …; nil until the engine says.
    @Published private(set) var outputType: String?
    /// The microphone is running but hears only zeros (AirPods whose microphone is elsewhere).
    @Published private(set) var silentInput = false
    /// Speech is being checked for a name (Voice Operator's `checking`).
    @Published private(set) var checking = false
    /// An agent's voice is playing on this phone.
    @Published private(set) var speaking = false
    /// Whose voice is about to play, or playing, here (Voice Operator's `speaking`).
    @Published private(set) var speakingClient: String?
    /// The microphone is running and delivering (the engine's `running`).
    @Published private(set) var micRunning = false

    /// Hands-free is on but not listening yet: the microphone still being negotiated (AirPods take
    /// seconds), the Mac not yet answering, or the stream reconnecting.
    var handsFreeStarting: Bool {
        handsFreeOn && (!micRunning || !streamConnected || !["listening", "hearing", "sending"].contains(phase))
    }
    /// A newer build staged on the Mac (`PhoneUpdate` there), installed when the user asks.
    @Published private(set) var updateVersion: String?
    /// Asked for it: the Mac is installing, which closes this app.
    @Published private(set) var updating = false
    @Published private(set) var updateError: String?
    /// This build's stamp (install.sh's `CURRENT_PROJECT_VERSION`).
    let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"

    let engine = VoiceAudioEngine(badStateDefaultsKey: "voiceoperator.badState")
    private let handsFree: HandsFreeSession
    private let speaker: SpeakerSession
    private let streamLink = MacLink(label: "stream")
    private let speakerLink = MacLink(label: "speaker")
    let record = EventRecord()
    private let volume = SystemVolume()
    /// Out of reach of the Mac too long: new words are not kept, and the alarm says so (`admit`).
    private var offlineGate = OfflineGate()
    private var alarmPacer = AlarmPacer()
    /// Real words in a phrase said out of reach, by on-device recognition: the alarm's trigger.
    private let offlineWords = OfflineWords()
    /// Recognition unavailable, recorded once per hands-free session.
    private var offlineWordsFallbackNoted = false
    /// When hands-free last came on: the Mac counts as heard from then until it is.
    private var handsFreeOnAt = Date()
    /// The name Voice Operator knows this phone by, for its speech and its stream alike.
    let deviceName = UIDevice.current.name
    private var infoTimer: Timer?
    /// Siri turned hands-free on: Operator says "Listening." once it is (`announceListening`).
    private var listeningAnnouncedFor: Date?
    /// The "linkLost" cue played, so "linkBack" follows when the Mac is reached again.
    private var linkLostCued = false
    /// When the Mac said it is restarting: the drop that follows has its own cue already.
    private var macRestartingAt: Date?
    /// Twice a second while hands-free is on: the link's acks (`watchLink`).
    private var linkWatch: Timer?

    private init() {
        handsFree = HandsFreeSession(engine: engine)
        speaker = SpeakerSession(engine: engine, client: "voiceoperator", device: UIDevice.current.name)
        engine.host = self

        streamLink.log = { [record] in record.log($0) }
        speakerLink.log = { [record] in record.log($0) }
        // The record goes to the Mac too (~/Library/Logs/VoiceOperator-phone.jsonl), so a morning can be
        // pieced together there with the phone out of reach; what was written while away goes on reconnecting.
        record.forward = { [weak self] in self?.sendRecord() }
        handsFree.sendLine = { [weak self] in self?.streamLink.send($0) }
        handsFree.onRawEvent = { [weak self] in self?.handsFreeLine($0) }
        offlineWords.onWords = { [weak self] in self?.offlineHeard($0) }
        handsFree.admitAudio = { [weak self] pcm in
            MainActor.assumeIsolated { self?.admit(pcm) ?? true }
        }
        streamLink.onOpen = { [weak self] in
            self?.streamConnected = true
            self?.handsFree.transportOpened()
        }
        streamLink.onClose = { [weak self] in
            self?.streamConnected = false
            self?.handsFree.transportClosed()
        }
        streamLink.onLine = { [weak self] in self?.handsFree.receive(line: $0) }

        speaker.sendLine = { [weak self] in self?.speakerLink.send($0) }
        speakerLink.onOpen = { [weak self] in
            self?.speakerConnected = true
            self?.sendRecord()
            self?.speaker.transportOpened()
            self?.askInfo()
            self?.reportBattery()
            self?.reportVolume(id: nil)
            self?.speakerLink.send(MacLink.json(["type": "conversation"]))
        }
        speakerLink.onClose = { [weak self] in
            self?.speakerConnected = false
            self?.speaker.transportClosed()
        }
        speakerLink.onLine = { [weak self] line in
            if line.contains("\"type\":\"conversation\"") || line.contains("\"type\":\"conversation-entry\"") {
                self?.conversationLine(line)
            } else if line.contains("\"type\":\"info\"") {
                self?.info(line)
            } else if line.contains("\"type\":\"pending-tone\"") {
                self?.pendingTone(line)
            } else if line.contains("\"type\":\"speaking\"") {
                self?.speakingFor(line)
            } else if line.contains("\"type\":\"speaker\"") {
                self?.speakerOn = !line.contains("\"on\":false")
            } else if line.contains("\"type\":\"get-volume\"") || line.contains("\"type\":\"set-volume\"") {
                self?.volumeAsked(line)
            } else if line.contains("\"type\":\"install-") {
                self?.installAnswer(line)
            } else {
                self?.speaker.receive(line: line)
            }
        }

        tailnets.onActiveChange = { [weak self] in self?.networkChanged() }
        mac = currentMac()
        if let mac { connect(mac) }
        var launch: [String: Any] = ["paired": mac != nil, "device": deviceName, "version": appVersion,
                                     "background": UIApplication.shared.applicationState == .background]
        launch.merge(RunState.previous()) { a, _ in a }
        record.write("launch", launch)
        RunState.began()
        Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { RunState.alive(handsFree: self?.handsFreeOn ?? false) }
        }
        // Opened again by the Mac after an update the user asked for: hands-free back on if it was.
        if UserDefaults.standard.bool(forKey: "resumeHandsFreeAfterUpdate") {
            UserDefaults.standard.removeObject(forKey: "resumeHandsFreeAfterUpdate")
            if mac != nil { setHandsFree(true, why: "back after an update") }
        }
        observeApp()
    }

    // MARK: - Pairing

    /// `voiceoperator://pair?…` from the Mac's menu, or `voiceoperator://hands-free` from another app.
    func open(_ url: URL) {
        if let paired = PairedMac(url: url) {
            // Paired on the network in use: a tailnet the app joined keeps its own Mac.
            if var profile = tailnets.active {
                profile.mac = paired
                tailnets.save(profile)
                return
            }
            paired.save()
            mac = paired
            record.write("paired", ["host": paired.host, "name": paired.name])
            connect(paired)
            return
        }
        if url.scheme == "voiceoperator", url.host == "hands-free" {
            setHandsFree(true, why: "asked by another app")
        }
    }

    func unpair() {
        setHandsFree(false, why: "unpaired")
        streamLink.disconnect()
        speakerLink.disconnect()
        if var profile = tailnets.active {
            profile.mac = nil
            tailnets.save(profile)
        } else {
            PairedMac.forget()
        }
        mac = nil
        agents = []
        phrases = []
    }

    private func connect(_ mac: PairedMac) {
        // On a tailnet the app joined itself, through its node's proxy, once the node is up.
        if let profile = tailnets.active {
            startNode(profile)
            guard let proxy else { return }
            streamLink.connect(to: mac, proxy: proxy)
            speakerLink.connect(to: mac, proxy: proxy)
            return
        }
        streamLink.connect(to: mac)
        speakerLink.connect(to: mac)
    }

    // MARK: - Which network

    let tailnets = TailnetStore.shared
    /// The active tailnet's node, and its proxy once it runs; nil on the phone's own network.
    private var node: TailnetNode?
    private var proxy: ProxyConfiguration?
    private var proxyPort: UInt16?

    /// The Mac on the network in use: the active tailnet's, or the one paired over the phone's own.
    private func currentMac() -> PairedMac? {
        if let profile = tailnets.active { return profile.mac }
        return PairedMac.load()
    }

    /// Another tailnet chosen, or the active one changed: off the old one, onto the new. Hands-free
    /// goes off: its session was with the old Mac.
    private func networkChanged() {
        let next = currentMac()
        let profile = tailnets.active
        let keepNode = profile.map { p in node.map { $0.profile.sameNode(as: p) } ?? false } ?? false
        record.write("network", ["tailnet": profile?.displayName ?? "phone", "control": profile?.controlHost ?? NSNull(),
                                 "mac": next?.name ?? NSNull(), "keepNode": keepNode])
        if next != mac || !keepNode {
            setHandsFree(false, why: "network changed")
            streamLink.disconnect()
            speakerLink.disconnect()
            agents = []
            phrases = []
            conversation = []
        }
        if !keepNode { stopNode() }
        mac = next
        if let next { connect(next) }
    }

    private func startNode(_ profile: TailnetProfile) {
        guard node == nil else { return }
        let started = TailnetNode(profile: profile)
        node = started
        tailnets.status = "Starting…"
        started.onState = { [weak self, weak started] state in
            MainActor.assumeIsolated {
                guard let self, let started, self.node === started else { return }
                self.nodeState(state)
            }
        }
        record.write("tailnet-node", ["state": "starting", "tailnet": profile.displayName])
        started.start()
    }

    private func stopNode() {
        node?.stop()
        node = nil
        proxy = nil
        proxyPort = nil
        tailnets.status = ""
        tailnets.signInURL = nil
    }

    private func nodeState(_ state: TailnetNode.State) {
        switch state {
        case .starting:
            tailnets.status = "Starting…"
        case .needsLogin(let url):
            tailnets.status = "Waiting for you to sign in"
            tailnets.signInURL = url
            record.write("tailnet-node", ["state": "needs-login"])
        case .running(let port, let password):
            tailnets.status = "Joined"
            tailnets.signInURL = nil
            proxyPort = port
            proxy = TailnetNode.proxyConfiguration(port: port, password: password)
            record.write("tailnet-node", ["state": "running", "port": Int(port)])
            if let mac { connect(mac) }
        case .failed(let why):
            tailnets.status = "Failed: \(why)"
            record.write("tailnet-node", ["state": "failed", "why": why])
        }
    }

    /// iOS can take a suspended app's listening socket: a node whose proxy no longer answers is
    /// started again (as Spaceterm's app does).
    private func checkNode() {
        guard let profile = tailnets.active, let port = proxyPort, !TailnetNode.proxyAnswers(port: port) else { return }
        record.write("tailnet-proxy-lost", ["port": Int(port)])
        streamLink.disconnect()
        speakerLink.disconnect()
        stopNode()
        startNode(profile)
    }

    // MARK: - Hands-free

    func setHandsFree(_ on: Bool, why: String) {
        guard on != handsFreeOn else { return }
        handsFreeOn = on
        let session = AVAudioSession.sharedInstance()
        record.write("hands-free", ["on": on, "why": why, "route": VoiceAudioEngine.describeRoute(session.currentRoute),
                                    "otherAudioPlaying": session.isOtherAudioPlaying])
        // Speech plays here only while hands-free is on (the Mac sends it back to itself when it goes
        // off), so the speaker — which also keeps the app awake in the background — follows it.
        if on {
            handsFreeOnAt = Date()
            offlineGate = OfflineGate()
            alarmPacer = AlarmPacer()
            offlineWordsFallbackNoted = false
            offlineWords.end()
            // Asked for permission only in front, where iOS can show its prompt.
            offlineWords.prepare(askIfNeeded: UIApplication.shared.applicationState == .active)
            linkLostCued = false
            speaker.start()
            handsFree.start(client: "operator", device: deviceName)
            linkWatch?.invalidate()
            linkWatch = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.watchLink() }
            }
        } else {
            handsFree.stop()
            speaker.stop()
            linkWatch?.invalidate()
            linkWatch = nil
        }
    }

    /// The lock button: "Operator, lock" without the words. Only ever locks; the big button (hands-free
    /// off, then on) is the way out of it.
    func lock() {
        guard handsFreeOn, !locked else { return }
        record.write("lock-button", [:])
        speakerLink.send(MacLink.json(["type": "lock"]))
    }

    /// "Hey Siri, Voice Operator" turned hands-free on: once the microphone is up and Voice Operator
    /// is listening, Operator says "Listening." (spoken on the Mac's side, like all its speech).
    func announceListeningWhenReady() {
        listeningAnnouncedFor = Date()
        announceListeningIfReady()
    }

    private func announceListeningIfReady() {
        guard let asked = listeningAnnouncedFor else { return }
        // Off again, or never got going in a minute: nothing to say.
        guard handsFreeOn, Date().timeIntervalSince(asked) < 60 else { listeningAnnouncedFor = nil; return }
        guard !handsFreeStarting, speakerConnected else { return }
        listeningAnnouncedFor = nil
        record.write("listening-announced", [:])
        speakerLink.send(MacLink.json(["type": "operator-say", "what": "listening"]))
    }

    /// Voice Operator acks every second of audio; none for 2.5 s and the link is dead, whatever TCP
    /// thinks — noticed in a few seconds, not tens (December 8). Both links go: the network under
    /// them is the same. The audio is kept and sent again on the resume, so nothing is lost.
    private func watchLink() {
        guard handsFreeOn else { return }
        linkCue()
        guard streamConnected else { return }
        let behind = handsFree.unackedSeconds
        guard behind > 2.5 else { return }
        record.write("link-dead", ["unackedSeconds": behind])
        streamLink.reconnect(why: String(format: "no ack for %.1fs of audio", behind))
        speakerLink.reconnect(why: "the stream's link is dead")
    }

    /// Whether a captured chunk goes to the Mac (`OfflineGate`): everything while it answers, or has
    /// within ten seconds, and the words the link dropped under, for minutes; not new words after
    /// that — the alarm sounds instead, so the user stops talking to no one (December 10).
    private func admit(_ pcm: Data) -> Bool {
        guard handsFreeOn else { return true }
        let contact = [handsFree.lastContact, handsFreeOnAt].compactMap { $0 }.max()
        switch offlineGate.admit(pcm, now: Date(), lastContact: contact) {
        case .keep:
            endOfflinePhrase()
            return true
        case .drop(let unkept):
            guard unkept else {
                endOfflinePhrase()
                return false
            }
            // A phrase begun out of reach: the alarm once on-device recognition hears real words in
            // it (`offlineHeard`); without recognition, on loudness alone, as before.
            if let why = offlineWords.unavailable {
                if !offlineWordsFallbackNoted {
                    offlineWordsFallbackNoted = true
                    record.write("offline-words", ["unavailable": why])
                }
                soundOfflineAlarm(words: nil)
            } else {
                offlineWords.feed(pcm)
            }
            return false
        }
    }

    /// What on-device recognition has heard of a phrase said out of reach, so far.
    private func offlineHeard(_ text: String) {
        record.write("offline-words", ["heard": text])
        guard OfflineWords.hasWords(text) else { return }
        soundOfflineAlarm(words: text)
    }

    private func soundOfflineAlarm(words: String?) {
        guard alarmPacer.sound(now: Date()) else { return }
        let contact = [handsFree.lastContact, handsFreeOnAt].compactMap { $0 }.max()
        let away = contact.map { Date().timeIntervalSince($0) } ?? -1
        var detail: [String: Any] = ["awaySeconds": away.rounded()]
        detail["words"] = words ?? NSNull()
        record.write("offline-alarm", detail)
        Cues.play("offlineAlarm", on: engine)
    }

    private func endOfflinePhrase() {
        guard offlineWords.running else { return }
        offlineWords.end()
    }

    /// The Mac out of reach for `linkLostAfter` while hands-free is on: "linkLost", once; and
    /// "linkBack" when it answers again, only after that. Not on every drop and reconnect (December
    /// 11: they were disruptive, and once cycled on and off without end); reach is the Mac's
    /// answers (`HandsFreeSession.lastContact`), not whether a socket is open. Twice a second, from
    /// `watchLink`. A drop the Mac announced as a restart has its own cue.
    private func linkCue() {
        let contact = [handsFree.lastContact, handsFreeOnAt].compactMap { $0 }.max() ?? handsFreeOnAt
        let away = Date().timeIntervalSince(contact)
        if linkLostCued {
            guard away < OfflineGate.contactSeconds else { return }
            linkLostCued = false
            record.write("link-cue", ["up": true])
            Cues.play("linkBack", on: engine)
            return
        }
        guard away >= Self.linkLostAfter else { return }
        if let at = macRestartingAt, Date().timeIntervalSince(at) < 60 { return }
        linkLostCued = true
        record.write("link-cue", ["up": false, "awaySeconds": away.rounded()])
        Cues.play("linkLost", on: engine)
    }

    /// How long the Mac is out of reach before "linkLost" plays.
    static let linkLostAfter: TimeInterval = 30

    /// Every line Voice Operator sends on the stream, as it sent it.
    private func handsFreeLine(_ line: String) {
        guard let data = line.data(using: .utf8),
              let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = message["type"] as? String else { return }
        switch type {
        case "state":
            phase = message["phase"] as? String ?? phase
            applySonar()
            focus = message["focus"] as? String
            locked = message["locked"] as? Bool ?? false
            standingAside = message["standingAside"] as? String
            checking = message["checking"] as? Bool ?? false
            askInfo()
            announceListeningIfReady()
        case "cue":
            if let name = message["name"] as? String {
                if name == "restarting" { macRestartingAt = Date() }
                Cues.play(name, on: engine)
            }
        case "heard":
            if let text = message["text"] as? String {
                let entry = Heard(at: Date(), text: text, outcome: message["outcome"] as? String ?? "?",
                                  client: message["client"] as? String)
                heardHistory = Array(([entry] + heardHistory).prefix(10))
                if let data = try? JSONEncoder().encode(heardHistory) { UserDefaults.standard.set(data, forKey: "heardHistory") }
            }
        case "dictation-kept":
            if let text = message["text"] as? String { keep(text) }
        case "session-ended":
            let why = message["why"] as? String ?? "?"
            record.write("hands-free-ended", ["why": why])
            phase = "off"
            // Off at the Mac's word — "Operator, turn off hands-free", idle, or Ctrl+Fn taking it to the
            // Mac's microphone (`replaced`): the switch follows.
            if handsFreeOn { handsFreeOn = false; handsFree.stop(); speaker.stop() }
        default:
            break
        }
    }

    private static func loadHistory() -> [Heard] {
        guard let data = UserDefaults.standard.data(forKey: "heardHistory") else { return [] }
        return (try? JSONDecoder().decode([Heard].self, from: data)) ?? []
    }

    private var speakingWatch: Timer?

    /// Speech is on its way for `client`: watched a few times a second (the engine says its state only
    /// every two seconds), so the caption says whose voice it is from its first word and stops with its last.
    private func speakingFor(_ line: String) {
        guard let data = line.data(using: .utf8),
              let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        speakingClient = message["client"] as? String
        speakingWatch?.invalidate()
        let began = Date()
        var heard = false
        speakingWatch = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                let playing = self.engine.playback.speech && self.engine.playback.on
                if playing != self.speaking { self.speaking = playing }
                if playing { heard = true }
                // Done once it has played and stopped; given up on if nothing played within a minute.
                if (heard && !playing) || Date().timeIntervalSince(began) > 60 {
                    timer.invalidate()
                    self.speakingWatch = nil
                    self.speaking = false
                    self.speakingClient = nil
                }
            }
        }
    }

    // MARK: - Updates

    /// Whether the update can go now: not while words are being taken down or sent.
    var canUpdateNow: Bool { phase != "hearing" && phase != "sending" }

    /// The user tapped Install: the Mac installs the staged build, which closes this app, and opens
    /// it again; hands-free comes back on if it was.
    func requestUpdate() {
        guard updateVersion != nil, canUpdateNow, !updating else { return }
        updating = true
        updateError = nil
        UserDefaults.standard.set(handsFreeOn, forKey: "resumeHandsFreeAfterUpdate")
        record.write("update-requested", ["from": appVersion, "to": updateVersion ?? "?"])
        speakerLink.send(MacLink.json(["type": "install-update"]))
    }

    func dismissUpdateError() {
        updating = false
        updateError = nil
        UserDefaults.standard.removeObject(forKey: "resumeHandsFreeAfterUpdate")
    }

    private func installAnswer(_ line: String) {
        guard let data = line.data(using: .utf8),
              let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        if message["type"] as? String == "install-failed" {
            updateError = message["detail"] as? String ?? "The install failed."
            record.write("update-failed", ["detail": updateError ?? ""])
        }
    }

    // MARK: - An agent thinking

    private var sonarBackstop: DispatchWorkItem?
    private var sonarStart: DispatchWorkItem?

    /// `{"type":"pending-tone","on":…}`: an agent is working on an answer for the user here — Spaceterm's
    /// sonar while Control thinks — looped by the engine until told to stop, or a minute at most.
    /// An agent is thinking: the sonar is asked for (`pending-tone`).
    private var sonarWanted = false
    private var sonarPlaying = false

    /// The sonar plays while it is asked for and the user is not dictating: never over their words
    /// (December 8: it pinged through a dictation, an agent thinking while they spoke). It comes
    /// back when they finish, if the agent is still thinking.
    private func applySonar() {
        let play = sonarWanted && !Self.dictating(phase)
        guard play != sonarPlaying else { return }
        sonarPlaying = play
        Cues.sonar(play, on: engine)
    }

    /// Words being taken down, or sent: the user's turn.
    static func dictating(_ phase: String) -> Bool { phase == "hearing" || phase == "sending" }

    private func pendingTone(_ line: String) {
        guard let data = line.data(using: .utf8),
              let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        let on = message["on"] as? Bool ?? false
        sonarBackstop?.cancel()
        sonarBackstop = nil
        sonarStart?.cancel()
        sonarStart = nil
        record.write("pending-tone", ["on": on])
        guard on else {
            sonarWanted = false
            applySonar()
            return
        }
        // After a moment, as Spaceterm's sonar waits before its first ping: a quick answer needs none,
        // and the cue for the words just taken down (which would stop it) has played by then. The
        // engine drops it if speech has started meanwhile.
        let start = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.sonarWanted = true; self?.applySonar() }
        }
        sonarStart = start
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: start)
        let backstop = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.sonarWanted = false; self?.applySonar() }
        }
        sonarBackstop = backstop
        DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: backstop)
    }

    // MARK: - "Operator, dictate …"

    /// Kept for the copy button (iOS lets no app set the clipboard from the background), and
    /// copied at once when the app is in front.
    private func keep(_ text: String) {
        LastDictation.text = text
        lastDictation = text
        Cues.play("dictationKept", on: engine)
        if UIApplication.shared.applicationState == .active { UIPasteboard.general.string = text }
        record.write("dictation-kept", ["chars": text.count])
    }

    /// Gone from the screen until the next one.
    func clearLastDictation() {
        LastDictation.text = nil
        lastDictation = nil
        record.write("dictation-cleared", [:])
    }

    func copyLastDictation() {
        guard let text = LastDictation.text else { return }
        UIPasteboard.general.string = text
        Cues.play("dictationCopied", on: engine)
    }

    // MARK: - What the screen lists

    private func askInfo() {
        speakerLink.send(MacLink.json(["type": "info", "version": appVersion]))
    }

    private func info(_ line: String) {
        guard let data = line.data(using: .utf8),
              let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        agents = (message["agents"] as? [[String: Any]] ?? []).compactMap { a in
            // Operator is built in: its phrases are listed on their own.
            guard let client = a["client"] as? String, client != "operator" else { return nil }
            return Agent(client: client, name: a["name"] as? String ?? client, words: a["words"] as? [String] ?? [],
                         description: a["description"] as? String)
        }
        phrases = (message["phrases"] as? [[String: String]] ?? []).compactMap { p in
            guard let say = p["say"] else { return nil }
            return Phrase(say: say, group: p["group"] ?? "control")
        }
        if let attention = message["attention"] as? [String: Any] {
            if !handsFreeOn {
                focus = attention["focus"] as? String
                locked = attention["locked"] as? Bool ?? false
            }
            speakerOn = attention["speaker"] as? Bool ?? true
        }
        if let user = message["user"] as? [String: Any] { userPlace = user["place"] as? String ?? "" }
        updateVersion = (message["update"] as? [String: Any])?["version"] as? String
    }

    /// The agent's spoken name for a client: "Control" for spaceterm.
    func name(of client: String?) -> String? {
        guard let client else { return nil }
        if client == "operator" { return "Operator" }
        return agents.first { $0.client == client }?.name ?? client.capitalized
    }

    // MARK: - The battery, for "Operator, power"

    private func reportBattery() {
        let device = UIDevice.current
        // Read only with monitoring on, or it is -1 (unknown).
        device.isBatteryMonitoringEnabled = true
        record.write("battery", ["level": Double(device.batteryLevel), "state": device.batteryState.rawValue])
        guard device.batteryLevel >= 0 else { return }
        let charging = device.batteryState == .charging || device.batteryState == .full
        speakerLink.send(MacLink.json(["type": "battery", "level": Double(device.batteryLevel), "charging": charging]))
    }

    // MARK: - The record, to the Mac

    private func sendRecord() {
        guard speakerConnected else { return }
        let (lines, end) = record.unsent()
        guard !lines.isEmpty else { return }
        for line in lines { speakerLink.send(#"{"type":"phone-event","event":"# + line + "}") }
        record.markSent(end)
    }

    // MARK: - The transcript

    /// `conversation` (the latest, all at once) or `conversation-entry` (one more, as it happens).
    private func conversationLine(_ line: String) {
        guard let data = line.data(using: .utf8),
              let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        if message["type"] as? String == "conversation" {
            conversation = (message["entries"] as? [[String: Any]] ?? []).compactMap(ConversationEntry.init)
        } else if let entry = ConversationEntry(message), !conversation.contains(where: { $0.id == entry.id }) {
            conversation = Array((conversation + [entry]).suffix(500))
        }
    }

    // MARK: - The system volume, for "Operator, volume …"

    /// `{"type":"volume","level":0.5}` to the Mac; with `id`, the answer to its `get-volume`/`set-volume`.
    private func reportVolume(id: String?) {
        let level = volume.level
        var detail: [String: Any] = ["level": Double(level)]
        if let slider = volume.sliderLevel { detail["slider"] = Double(slider) }
        if let id { detail["id"] = id }
        record.write("volume", detail)
        var message: [String: Any] = ["type": "volume", "level": Double(level)]
        if let id { message["id"] = id }
        speakerLink.send(MacLink.json(message))
    }

    /// The Mac's `get-volume` or `set-volume` (`level` 0…1): answered with the level iOS then says —
    /// after a moment, for a change, so it has taken.
    private func volumeAsked(_ line: String) {
        guard let data = line.data(using: .utf8),
              let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        let id = message["id"] as? String
        guard message["type"] as? String == "set-volume", let level = (message["level"] as? NSNumber)?.floatValue else {
            reportVolume(id: id)
            return
        }
        let from = volume.level
        let asked = volume.set(max(0, min(1, level)))
        record.write("volume-set", ["from": Double(from), "to": Double(level), "slider": asked,
                                    "active": UIApplication.shared.applicationState == .active])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            MainActor.assumeIsolated { self?.reportVolume(id: id) }
        }
    }

    // MARK: - The app coming and going

    private func observeApp() {
        let center = NotificationCenter.default
        volume.onChange = { [weak self] _ in self?.reportVolume(id: nil) }
        volume.start()
        UIDevice.current.isBatteryMonitoringEnabled = true
        for name in [UIDevice.batteryLevelDidChangeNotification, UIDevice.batteryStateDidChangeNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.reportBattery() }
            }
        }
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.record.write("app-active", [:])
                self.checkNode()
                if self.handsFreeOn, self.offlineWords.unavailable != nil { self.offlineWords.prepare(askIfNeeded: true) }
                self.volume.mount()
                self.streamLink.nudge()
                self.speakerLink.nudge()
                self.askInfo()
                self.infoTimer?.invalidate()
                self.infoTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.askInfo() }
                }
            }
        }
        // Everything the phone does with the app, for piecing a morning back together (December 10).
        let states: [(NSNotification.Name, String)] = [
            (UIApplication.willResignActiveNotification, "app-inactive"),
            (UIApplication.willTerminateNotification, "app-terminate"),
            (UIApplication.protectedDataWillBecomeUnavailableNotification, "screen-locked"),
            (UIApplication.protectedDataDidBecomeAvailableNotification, "screen-unlocked"),
            (UIApplication.didReceiveMemoryWarningNotification, "memory-warning"),
        ]
        for (name, kind) in states {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.record.write(kind, [:])
                    if kind == "app-terminate" { RunState.ended("terminated") }
                }
            }
        }
                center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.record.write("app-background", [:])
                self?.infoTimer?.invalidate()
                self?.infoTimer = nil
            }
        }
    }

    // MARK: - VoiceAudioEngineHost

    func engine(_ e: VoiceAudioEngine, captured pcm16k: Data) {}
    func engine(_ e: VoiceAudioEngine, state: [String: Any]) {
        if let type = state["outputType"] as? String, type != outputType { outputType = type }
        let running = state["running"] as? Bool ?? false
        if running != micRunning { micRunning = running; announceListeningIfReady() }
        let silent = state["silentInput"] as? Bool ?? false
        if silent != silentInput { silentInput = silent }
        let playing = e.playback.speech && e.playback.on
        if playing != speaking {
            speaking = playing
            // Finished: back to what the caption said before.
            if !playing { speakingClient = nil }
        }
    }
    func engine(_ e: VoiceAudioEngine, speech: [String: Any]) {}
    func engine(_ e: VoiceAudioEngine, log message: String) { record.log(message) }
    func engine(_ e: VoiceAudioEngine, record kind: String, detail: [String: Any]) { record.write(kind, detail) }
    var pageMicrophoneCaptureIdle: Bool { true }
}

/// How the last run of the app ended, for the next launch's record: alive every 15 s, and what it
/// was doing; a run that never said it ended was killed — by iOS (memory, a crash) or a swipe.
enum RunState {
    private static let key = "runState"

    static func previous() -> [String: Any] {
        guard let last = UserDefaults.standard.dictionary(forKey: key) else { return ["previousRun": "none"] }
        var out: [String: Any] = ["previousRun": last["ended"] as? String ?? "killed (no word of its end)"]
        if let alive = last["alive"] as? Double {
            out["previousAliveAgoSeconds"] = (Date().timeIntervalSince1970 - alive).rounded()
            // The phone restarted since: its uptime is shorter than the time since.
            out["phoneRestartedSince"] = ProcessInfo.processInfo.systemUptime < Date().timeIntervalSince1970 - alive
        }
        if let handsFree = last["handsFree"] as? Bool { out["previousHandsFree"] = handsFree }
        if let version = last["version"] as? String { out["previousVersion"] = version }
        return out
    }

    static func began() {
        UserDefaults.standard.set(["alive": Date().timeIntervalSince1970,
                                   "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"],
                                  forKey: key)
    }

    static func alive(handsFree: Bool) {
        var state = UserDefaults.standard.dictionary(forKey: key) ?? [:]
        state["alive"] = Date().timeIntervalSince1970
        state["handsFree"] = handsFree
        UserDefaults.standard.set(state, forKey: key)
    }

    static func ended(_ how: String) {
        var state = UserDefaults.standard.dictionary(forKey: key) ?? [:]
        state["ended"] = how
        state["alive"] = Date().timeIntervalSince1970
        UserDefaults.standard.set(state, forKey: key)
    }
}

/// The last "Operator, dictate …", kept across launches for the copy button.
enum LastDictation {
    private static let key = "lastDictation"
    static var text: String? {
        get { UserDefaults.standard.string(forKey: key) }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}

/// The app's audio and lifecycle record, `Documents/events.jsonl`: timestamped to line up with
/// Voice Operator's hands-free decision log on the Mac.
@MainActor
final class EventRecord {
    private let handle: FileHandle?
    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    init() {
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("events.jsonl")
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        handle = try? FileHandle(forWritingTo: url)
        _ = try? handle?.seekToEnd()
    }

    func write(_ kind: String, _ detail: [String: Any]) {
        let line: [String: Any] = ["t": Self.iso.string(from: Date()), "kind": kind, "detail": detail]
        guard JSONSerialization.isValidJSONObject(line), let data = try? JSONSerialization.data(withJSONObject: line) else { return }
        handle?.write(data + Data("\n".utf8))
        forward?()
    }

    /// Called after each line is written: the app sends what the Mac has not had (`unsent`).
    var forward: (() -> Void)?

    private static let sentKey = "eventsSentOffset"

    /// The lines written since the last `markSent`, at most the last `limit` (older ones were the
    /// phone's alone: the file on the phone has them).
    func unsent(limit: Int = 2000) -> (lines: [String], end: UInt64) {
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("events.jsonl")
        guard let reader = try? FileHandle(forReadingFrom: url) else { return ([], 0) }
        defer { try? reader.close() }
        let end = (try? reader.seekToEnd()) ?? 0
        var from = UInt64(max(0, UserDefaults.standard.integer(forKey: Self.sentKey)))
        if from > end { from = 0 }   // the file was replaced
        guard from < end else { return ([], end) }
        // A backlog over 4 MB: its last 4 MB only.
        if end - from > 4_000_000 { from = end - 4_000_000 }
        try? reader.seek(toOffset: from)
        let data = (try? reader.readToEnd()) ?? Data()
        var lines = String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
        if from > 0, UserDefaults.standard.integer(forKey: Self.sentKey) != Int(from) { lines = Array(lines.dropFirst()) }
        return (Array(lines.suffix(limit)), end)
    }

    func markSent(_ end: UInt64) { UserDefaults.standard.set(Int(end), forKey: Self.sentKey) }

    func log(_ message: String) { write("log", ["message": message]) }
}
