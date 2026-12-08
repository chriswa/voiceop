import XCTest
@testable import VoiceOperator

final class HandsFreePhrasesTests: XCTestCase {
    private let consumers = ["spaceterm": ["control", "patrol"], "home": ["jarvis"]]

    func testTheAddresseeIsTheFirstWordOnly() {
        XCTAssertEqual(HandsFreePhrases.addressee(of: "Control, what is", among: consumers), "spaceterm")
        XCTAssertEqual(HandsFreePhrases.addressee(of: "Control.", among: consumers), "spaceterm")
        XCTAssertEqual(HandsFreePhrases.addressee(of: "Jarvis, lights", among: consumers), "home")
        XCTAssertNil(HandsFreePhrases.addressee(of: "It is under control", among: consumers))
        XCTAssertNil(HandsFreePhrases.addressee(of: "Controller", among: consumers))
        XCTAssertNil(HandsFreePhrases.addressee(of: "", among: consumers))
    }

    func testAnAliasIsTheSameConsumer() {
        for heard in ["Patrol, what next", "patrol. What next", "Patrol"] {
            XCTAssertEqual(HandsFreePhrases.addressee(of: heard, among: consumers), "spaceterm", heard)
        }
        XCTAssertNil(HandsFreePhrases.addressee(of: "On patrol tonight", among: consumers))
    }

    func testControlsIsControl() {
        for heard in ["Control's Kevin done?", "Control\u{2019}s Kevin done?"] {
            XCTAssertEqual(HandsFreePhrases.addressee(of: heard, among: consumers), "spaceterm", heard)
        }
    }

    func testTheBodyIsWhatFollowsTheWord() {
        let words = ["control", "patrol"]
        XCTAssertEqual(HandsFreePhrases.body("Control, what is Kevin doing?", words: words), "what is Kevin doing?")
        XCTAssertEqual(HandsFreePhrases.body("  Patrol — tell Evan.", words: words), "tell Evan.")
        XCTAssertEqual(HandsFreePhrases.body("Control.", words: words), "")
        XCTAssertEqual(HandsFreePhrases.body("Control's Kevin done?", words: words), "Kevin done?")
        XCTAssertEqual(HandsFreePhrases.body("Yes, tell Evan.", words: words), "Yes, tell Evan.")
        XCTAssertEqual(HandsFreePhrases.body("Under control.", words: words), "Under control.")
    }

    func testWordsAlwaysListening() {
        XCTAssertTrue(HandsFreePhrases.judge("Yes.", consumers: consumers).words)
        XCTAssertTrue(HandsFreePhrases.judge("No, tell Evan.", consumers: consumers).words)
        let control = HandsFreePhrases.judge("Control.", consumers: consumers)
        XCTAssertTrue(control.words)
        XCTAssertEqual(control.addressee, "spaceterm")
    }

    func testFillerIsNotWords() {
        XCTAssertFalse(HandsFreePhrases.judge("Hmm.", consumers: [:]).words)
        XCTAssertFalse(HandsFreePhrases.judge("Uh, um", consumers: [:]).words)
        XCTAssertFalse(HandsFreePhrases.judge("", consumers: [:]).words)
    }

    func testIgnoredPhrasesComeOutWhole() {
        let ignored = ["thank you"]
        XCTAssertEqual(HandsFreePhrases.withoutIgnored(["thank", "you"], ignored: ignored), [])
        XCTAssertEqual(HandsFreePhrases.withoutIgnored(["thank", "kevin"], ignored: ignored), ["thank", "kevin"])
    }

    // MARK: - Commands

    private let words = ["control", "patrol"]

    func testAlwaysListening() {
        for text in ["Control, always listening.", "Control always listen", "Patrol, sidebar.", "Control, side bar!",
                     "Always listening", "Sidebar."] {
            XCTAssertEqual(HandsFreePhrases.command(text, words: words), .alwaysListening, text)
        }
    }

    func testStopListeningWithOrWithoutTheWord() {
        for text in ["Stop listening.", "stop listening", "Control, stop listening.", "STOP LISTENING!", "Control — stop listening"] {
            XCTAssertEqual(HandsFreePhrases.command(text, words: words), .stopListening, text)
        }
        for text in ["Stop listening to Kevin.", "Tell Kevin to stop listening.", "Stop.", "Listening", "",
                     "Control, control, stop listening", "Don't stop listening"] {
            XCTAssertNil(HandsFreePhrases.command(text, words: words), text)
        }
    }

    func testQuietPhrasesHoweverDictationWritesThem() {
        for text in ["Control, shutdown.", "Control shut down", "control. Shut down!", "Control — shut-down", "CONTROL, SHUTDOWN",
                     "Shutdown.", "Stop talking.", "Control, stop talking", "Stop conversation.", "Stop the conversation",
                     "End conversation.", "Control, end the conversation.", "Let me turn this off.", "Lemme turn this off",
                     "Let me turn this thing off.", "Control, let me turn this thing off",
                     "And conversation.", "Control, and conversation.", "And the conversation", "Okay, and conversation."] {
            XCTAssertEqual(HandsFreePhrases.command(text, words: words), .quiet, text)
        }
    }

    func testCommandsNeverInsideALongerRequest() {
        for text in ["Control, shut down the server.", "Did Kevin shut down the build?", "shutdown now",
                     "Control, shutdown, then tell Kevin", "", "Let me turn this off and on again.",
                     "let me turn this off for you", "So let me turn this off.", "Let me turn it off.",
                     "Control.", "Control, control.", "Stop talking to Kevin.", "Is it always listening?",
                     "Open the sidebar.", "And conversation with Ruth.", "Tea and conversation."] {
            XCTAssertNil(HandsFreePhrases.command(text, words: words), text)
        }
    }

    func testQuietWithoutAWord() {
        for heard in ["Let me turn this off.", "Lemme turn this thing off", "Stop talking", "End the conversation.", "Shutdown"] {
            XCTAssertEqual(HandsFreePhrases.wakeFreeQuiet(heard), .whole, heard)
        }
        for heard in ["Let me", "Let me turn", "let me turn this", "Lemme turn", "Stop", "Stop the", "End", "Shut"] {
            XCTAssertEqual(HandsFreePhrases.wakeFreeQuiet(heard), .start, heard)
        }
        XCTAssertEqual(HandsFreePhrases.wakeFreeQuiet("And conversation."), .whole)
        XCTAssertEqual(HandsFreePhrases.wakeFreeQuiet("And the"), .start)
        for heard in ["", "Let", "And", "Control.", "Control, let me turn this off.", "Let me think", "Stop it", "Ending",
                      "Let us turn", "Let me turn this off now", "Please let me", "Stop listening"] {
            XCTAssertNil(HandsFreePhrases.wakeFreeQuiet(heard), heard)
        }
    }

    func testAGreetingBeforeTheWordStillAddressesIt() {
        let consumers = ["spaceterm": ["control"], "juniper": ["juniper"]]
        XCTAssertEqual(HandsFreePhrases.addressee(of: "Hey Control, is it done?", among: consumers), "spaceterm")
        XCTAssertEqual(HandsFreePhrases.addressee(of: "Okay Juniper", among: consumers), "juniper")
        XCTAssertNil(HandsFreePhrases.addressee(of: "Hey there Control", among: consumers))
        XCTAssertNil(HandsFreePhrases.addressee(of: "Hey", among: consumers))
        XCTAssertEqual(HandsFreePhrases.body("Hey Control, is it done?", words: ["control"]), "is it done?")
        XCTAssertEqual(HandsFreePhrases.body("Hey, what's up?", words: ["control"]), "Hey, what's up?")
        XCTAssertEqual(HandsFreePhrases.command("Hey Control, stop talking.", words: ["control"]), .quiet)
    }

    func testALeadInBeforeAPhraseWithoutTheWord() {
        XCTAssertEqual(HandsFreePhrases.command("Okay, stop listening.", words: words), .stopListening)
        XCTAssertEqual(HandsFreePhrases.command("Um, stop listening.", words: words), .stopListening)
        XCTAssertEqual(HandsFreePhrases.command("OK stop listening", words: words), .stopListening)
        XCTAssertEqual(HandsFreePhrases.command("Hey, stop talking.", words: words), .quiet)
        XCTAssertEqual(HandsFreePhrases.command("Hi, always listening.", words: words), .alwaysListening)
        XCTAssertEqual(HandsFreePhrases.command("Control, okay, stop listening.", words: words), .stopListening)
        // Still the whole utterance, and one lead-in only.
        for text in ["Okay, stop listening to Kevin.", "Okay okay, stop listening.", "Okay.", "Um.",
                     "So, stop listening.", "Okay, tell Kevin to stop listening.", "Um, uh, stop talking."] {
            XCTAssertNil(HandsFreePhrases.command(text, words: words), text)
        }
        XCTAssertEqual(HandsFreePhrases.wakeFreeQuiet("Hey, stop talking."), .whole)
        XCTAssertEqual(HandsFreePhrases.wakeFreeQuiet("Okay, stop"), .start)
        XCTAssertEqual(HandsFreePhrases.wakeFreeQuiet("Um, let me turn this off."), .whole)
        for heard in ["Okay", "Um", "Okay, stop listening", "Okay, let me think"] {
            XCTAssertNil(HandsFreePhrases.wakeFreeQuiet(heard), heard)
        }
    }

    func testOperatorLockAndUnlock() {
        let op = ["operator"]
        XCTAssertEqual(HandsFreePhrases.lock("Operator, lock.", operatorWords: op), .lock)
        XCTAssertEqual(HandsFreePhrases.lock("Operator unlock", operatorWords: op), .unlock)
        XCTAssertEqual(HandsFreePhrases.lock("Okay Operator, unlock.", operatorWords: op), .unlock)
        XCTAssertEqual(HandsFreePhrases.lock("Operator, um, unlock.", operatorWords: op), .unlock)
        for text in ["Unlock.", "Lock", "Control, unlock", "Operator, unlock the door.", "Operator, lock it",
                     "Operator.", "Operator, what's unlocked?"] {
            XCTAssertNil(HandsFreePhrases.lock(text, operatorWords: op), text)
        }
    }
}

