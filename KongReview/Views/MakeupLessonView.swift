import SwiftUI
import KongReviewCore

struct MakeupLessonRequest: Identifiable {
    let day: String
    var id: String { day }
}

struct MakeupLessonView: View {
    @Environment(LibraryStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let day: String
    let onDone: () -> Void

    @State private var lesson: MakeupLessonProgress?
    @State private var content: MakeupLessonContent?
    @State private var revealed = false
    @State private var answer = ""
    @State private var score: SelfScore?
    @State private var note = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("补做日课 · \(MakeupCard.dateLabel(day))").font(.title2.bold())
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let lesson {
                        if !lesson.questions.isEmpty || (lesson.waived?.isEmpty == false) {
                            Text(lesson.reconstructed == false ? "原日课题单" : "重建日课 · 依据可用历史资料").foregroundStyle(.secondary)
                            if let n = lesson.waived?.count, n > 0 {
                                Text("原待补 \(n + lesson.questions.count) 题 · 已失效 \(n) 题，单独记录并豁免").foregroundStyle(.orange)
                            }
                        }
                        if let question = lesson.next, let content {
                            Text("第 \(lesson.answers.count + 1) / \(lesson.questions.count) 题")
                                .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                            questionBody(content)
                            TextField("我的回答（可选）", text: $answer, axis: .vertical)
                                .lineLimit(2...5).textFieldStyle(.roundedBorder)
                            if revealed {
                                HStack {
                                    gradeButton(.remembered, question: question)
                                    gradeButton(.partly, question: question)
                                    gradeButton(.forgot, question: question)
                                }
                            } else {
                                Button("想好了，展开对照") { revealed = true }.buttonStyle(.borderedProminent)
                            }
                        } else if lesson.next == nil {
                            finishForm(lesson)
                        }
                    } else if error == nil {
                        ProgressView()
                    }
                    if let error {
                        Text(error).foregroundStyle(ReviewPalette.pending)
                        Button("重新载入") { Task { await load() } }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(22)
        .frame(minWidth: 560, idealWidth: 680, minHeight: 410, idealHeight: 580)
        .task { await load() }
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

    private func gradeButton(_ result: SelfTestResult, question: MakeupLessonQuestion) -> some View {
        Button(result.title) {
            do {
                guard !store.fullBackupBusy else { throw CheckinMakeupError(message: "正在处理完整备份，请稍后再试。") }
                lesson = try store.db.answerMakeupLesson(day: day, question: question, result: result)
                store.lessonAvailability[day] = lesson?.isComplete == true ? "待确认" : "继续补做"
                store.dailyCheckRevision += 1
                error = nil
                try loadQuestion()
            } catch { self.error = error.localizedDescription }
        }
        .buttonStyle(.bordered)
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
