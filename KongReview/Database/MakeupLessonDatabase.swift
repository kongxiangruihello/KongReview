import Foundation
import GRDB
import KongReviewCore

struct MakeupLessonQuestion: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable { case highlight, card, note, block, question, answer }
    var kind: Kind
    var id: Int64
}

struct MakeupLessonProgress: Codable, Equatable, Sendable {
    var questions: [MakeupLessonQuestion]
    var answers: [SelfTestResult] = []

    var reconstructed: Bool?
    var waived: [MakeupLessonQuestion]?
    var answeredAt: [Date?]?
    /// 原任务日已有有效作答；当剩余未答题全部失效豁免时，允许直接进入待确认。
    var taskDayAnswered: Bool?
    var next: MakeupLessonQuestion? { questions.dropFirst(answers.count).first }
    var isComplete: Bool { answers.count == questions.count && (!questions.isEmpty || taskDayAnswered == true) }
    static func key(_ day: String) -> String { "lesson.makeup.v2." + day }
}

enum MakeupLessonContent {
    case highlight(Highlight)
    case card(Card)
    case note(IdeaNote)
    case reading(String, String)
}

extension AppDatabase {
    static func makeupLessonProgress(_ db: Database, day: String) throws -> MakeupLessonProgress? {
        guard let data = try Data.fetchOne(db, sql: "SELECT payload FROM app_progress WHERE key IN (?1,?2) ORDER BY key=?1 DESC LIMIT 1",
                                           arguments: [MakeupLessonProgress.key(day),"exam.makeup."+day]) else { return nil }
        let lesson = try JSONDecoder().decode(MakeupLessonProgress.self, from: data)
        guard lesson.answers.count <= lesson.questions.count,
              Set(lesson.questions).count == lesson.questions.count,
              lesson.answeredAt == nil || lesson.answeredAt?.count == lesson.answers.count else {
            throw CheckinMakeupError(message:"补做记录与题单不一致，已停止写入。")
        }
        return lesson
    }

    /// 只读统计路径使用：保留数据库 I/O 错误上报，但跳过单日损坏或格式异常的历史补做记录。
    static func makeupLessonProgressIfValid(_ db: Database, day: String) throws -> MakeupLessonProgress? {
        do { return try makeupLessonProgress(db, day: day) }
        catch is CheckinMakeupError, is DecodingError { return nil }
    }

    private static func saveMakeupLesson(_ lesson: MakeupLessonProgress, db: Database, day: String, now: Date) throws {
        let data = try JSONEncoder().encode(lesson)
        try db.execute(sql: """
            INSERT INTO app_progress(key, payload, updatedAt) VALUES (?, ?, ?)
            ON CONFLICT(key) DO UPDATE SET payload = excluded.payload, updatedAt = excluded.updatedAt
            """, arguments: [MakeupLessonProgress.key(day), data, now])
    }

    /// 旧版只保留最后一次抽题；没有当日题单时，按当日计划和当时已入库的材料重排。
    func prepareMakeupLesson(day: String, review: ReviewSessionRecord? = nil, now: Date = Date()) throws -> MakeupLessonProgress {
        try writer.write { db in
            try Self.validateMakeupDay(db, day: day, now: now)
            let plan = try Self.dailyPlan(db, day: day)
            if plan?.lessonDone == true { return MakeupLessonProgress(questions: []) }
            var lesson = try Self.makeupLessonProgress(db, day: day)
                ?? Self.reconstructMakeupLesson(db, day: day, plan: plan, review: review)
            var waived = lesson.waived ?? []
            let answered = Array(lesson.questions.prefix(lesson.answers.count))
            let pending = try lesson.questions.dropFirst(lesson.answers.count).filter {
                if try Self.makeupContent(db, question: $0) != nil { return true }
                waived.append($0)
                return false
            }
            lesson.questions = answered + pending
            lesson.waived = waived
            guard !lesson.questions.isEmpty || lesson.taskDayAnswered == true else {
                throw CheckinMakeupError(message: "这一天没有可补做的题目，暂不能补签。")
            }
            try Self.saveMakeupLesson(lesson, db: db, day: day, now: now)
            return lesson
        }
    }

    func answerMakeupLesson(day: String, question: MakeupLessonQuestion, result: SelfTestResult, now: Date = Date()) throws -> MakeupLessonProgress {
        try writer.write { db in
            try Self.validateMakeupDay(db, day: day, now: now)
            guard var lesson = try Self.makeupLessonProgress(db, day: day), lesson.next == question,
                  try Self.makeupContent(db, question: question) != nil else {
                throw CheckinMakeupError(message: "这道题已变化，请重新打开这一天的补做日课。")
            }
            var times = lesson.answeredAt ?? Array<Date?>(repeating:nil,count:lesson.answers.count)
            times.append(now)
            lesson.answeredAt = times
            lesson.answers.append(result)
            try Self.saveMakeupLesson(lesson, db: db, day: day, now: now)
            return lesson
        }
    }

    /// 使用原题 ID 读取完整题面，不从今日队列重新抽题。
    func makeupExamQuestion(_ question: MakeupLessonQuestion, day: String) throws -> ExamQuestion? {
        let id = question.id
        switch question.kind {
        case .card, .highlight:
            switch try makeupContent(question: question) {
            case .card(let card): return .card(card)
            case .highlight(let h):
                return .highlight(h, ExamHighlightMode.pick(for: h, day: Self.bounds(day: day).0))
            default: return nil
            }
        case .note:
            return try revisitNoteItem(id: id).map { .note($0) }
        case .block:
            return try revisitBlockItem(id: id).map { .block($0) }
        case .answer:
            return try answerItem(id: id).map { .answer($0) }
        case .question:
            return try writer.read { db -> ExamQuestion? in
                guard let row = try Row.fetchOne(db, sql: """
                    SELECT q.title, q.detail, q.status, q.pinned, q.createdAt, r.lastReviewedAt
                    FROM question q LEFT JOIN question_review r ON r.questionId = q.id
                    WHERE q.id = ?
                    """, arguments: [id]) else { return nil }
                let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM question_material WHERE questionId = ?", arguments: [id]) ?? 0
                let ids = try Int64.fetchAll(db, sql: "SELECT recordId FROM question_material WHERE questionId = ? AND kind = 'highlight'", arguments: [id])
                return .question(RevisitQuestionItem(id: id, title: row["title"], detail: row["detail"] ?? "",
                    status: Question.Status(rawValue: row["status"]) ?? .open, materialCount: count,
                    highlightIDs: Set(ids), lastReviewedAt: row["lastReviewedAt"], createdAt: row["createdAt"],
                    pinned: row["pinned"]))
            }
        }
    }

    func makeupContent(question: MakeupLessonQuestion) throws -> MakeupLessonContent? {
        try writer.read { try Self.makeupContent($0, question: question) }
    }

    private static func makeupContent(_ db: Database, question: MakeupLessonQuestion) throws -> MakeupLessonContent? {
        switch question.kind {
        case .highlight:
            guard let item = try Highlight.fetchOne(db, key: question.id), !item.isDeleted, !item.isDiscarded else { return nil }
            return .highlight(item)
        case .card:
            guard let item = try Card.fetchOne(db, key: question.id), item.deletedAt == nil, !item.isSuspended else { return nil }
            return .card(item)
        case .block:
            guard let text = try String.fetchOne(db,sql:"SELECT text FROM notebook_block WHERE id=? AND kind='text' AND trim(text)!=''",arguments:[question.id]) else { return nil }
            return .reading("笔记 · " + String(Markdown.plainText(fromHTML:Markdown.richHTML(text)).prefix(12)) + "…",text)
        case .question:
            guard let row = try Row.fetchOne(db,sql:"SELECT title,detail FROM question WHERE id=?",arguments:[question.id]) else { return nil }
            return .reading(row["title"],row["detail"] ?? "")
        case .answer:
            guard let a = try Self.answerItem(db,id:question.id) else { return nil }
            return .reading(a.title,a.answer + "\n" + (a.noteBody ?? ""))
        case .note:
            guard let item = try IdeaNote.fetchOne(db, key: question.id), item.deletedAt == nil else { return nil }
            return .note(item)
        }
    }

    private static func reconstructMakeupLesson(_ db: Database, day: String, plan: DailyCheckPlan?, review: ReviewSessionRecord?) throws -> MakeupLessonProgress {
        if let archived = try archive(db,day:day) {
            let status = try remainingStatus(db, archive: archived, plan: plan)
            return MakeupLessonProgress(questions: status.questions, reconstructed: false,
                                        taskDayAnswered: status.hadTaskDayAnswers ? true : nil)
        }
        let (start, end) = bounds(day: day)
        let defaults = UserDefaults.standard
        let testedHighlights = Set(try Int64.fetchAll(db, sql: """
            SELECT recordId FROM self_test_log WHERE kind = 'highlight' AND at >= ? AND at < ?
            """, arguments: [start, end]))
        let testedNotes = Set(try Int64.fetchAll(db, sql: """
            SELECT recordId FROM self_test_log WHERE kind = 'note' AND at >= ?1 AND at < ?2
            UNION SELECT recordId FROM revisit_log WHERE kind = 'note' AND at >= ?1 AND at < ?2
            """, arguments: [start, end]))
        let testedCards = Set(try Int64.fetchAll(db, sql: """
            SELECT cardId FROM review_event WHERE kind = 'card' AND cardId IS NOT NULL AND at >= ? AND at < ?
            """, arguments: [start, end]))
        var rng = SeededGenerator.forDay(start)
        let highlights: [Int64]
        if let review, review.day == day {
            let candidates = review.regularIds + review.masteryIds
            if candidates.isEmpty {
                highlights = []
            } else {
                let marks = Array(repeating: "?", count: candidates.count).joined(separator: ",")
                var args: [any DatabaseValueConvertible] = candidates.map { $0 as any DatabaseValueConvertible }
                args.append(end)
                args.append(AnnotateSettings.minimumRawLength)
                let allowed = Set(try Int64.fetchAll(db, sql: """
                    SELECT h.id FROM highlight h LEFT JOIN source s ON h.sourceId = s.id
                    WHERE h.id IN (\(marks)) AND h.createdAt < ? AND h.deletedAt IS NULL AND h.isDiscarded = 0
                        AND COALESCE(s.reviewWeight, 1) > 0 AND length(h.text) < ?
                    """, arguments: StatementArguments(args)))
                highlights = candidates.filter { allowed.contains($0) }
            }
        } else {
            let count = plan?.due[DailyCheckGroup.review.rawValue] ?? (defaults.object(forKey:SettingsKeys.dailyCount) as? Int ?? 10)
            let priorityLimit = min(max(0, count / 2), AppDatabase.examRetestPerDay)
            let priority: [Int64]
            if priorityLimit > 0 {
                priority = try Int64.fetchAll(db, sql: """
                    SELECT l.recordId FROM self_test_log l
                    JOIN highlight h ON h.id = l.recordId
                    LEFT JOIN source s ON h.sourceId = s.id
                    WHERE l.kind='highlight' AND l.result=? AND l.at<?
                      AND h.createdAt<? AND h.deletedAt IS NULL AND h.isDiscarded=0
                      AND COALESCE(s.reviewWeight,1)>0 AND length(h.text)<?
                      AND NOT EXISTS(SELECT 1 FROM self_test_log t WHERE t.kind=l.kind AND t.recordId=l.recordId AND t.at>l.at AND t.at<?)
                    ORDER BY l.at,l.recordId LIMIT ?
                    """, arguments: [SelfTestResult.forgot.rawValue, Self.examRetestLatest(start),
                                     end, AnnotateSettings.minimumRawLength, start,
                                     priorityLimit + testedHighlights.count + 20])
            } else {
                priority = []
            }
            var seen = Set<Int64>()
            let first = Array(priority.filter { !testedHighlights.contains($0) && seen.insert($0).inserted }.prefix(priorityLimit))
            let rest = try Self.sampleHighlights(db, now: start, count: max(0, count - first.count),
                                                 excluding: testedHighlights.union(first), multipliers: [:],
                                                 allowed: nil, coverage: true,
                                                 createdBefore: end, maxTextLength: AnnotateSettings.minimumRawLength)
            highlights = first + rest
        }
        var cards = try Int64.fetchAll(db, sql: """
            SELECT id FROM card WHERE createdAt < ? AND deletedAt IS NULL AND isSuspended = 0 AND (state = 'new' OR due < ?)
            ORDER BY due, id
            """, arguments: [end, end])
        // 未留原卷的旧日子，仅在有历史卡片配额且缺题时，按之后最早的复习记录补足候选。
        if let target = plan?.due[DailyCheckGroup.cards.rawValue], target > testedCards.count,
           Set(cards).subtracting(testedCards).count < target - testedCards.count {
            let existing = Set(cards).union(testedCards)
            cards += try Int64.fetchAll(db,sql:"""
                SELECT c.id FROM review_event e JOIN card c ON c.id=e.cardId
                WHERE e.kind='card' AND e.at>=? AND c.createdAt<? AND c.deletedAt IS NULL AND c.isSuspended=0
                GROUP BY c.id ORDER BY MIN(e.at),c.id
                """,arguments:[end,end]).filter { !existing.contains($0) }
        }
        let notes = try Int64.fetchAll(db, sql: """
            SELECT id FROM idea_note WHERE createdAt < ? AND deletedAt IS NULL AND trim(body) != '' ORDER BY id
            """, arguments: [end]).shuffled(using: &rng)

        func queue(_ ids: [Int64], answered: Set<Int64>, group: DailyCheckGroup,
                   kind: MakeupLessonQuestion.Kind, fallback: Int) -> [MakeupLessonQuestion] {
            guard plan?.skipped.contains(group.rawValue) != true else { return [] }
            let target = plan?.due[group.rawValue] ?? fallback
            return Array(ids.lazy.filter { !answered.contains($0) }.prefix(max(0, target - answered.count))
                .map { MakeupLessonQuestion(kind: kind, id: $0) })
        }
        func revisitSlice(_ ids: [Int64], answered: Set<Int64>, kind: MakeupLessonQuestion.Kind, limit: Int) -> [MakeupLessonQuestion] {
            guard limit > 0 else { return [] }
            return Array(ids.lazy.filter { !answered.contains($0) }.prefix(max(0, limit - answered.count))
                .map { MakeupLessonQuestion(kind: kind, id: $0) })
        }
        var revisit = [MakeupLessonQuestion]()
        var completed = testedNotes.count
        let skipRevisit = plan?.skipped.contains(DailyCheckGroup.revisit.rawValue) == true
        let limits = RevisitLimits.saved()
        if !skipRevisit {
            revisit += revisitSlice(notes, answered: testedNotes, kind: .note, limit: limits.notes)
        }
        for kind in [MakeupLessonQuestion.Kind.block, .question, .answer] {
            let done = try Set(Int64.fetchAll(db, sql: "SELECT recordId FROM revisit_log WHERE kind=? AND at>=? AND at<?", arguments: [kind.rawValue, start, end]))
            completed += done.count
            guard !skipRevisit else { continue }
            let sql: String
            let quota: Int
            switch kind {
            case .block:
                sql = "SELECT id FROM notebook_block WHERE createdAt<? AND kind='text' AND length(trim(text))>=20 ORDER BY id"
                quota = limits.blocks
            case .question:
                sql = "SELECT id FROM question WHERE createdAt<? AND status IN ('open','lead') ORDER BY pinned DESC,id"
                quota = limits.questions
            default:
                sql = "SELECT id FROM question WHERE createdAt<? AND status='solved' AND solvedAt<? AND (trim(answer)!='' OR answerNoteId IS NOT NULL) ORDER BY id"
                quota = limits.answers
            }
            guard quota > 0 else { continue }
            let args: StatementArguments = kind == .answer ? [end, end] : [end]
            let ids = try Int64.fetchAll(db, sql: sql, arguments: args)
            revisit += revisitSlice(ids, answered: done, kind: kind, limit: quota)
        }
        revisit = LessonArchive.ordered(revisit)
        if let target = plan?.due[DailyCheckGroup.revisit.rawValue] {
            revisit = Array(revisit.prefix(max(0, target - completed)))
        }
        let groups = [
            queue(cards, answered: testedCards, group: .cards, kind: .card,
                  fallback: CardSettings.newPerDay + CardSettings.reviewsPerDay),
            queue(highlights, answered: testedHighlights, group: .review, kind: .highlight,
                  fallback: defaults.object(forKey: SettingsKeys.dailyCount) as? Int ?? 10),
            revisit,
        ]
        var questions = LessonArchive.ordered(groups.flatMap { $0 })
        if plan == nil, ExamSettings.minutes() > 0 {
            let totals = Dictionary(grouping:questions,by:{ $0.lane }).mapValues { $0.count }
            let budget = ExamBudget.plan(minutes:ExamSettings.minutes(),totals:totals,retests:0,day:day)
            var used = [ExamKind:Int]()
            questions = questions.filter { q in
                used[q.lane,default:0] += 1
                return used[q.lane,default:0] <= (budget.cap(q.lane) ?? 0)
            }
        }
        let hadTaskDayAnswers = !testedCards.isEmpty || !testedHighlights.isEmpty || completed > 0
        return MakeupLessonProgress(questions: questions, reconstructed: true,
                                    taskDayAnswered: hadTaskDayAnswers ? true : nil)
    }
}

extension AppDatabase {
    // 与真正打开补做时走同一条选题路径，只读，避免浏览热力图时提前锁定旧日题单。
    func makeupAvailability(day:String, review:ReviewSessionRecord? = nil) throws -> String {
        try writer.read { db in
            let plan = try Self.dailyPlan(db,day:day)
            if plan?.lessonDone == true { return "待确认" }
            let lesson = try Self.makeupLessonProgress(db,day:day)
                ?? Self.reconstructMakeupLesson(db,day:day,plan:plan,review:review)
            for q in lesson.questions.dropFirst(lesson.answers.count) {
                if try Self.makeupContent(db,question:q) != nil {
                    return lesson.answers.isEmpty ? (lesson.reconstructed == false ? "原题单" : "重建日课") : "继续补做"
                }
            }
            return (lesson.answers.isEmpty && lesson.taskDayAnswered != true) ? "无有效题目" : "待确认"
        }
    }
}
