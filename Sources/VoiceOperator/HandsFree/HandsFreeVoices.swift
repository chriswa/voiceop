import Foundation
import os

/// Voices given to hands-free consumers that asked for one at `hello`
/// (`"voice": "female"` or `"male"`): a Kokoro voice of that kind picked at
/// random, avoiding those other connected consumers already have, so two
/// agents talking to the user do not sound alike. Kept until the consumer
/// disconnects. `POST /v1/speech` with `client` and no `voice` speaks in it.
final class HandsFreeVoices: Sendable {
    static let shared = HandsFreeVoices()

    /// Kokoro's voices by kind (`a`/`b`: American/British, `f`/`m`). The
    /// default voice (`af_heart`) is left out: the clipboard reader uses it.
    static let pools: [String: [String]] = [
        "female": ["af_alloy", "af_aoede", "af_bella", "af_jessica", "af_kore", "af_nova", "af_river", "af_sarah",
                   "af_sky", "bf_alice", "bf_emma", "bf_isabella", "bf_lily"],
        "male": ["am_adam", "am_echo", "am_eric", "am_fenrir", "am_liam", "am_michael", "am_onyx", "am_puck",
                 "bm_daniel", "bm_fable", "bm_george", "bm_lewis"],
    ]

    private let byClient = OSAllocatedUnfairLock<[String: String]>(initialState: [:])

    /// A voice of `kind` for `client`, one nobody else has while any is free.
    /// Nil for an unknown kind.
    func assign(_ client: String, kind: String) -> String? {
        guard let pool = Self.pools[kind] else { return nil }
        return byClient.withLock { taken in
            let inUse = Set(taken.filter { $0.key != client }.values)
            let free = pool.filter { !inUse.contains($0) }
            let voice = (free.isEmpty ? pool : free).randomElement()!
            taken[client] = voice
            return voice
        }
    }

    func release(_ client: String) { _ = byClient.withLock { $0.removeValue(forKey: client) } }

    func voice(for client: String) -> String? { byClient.withLock { $0[client] } }
}
