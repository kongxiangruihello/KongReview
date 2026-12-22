import Foundation
import GRDB
import KongReviewCore

extension AppDatabase {
    static let noteKeyFunction = DatabaseFunction("kr_title_key", argumentCount: 1, pure: true) { values in
        WikiLinks.key(String.fromDatabaseValue(values[0]) ?? "")
    }
    static let mentionsFunction = DatabaseFunction("kr_mentions", argumentCount: 1, pure: true) { values in
        guard let s = String.fromDatabaseValue(values[0]), s.contains("[[") else { return "[]" }
        return tagsJSON(WikiLinks.titles(in: s).map { WikiLinks.key($0) })
    }

    static func installScale(_ db: Database) throws {
        try db.execute(sql: """
        CREATE INDEX kr_reviews_day ON review_event(kind,at,cardId,answer);
        CREATE INDEX kr_card_history ON review_event(cardId,kind,at,id);
        CREATE INDEX kr_test_day ON self_test_log(setKey,at,result);
        CREATE INDEX kr_test_kind ON self_test_log(kind,at,recordId,result);
        CREATE INDEX kr_test_at ON self_test_log(at);
        CREATE INDEX kr_revisit_day ON revisit_log(kind,at,recordId);
        CREATE INDEX kr_daily_status ON daily_checkin(day) WHERE status IS NOT NULL;
        CREATE INDEX kr_notes_date ON idea_note(deletedAt,updatedAt DESC,id DESC);
        CREATE INDEX kr_card_due ON card(state,due,createdAt DESC,id DESC,deck) WHERE isSuspended=0 AND deletedAt IS NULL;
        CREATE INDEX kr_card_new ON card(createdAt,id,deck) WHERE state='new' AND isSuspended=0 AND deletedAt IS NULL;
        CREATE INDEX kr_card_date ON card(createdAt DESC,id DESC) WHERE deletedAt IS NULL;
        CREATE INDEX kr_pool ON highlight(createdAt DESC,id DESC,sourceId,isFavorite,frequency,lastSurfacedAt)
          WHERE isDiscarded=0 AND deletedAt IS NULL;
        CREATE INDEX kr_highlight_source ON highlight(sourceId) WHERE isDiscarded=0 AND deletedAt IS NULL;
        CREATE INDEX kr_recent ON highlight(deletedAt,createdAt);
        CREATE INDEX kr_folio_time ON kongfolio_item(targetKind,targetId,importedAt);
        CREATE TABLE kr_titles(id INTEGER PRIMARY KEY, titleKey TEXT NOT NULL);
        CREATE INDEX kr_titles_lookup ON kr_titles(titleKey);
        CREATE TABLE kr_links(noteId INTEGER, titleKey TEXT, PRIMARY KEY(noteId,titleKey));
        CREATE INDEX kr_links_target ON kr_links(titleKey,noteId);
        INSERT INTO kr_titles SELECT id,kr_title_key(title) FROM idea_note;
        INSERT INTO kr_links SELECT n.id,j.value FROM idea_note n,json_each(kr_mentions(n.body)) j WHERE n.body LIKE '%[[%';
        CREATE TABLE kr_note_changes(id INTEGER PRIMARY KEY);
        CREATE TRIGGER kr_notes_insert AFTER INSERT ON idea_note BEGIN
          INSERT INTO kr_note_changes VALUES(new.id) ON CONFLICT DO NOTHING;
        END;
        CREATE TRIGGER kr_notes_update AFTER UPDATE OF title,body ON idea_note
        WHEN new.title IS NOT old.title OR new.body IS NOT old.body BEGIN
          INSERT INTO kr_note_changes VALUES(new.id) ON CONFLICT DO NOTHING;
        END;
        CREATE TRIGGER kr_notes_delete AFTER DELETE ON idea_note BEGIN
          DELETE FROM kr_titles WHERE id=old.id;
          DELETE FROM kr_links WHERE noteId=old.id;
        END;
        """)
    }

    // Older versions can still write notes without registering new SQLite functions.
    static func syncNoteKeys(_ db: Database) throws {
        guard try db.tableExists("kr_note_changes"),
              try Int.fetchOne(db,sql:"SELECT 1 FROM kr_note_changes LIMIT 1") != nil else { return }
        try db.execute(sql:"""
            DELETE FROM kr_titles WHERE id IN (SELECT id FROM kr_note_changes);
            DELETE FROM kr_links WHERE noteId IN (SELECT id FROM kr_note_changes);
            INSERT INTO kr_titles SELECT id,kr_title_key(title) FROM idea_note WHERE id IN (SELECT id FROM kr_note_changes);
            INSERT INTO kr_links SELECT n.id,j.value FROM idea_note n,json_each(kr_mentions(n.body)) j
              WHERE n.id IN (SELECT id FROM kr_note_changes);
            DELETE FROM kr_note_changes;
            """)
    }

    static func refreshLinks(_ db: Database, id: Int64, titles: [String]) throws {
        guard try db.tableExists("kr_links") else { try rebuildAllIdeaNoteLinks(db); return }
        try syncNoteKeys(db)
        var ids: Set<Int64> = [id]
        for key in Set(titles.map { WikiLinks.key($0) }) {
            ids.formUnion(try Int64.fetchAll(db, sql: "SELECT noteId FROM kr_links WHERE titleKey=?", arguments: [key]))
        }
        for from in ids.sorted() {
            if let body = try String.fetchOne(db, sql:"SELECT body FROM idea_note WHERE id=?", arguments:[from]) {
                try rebuildIdeaNoteLinks(db, noteId: from, body: body)
            }
        }
    }

    // The daily paper does not use mastery. Preserve the same seeded iteration order.
    func drawExamIDs(now: Date, count: Int, excluding: Set<Int64>, multipliers: [Int64:Double], coverage: Bool = false) throws -> [Int64] {
        try writer.read { try Self.sampleHighlights($0,now:now,count:count,excluding:excluding,multipliers:multipliers,allowed:nil,coverage:coverage) }
    }

    static func sampleHighlights(_ db: Database, now:Date, count:Int, excluding:Set<Int64>, multipliers:[Int64:Double], allowed:Set<Int64>?, coverage:Bool, createdBefore:Date? = nil, maxTextLength:Int? = nil) throws -> [Int64] {
        guard count > 0 else { return [] }
        let scheduler = ReviewScheduler(config:.init(dailyCount:count, masteryLimit:0))
        do {
            var rng = SeededGenerator.forDay(now)
            var weights: [Int64:Double] = [:]
            let sources = try Row.fetchCursor(db, sql:"SELECT id,reviewWeight FROM source")
            while let s = try sources.next() { weights[s[0]] = s[1] }
            var sql = """
                SELECT id,sourceId,isFavorite,frequency,lastSurfacedAt FROM highlight
                WHERE isDiscarded=0 AND deletedAt IS NULL
                """
            var args: [any DatabaseValueConvertible] = []
            if let createdBefore {
                sql += " AND createdAt<?"
                args.append(createdBefore)
            }
            if let maxTextLength {
                sql += " AND length(text)<?"
                args.append(maxTextLength)
            }
            sql += " ORDER BY createdAt DESC,id DESC"
            let rows = try Row.fetchCursor(db, sql:sql, arguments:StatementArguments(args))
            // Keep only the highest keys. Swift's stable sort preserves the old
            // tie order. A two-batch buffer bounds memory even for a very large library.
            var best: [(id:Int64,score:Double)] = []
            var floor = -Double.infinity
            let staleCutoff = now.addingTimeInterval(-90 * 86400)
            // 列序与上方 SELECT 对应，避免逐条查列名、构造整条摘录。
            var scanned = 0
            while let r = try rows.next() {
                if scanned % 1024 == 0 { try Task.checkCancellation() }
                scanned += 1
                let id: Int64 = r[0]
                if excluding.contains(id) || allowed?.contains(id) == false { continue }
                let sourceID: Int64? = r[1]
                let last: Date? = r[4]
                var w = scheduler.weight(isFavorite:r[2], frequency:r[3], lastSurfacedAt:last,
                                         sourceWeight:sourceID.flatMap { weights[$0] } ?? 1, now:now)
                guard w > 0 else { continue }
                if let m = multipliers[id] { w = max(scheduler.config.minimumWeight,w*m) }
                if coverage, last == nil || last! <= staleCutoff { w *= 1.5 }
                let score = Foundation.log(Double.random(in:Double.leastNonzeroMagnitude..<1,using:&rng)) / w
                if score < floor { continue }
                best.append((id,score))
                if best.count / 2 >= count {
                    best.sort { $0.score > $1.score }
                    best.removeLast(best.count-count)
                    floor = best[count-1].score
                }
            }
            return best.sorted { $0.score > $1.score }.prefix(count).map { $0.id }
        }
    }

    func nextExamCard(now: Date, learningOnly: Bool, limits: DailyLimitSettings, deck: String? = nil) throws -> Card? {
        try writer.read { db in
            var active = " FROM card WHERE deletedAt IS NULL AND isSuspended=0 AND "
            var deckArgs: StatementArguments = []
            if let deck { active += "deck=? AND "; deckArgs = [deck] }
            let learn = try Int64.fetchOne(db, sql: "SELECT id" + active + """
                state IN ('learning','relearning') AND due<=? ORDER BY due,createdAt DESC,id DESC LIMIT 1
                """, arguments:deckArgs + [now.addingTimeInterval(1200)])
            let first = try learn.flatMap { try Card.fetchOne(db,key:$0) }
            if learningOnly || (first.map { $0.due <= now } ?? false) { return first }
            let ledger = try Self.fetchDailyLimitLedger(db, now: now, calendar: .current, limits: limits)
            let end = Calendar.current.startOfDay(for: now).addingTimeInterval(86400)
            for review in [true,false] {
                if (review ? ledger.totalLeft.review : ledger.totalLeft.new) <= 0 { continue }
                let condition = review ? "state='review' AND due<? ORDER BY due,createdAt DESC,id DESC" :
                    "state='new' ORDER BY createdAt,id"
                let args: StatementArguments = review ? [end] : []
                let rows = try Row.fetchCursor(db, sql:"SELECT id,deck" + active + condition, arguments:deckArgs + args)
                var blocked = Set<String>()
                while let r = try rows.next() {
                    let deck: String = r["deck"]
                    if blocked.contains(deck) { continue }
                    let amount = ledger.left(deck)
                    if (review ? amount.review : amount.new) > 0 {
                        let id: Int64 = r["id"]
                        return try Card.fetchOne(db,key:id)
                    }
                    blocked.insert(deck)
                }
            }
            return first
        }
    }
}
