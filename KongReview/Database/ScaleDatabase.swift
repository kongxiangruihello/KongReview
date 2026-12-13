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
        CREATE TRIGGER kr_notes_insert AFTER INSERT ON idea_note BEGIN
          INSERT INTO kr_titles VALUES(new.id,kr_title_key(new.title));
          INSERT INTO kr_links SELECT new.id,value FROM json_each(kr_mentions(new.body));
        END;
        CREATE TRIGGER kr_notes_update AFTER UPDATE OF title,body ON idea_note
        WHEN new.title IS NOT old.title OR new.body IS NOT old.body BEGIN
          UPDATE kr_titles SET titleKey=kr_title_key(new.title) WHERE id=new.id;
          DELETE FROM kr_links WHERE noteId=new.id;
          INSERT INTO kr_links SELECT new.id,value FROM json_each(kr_mentions(new.body));
        END;
        CREATE TRIGGER kr_notes_delete AFTER DELETE ON idea_note BEGIN
          DELETE FROM kr_titles WHERE id=old.id;
          DELETE FROM kr_links WHERE noteId=old.id;
        END;
        """)
    }

    static func refreshLinks(_ db: Database, id: Int64, titles: [String]) throws {
        guard try db.tableExists("kr_links") else { try rebuildAllIdeaNoteLinks(db); return }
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
    func examPool() throws -> ([Highlight], [Int64:Double]) {
        try writer.read { db in
            var weights: [Int64:Double] = [:]
            let sources = try Row.fetchCursor(db, sql:"SELECT id,reviewWeight FROM source")
            while let s = try sources.next() { weights[s["id"]] = s["reviewWeight"] }
            let rows = try Row.fetchCursor(db, sql:"""
                SELECT id,sourceId,isFavorite,frequency,lastSurfacedAt FROM highlight
                WHERE isDiscarded=0 AND deletedAt IS NULL ORDER BY createdAt DESC,id DESC
                """)
            var result: [Highlight] = []
            let epoch = Date(timeIntervalSince1970: 0)
            while let r = try rows.next() {
                var h = Highlight(id:r["id"], sourceId:r["sourceId"], text:"", isFavorite:r["isFavorite"],
                                  lastSurfacedAt:r["lastSurfacedAt"], createdAt:epoch, updatedAt:epoch)
                h.frequency = r["frequency"]
                result.append(h)
            }
            return (result, weights)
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
