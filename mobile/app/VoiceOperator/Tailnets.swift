import Foundation
import Security

/// A tailnet the app joins by itself (`TailnetNode`), and the Mac it is paired with there
/// (2026-12-11, after Spaceterm's). The phone's own network — the Tailscale app, and the Mac paired
/// through it (`PairedMac.load`) — is not one of these: it is the default, always there, and what
/// `TailnetStore.activeID == nil` means.
struct TailnetProfile: Codable, Identifiable, Equatable {
    var id = UUID()
    var name = ""
    /// The coordination server; empty for Tailscale's own. A Tailscale-compatible one (Headscale,
    /// Atoll) is its https URL.
    var controlURL = ""
    /// This phone's name on that tailnet.
    var deviceName = "voiceoperator-iphone"
    /// A pre-authorised key, for a tailnet that hands them out. Empty signs in in the browser
    /// instead. Only the first sign-in uses it; the node's state keeps the login after that.
    var authKey = ""
    /// The Mac on that tailnet: its pairing link (Voice Operator's menu → Pair a Phone…).
    var mac: PairedMac?

    var displayName: String { name.isEmpty ? "Untitled tailnet" : name }

    var controlHost: String {
        controlURL.isEmpty ? "Tailscale" : (URL(string: controlURL)?.host ?? controlURL)
    }

    /// What a running node depends on: a change to any of these starts it again.
    func sameNode(as other: TailnetProfile) -> Bool {
        id == other.id && controlURL == other.controlURL && deviceName == other.deviceName && authKey == other.authKey
    }
}

/// The tailnets the user has added, and which one the app connects through. Kept in the Keychain
/// (auth keys and Mac tokens are in them); each tailnet's node state (its keys and login) in its
/// own folder under Application Support, which removing the tailnet deletes.
@MainActor
final class TailnetStore: ObservableObject {
    static let shared = TailnetStore()

    @Published private(set) var profiles: [TailnetProfile]
    /// Nil: the phone's own network (the Tailscale app).
    @Published private(set) var activeID: UUID?
    /// How the active tailnet's node is doing, for the screen.
    @Published var status = ""
    /// Where to sign in, while the active tailnet's node is waiting for it.
    @Published var signInURL: URL?
    /// Runs on any change to which tailnet is used, or to the active one's node or Mac.
    var onActiveChange: (() -> Void)?

    private static let account = "tailnet-profiles"
    private static let activeKey = "activeTailnet"

    private init() {
        profiles = Self.loadProfiles()
        activeID = UserDefaults.standard.string(forKey: Self.activeKey).flatMap(UUID.init)
        if let id = activeID, !profiles.contains(where: { $0.id == id }) { activeID = nil }
    }

    var active: TailnetProfile? { profiles.first { $0.id == activeID } }

    func activate(_ id: UUID?) {
        guard id != activeID else { return }
        activeID = id
        status = ""
        signInURL = nil
        UserDefaults.standard.set(id?.uuidString, forKey: Self.activeKey)
        onActiveChange?()
    }

    func save(_ profile: TailnetProfile) {
        if let index = profiles.indices.first(where: { profiles[$0].id == profile.id }) {
            guard profiles[index] != profile else { return }
            profiles[index] = profile
        } else {
            profiles.append(profile)
        }
        persist()
        if profile.id == activeID { onActiveChange?() }
    }

    func remove(_ id: UUID) {
        profiles.removeAll { $0.id == id }
        persist()
        TailnetNode.forgetState(for: id)
        if id == activeID { activate(nil) }
    }

    /// Forget this phone's login to a tailnet: the next connection signs in afresh.
    func signOut(_ id: UUID) {
        TailnetNode.forgetState(for: id)
        if id == activeID { onActiveChange?() }
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(profiles) else { return }
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: Self.account]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }

    private static func loadProfiles() -> [TailnetProfile] {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: account,
                                    kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return [] }
        return (try? JSONDecoder().decode([TailnetProfile].self, from: data)) ?? []
    }

    nonisolated static func stateDirectory(for id: UUID) -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("Tailnets", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
    }
}
