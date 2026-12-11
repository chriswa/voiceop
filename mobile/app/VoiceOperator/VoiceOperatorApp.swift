import SwiftUI
import UIKit

@main
struct VoiceOperatorApp: App {
    @StateObject private var model = AppModel.shared

    var body: some Scene {
        WindowGroup {
            HomeView(model: model)
                .onOpenURL { model.open($0) }
        }
    }
}

enum Palette {
    static let magenta = Color(red: 1.0, green: 0.18, blue: 0.78)
    /// The dock's: the app icon's deep indigo, top to bottom.
    static let indigoTop = Color(red: 0.19, green: 0.12, blue: 0.42)
    static let indigoBottom = Color(red: 0.08, green: 0.05, blue: 0.20)
    /// Icons and text on the dock.
    static let onDock = Color.white.opacity(0.75)
}

/// The screen: what to read, scrolling — who is listening and what can be said — over one big
/// hands-free button fixed at the bottom, in reach of the thumb, with the status beside it.
struct HomeView: View {
    @ObservedObject var model: AppModel
    @State private var settings = false
    /// A history entry tapped open, in full.
    @State private var opened: AppModel.Heard?
    /// The page showing: 0, the main one; 1, the transcript; 2, everything heard.
    @AppStorage("page") private var page = 0

    var body: some View {
        if model.mac == nil {
            PairingView(model: model)
        } else {
            GeometryReader { geometry in
                // The dock reaches into the home indicator's space, and its contents half way in:
                // the space under it is not wasted, and the button sits lower, nearer the thumb.
                let inset = geometry.safeAreaInsets.bottom
                VStack(spacing: 0) {
                    // Three pages, swiped between as Earwig's card is, over the dock that stays put: the
                    // main one, the transcript, and everything heard. The last one shown comes back.
                    TabView(selection: $page) {
                        List {
                            if model.updateVersion != nil { updateSection }
                            if let text = model.lastDictation { dictationSection(text) }
                            agentsSection
                            phraseGroup("Operator", group: "operator")
                        }
                        .listStyle(.insetGrouped)
                        .tag(0)
                        TranscriptView(model: model).tag(1)
                        List {
                            if model.heardHistory.isEmpty {
                                Section("Heard") {
                                    Text("Nothing yet. Everything hands-free hears shows here, sent to an agent or not.")
                                        .font(.callout).foregroundStyle(.secondary)
                                }
                            } else {
                                historySection
                            }
                        }
                        .listStyle(.insetGrouped)
                        .tag(2)
                    }
                    .tabViewStyle(.page(indexDisplayMode: .always))
                    .indexViewStyle(.page(backgroundDisplayMode: .always))
                    // Each page's own colour up under the status bar, as the list's was before it was a page.
                    .ignoresSafeArea(.container, edges: .top)
                    BottomBar(model: model, settings: $settings, bottomPadding: max(6, inset * 0.45))
                        .frame(height: max(140, geometry.size.height * 0.17) + inset * 0.45)
                }
                .ignoresSafeArea(edges: .bottom)
            }
            .sheet(isPresented: $settings) { SettingsView(model: model) }
            .fullScreenCover(isPresented: Binding(get: { model.updating }, set: { _ in })) { UpdatingView(model: model) }
        }
    }

    /// A newer build on the Mac: installed only when asked, never under a dictation.
    private var updateSection: some View {
        Section {
            HStack {
                Label("Update ready", systemImage: "arrow.down.circle.fill")
                Spacer()
                Button("Install") { model.requestUpdate() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.canUpdateNow)
            }
        } footer: {
            if !model.canUpdateNow { Text("After you finish speaking.") }
        }
    }

    private func dictationSection(_ text: String) -> some View {
        Section("Last dictation") {
            HStack {
                Text(text).lineLimit(3)
                Spacer()
                Button { model.copyLastDictation() } label: { Image(systemName: "doc.on.doc") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Copy")
                Button { model.clearLastDictation() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .padding(.leading, 12)
                    .accessibilityLabel("Clear")
            }
        }
    }

    private var agentsSection: some View {
        Section("Who's listening") {
            if model.agents.isEmpty {
                Label(model.speakerConnected ? "No agents" : "Not connected", systemImage: "person.slash")
                    .foregroundStyle(.secondary)
            }
            ForEach(model.agents) { agent in
                HStack {
                    Text(agent.name).font(.headline)
                    Spacer()
                    if model.focus == agent.client && !model.locked && model.handsFreeOn {
                        // The agent called: on the line, with the button's handset.
                        Label("On the line", systemImage: "phone.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10).padding(.vertical, 4)
                            .background(Capsule().fill(Palette.indigoTop))
                    }
                }
            }
        }
    }

    /// Everything hands-free heard here, newest first, the last ten: what went where, and what was
    /// ignored — background noise, words while locked — as it was heard.
    private var historySection: some View {
        Section("Heard") {
            // One line each, its beginning; a tap opens the whole of it.
            ForEach(model.heardHistory) { entry in
                Button { opened = entry } label: {
                    HStack(alignment: .firstTextBaseline) {
                        Text(entry.text).font(.callout).lineLimit(1).truncationMode(.tail)
                            .foregroundStyle(entry.outcome == "sent" || entry.outcome == "command" ? .primary : .secondary)
                        Spacer(minLength: 8)
                        Text(outcome(entry)).font(.caption.weight(.medium)).foregroundStyle(.secondary).lineLimit(1)
                        Text(entry.at, format: .dateTime.hour().minute()).font(.caption2).foregroundStyle(.tertiary)
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .sheet(item: $opened) { entry in
            NavigationStack {
                List {
                    Section { Text(entry.text).textSelection(.enabled) }
                    Section {
                        LabeledContent("What became of it", value: outcome(entry))
                        LabeledContent("When", value: entry.at.formatted(date: .omitted, time: .standard))
                    }
                }
                .navigationTitle("Heard")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("Done") { opened = nil } }
            }
            .presentationDetents([.medium, .large])
        }
    }

    private func outcome(_ entry: AppModel.Heard) -> String {
        switch entry.outcome {
        case "sent": "→ \(model.name(of: entry.client) ?? "?")"
        case "command": "Operator: \(entry.client ?? "?")"
        case "locked": "locked"
        case "echo": "echo"
        default: "ignored"
        }
    }

    /// Phrases only, to be read at a glance; synonyms share a row.
    private func phraseGroup(_ title: String, group: String) -> some View {
        Section(title) {
            ForEach(model.phrases.filter { $0.group == group }) { phrase in
                Text(Self.synonymsDimmed(phrase.say)).font(.callout.weight(.medium))
            }
        }
    }

    /// "Operator, hang up  ·  disconnect  ·  end call": the first way to say it at full strength,
    /// to catch the eye, and the other ways, dots and all, at half.
    static func synonymsDimmed(_ say: String) -> AttributedString {
        let separator = "  ·  "
        guard let first = say.range(of: separator) else { return AttributedString(say) }
        var primary = AttributedString(String(say[..<first.lowerBound]))
        primary.foregroundColor = .primary
        var rest = AttributedString(String(say[first.lowerBound...]))
        rest.foregroundColor = Color.primary.opacity(0.5)
        primary.append(rest)
        return primary
    }
}

// MARK: - Status, the same icons on the dock and in Settings

/// What the dock's status column shows, each with its icon and a word, so Settings can list the
/// same icons with what they mean.
@MainActor
enum Status {
    /// The Mac: connected (both links up), or connecting.
    static func mac(_ model: AppModel) -> (connected: Bool, word: String) {
        let up = model.streamConnected && model.speakerConnected
        return (up, up ? "Mac" : "Connecting")
    }

    /// Where speech for the user plays: this phone, or the Mac.
    static func speechHere(_ model: AppModel) -> Bool { model.userPlace.hasPrefix("phone") }

    /// Where this phone's sound goes, while hands-free is on.
    static func route(_ model: AppModel) -> (icon: String, word: String) {
        switch model.outputType ?? "" {
        case let type where type.hasPrefix("Bluetooth"): return ("airpods", "AirPods")
        case "Speaker": return ("speaker.wave.2.fill", "Speaker")
        case "Receiver": return ("iphone", "Earpiece")
        case "Headphones": return ("headphones", "Headphones")
        default: return ("questionmark.circle", "Unknown")
        }
    }
}

/// The Mac, with a dot for its link: green connected, yellow connecting (orange is recording).
struct MacStatusIcon: View {
    let connected: Bool
    var body: some View {
        Image(systemName: "laptopcomputer")
            .overlay(alignment: .topTrailing) {
                Circle().fill(connected ? Color.green : Color.yellow).frame(width: 9, height: 9)
                    .offset(x: 4, y: -3)
            }
    }
}

/// Where speech for you plays: a speaker on this phone, or on the Mac.
struct SpeechPlaceIcon: View {
    let here: Bool
    var body: some View {
        Image(systemName: here ? "iphone.gen3.radiowaves.left.and.right" : "laptopcomputer.and.iphone")
    }
}

// MARK: - The dock

/// The status on the left, the hands-free button in the middle, settings on the right.
struct BottomBar: View {
    @ObservedObject var model: AppModel
    @Binding var settings: Bool
    let bottomPadding: CGFloat

    var body: some View {
        ZStack {
            // A dock apart from the list: the icon's indigo, rounded at the top, lifted by a shadow.
            UnevenRoundedRectangle(topLeadingRadius: 28, topTrailingRadius: 28)
                .fill(LinearGradient(colors: [Palette.indigoTop, Palette.indigoBottom], startPoint: .top, endPoint: .bottom))
                .shadow(color: .black.opacity(0.25), radius: 12, y: -3)
            HStack(alignment: .center) {
                StatusColumn(model: model).frame(maxWidth: .infinity, alignment: .leading)
                VStack(spacing: 6) {
                    HandsFreeButton(model: model)
                    Text(caption).font(.caption.weight(.medium)).foregroundStyle(captionColor)
                        .lineLimit(1).minimumScaleFactor(0.7)
                }
                Button { settings = true } label: {
                    Image(systemName: "gearshape").font(.title2).foregroundStyle(Palette.onDock)
                }
                // The lock, small, above the gear — the gear where it always was. It only ever locks
                // ("Operator, lock"); the big button is the way back.
                .overlay(alignment: .top) { lockButton.offset(y: -46) }
                .frame(maxWidth: .infinity, alignment: .trailing)
                .accessibilityLabel("Settings")
            }
            .padding(.horizontal, 24)
            .padding(.top, 12)
            .padding(.bottom, bottomPadding)
        }
    }

    private var canLock: Bool { model.handsFreeOn && model.streamConnected && !model.locked }

    private var lockButton: some View {
        Button { model.lock() } label: {
            Image(systemName: "lock").font(.title3).foregroundStyle(Palette.onDock)
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .opacity(canLock ? 1 : 0.35)
        .disabled(!canLock)
        .accessibilityLabel(model.locked ? "Locked" : "Lock")
    }

    /// Under the button: where your words go.
    private var caption: String {
        // The phrase that set it, to bring "Operator, unlock" to mind.
        if model.locked { return model.speakerOn ? "Speak only" : "Operator lock" }
        if !model.speakerOn, model.handsFreeOn { return "Listen only" }
        guard model.handsFreeOn else { return model.streamConnected ? "Hands-free off" : "Not connected" }
        if model.handsFreeStarting { return model.streamConnected ? "Starting the microphone…" : "Reaching the Mac…" }
        // An agent's voice playing here: whose ("Earwig speaking"), until it finishes.
        if model.speaking, let name = model.name(of: model.speakingClient) { return "\(name) speaking" }
        if let name = model.name(of: model.focus) { return name }
        return "Say a name first"
    }

    private var captionColor: Color {
        if model.locked || (!model.speakerOn && model.handsFreeOn) { return .red }
        return model.handsFreeOn ? .white : Palette.onDock
    }
}

/// Left of the button, one row each, the icon centred in its column and a word beside it: the Mac
/// and its link, where speech for you plays, and while hands-free is on, where the sound goes and a
/// microphone that hears nothing.
struct StatusColumn: View {
    @ObservedObject var model: AppModel

    var body: some View {
        let mac = Status.mac(model)
        VStack(alignment: .leading, spacing: 8) {
            row(MacStatusIcon(connected: mac.connected), mac.word)
            row(SpeechPlaceIcon(here: Status.speechHere(model)), Status.speechHere(model) ? "Speech here" : "Speech on Mac")
            if model.handsFreeOn {
                let route = Status.route(model)
                row(Image(systemName: route.icon), route.word)
                if model.silentInput { row(Image(systemName: "mic.slash.fill").foregroundStyle(.red), "No sound") }
            }
        }
        .foregroundStyle(Palette.onDock)
    }

    private func row(_ icon: some View, _ word: String) -> some View {
        HStack(spacing: 8) {
            icon.font(.system(size: 17)).frame(width: 30, alignment: .center)
            Text(word).font(.caption2.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - The button

/// The big button: tap to turn hands-free on or off. Its icon is the mode — the one thing to see at a
/// glance: no Mac (dark, disabled), off (an X: not listening at all), split attention (a walkie-talkie: say a name, then
/// talk), always listening (a handset: just talk), locked (a padlock). Its ring's colour is what hands-free is
/// doing (`Activity`), and a badge says when it stands aside for our own voice. Nothing moves.
struct HandsFreeButton: View {
    @ObservedObject var model: AppModel

    enum Mode: CaseIterable { case disconnected, off, split, always, locked }

    static func mode(_ model: AppModel) -> Mode {
        if !model.streamConnected && !model.handsFreeOn { return .disconnected }
        guard model.handsFreeOn else { return .off }
        if model.locked { return .locked }
        return model.focus != nil ? .always : .split
    }

    private var mode: Mode { Self.mode(model) }

    var body: some View {
        Button {
            model.setHandsFree(!model.handsFreeOn, why: "the button")
        } label: {
            ZStack {
                Circle().fill(model.handsFreeStarting ? Color.white.opacity(0.1) : Self.fill(mode, hearing: model.phase == "hearing"))
                if model.handsFreeStarting {
                    // Not listening yet: no icon, only an arc going round the rim until the microphone
                    // is up and Voice Operator listening. A tap now turns it off again.
                    Circle().stroke(Color.white.opacity(0.15), lineWidth: 5)
                    StartingArc()
                } else {
                    Circle().stroke(activity.style, lineWidth: model.handsFreeOn ? 6 : 2)
                    Self.icon(mode, size: 40).foregroundStyle(Self.iconColor(mode))
                }
                if model.handsFreeOn && model.standingAside != nil {
                    Image(systemName: "speaker.slash.fill").font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white).padding(6).background(Circle().fill(.gray))
                        .offset(x: 34, y: -34)
                        .accessibilityLabel("Not listening while our voice plays")
                }
            }
            .frame(width: 92, height: 92)
        }
        .buttonStyle(.plain)
        .disabled(mode == .disconnected)
        .accessibilityLabel(model.handsFreeStarting ? "Starting, not listening yet. Tap to cancel" : Self.meaning(mode))
    }

    /// What is happening, as the ring's colour — and only that: the mode is the icon. Quiet (a faint
    /// ring) while nothing is said; macOS's recording orange while your words are taken down; yellow
    /// while they are sent; green while an agent speaks here; grey while hands-free stands aside for
    /// our own voice. No colour for waiting, or for checking speech for a name (December 7: a pink
    /// ring at rest, flashing white, read as something happening when nothing was).
    enum Activity: CaseIterable {
        case quiet, recording, sending, speaking, standingAside

        var style: AnyShapeStyle {
            switch self {
            case .quiet: AnyShapeStyle(Color.white.opacity(0.3))
            case .recording: AnyShapeStyle(Color.orange)
            case .sending: AnyShapeStyle(Color.yellow)
            case .speaking: AnyShapeStyle(Color.green)
            case .standingAside: AnyShapeStyle(Color.gray)
            }
        }

        var meaning: String {
            switch self {
            case .quiet: "Nothing being said"
            case .recording: "Taking your words down"
            case .sending: "Sending them"
            case .speaking: "An agent is speaking here"
            case .standingAside: "Not listening while our voice plays"
            }
        }
    }

    private var activity: Activity {
        guard model.handsFreeOn else { return .quiet }
        switch model.phase {
        case "hearing": return .recording
        case "sending": return .sending
        default: break
        }
        if model.standingAside != nil { return .standingAside }
        if model.speaking { return .speaking }
        return .quiet
    }

    @ViewBuilder static func icon(_ mode: Mode, size: CGFloat) -> some View {
        switch mode {
        case .disconnected: Image(systemName: "network.slash").font(.system(size: size * 0.85, weight: .semibold))
        // Off: an X, not listening at all, unmistakably.
        case .off: Image(systemName: "xmark").font(.system(size: size * 0.85, weight: .bold))
        case .split: WalkieTalkie().frame(width: size * 0.75, height: size * 1.25)
        case .always: Image(systemName: "phone.fill").font(.system(size: size, weight: .semibold))
        case .locked: Image(systemName: "lock.fill").font(.system(size: size * 0.95, weight: .semibold))
        }
    }

    static func meaning(_ mode: Mode) -> String {
        switch mode {
        case .disconnected: "Not connected to the Mac"
        case .off: "Hands-free off"
        case .split: "Split attention — start with a name"
        case .always: "Always listening — just talk"
        case .locked: "Microphone locked — only what is said to Operator"
        }
    }

    static func fill(_ mode: Mode, hearing: Bool = false) -> Color {
        switch mode {
        case .disconnected: Color.black.opacity(0.35)
        case .off: Color.white.opacity(0.08)
        case .locked: Color.red.opacity(0.22)
        // On: lit but neutral, so the ring's colour — orange, yellow, green — is what reads.
        case .split, .always: Color.white.opacity(0.24)
        }
    }

    static func iconColor(_ mode: Mode) -> Color {
        switch mode {
        case .disconnected: Color(white: 0.45)
        case .off: Palette.onDock
        case .locked: .red
        case .split, .always: .white
        }
    }

    /// The ring at rest, for Settings' list of modes: the mode is the icon, the ring is what is happening.
    static func ring(_ mode: Mode) -> Color {
        mode == .disconnected ? .clear : Color.white.opacity(0.3)
    }
}

/// The arc that goes round the button while hands-free starts: a quarter of the rim, a turn a second.
struct StartingArc: View {
    var body: some View {
        TimelineView(.animation) { context in
            let turns = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1)
            Circle()
                .trim(from: 0, to: 0.25)
                .stroke(Color.white, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                .rotationEffect(.degrees(turns * 360))
        }
        .accessibilityHidden(true)
    }
}

/// A walkie-talkie, which SF Symbols has none of: a body with a speaker grille, and an antenna.
struct WalkieTalkie: View {
    var body: some View {
        Canvas { context, size in
            let w = size.width, h = size.height
            let color = GraphicsContext.Shading.foreground
            context.fill(Path(roundedRect: CGRect(x: w * 0.18, y: 0, width: w * 0.16, height: h * 0.34),
                              cornerRadius: w * 0.08), with: color)
            let body = CGRect(x: 0, y: h * 0.26, width: w, height: h * 0.74)
            context.fill(Path(roundedRect: body, cornerRadius: w * 0.22), with: color)
            context.blendMode = .destinationOut
            for i in 0..<3 {
                let y = body.minY + body.height * (0.18 + Double(i) * 0.15)
                context.fill(Path(roundedRect: CGRect(x: w * 0.2, y: y, width: w * 0.6, height: h * 0.055),
                                  cornerRadius: h * 0.03), with: .color(.black))
            }
        }
        .compositingGroup()
        .accessibilityHidden(true)
    }
}

/// While the Mac installs the update: the app is about to close, and the Mac opens it again.
struct UpdatingView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 20) {
            if let error = model.updateError {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 48)).foregroundStyle(.orange)
                Text("The update didn't install").font(.title3.weight(.semibold))
                Text(error).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button("Close") { model.dismissUpdateError() }.buttonStyle(.borderedProminent)
            } else {
                ProgressView().controlSize(.large)
                Text("Updating Voice Operator").font(.title3.weight(.semibold))
                Text("The app will close and open again.").foregroundStyle(.secondary)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(LinearGradient(colors: [Palette.indigoTop, Palette.indigoBottom], startPoint: .top, endPoint: .bottom))
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }
}

// MARK: - Settings and pairing

/// Settings, with the dock's own icons beside what they stand for, so they can be learned here.
struct SettingsView: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var tailnets = TailnetStore.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("Network") {
                    NavigationLink {
                        TailnetsView(store: model.tailnets, phoneMac: PairedMac.load())
                    } label: {
                        row(Image(systemName: "network"), tailnets.active?.displayName ?? "This phone's network",
                            detail: tailnets.active.map { "\($0.controlHost), joined by this app · \(tailnets.status)" }
                                ?? "The Tailscale app")
                    }
                }
                if let mac = model.mac {
                    Section("Mac") {
                        row(MacStatusIcon(connected: Status.mac(model).connected),
                            Status.mac(model).connected ? "\(mac.name) — connected" : "\(mac.name) — connecting…",
                            detail: "\(mac.host):\(mac.port) over \(model.tailnets.active?.displayName ?? "Tailscale")")
                        row(SpeechPlaceIcon(here: Status.speechHere(model)),
                            Status.speechHere(model) ? "Speech for you plays on this phone" : "Speech for you plays on the Mac",
                            detail: "Wherever you last talked from")
                        if model.handsFreeOn {
                            let route = Status.route(model)
                            row(Image(systemName: route.icon), "Sound goes to: \(route.word)", detail: nil)
                        }
                    }
                }
                Section("The button") {
                    ForEach(HandsFreeButton.Mode.allCases, id: \.self) { mode in
                        HStack(spacing: 14) {
                            ZStack {
                                Circle().fill(HandsFreeButton.fill(mode))
                                Circle().stroke(HandsFreeButton.ring(mode), lineWidth: 2)
                                HandsFreeButton.icon(mode, size: 16).foregroundStyle(HandsFreeButton.iconColor(mode))
                            }
                            .frame(width: 34, height: 34)
                            .background(Circle().fill(Palette.indigoTop))
                            Text(HandsFreeButton.meaning(mode))
                        }
                    }
                }
                Section("Starting") {
                    HStack(spacing: 14) {
                        ZStack {
                            Circle().fill(Color.white.opacity(0.1))
                            Circle().stroke(Color.white.opacity(0.15), lineWidth: 2)
                            Circle().trim(from: 0, to: 0.25).stroke(Color.white, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        }
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(Palette.indigoTop))
                        Text("An arc going round: not listening yet — the microphone is starting. Tap to cancel.")
                    }
                }
                Section("The ring") {
                    ForEach(HandsFreeButton.Activity.allCases, id: \.self) { activity in
                        HStack(spacing: 14) {
                            Circle().stroke(activity.style, lineWidth: 4).frame(width: 28, height: 28)
                                .padding(3).background(Circle().fill(Palette.indigoTop))
                            Text(activity.meaning)
                        }
                    }
                }
                Section("This phone") {
                    row(Image(systemName: "iphone"), model.deviceName, detail: nil)
                    row(Image(systemName: "doc.text"), "Record", detail: "Files → On My iPhone → Voice Operator")
                }
                Section {
                    Button("Unpair from the Mac", role: .destructive) {
                        model.unpair()
                        dismiss()
                    }
                }
            }
            .navigationTitle("Settings")
            .toolbar { Button("Done") { dismiss() } }
        }
    }

    private func row(_ icon: some View, _ text: String, detail: String?) -> some View {
        HStack(spacing: 14) {
            icon.font(.system(size: 18)).frame(width: 34, alignment: .center).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(text)
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
            }
        }
    }
}

struct PairingView: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var tailnets = TailnetStore.shared
    @State private var pairingText = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Label("On the Mac: Voice Operator's menu → Pair a Phone…", systemImage: "menubar.rectangle")
                    Label("Point the Camera at the code, tap the link", systemImage: "qrcode.viewfinder")
                    Label(tailnets.active == nil ? "Tailscale on, on both" : "The Mac on \(tailnets.active!.displayName) too",
                          systemImage: "network")
                }
                Section("Pairing on") {
                    NavigationLink {
                        TailnetsView(store: tailnets, phoneMac: PairedMac.load())
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(tailnets.active?.displayName ?? "This phone's network")
                            Text(tailnets.active.map { "\($0.controlHost) · \(tailnets.status)" } ?? "The Tailscale app")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Section("Or paste the link") {
                    TextField("voiceoperator://pair?…", text: $pairingText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Pair") {
                        if let url = URL(string: pairingText.trimmingCharacters(in: .whitespacesAndNewlines)) { model.open(url) }
                    }
                    .disabled(pairingText.isEmpty)
                }
            }
            .navigationTitle("Pair with your Mac")
        }
    }
}
