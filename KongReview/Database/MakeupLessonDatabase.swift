import Foundation
import GRDB
import KongReviewCore

struct MakeupLessonQuestion: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case highlight, card, note }
    var kind: Kind
    var id: Int64
}

struct MakeupLessonProgress: Codable, Equatable, Sendable {
    var questions: [MakeupLessonQuestion]
    var answers: [SelfTestResult] = []

    var next: MakeupLessonQuestion? { questions.dropFirst(answers.count).first }
    var isComplete: Bool { !questions.isEmpty && answers.count == questions.count }
    static func key(_ day: String) -> String { "exam.makeup." + day }
}

enum MakeupLessonContent {
    case highlight(Highlight)
    case card(Card)
    case note(IdeaNote)
}

extension AppDatabase {
    static func makeupLessonProgress(_ db: Database, day: String) throws -> MakeupLessonProgress? {
        guard let data = try Data.fetchOne(db, sql: "SELECT payload FROM app_progress WHERE key = ?",
                                           arguments: [MakeupLessonProgress.key(day)]) else { return nil }
        return try JSONDecoder().decode(MakeupLessonProgress.self, from: data)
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
            let answered = Array(lesson.questions.prefix(lesson.answers.count))
            let pending = try lesson.questions.dropFirst(lesson.answers.count).filter {
                try Self.makeupContent(db, question: $0) != nil
            }
            lesson.questions = answered + pending
            if lesson.questions.isEmpty {
                lesson = try Self.reconstructMakeupLesson(db, day: day, plan: plan, review: review)
            }
            guard !lesson.questions.isEmpty else {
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
            lesson.answers.append(result)
            try Self.saveMakeupLesson(lesson, db: db, day: day, now: now)
            return lesson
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
        case .note:
            guard let item = try IdeaNote.fetchOne(db, key: question.id), item.deletedAt == nil else { return nil }
            return .note(item)
        }
    }

    private static func reconstructMakeupLesson(_ db: Database, day: String, plan: DailyCheckPlan?, review: ReviewSessionRecord?) throws -> MakeupLessonProgress {
        let (start, end) = bounds(day: day)
        let defaults = UserDefaults.standard
        let testedHighlights = Set(try Int64.fetchAll(db, sql: """
            SELECT recordId FROM self_test_log WHERE kind = 'highlight' AND at >= ? AND at < ?
            """, arguments: [start, end]))
        let testedNotes = Set(try Int64.fetchAll(db, sql: """
            SELECT recordId FROM self_test_log WHERE kind = 'note' AND at >= ? AND at < ?
            """, arguments: [start, end]))
        let testedCards = Set(try Int64.fetchAll(db, sql: """
            SELECT cardId FROM review_event WHERE kind = 'card' AND cardId IS NOT NULL AND at >= ? AND at < ?
            """, arguments: [start, end]))
        var rng = SeededGenerator.forDay(start)
        let highlightIDs = try Int64.fetchAll(db, sql: """
            SELECT h.id FROM highlight h LEFT JOIN source s ON h.sourceId = s.id
            WHERE h.createdAt < ? AND h.deletedAt IS NULL AND h.isDiscarded = 0
                AND COALESCE(s.reviewWeight, 1) > 0 AND length(h.text) < ?
            ORDER BY h.id
            """, arguments: [end, AnnotateSettings.minimumRawLength])
        let highlights: [Int64]
        if let review, review.day == day {
            let allowed = Set(highlightIDs)
            highlights = (review.regularIds + review.masteryIds).filter { allowed.contains($0) }
        } else {
            highlights = highlightIDs.shuffled(using: &rng)
        }
        let cards = try Int64.fetchAll(db, sql: """
            SELECT id FROM card WHERE createdAt < ? AND deletedAt IS NULL AND isSuspended = 0 AND (state = 'new' OR due < ?)
            ORDER BY due, id
            """, arguments: [end, end])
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
        var groups = [
            queue(cards, answered: testedCards, group: .cards, kind: .card,
                  fallback: CardSettings.newPerDay + CardSettings.reviewsPerDay),
            queue(highlights, answered: testedHighlights, group: .review, kind: .highlight,
                  fallback: defaults.object(forKey: SettingsKeys.dailyCount) as? Int ?? 10),
            queue(notes, answered: testedNotes, group: .revisit, kind: .note, fallback: RevisitLimits.saved().notes),
        ]
        if plan == nil, ExamSettings.minutes() > 0 {
            let kinds: [ExamKind] = [.card, .highlight, .note]
            let totals = Dictionary(uniqueKeysWithValues: zip(kinds, groups.map(\.count)))
            let budget = ExamBudget.plan(minutes: ExamSettings.minutes(), totals: totals, retests: 0, day: day)
            for (i, kind) in kinds.enumerated() {
                groups[i] = Array(groups[i].prefix(budget.cap(kind) ?? 0))
            }
        }
        let questions = (0..<(groups.map(\.count).max() ?? 0)).flatMap { index in
            groups.compactMap { $0.indices.contains(index) ? $0[index] : nil }
        }
        return MakeupLessonProgress(questions: questions)
    }
}
