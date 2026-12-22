import Foundation
import GRDB
import KongReviewCore

struct LessonArchive: Codable {
    typealias Q = MakeupLessonQuestion
    let day: String
    let generated: Date
    let minutes: Int
    let caps: [String:Int]
    let threshold: Int
    let questions: [Q]
    let skipped: [String]

    static func ordered(_ questions: [Q], turn: Int = 0) -> [Q] {
        var seen = Set<Q>()
        var lanes = Dictionary(grouping: questions.filter { seen.insert($0).inserted }, by: { $0.lane })
            .mapValues { Array($0.reversed()) }
        var result = [Q](), cursor = turn
        while let pick = ExamRotation.next(turn: cursor, available: Set(lanes.keys)) {
            if let q = lanes[pick.kind]?.popLast() { result.append(q) }
            if lanes[pick.kind]?.isEmpty == true { lanes[pick.kind] = nil }
            cursor = pick.turn
        }
        return result
    }
}

extension MakeupLessonQuestion {
    var lane: ExamKind {
        switch kind {
        case .card: return .card
        case .highlight: return .highlight
        case .note: return .note
        case .block: return .block
        case .answer, .question: return .question
        }
    }
    var group: DailyCheckGroup {
        switch kind {
        case .card: return .cards
        case .highlight: return .review
        default: return .revisit
        }
    }
}

extension AppDatabase {
    static func archive(_ db: Database, day: String) throws -> LessonArchive? {
        guard let data = try Data.fetchOne(db, sql:"SELECT payload FROM app_progress WHERE key=?", arguments:["lesson.paper."+day]) else { return nil }
        let paper = try JSONDecoder().decode(LessonArchive.self, from:data)
        guard paper.day == day, Set(paper.questions).count == paper.questions.count else {
            throw CheckinMakeupError(message:"历史题单的日期或题号异常，请检查学习库。")
        }
        return paper
    }

    func freezeLesson(_ paper: ExamPaperState, turn: Int, budget: ExamBudget?, now: Date = Date()) throws {
        typealias Q = MakeupLessonQuestion
        let day = Self.revisitDay(now)
        let key = "lesson.paper." + day
        let limits = CardSettings.limits(now: now)
        let minutes = ExamSettings.minutes()
        let threshold = DailyCheckState.threshold
        // 先在只读连接上检查是否已冻结并组装题单，避免大库持写锁扫描卡片表。
        let payload: Data? = try writer.read { db in
            if try Int.fetchOne(db, sql: "SELECT 1 FROM app_progress WHERE key=?", arguments: [key]) != nil { return nil }
            var qs = paper.highlights.compactMap { h in h.id.map { Q(kind: .highlight, id: $0) } }
            qs += paper.revisit.notes.map { Q(kind: .note, id: $0.id) }
            qs += paper.revisit.blocks.map { Q(kind: .block, id: $0.id) }
            qs += paper.revisit.questions.map { Q(kind: .question, id: $0.id) }
            qs += paper.revisit.answers.map { Q(kind: .answer, id: $0.id) }
            if let first = paper.nextCard?.id {
                let ledger = try Self.fetchDailyLimitLedger(db, now: now, calendar: .current, limits: limits)
                let (start, end) = Self.bounds(day: day)
                let done = try Set(Int64.fetchAll(db, sql: "SELECT DISTINCT cardId FROM review_event WHERE kind='card' AND cardId IS NOT NULL AND at>=? AND at<?", arguments: [start, end]))
                let cap = max(0, (budget?.cap(.card) ?? Int.max) - done.count)
                var cards = [Int64]()
                let learning = try Int64.fetchAll(db, sql: "SELECT id FROM card WHERE deletedAt IS NULL AND isSuspended=0 AND state IN ('learning','relearning') AND due<=? ORDER BY due,createdAt DESC,id DESC", arguments: [now.addingTimeInterval(1200)])
                let pending = learning.filter { !done.contains($0) }
                if pending.first == first { cards += pending }
                for review in [true, false] {
                    var remaining = review ? ledger.totalLeft.review : ledger.totalLeft.new
                    if remaining <= 0 || cards.count >= cap { continue }
                    let condition = review ? "state='review' AND due<? ORDER BY due,createdAt DESC,id DESC" : "state='new' ORDER BY createdAt,id"
                    let args: StatementArguments = review ? [end] : []
                    let rows = try Row.fetchCursor(db, sql: "SELECT id,deck FROM card WHERE deletedAt IS NULL AND isSuspended=0 AND " + condition, arguments: args)
                    var used = [String: Int]()
                    var blocked = Set<String>()
                    var scanned = 0
                    while remaining > 0, cards.count < cap, let row = try rows.next() {
                        if scanned % 1024 == 0 { try Task.checkCancellation() }
                        scanned += 1
                        let deck: String = row["deck"]
                        if blocked.contains(deck) { continue }
                        let id: Int64 = row["id"]
                        if done.contains(id) { continue }
                        let left = ledger.left(deck)
                        let deckCap = review ? left.review : left.new
                        if used[deck, default: 0] >= deckCap {
                            blocked.insert(deck)
                            continue
                        }
                        cards.append(id)
                        used[deck, default: 0] += 1
                        remaining -= 1
                    }
                }
                if pending.first != first { cards += pending }
                qs += cards.map { Q(kind: .card, id: $0) }
            }
            guard !qs.isEmpty else { return nil }
            let plan = try Self.dailyPlan(db, day: day)
            let archive = LessonArchive(day: day, generated: now, minutes: minutes, caps: budget?.caps ?? [:],
                                        threshold: threshold, questions: LessonArchive.ordered(qs, turn: turn), skipped: plan?.skipped ?? [])
            return try JSONEncoder().encode(archive)
        }
        guard let payload else { return }
        try writer.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO app_progress(key,payload,updatedAt) VALUES(?,?,?)", arguments: [key, payload, now])
        }
    }

    static func answeredOnDay(_ db: Database, day: String) throws -> Set<MakeupLessonQuestion> {
        typealias Q = MakeupLessonQuestion
        let (start, end) = bounds(day: day)
        var done = Set<Q>()
        for row in try Row.fetchAll(db, sql: """
            SELECT kind,recordId FROM revisit_log WHERE at>=?1 AND at<?2
            UNION SELECT kind,recordId FROM self_test_log WHERE at>=?1 AND at<?2 AND setKey=?3
            UNION SELECT 'card',cardId FROM review_event WHERE kind='card' AND cardId IS NOT NULL AND at>=?1 AND at<?2
            """, arguments: [start, end, Self.examSetKey]) {
            let kind: String = row[0]
            if let k = Q.Kind(rawValue: kind) { done.insert(Q(kind: k, id: row[1])) }
        }
        return done
    }

    static func remainingStatus(_ db: Database, archive: LessonArchive, plan: DailyCheckPlan?) throws -> (questions: [MakeupLessonQuestion], hadTaskDayAnswers: Bool) {
        let done = try answeredOnDay(db, day: archive.day)
        let skip = plan?.skipped ?? archive.skipped
        let active = archive.questions.filter { !skip.contains($0.group.rawValue) }
        let rest = active.filter { !done.contains($0) }
        let answeredAny = archive.questions.contains { done.contains($0) }
        return (rest, answeredAny)
    }

    static func remaining(_ db: Database, archive: LessonArchive, plan: DailyCheckPlan?) throws -> [MakeupLessonQuestion] {
        try remainingStatus(db, archive: archive, plan: plan).questions
    }
}

extension MasteryTally {
    mutating func addMakeup(_ result: SelfTestResult) {
        switch result {
        case .remembered: good += 1
        case .partly: mid += 1
        case .forgot: bad += 1
        }
    }
}

struct LessonMetrics: Sendable {
    var total = 0
    var seen = 0
    var stale = 0
    var first = MasteryTally()
    var makeup = MasteryTally()
    var repaired = 0
    var breaks = 0
}

extension AppDatabase {
    private static func firstGradeDayKey(_ day: String) -> String { "lesson.first.v2." + day }

    /// 按日聚合保存每题首答，避免 app_progress 随题目逐条膨胀；读取时同时兼容 6.6.0 单题键。
    static func saveFirstGrade(_ db: Database, kind: String, id: Int64, result: SelfTestResult, now: Date) throws {
        let day = revisitDay(now)
        let dayKey = firstGradeDayKey(day)
        let itemKey = kind + "." + String(id)
        let legacyKey = "lesson.first." + day + "." + itemKey
        if try Int.fetchOne(db, sql: "SELECT 1 FROM app_progress WHERE key = ?", arguments: [legacyKey]) != nil {
            return
        }
        var map: [String: SelfTestResult]
        if let data = try Data.fetchOne(db, sql: "SELECT payload FROM app_progress WHERE key = ?", arguments: [dayKey]),
           let decoded = try? JSONDecoder().decode([String: SelfTestResult].self, from: data) {
            map = decoded
        } else {
            map = [:]
        }
        guard map[itemKey] == nil else { return }
        map[itemKey] = result
        let data = try JSONEncoder().encode(map)
        try db.execute(sql: """
            INSERT INTO app_progress(key,payload,updatedAt) VALUES(?,?,?)
            ON CONFLICT(key) DO UPDATE SET payload=excluded.payload, updatedAt=excluded.updatedAt
            """, arguments: [dayKey, data, now])
    }

    func lessonMetrics(now: Date = Date()) throws -> LessonMetrics {
        try writer.read { db in
            var m = LessonMetrics()
            let day = Self.revisitDay(now)
            let (start, end) = Self.bounds(day: day)
            let stats = try Row.fetchOne(db, sql: "SELECT COUNT(*),COUNT(lastSurfacedAt),COUNT(CASE WHEN lastSurfacedAt<? THEN 1 END) FROM highlight WHERE isDiscarded=0 AND deletedAt IS NULL", arguments: [now.addingTimeInterval(-90 * 86400)])
            m.total = stats?[0] ?? 0
            m.seen = stats?[1] ?? 0
            m.stale = stats?[2] ?? 0
            var firstByItem = [String: SelfTestResult]()
            let legacyPrefix = "lesson.first." + day + "."
            for row in try Row.fetchAll(db, sql: "SELECT key,payload FROM app_progress WHERE key GLOB ?", arguments: [legacyPrefix + "*"]) {
                let key: String = row[0]
                let data: Data = row[1]
                if let grade = try? JSONDecoder().decode(SelfTestResult.self, from: data) {
                    firstByItem[String(key.dropFirst(legacyPrefix.count))] = grade
                }
            }
            if let data = try Data.fetchOne(db, sql: "SELECT payload FROM app_progress WHERE key = ?", arguments: [Self.firstGradeDayKey(day)]),
               let map = try? JSONDecoder().decode([String: SelfTestResult].self, from: data) {
                for (itemKey, grade) in map where firstByItem[itemKey] == nil {
                    firstByItem[itemKey] = grade
                }
            }
            for grade in firstByItem.values { m.first.addMakeup(grade) }
            for offset in 1...Self.makeupWindowDays {
                let key = Self.revisitDay(now, plus: -offset)
                guard let item = try Self.makeupLessonProgressIfValid(db, day: key), let dates = item.answeredAt else { continue }
                for (at, grade) in zip(dates, item.answers) {
                    if let at, at >= start && at < end { m.makeup.addMakeup(grade) }
                }
            }
            if try db.tableExists("streak_break") {
                m.breaks = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM streak_break") ?? 0
                if try db.tableExists("daily_checkin") {
                    m.repaired = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM streak_break JOIN daily_checkin USING(day) WHERE status='makeup'") ?? 0
                }
            }
            return m
        }
    }
}
