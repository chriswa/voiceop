import Foundation
import Network
#if canImport(Libtailscale)
import Libtailscale
#endif

/// The app's own device on a tailnet: libtailscale (tsnet) in-process, built by
/// `libtailscale.sh`. It needs no VPN and nothing from the Tailscale app, so
/// the phone can be on this tailnet and the Tailscale app's at once.
///
/// The links to the Mac (`MacLink`) reach the tailnet through the node's SOCKS5 proxy on loopback
/// (`proxyConfiguration`). Taken from Spaceterm's app (2026-12-11). libtailscale is built for the
/// device only (`libtailscale.sh`): in the simulator a node fails at once, saying so.
/// One node per connection: `start` once, `stop` when done with it.
final class TailnetNode {
    enum State: Equatable {
        case starting
        /// The control server wants the user to sign in, at this URL.
        case needsLogin(URL)
        case running(port: UInt16, password: String)
        case failed(String)
    }

    let profile: TailnetProfile
    /// Every change of state, on the main queue.
    var onState: ((State) -> Void)?

    init(profile: TailnetProfile) {
        self.profile = profile
    }

#if canImport(Libtailscale)
    /// One queue for every node, so that a node's close, the deletion of its
    /// state, and the next node's start happen in the order they were asked for.
    private static let queue = DispatchQueue(label: "tailnet-node")
    /// Open handles by tailnet; touched only on `queue`.
    private static var live: [UUID: tailscale] = [:]
    private var queue: DispatchQueue { Self.queue }
    /// libtailscale's handle; touched only on `queue`.
    private var handle: tailscale = -1
    private var stopped = false
    private var lastReported: State?
    /// `stop` has been called; read and written on the main queue only.
    private var cancelled = false

    func start() {
        queue.async { [self] in
            guard !stopped else { return }
            report(.starting)
            let dir = TailnetStore.stateDirectory(for: profile.id)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            handle = tailscale_new()
            Self.live[profile.id] = handle
            tailscale_set_dir(handle, dir.path)
            let name = profile.deviceName.trimmingCharacters(in: .whitespaces)
            tailscale_set_hostname(handle, name.isEmpty ? "voiceoperator-iphone" : name)
            if !profile.controlURL.isEmpty { tailscale_set_control_url(handle, profile.controlURL) }
            if !profile.authKey.isEmpty { tailscale_set_authkey(handle, profile.authKey) }
            // tsnet's own log, for when a tailnet will not come up. Go owns the
            // descriptor from here and closes it when the logger goes.
            let log = dir.appendingPathComponent("tailscale.log").path
            let fd = open(log, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
            tailscale_set_logfd(handle, fd >= 0 ? fd : -1)
            guard tailscale_start(handle) == 0 else {
                report(.failed(errorMessage()))
                return
            }
            poll()
        }
    }

    /// Call on the main queue: no report reaches `onState` after this.
    func stop() {
        cancelled = true
        queue.async { [self] in
            stopped = true
            if handle >= 0, Self.live[profile.id] == handle {
                tailscale_close(handle)
                Self.live[profile.id] = nil
            }
            handle = -1
        }
    }

    /// Forget a tailnet's login: close its node if one is open, then delete
    /// its state, so that nothing writes it back. Any node started after this
    /// signs in afresh.
    static func forgetState(for id: UUID) {
        queue.async {
            if let open = live.removeValue(forKey: id) { tailscale_close(open) }
            try? FileManager.default.removeItem(at: TailnetStore.stateDirectory(for: id))
        }
    }

#else
    func start() { DispatchQueue.main.async { [self] in onState?(.failed("this build has no libtailscale (the simulator)")) } }
    func stop() {}
    static func forgetState(for id: UUID) { try? FileManager.default.removeItem(at: TailnetStore.stateDirectory(for: id)) }
#endif

    /// The node's SOCKS5 proxy, for the links to the Mac.
    static func proxyConfiguration(port: UInt16, password: String) -> ProxyConfiguration {
        let proxy = ProxyConfiguration(socksv5Proxy: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!))
        proxy.applyCredential(username: "tsnet", password: password)
        return proxy
    }

    /// Whether the proxy still answers. iOS can take a suspended app's
    /// listening socket away; then the node has to be started again.
    static func proxyAnswers(port: UInt16) -> Bool {
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { return false }
        defer { close(sock) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }

#if canImport(Libtailscale)
    // MARK: - On `queue`

    /// Watch the backend until it is running, reporting a sign-in URL on the way.
    private func poll() {
        guard !stopped else { return }
        guard let status = statusJSON() else {
            queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.poll() }
            return
        }
        let backend = status["BackendState"] as? String ?? ""
        let authURL = (status["AuthURL"] as? String).flatMap { $0.isEmpty ? nil : URL(string: $0) }
        if backend == "Running" {
            loopback()
            return
        }
        if let authURL {
            report(.needsLogin(authURL))
        }
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.poll() }
    }

    private func loopback() {
        var addr = [CChar](repeating: 0, count: 64)
        var proxyCred = [CChar](repeating: 0, count: 33)
        var localCred = [CChar](repeating: 0, count: 33)
        guard tailscale_loopback(handle, &addr, addr.count, &proxyCred, &localCred) == 0 else {
            report(.failed(errorMessage()))
            return
        }
        let address = String(cString: addr)
        guard let port = address.split(separator: ":").last.flatMap({ UInt16($0) }) else {
            report(.failed("the tailnet node's proxy has no port: \(address)"))
            return
        }
        report(.running(port: port, password: String(cString: proxyCred)))
    }

    private func statusJSON() -> [String: Any]? {
        var out: UnsafeMutablePointer<CChar>?
        guard tailscale_status_json(handle, &out) == 0, let out else { return nil }
        defer { free(out) }
        let data = Data(bytes: out, count: strlen(out))
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private func errorMessage() -> String {
        var buf = [CChar](repeating: 0, count: 512)
        tailscale_errmsg(handle, &buf, buf.count)
        let message = String(cString: buf)
        return message.isEmpty ? "the tailnet node failed to start" : message
    }

    private func report(_ state: State) {
        guard state != lastReported else { return }
        lastReported = state
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.cancelled else { return }
            self.onState?(state)
        }
    }
#endif
}
