import XCTest
import GRDB
import KongReviewCore
@testable import KongReview

final class V660LessonTests: XCTestCase {
    private let keys = [DailyCheckState.targetPercentKey, RevisitLimits.notesKey, RevisitLimits.blocksKey,
                        RevisitLimits.questionsKey, RevisitLimits.answersKey, SettingsKeys.dailyCount,
                        ExamSettings.minutesKey]
    private var saved: [String: Any] = [:]

    override func setUp() {
        super.setUp()
        for k in keys {
            if let v = UserDefaults.standard.object(forKey: k) { saved[k] = v }
            UserDefaults.standard.removeObject(forKey: k)
        }
    }

    override func tearDown() {
        for k in keys {
            if let v = saved[k] { UserDefaults.standard.set(v, forKey: k) } else { UserDefaults.standard.removeObject(forKey: k) }
        }
        super.tearDown()
    }

    private let today = Calendar.current.startOfDay(for:Date()).addingTimeInterval(36000)
    private var yesterday: Date { Calendar.current.date(byAdding:.day,value:-1,to:today)! }
    private var day: String { AppDatabase.revisitDay(yesterday) }

    func testFrozenCardIgnoresLaterReschedulingAndSeparatesDates() throws {
        let db = try AppDatabase(DatabaseQueue())
        let card = try db.save(Card(deck:"甲",front:"学",back:"习",state:.review,interval:3,due:yesterday))
        let id = try XCTUnwrap(card.id)
        _ = try db.dailyCheck(current:[.cards:DailyCheckCount(done:0,left:1)],groups:DailyCheckGroup.exam,rule:.lesson(handedIn:false),now:yesterday)
        try db.freezeLesson(ExamPaperState(nextCard:card),turn:0,budget:nil,now:yesterday)
        let future = today.addingTimeInterval(7*86400)
        try db.writer.write { try $0.execute(sql:"UPDATE card SET due=? WHERE id=?",arguments:[future,id]) }
        try db.freezeLesson(ExamPaperState(),turn:0,budget:nil,now:yesterday)
        XCTAssertEqual(try db.makeupAvailability(day:day),"原题单")
        let lesson = try db.prepareMakeupLesson(day:day,now:today)
        let q = try XCTUnwrap(lesson.next)
        XCTAssertEqual(q.id,id)
        let viewQuestion = try XCTUnwrap(db.makeupExamQuestion(q, day: day))
        let savedCard = try XCTUnwrap(db.card(id: id))
        XCTAssertEqual(viewQuestion, ExamPaperState(nextCard: savedCard).question(.card, day: yesterday))
        XCTAssertEqual(CardAnswer.allCases.count, 4)
        let finished = try db.answerMakeupLesson(day:day,question:q,result:.forgot,now:today)
        XCTAssertEqual(finished.answeredAt?.first ?? nil,today)
        XCTAssertThrowsError(try db.answerMakeupLesson(day:day,question:q,result:.remembered,now:today))
        XCTAssertEqual(try db.makeupAvailability(day:day),"待确认")
        try db.recordStreakBreak(day:day,reason:.travel,now:today)
        try db.makeUpCheckin(day:day,score:nil,note:"",now:today)
        XCTAssertThrowsError(try db.makeUpCheckin(day:day,score:nil,note:"",now:today))
        XCTAssertEqual(try db.dailyScore(day:day,now:today).mastery.bad,1)
        XCTAssertEqual(try db.lessonMetrics(now:today).makeup.bad,1)
        XCTAssertEqual(try db.lessonMetrics(now:today).repaired,1)
        XCTAssertEqual(try db.dailyScore(day:AppDatabase.revisitDay(today),now:today).mastery.total,0)
        XCTAssertEqual(try db.cards().first?.due,future)
        let bounds = AppDatabase.bounds(day:day)
        let totals = try db.writer.read { try AppDatabase.masteryByKind($0,start:bounds.0,end:bounds.1) }
        XCTAssertEqual(totals[.card]?.bad,1)
    }

    func testFirstAnswerSurvivesRelearn() throws {
        let db = try AppDatabase(DatabaseQueue())
        let id = try XCTUnwrap(db.save(Highlight(text:"仁者爱人")).id)
        try db.recordExamResult(kind:.gist,recordId:id,result:.forgot,now:today)
        try db.recordExamResult(kind:.source,recordId:id,result:.remembered,now:today.addingTimeInterval(3))
        XCTAssertEqual(try db.lessonMetrics(now:today).first,MasteryTally(bad:1))
        XCTAssertEqual(try db.examTally(now:today).good,1)
    }

    func testRotationAndLegacyDecoding() throws {
        typealias Q = MakeupLessonQuestion
        let qs = [Q(kind:.block,id:1),Q(kind:.answer,id:1),Q(kind:.card,id:1),Q(kind:.block,id:1)]
        XCTAssertEqual(LessonArchive.ordered(qs),[qs[2],qs[0],qs[1]])
        let data = Data(#"{"questions":[{"kind":"note","id":3}],"answers":[1]}"#.utf8)
        let old = try JSONDecoder().decode(MakeupLessonProgress.self,from:data)
        XCTAssertTrue(old.isComplete)
        XCTAssertNil(old.answeredAt)
    }

    func testInvalidQuestionIsExplicitAndNeverCreatesEmptyCheckin() throws {
        let db = try AppDatabase(DatabaseQueue())
        let h = try db.save(Highlight(text:"为政以德",createdAt:yesterday))
        _ = try db.dailyCheck(current:[.review:DailyCheckCount(done:0,left:1)],now:yesterday)
        try db.freezeLesson(ExamPaperState(highlights:[h]),turn:0,budget:nil,now:yesterday)
        try db.writer.write { try $0.execute(sql:"UPDATE highlight SET isDiscarded=1") }
        XCTAssertEqual(try db.makeupAvailability(day:day),"无有效题目")
        XCTAssertThrowsError(try db.prepareMakeupLesson(day:day,now:today))
        XCTAssertThrowsError(try db.makeUpCheckin(day:day,score:nil,note:"",now:today))
    }

    func testBlockAndQuestionContent() throws {
        let db = try AppDatabase(DatabaseQueue())
        let nb = try db.createNotebook(title:"经学",now:yesterday)
        let id = try XCTUnwrap(nb.id)
        let b = try db.insertBlocks([NotebookBlock(notebookId:id,position:1,kind:.text,text:"何谓仁？")],into:id,after:nil,now:yesterday)
        let q = try db.createQuestion(title:"学与习有何不同？",scopes:[(.notebook,id)],now:yesterday)
        let block = try db.makeupExamQuestion(.init(kind: .block, id: XCTUnwrap(b.first?.id)), day: day)
        let prompt = try db.makeupExamQuestion(.init(kind: .question, id: XCTUnwrap(q.id)), day: day)
        guard case .block(let item)? = block, case .question(let question)? = prompt else {
            return XCTFail("补做题面缺少原题类型")
        }
        XCTAssertEqual(item.notebookTitle, "经学")
        XCTAssertEqual(question.title, "学与习有何不同？")
        XCTAssertNotNil(try db.makeupContent(question:.init(kind:.block,id:try XCTUnwrap(b.first?.id))))
        XCTAssertNotNil(try db.makeupContent(question:.init(kind:.question,id:try XCTUnwrap(q.id))))
    }

    func testTargetIsNotACompletedMakeupAndProgressRecalculates() throws {
        let db = try AppDatabase(DatabaseQueue())
        let target = DailyCheckState.threshold
        let result = try db.dailyCheck(current:[.review:.init(done:target,left:100-target),.annotate:.init(done:0,left:5)],
            groups:DailyCheckGroup.exam,rule:.lesson(handedIn:true),now:yesterday)
        XCTAssertTrue(result.reached)
        XCTAssertEqual(result.coreDue,100)
        XCTAssertEqual(result.due,105)
        if target < 100 {
            XCTAssertThrowsError(try db.makeUpCheckin(day:day,score:nil,note:"",now:today))
        }
        try db.saveSelfScore(.four,note:"",now:yesterday)
        let changed = try db.dailyCheck(current:[.review:.init(done:target,left:200-target)],
            groups:DailyCheckGroup.exam,resnapshot:[.review],rule:.lesson(handedIn:false),now:yesterday)
        XCTAssertFalse(changed.reached)
        XCTAssertTrue(try db.checkinSummary(now:yesterday).todayChecked)
    }

    func testArchivedOrderSkipsAnsweredAndRecordsWaiver() throws {
        let db = try AppDatabase(DatabaseQueue())
        let rows = try ["甲","乙","丙"].map { try db.save(Highlight(text:$0,createdAt:yesterday)) }
        _ = try db.dailyCheck(current:[.review:.init(done:0,left:3)],now:yesterday)
        try db.freezeLesson(ExamPaperState(highlights:rows),turn:0,budget:nil,now:yesterday)
        try db.recordExamResult(kind:.gist,recordId:try XCTUnwrap(rows[0].id),result:.remembered,now:yesterday)
        let initial = try db.prepareMakeupLesson(day:day,now:today)
        XCTAssertEqual(initial.questions.map(\.id),rows.dropFirst().compactMap(\.id))
        _ = try db.answerMakeupLesson(day:day,question:try XCTUnwrap(initial.next),result:.partly,now:today)
        try db.writer.write { try $0.execute(sql:"UPDATE highlight SET isDiscarded=1 WHERE id=?",arguments:[rows[2].id]) }
        let resumed = try db.prepareMakeupLesson(day:day,now:today)
        XCTAssertTrue(resumed.isComplete)
        XCTAssertEqual(resumed.waived?.first?.id,rows[2].id)
        try db.makeUpCheckin(day:day,score:nil,note:"",now:today)
        XCTAssertEqual(try db.dailyScore(day:day,now:today).mastery,MasteryTally(good:1,mid:1))
    }

    /// 原任务日已有有效作答、仅剩余未答题全部失效时，应豁免并允许确认补签。
    func testTaskDayAnswerAllowsWaivingAllRemainingInvalidQuestions() throws {
        let db = try AppDatabase(DatabaseQueue())
        let rows = try ["甲", "乙"].map { try db.save(Highlight(text: $0, createdAt: yesterday)) }
        _ = try db.dailyCheck(current: [.review: .init(done: 0, left: 2)], groups: DailyCheckGroup.exam, rule: .lesson(handedIn: false), now: yesterday)
        try db.freezeLesson(ExamPaperState(highlights: rows), turn: 0, budget: nil, now: yesterday)
        try db.recordExamResult(kind: .gist, recordId: try XCTUnwrap(rows[0].id), result: .remembered, now: yesterday)
        try db.writer.write { try $0.execute(sql: "UPDATE highlight SET isDiscarded = 1 WHERE id = ?", arguments: [rows[1].id]) }
        XCTAssertEqual(try db.makeupAvailability(day: day), "待确认")
        let prepared = try db.prepareMakeupLesson(day: day, now: today)
        XCTAssertTrue(prepared.isComplete)
        XCTAssertTrue(prepared.questions.isEmpty)
        XCTAssertEqual(prepared.waived?.map(\.id), [try XCTUnwrap(rows[1].id)])
        try db.makeUpCheckin(day: day, score: nil, note: "", now: today)
        XCTAssertEqual(try db.checkinSummary(now: today).days[day]?.status, .makeup)
    }

    /// 重建日课的重温子类型应遵守各自限额（含 0 限额），不被总配额覆盖或挤掉解答题。
    func testReconstructedRevisitRespectsPerSubtypeLimitsAndZeroQuota() throws {
        UserDefaults.standard.set(0, forKey: RevisitLimits.notesKey)
        UserDefaults.standard.set(1, forKey: RevisitLimits.blocksKey)
        UserDefaults.standard.set(1, forKey: RevisitLimits.questionsKey)
        UserDefaults.standard.set(1, forKey: RevisitLimits.answersKey)
        let db = try AppDatabase(DatabaseQueue())
        let older = Calendar.current.date(byAdding: .day, value: -2, to: today)!
        try db.writer.write { conn in
            for i in 1...3 {
                try conn.execute(sql: "INSERT INTO idea_note(title, body, createdAt, updatedAt) VALUES (?, ?, ?, ?)",
                                 arguments: ["札记\(i)", "内容正文\(i)", older, older])
            }
        }
        let nb = try db.createNotebook(title: "笔记", now: older)
        let nbID = try XCTUnwrap(nb.id)
        _ = try db.insertBlocks([
            NotebookBlock(notebookId: nbID, position: 1, kind: .text, text: String(repeating: "学而时习之不亦说乎", count: 3)),
            NotebookBlock(notebookId: nbID, position: 2, kind: .text, text: String(repeating: "有朋自远方来不亦乐乎", count: 3)),
        ], into: nbID, after: nil, now: older)
        _ = try db.createQuestion(title: "未解一", scopes: [(.notebook, nbID)], now: older)
        _ = try db.createQuestion(title: "未解二", scopes: [(.notebook, nbID)], now: older)
        let solved = try db.createQuestion(title: "已解一", scopes: [(.notebook, nbID)], now: older)
        try db.writer.write { conn in
            try conn.execute(sql: "UPDATE question SET status = 'solved', answer = '明确解答内容', solvedAt = ? WHERE id = ?",
                             arguments: [older, try XCTUnwrap(solved.id)])
        }
        _ = try db.dailyCheck(current: [.revisit: .init(done: 0, left: 3)], groups: DailyCheckGroup.exam, rule: .lesson(handedIn: false), now: yesterday)
        let lesson = try db.prepareMakeupLesson(day: day, now: today)
        let kinds = lesson.questions.map(\.kind)
        XCTAssertFalse(kinds.contains(.note), "札记限额为 0 时不应重建出札记题")
        XCTAssertEqual(kinds.filter { $0 == .block }.count, 1)
        XCTAssertEqual(kinds.filter { $0 == .question }.count, 1)
        XCTAssertEqual(kinds.filter { $0 == .answer }.count, 1)
    }

    /// 历史损坏补做记录应阻断写路径，但不应拖垮只读成绩册与指标汇总。
    func testCorruptedHistoricalMakeupDoesNotBreakReadOnlyGradebook() throws {
        let db = try AppDatabase(DatabaseQueue())
        try db.writer.write { conn in
            try conn.execute(sql: "INSERT INTO daily_checkin(day, status, createdAt, updatedAt) VALUES (?, 'makeup', ?, ?)",
                             arguments: [day, today, today])
            let corrupted = Data(#"{"questions":[{"kind":"note","id":1},{"kind":"note","id":1}],"answers":[1]}"#.utf8)
            try conn.execute(sql: "INSERT INTO app_progress(key, payload, updatedAt) VALUES (?, ?, ?)",
                             arguments: ["exam.makeup." + day, corrupted, today])
        }
        XCTAssertThrowsError(try db.writer.read { try AppDatabase.makeupLessonProgress($0, day: day) })
        XCTAssertEqual(try db.dailyScore(day: day, now: today).mastery, MasteryTally())
        let bounds = AppDatabase.bounds(day: day)
        XCTAssertNoThrow(try db.writer.read { try AppDatabase.masteryByKind($0, start: bounds.0, end: bounds.1) })
        XCTAssertNoThrow(try db.lessonMetrics(now: today))
    }

    /// 首答按日聚合为单行存储，同时兼容读取 6.6.0 单题旧键且不重复计分。
    func testFirstGradeAggregatesPerDayAndReadsLegacy660Rows() throws {
        let db = try AppDatabase(DatabaseQueue())
        let h1 = try XCTUnwrap(db.save(Highlight(text: "子曰学而")).id)
        let h2 = try XCTUnwrap(db.save(Highlight(text: "有朋自远方来")).id)
        let todayKey = AppDatabase.revisitDay(today)
        try db.writer.write { conn in
            let legacy = try JSONEncoder().encode(SelfTestResult.partly)
            try conn.execute(sql: "INSERT INTO app_progress(key, payload, updatedAt) VALUES (?, ?, ?)",
                             arguments: ["lesson.first.\(todayKey).highlight.\(h1)", legacy, today])
        }
        // 同题同日再答不覆盖旧键，也不重复计数
        try db.recordExamResult(kind: .gist, recordId: h1, result: .remembered, now: today.addingTimeInterval(5))
        try db.recordExamResult(kind: .gist, recordId: h2, result: .forgot, now: today.addingTimeInterval(10))
        try db.recordExamResult(kind: .source, recordId: h2, result: .remembered, now: today.addingTimeInterval(15))
        XCTAssertEqual(try db.lessonMetrics(now: today).first, MasteryTally(good: 0, mid: 1, bad: 1))
        let v2Rows = try db.writer.read {
            try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM app_progress WHERE key GLOB 'lesson.first.v2.*'")
        }
        XCTAssertEqual(v2Rows, 1)
    }

    /// 流式抽样过滤创建时间与长文上限，并对未回顾/久未回顾摘录提高抽中权重。
    func testSampleHighlightsStreamingFiltersAndCoverage() throws {
        let db = try AppDatabase(DatabaseQueue())
        let older = Calendar.current.date(byAdding: .day, value: -10, to: today)!
        let validID = try XCTUnwrap(db.save(Highlight(text: "短摘录", createdAt: older)).id)
        _ = try db.save(Highlight(text: String(repeating: "长文", count: 600), createdAt: older))
        _ = try db.save(Highlight(text: "今日新录", createdAt: today))
        let picked = try db.writer.read {
            try AppDatabase.sampleHighlights($0, now: yesterday, count: 10, excluding: [], multipliers: [:],
                                             allowed: nil, coverage: true,
                                             createdBefore: AppDatabase.bounds(day: day).1,
                                             maxTextLength: AnnotateSettings.minimumRawLength)
        }
        XCTAssertEqual(picked, [validID])
    }

    /// 达标线支持参数显式传入并按整数比例精确判定边界。
    func testTargetPercentBoundaryAndIsolation() throws {
        let db = try AppDatabase(DatabaseQueue())
        let reached75 = try db.dailyCheck(current: [.review: .init(done: 3, left: 1)],
                                          groups: DailyCheckGroup.exam, rule: .lesson(handedIn: false),
                                          targetPercent: 75, now: yesterday)
        XCTAssertTrue(reached75.reached)
        XCTAssertEqual(reached75.targetPercent, 75)
        let missed80 = try db.dailyCheck(current: [.review: .init(done: 3, left: 1)],
                                         groups: DailyCheckGroup.exam, rule: .lesson(handedIn: false),
                                         targetPercent: 80, now: yesterday)
        XCTAssertFalse(missed80.reached)
        XCTAssertEqual(missed80.targetPercent, 80)
    }
}
