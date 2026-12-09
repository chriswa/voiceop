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

    func testAGreetingBeforeTheWordStillAddressesIt() {
        let consumers = ["spaceterm": ["control"], "juniper": ["juniper"]]
        XCTAssertEqual(HandsFreePhrases.addressee(of: "Hey Control, is it done?", among: consumers), "spaceterm")
        XCTAssertEqual(HandsFreePhrases.addressee(of: "Okay Juniper", among: consumers), "juniper")
        XCTAssertNil(HandsFreePhrases.addressee(of: "Hey there Control", among: consumers))
        XCTAssertNil(HandsFreePhrases.addressee(of: "Hey", among: consumers))
        XCTAssertEqual(HandsFreePhrases.body("Hey Control, is it done?", words: ["control"]), "is it done?")
        XCTAssertEqual(HandsFreePhrases.body("Hey, what's up?", words: ["control"]), "Hey, what's up?")
    }

    private let op = ["operator", "operators"]
    private let withOperator = ["spaceterm": ["control", "patrol"], "earwig": ["earwig"], "operator": ["operator", "operators"]]

    private func command(_ text: String) -> HandsFreePhrases.OperatorCommand? {
        HandsFreePhrases.operatorCommand(text, operatorWords: op, consumers: withOperator)
    }

    func testOperatorCallsAnAgent() {
        XCTAssertEqual(command("Operator, call Control."), .call("spaceterm"))
        XCTAssertEqual(command("Operator call Patrol"), .call("spaceterm"))
        XCTAssertEqual(command("Okay Operator, call Earwig."), .call("earwig"))
        XCTAssertEqual(command("Operator, okay, call Earwig."), .call("earwig"))
        XCTAssertEqual(command("Operator, call Control please."), .call("spaceterm"))
        XCTAssertEqual(command("Operator, call Control, um, thank you."), .call("spaceterm"))
        for text in ["Operator, call.", "Operator, call Kevin.",
                     "Operator, call Operator.", "Control, call Earwig.", "Call Control."] {
            XCTAssertNil(command(text), text)
        }
    }

    func testWhatIsSaidAfterTheCallIsForTheAgentCalled() {
        // December 8: a minute's message after "Operator call control." went to Operator, and was lost.
        XCTAssertEqual(command("Operator call control. Okay, no, we're still getting shortcuts."),
                       .call("spaceterm", message: "Okay, no, we're still getting shortcuts."))
        XCTAssertEqual(command("Operator, call Earwig, what's the weather"), .call("earwig", message: "What's the weather"))
        XCTAssertEqual(command("Okay Operator, okay, call Control — the build broke."), .call("spaceterm", message: "The build broke."))
        XCTAssertNil(command("Operator, call Kevin, the build broke."))
    }

    func testOperatorPassesAMessageOnWithoutMovingAttention() {
        // December 8: "Operator, tell control that …" went to Operator, which could only say it couldn't.
        XCTAssertEqual(command("Operator, tell control that I also want Beth to add a feature."),
                       .tell("spaceterm", message: "I also want Beth to add a feature."))
        XCTAssertEqual(command("Operator, ask Earwig what time it is"), .tell("earwig", message: "What time it is"))
        XCTAssertEqual(command("Okay Operator, tell Patrol, the build broke."), .tell("spaceterm", message: "The build broke."))
        for text in ["Operator, tell Control.", "Operator, tell Control please.", "Operator, tell Kevin hi.",
                     "Operator, tell me a joke.", "Operator, ask Control that"] {
            XCTAssertNil(command(text), text)
        }
    }

    func testMicCheck() {
        for text in ["ping", "Ping.", "mic check", "Mike check.", "MIC check", "M-I-C check", "M-I-K-E check",
                     "Okay, mic check", "microphone check", "Mick check"] {
            XCTAssertTrue(OperatorAgent.isMicCheck(text), text)
        }
        for text in ["check the mic", "ping Control", "mic", "check"] {
            XCTAssertFalse(OperatorAgent.isMicCheck(text), text)
        }
    }

    func testTheMicrophoneAndTheSpeakerApart() {
        XCTAssertEqual(command("Operator, stop talking."), .stopTalking)
        XCTAssertEqual(command("Operator, stop listening."), .stopListening)
        XCTAssertEqual(command("Operator, speak only."), .speakOnly)
        XCTAssertEqual(command("Operator, speaking only"), .speakOnly)
        XCTAssertEqual(command("Operator, listen only."), .listenOnly)
        XCTAssertEqual(command("Okay Operator, listening only"), .listenOnly)
        typealias C = HandsFreePhrases.OperatorCommand
        XCTAssertEqual([C.lock, .stopTalking, .stopListening, .speakOnly, .listenOnly, .unlock].map(\.micLocked),
                       [true, nil, true, true, false, false])
        XCTAssertEqual([C.lock, .stopTalking, .stopListening, .speakOnly, .listenOnly, .unlock].map(\.speakerOn),
                       [false, false, nil, true, false, true])
    }

    func testOperatorHangsUp() {
        for text in ["Operator, hang up.", "Operator, disconnect.", "Operator, end call.", "Operator, end the call",
                     "Operators, hang up", "Okay Operator, hang up.", "Operator, um, disconnect"] {
            XCTAssertEqual(command(text), .hangUp, text)
        }
    }

    func testOperatorLocksAndUnlocks() {
        for text in ["Operator, lock.", "Operator, end conversation.", "Operator, and conversation", "Operator, end the conversation.",
                     "Operator, stop.", "Operator, stop conversation.", "Operator, shutdown.", "Operator, shut down",
                     "Okay Operator, lock.", "Operator locking.", "Operator, locked."] {
            XCTAssertEqual(command(text), .lock, text)
        }
        XCTAssertEqual(command("Operator unlock"), .unlock)
        XCTAssertEqual(command("Operator, um, unlock."), .unlock)
        XCTAssertEqual(command("Operator unlocking."), .unlock)
        XCTAssertEqual(command("Operator, unlocked."), .unlock)
    }

    func testOnlySaidToOperatorAndOnlyTheWholeUtterance() {
        for text in ["Lock.", "Unlock.", "Hang up.", "Stop talking.", "End conversation.", "Always listening.",
                     "Control, stop talking.", "Control, hang up.", "Operator, unlock the door.", "Operator, lock it",
                     "Operator.", "Operator, what's unlocked?", "Operator, stop talking to Kevin.", "Operator, okay okay, lock."] {
            XCTAssertNil(command(text), text)
        }
    }
}
