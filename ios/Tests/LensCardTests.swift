import XCTest
@testable import CodexDisplay

final class LensCardTests: XCTestCase {
    func testShortReplyPreservesWordsAndRemovesHiddenLayoutControls() {
        let card = LensCard(title: " \tCodex · Glasses\n", text: "CAMP\u{202e} 64\n \tBring\u{0000}tea.\u{202c}")
        XCTAssertEqual(card.title, "Codex · Glasses")
        XCTAssertEqual(card.body, "CAMP 64 Bring tea.")
    }

    func testExactFitNeedsNoContinuationCue() {
        let text = String(repeating: "a", count: 115)
        let card = LensCard(title: "Listening", text: text)
        XCTAssertEqual(card.title, "Listening")
        XCTAssertEqual(card.body, text)
    }

    func testLongReplyStopsBeforeTheNextWordAndPointsToThePhone() {
        let text = String(repeating: "lantern ", count: 20) + "Final item"
        let card = LensCard(title: "Codex · " + String(repeating: "Project ", count: 8), text: text)
        XCTAssertLessThanOrEqual(card.title.count, 26)
        XCTAssertTrue(card.title.hasSuffix("Project…"))
        XCTAssertLessThanOrEqual(card.body.count, 115)
        XCTAssertTrue(card.body.hasSuffix("lantern… More on iPhone"))
        XCTAssertTrue(text.hasSuffix("Final item"))
    }

    func testCountWideGlyphsAndKeepEmojiIntact() {
        for symbol in ["👩🏽‍🚀", "明"] {
            let card = LensCard(title: "Display", text: String(repeating: symbol, count: 80))
            XCTAssertTrue(card.body.hasSuffix("… More on iPhone"))
            XCTAssertTrue(card.body.hasPrefix(symbol))
            XCTAssertLessThanOrEqual(card.body.prefix(while: { String($0) == symbol }).count, 50)
        }
    }

    func testUnboundedGraphemeAndLongIdentifierDoNotOverflowOrSuggestAPartialCode() {
        for text in ["a" + String(repeating: "\u{0301}", count: 1_000), String(repeating: "7", count: 500)] {
            let card = LensCard(title: "", text: text)
            XCTAssertFalse(card.title.isEmpty)
            XCTAssertEqual(card.body, "Read the full reply on iPhone.")
        }
    }
}
