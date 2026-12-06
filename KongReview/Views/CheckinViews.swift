import SwiftUI
import KongReviewCore

// MARK: - 5.2.2：打卡

/// 今日试卷、考场门口、成绩册顶部的一行：今天是否已打卡，连续 / 最长 / 累计 / 本月
struct CheckinStatusStrip: View {
    @Environment(LibraryStore.self) private var store

    var body: some View {
        let c = store.checkin
        HStack(spacing: 14) {
            if c.todayChecked {
                Label("今天已打卡", systemImage: "checkmark.seal.fill").foregroundStyle(ReviewPalette.done)
            } else if c.todayRest {
                Label("今天是休息日，打卡照样计入", systemImage: "cup.and.saucer").foregroundStyle(ReviewPalette.sub)
            } else {
                Label("日课做完（或答过题后收工）并写下日评即打卡", systemImage: "seal").foregroundStyle(ReviewPalette.sub)
            }
            // 6.3.5：有可以补签的日子，在这一行也标出来
            if c.makeupAvailableCount > 0 {
                Label("可补签 \(c.makeupAvailableCount) 次", systemImage: "calendar.badge.plus")
                    .font(.system(size: 11.5, weight: .semibold)).foregroundStyle(ReviewPalette.pending)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(ReviewPalette.pendingSoft, in: Capsule())
            }
            Spacer(minLength: 8)
            if c.current > 0 { number(c.current, "连续") } else { number(c.month, "本月") }
            number(c.longest, "最长")
            number(c.total, "累计")
        }
        .font(.system(size: 12.5, weight: .medium))
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(c.todayChecked ? ReviewPalette.doneSoft : ReviewPalette.soft, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func number(_ n: Int, _ label: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            Text(label).foregroundStyle(ReviewPalette.sub)
            Text("\(n)").font(.system(size: 15, weight: .semibold).monospacedDigit()).foregroundStyle(ReviewPalette.ink)
            Text("天").foregroundStyle(ReviewPalette.sub)
        }
    }
}

/// 连续中断后记一句原因（只记录，不评判）
struct StreakBreakPrompt: View {
    @Environment(LibraryStore.self) private var store

    var body: some View {
        // 6.3.5：断的那天还能补签时不问原因，上方的补签卡片接上连续
        if let day = store.checkin.brokenOn, !store.checkin.makeupDays.contains(day) {
            VStack(alignment: .leading, spacing: 10) {
                Text("连续打卡在 \(Self.label(day)) 断了。那天是因为——")
                    .font(.system(size: 13, weight: .medium)).foregroundStyle(ReviewPalette.ink)
                HStack(spacing: 8) {
                    ForEach(StreakBreakReason.allCases) { r in
                        Button(r.title) { store.recordStreakBreak(r) }.controlSize(.small).handCursor()
                    }
                    Spacer()
                    Text("只记录，周报、月报里列出").font(.system(size: 11)).foregroundStyle(ReviewPalette.sub)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ReviewPalette.soft, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(ReviewPalette.hair))
        }
    }

    static func label(_ key: String) -> String {
        let p = key.split(separator: "-")
        guard p.count == 3, let m = Int(p[1]), let d = Int(p[2]) else { return key }
        return "\(m)月\(d)日"
    }
}

/// 日课首页、今日日课和成绩册共用的补签入口。
struct MakeupCard: View {
    @Environment(LibraryStore.self) private var store
    @State private var picked: String?
    @State private var justDone: (day: String, streak: Int)?

    var body: some View {
        let summary = store.checkin
        if justDone != nil || !summary.missedDays.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                if let done = justDone {
                    Label("已补签 \(Self.dateLabel(done.day)) · 连续打卡 \(done.streak) 天",
                          systemImage: "checkmark.seal.fill")
                        .font(.system(size: 13, weight: .semibold)).foregroundStyle(ReviewPalette.done)
                }
                if !summary.missedDays.isEmpty {
                    let selected = picked.flatMap { summary.makeupDays.contains($0) ? $0 : nil } ?? Self.defaultDay(summary)
                    dateList(summary, selected: selected)
                    if let day = selected {
                        MakeupForm(day: day, isContinuing: justDone != nil) {
                            justDone = (day, store.checkin.current)
                            picked = Self.defaultDay(store.checkin)
                        }
                        .id(day)
                    }
                }
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ReviewPalette.pendingSoft.opacity(0.55), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(ReviewPalette.pending.opacity(0.55)))
        }
    }

    private func dateList(_ summary: CheckinSummary, selected: String?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Label("漏签 \(summary.missedDays.count) 天", systemImage: "calendar.badge.plus")
                    .font(.system(size: 17, weight: .semibold)).foregroundStyle(ReviewPalette.ink)
                Spacer(minLength: 8)
                Text(summary.makeupAvailableCount > 0 ? "还可补签 \(summary.makeupAvailableCount) 次" : "本月补签次数已用完")
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(ReviewPalette.sub)
            }
            ForEach(summary.missedDays, id: \.self) { day in
                if summary.makeupLeft > 0 {
                    Button { picked = day } label: {
                        dateRow(day, selected: day == selected, streak: summary.makeupStreak[day])
                    }
                    .buttonStyle(.plain).handCursor()
                    .accessibilityAddTraits(day == selected ? .isSelected : [])
                } else {
                    dateRow(day, selected: false, streak: nil)
                }
            }
            Text("本月已用 \(AppDatabase.makeupPerMonth - summary.makeupLeft) / \(AppDatabase.makeupPerMonth) 次。可补过去 \(AppDatabase.makeupWindowDays) 天的漏签，休息日无需补签。")
                .font(.system(size: 12)).foregroundStyle(ReviewPalette.sub)
        }
    }

    private func dateRow(_ day: String, selected: Bool, streak: Int?) -> some View {
        HStack(spacing: 8) {
            if streak != nil {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(selected ? ReviewPalette.pending : ReviewPalette.sub)
                    .accessibilityHidden(true)
            }
            Text(Self.dateLabel(day))
                .font(.system(size: 13, weight: selected ? .semibold : .regular))
                .foregroundStyle(ReviewPalette.ink)
            Spacer(minLength: 8)
            if let streak {
                Text("补签后连续 \(streak) 天")
                    .font(.system(size: 12)).foregroundStyle(ReviewPalette.sub)
            } else {
                Text("漏签").font(.system(size: 12)).foregroundStyle(ReviewPalette.sub)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(selected ? ReviewPalette.pendingSoft : ReviewPalette.card, in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
    }

    /// 默认选补后连续最长的一天（一样长取最近的）。
    static func defaultDay(_ summary: CheckinSummary) -> String? {
        summary.makeupDays.max { (summary.makeupStreak[$0] ?? 0, $0) < (summary.makeupStreak[$1] ?? 0, $1) }
    }

    static func dateLabel(_ key: String) -> String {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return key }
        let calendar = Calendar.current
        let date = AppDatabase.bounds(day: key, calendar: calendar).0
        let weekday = ["星期日", "星期一", "星期二", "星期三", "星期四", "星期五", "星期六"]
        return "\(parts[0])年\(parts[1])月\(parts[2])日（\(weekday[calendar.component(.weekday, from: date) - 1])）"
    }
}

private struct MakeupForm: View {
    @Environment(LibraryStore.self) private var store
    let day: String
    let isContinuing: Bool
    let onDone: () -> Void
    @State private var score: SelfScore?
    @State private var note = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("当天自评（可选）")
                    .font(.system(size: 12.5, weight: .medium)).foregroundStyle(ReviewPalette.ink)
                ForEach(SelfScore.allCases) { item in
                    Button { score = score == item ? nil : item } label: {
                        VStack(spacing: 1) {
                            Text("\(item.rawValue)").font(.system(size: 14, weight: .semibold).monospacedDigit())
                            Text(item.title).font(.system(size: 10))
                        }
                        .padding(.horizontal, 8).padding(.vertical, 5)
                        .background(score == item ? ReviewPalette.accentSoft : ReviewPalette.card, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(score == item ? ReviewPalette.accent : ReviewPalette.hair))
                        .foregroundStyle(ReviewPalette.ink)
                    }
                    .buttonStyle(.plain).handCursor()
                }
            }
            TextField("当天备注（可选）", text: $note).textFieldStyle(.roundedBorder)
            Button {
                error = store.makeUpCheckin(day: day, score: score, note: note)
                if error == nil { onDone() }
            } label: {
                Label("\(isContinuing ? "继续补签" : "补签") \(MakeupCard.dateLabel(day))", systemImage: "checkmark.seal")
                    .font(.system(size: 13, weight: .semibold))
                    .padding(.horizontal, 14).padding(.vertical, 6)
                    .background(ReviewPalette.pending, in: RoundedRectangle(cornerRadius: 8))
                    .foregroundStyle(.white)
            }
            .buttonStyle(.plain).handCursor()
            if let error {
                Text(error).font(.system(size: 12)).foregroundStyle(ReviewPalette.pending)
            }
        }
    }
}

/// 成绩册下方：一年打卡热力图、休息日
struct CheckinSection: View {
    @Environment(LibraryStore.self) private var store
    var body: some View {
        let c = store.checkin
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("打卡").font(.system(size: 18, weight: .semibold, design: .serif)).foregroundStyle(ReviewPalette.ink)
                Text("本年 \(c.year) 天 · 本月 \(c.month) 天 · 累计 \(c.total) 天")
                    .font(.system(size: 12).monospacedDigit()).foregroundStyle(ReviewPalette.sub)
                Spacer()
            }
            CheckinHeatmap(summary: c)
            restDayRow(c)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ReviewPalette.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(ReviewPalette.hair))
    }

    private func restDayRow(_ c: CheckinSummary) -> some View {
        HStack(spacing: 10) {
            Text("休息日").font(.system(size: 12.5, weight: .medium)).foregroundStyle(ReviewPalette.ink)
            Picker("", selection: Binding(get: { c.restWeekday ?? 0 }, set: { store.setRestWeekday($0 == 0 ? nil : $0) })) {
                Text("不设").tag(0)
                ForEach([2, 3, 4, 5, 6, 7, 1], id: \.self) { w in
                    Text("每周" + ["日", "一", "二", "三", "四", "五", "六"][w - 1]).tag(w)
                }
            }
            .labelsHidden().fixedSize()
            Text("这天不打卡不断连续，打了照样算；从今天起生效，不改过去。")
                .font(.system(size: 11)).foregroundStyle(ReviewPalette.sub)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// 一年打卡热力图：深浅按自评分；旧记录为中性色，补签为空心格，休息日浅灰；悬停看当天的完成、掌握、自评与一句话
struct CheckinHeatmap: View {
    let summary: CheckinSummary
    static let cell: CGFloat = 11
    static let gap: CGFloat = 3
    @State private var restDays: [RestDayChange] = []
    @Environment(LibraryStore.self) private var store

    var body: some View {
        let cal = ReviewHeatmap.calendar()
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geo in
                let count = max(4, min(53, Int((geo.size.width - 22) / (Self.cell + Self.gap))))
                grid(weeks: ReviewHeatmap.weeks(end: Date(), count: count, calendar: cal), calendar: cal)
            }
            .frame(height: 7 * (Self.cell + Self.gap) + 18)
            HStack(spacing: 6) {
                Text("自评低").foregroundStyle(ReviewPalette.sub)
                ForEach(1...5, id: \.self) { s in swatch(fill: ReviewPalette.done.opacity(Self.opacity(s)), stroke: nil) }
                Text("高").foregroundStyle(ReviewPalette.sub)
                swatch(fill: ReviewPalette.sub.opacity(0.45), stroke: nil).padding(.leading, 8)
                Text("旧记录").foregroundStyle(ReviewPalette.sub)
                swatch(fill: .clear, stroke: ReviewPalette.done)
                Text("补签").foregroundStyle(ReviewPalette.sub)
                swatch(fill: ReviewPalette.hair.opacity(0.5), stroke: ReviewPalette.hair)
                Text("休息日").foregroundStyle(ReviewPalette.sub)
                if !summary.makeupDays.isEmpty {
                    RoundedRectangle(cornerRadius: 2.5).fill(ReviewPalette.hair)
                        .overlay(RoundedRectangle(cornerRadius: 2.5).stroke(ReviewPalette.pending, style: StrokeStyle(lineWidth: 1.4, dash: [2, 1.5])))
                        .frame(width: Self.cell, height: Self.cell).padding(.leading, 8)
                    Text("可补签").foregroundStyle(ReviewPalette.pending)
                }
            }
            .font(.system(size: 11))
        }
        .task(id: summary.restWeekday) { restDays = (try? store.db.restDayChanges()) ?? [] }
    }

    static func opacity(_ score: Int) -> Double { [0.25, 0.25, 0.42, 0.6, 0.8, 1][max(0, min(5, score))] }

    private func swatch(fill: Color, stroke: Color?) -> some View {
        RoundedRectangle(cornerRadius: 2.5).fill(fill)
            .overlay(RoundedRectangle(cornerRadius: 2.5).stroke(stroke ?? .clear, lineWidth: 1.2))
            .frame(width: Self.cell, height: Self.cell)
    }

    private func grid(weeks: [[Date?]], calendar: Calendar) -> some View {
        let labels = ReviewHeatmap.monthLabels(weeks, calendar: calendar)
        let step = Self.cell + Self.gap
        return HStack(alignment: .top, spacing: 4) {
            VStack(alignment: .trailing, spacing: 0) {
                Color.clear.frame(height: 18)
                ForEach(0..<7, id: \.self) { i in
                    Text(["一", "", "三", "", "五", "", "日"][i]).font(.system(size: 9)).foregroundStyle(ReviewPalette.sub)
                        .frame(width: 14, height: step, alignment: .trailing)
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                ZStack(alignment: .topLeading) {
                    ForEach(Array(labels.enumerated()), id: \.offset) { i, label in
                        if let label {
                            Text(label).font(.system(size: 9.5)).foregroundStyle(ReviewPalette.sub).fixedSize().offset(x: CGFloat(i) * step)
                        }
                    }
                }
                .frame(height: 18, alignment: .topLeading)
                HStack(alignment: .top, spacing: Self.gap) {
                    ForEach(Array(weeks.enumerated()), id: \.offset) { _, col in
                        VStack(spacing: Self.gap) {
                            ForEach(0..<7, id: \.self) { r in cell(col[r], calendar: calendar) }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private func cell(_ date: Date?, calendar: Calendar) -> some View {
        if let date {
            let key = ReviewHeatmap.dayKey(date, calendar: calendar)
            let day = summary.days[key]
            let rest = day == nil && AppDatabase.isRestDay(key, changes: restDays)
            let isToday = key == summary.today
            let canMakeUp = summary.makeupDays.contains(key)
            RoundedRectangle(cornerRadius: 2.5)
                .fill(fill(day, rest: rest))
                .overlay(RoundedRectangle(cornerRadius: 2.5).stroke(day?.status == .makeup ? ReviewPalette.done : (isToday ? ReviewPalette.ink.opacity(0.5) : .clear), lineWidth: 1.2))
                // 6.3.5：可以补签的日子：红色虚线框
                .overlay(RoundedRectangle(cornerRadius: 2.5).stroke(canMakeUp ? ReviewPalette.pending : .clear, style: StrokeStyle(lineWidth: 1.4, dash: [2, 1.5])))
                .frame(width: Self.cell, height: Self.cell)
                .help(canMakeUp ? MakeupCard.dateLabel(key) + "：可以补签（补后连续 \(summary.makeupStreak[key] ?? 0) 天），在本页上方补签" : Self.tooltip(key, day: day, rest: rest))
        } else {
            Color.clear.frame(width: Self.cell, height: Self.cell)
        }
    }

    private func fill(_ day: CheckinDay?, rest: Bool) -> Color {
        guard let day else { return rest ? ReviewPalette.hair.opacity(0.5) : ReviewPalette.hair }
        switch day.status {
        case .legacy: return ReviewPalette.sub.opacity(0.45)
        case .makeup: return .clear
        case .checked: return ReviewPalette.done.opacity(Self.opacity(day.selfScore ?? 3))
        }
    }

    static func tooltip(_ key: String, day: CheckinDay?, rest: Bool) -> String {
        let date = StreakBreakPrompt.label(key)
        guard let day else { return date + (rest ? "：休息日" : "：没有打卡") }
        var parts = [date + (day.status == .legacy ? "：旧记录（5.2.2 之前学过）" : day.status == .makeup ? "：补签" : "：已打卡")]
        if day.due > 0 { parts.append("完成 \(day.done)/\(day.due)") }
        if let r = day.mastery.ratio { parts.append("掌握 \(DailyScoreSection.percent(r))") }
        if let s = day.selfScore { parts.append("自评 \(s)") }
        var text = parts.joined(separator: " · ")
        if !day.note.isEmpty { text += "\n" + day.note }
        return text
    }
}
