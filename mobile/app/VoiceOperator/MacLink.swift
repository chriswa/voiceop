import Foundation
import Network
import Security

/// The Mac this phone is paired with: where Voice Operator listens for it over
/// Tailscale, and the token it says first (`PhoneLink` on the Mac).
struct PairedMac: Equatable, Codable {
    var host: String
    var port: UInt16
    var token: String
    var name: String

    /// From the Mac's `voiceoperator://pair?host=…&port=…&token=…&name=…` link.
    init?(url: URL) {
        guard url.scheme == "voiceoperator", url.host == "pair",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        guard let host = value("host"), !host.isEmpty, let token = value("token"), token.count >= 32 else { return nil }
        self.host = host
        self.port = value("port").flatMap(UInt16.init) ?? 7395
        self.token = token
        self.name = value("name") ?? host
    }

    /// Kept in the Keychain: the token is what lets anyone on the tailnet speak to Voice Operator.
    private static let account = "paired-mac"

    static func load() -> PairedMac? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: account,
                                    kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(PairedMac.self, from: data)
    }

    func save() {
        guard let data = try? JSONEncoder().encode(self) else { return }
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: Self.account]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }

    static func forget() {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: account] as CFDictionary)
    }
}

/**
 * One connection to Voice Operator on the Mac: newline-delimited JSON over
 * TCP, the token said first. Opened again after it drops, sooner at first and
 * then less often, for as long as it is wanted. `onOpen` fires once Voice
 * Operator has taken the token; only then do the protocol's own lines go.
 *
 * Main actor only.
 */
@MainActor
final class MacLink {
    let label: String
    var onOpen: (() -> Void)?
    var onClose: (() -> Void)?
    var onLine: ((String) -> Void)?
    var log: (String) -> Void = { _ in }
    private(set) var isOpen = false

    private var mac: PairedMac?
    /// The app's own tailnet node's SOCKS5 proxy (`TailnetNode`), when the Mac is on a tailnet the
    /// app joined itself; nil, the phone's own network (the Tailscale app's VPN).
    private var proxy: ProxyConfiguration?
    private var connection: NWConnection?
    private var buffer = Data()
    private var wanted = false
    private var attempt = 0
    private var retry: DispatchWorkItem?

    init(label: String) { self.label = label }

    func connect(to mac: PairedMac, proxy: ProxyConfiguration? = nil) {
        if connection != nil, mac != self.mac || proxy != nil || self.proxy != nil { drop(scheduleRetry: false) }
        self.mac = mac
        self.proxy = proxy
        wanted = true
        attempt = 0
        open()
    }

    func disconnect() {
        wanted = false
        retry?.cancel()
        retry = nil
        drop(scheduleRetry: false)
    }

    /// The link is dead though the socket has not said so (no acks): dropped, and tried again soon.
    func reconnect(why: String) {
        guard wanted, connection != nil else { return }
        log("\(label): \(why) — reconnecting")
        retry?.cancel()
        retry = nil
        attempt = 0
        drop(scheduleRetry: true)
    }

    /// Try now, not at the next retry: the app came to the front, the network changed.
    func nudge() {
        guard wanted, connection == nil else { return }
        retry?.cancel()
        retry = nil
        open()
    }

    func send(_ line: String) {
        guard isOpen, let connection else { return }
        connection.send(content: Data((line + "\n").utf8), completion: .contentProcessed { _ in })
    }

    private func open() {
        guard wanted, let mac, connection == nil, let port = NWEndpoint.Port(rawValue: mac.port) else { return }
        let parameters = NWParameters.tcp
        if let tcp = parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.enableKeepalive = true
            // A dead link noticed in seconds, not minutes (December 8: cues for the network
            // dropping). Hands-free's own watch is faster (`AppModel.watchLink`: audio unacked
            // for 2.5 s); this is for the link with nothing streaming: 2 s idle, then three
            // missed probes 1 s apart; 4 s of anything unacknowledged.
            tcp.keepaliveIdle = 2
            tcp.keepaliveInterval = 1
            tcp.keepaliveCount = 3
            tcp.connectionDropTime = 4
            tcp.noDelay = true
        }
        if let proxy {
            let context = NWParameters.PrivacyContext(description: "tailnet")
            context.proxyConfigurations = [proxy]
            parameters.setPrivacyContext(context)
        }
        let nw = NWConnection(host: NWEndpoint.Host(mac.host), port: port, using: parameters)
        connection = nw
        buffer = Data()
        nw.stateUpdateHandler = { [weak self, weak nw] state in
            MainActor.assumeIsolated {
                guard let self, let nw, self.connection === nw else { return }
                switch state {
                case .ready:
                    self.log("\(self.label): connected to \(mac.host):\(mac.port)\(self.proxy == nil ? "" : " through the app's tailnet")")
                    nw.send(content: Data((Self.json(["type": "auth", "token": mac.token]) + "\n").utf8),
                            completion: .contentProcessed { _ in })
                    self.receive(nw)
                case .waiting(let error):
                    self.log("\(self.label): waiting (\(error))")
                    self.drop(scheduleRetry: true)
                case .failed(let error):
                    self.log("\(self.label): failed (\(error))")
                    self.drop(scheduleRetry: true)
                case .cancelled:
                    break
                default:
                    break
                }
            }
        }
        // No route to the Mac at all (Wi-Fi gone, no signal): dropped now, not when TCP gives up.
        nw.viabilityUpdateHandler = { [weak self, weak nw] viable in
            MainActor.assumeIsolated {
                guard !viable, let self, let nw, self.connection === nw, self.isOpen else { return }
                self.log("\(self.label): no route to the Mac")
                self.drop(scheduleRetry: true)
            }
        }
        nw.start(queue: .main)
    }

    private func receive(_ nw: NWConnection) {
        nw.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self, weak nw] data, _, complete, error in
            MainActor.assumeIsolated {
                guard let self, let nw, self.connection === nw else { return }
                if let data { self.buffer.append(data); self.drain() }
                if complete || error != nil {
                    self.log("\(self.label): closed by the Mac")
                    self.drop(scheduleRetry: true)
                } else {
                    self.receive(nw)
                }
            }
        }
    }

    private func drain() {
        while let newline = buffer.firstIndex(of: 0x0A) {
            let lineData = buffer[buffer.startIndex..<newline]
            buffer.removeSubrange(buffer.startIndex...newline)
            guard let line = String(data: lineData, encoding: .utf8), !line.isEmpty else { continue }
            if !isOpen {
                // The first answer is to the token.
                if line.contains("\"authenticated\"") {
                    isOpen = true
                    attempt = 0
                    onOpen?()
                } else {
                    log("\(label): the Mac refused the token: \(line)")
                    drop(scheduleRetry: true)
                    return
                }
                continue
            }
            onLine?(line)
        }
    }

    private func drop(scheduleRetry: Bool) {
        let wasOpen = isOpen
        isOpen = false
        connection?.cancel()
        connection = nil
        if wasOpen { onClose?() }
        guard scheduleRetry, wanted else { return }
        // 1, 2, then every 3 s: the way back noticed soon after the network is.
        let delay = min(3, pow(2, Double(min(attempt, 5))))
        attempt += 1
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.retry = nil; self?.open() } }
        retry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    static func json(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}
