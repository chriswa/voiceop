import SwiftUI
import UIKit
import VoiceOperatorAudio

/// The two-app audio spike (see project.yml): Voice Operator's phone engine,
/// with nothing else — no network, no page — so the only question is whether
/// its audio keeps running beside Spaceterm's app and through a call.
///
/// Two switches, as the real app would use them:
/// - **Stay awake**: the silent playback engine (`stay-awake`) that keeps the
///   app running in the background with hands-free off.
/// - **Microphone**: the microphone held as hands-free holds it (`start`).
///
/// Everything the engine says, and a summary of the audio every ten seconds,
/// goes to `Documents/spike-events.jsonl` (in Finder's view of the phone, or
/// Files → On My iPhone → VO Spike), timestamped to line up with Spaceterm's
/// `~/.spaceterm/mobile-events.jsonl`.
@main
struct SpikeApp: App {
    @StateObject private var probe = Probe()

    var body: some Scene {
        WindowGroup { ProbeView(probe: probe) }
    }
}

@MainActor
final class Probe: ObservableObject, VoiceAudioEngineHost {
    let engine = VoiceAudioEngine(badStateDefaultsKey: "spike.badState")
    @Published var stayAwake: Bool
    @Published var microphone: Bool
    @Published private(set) var status = "starting"
    @Published private(set) var recent: [String] = []

    /// Audio this window, for the ten-second summary and the gap check.
    private var windowSeconds = 0.0
    private var windowLoudSeconds = 0.0
    private var lastAudio: Date?
    private var gapOpen = false
    private var ticks = 0
    private var observers: [NSObjectProtocol] = []
    private let log: FileHandle?
    private let defaults = UserDefaults.standard

    init() {
        stayAwake = defaults.bool(forKey: "spike.stayAwake")
        microphone = defaults.bool(forKey: "spike.microphone")
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("spike-events.jsonl")
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        log = try? FileHandle(forWritingTo: url)
        _ = try? log?.seekToEnd()
        engine.host = self
        // Last alive before this launch: a gap with no clean end is the app killed or crashed.
        let lastAlive = defaults.object(forKey: "spike.lastAlive") as? Date
        record("launch", ["lastAlive": lastAlive.map(Self.iso) ?? NSNull(), "cleanExit": defaults.bool(forKey: "spike.cleanExit"),
                          "stayAwake": stayAwake, "microphone": microphone])
        defaults.set(false, forKey: "spike.cleanExit")
        observeApp()
        // As they were: a relaunch after a kill comes back up as it was left.
        apply()
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    func setStayAwake(_ on: Bool) {
        stayAwake = on
        defaults.set(on, forKey: "spike.stayAwake")
        record("switch", ["stayAwake": on])
        engine.handle(command: "stay-awake", body: ["on": on])
    }

    func setMicrophone(_ on: Bool) {
        microphone = on
        defaults.set(on, forKey: "spike.microphone")
        record("switch", ["microphone": on])
        engine.handle(command: on ? "start" : "stop", body: [:])
    }

    private func apply() {
        if stayAwake { engine.handle(command: "stay-awake", body: ["on": true]) }
        if microphone { engine.handle(command: "start", body: [:]) }
    }

    private func tick() {
        ticks += 1
        defaults.set(Date(), forKey: "spike.lastAlive")
        let s = engine.status()
        let heard = s["secondsHeard"] as? Double ?? 0
        let peak = s["peakDbfs"] as? Int ?? -999
        let appState = Self.appState()
        status = "\(appState) · engine \(s["engineRunning"] as? Bool == true ? "running" : "stopped") (\(s["mode"] ?? "?"))"
            + " · input \(s["input"] ?? "?") · \(String(format: "%.1f", heard)) s heard, peak \(peak) dBFS"
        if microphone, let lastAudio, Date().timeIntervalSince(lastAudio) > 3, !gapOpen {
            gapOpen = true
            record("audio-gap", ["since": Self.iso(lastAudio), "appState": appState, "status": s])
        }
        if ticks % 10 == 0 {
            record("audio-window", ["seconds": (windowSeconds * 10).rounded() / 10, "loudSeconds": (windowLoudSeconds * 10).rounded() / 10,
                                    "appState": appState, "status": s])
            windowSeconds = 0
            windowLoudSeconds = 0
        }
    }

    // MARK: - VoiceAudioEngineHost

    func engine(_ e: VoiceAudioEngine, captured pcm16k: Data) {
        let samples = pcm16k.count / 2
        let seconds = Double(samples) / 16_000
        windowSeconds += seconds
        var peak: Int16 = 0
        pcm16k.withUnsafeBytes { raw in
            for sample in raw.bindMemory(to: Int16.self) where abs(Int(sample)) > Int(peak) { peak = Int16(min(Int(Int16.max), abs(Int(sample)))) }
        }
        // Louder than about -50 dBFS: a room with someone in it, not digital silence.
        if peak > 100 { windowLoudSeconds += seconds }
        lastAudio = Date()
        if gapOpen {
            gapOpen = false
            record("audio-back", ["appState": Self.appState()])
        }
    }

    func engine(_ e: VoiceAudioEngine, state: [String: Any]) {}
    func engine(_ e: VoiceAudioEngine, speech: [String: Any]) {}
    func engine(_ e: VoiceAudioEngine, log message: String) { record("log", ["message": message]) }
    func engine(_ e: VoiceAudioEngine, record kind: String, detail: [String: Any]) { record(kind, detail) }
    var pageMicrophoneCaptureIdle: Bool { true }

    // MARK: - The record

    private func observeApp() {
        let center = NotificationCenter.default
        let names: [(Notification.Name, String)] = [
            (UIApplication.didBecomeActiveNotification, "app-active"),
            (UIApplication.willResignActiveNotification, "app-inactive"),
            (UIApplication.didEnterBackgroundNotification, "app-background"),
            (UIApplication.willEnterForegroundNotification, "app-foreground"),
            (UIApplication.didReceiveMemoryWarningNotification, "memory-warning"),
        ]
        for (name, kind) in names {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.record(kind, [:]) }
            })
        }
        observers.append(center.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.record("app-terminate", [:])
                self?.defaults.set(true, forKey: "spike.cleanExit")
            }
        })
    }

    func record(_ kind: String, _ detail: [String: Any]) {
        let line: [String: Any] = ["t": Self.iso(Date()), "kind": kind, "detail": detail]
        guard JSONSerialization.isValidJSONObject(line),
              let data = try? JSONSerialization.data(withJSONObject: line) else { return }
        log?.write(data + Data("\n".utf8))
        recent.insert("\(Self.clock.string(from: Date())) \(kind) \(Self.brief(detail))", at: 0)
        if recent.count > 200 { recent.removeLast(recent.count - 200) }
    }

    private static func brief(_ detail: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: detail, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return "" }
        return text.count > 160 ? String(text.prefix(160)) + "…" : text
    }

    private static func appState() -> String {
        switch UIApplication.shared.applicationState {
        case .active: "foreground"
        case .inactive: "inactive"
        case .background: "background"
        @unknown default: "unknown"
        }
    }

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    static func iso(_ date: Date) -> String { isoFormatter.string(from: date) }
    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()
}

struct ProbeView: View {
    @ObservedObject var probe: Probe

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Toggle("Stay awake (silent engine)", isOn: Binding(get: { probe.stayAwake }, set: { probe.setStayAwake($0) }))
                    Toggle("Microphone (as hands-free)", isOn: Binding(get: { probe.microphone }, set: { probe.setMicrophone($0) }))
                    Text(probe.status).font(.footnote).foregroundStyle(.secondary)
                }
                Section("Record") {
                    ForEach(Array(probe.recent.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.caption.monospaced())
                    }
                }
            }
            .navigationTitle("VO Spike")
        }
    }
}
