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

struct HomeView: View {
    @ObservedObject var model: AppModel
    @State private var pairingText = ""

    var body: some View {
        NavigationStack {
            List {
                if let mac = model.mac {
                    handsFreeSection
                    macSection(mac)
                    if let text = model.lastDictation { dictationSection(text) }
                    agentsSection
                    phrasesSection
                } else {
                    pairingSection
                }
            }
            .navigationTitle("Voice Operator")
        }
    }

    // MARK: - Hands-free

    private var handsFreeSection: some View {
        Section {
            Toggle(isOn: Binding(get: { model.handsFreeOn }, set: { model.setHandsFree($0, why: "the switch") })) {
                Label("Hands-free", systemImage: model.handsFreeOn ? "ear.fill" : "ear")
                    .font(.title3.weight(.semibold))
            }
            .disabled(!model.streamConnected && !model.handsFreeOn)
            Text(attentionLine).font(.subheadline).foregroundStyle(attentionColor)
            Toggle("Stay awake for speech", isOn: $model.stayAwake)
        } footer: {
            Text("Hands-free streams to the Mac; words go to whichever agent you name. Staying awake keeps the app running in the background so agents can speak to you here.")
        }
    }

    private var attentionLine: String {
        if model.locked { return "Locked — only \u{201C}Operator, unlock\u{201D} is heard" }
        guard model.handsFreeOn else { return model.streamConnected ? "Off" : "Off — not connected to the Mac" }
        let phase: String
        switch model.phase {
        case "hearing": phase = "Taking your words down"
        case "sending": phase = "Sending"
        case "listening": phase = "Listening"
        default: phase = "Starting"
        }
        if let name = model.name(of: model.focus) { return "\(phase) · always listening to \(name)" }
        return "\(phase) · split attention: start with a name"
    }

    private var attentionColor: Color {
        if model.locked { return .red }
        return model.handsFreeOn ? (model.focus != nil ? .orange : .primary) : .secondary
    }

    // MARK: - The Mac

    private func macSection(_ mac: PairedMac) -> some View {
        Section("Mac") {
            HStack {
                Circle().fill(model.streamConnected && model.speakerConnected ? .green : .orange).frame(width: 10, height: 10)
                VStack(alignment: .leading) {
                    Text(mac.name)
                    Text(model.streamConnected && model.speakerConnected ? "Connected over Tailscale" : "Connecting to \(mac.host)…")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if !model.userPlace.isEmpty {
                Text(model.userPlace.hasPrefix("phone") ? "Speech for you plays here" : "Speech for you plays on the Mac")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Button("Unpair", role: .destructive) { model.unpair() }
        }
    }

    private var pairingSection: some View {
        Section {
            Text("On the Mac, choose Pair a Phone… in Voice Operator's menu and point this phone's Camera at the code it shows, then tap the link. Or paste the link here.")
            TextField("voiceoperator://pair?…", text: $pairingText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Pair") {
                if let url = URL(string: pairingText.trimmingCharacters(in: .whitespacesAndNewlines)) { model.open(url) }
            }
            .disabled(pairingText.isEmpty)
            Button("Paste from Clipboard") {
                if let text = UIPasteboard.general.string, let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    model.open(url)
                }
            }
        } header: {
            Text("Pair with your Mac")
        } footer: {
            Text("The phone reaches Voice Operator over Tailscale, so the Tailscale app needs to be on.")
        }
    }

    // MARK: - Lists

    private func dictationSection(_ text: String) -> some View {
        Section {
            Text(text).lineLimit(4)
            Button("Copy") { model.copyLastDictation() }
        } header: {
            Text("Last dictation")
        } footer: {
            Text("\u{201C}Operator, dictate …\u{201D} keeps the words here. Set the Action button to a shortcut of Get Last Dictation, then Copy to Clipboard.")
        }
    }

    private var agentsSection: some View {
        Section("Who's listening") {
            if model.agents.isEmpty {
                Text(model.speakerConnected ? "No agents connected" : "Not connected").foregroundStyle(.secondary)
            }
            ForEach(model.agents) { agent in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(agent.name).font(.headline)
                        if agent.words.count > 1 {
                            Text("also \u{201C}" + agent.words.dropFirst().joined(separator: "\u{201D}, \u{201C}") + "\u{201D}")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if model.focus == agent.client && !model.locked {
                            Text("has your attention").font(.caption).foregroundStyle(.orange)
                        }
                    }
                    if let description = agent.description {
                        Text(description).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                    }
                }
            }
        }
    }

    /// Phrases only, to be read at a glance: attention and quiet, then Operator's.
    @ViewBuilder private var phrasesSection: some View {
        phraseGroup("Control phrases", group: "control")
        phraseGroup("Operator", group: "operator")
    }

    private func phraseGroup(_ title: String, group: String) -> some View {
        Section(title) {
            ForEach(model.phrases.filter { $0.group == group }) { phrase in
                Text(phrase.say).font(.callout.weight(.medium))
            }
        }
    }
}
