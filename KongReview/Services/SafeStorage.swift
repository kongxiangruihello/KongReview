import Foundation
import AppKit
import GRDB
import Darwin
import KongReviewCore

struct StorageProblem: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum SafeStorage {
    static let fm = FileManager.default
    static var directory: URL {
        fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/KongReview",isDirectory:true)
    }
    static var live: URL { directory.appendingPathComponent("kongreview.sqlite") }
    static var marker: URL { directory.appendingPathComponent("recovery-in-progress") }
    static func capacity(_ dir: URL) -> Int64? {
        (try? fm.attributesOfFileSystem(forPath:dir.path)[.systemFreeSize] as? NSNumber)?.int64Value
    }
    static func requireSpace(_ directory: URL, bytes: Int64) throws {
        if let free = capacity(directory), free < bytes + 64 * 1024 * 1024 {
            throw StorageProblem("可用磁盘空间不足。请先腾出空间，保留现有学习库及备份。")
        }
    }
    static func validate(_ db: Database, thorough: Bool) throws {
        let check = thorough ? "integrity_check" : "quick_check"
        guard try db.tableExists("highlight"), try db.tableExists("grdb_migrations"),
              try String.fetchAll(db,sql:"PRAGMA " + check) == ["ok"] else {
            throw StorageProblem("学习库未通过完整性检查。请保留原文件并尝试其他备份。")
        }
        if thorough, try Row.fetchOne(db,sql:"PRAGMA foreign_key_check") != nil {
            throw StorageProblem("发现无效的数据关联。请保留原文件。")
        }
    }
    static func verify(_ url: URL, thorough: Bool = false) throws {
        var config = Configuration()
        config.readonly = true
        config.prepareDatabase { AppDatabase.registerFunctions($0) }
        let queue = try DatabaseQueue(path:url.path, configuration:config)
        defer { try? queue.close() }
        try queue.read { try validate($0,thorough:thorough) }
    }

    // Change only the detached copy. A WAL header without its sidecars can
    // prevent read-only opening on macOS. Publish a standalone rollback-journal DB.
    private static func finalizeSnapshot(_ url: URL) throws {
        var config = Configuration()
        config.prepareDatabase { AppDatabase.registerFunctions($0) }
        let queue = try DatabaseQueue(path:url.path,configuration:config)
        do {
            try queue.writeWithoutTransaction { db in
                guard try String.fetchOne(db,sql:"PRAGMA journal_mode=DELETE") == "delete" else {
                    throw StorageProblem("临时快照无法转为独立文件。")
                }
            }
            try queue.close()
        } catch { try? queue.close(); throw error }
        try verify(url)
    }

    // A fully checkpointed WAL database has a consistent main file. Within the
    // writer lock, APFS can clone it without copying unchanged media pages.
    static func snapshot(_ writer: any DatabaseWriter, to temp: URL) throws {
        let dir = temp.deletingLastPathComponent()
        try requireSpace(dir,bytes:0)
        var cloned = false
        if let pool = writer as? DatabasePool {
            cloned = (try? pool.writeWithoutTransaction { db in
                guard try String.fetchOne(db,sql:"PRAGMA journal_mode") == "wal",
                      let r = try Row.fetchOne(db,sql:"PRAGMA wal_checkpoint(PASSIVE)"),
                      (r[0] as Int) == 0, (r[1] as Int) == (r[2] as Int) else { return false }
                return clonefile(pool.path, temp.path, 0) == 0
            }) ?? false
            if cloned {
                do { try finalizeSnapshot(temp); return }
                catch {
                    AppLog.write("文件克隆校验未通过，改用 SQLite 在线备份。")
                    discardTemporary(temp)
                    cloned = false
                }
            }
        }
        if !cloned {
            let bytes = try writer.read { db in
                (try Int64.fetchOne(db,sql:"PRAGMA page_size") ?? 4096) * (try Int64.fetchOne(db,sql:"PRAGMA page_count") ?? 0)
            }
            try requireSpace(dir,bytes:bytes)
            let queue = try DatabaseQueue(path:temp.path)
            do { try writer.backup(to:queue); try queue.close() }
            catch { try? queue.close(); throw error }
        }
        try finalizeSnapshot(temp)
    }
    static func discardTemporary(_ u: URL) {
        for suffix in ["","-shm","-wal","-journal"] {
            let path = u.path + suffix
            if fm.fileExists(atPath:path) { try? fm.removeItem(atPath:path) }
        }
    }
    static func preserveOldLibrary(_ pool: DatabasePool, directory: URL) throws {
        let old = try pool.read { db -> Bool in
            guard try db.tableExists("grdb_migrations"), try db.tableExists("highlight") else { return false }
            return try Int.fetchOne(db, sql:"SELECT 1 FROM grdb_migrations WHERE identifier='v31-scale'") == nil
        }
        guard old else { return }
        let folder = directory.appendingPathComponent("升级前备份",isDirectory:true)
        try fm.createDirectory(at:folder,withIntermediateDirectories:true)
        let temp = folder.appendingPathComponent(".tmp-\(UUID().uuidString).sqlite")
        defer { discardTemporary(temp) }
        try snapshot(pool,to:temp)
        try fm.moveItem(at:temp,to:folder.appendingPathComponent("6.5.0升级前-\(UUID().uuidString).sqlite"))
    }

    // The failed database has no open store. Stage and migrate a disposable copy
    // before touching the original. A marker blocks a blank startup after a crash.
    static func recover(_ source: URL) throws {
        guard source.standardizedFileURL != live.standardizedFileURL else { throw StorageProblem("请选择另一份备份。") }
        let temp = directory.appendingPathComponent(".restore-\(UUID().uuidString).sqlite")
        defer { discardTemporary(temp) }
        try FullBackupService.verifyDatabaseArchive(source)
        try fm.copyItem(at:source,to:temp)
        try FullBackupService.verifyDatabaseArchive(temp)
        let staged = try AppDatabase(DatabaseQueue(path:temp.path))
        try staged.writer.close()
        try verify(temp,thorough:true)
        let original = directory.appendingPathComponent("恢复前原库-\(UUID().uuidString)",isDirectory:true)
        try fm.createDirectory(at:original,withIntermediateDirectories:true)
        try Data(original.path.utf8).write(to:marker,options:.atomic)
        var moved: [(URL,URL)] = []
        do {
            for suffix in ["","-wal","-shm","-journal"] {
                let url = URL(fileURLWithPath:live.path+suffix)
                guard fm.fileExists(atPath:url.path) else { continue }
                let saved = original.appendingPathComponent(url.lastPathComponent)
                try fm.moveItem(at:url,to:saved)
                moved.append((saved,url))
            }
            try fm.moveItem(at:temp,to:live)
        } catch {
            for (saved,url) in moved.reversed() { try fm.moveItem(at:saved,to:url) }
            if fm.fileExists(atPath:live.path) { try fm.removeItem(at:marker) }
            throw error
        }
        try fm.removeItem(at:marker)
    }

    @MainActor static func openWithRecovery() -> AppDatabase {
        var message = ""
        while true {
            do {
                guard !fm.fileExists(atPath:marker.path) else { throw StorageProblem("上次恢复未结束。请检查恢复前原库文件夹，或选择一份完整可用的数据库快照。") }
                return try AppDatabase.makeShared()
            } catch { message = error.localizedDescription }
            while true {
                let alert = NSAlert()
                alert.messageText = "学习库无法打开"
                alert.informativeText = message + "\n原库和升级前快照均会保留。可检查文件、重试，或选择 .sqlite 备份恢复。"
                for title in ["重试","只读检查","选择备份…","打开数据文件夹","退出"] { alert.addButton(withTitle:title) }
                let choice = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
                if choice == 0 { break }
                if choice == 1 {
                    do { try verify(live,thorough:true); message = "SQLite 完整性检查通过。请检查磁盘空间及文件权限。" }
                    catch { message = error.localizedDescription }
                } else if choice == 2 {
                    let panel = NSOpenPanel()
                    panel.directoryURL = directory
                    panel.allowsMultipleSelection = false
                    guard panel.runModal() == .OK, let url = panel.url else { continue }
                    do {
                        try FullBackupService.verifyDatabaseArchive(url)
                        guard let info = BackupInfo.read(url) else { throw StorageProblem("不能读取备份。") }
                        let ask = NSAlert()
                        ask.messageText = "恢复 \(url.lastPathComponent)？"
                        ask.informativeText = "含 \(info.highlights) 条摘录和 \(info.cards) 张卡。将保留故障原库，使用这份备份的副本。"
                        ask.addButton(withTitle:"取消")
                        ask.addButton(withTitle:"恢复")
                        if ask.runModal() == .alertSecondButtonReturn { try recover(url); break }
                    } catch { message = error.localizedDescription }
                } else if choice == 3 { NSWorkspace.shared.open(directory) }
                else { exit(EXIT_SUCCESS) }
            }
        }
    }
}
