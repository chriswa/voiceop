import XCTest
@testable import VoiceOperator

final class ConversationTests: XCTestCase {
    private func temp() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("conversation-\(UUID().uuidString).jsonl")
    }

    func testBothWaysInOrderAndKeptAcrossLaunches() {
        let url = temp()
        defer { try? FileManager.default.removeItem(at: url) }
        let c = Conversation(fileURL: url)
        c.userSaid("Juniper, what's next?", to: "earwig")
        c.agentSaid("Two songs.", client: "earwig", unheard: false)
        c.agentSaid("  ", client: "earwig", unheard: false)
        c.agentSaid("Done.", client: "spaceterm", unheard: true)
        let again = Conversation(fileURL: url).recent()
        XCTAssertEqual(again.map(\.text), ["Juniper, what's next?", "Two songs.", "Done."], "nothing empty")
        XCTAssertEqual(again.map(\.from), ["user", "earwig", "spaceterm"])
        XCTAssertEqual(again.map(\.to), ["earwig", "user", "user"])
        XCTAssertEqual(again.last?.unheard, true)
        XCTAssertNil(again.first?.unheard)
        XCTAssertNil(again.first?.wire["unheard"])
    }

    func testKeptToTheLastThousand() {
        let url = temp()
        defer { try? FileManager.default.removeItem(at: url) }
        let c = Conversation(fileURL: url)
        for i in 0..<1300 { c.userSaid("\(i)", to: "earwig") }
        let again = Conversation(fileURL: url).recent(5000)
        XCTAssertLessThanOrEqual(again.count, Conversation.kept + Conversation.kept / 5)
        XCTAssertEqual(again.last?.text, "1299")
        XCTAssertEqual(c.recent(2).map(\.text), ["1298", "1299"])
    }
}
