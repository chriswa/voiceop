import AppIntents
import CallKit
import Foundation

/// "Hey Siri, Voice Operator" (or "start Voice Operator"): the app to the front (iOS opens no
/// microphone from the background) and hands-free on. The only way besides the button that it
/// comes on; opening the app by hand never starts it. Already on, or a phone call under way, and
/// it changes nothing.
struct StartHandsFreeIntent: AppIntent {
    static let title: LocalizedStringResource = "Start Hands-Free"
    static let description = IntentDescription("Opens Voice Operator and turns hands-free on.")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        let model = AppModel.shared
        if model.handsFreeOn {
            model.record.write("siri-ignored", ["why": "hands-free is already on"])
        } else if CXCallObserver().calls.contains(where: { !$0.hasEnded }) {
            model.record.write("siri-ignored", ["why": "a phone call is under way"])
        } else {
            model.setHandsFree(true, why: "Siri")
        }
        return .result()
    }
}

/// The Action button's half of "Operator, dictate …": the words kept, for Shortcuts' own Copy to
/// Clipboard after it — iOS lets no app set the clipboard from the background, but a shortcut can.
struct GetLastDictationIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Last Dictation"
    static let description = IntentDescription("The words of the last \"Operator, dictate …\".")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let text = LastDictation.text ?? ""
        if !text.isEmpty { Cues.play("dictationCopied", on: AppModel.shared.engine) }
        return .result(value: text)
    }
}

struct VoiceOperatorShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: StartHandsFreeIntent(),
                    phrases: ["\(.applicationName)", "Start \(.applicationName)", "\(.applicationName) hands-free", "Start hands-free in \(.applicationName)"],
                    shortTitle: "Start Hands-Free", systemImageName: "ear")
        AppShortcut(intent: GetLastDictationIntent(),
                    phrases: ["Get last dictation from \(.applicationName)"],
                    shortTitle: "Last Dictation", systemImageName: "doc.on.clipboard")
    }
}
