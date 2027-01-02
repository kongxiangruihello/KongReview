import AppKit
import SwiftUI
import UniformTypeIdentifiers
import KongReviewCore
import GRDB

struct FlashcardCSV: Identifiable {
    let id = UUID()
    struct Entry {
        let front, back, deck: String
        let tags: [String]
    }
    let entries: [Entry]
    let invalid: [Int]
    let hasHeader: Bool

    struct Problem: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    init(_ input: String) throws {
        let text = input.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        // The shared CSV reader is permissive. Reject broken quoting before it can merge records.
        var quoted = false, closed = false, start = true
        for byte in text.utf8.dropFirst(text.hasPrefix("\u{feff}") ? 3 : 0) {
            if byte == 34 {
                guard quoted || start || closed else { throw Problem(message: "字段中的英文双引号请写成两个双引号，并用双引号包住整列内容。") }
                closed = quoted
                quoted.toggle()
                start = false
            } else if !quoted {
                start = byte == 44 || byte == 10
                if closed && !start { throw Problem(message: "结束引号后应为逗号或换行。") }
                closed = false
            }
        }
        guard !quoted else { throw Problem(message: "CSV 有未闭合的双引号，请检查后重试。") }
        let rows = CSV.parse(text)
        guard let first = rows.first, first.count >= 2 else {
            throw Problem(message: "请使用 UTF-8 CSV，以英文逗号分隔正面和背面。")
        }
        let names = first.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        func column(_ aliases: [String]) -> Int? { names.firstIndex { aliases.contains($0) } }
        let f = column(["正面","问题","题目","问","front","question"])
        let b = column(["背面","答案","回答","答","back","answer"])
        let header = f != nil && b != nil
        if !header && first.count > 4 {
            throw Problem(message: "无表头时请按正面、背面、牌组、标签排列，含英文逗号的内容请用双引号包住。")
        }
        let deckIndex = header ? column(["牌组","卡组","deck"]) : 2
        let tagIndex = header ? column(["标签","tags","tag"]) : 3
        var result = [Entry](), skipped = [Int]()
        for (index, row) in rows.enumerated().dropFirst(header ? 1 : 0) {
            func value(_ i: Int?) -> String {
                guard let i, row.indices.contains(i) else { return "" }
                return row[i].trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let front = value(header ? f : 0), back = value(header ? b : 1)
            guard row.count <= (header ? first.count : 4), !front.isEmpty, !back.isEmpty else {
                skipped.append(index + 1)
                continue
            }
            var seen = Set<String>()
            let tags = value(tagIndex).split { $0.isWhitespace || ",，;；、".contains($0) }
                .map { String($0.drop(while: { $0 == "#" })) }
                .filter { !$0.isEmpty && seen.insert($0).inserted }
            result.append(Entry(front: front, back: back, deck: value(deckIndex), tags: tags))
        }
        guard !result.isEmpty else { throw Problem(message: "没有有效闪卡。请检查正面、背面是否都有内容，列数是否正确。") }
        entries = result
        invalid = skipped
        hasHeader = header
    }
}

extension AppDatabase {
    func importFlashcards(_ file: FlashcardCSV, defaultDeck: String) throws -> Int {
        try writer.write { db in
            var pending = Set(file.entries.map { [$0.deck.isEmpty ? defaultDeck : $0.deck, $0.front, $0.back] })
            let rows = try Row.fetchCursor(db, sql: "SELECT deck, front, back FROM card WHERE deletedAt IS NULL")
            while let row = try rows.next() {
                pending.remove([row["deck"], row["front"], row["back"]])
            }
            var count = 0
            for entry in file.entries {
                let deck = entry.deck.isEmpty ? defaultDeck : entry.deck
                guard pending.remove([deck, entry.front, entry.back]) != nil else { continue }
                var card = Card(deck: deck, front: entry.front, back: entry.back, tags: entry.tags)
                try card.insert(db)
                count += 1
            }
            return count
        }
    }
}

extension LibraryStore {
    func chooseFlashcardCSV() {
        guard !fullBackupBusy, importProgress == nil, flashcardCSV == nil else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.message = "请选择 UTF-8 CSV 文件。列顺序为正面、背面、牌组（可选）、标签（可选）。"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        importProgress = "正在读取 CSV…"
        Task.detached(priority: .userInitiated) {
            do {
                let data = try Data(contentsOf: url)
                guard let text = String(data: data, encoding: .utf8) else {
                    throw FlashcardCSV.Problem(message: "请将文件另存为 CSV UTF-8（逗号分隔）后重试。")
                }
                let file = try FlashcardCSV(text)
                await MainActor.run {
                    self.importProgress = nil
                    self.flashcardCSV = file
                }
            } catch {
                await MainActor.run { self.importProgress = nil; self.report(error) }
            }
        }
    }

    func confirmFlashcards(_ file: FlashcardCSV, deck: String) {
        guard flashcardCSV?.id == file.id, importProgress == nil, !fullBackupBusy else { return }
        let database = db
        importProgress = "正在备份学习库并导入闪卡…"
        Task.detached(priority: .userInitiated) {
            do {
                try BackupService.backupNow(db: database)
                let count = try database.importFlashcards(file, defaultDeck: deck)
                await MainActor.run {
                    self.flashcardCSV = nil
                    self.importProgress = nil
                    self.reload()
                    self.selection = .cards
                    self.infoMessage = "已导入 \(count) 张闪卡，跳过重复 \(file.entries.count - count) 张、无效 \(file.invalid.count) 条。导入前已自动备份。"
                }
            } catch {
                await MainActor.run {
                    self.flashcardCSV = nil
                    self.importProgress = nil
                    self.report(error)
                }
            }
        }
    }
}

struct FlashcardCSVPreview: View {
    @Environment(LibraryStore.self) private var store
    let file: FlashcardCSV
    @State private var deck = "默认"
    private var trimmed: String { deck.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("导入 CSV 闪卡").font(.title2.bold())
            Text(file.hasHeader ? "已按表头匹配列" : "无表头，按正面、背面、牌组、标签的顺序读取")
                .foregroundStyle(.secondary)
            if file.entries.contains(where: { $0.deck.isEmpty }) {
                HStack {
                    Text("空白牌组归入")
                    TextField("输入牌组名称", text: $deck)
                    Menu("已有牌组") {
                        ForEach(store.deckSummaryCache.map(\.name), id: \.self) { name in
                            Button(name) { deck = name }
                        }
                    }.fixedSize()
                }
            }
            Text("有效 \(file.entries.count) 条，预览前 \(min(5, file.entries.count)) 条").font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(0..<min(5, file.entries.count), id: \.self) { i in
                        let entry = file.entries[i]
                        Text(entry.front).fontWeight(.medium)
                        Text(entry.back).foregroundStyle(.secondary)
                        Text(([entry.deck.isEmpty ? trimmed : entry.deck] + entry.tags.map { "#" + $0 }).joined(separator: "   "))
                            .font(.caption).foregroundStyle(.tint)
                        Divider()
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }.frame(height: 250)
            if !file.invalid.isEmpty {
                Text("将跳过 \(file.invalid.count) 条正背面缺失或列数异常的记录。记录序号（最多列出 8 条，含表头，不计空行）\(file.invalid.prefix(8).map { String($0) }.joined(separator: "、"))")
                    .foregroundStyle(.orange)
            }
            Text("导入前自动备份。同一牌组内正面、背面均相同的卡只保留首张，已有卡片及学习进度保持不变。")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                if let progress = store.importProgress {
                    ProgressView().controlSize(.small)
                    Text(progress)
                }
                Spacer()
                Button("取消") { store.flashcardCSV = nil }.keyboardShortcut(.cancelAction)
                Button("确认导入") { store.confirmFlashcards(file, deck: trimmed) }
                    .keyboardShortcut(.defaultAction).disabled(trimmed.isEmpty || store.fullBackupBusy)
            }
        }
        .padding(24).frame(width: 580)
        .disabled(store.importProgress != nil)
        .interactiveDismissDisabled(store.importProgress != nil)
    }
}
