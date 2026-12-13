import KongReviewCore
import SwiftUI
import GRDB

struct StorageHealthView: View {
    @Environment(LibraryStore.self) private var store
    @State private var usage: [(String,Int64)] = []
    @State private var pending: Int?
    @State private var free: Int64?
    @State private var busy = false
    @State private var report = ""
    @State private var refresh = 0

    var body: some View {
        let f = ByteCountFormatter()
        LabeledContent("数据文件",value:f.string(fromByteCount:store.db.fileSize()))
        ForEach(Array(usage.enumerated()), id:\.offset) { _, item in
            LabeledContent(item.0,value:f.string(fromByteCount:item.1)).font(.caption).foregroundStyle(.secondary)
        }
        if let free {
            LabeledContent("磁盘可用空间",value:f.string(fromByteCount:free))
            if free < max(1_073_741_824,store.db.fileSize()) {
                Text("可用空间较少，备份或整理前请先腾出空间。").foregroundStyle(.orange)
            }
        }
        if let pending {
            LabeledContent("待更新搜索索引", value:"\(pending) 条")
        }
        if let ms = store.lastPaperMilliseconds {
            LabeledContent("上次日课组卷", value:String(format:"%.1f 毫秒",ms))
        }
        if let date = store.lastPressure { LabeledContent("上次内存压力提醒",value:date.formatted()) }
        HStack {
            Button("刷新统计") { refresh += 1; store.scheduleSearchIndex() }
            Button("检查学习库") { verify(backup:false) }
            Button("校验最近备份") { verify(backup:true) }
            if busy { ProgressView().controlSize(.small) }
        }
        .disabled(busy || store.maintenanceProgress != nil)
        .task(id:refresh) {
            let db = store.db
            let data = await Task.detached(priority:.utility) {
                let count = try? db.writer.read { try Int.fetchOne($0,sql:"SELECT COUNT(*) FROM kr_pending") }
                return ((try? db.storageBreakdown()) ?? [],SafeStorage.capacity(SafeStorage.directory),count)
            }.value
            guard !Task.isCancelled else { return }
            usage = data.0; free = data.1; pending = data.2
        }
        if !report.isEmpty { Text(report).font(.caption).textSelection(.enabled) }
    }

    private func verify(backup: Bool) {
        busy = true
        report = ""
        let db = store.db
        Task {
            let result = await Task.detached(priority:.utility) { () -> String in
                do {
                    if backup {
                        let dir = try BackupService.directory()
                        let files = try FileManager.default.contentsOfDirectory(at:dir,includingPropertiesForKeys:nil)
                        guard let file = files.filter({ BackupPolicy.isBackupFile($0.lastPathComponent) })
                            .max(by:{ $0.lastPathComponent < $1.lastPathComponent }) else { return "没有找到每日备份。" }
                        try FullBackupService.verifyDatabaseArchive(file)
                        return "校验通过 · " + file.lastPathComponent
                    }
                    try db.writer.read { try SafeStorage.validate($0,thorough:true) }
                    return "学习库完整性和数据关联检查通过。"
                } catch { return "检查未通过 · " + error.localizedDescription }
            }.value
            report = result
            busy = false
        }
    }
}
