import Foundation
import os

/// Voices given to hands-free consumers that asked for one at `hello`
/// (`"voice": "female"`, `"male"`, or a voice by name, as `"bf_lily"`, to keep
/// the one it had before re-registering): for a kind, a Kokoro voice picked at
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

    /// Whether `hello`'s `voice` can be met: a kind, or one of the voices by name.
    static func isValid(_ request: String) -> Bool {
        pools[request] != nil || pools.values.contains { $0.contains(request) } || request == KokoroSynthesizer.defaultVoiceID
    }

    /// The voice for `client`: `request` itself when it names a voice (a consumer
    /// re-registering asks for the one it had, whoever else has it), else one of
    /// that kind nobody else has while any is free. Nil for anything else.
    func assign(_ client: String, kind request: String) -> String? {
        guard let pool = Self.pools[request] else {
            guard Self.isValid(request) else { return nil }
            byClient.withLock { $0[client] = request }
            return request
        }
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
