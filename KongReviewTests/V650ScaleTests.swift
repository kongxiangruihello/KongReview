import XCTest
import GRDB
import KongReviewCore
@testable import KongReview

final class V650ScaleTests: XCTestCase {
    func testNotesAndHistoryMediaProtectedAfterPreview() throws {
        let db = try AppDatabase(DatabaseQueue())
        let past = Date().addingTimeInterval(-3 * 86400)
        try db.saveMedia(["a.png":Data([1]), "b.png":Data([2]), "c.png":Data([3]), "unused.png":Data([4])])
        let id = try XCTUnwrap(db.createIdeaNote(title:"甲", body:"旧文<img src=\"kr-media://media/a.png\">", now:past).id)
        _ = try db.saveIdeaNote(id:id,title:"甲",body:"新文<img src=\"kr-media://media/b.png\">")
        try db.setIdeaNoteDeleted(id,deleted:true)
        let preview = try db.unusedMedia(additionalMedia:[])
        XCTAssertEqual(preview,["unused.png","c.png"])
        _ = try db.createIdeaNote(title:"乙",body:"<img src=\"kr-media://media/c.png\">")
        try db.saveMedia(["later.png":Data([5])])
        XCTAssertEqual(try db.compact(approved:preview).mediaRemoved,1)
        for name in ["a.png","b.png","c.png","later.png"] { XCTAssertNotNil(try db.media(named:name)) }
    }
    func testRenameUnresolvedLinksAndPagination() async throws {
        let db = try AppDatabase(DatabaseQueue())
        let from = try XCTUnwrap(db.createIdeaNote(title:"甲",body:"[[學問]]").id)
        let target = try XCTUnwrap(db.createIdeaNote(title:"学问").id)
        func linked() throws -> Int64? {
            try db.writer.read { try Int64.fetchOne($0,sql:"SELECT toId FROM idea_note_link WHERE fromId=?",arguments:[from]) }
        }
        XCTAssertEqual(try linked(),target)
        _ = try db.saveIdeaNote(id:target,title:"经典",body:"")
        XCTAssertEqual(try linked(),target)
        try db.setIdeaNoteDeleted(target,deleted:true)
        XCTAssertNil(try linked())
        try db.setIdeaNoteDeleted(target,deleted:false)
        XCTAssertEqual(try linked(),target)
        let page = try await db.ideaNoteSummaries(limit:1,offset:1)
        XCTAssertEqual(page.count,1)
    }
    func testCardOrderMatchesScheduler() throws {
        let db = try AppDatabase(DatabaseQueue())
        let now = Date(timeIntervalSince1970:1797000000)
        for i in 0..<96 {
            var c = Card(deck:"组\(i%5)",front:"\(i)",back:"答案",due:now.addingTimeInterval(Double(i%6-2)*620),
                         createdAt:now.addingTimeInterval(Double(i%11)), updatedAt:now)
            c.state = [Card.State.new,.learning,.relearning,.review][i%4]
            c.isSuspended = i%7==0
            c.deletedAt = i%13==0 ? now : nil
            _ = try db.save(c)
        }
        let cards = try db.cards()
        for shift in [-100000,-1500,-600,0,60000] {
            let time = now.addingTimeInterval(Double(shift))
            for n in [0,3] {
                for r in [0,3] {
                    let settings = DailyLimitSettings(newPerDay:n,reviewsPerDay:r)
                    let ledger = try db.dailyLimitLedger(now:time,limits:settings)
                    for only in [false,true] {
                        let old = StudyQueue.next(from:only ? cards.filter { $0.state == .learning || $0.state == .relearning } : cards,
                                                  now:time,left:ledger.left)
                        XCTAssertEqual(try db.nextExamCard(now:time,learningOnly:only,limits:settings)?.id,old?.id)
                    }
                }
            }
        }
    }
    func testOldSnapshotAndPoolRestore() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:dir) }
        var config = Configuration()
        config.prepareDatabase { AppDatabase.registerFunctions($0) }
        let pool = try DatabasePool(path:dir.appendingPathComponent("live.sqlite").path,configuration:config)
        defer { try? pool.close() }
        let old = try AppDatabase(pool,upTo:"v30-notes-merge")
        try old.save(Highlight(text:"旧版原文"))
        try SafeStorage.preserveOldLibrary(pool,directory:dir)
        let saved = try XCTUnwrap(FileManager.default.contentsOfDirectory(at:dir.appendingPathComponent("升级前备份"),includingPropertiesForKeys:nil).first { $0.pathExtension == "sqlite" })
        let db = try AppDatabase(pool)
        try db.save(Highlight(text:"升级后"))
        let current = try BackupService.backupNow(db:db,directory:dir)
        try FullBackupService.verifyDatabaseArchive(current)
        try FullBackupService.verifyDatabaseArchive(saved)
        try db.restore(from:saved)
        XCTAssertEqual(try db.highlights().map(\.text),["旧版原文"])
        try db.restore(from:current)
        XCTAssertEqual(try db.highlights().count,2)
    }

    func testLargeLibrary() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["KR_SCALE"] == "1")
        let db = try AppDatabase(DatabaseQueue())
        let start = Date()
        try db.writer.write { d in
            try d.execute(sql:"""
            CREATE TEMP TABLE nums(n INTEGER PRIMARY KEY);
            INSERT INTO nums WITH RECURSIVE seq(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM seq WHERE i<200000) SELECT i FROM seq;
            INSERT INTO highlight(text,tags,createdAt,updatedAt) SELECT '中国思想史的学术札记'||n,'["思想史","经学"]','2026-01-01','2026-01-01' FROM nums;
            INSERT INTO card(front,back,state,due,createdAt,updatedAt) SELECT '题目'||n,'答案','review','2026-01-01','2026-01-01','2026-01-01' FROM nums WHERE n<=50000;
            INSERT INTO idea_note(title,body,createdAt,updatedAt) SELECT '观点'||n,'[[观点1]]','2026-01-01','2026-01-01' FROM nums WHERE n<=4000;
            INSERT INTO self_test_log(setKey,kind,recordId,result,at) SELECT 'exam','highlight',n,1,'2026-01-01' FROM nums;
            DROP TABLE nums;
            """)
        }
        print("SCALE seed seconds",Date().timeIntervalSince(start))
        let t = Date()
        for _ in 0..<50 {
            XCTAssertNotNil(try db.nextExamCard(now:Date(timeIntervalSince1970:1797000000),learningOnly:false,limits:DailyLimitSettings(newPerDay:10,reviewsPerDay:50)))
        }
        print("SCALE mean card query ms",Date().timeIntervalSince(t)*20)
        let a = Date()
        let pool = try db.examPool()
        XCTAssertEqual(pool.0.count,200000)
        print("SCALE candidate read ms",Date().timeIntervalSince(a)*1000)
        let b = Date()
        _ = try db.saveIdeaNote(id:2000,title:"观点2000",body:"[[观点3]]")
        print("SCALE linked note save ms",Date().timeIntervalSince(b)*1000)
    }
}

extension V650ScaleTests {
    func testIndexBeforeAfterEditsAndLiteralQueries() async throws {
        let db = try AppDatabase(DatabaseQueue())
        var s = try db.save(Source(title:"論語集注"))
        var h = try db.save(Highlight(sourceId:s.id,text:"<b>仁</b>者愛人",tags:["甲%_"]))
        var card = Card(front:"經學史",back:"<i>孟子</i>")
        card.sections = [CardSection(name:"經學",text:"正心誠意")]
        try db.save(card)
        _ = try db.createIdeaNote(title:"汉学",body:"儒家思想")
        func verify() async throws {
            for (term,kind) in [("仁",GlobalSearchKind.highlight),("爱人",.highlight),("论语集注",.highlight),
                                ("甲%_",.highlight),("诚意",.card),("正心诚意",.card),("儒家思想",.note)] {
                let result = try await db.globalSearch(query:term,kind:kind)
                XCTAssertEqual(result.first?.total,1,term)
            }
        }
        try await verify()
        while try db.indexBatch() {}
        try await verify()
        h.text = "学而时习之"
        s.title = "新书名"
        try db.save(h)
        try db.save(s)
        for _ in 0..<2 {
            let old = try await db.globalSearch(query:"论语集注",kind:.highlight)
            let fresh = try await db.globalSearch(query:"新书名",kind:.highlight)
            XCTAssertEqual(old.first?.total,0)
            XCTAssertEqual(fresh.first?.total,1)
            while try db.indexBatch() {}
        }
    }
}
