import SwiftUI
import KongReviewCore

struct MakeupLessonRequest: Identifiable {
    let day: String
    var id: String { day }
}

struct MakeupNavigation {
    var request: MakeupLessonRequest?
    var picked: String?
    var justDone: (day: String, streak: Int)?
}

struct MakeupHost<Content: View>: View {
    @Environment(LibraryStore.self) private var store
    @Binding var navigation: MakeupNavigation
    let backTitle: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        if let request = navigation.request {
            MakeupLessonView(day: request.day, backTitle: backTitle) {
                navigation.picked = request.day
                navigation.request = nil
            } onDone: {
                let summary = store.checkin
                navigation.justDone = (request.day, summary.current)
                navigation.picked = MakeupCard.defaultDay(summary)
                navigation.request = nil
                if navigation.picked == nil { store.resumeExamAfterMakeup() }
            }
            .id(request.day)
        } else {
            content()
        }
    }
}

struct LessonRevealButton: View {
    let title: String
    let typing: Bool
    let action: () -> Void

    var body: some View {
        PillButton(icon: "chevron.down", title: title, key: "空格", style: .primary) { action() }
            .keyboardShortcut(typing ? nil : KeyboardShortcut(.space, modifiers: []))
            .padding(.top, 14)
    }
}

struct LessonGradeButtons: View {
    let typing: Bool
    let grade: (SelfTestResult) -> Void

    var body: some View {
        HStack(spacing: 10) {
            ForEach([SelfTestResult.remembered, .partly, .forgot], id: \.rawValue) { r in
                PillButton(title: r.title, key: "\(r.rawValue)", style: r == .remembered ? .primary : .normal) { grade(r) }
                    .keyboardShortcut(typing ? nil : KeyboardShortcut(KeyEquivalent(Character("\(r.rawValue)")), modifiers: []))
            }
            Spacer()
        }
    }
}

struct MakeupLessonView: View {
    @Environment(LibraryStore.self) private var store
    let day: String
    let backTitle: String
    let onBack: () -> Void
    @FocusState private var typing: Bool
    let onDone: () -> Void

    @State private var lesson: MakeupLessonProgress?
    @State private var content: MakeupLessonContent?
    @State private var revealed = false
    @State private var answer = ""
    @State private var score: SelfScore?
    @State private var note = ""
    @State private var retry = 0
    @State private var error: String?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text("补做日课").font(.system(size: 24, weight: .semibold, design: .serif))
                            .foregroundStyle(ReviewPalette.ink)
                        Text(MakeupCard.dateLabel(day)).font(.system(size: 13)).foregroundStyle(ReviewPalette.sub)
                        Spacer()
                        PillButton(icon: "chevron.left", title: backTitle, style: .ghost) { onBack() }
                    }
                    .id("makeup-top")
                    if let lesson {
                        if !lesson.questions.isEmpty || (lesson.waived?.isEmpty == false) {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text(lesson.reconstructed == false ? "原日课题单" : "重建日课 · 依据可用历史资料")
                                    Spacer()
                                    Text("已做 \(lesson.answers.count) / \(lesson.questions.count)").monospacedDigit()
                                }
                                .font(.system(size: 14)).foregroundStyle(ReviewPalette.sub)
                                if !lesson.questions.isEmpty {
                                    ProgressView(value: Double(lesson.answers.count), total: Double(lesson.questions.count))
                                }
                                if let n = lesson.waived?.count, n > 0 {
                                    Text("原待补 \(n + lesson.questions.count) 题 · 已失效 \(n) 题，单独记录并豁免")
                                        .foregroundStyle(ReviewPalette.pending)
                                }
                            }
                        }
                        if let question = lesson.next, let content {
                            ReviewCardContainer(padding: 24) {
                                questionBody(content)
                                if !revealed {
                                    TextField("我的回答（可不写）", text: $answer, axis: .vertical)
                                        .lineLimit(1...4).textFieldStyle(.roundedBorder).focused($typing)
                                        .padding(.top, 10)
                                    LessonRevealButton(title: "想好了，展开对照", typing: typing) {
                                        typing = false
                                        revealed = true
                                    }
                                } else if !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    Text("我的回答：" + answer).font(.system(size: 13)).foregroundStyle(ReviewPalette.sub)
                                        .fixedSize(horizontal: false, vertical: true).padding(.top, 8)
                                }
                            }
                            .id(lesson.answers.count)
                            if revealed {
                                LessonGradeButtons(typing: typing) { grade($0, question: question) }
                            }
                        } else if lesson.next == nil {
                            ReviewCardContainer(padding: 24) { finishForm(lesson) }
                        }
                    } else if error == nil {
                        ProgressView().frame(maxWidth: .infinity).padding(40)
                    }
                    if let error {
                        Text(error).foregroundStyle(ReviewPalette.pending)
                        Button("重新载入") { retry += 1 }
                    }
                }
                .padding(.horizontal, 40).padding(.top, 28).padding(.bottom, 40)
                .frame(maxWidth: 820).frame(maxWidth: .infinity)
            }
            .onChange(of: lesson?.answers.count) {
                proxy.scrollTo("makeup-top", anchor: .top)
            }
        }
        .background(ReviewPalette.page)
        .navigationTitle("补做日课 · \(MakeupCard.dateLabel(day))")
        .task(id: retry) { await load() }
    }

    @ViewBuilder private func questionBody(_ content: MakeupLessonContent) -> some View {
        switch content {
        case .highlight(let highlight):
            let cite = [
                store.source(for: highlight).map { "\($0.author)《\($0.title)》" },
                highlight.location,
            ].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
            let sourceTest = !cite.isEmpty && ExamHighlightMode.pick(for:highlight,day:AppDatabase.bounds(day:day).0) == .source
            Text(sourceTest ? "摘录 · 回想出处与位置" : (cite.isEmpty ? "摘录 · 回忆原文" : "摘录 · " + cite)).font(.headline)
            if sourceTest {
                RichWebText(text:highlight.text,style:.highlight,slot:"makeup-source")
            } else if cite.isEmpty {
                let plain = Markdown.plainText(fromHTML: Markdown.richHTML(highlight.text))
                Text(plain.isEmpty ? "回想这条图片摘录的内容。" : "开头：" + String(plain.prefix(10)))
            }
            if revealed {
                if sourceTest { Text(cite).font(.headline) }
                else { RichWebText(text: highlight.text, style: .highlight, slot: "makeup-highlight") }
                if let translation = highlight.translation, !translation.isEmpty {
                    RichWebText(text: translation, style: .translation, slot: "makeup-translation")
                }
                if let note = highlight.note, !note.isEmpty {
                    RichWebText(text: note, style: .note, slot: "makeup-highlight-note")
                }
            }
        case .card(let card):
            let faces = store.faces(of: card)
            Text("记忆卡 · " + card.deck).font(.headline)
            CardWebView(front: faces.front, back: revealed ? faces.back : nil, store: store, css: store.cardCSS(for: card))
                .frame(height: revealed ? 260 : 190)
        case .reading(let title,let body):
            Text(title).font(.headline)
            Text("先回想内容、进展或解答，再展开核对。")
            if revealed { RichWebText(text:body,style:.note,slot:"makeup-reading") }
        case .note(let note):
            Text("札记 · " + note.title).font(.headline)
            Text("回想这条札记的论证与依据。")
            if revealed { RichWebText(text: note.body, style: .note, slot: "makeup-note") }
        }
    }

    private func grade(_ result: SelfTestResult, question: MakeupLessonQuestion) {
        do {
            guard !store.fullBackupBusy else { throw CheckinMakeupError(message: "正在处理完整备份，请稍后再试。") }
            lesson = try store.db.answerMakeupLesson(day: day, question: question, result: result)
            store.lessonAvailability[day] = lesson?.isComplete == true ? "待确认" : "继续补做"
            store.dailyCheckRevision += 1
            error = nil
            try loadQuestion()
        } catch { self.error = error.localizedDescription }
    }

    private func finishForm(_ lesson: MakeupLessonProgress) -> some View {
        let message: String = {
            if lesson.questions.isEmpty && (lesson.waived?.isEmpty == false) {
                return "这一天剩余题目均已失效并豁免，可确认补签"
            }
            return lesson.questions.isEmpty ? "这一天的日课此前已完成" : "这一天的补做日课已完成"
        }()
        return VStack(alignment: .leading, spacing: 12) {
            Label(message, systemImage: "checkmark.circle").font(.headline).foregroundStyle(ReviewPalette.done)
            Picker("自评（可选）", selection: $score) {
                Text("保留原自评").tag(nil as SelfScore?)
                ForEach(SelfScore.allCases) { item in
                    Text("\(item.rawValue) · \(item.title)").tag(Optional(item))
                }
            }
            TextField("备注（可选）", text: $note).textFieldStyle(.roundedBorder)
            Button("确认补签") {
                error = store.makeUpCheckin(day: day, score: score, note: note)
                if error == nil { onDone() }
            }
            .buttonStyle(.borderedProminent)
        }
    }

    private func load() async {
        do {
            guard !store.fullBackupBusy else { throw CheckinMakeupError(message: "正在处理完整备份，请稍后再试。") }
            let db = store.db, date = day, review = ReviewSessionRecord.load(key:ReviewSessionRecord.key(theme:nil))
            error = nil
            let prepared = try await runDetachedCancellable(priority: .userInitiated) {
                try db.prepareMakeupLesson(day: date, review: review)
            }
            guard !Task.isCancelled else { return }
            lesson = prepared
            if prepared.isComplete { store.lessonAvailability[day] = "待确认" }
            error = nil
            try loadQuestion()
        } catch is CancellationError {
        } catch { self.error = error.localizedDescription }
    }

    private func loadQuestion() throws {
        content = nil
        revealed = false
        answer = ""
        if let question = lesson?.next {
            guard let next = try store.db.makeupContent(question: question) else {
                throw CheckinMakeupError(message: "这道题的资料已变化，请重新载入。")
            }
            content = next
        }
    }
}
