import SwiftUI
import KongReviewCore

// MARK: - 5.2.2：打卡

/// 今日试卷、考场门口、成绩册顶部的一行：今天是否已打卡，连续 / 最长 / 累计 / 本月
struct CheckinStatusStrip: View {
    @Environment(LibraryStore.self) private var store

    @State private var retryPreview = 0
    var body: some View {
        let c = store.checkin
        let days = store.rawCheckin.makeupDays
        let empty = days.filter { store.lessonAvailability[$0] == "无有效题目" }
        if days.contains(where: { store.lessonAvailability[$0] == nil }), store.checkinLoadError == nil {
            Text("正在核对可补做的题目…").font(.caption).foregroundStyle(.secondary)
        }
        if !empty.isEmpty {
            Text("无有效补做题目 · " + empty.joined(separator:"、") + "。可检查原资料是否已删除、暂停或弃置，恢复后重新进入日课。")
                .font(.caption).foregroundStyle(.secondary)
        }
        if let error = store.checkinLoadError {
            Button("打卡统计暂不可用，点击重试 · " + error) { store.refreshCheckin(); retryPreview += 1 }
        }
        HStack(spacing: 14) {
            if c.todayChecked {
                Label("今天已打卡", systemImage: "checkmark.seal.fill").foregroundStyle(ReviewPalette.done)
            } else if c.todayRest {
                Label("今天是休息日，打卡照样计入", systemImage: "cup.and.saucer").foregroundStyle(ReviewPalette.sub)
            } else {
                Label("核心日课达标并写下日评即打卡", systemImage: "seal").foregroundStyle(ReviewPalette.sub)
            }
            // 6.3.5：有可以补签的日子，在这一行也标出来
            if !c.makeupDays.isEmpty {
                Label("可补签 \(c.makeupDays.count) 天", systemImage: "calendar.badge.plus")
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
        .task(id:days.joined() + String(retryPreview)) {
            let db = store.db
            let review = ReviewSessionRecord.load(key:ReviewSessionRecord.key(theme:nil))
            do {
                var states = [String:String]()
                for day in days {
                    try Task.checkCancellation()
                    states[day] = try await Task.detached(priority:.utility) {
                        try db.makeupAvailability(day:day,review:review)
                    }.value
                }
                try Task.checkCancellation()
                let previous = store.checkin.makeupStreak
                store.lessonAvailability = states
                if previous != store.checkin.makeupStreak { store.onCheckinChanged?() }
            } catch is CancellationError {
            } catch { store.checkinLoadError = error.localizedDescription }
        }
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
    @Binding var lesson: MakeupLessonRequest?
    @State private var returnToToday = false

    var body: some View {
        let summary = store.checkin
        if justDone != nil || !summary.makeupDays.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                if let done = justDone {
                    HStack {
                        Label("已补签 \(Self.dateLabel(done.day)) · 连续打卡 \(done.streak) 天",
                              systemImage: "checkmark.seal.fill")
                            .font(.system(size: 13, weight: .semibold)).foregroundStyle(ReviewPalette.done)
                        if !summary.makeupDays.isEmpty {
                            Spacer()
                            Button("继续今日日课") { store.resumeExamAfterMakeup() }
                                .buttonStyle(.link).handCursor()
                        }
                    }
                }
                if !summary.makeupDays.isEmpty {
                    let selected = picked.flatMap { summary.makeupDays.contains($0) ? $0 : nil } ?? Self.defaultDay(summary)
                    dateList(summary, selected: selected)
                    if let day = selected {
                        Button {
                            lesson = MakeupLessonRequest(day: day)
                        } label: {
                            Label("补做 \(Self.dateLabel(day)) 的日课", systemImage: "list.clipboard")
                        }
                        .buttonStyle(.borderedProminent).handCursor()
                    }
                }
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ReviewPalette.pendingSoft.opacity(0.55), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(ReviewPalette.pending.opacity(0.55)))
            .onChange(of: lesson?.day) { _, day in
                if let day { picked = day }
            }
            .sheet(item: $lesson, onDismiss: {
                guard returnToToday else { return }
                returnToToday = false
                store.resumeExamAfterMakeup()
            }) { request in
                MakeupLessonView(day: request.day) {
                    justDone = (request.day, store.checkin.current)
                    picked = Self.defaultDay(store.checkin)
                    returnToToday = picked == nil
                    lesson = nil
                }
            }
        }
    }

    private func dateList(_ summary: CheckinSummary, selected: String?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("可补签 \(summary.makeupDays.count) 天", systemImage: "calendar.badge.plus")
                .font(.system(size: 17, weight: .semibold)).foregroundStyle(ReviewPalette.ink)
            ForEach(summary.makeupDays, id: \.self) { day in
                Button { picked = day } label: {
                    dateRow(day, selected: day == selected, streak: summary.makeupStreak[day] ?? 0)
                }
                .buttonStyle(.plain).handCursor()
                .accessibilityAddTraits(day == selected ? .isSelected : [])
            }
            Text("可逐日补签过去 \(AppDatabase.makeupWindowDays) 天的漏签，休息日无需补签。")
                .font(.system(size: 12)).foregroundStyle(ReviewPalette.sub)
        }
    }

    private func dateRow(_ day: String, selected: Bool, streak: Int) -> some View {
        HStack(spacing: 8) {
            Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                .foregroundStyle(selected ? ReviewPalette.pending : ReviewPalette.sub)
                .accessibilityHidden(true)
            Text(Self.dateLabel(day) + " · " + (store.lessonAvailability[day] ?? "核对中"))
                .font(.system(size: 13, weight: selected ? .semibold : .regular))
                .foregroundStyle(ReviewPalette.ink)
            Spacer(minLength: 8)
            Text("补签后连续 \(streak) 天")
                .font(.system(size: 12)).foregroundStyle(ReviewPalette.sub)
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

/// 成绩册下方：一年打卡热力图、休息日
struct CheckinSection: View {
    @Binding var lesson: MakeupLessonRequest?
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
            CheckinHeatmap(summary: c, lesson: $lesson)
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
    @Binding var lesson: MakeupLessonRequest?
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
                swatch(fill:.orange.opacity(0.65),stroke:nil)
                Text("部分完成")
                swatch(fill:ReviewPalette.done.opacity(0.5),stroke:nil)
                Text("达标")
                swatch(fill:ReviewPalette.done,stroke:nil)
                Text("完成")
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
                    Text("可补签（点击日期）").foregroundStyle(ReviewPalette.pending)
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
            let tile = RoundedRectangle(cornerRadius: 2.5)
                .fill(summary.partial.contains(key) ? Color.orange.opacity(0.65) : fill(day, rest: rest))
                .overlay(RoundedRectangle(cornerRadius: 2.5).stroke(day?.status == .makeup ? ReviewPalette.done : (isToday ? ReviewPalette.ink.opacity(0.5) : .clear), lineWidth: 1.2))
                // 6.3.5：可以补签的日子：红色虚线框
                .overlay(RoundedRectangle(cornerRadius: 2.5).stroke(canMakeUp ? ReviewPalette.pending : .clear, style: StrokeStyle(lineWidth: 1.4, dash: [2, 1.5])))
                .frame(width: Self.cell, height: Self.cell)
            if canMakeUp {
                Button {
                    lesson = Self.makeupRequest(for: key, in: store.checkin)
                } label: {
                    tile.contentShape(Rectangle().inset(by: -Self.gap / 2))
                }
                .buttonStyle(.plain).handCursor()
                .accessibilityLabel("补签 \(MakeupCard.dateLabel(key))")
                .help(MakeupCard.dateLabel(key) + "：点击补做当日日课并补签（补后连续 \(summary.makeupStreak[key] ?? 0) 天）")
            } else {
                tile.help(Self.tooltip(key, day: day, rest: rest))
            }
        } else {
            Color.clear.frame(width: Self.cell, height: Self.cell)
        }
    }

    static func makeupRequest(for key: String, in summary: CheckinSummary) -> MakeupLessonRequest? {
        guard summary.makeupDays.contains(key) else { return nil }
        return MakeupLessonRequest(day: key)
    }

    private func fill(_ day: CheckinDay?, rest: Bool) -> Color {
        guard let day else { return rest ? ReviewPalette.hair.opacity(0.5) : ReviewPalette.hair }
        switch day.status {
        case .legacy: return ReviewPalette.sub.opacity(0.45)
        case .makeup: return .clear
        case .checked: return ReviewPalette.done.opacity(day.coreComplete == false ? 0.5 : 1)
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
