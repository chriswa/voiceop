import AppKit

/// The single, user-visible state of the Voice Operator, surfaced in the menu
/// bar. Drives both the icon tint and the status-item accessibility label.
///
/// The icon is a bullhorn (megaphone) silhouette: **orange while recording** (macOS's recording orange),
/// **yellow while transcribing**, **green while playing audio**, monochrome
/// otherwise (per product spec).
///
/// The raw value is the name reported by the loopback `/v1/status` endpoint.
enum OperatorStatus: String, Equatable {
    case idle
    case listening        // paste dictation capturing the mic    -> ORANGE
    case commandListening // Ctrl+Fn command dictation capturing   -> MAGENTA
    case transcribing     // audio sent, awaiting text                 -> YELLOW
    case pasting          // inserting text into the focused app
    case summarizing      // waiting on Claude/Haiku (any summary)  -> BLUE
    case requestingTTS    // fetching/synthesizing a clip          -> CYAN
    case speaking         // TTS is playing                        -> GREEN

    /// Tint for the bullhorn silhouette, or nil for the default monochrome
    /// (template) rendering.
    var tint: NSColor? {
        switch self {
        // macOS's own recording orange, the menu bar's microphone dot (December 7; it was red).
        case .listening:        return .systemOrange
        case .commandListening: return .magenta
        case .transcribing:     return .systemYellow
        case .summarizing:      return .systemBlue
        case .requestingTTS:    return .systemCyan
        case .speaking:         return .systemGreen
        case .idle, .pasting:   return nil
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .idle:             return "Voice Operator — idle"
        case .listening:        return "Voice Operator — listening"
        case .commandListening: return "Voice Operator — listening (command)"
        case .transcribing:     return "Voice Operator — transcribing"
        case .pasting:          return "Voice Operator — pasting"
        case .summarizing:      return "Voice Operator — summarizing"
        case .requestingTTS:    return "Voice Operator — fetching audio"
        case .speaking:         return "Voice Operator — speaking"
        }
    }
}

/// Hands-free on the Mac's microphone, as the menu-bar icon shows it while
/// nothing else is: listening for the trigger word (pale magenta), always
/// listening where no trigger word is needed (magenta — command mode's colour,
/// free since Ctrl+Fn became hands-free's, December 7), taking a dictation down
/// (orange, as a Fn dictation), and sending it (yellow, as transcribing). Speech, and anything a Fn dictation is doing,
/// wins over it: the icon goes back to hands-free's look when they are done.
enum HandsFreeLook: Equatable {
    case waiting, conversation, hearing, sending

    /// Pale magenta is magenta washed 42% of the way to white — any further and it vanishes on a light menu bar.
    var tint: NSColor? {
        switch self {
        case .hearing: return .systemOrange
        case .sending: return .systemYellow
        case .conversation: return NSColor(displayP3Red: 1, green: 0.18, blue: 0.78, alpha: 1)
        case .waiting: return NSColor(srgbRed: 1, green: 0.18 + 0.82 * 0.42, blue: 0.78 + 0.22 * 0.42, alpha: 1)
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .waiting: return "hands-free: say the trigger word"
        case .conversation: return "hands-free: listening, no trigger word needed"
        case .hearing: return "hands-free: taking your words down"
        case .sending: return "hands-free: transcribing"
        }
    }
}

extension DictationMode {
    /// The capture status this mode shows in the menu bar.
    var listeningStatus: OperatorStatus { self == .command ? .commandListening : .listening }
}
