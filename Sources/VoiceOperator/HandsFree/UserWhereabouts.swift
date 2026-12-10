import Foundation
import os

/// Where the user is — at the Mac, or on their phone — and so where speech
/// for them goes. Voice Operator's to keep, the one answer every consumer
/// shares (2026-12-07): Spaceterm no longer decides which device "holds"
/// Control, it speaks to the user and this says where that is.
///
/// The last place the user talked from wins:
/// - a Fn dictation, or words heard hands-free on the Mac's microphone: the Mac;
/// - Voice Operator's phone app turning hands-free on, or words heard on its
///   stream: the phone;
/// - a consumer saying so (`POST /v1/user/here`): Spaceterm, when the user
///   types to Control at the Mac or taps a microphone button on the phone.
final class UserWhereabouts: @unchecked Sendable {
    static let shared = UserWhereabouts()

    enum Place: Equatable, Sendable {
        case mac
        /// Voice Operator's phone app, by the device name its speaker connection gave.
        case phone(String)

        var description: String {
            switch self {
            case .mac: "mac"
            case .phone(let name): "phone:\(name)"
            }
        }
    }

    private let state = OSAllocatedUnfairLock<(place: Place, why: String, since: Date)>(initialState: (.mac, "start", Date()))
    /// The phone app's speaker connection, when one is up: its device name.
    private let phoneSpeaker = OSAllocatedUnfairLock<String?>(initialState: nil)
    var log: (String) -> Void = { Log.log($0) }
    /// The place changed, from any thread: the Mac lets the AirPods' microphone go while the user is on the phone.
    var onChange: (Place) -> Void = { _ in }

    var place: Place { state.withLock { $0.place } }

    func here(_ place: Place, why: String) {
        let changed = state.withLock { current -> Bool in
            let changed = current.place != place
            current = (place, why, Date())
            return changed
        }
        if changed {
            log("user: on the \(place.description) (\(why))")
            onChange(place)
        }
    }

    /// The phone app's speaker connected (`name`) or went (nil).
    func phoneSpeakerConnected(_ name: String?) {
        phoneSpeaker.withLock { $0 = name }
        // Where speech plays may have changed with it.
        onChange(place)
    }

    /// Where speech for the user plays now: the phone app's speaker when the user is on the phone
    /// and it is connected, else the Mac.
    var speechTarget: Place {
        let place = self.place
        guard case .phone = place, let speaker = phoneSpeaker.withLock({ $0 }) else { return .mac }
        return .phone(speaker)
    }

    /// For `/v1/status`.
    func snapshot() -> [String: Any] {
        let (place, why, since) = state.withLock { ($0.place, $0.why, $0.since) }
        return ["place": place.description, "why": why, "since": Int(since.timeIntervalSince1970 * 1000),
                "phoneSpeaker": phoneSpeaker.withLock { $0 } ?? NSNull(), "speechTarget": speechTarget.description]
    }

    /// `"mac"` or `"phone"` from `POST /v1/user/here`; a phone needs its speaker connected to be named.
    static func parse(_ device: String, phoneSpeaker: String?) -> Place? {
        switch device {
        case "mac": return .mac
        case "phone": return .phone(phoneSpeaker ?? "phone")
        default: return nil
        }
    }

    func parse(_ device: String) -> Place? { Self.parse(device, phoneSpeaker: phoneSpeaker.withLock { $0 }) }
}

/// Speech for the user, wherever they are (`UserWhereabouts.speechTarget`): the
/// phone app's speaker, or the Mac's speakers. `client` is the consumer
/// speaking, for its voice and for cut-ins.
enum UserSpeech {
    /// The client name Voice Operator's phone app gives its speaker connection.
    static let phoneClient = "voiceoperator"

    enum Outcome {
        case device(DeviceSpeech.Speak)
        case mac(SpeechJobManager.Result?)
    }

    /// The sonar on the phone app while an agent works on an answer — thinking, or its voice being
    /// made — if the user is on the phone. The app stops it when the speech starts (or after a minute).
    /// Every consumer's wait for its voice gets it (`speak`); one thinking first says so itself:
    /// Operator here, Earwig and Spaceterm over `POST /v1/user/pending-tone`.
    static func working() {
        // The speaker off, nothing is coming: no sonar for it.
        guard HandsFreeService.shared.speakerOn else { return }
        HandsFreeService.shared.toPhoneSpeakerLater(["type": "pending-tone", "on": true, "tone": "sonar"])
    }

    /// The only way speech reaches the user (2026-12-08): a consumer says what, and this says where —
    /// a reply and its sign-off always in the same place. `signOff`: "Juniper out." itself.
    static func speak(parts: [SpeechJobManager.Part], client: String?, signOff: Bool = false) async -> Outcome {
        // What an agent said, for the phone app's transcript (`Conversation`) — heard or not. Not a
        // sign-off ("Juniper out."): that is the radio's, not the agent's.
        if !signOff {
            let jobsMuted = await SpeechJobManager.shared.isMuted
            let muted = !HandsFreeService.shared.speakerOn || jobsMuted
            Conversation.shared.agentSaid(parts.map(\.text).joined(separator: " "), client: client ?? "unknown", unheard: muted)
        }
        // Muted — the speaker off ("Operator, stop talking", "lock"), or Mute Speech — nothing plays
        // anywhere: the Mac's queue refuses it, and a sonar the consumer started for it stops.
        if !HandsFreeService.shared.speakerOn {
            // Refused here too: the Mac's queue is muted on the main thread, a moment later.
            HandsFreeService.shared.toPhoneSpeakerLater(["type": "pending-tone", "on": false])
            return .mac(.init(id: "", state: .cancelledByClient, playbackState: nil, characterOffset: 0,
                              error: "speech_muted", version: 0))
        }
        if await SpeechJobManager.shared.isMuted {
            HandsFreeService.shared.toPhoneSpeakerLater(["type": "pending-tone", "on": false])
            return .mac(await SpeechJobManager.shared.enqueue(parts: parts, client: client, signOff: signOff))
        }
        if case .phone(let device) = UserWhereabouts.shared.speechTarget {
            // Its voice is being made: the sonar until the first sentence plays. And whose it is, for
            // the app to say ("Earwig speaking") while it plays.
            working()
            HandsFreeService.shared.toPhoneSpeakerLater(["type": "speaking", "client": client ?? NSNull()])
            let spoken = await DeviceSpeech.shared.speak(parts: parts, client: phoneClient, device: device, speaker: client,
                                                         signOff: signOff)
            if case .accepted = spoken { return .device(spoken) }
            // Gone between the check and the call: the Mac instead.
        } else if case .phone = UserWhereabouts.shared.place, let other = DeviceSpeech.shared.latestDevice() {
            // On a phone without Voice Operator's app listening: a page there that plays speech (Spaceterm's).
            let spoken = await DeviceSpeech.shared.speak(parts: parts, client: other.client, device: other.device,
                                                         speaker: client, signOff: signOff)
            if case .accepted = spoken { return .device(spoken) }
        }
        return .mac(await SpeechJobManager.shared.enqueue(parts: parts, client: client, signOff: signOff))
    }

    /// Say it, and return once it has been said (or `timeout` seconds have passed).
    static func speakAndWait(parts: [SpeechJobManager.Part], client: String?, timeout: Double = 6) async {
        let outcome = await speak(parts: parts, client: client)
        guard let id = self.id(outcome) else { return }
        if DeviceSpeech.owns(id) {
            _ = await DeviceSpeech.shared.status(id: id, wait: timeout)
        } else {
            _ = await SpeechJobManager.shared.wait(id: id, seconds: UInt64(timeout))
        }
    }

    /// The job's id, wherever it went.
    static func id(_ outcome: Outcome) -> String? {
        switch outcome {
        case .device(.accepted(let result)): return result.id
        case .device: return nil
        case .mac(let result): return result?.id
        }
    }
}
