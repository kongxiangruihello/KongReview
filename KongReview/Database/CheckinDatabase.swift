import Foundation
import GRDB
import KongReviewCore

// MARK: - 5.2.2：打卡天数
//
// 打卡：今日检查中至少做完一组（应做为 0 的组做了任意 1 条也算），并保存了日评（自评分）。打卡后不撤销。
// 6.3.4：改为“日课做完”并保存了日评——摘录、记忆卡、札记·笔记·问题各组都做完，或至少答了一道后点了“收工”；
// 只标注文章不算。这几组今天都没有应做、也没答题时，仍按任意一组做完算（见 DailyCheckinRule）。
// 天数：连续（从今天、今天未打卡则从昨天往前数；休息日不打卡不断，打了照样算）、最长连续、累计、本月、本年。
// 连续中断后不显示“0 天”，改显示本月打卡几天；首页可记一句中断原因（出差、生病、课多、其他），只记录不评判。
// 休息日：每周至多 1 天（默认不设）。每次改动按“自哪天起生效”记下，改设置不改写过去的连续天数。
// 补签：可逐日补过去 7 天内开始使用日课后漏签的非休息日，自评可选。
// 旧记录：升级时把 5.2.2 之前有回顾或记忆卡记录的日子记为“旧记录”打卡（无自评），连续天数不因升级归零。
// 依据：Silverman 与 Barasch（2023）发现，显示断掉的连续会让人更可能放弃；可以“修复”或归因于外部时，这种影响减弱。

/// 打卡的来源
enum CheckinStatus: String, Codable, Sendable {
    /// 当天做完一组并写了日评
    case checked
    /// 事后补签
    case makeup
    /// 5.2.2 之前有学习记录的日子
    case legacy
}

/// 热力图与悬停说明用的一天
struct CheckinDay: Equatable, Sendable {
    var status: CheckinStatus
    var selfScore: Int?
    var note: String
    var done: Int
    var due: Int
    var mastery: MasteryTally
    var coreComplete: Bool? = nil
}

/// 休息日的一次设定：自 from（含）起，每周的 weekday（1 为星期日 … 7 为星期六；nil 为不设）
struct RestDayChange: Codable, Equatable, Sendable {
    var from: String
    var weekday: Int?
}

/// 中断原因
enum StreakBreakReason: String, CaseIterable, Identifiable, Sendable {
    case travel, sick, classes, other
    var id: String { rawValue }
    var title: String {
        switch self {
        case .travel: "出差"
        case .sick: "生病"
        case .classes: "课多"
        case .other: "其他"
        }
    }
}

/// 打卡的汇总
struct CheckinSummary: Equatable, Sendable {
    var today = ""
    var todayChecked = false
    /// 今天是休息日
    var todayRest = false
    var current = 0
    var longest = 0
    var total = 0
    var month = 0
    var year = 0
    /// 连续中断时，断在哪一天（最后一次打卡之后第一个既没打卡、也不是休息日的日子）；近 7 天内且还没记原因才给
    var brokenOn: String?
    /// 仍可补签的日期，最新日期在前。
    var makeupDays: [String] = []
    /// 6.3.5：补签这一天后，连续打卡会是几天（按可以补签的日子各算一次）
    var makeupStreak: [String: Int] = [:]
    var restWeekday: Int?
    var partial = Set<String>()
    var days: [String: CheckinDay] = [:]
    static let empty = CheckinSummary()
}

/// 补签不成的原因
struct CheckinMakeupError: LocalizedError {
    var message: String
    var errorDescription: String? { message }
}

extension AppDatabase {
    static let restDaysKey = "checkin.restDays"
    static let makeupWindowDays = 7

    // MARK: 迁移

    /// v24：5.2.2 之前有回顾或记忆卡记录的日子记为“旧记录”打卡（不含升级当天）
    static func installCheckinLegacy(in db: Database, now: Date = Date()) throws {
        let today = revisitDay(now)
        var days = Set<String>()
        for at in try Date.fetchAll(db, sql: "SELECT at FROM review_event WHERE kind != 'note'") {
            days.insert(ReminderPlan.dayKey(at))
        }
        for day in days where day < today {
            try db.execute(sql: """
                INSERT INTO daily_checkin(day, status, createdAt, updatedAt) VALUES (?, 'legacy', ?, ?)
                ON CONFLICT(day) DO UPDATE SET status = 'legacy' WHERE status IS NULL
                """, arguments: [day, now, now])
        }
    }

    // MARK: 打卡

    /// 做完一组且写了日评：记为打卡（已打卡、补签、旧记录不动）
    static func evaluateCheckin(_ db: Database, day: String, now: Date) throws {
        guard let row = try Row.fetchOne(db, sql: "SELECT status, selfScore, plan FROM daily_checkin WHERE day = ?", arguments: [day]) else { return }
        let status: String? = row["status"]
        let score: Int? = row["selfScore"]
        guard status == nil, score != nil else { return }
        let json: String = row["plan"]
        let plan = (try? JSONDecoder().decode(DailyCheckPlan.self, from: Data(json.utf8))) ?? DailyCheckPlan()
        // 6.3.4：有 lessonDone 的按日课做完看；旧版存下的计划（nil）仍按做完一组看
        guard (plan.lessonDone ?? plan.groupDone) == true else { return }
        try db.execute(sql: "UPDATE daily_checkin SET status = 'checked', updatedAt = ? WHERE day = ?", arguments: [now, day])
    }

    // MARK: 休息日

    func restDayChanges() throws -> [RestDayChange] {
        try writer.read { try Self.restDayChanges($0) }
    }

    private static func restDayChanges(_ db: Database) throws -> [RestDayChange] {
        guard let data = try Data.fetchOne(db, sql: "SELECT payload FROM app_progress WHERE key = ?", arguments: [restDaysKey]) else {
            return []
        }
        return try JSONDecoder().decode([RestDayChange].self, from: data)
    }

    /// 自今天起把休息日设为每周的 weekday（nil 为不设）；同一天改多次只留最后一次
    func setRestWeekday(_ weekday: Int?, now: Date = Date()) throws {
        let today = Self.revisitDay(now)
        var changes = try restDayChanges().filter { $0.from != today }
        changes.append(RestDayChange(from: today, weekday: weekday))
        try saveProgress(changes.sorted { $0.from < $1.from }, key: Self.restDaysKey)
    }

    /// 某天是否为休息日（按那天生效的设定）
    static func isRestDay(_ day: String, changes: [RestDayChange], calendar: Calendar = .current) -> Bool {
        guard let wd = changes.last(where: { $0.from <= day })?.weekday else { return false }
        return calendar.component(.weekday, from: bounds(day: day, calendar: calendar).0) == wd
    }

    // MARK: 汇总

    func checkinSummary(now: Date = Date()) throws -> CheckinSummary {
        try writer.read { db in
            guard try db.tableExists("daily_checkin") else { return .empty }
            let changes = try Self.restDayChanges(db)
            var s = CheckinSummary()
            s.today = Self.revisitDay(now)
            s.restWeekday = changes.last(where: { $0.from <= s.today })?.weekday
            for row in try Row.fetchAll(db, sql: """
                SELECT day, status, selfScore, note, doneCount, dueCount, masteryGood, masteryMid, masteryBad, plan
                FROM daily_checkin WHERE status IS NOT NULL OR doneCount > 0
                """) {
                let key: String = row["day"]
                let json: String = row["plan"] ?? "{}"
                let plan = try? JSONDecoder().decode(DailyCheckPlan.self,from:Data(json.utf8))
                if (row["status"] as String?) == nil {
                    if (plan?.coreDone ?? row["doneCount"] ?? 0) > 0 { s.partial.insert(key) }
                    continue
                }
                guard let st = CheckinStatus(rawValue: row["status"]) else { continue }
                s.days[row["day"]] = CheckinDay(status: st, selfScore: row["selfScore"], note: row["note"] ?? "",
                                                done: row["doneCount"] ?? 0, due: row["dueCount"] ?? 0,
                                                mastery: MasteryTally(good: row["masteryGood"] ?? 0, mid: row["masteryMid"] ?? 0, bad: row["masteryBad"] ?? 0),
                                                coreComplete: plan?.coreDue.map { (plan?.coreDone ?? 0) >= $0 })
            }
            func rest(_ d: String) -> Bool { Self.isRestDay(d, changes: changes) }
            func key(_ offset: Int) -> String { Self.revisitDay(now, plus: offset) }
            s.todayChecked = s.days[s.today] != nil
            s.todayRest = rest(s.today)
            s.total = s.days.count
            s.month = s.days.keys.filter { $0.prefix(7) == s.today.prefix(7) }.count
            s.year = s.days.keys.filter { $0.prefix(4) == s.today.prefix(4) }.count
            let checked = Set(s.days.keys)
            let firstTrackedDay = try Self.firstTrackedDay(db)
            s.makeupDays = try Self.makeupWindow(now)
                .filter { !checked.contains($0) && !rest($0) }
                .filter { try Self.canMakeUpTrackedDay(db, day: $0, firstTrackedDay: firstTrackedDay) }
            for day in s.makeupDays {
                s.makeupStreak[day] = Self.currentStreak(checked: checked.union([day]), todayChecked: s.todayChecked, now: now, rest: rest)
            }

            guard let first = checked.min() else { return s }
            s.current = Self.currentStreak(checked: checked, todayChecked: s.todayChecked, now: now, rest: rest)
            // 最长连续：从第一次打卡到今天（今天没打不算断）
            let firstDate = Self.bounds(day:first).0
            var run = 0, d = first
            var i = 0
            while d <= s.today {
                if s.days[d] != nil { run += 1; s.longest = max(s.longest, run) }
                else if !rest(d) && d != s.today { run = 0 }
                i += 1
                d = Self.revisitDay(firstDate, plus: i)
            }
            // 中断：连续为 0 时，最后一次打卡之后第一个没打卡、也不是休息日的日子
            if s.current == 0, let last = s.days.keys.filter({ $0 < s.today }).max() {
                let lastDate = Self.bounds(day:last).0
                var j = 1
                var missed = Self.revisitDay(lastDate, plus: j)
                while missed < s.today && rest(missed) { j += 1; missed = Self.revisitDay(lastDate, plus: j) }
                let recorded = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM streak_break WHERE day = ?", arguments: [missed]) ?? 0
                if missed < s.today, missed >= key(-7), recorded == 0 { s.brokenOn = missed }
            }
            return s
        }
    }

    /// 连续打卡天数：今天打了从今天数，没打从昨天数；休息日没打跳过，打了照样算
    static func currentStreak(checked: Set<String>, todayChecked: Bool, now: Date, rest: (String) -> Bool) -> Int {
        guard let first = checked.min() else { return 0 }
        var n = 0
        var offset = todayChecked ? 0 : -1
        while true {
            let d = revisitDay(now, plus: offset)
            if d < first { break }
            if checked.contains(d) { n += 1 } else if !rest(d) { break }
            offset -= 1
        }
        return n
    }

    // MARK: 补签

    /// 某天有没有检查记录：今日检查已做、回顾或记忆卡、重温、自测
    static func hadActivity(_ db: Database, day: String) throws -> Bool {
        if (try Int.fetchOne(db, sql: "SELECT doneCount FROM daily_checkin WHERE day = ?", arguments: [day]) ?? 0) > 0 { return true }
        let (start, end) = bounds(day: day)
        func any(_ sql: String) throws -> Bool { (try Int.fetchOne(db, sql: sql, arguments: [start, end]) ?? 0) > 0 }
        if try any("SELECT COUNT(*) FROM review_event WHERE kind != 'note' AND at >= ? AND at < ?") { return true }
        if try any("SELECT COUNT(*) FROM revisit_log WHERE at >= ? AND at < ?") { return true }
        if try db.tableExists("self_test_log"), try any("SELECT COUNT(*) FROM self_test_log WHERE at >= ? AND at < ?") { return true }
        return false
    }

    private static func makeupWindow(_ now: Date) -> [String] {
        (1...makeupWindowDays).map { revisitDay(now, plus: -$0) }
    }

    private static func firstTrackedDay(_ db: Database) throws -> String? {
        try String.fetchOne(db, sql: "SELECT MIN(day) FROM daily_checkin")
    }

    /// 已经开始使用日课的日期都可补；只有旧式学习日志的日期也可补。
    private static func canMakeUpTrackedDay(_ db: Database, day: String, firstTrackedDay: String?) throws -> Bool {
        if let firstTrackedDay, day >= firstTrackedDay { return true }
        return try hadActivity(db, day: day)
    }

    static func validateMakeupDay(_ db: Database, day: String, now: Date) throws {
        guard makeupWindow(now).contains(day) else {
            throw CheckinMakeupError(message: "只能补今天以前、过去 \(makeupWindowDays) 天内的日子。")
        }
        let status = try String.fetchOne(db, sql: "SELECT status FROM daily_checkin WHERE day = ?", arguments: [day])
        guard status == nil else { throw CheckinMakeupError(message: "这一天已经打过卡了。") }
        guard try !isRestDay(day, changes: restDayChanges(db)) else {
            throw CheckinMakeupError(message: "这一天是休息日，无需补签。")
        }
        guard try canMakeUpTrackedDay(db, day: day, firstTrackedDay: firstTrackedDay(db)) else {
            throw CheckinMakeupError(message: "这一天还没有开始使用日课。")
        }
    }

    func makeUpCheckin(day: String, score: SelfScore?, note: String, now: Date = Date()) throws {
        try writer.write { db in
            try Self.validateMakeupDay(db, day: day, now: now)
            let lesson = try Self.makeupLessonProgress(db, day: day)
            guard try Self.dailyPlan(db, day: day)?.lessonDone == true || lesson?.isComplete == true else {
                throw CheckinMakeupError(message: "请先完成所选日期的日课，再确认补签。")
            }
            let (start, end) = Self.bounds(day: day)
            var m = try Self.mastery(db, start: start, end: end)
            for result in lesson?.answers ?? [] { m.addMakeup(result) }
            let answered = lesson?.answers.count ?? 0
            let text = note.trimmingCharacters(in: .whitespacesAndNewlines)
            try db.execute(sql: """
                INSERT INTO daily_checkin(day, status, selfScore, note, masteryGood, masteryMid, masteryBad, doneCount, dueCount, createdAt, updatedAt)
                VALUES (?, 'makeup', ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(day) DO UPDATE SET status = 'makeup',
                    selfScore = COALESCE(excluded.selfScore, daily_checkin.selfScore),
                    note = COALESCE(NULLIF(excluded.note, ''), daily_checkin.note),
                    masteryGood = excluded.masteryGood, masteryMid = excluded.masteryMid, masteryBad = excluded.masteryBad,
                    doneCount = daily_checkin.doneCount + excluded.doneCount,
                    dueCount = MAX(daily_checkin.dueCount, daily_checkin.doneCount + excluded.doneCount),
                    updatedAt = excluded.updatedAt
                """, arguments: [day, score?.rawValue, text, m.good, m.mid, m.bad, answered, answered, now, now])
        }
    }

    // MARK: 中断原因

    func recordStreakBreak(day: String, reason: StreakBreakReason, now: Date = Date()) throws {
        try writer.write { db in
            try db.execute(sql: """
                INSERT INTO streak_break(day, reason, createdAt) VALUES (?, ?, ?)
                ON CONFLICT(day) DO UPDATE SET reason = excluded.reason
                """, arguments: [day, reason.rawValue, now])
        }
    }

    /// 某一期的中断原因（复盘用）：原因 → 次数
    func streakBreaks(start: Date, end: Date) throws -> [StreakBreakReason: Int] {
        try writer.read { db in
            var out: [StreakBreakReason: Int] = [:]
            let (from, to) = (Self.revisitDay(start), Self.revisitDay(end))
            for row in try Row.fetchAll(db, sql: "SELECT reason, COUNT(*) AS n FROM streak_break WHERE day >= ? AND day < ? AND NOT EXISTS (SELECT 1 FROM daily_checkin c WHERE c.day=streak_break.day AND c.status='makeup') GROUP BY reason", arguments: [from, to]) {
                if let r = StreakBreakReason(rawValue: row["reason"]) { out[r] = row["n"] }
            }
            return out
        }
    }

    /// 某一期打卡的天数（复盘用）
    func checkinDays(start: Date, end: Date) throws -> Int {
        try writer.read { db in
            guard try db.tableExists("daily_checkin") else { return 0 }
            return try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM daily_checkin WHERE status IS NOT NULL AND day >= ? AND day < ?",
                                    arguments: [Self.revisitDay(start), Self.revisitDay(end)]) ?? 0
        }
    }
}
