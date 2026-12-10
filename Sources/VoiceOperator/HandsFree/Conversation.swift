import Foundation
import os

/// What passed between the user and the agents (2026-12-10), for the phone app's transcript: the
/// words hands-free sent an agent, and what each agent said for the user. Unlike `heard`, nothing
/// that reached no agent — no noise, no echo, no commands, nothing said while locked.
///
/// `conversation.jsonl` in Application Support, one entry a line, kept to the last `kept`. The
/// phone app asks for the latest (`{"type":"conversation"}`) and is sent each new one as it comes
/// (`conversation-entry`).
final class Conversation: @unchecked Sendable {
    static let shared = Conversation(fileURL: HistoryStore.supportDir.appendingPathComponent("conversation.jsonl"))

    struct Entry: Codable, Equatable, Sendable {
        /// Milliseconds since 1970.
        var at: Double
        /// `user`, or the agent's client name.
        var from: String
        /// The agent's client name, or `user`.
        var to: String
        var text: String
        /// Speech the user could not hear: the speaker was off when it was sent.
        var unheard: Bool?

        var wire: [String: Any] {
            var o: [String: Any] = ["at": at, "from": from, "to": to, "text": text]
            if unheard == true { o["unheard"] = true }
            return o
        }
    }

    static let user = "user"
    /// How many are kept, on disk and for the phone.
    static let kept = 1000

    /// Called with each new entry, on any thread.
    var onAppend: (@Sendable (Entry) -> Void)?

    private let fileURL: URL
    private let lock = OSAllocatedUnfairLock<[Entry]?>(initialState: nil)

    init(fileURL: URL) { self.fileURL = fileURL }

    func userSaid(_ text: String, to client: String) {
        append(Entry(at: Date().timeIntervalSince1970 * 1000, from: Self.user, to: client, text: text))
    }

    func agentSaid(_ text: String, client: String, unheard: Bool) {
        append(Entry(at: Date().timeIntervalSince1970 * 1000, from: client, to: Self.user, text: text,
                     unheard: unheard ? true : nil))
    }

    /// The last `count`, oldest first.
    func recent(_ count: Int = 300) -> [Entry] {
        lock.withLock { entries in Array(load(&entries).suffix(count)) }
    }

    private func append(_ entry: Entry) {
        let text = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        var trimmed = entry
        trimmed.text = text
        let entry = trimmed
        lock.withLock { entries in
            var all = load(&entries)
            all.append(entry)
            // Trimmed in steps, not every line: rewritten once it is a fifth over.
            if all.count > Self.kept + Self.kept / 5 {
                all.removeFirst(all.count - Self.kept)
                let data = all.compactMap { try? JSONEncoder().encode($0) }.reduce(into: Data()) { $0.append($1); $0.append(0x0A) }
                try? data.write(to: fileURL, options: .atomic)
            } else if let line = try? JSONEncoder().encode(entry) {
                appendLine(line + Data([0x0A]))
            }
            entries = all
        }
        onAppend?(entry)
    }

    private func load(_ entries: inout [Entry]?) -> [Entry] {
        if let entries { return entries }
        let text = (try? String(contentsOf: fileURL, encoding: .utf8)) ?? ""
        let loaded = text.split(separator: "\n").compactMap { try? JSONDecoder().decode(Entry.self, from: Data($0.utf8)) }
        entries = Array(loaded.suffix(Self.kept))
        return entries!
    }

    private func appendLine(_ data: Data) {
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: fileURL) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
    }
}
