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
        var phase = "旧库快照"
        do {
            try SafeStorage.preserveOldLibrary(pool,directory:dir)
            let saved = try XCTUnwrap(FileManager.default.contentsOfDirectory(at:dir.appendingPathComponent("升级前备份"),includingPropertiesForKeys:nil).first { $0.pathExtension == "sqlite" })
            phase = "let db = try AppDatabase(pool)"
            let db = try AppDatabase(pool)
            phase = "try db.save(Highlight(text:\"升级后\"))"
            try db.save(Highlight(text:"升级后"))
            phase = "let current = try BackupService.backupNow(db:db,directory:dir)"
            let current = try BackupService.backupNow(db:db,directory:dir)
            phase = "try FullBackupService.verifyDatabaseArchive(current)"
            try FullBackupService.verifyDatabaseArchive(current)
            phase = "try FullBackupService.verifyDatabaseArchive(saved)"
            try FullBackupService.verifyDatabaseArchive(saved)
            XCTAssertNotNil(BackupInfo.read(saved))
            XCTAssertNotNil(BackupInfo.read(current))
            for url in [saved,current] {
                XCTAssertFalse(FileManager.default.fileExists(atPath:url.path+"-wal"))
                XCTAssertFalse(FileManager.default.fileExists(atPath:url.path+"-shm"))
            }
            phase = "try db.restore(from:saved)"
            try db.restore(from:saved)
            XCTAssertEqual(try db.highlights().map(\.text),["旧版原文"])
            phase = "try db.restore(from:current)"
            try db.restore(from:current)
            XCTAssertEqual(try db.highlights().count,2)
        } catch { XCTFail("\(phase) · \(String(reflecting:error))") }
    }

    func testLargeLibrary() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["KR_SCALE"] == "1")
        let db = try AppDatabase(DatabaseQueue())
        let start = Date()
        try await db.writer.write { d in
            try d.execute(sql:"""
            CREATE TEMP TABLE nums(n INTEGER PRIMARY KEY);
            INSERT INTO nums WITH RECURSIVE seq(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM seq WHERE i<1000000) SELECT i FROM seq;
            INSERT INTO highlight(text,tags,createdAt,updatedAt) SELECT '中国思想史的学术札记'||n,'["思想史","经学"]','2026-01-01','2026-01-01' FROM nums WHERE n<=500000;
            INSERT INTO card(front,back,state,due,createdAt,updatedAt) SELECT '题目'||n,'答案','review','2026-01-01','2026-01-01','2026-01-01' FROM nums WHERE n<=200000;
            INSERT INTO idea_note(title,body,createdAt,updatedAt) SELECT '观点'||n,'[[观点1]]','2026-01-01','2026-01-01' FROM nums WHERE n<=50000;
            INSERT INTO self_test_log(setKey,kind,recordId,result,at) SELECT 'exam','highlight',n,1,'2026-01-01' FROM nums;
            INSERT INTO source(title,createdAt) SELECT '书目'||n,'2026-01-01' FROM nums WHERE n<=50000;
            INSERT INTO card_media(name,data) SELECT 'scan-'||n||'.png',X'89504E470D0A1A0A0000000D49484452000000010000000108060000001F15C4890000000B4944415478DA636000020000050001E9FADCD80000000049454E44AE426082' FROM nums WHERE n<=100000;
            DROP TABLE nums;
            """)
        }
        try await db.writer.write { try AppDatabase.syncNoteKeys($0) }
        let counts = try await db.writer.read { db in
            try ["highlight","card","idea_note","source","card_media","self_test_log"].map { table in
                try Int.fetchOne(db,sql:"SELECT COUNT(*) FROM " + table) ?? 0
            }
        }
        XCTAssertEqual(counts,[500000,200000,50000,50000,100000,1000000])
        print("SCALE counts",counts)
        print("SCALE seed seconds",Date().timeIntervalSince(start))
        let t = Date()
        for _ in 0..<50 {
            XCTAssertNotNil(try db.nextExamCard(now:Date(timeIntervalSince1970:1797000000),learningOnly:false,limits:DailyLimitSettings(newPerDay:10,reviewsPerDay:50)))
        }
        print("SCALE mean card query ms",Date().timeIntervalSince(t)*20)
        let a = Date()
        let sampled = try db.drawExamIDs(now:Date(),count:20,excluding:[],multipliers:[:])
        XCTAssertEqual(Set(sampled).count,20)
        print("SCALE weighted sample ms",Date().timeIntervalSince(a)*1000)
        let b = Date()
        _ = try db.saveIdeaNote(id:2000,title:"观点2000",body:"[[观点3]]")
        print("SCALE linked note save ms",Date().timeIntervalSince(b)*1000)
        let pages = try await db.ideaNoteSummaries(limit:60)
        XCTAssertEqual(pages.count,60)
        let t2 = Date()
        while try db.indexBatch() {}
        print("SCALE background indexing seconds",Date().timeIntervalSince(t2))
        for term in ["仁","学术","札记499999"] {
            let start = Date()
            let results = try await db.globalSearch(query:term,kind:.highlight)
            let expected = term == "仁" ? 0 : (term == "学术" ? 500000 : 1)
            XCTAssertEqual(results.first?.total,expected)
            print("SCALE search",term,Date().timeIntervalSince(start)*1000,"ms")
        }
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

extension V650ScaleTests {
    func testWeightedSampleMatchesOriginal() throws {
        let db = try AppDatabase(DatabaseQueue())
        let now = Date(timeIntervalSince1970:1797000000)
        var src = Source(title:"古籍")
        src.reviewWeight = 0.37
        let id = try db.save(src).id
        for i in 1...153 {
            var h = Highlight(sourceId:i%2==0 ? id : nil,text:"摘录\(i)",isFavorite:i%7==0,isDiscarded:i%11==0,
                              lastSurfacedAt:now.addingTimeInterval(-86400*Double(i)),createdAt:now)
            h.frequency = (i%3)-1
            try db.save(h)
        }
        let (all,weights) = try db.reviewCandidates(tag:nil)
        let excluded: Set<Int64> = [3,8,9]
        let bias: [Int64:Double] = [10:2.0,12:0.25]
        for n in [0,1,10,35,300] {
            let scheduler = ReviewScheduler(config:.init(dailyCount:n,masteryLimit:0))
            var rng = SeededGenerator.forDay(now)
            let result = scheduler.makeSession(highlights:all.filter { !excluded.contains($0.id ?? -1) },
                                                sourceWeights:weights,multipliers:bias,now:now,using:&rng)
            let actual = try db.drawExamIDs(now:now,count:n,excluding:excluded,multipliers:bias)
            XCTAssertEqual(actual,result.all.compactMap(\.id))
        }
    }

    func testMergedArchiveAndIntegrity() throws {
        let db = try AppDatabase(DatabaseQueue())
        _ = try db.createNotebook(title:"归档笔记")
        _ = try db.mergeIntoIdeaNotes()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:dir) }
        let saved = try BackupService.backupNow(db:db,directory:dir)
        try FullBackupService.verifyDatabaseArchive(saved)
        let bad = dir.appendingPathComponent("bad.sqlite")
        try Data("invalid".utf8).write(to:bad)
        XCTAssertThrowsError(try SafeStorage.verify(bad))
    }
}

extension V650ScaleTests {
    func testShortSearchRecentPageAndOlderMatches() async throws {
        let db = try AppDatabase(DatabaseQueue())
        try await db.writer.write { d in
            try d.execute(sql: """
                CREATE TEMP TABLE sample(n INTEGER PRIMARY KEY);
                INSERT INTO sample WITH RECURSIVE seq(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM seq WHERE i<1200) SELECT i FROM seq;
                INSERT INTO highlight(text,createdAt,updatedAt)
                  SELECT CASE WHEN n<=600 THEN '學術仁' ELSE '學術' END,'2026-01-01','2026-01-01' FROM sample;
                INSERT INTO card(front,back,state,due,createdAt,updatedAt)
                  SELECT '學術','答案','review','2026-01-01','2026-01-01','2026-01-01' FROM sample;
                INSERT INTO idea_note(title,body,createdAt,updatedAt)
                  SELECT '观点'||n,'學術','2026-01-01','2026-01-01' FROM sample;
                DROP TABLE sample;
                """)
        }
        while try db.indexBatch() {}
        try await db.writer.write { d in
            for table in ["highlight","card","idea_note"] {
                try d.execute(sql: "UPDATE " + table + " SET deletedAt='2026-01-02' WHERE id=1199")
            }
        }
        for kind in [GlobalSearchKind.highlight, .card, .note] {
            for offset in [0,20,500,512,1198,1199,2000] {
                let page = try await db.globalSearch(query:"学术",kind:kind,offset:offset)
                XCTAssertEqual(page.first?.total,1199)
                let ids = (1...1200).reversed().filter { $0 != 1199 }.dropFirst(offset).prefix(20).map { Int64($0) }
                XCTAssertEqual(page.first?.items.map { $0.target.recordID },ids)
            }
        }
        let old = try await db.globalSearch(query:"仁",kind:.highlight)
        XCTAssertEqual(old.first?.total,600)
        XCTAssertEqual(old.first?.items.first?.target.recordID,600)
        try await db.writer.write { d in
            try d.execute(sql:"UPDATE highlight SET text='仁' WHERE id=1200")
        }
        for _ in 0..<2 {
            let latest = try await db.globalSearch(query:"仁",kind:.highlight)
            XCTAssertEqual(latest.first?.total,601)
            XCTAssertEqual(latest.first?.items.first?.target.recordID,1200)
            let fewer = try await db.globalSearch(query:"学术",kind:.highlight)
            XCTAssertEqual(fewer.first?.total,1198)
            XCTAssertEqual(fewer.first?.items.first?.target.recordID,1198)
            while try db.indexBatch() {}
        }
    }

    @MainActor
    func testBackgroundSessionCancellationAndResume() async throws {
        let defaults = UserDefaults.standard
        let key = ReviewSessionRecord.key(theme:nil)
        let keys = [key, ExamFresh.sessionKey, ExamFresh.perDayKey, SettingsKeys.dailyCount, ExamSettings.minutesKey]
        let before = keys.map { defaults.object(forKey:$0) }
        defer { for (k,v) in zip(keys,before) { defaults.set(v,forKey:k) } }
        for k in keys { defaults.removeObject(forKey:k) }
        defaults.set(3,forKey:SettingsKeys.dailyCount)
        let db = try AppDatabase(DatabaseQueue())
        for i in 1...10 { try db.save(Highlight(text:"学而\(i)")) }
        let store = LibraryStore(db:db)
        let cancelled = Task { try await store.prepareTodayReviewSession() }
        cancelled.cancel()
        do { try await cancelled.value; XCTFail("已取消的任务不能保存日课") }
        catch is CancellationError {}
        XCTAssertNil(ReviewSessionRecord.load(key:key))
        XCTAssertNil(ExamFresh.Session.load())
        async let first: Void = store.prepareTodayReviewSession()
        async let second: Void = store.prepareTodayReviewSession()
        _ = try await (first,second)
        var saved = try XCTUnwrap(ReviewSessionRecord.load(key:key))
        XCTAssertEqual(saved.regularIds.count,3)
        XCTAssertEqual(saved.day,ExamFresh.Session.load()?.day)
        saved.position = 2
        saved.save(key:key)
        try await store.prepareTodayReviewSession()
        XCTAssertEqual(try store.todayReviewSession().position,2)
        XCTAssertEqual(store.examPaper().highlights.compactMap(\.id), Array(saved.regularIds.suffix(1)))
    }
}
