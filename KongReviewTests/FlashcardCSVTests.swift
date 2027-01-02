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

    func testAnswerSurvivesImportAndFlip() throws {
        let db = try AppDatabase(DatabaseQueue())
        let csv = try FlashcardCSV("序号,题干,正确答案,解析\n1,何谓仁,爱人,见《论语》")
        XCTAssertEqual(try db.importFlashcards(csv, defaultDeck: "甲"), 1)
        let card = try XCTUnwrap(db.cards().first)
        XCTAssertEqual(card.front, "何谓仁")
        XCTAssertEqual(card.back, "爱人")
        XCTAssertEqual(card.faces(using: nil).back, "爱人")
        XCTAssertTrue(CardWebView.page(front: card.front, back: card.back).contains("爱人"))
    }

    func testManualSelectionAndSafeRepair() throws {
        let db = try AppDatabase(DatabaseQueue())
        let old = try db.save(Card(deck:"甲", front:"学", tags:["旧"], state:.review, interval:12))
        _ = try db.save(Card(deck:"甲", front:"仁", back:"保留"))
        _ = try db.save(Card(deck:"甲", front:"礼"))
        _ = try db.save(Card(deck:"乙", front:"学"))
        let raw = try FlashcardCSV("编号,内容,空列,解说\n1,学,,习\n2,仁,,爱人\n3,礼,,一\n4,礼,,二\n5,新,,卡", allowMapping:true)
        let file = raw.remapped(.init(header:true, front:1, back:3, deck:-1, tags:-1))
        XCTAssertEqual(try db.fillMissingCSVAnswers(file, defaultDeck:"甲"),1)
        XCTAssertEqual(try db.fillMissingCSVAnswers(file, defaultDeck:"甲"),0)
        let cards = try db.cards()
        XCTAssertEqual(cards.count,4)
        let updated = try XCTUnwrap(cards.first { $0.id == old.id })
        XCTAssertEqual(updated.back,"习")
        XCTAssertEqual(updated.tags,["旧"])
        XCTAssertEqual(updated.interval,12)
        XCTAssertEqual(cards.first { $0.front == "仁" }?.back,"保留")
        XCTAssertEqual(cards.first { $0.front == "礼" }?.back,"")
        XCTAssertEqual(cards.first { $0.deck == "乙" }?.back,"")
    }

    func testCSVOpenedViaAnkiAndRepairJoinedFront() throws {
        let text = "问题,答案\n仁者如何？,\"爱人,知人\""
        XCTAssertTrue(ExportService.isPlainFlashcardCSV(text))
        XCTAssertFalse(ExportService.isPlainFlashcardCSV("#separator:comma\nA,B"))
        XCTAssertFalse(ExportService.isPlainFlashcardCSV("A\tB"))
        let legacy = AnkiNote.from(try AnkiTextImporter.parse(text), defaultDeck: "旧牌组")
        let old = try XCTUnwrap(legacy.last)
        XCTAssertEqual(old.back, "")
        let db = try AppDatabase(DatabaseQueue())
        _ = try db.importAnki([old])
        let file = try FlashcardCSV(text)
        XCTAssertEqual(try db.fillMissingCSVAnswers(file, defaultDeck:"旧牌组", splitJoined:true), 1)
        let cards = try db.cards()
        XCTAssertEqual(cards.count,1)
        XCTAssertEqual(cards.first?.front,"仁者如何？")
        XCTAssertEqual(cards.first?.back,"爱人,知人")
    }

    func testNumberAndTagsInFront() throws {
        let text = "编号,问题,答案,标签,牌组\r\n001,何谓仁？,\"爱人,克己复礼\",论语 儒家,新牌组"
        let notes = AnkiNote.from(try AnkiTextImporter.parse(text), defaultDeck:"旧牌组")
        let old = try XCTUnwrap(notes.last)
        XCTAssertEqual(old.front, "001,何谓仁？,爱人,克己复礼,论语 儒家,新牌组")
        XCTAssertEqual(old.back, "")
        let db = try AppDatabase(DatabaseQueue())
        let card = try db.save(Card(deck:"旧牌组", front:old.front, tags:["原标签"], state:.review, interval:15))
        let file = try FlashcardCSV(text)
        XCTAssertEqual(try db.fillMissingCSVAnswers(file, defaultDeck:"旧牌组", splitJoined:true),1)
        let updated = try XCTUnwrap(db.cards().first)
        XCTAssertEqual(updated.id,card.id)
        XCTAssertEqual(updated.interval,15)
        XCTAssertEqual(updated.deck,"旧牌组")
        XCTAssertEqual(updated.front,"何谓仁？")
        XCTAssertEqual(updated.back,"爱人,克己复礼")
        XCTAssertEqual(updated.tags,["原标签","论语","儒家"])
        XCTAssertEqual(try db.fillMissingCSVAnswers(file, defaultDeck:"旧牌组", splitJoined:true),0)
    }
}
