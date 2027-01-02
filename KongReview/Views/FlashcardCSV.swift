import AppKit
import SwiftUI
import UniformTypeIdentifiers
import KongReviewCore
import GRDB

struct FlashcardCSV: Identifiable {
    let id: UUID
    struct Entry {
        let front, back, deck, joined: String
        let tags: [String]
    }
    let entries: [Entry]
    let invalid: [Int]
    let hasHeader: Bool

    struct Problem: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    struct Mapping: Equatable {
        var header: Bool
        var front, back, deck, tags: Int
        var valid: Bool {
            let used = [front, back, deck, tags].filter { $0 >= 0 }
            return front >= 0 && back >= 0 && Set(used).count == used.count
        }
    }
    let rows: [[String]]
    let mapping: Mapping
    let width: Int

    init(_ input: String, allowMapping: Bool = false) throws {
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
        let names = first.map {
            $0.lowercased().filter { !$0.isWhitespace && !"_-：:（()）*".contains($0) }
        }
        func column(_ aliases: [String]) -> Int? {
            for name in aliases {
                if let index = names.firstIndex(of: name) { return index }
            }
            return nil
        }
        let f = column(["正面","问题","题目","题干","卡片正面","正面问题","问","front","question","prompt","term","q"])
        let b = column(["背面","答案","正确答案","参考答案","标准答案","卡片背面","背面答案","回答","答","back","answer","correctanswer","response","definition","a","解析","答案解析"])
        let d = column(["牌组","卡组","deck"])
        let t = column(["标签","tags","tag"])
        let header = (f != nil && b != nil) || ((f != nil || b != nil) && (first.count > 2 || d != nil || t != nil))
        let width = rows.map(\.count).max() ?? first.count
        let map = Mapping(header: header, front: header ? (f ?? -1) : 0, back: header ? (b ?? -1) : 1,
                          deck: header ? (d ?? -1) : (width >= 3 && width <= 4 ? 2 : -1),
                          tags: header ? (t ?? -1) : (width == 4 ? 3 : -1))
        self.init(id: UUID(), rows: rows, mapping: map, width: width)
        if !allowMapping && (entries.isEmpty || (!header && first.count > 4)) {
            throw Problem(message: "请检查正面和背面列是否正确。")
        }
    }

    func remapped(_ map: Mapping) -> FlashcardCSV {
        FlashcardCSV(id: id, rows: rows, mapping: map, width: width)
    }

    private init(id: UUID, rows: [[String]], mapping: Mapping, width: Int) {
        self.id = id
        self.rows = rows
        self.mapping = mapping
        self.width = width
        let header = mapping.header
        let deckIndex = mapping.deck, tagIndex = mapping.tags
        var result = [Entry](), skipped = [Int]()
        for (index, row) in rows.enumerated().dropFirst(header ? 1 : 0) {
            func value(_ i: Int?) -> String {
                guard let i, row.indices.contains(i) else { return "" }
                return row[i].trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let front = value(mapping.front), back = value(mapping.back)
            guard mapping.valid, row.count <= (header ? rows[0].count : width), !front.isEmpty, !back.isEmpty else {
                skipped.append(index + 1)
                continue
            }
            var seen = Set<String>()
            let tags = value(tagIndex).split { $0.isWhitespace || ",，;；、".contains($0) }
                .map { String($0.drop(while: { $0 == "#" })) }
                .filter { !$0.isEmpty && seen.insert($0).inserted }
            result.append(Entry(front: front, back: back, deck: value(deckIndex), joined: row.joined(separator: ","), tags: tags))
        }
        entries = result
        invalid = skipped
        hasHeader = header
    }
}

extension AppDatabase {
    // Repair only unambiguous ordinary cards. Never insert, reset scheduling or overwrite an answer.
    func fillMissingCSVAnswers(_ file: FlashcardCSV, defaultDeck: String, splitJoined: Bool = false) throws -> Int {
        try writer.write { db in
            var answers = [[String]: Set<String>]()
            var importedTags = [[String]: [String]]()
            var targets = [[String]: Set<String>]()
            var aliases = [[String]: Set<[String]>]()
            for entry in file.entries {
                let key = [splitJoined || entry.deck.isEmpty ? defaultDeck : entry.deck, entry.front]
                answers[key, default: []].insert(entry.back)
                let oldKey = [key[0], splitJoined ? entry.joined : entry.front]
                aliases[oldKey, default: []].insert(key)
                if splitJoined { importedTags[oldKey] = entry.tags }
                targets[key, default: []].insert(oldKey[1])
            }
            var matches = [[String]: [Int64]]()
            let rows = try Row.fetchCursor(db, sql: "SELECT id, deck, front FROM card WHERE deletedAt IS NULL")
            while let row = try rows.next() {
                let key: [String] = [row["deck"], row["front"]]
                if let candidates = aliases[key], candidates.count == 1, let target = candidates.first {
                    matches[target, default: []].append(row["id"])
                } else if splitJoined && answers[key] != nil {
                    matches[key, default: []].append(row["id"])
                }
            }
            var count = 0
            for (key, ids) in matches where ids.count == 1 {
                guard answers[key]?.count == 1, let answer = answers[key]?.first, var card = try Card.fetchOne(db, key: ids[0]),
                      targets[key]?.contains(card.front) == true, aliases[[key[0], card.front]]?.count == 1,
                      card.noteType == nil, card.fields.isEmpty, card.ankiGuid == nil,
                      card.highlightId == nil, (card.sections ?? []).isEmpty,
                      card.back.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                for tag in importedTags[[key[0], card.front]] ?? [] where !card.tags.contains(tag) {
                    card.tags.append(tag)
                }
                card.front = key[1]
                card.back = answer
                card.updatedAt = Date()
                try card.update(db)
                count += 1
            }
            return count
        }
    }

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
                let file = try FlashcardCSV(text, allowMapping: true)
                await MainActor.run {
                    self.importProgress = nil
                    self.flashcardCSV = file
                }
            } catch {
                await MainActor.run { self.importProgress = nil; self.report(error) }
            }
        }
    }

    func confirmFlashcards(_ file: FlashcardCSV, deck: String, repair: Bool, splitJoined: Bool) {
        guard flashcardCSV?.id == file.id, importProgress == nil, !fullBackupBusy else { return }
        let database = db
        importProgress = "正在备份学习库并导入闪卡…"
        Task.detached(priority: .userInitiated) {
            do {
                try BackupService.backupNow(db: database)
                let count = repair ? try database.fillMissingCSVAnswers(file, defaultDeck: deck, splitJoined: splitJoined) : try database.importFlashcards(file, defaultDeck: deck)
                await MainActor.run {
                    self.flashcardCSV = nil
                    self.importProgress = nil
                    self.reload()
                    self.selection = .cards
                    self.infoMessage = repair ? "已补回 \(count) 张卡片的空白答案。未新增卡片，未覆盖已有答案。导入前已自动备份。" : "已导入 \(count) 张闪卡，跳过重复 \(file.entries.count - count) 张、无效 \(file.invalid.count) 条。导入前已自动备份。"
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
    @State private var file: FlashcardCSV
    @State private var repair = false
    @State private var splitJoined = false
    @State private var updating = false
    @State private var mapping: FlashcardCSV.Mapping
    init(file: FlashcardCSV) {
        _file = State(initialValue: file)
        _mapping = State(initialValue: file.mapping)
    }

    private func column(_ title: String, _ index: Binding<Int>, optional: Bool = false) -> some View {
        Picker(title, selection: index) {
            Text(optional ? "忽略" : "请选择").tag(-1)
            ForEach(0..<file.width, id: \.self) { i in
                let sample = file.rows[0].indices.contains(i) ? String(file.rows[0][i].prefix(20)) : ""
                Text("\(i+1) · \(sample)").tag(i)
            }
        }
    }

    @State private var deck = "默认"
    private var trimmed: String { deck.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("导入 CSV 闪卡").font(.title2.bold())
            Toggle("首行是表头", isOn: $mapping.header)
            HStack {
                column("正面", $mapping.front)
                column("答案", $mapping.back)
            }
            HStack {
                column("牌组", $mapping.deck, optional: true)
                column("标签", $mapping.tags, optional: true)
            }
            if !mapping.valid {
                Text("请选择正面和答案列，每一列只能使用一次。").foregroundStyle(.orange)
            } else if updating || mapping != file.mapping {
                ProgressView().controlSize(.small)
            } else if file.entries.isEmpty {
                Text("未找到完整问答，请检查列选择和文件内容。").foregroundStyle(.orange)
            }
            if (repair && splitJoined) || mapping.deck < 0 || file.entries.contains(where: { $0.deck.isEmpty }) {
                HStack {
                    Text(repair && splitJoined ? "原牌组" : "空白牌组归入")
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
                        Text("正面　" + entry.front).fontWeight(.medium)
                        Text("答案　" + entry.back).foregroundStyle(.secondary)
                        Text(([(repair && splitJoined) || entry.deck.isEmpty ? trimmed : entry.deck] + entry.tags.map { "#" + $0 }).joined(separator: "   "))
                            .font(.caption).foregroundStyle(.tint)
                        Divider()
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }.frame(height: 150)
            if !file.invalid.isEmpty {
                Text("将跳过 \(file.invalid.count) 条正背面缺失或列数异常的记录。记录序号（最多列出 8 条，含表头，不计空行）\(file.invalid.prefix(8).map { String($0) }.joined(separator: "、"))")
                    .foregroundStyle(.orange)
            }
            Toggle("只补空白答案，不新增卡片", isOn: $repair)
            if repair {
                Toggle("正面混入了整行 CSV，按原牌组拆回问答并合并标签", isOn: $splitJoined)
            }
            Text(repair ? "请选原牌组。仅补回同牌组、同正面且唯一匹配的普通卡片，跳过多解、已有答案和特殊卡片。操作前自动备份。" : "导入前自动备份。同一牌组内正面、背面均相同的卡只保留首张，已有卡片及学习进度保持不变。")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                if let progress = store.importProgress {
                    ProgressView().controlSize(.small)
                    Text(progress)
                }
                Spacer()
                Button("取消") { store.flashcardCSV = nil }.keyboardShortcut(.cancelAction)
                Button(repair ? "确认补回" : "确认导入") { store.confirmFlashcards(file, deck: trimmed, repair: repair, splitJoined: splitJoined) }
                    .keyboardShortcut(.defaultAction).disabled(!mapping.valid || mapping != file.mapping || updating || file.entries.isEmpty || (trimmed.isEmpty && ((repair && splitJoined) || file.entries.contains { $0.deck.isEmpty })) || store.fullBackupBusy)
            }
        }
        .padding(20).frame(width: 600)
        .task(id: mapping) {
            guard mapping != file.mapping else { updating = false; return }
            updating = true
            let source = file, selection = mapping
            let result = await Task.detached(priority: .userInitiated) { source.remapped(selection) }.value
            guard !Task.isCancelled else { return }
            file = result
            updating = false
        }
        .disabled(store.importProgress != nil)
        .interactiveDismissDisabled(store.importProgress != nil)
    }
}
