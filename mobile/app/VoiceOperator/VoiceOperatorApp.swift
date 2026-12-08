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
            Rectangle().fill(.bar).ignoresSafeArea(edges: .bottom)
            HStack(alignment: .center) {
                StatusColumn(model: model).frame(maxWidth: .infinity, alignment: .leading)
                VStack(spacing: 6) {
                    HandsFreeButton(model: model)
                    Text(caption).font(.caption.weight(.medium)).foregroundStyle(captionColor)
                        .lineLimit(1).minimumScaleFactor(0.7)
                }
                Button { settings = true } label: {
                    Image(systemName: "gearshape").font(.title2)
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
        return model.handsFreeOn ? .primary : .secondary
    }
}

/// The big button: tap to turn hands-free on or off. Its look says what hands-free is doing.
struct HandsFreeButton: View {
    @ObservedObject var model: AppModel
    @State private var pulse = false

    var body: some View {
        Button {
            model.setHandsFree(!model.handsFreeOn, why: "the button")
        } label: {
            ZStack {
                Circle().fill(fill)
                Circle().stroke(ring, lineWidth: model.handsFreeOn ? 5 : 2)
                    .scaleEffect(model.phase == "hearing" && pulse ? 1.12 : 1)
                    .opacity(model.phase == "hearing" && pulse ? 0.4 : 1)
                Image(systemName: icon).font(.system(size: 40, weight: .semibold)).foregroundStyle(iconColor)
            }
            .frame(width: 92, height: 92)
        }
        .buttonStyle(.plain)
        .disabled(!model.streamConnected && !model.handsFreeOn)
        .opacity(!model.streamConnected && !model.handsFreeOn ? 0.4 : 1)
        .accessibilityLabel(model.handsFreeOn ? "Turn hands-free off" : "Turn hands-free on")
        .onChange(of: model.phase) { _, phase in
            if phase == "hearing" {
                withAnimation(.easeInOut(duration: 0.6).repeatForever()) { pulse = true }
            } else {
                withAnimation(.default) { pulse = false }
            }
        }
    }

    /// Off: an ear. Listening: a filled ear. Standing aside (our own voice playing on a speaker the
    /// microphone hears): an ear with a warning. Taking words down: a waveform. Sending: dots. Locked: a lock.
    private var icon: String {
        guard model.handsFreeOn else { return "ear" }
        if model.locked { return "lock.fill" }
        if model.standingAside != nil { return "ear.trianglebadge.exclamationmark" }
        switch model.phase {
        case "hearing": return "waveform"
        case "sending": return "ellipsis"
        default: return "ear.fill"
        }
    }

    private var fill: Color {
        guard model.handsFreeOn else { return Color(.secondarySystemFill) }
        if model.locked { return Color.red.opacity(0.18) }
        return Palette.magenta.opacity(model.phase == "hearing" ? 1 : 0.85)
    }

    private var iconColor: Color {
        guard model.handsFreeOn else { return .secondary }
        return model.locked ? .red : .white
    }

    private var ring: Color {
        guard model.handsFreeOn else { return Color(.separator) }
        if model.locked { return .red }
        // Always listening wears an orange ring, as on Spaceterm's button; split attention, white.
        return model.focus != nil ? .orange : .white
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
                .foregroundStyle(.secondary)
                .accessibilityLabel(speechHere ? "Speech plays here" : "Speech plays on the Mac")
            if model.handsFreeOn {
                HStack(spacing: 6) {
                    Image(systemName: route).foregroundStyle(.secondary)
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
