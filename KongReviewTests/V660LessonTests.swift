import XCTest
import GRDB
import KongReviewCore
@testable import KongReview

final class V660LessonTests: XCTestCase {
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
}
