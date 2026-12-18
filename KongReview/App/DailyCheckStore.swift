import Foundation
import KongReviewCore

// MARK: - 5.2.0：今日检查

extension LibraryStore {
    /// 各组此刻的进度：回顾与记忆卡取首页统计，重温取今天的重温队列，自测取本周题中今天的份额
    /// 6.0.3：每周自测并入今日试卷，不再单列
    func dailyCheckCounts(now: Date = Date()) -> [DailyCheckGroup: DailyCheckCount] {
        let h = homeLearningSummary
        // 6.0.7：设了每天的时长，应做按分到的题数算（顺延的不算今天欠的）
        if let b = examBudget(now: now) {
            func capped(_ done: Int, _ left: Int, _ cap: Int?) -> DailyCheckCount {
                DailyCheckCount(done: done, left: cap.map { max(0, min(left, $0 - done)) } ?? left)
            }
            let revisitCap = [ExamKind.note, .block, .question].compactMap { b.cap($0) }.reduce(0, +)
            return [
                .review: capped(h.reviewCompletedCount, h.reviewPendingCount, b.cap(.highlight)),
                .cards: capped(h.cardsStudiedCount, h.cardsDueCount, b.cap(.card)),
                .revisit: capped(revisitCounts.done, revisitCounts.left, revisitCap),
                .annotate: DailyCheckCount(done: annotate.done, left: annotate.left),
            ]
        }
        return [
            .review: DailyCheckCount(done: h.reviewCompletedCount, left: h.reviewPendingCount),
            .cards: DailyCheckCount(done: h.cardsStudiedCount, left: h.cardsDueCount),
            .revisit: DailyCheckCount(done: revisitCounts.done, left: revisitCounts.left),
            .annotate: DailyCheckCount(done: annotate.done, left: annotate.left),
        ]
    }

    /// 6.0.4：卷子上的几组；每天标注设为 0 篇时不列“标注文章”
    var examGroups: [DailyCheckGroup] {
        AnnotateSettings.perDay() > 0 ? DailyCheckGroup.exam : DailyCheckGroup.exam.filter { $0 != .annotate }
    }

    /// 重算今日检查。今天的学习统计还没算出来（或正在重算、或还是昨天的）时只显示、不定应做数，免得把 0 或昨天的数当成今天的应做。
    func refreshDailyCheck() {
        let snapshot = derivedDayKey == ReminderPlan.dayKey(Date()) && !derivedIsLoading
        // 限时计划需要当天的抽题结果。首次准备期间不把临时题数记入打卡表。
        if usesBackgroundStatistics, snapshot, ExamSettings.minutes() > 0,
           ReviewSessionRecord.load(key: ReviewSessionRecord.key(theme: nil))?.day != ReminderPlan.dayKey(Date()) {
            guard !preparingTimedSession else { return }
            preparingTimedSession = true
            Task { [weak self] in
                guard let self else { return }
                defer { self.preparingTimedSession = false }
                do {
                    try await self.prepareTodayReviewSession()
                    self.refreshDailyCheck()
                } catch is CancellationError {
                } catch {
                    self.report(error)
                }
            }
            return
        }
        refreshAnnotate()
        // 6.0.7：设了每天考多久，应做按分到的题数随时重定
        let resnapshot: Set<DailyCheckGroup> = ExamSettings.minutes() > 0 ? [.review, .cards, .revisit] : []
        // 6.3.4：打卡按日课做完算（各组做完，或答过题后点了“收工”）
        do {
            dailyCheck = try db.dailyCheck(current: dailyCheckCounts(), groups: examGroups, snapshot: snapshot, resnapshot: resnapshot,
                                         rule: .lesson(handedIn: examHandedIn))
            lessonLoadError = nil
        } catch { lessonLoadError = error.localizedDescription }
        refreshCheckin()
        dailyCheckRevision += 1
    }

    /// 重算打卡。今天的打卡状态或补签提醒内容变化时，重排提醒。
    func refreshCheckin() {
        let before = rawCheckin
        do {
            rawCheckin = try db.checkinSummary()
            checkinLoadError = nil
        } catch { checkinLoadError = error.localizedDescription; return }
        if rawCheckin.todayChecked != before.todayChecked || rawCheckin.makeupStreak != before.makeupStreak {
            onCheckinChanged?()
        }
    }

    /// 6.0.3：今日检查即今日试卷
    func openDailyCheck() { openExam() }

    /// 从今日检查进入某一组
    func openDailyCheckGroup(_ group: DailyCheckGroup) {
        switch group {
        case .review: openTodayReview()
        case .cards:
            guard todayCardPending.total > 0 else { openCardsHome(); return }
            if deckSummaryCache.filter({ $0.counts.total > 0 }).count > 1 { startStudyAllDecks() } else { startSuggestedStudy() }
            selection = .cards
        case .revisit: openRevisit()
        case .selfTest: openSelfTest()
        case .annotate: openExam()
        }
    }

    /// 今天跳过或恢复一组
    func setDailyCheckGroup(_ group: DailyCheckGroup, skipped: Bool) {
        guard !fullBackupBusy else { return }
        do {
            try db.setDailyCheckGroup(group, skipped: skipped)
            refreshDailyCheck()
        } catch { report(error) }
    }
}

// MARK: - 5.2.1：日评分

extension LibraryStore {
    /// 写今天的自评与一句话
    func saveSelfScore(_ score: SelfScore?, note: String) {
        guard !fullBackupBusy else { return }
        do {
            try db.saveSelfScore(score, note: note)
            refreshCheckin()
            dailyCheckRevision += 1
        } catch { report(error) }
    }
}

// MARK: - 5.2.2：打卡

extension LibraryStore {
    /// 自今天起设定每周的休息日（nil 为不设）
    func setRestWeekday(_ weekday: Int?) {
        guard !fullBackupBusy else { return }
        do {
            try db.setRestWeekday(weekday)
            refreshCheckin()
            dailyCheckRevision += 1
        } catch { report(error) }
    }

    /// 补签某一天；不成时返回原因
    @discardableResult
    func makeUpCheckin(day: String, score: SelfScore?, note: String) -> String? {
        guard !fullBackupBusy else { return "正在处理完整备份，请稍后再试。" }
        do {
            try db.makeUpCheckin(day: day, score: score, note: note)
            refreshCheckin()
            dailyCheckRevision += 1
            return nil
        } catch let e as CheckinMakeupError {
            return e.message
        } catch {
            report(error)
            return error.localizedDescription
        }
    }

    /// 记下连续中断的原因
    func recordStreakBreak(_ reason: StreakBreakReason) {
        guard !fullBackupBusy, let day = checkin.brokenOn else { return }
        do {
            try db.recordStreakBreak(day: day, reason: reason)
            refreshCheckin()
        } catch { report(error) }
    }
}
