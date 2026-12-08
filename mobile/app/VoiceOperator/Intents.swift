import AppIntents
import CallKit
import Foundation

/// "Hey Siri, Voice Operator": opens the app (iOS opens no microphone from the background) and
/// turns hands-free on, and once it is listening Operator says "Listening." Already on, or a phone
/// call under way, and it changes nothing. Opening the app any other way never starts hands-free.
///
/// The app's only App Intent, and its one Siri phrase. Siri hears the app as "Voice" too
/// (`INAlternativeAppNames` in Info.plist), so the phrase `\(.applicationName) Operator` is
/// "Voice Operator" said as two words — the way "Hey Siri, Space term" works for Spaceterm.
struct StartHandsFreeIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Voice Operator"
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
            model.announceListeningWhenReady()
        }
        return .result()
    }
}

struct VoiceOperatorShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: StartHandsFreeIntent(),
                    phrases: ["\(.applicationName) Operator"],
                    shortTitle: "Open Voice Operator", systemImageName: "ear")
    }
}
