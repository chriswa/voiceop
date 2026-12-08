import AppIntents
import Foundation

/// "Hey Siri, start Voice Operator": the app to the front (iOS opens no
/// microphone from the background) and hands-free on.
struct StartHandsFreeIntent: AppIntent {
    static let title: LocalizedStringResource = "Start Hands-Free"
    static let description = IntentDescription("Opens Voice Operator and turns hands-free on.")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        AppModel.shared.setHandsFree(true, why: "Siri")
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
                    phrases: ["Start \(.applicationName)", "\(.applicationName) hands-free", "Start hands-free in \(.applicationName)"],
                    shortTitle: "Start Hands-Free", systemImageName: "ear")
        AppShortcut(intent: GetLastDictationIntent(),
                    phrases: ["Get last dictation from \(.applicationName)"],
                    shortTitle: "Last Dictation", systemImageName: "doc.on.clipboard")
    }
}
