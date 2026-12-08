import Foundation
import Security

/// Voice Operator's phone app reaches this Mac over Tailscale (2026-12-07): a
/// TCP listener on the Mac's Tailscale address only — never the LAN or the
/// internet — speaking the hands-free socket's own protocol, after one line of
/// its own: `{"type":"auth","token":"…"}`. The token is made once and kept in
/// Application Support (`phone-token`, readable by this user only); the menu's
/// "Pair a Phone…" copies a `voiceoperator://pair?…` link carrying it, which the
/// phone app opens to remember the Mac.
///
/// Everything here is pure or file-backed; `HandsFreeService` owns the listener.
enum PhoneLink {
    static let port: UInt16 = 7395
    static let tokenURL = HistoryStore.supportDir.appendingPathComponent("phone-token")

    /// The pairing token, made on first use.
    static func token() -> String {
        if let data = try? Data(contentsOf: tokenURL), let text = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines), text.count >= 32 {
            return text
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        try? Data(token.utf8).write(to: tokenURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tokenURL.path)
        return token
    }

    /// Whether `given` is the token, compared in constant time.
    static func matches(_ given: String, token: String) -> Bool {
        let a = Array(given.utf8), b = Array(token.utf8)
        guard a.count == b.count, !b.isEmpty else { return false }
        var diff: UInt8 = 0
        for i in a.indices { diff |= a[i] ^ b[i] }
        return diff == 0
    }

    /// Whether an IPv4 address is in Tailscale's range, 100.64.0.0/10.
    static func isTailscale(_ octets: [UInt8]) -> Bool {
        octets.count == 4 && octets[0] == 100 && (octets[1] & 0xC0) == 64
    }

    /// The Mac's Tailscale IPv4 address, if Tailscale is up.
    static func tailscaleAddress() -> String? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(head) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let addr = entry.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let octets: [UInt8] = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                withUnsafeBytes(of: sin.pointee.sin_addr.s_addr) { Array($0) }
            }
            if isTailscale(octets) { return octets.map(String.init).joined(separator: ".") }
        }
        return nil
    }

    /// The link the phone app opens to pair: where this Mac is, and the token.
    static func pairingURL(host: String, port: UInt16 = port, token: String, name: String) -> URL? {
        var parts = URLComponents()
        parts.scheme = "voiceoperator"
        parts.host = "pair"
        parts.queryItems = [.init(name: "host", value: host), .init(name: "port", value: String(port)),
                            .init(name: "token", value: token), .init(name: "name", value: name)]
        return parts.url
    }
}
