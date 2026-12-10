import Foundation

/// The phone app's record (its `Documents/events.jsonl`), as it sends it line by line:
/// `~/Library/Logs/VoiceOperator-phone.jsonl`, each line its event with `device` and `received`
/// added, so a morning on the phone can be read on the Mac (December 10: the phone was out of
/// devicectl's reach, and its record with it). Rotated to `.1` past 20 MB.
enum PhoneEventLog {
    static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/VoiceOperator-phone.jsonl")
    static let rotateBytes = 20_000_000
    private static let lock = NSLock()
    nonisolated(unsafe) private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func append(device: String, _ event: [String: Any], to url: URL = url) {
        var line = event
        line["device"] = device
        line["received"] = lock.withLock { iso.string(from: Date()) }
        guard JSONSerialization.isValidJSONObject(line),
              let data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]) else { return }
        lock.withLock {
            let fm = FileManager.default
            if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int, size > rotateBytes {
                let old = url.appendingPathExtension("1")
                try? fm.removeItem(at: old)
                try? fm.moveItem(at: url, to: old)
            }
            if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
            guard let handle = try? FileHandle(forWritingTo: url) else { return }
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data + Data([0x0A]))
        }
    }
}
