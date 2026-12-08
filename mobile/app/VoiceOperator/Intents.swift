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

struct VoiceOperatorShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: StartHandsFreeIntent(),
                    phrases: ["\(.applicationName)", "Start \(.applicationName)", "\(.applicationName) hands-free", "Start hands-free in \(.applicationName)"],
                    shortTitle: "Start Hands-Free", systemImageName: "ear")
    }
}
