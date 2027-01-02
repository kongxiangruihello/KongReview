import XCTest
import GRDB
import KongReviewCore
@testable import KongReview

final class FlashcardCSVTests: XCTestCase {
    func testMappedColumnsAndQuotedFields() throws {
        let csv = try FlashcardCSV("\u{feff}标签,答案,牌组,问题\r\n\"#论语,经学 论语\",\"子曰：\"\"学而\"\"\r\n时习之\",儒学,\"何谓,学？\"\r\n,,空,无答案")
        XCTAssertTrue(csv.hasHeader)
        XCTAssertEqual(csv.invalid, [3])
        let first = try XCTUnwrap(csv.entries.first)
        XCTAssertEqual(first.front, "何谓,学？")
        XCTAssertEqual(first.back, "子曰：\"学而\"\n时习之")
        XCTAssertEqual(first.tags, ["论语","经学"])
        XCTAssertEqual(first.deck, "儒学")
    }

    func testInvalidFiles() {
        for text in ["", "Front,Back", "甲,", "问,答\n\"甲,乙", "甲,乙\"丙\"", "甲,乙,丙,丁,戊"] {
            XCTAssertThrowsError(try FlashcardCSV(text))
        }
    }

    func testImportIsIdempotent() throws {
        let db = try AppDatabase(DatabaseQueue())
        let old = try db.save(Card(deck: "甲", front: "学", back: "习", tags: ["旧"], state: .review, interval: 12))
        let file = try FlashcardCSV("学,习\n学,习,乙\n学,习,乙\n学,思")
        XCTAssertFalse(file.hasHeader)
        XCTAssertEqual(try db.importFlashcards(file, defaultDeck: "甲"), 2)
        XCTAssertEqual(try db.importFlashcards(file, defaultDeck: "甲"), 0)
        let all = try db.cards()
        XCTAssertEqual(all.count, 3)
        let original = try XCTUnwrap(all.first { $0.id == old.id })
        XCTAssertEqual(original.interval, 12)
        XCTAssertEqual(original.tags, ["旧"])
        let english = try FlashcardCSV("Back,Front,Tags,Deck\nB,A,tag,English")
        XCTAssertEqual(try db.importFlashcards(english, defaultDeck: "甲"), 1)
        XCTAssertEqual(try db.cards(deck: "English").first?.front, "A")
    }
}
