import SwiftUI
import UIKit

@main
struct VoiceOperatorApp: App {
    @StateObject private var model = AppModel.shared

    var body: some Scene {
        WindowGroup {
            HomeView(model: model)
                .onOpenURL { model.open($0) }
                .tint(Palette.magenta)
        }
    }
}

enum Palette {
    static let magenta = Color(red: 1.0, green: 0.18, blue: 0.78)
    /// The dock's: the app icon's deep indigo, top to bottom.
    static let indigoTop = Color(red: 0.19, green: 0.12, blue: 0.42)
    static let indigoBottom = Color(red: 0.08, green: 0.05, blue: 0.20)
    /// Icons and text on the dock.
    static let onDock = Color.white.opacity(0.72)
}

/// The screen: what to read, scrolling — who is listening and what can be said — over one big
/// hands-free button fixed at the bottom, in reach of the thumb, with the status in icons beside it.
struct HomeView: View {
    @ObservedObject var model: AppModel
    @State private var settings = false

    var body: some View {
        if model.mac == nil {
            PairingView(model: model)
        } else {
            GeometryReader { geometry in
                VStack(spacing: 0) {
                    List {
                        if let text = model.lastDictation { dictationSection(text) }
                        agentsSection
                        phraseGroup("Control phrases", group: "control")
                        phraseGroup("Operator", group: "operator")
                    }
                    .listStyle(.insetGrouped)
                    BottomBar(model: model, settings: $settings)
                        .frame(height: max(150, geometry.size.height * 0.2))
                }
            }
            .sheet(isPresented: $settings) { SettingsView(model: model) }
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
                        Image(systemName: "ear.fill").foregroundStyle(.orange)
                            .accessibilityLabel("Has your attention")
                    }
                }
            }
        }
    }

    /// Phrases only, to be read at a glance; synonyms share a row.
    private func phraseGroup(_ title: String, group: String) -> some View {
        Section(title) {
            ForEach(model.phrases.filter { $0.group == group }) { phrase in
                Text(phrase.say).font(.callout.weight(.medium))
            }
        }
    }
}

// MARK: - The bottom bar

/// Status icons on the left, the hands-free button in the middle, settings on the right.
struct BottomBar: View {
    @ObservedObject var model: AppModel
    @Binding var settings: Bool

    var body: some View {
        ZStack {
            // A dock apart from the list: the icon's indigo, rounded at the top, lifted by a shadow —
            // never mistaken for more of what scrolls above it.
            UnevenRoundedRectangle(topLeadingRadius: 28, topTrailingRadius: 28)
                .fill(LinearGradient(colors: [Palette.indigoTop, Palette.indigoBottom], startPoint: .top, endPoint: .bottom))
                .shadow(color: .black.opacity(0.25), radius: 12, y: -3)
                .ignoresSafeArea(edges: .bottom)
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
                .frame(maxWidth: .infinity, alignment: .trailing)
                .accessibilityLabel("Settings")
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 10)
        }
    }

    /// Under the button: where your words go.
    private var caption: String {
        if model.locked { return "Locked" }
        guard model.handsFreeOn else { return model.streamConnected ? "Hands-free off" : "Not connected" }
        if let name = model.name(of: model.focus) { return "Listening to \(name)" }
        return "Say a name first"
    }

    private var captionColor: Color {
        if model.locked { return .red }
        return model.handsFreeOn ? .white : Palette.onDock
    }
}

/// The big button: tap to turn hands-free on or off. Its icon is the mode — the one thing to see at a
/// glance: no Mac (dark, disabled), off (an ear), split attention (a walkie-talkie: say a name, then
/// talk), always listening (a handset: just talk), locked (a padlock). Its ring pulses while words are
/// taken down, and a badge says when it stands aside for our own voice.
struct HandsFreeButton: View {
    @ObservedObject var model: AppModel
    @State private var pulse = false

    private enum Mode { case disconnected, off, split, always, locked }

    private var mode: Mode {
        if !model.streamConnected && !model.handsFreeOn { return .disconnected }
        guard model.handsFreeOn else { return .off }
        if model.locked { return .locked }
        return model.focus != nil ? .always : .split
    }

    var body: some View {
        Button {
            model.setHandsFree(!model.handsFreeOn, why: "the button")
        } label: {
            ZStack {
                Circle().fill(fill)
                Circle().stroke(ring, lineWidth: model.handsFreeOn ? 5 : 2)
                    .scaleEffect(model.phase == "hearing" && pulse ? 1.12 : 1)
                    .opacity(model.phase == "hearing" && pulse ? 0.4 : 1)
                icon.foregroundStyle(iconColor)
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
        .accessibilityLabel(label)
        .onChange(of: model.phase) { _, phase in
            if phase == "hearing" {
                withAnimation(.easeInOut(duration: 0.6).repeatForever()) { pulse = true }
            } else {
                withAnimation(.default) { pulse = false }
            }
        }
    }

    @ViewBuilder private var icon: some View {
        switch mode {
        case .disconnected: Image(systemName: "network.slash").font(.system(size: 34, weight: .semibold))
        case .off: Image(systemName: "ear").font(.system(size: 40, weight: .semibold))
        case .split: WalkieTalkie().frame(width: 30, height: 50)
        case .always: Image(systemName: "phone.fill").font(.system(size: 40, weight: .semibold))
        case .locked: Image(systemName: "lock.fill").font(.system(size: 38, weight: .semibold))
        }
    }

    private var label: String {
        switch mode {
        case .disconnected: "Not connected to the Mac"
        case .off: "Hands-free off. Turn it on"
        case .split: "Split attention. Turn hands-free off"
        case .always: "Always listening. Turn hands-free off"
        case .locked: "Locked. Turn hands-free off"
        }
    }

    private var fill: Color {
        switch mode {
        case .disconnected: Color.black.opacity(0.35)
        case .off: Color.white.opacity(0.14)
        case .locked: Color.red.opacity(0.22)
        case .split, .always: Palette.magenta.opacity(model.phase == "hearing" ? 1 : 0.85)
        }
    }

    private var iconColor: Color {
        switch mode {
        case .disconnected: Color(white: 0.45)
        case .off: Palette.onDock
        case .locked: .red
        case .split, .always: .white
        }
    }

    private var ring: Color {
        switch mode {
        case .disconnected: .clear
        case .off: Color.white.opacity(0.3)
        case .locked: .red
        // Always listening wears an orange ring, as on Spaceterm's button; split attention, white.
        case .always: .orange
        case .split: .white
        }
    }
}

/// A walkie-talkie, which SF Symbols has none of: a body with a speaker grille, and an antenna.
struct WalkieTalkie: View {
    var body: some View {
        Canvas { context, size in
            let w = size.width, h = size.height
            let color = GraphicsContext.Shading.foreground
            // Antenna, up from the top left.
            context.fill(Path(roundedRect: CGRect(x: w * 0.18, y: 0, width: w * 0.16, height: h * 0.34),
                              cornerRadius: w * 0.08), with: color)
            // Body.
            let body = CGRect(x: 0, y: h * 0.26, width: w, height: h * 0.74)
            context.fill(Path(roundedRect: body, cornerRadius: w * 0.22), with: color)
            // Grille: three slots cut out of the body.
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

/// The small status icons left of the button: the Mac link, where speech for you plays, where this
/// phone's sound goes, and a microphone that hears nothing.
struct StatusColumn: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Image(systemName: link.icon).foregroundStyle(link.color).accessibilityLabel(link.label)
            Image(systemName: speechHere ? "iphone.radiowaves.left.and.right" : "laptopcomputer")
                .foregroundStyle(Palette.onDock)
                .accessibilityLabel(speechHere ? "Speech plays here" : "Speech plays on the Mac")
            if model.handsFreeOn {
                HStack(spacing: 6) {
                    Image(systemName: route).foregroundStyle(Palette.onDock)
                        .accessibilityLabel("Sound goes to \(model.outputType ?? "somewhere unknown")")
                    if model.silentInput {
                        Image(systemName: "mic.slash.fill").foregroundStyle(.red)
                            .accessibilityLabel("The microphone hears nothing")
                    }
                }
            }
        }
        .font(.title3)
    }

    private var speechHere: Bool { model.userPlace.hasPrefix("phone") }

    private var link: (icon: String, color: Color, label: String) {
        if model.streamConnected && model.speakerConnected { return ("link", .green, "Connected to the Mac") }
        return ("link.badge.plus", .orange, "Connecting to the Mac")
    }

    private var route: String {
        switch model.outputType ?? "" {
        case let type where type.hasPrefix("Bluetooth"): return "airpods"
        case "Speaker": return "speaker.wave.2.fill"
        case "Receiver": return "phone.fill"
        case "Headphones": return "headphones"
        default: return "questionmark.circle"
        }
    }
}

// MARK: - Settings and pairing

struct SettingsView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if let mac = model.mac {
                    Section("Mac") {
                        Label(mac.name, systemImage: "desktopcomputer")
                        Label("\(mac.host):\(mac.port) over Tailscale", systemImage: "network")
                        Label(model.streamConnected ? "Hands-free link up" : "Hands-free link down",
                              systemImage: model.streamConnected ? "checkmark.circle.fill" : "xmark.circle")
                        Label(model.speakerConnected ? "Speech link up" : "Speech link down",
                              systemImage: model.speakerConnected ? "checkmark.circle.fill" : "xmark.circle")
                        Label(model.userPlace.hasPrefix("phone") ? "Speech for you plays on this phone" : "Speech for you plays on the Mac",
                              systemImage: model.userPlace.hasPrefix("phone") ? "iphone.radiowaves.left.and.right" : "laptopcomputer")
                    }
                }
                Section("This phone") {
                    Label(model.deviceName, systemImage: "iphone")
                    Label("Record: Files → On My iPhone → Voice Operator", systemImage: "doc.text")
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
}

struct PairingView: View {
    @ObservedObject var model: AppModel
    @State private var pairingText = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Label("On the Mac: Voice Operator's menu → Pair a Phone…", systemImage: "menubar.rectangle")
                    Label("Point the Camera at the code, tap the link", systemImage: "qrcode.viewfinder")
                    Label("Tailscale on, on both", systemImage: "network")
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
