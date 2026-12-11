import SwiftUI

/// Which network the app reaches its Mac through: the phone's own (the Tailscale app's VPN — the
/// default), or a tailnet the app joins by itself (`TailnetNode`), each with its own Mac. Add, edit,
/// remove and switch here; from Settings, and from the pairing screen. After Spaceterm's.
struct TailnetsView: View {
    @ObservedObject var store: TailnetStore
    /// The Mac paired over the phone's own network, for its row.
    let phoneMac: PairedMac?

    @State private var editing: TailnetProfile?
    @Environment(\.openURL) private var openURL

    var body: some View {
        List {
            Section {
                row(title: "This phone's network",
                    detail: "The Tailscale app · " + (phoneMac?.name ?? "no Mac paired"),
                    selected: store.activeID == nil) { store.activate(nil) }
                ForEach(store.profiles) { profile in
                    row(title: profile.displayName,
                        detail: "\(profile.controlHost) · \(profile.mac?.name ?? "no Mac paired")",
                        selected: store.activeID == profile.id) { store.activate(profile.id) }
                        .swipeActions {
                            Button("Delete", role: .destructive) { store.remove(profile.id) }
                            Button("Edit") { editing = profile }.tint(.blue)
                        }
                        .contextMenu {
                            Button("Edit") { editing = profile }
                            Button("Delete", role: .destructive) { store.remove(profile.id) }
                        }
                }
            } header: {
                Text("Connect through")
            } footer: {
                Text("A tailnet added here is joined by the app itself, beside whatever the Tailscale app is connected to. Swipe one to edit it.")
            }

            if let active = store.active {
                Section("\(active.displayName) status") {
                    Text(store.status.isEmpty ? "Starting…" : store.status)
                    if let url = store.signInURL {
                        Button("Sign in") { openURL(url) }
                    }
                    if active.mac == nil {
                        Text("No Mac paired on this tailnet: pair one from its Voice Operator menu → Pair a Phone…, or paste its link when editing.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }

            Section {
                Button("Add a tailnet") { editing = TailnetProfile() }
            }
        }
        .navigationTitle("Network")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $editing) { profile in
            TailnetEditor(profile: profile, isNew: !store.profiles.contains { $0.id == profile.id },
                          onSave: { saved in
                              store.save(saved)
                              editing = nil
                          },
                          onSignOut: { store.signOut(profile.id) },
                          onCancel: { editing = nil })
        }
    }

    private func row(title: String, detail: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(.primary)
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if selected { Image(systemName: "checkmark").foregroundStyle(.tint) }
            }
        }
    }
}

private struct TailnetEditor: View {
    @State var profile: TailnetProfile
    let isNew: Bool
    let onSave: (TailnetProfile) -> Void
    let onSignOut: () -> Void
    let onCancel: () -> Void

    @State private var macLink = ""
    @State private var signedOut = false

    private var linkProblem: String? {
        let text = macLink.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return URL(string: text).flatMap(PairedMac.init(url:)) == nil ? "Not a voiceoperator://pair link" : nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Name") {
                    TextField("Work", text: $profile.name)
                }
                Section {
                    TextField("https://controlplane.tailscale.com", text: $profile.controlURL)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                } header: {
                    Text("Control server")
                } footer: {
                    Text("Blank for Tailscale's own. For a Tailscale-compatible one, such as Headscale, its https address.")
                }
                Section {
                    TextField("voiceoperator-iphone", text: $profile.deviceName)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("Auth key (optional)", text: $profile.authKey)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                } header: {
                    Text("This phone on the tailnet")
                } footer: {
                    Text("Without an auth key, the app asks you to sign in in the browser the first time it connects.")
                }
                Section {
                    TextField("voiceoperator://pair?…", text: $macLink, axis: .vertical)
                        .font(.system(.footnote, design: .monospaced))
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                } header: {
                    Text("Mac")
                } footer: {
                    Text(linkProblem ?? (profile.mac.map { "Paired with \($0.name) (\($0.host))." }
                        ?? "The Mac's pairing link (Voice Operator's menu → Pair a Phone…). Or leave it blank, switch to this tailnet, and scan the Mac's code."))
                }
                if !isNew {
                    Section {
                        Button(signedOut ? "Signed out" : "Sign out of this tailnet", role: .destructive) {
                            onSignOut()
                            signedOut = true
                        }
                        .disabled(signedOut)
                    } footer: {
                        Text("Forgets this phone's login, so the next connection signs in again.")
                    }
                }
            }
            .navigationTitle(isNew ? "Add a tailnet" : "Edit tailnet")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: onCancel) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        var saved = profile
                        saved.name = saved.name.trimmingCharacters(in: .whitespaces)
                        saved.controlURL = saved.controlURL.trimmingCharacters(in: .whitespaces)
                        saved.authKey = saved.authKey.trimmingCharacters(in: .whitespacesAndNewlines)
                        let link = macLink.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !link.isEmpty, let mac = URL(string: link).flatMap(PairedMac.init(url:)) { saved.mac = mac }
                        onSave(saved)
                    }
                    .disabled(linkProblem != nil)
                }
            }
        }
    }
}
