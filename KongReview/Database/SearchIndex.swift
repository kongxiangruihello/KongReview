import Foundation
import GRDB
import KongReviewCore

// Fold each field once. Separators prevent accidental cross-field matches.
// A durable change queue keeps searches correct during upgrades, imports and edits.
extension GlobalSearchKind {
    var searchTable: String { self == .note ? "idea_note" : rawValue }
    var indexName: String { "kr_text_" + rawValue }
    var searchAlias: String {
        switch self {
        case .highlight: "h"
        case .card: "c"
        case .note: "n"
        case .question: "q"
        case .article: "a"
        case .source: "s"
        }
    }
    var indexedFields: String {
        switch self {
        case .highlight: "text,translation,note,location,tags,sourceId"
        case .card: "front,back,deck,tags,fields,sections"
        case .note: "title,body"
        case .question: "title,detail,answer"
        case .article: "title,author,siteName,excerpt,url,contentText,contentHTML"
        case .source: "title,author,publisher,edition,container,classicTitle,year,isbn,url"
        }
    }

    var documentSQL: String {
        func fold(_ e: String) -> String { "coalesce(kr_fold(\(e)),'')" }
        func plain(_ e: String) -> String { fold("kr_search_plain(\(e))") }
        func list(_ e: String, _ value: String) -> String {
            "coalesce((SELECT group_concat(\(value),char(31)) FROM json_each(\(e))),'')"
        }
        let fields: [String]
        switch self {
        case .highlight:
            fields = [plain("x.text"),plain("x.translation"),plain("x.note"),fold("x.location"),
                      list("x.tags",fold("value")),fold("s.title"),fold("s.author")]
        case .card:
            fields = [plain("x.front"),plain("x.back"),fold("x.deck"),list("x.tags",fold("value")),
                      list("x.fields",plain("value")),list("x.sections",fold("json_extract(value,'$.name')")),
                      list("x.sections",plain("json_extract(value,'$.text')"))]
        case .note: fields = [fold("x.title"),plain("x.body")]
        case .question: fields = [fold("x.title"),plain("x.detail"),plain("x.answer")]
        case .article:
            fields = ["x.title","x.author","x.siteName","x.excerpt","x.url"].map(fold)
                + [plain("coalesce(nullif(x.contentText,''),x.contentHTML)")]
        case .source: fields = indexedFields.split(separator:",").map { fold("x." + $0) }
        }
        return fields.joined(separator:" || char(31) || ")
    }
}

extension AppDatabase {
    static func installSearch(_ db: Database) throws {
        try db.execute(sql:"CREATE TABLE kr_pending(kind TEXT, item INTEGER, PRIMARY KEY(kind,item)) WITHOUT ROWID")
        for k in GlobalSearchKind.allCases {
            let table = k.searchTable, index = k.indexName
            let changed = k.indexedFields.split(separator:",").map { "old.\($0) IS NOT new.\($0)" }.joined(separator:" OR ")
            try db.execute(sql:"""
                CREATE VIRTUAL TABLE \(index) USING fts5(body,tokenize='trigram');
                INSERT INTO kr_pending SELECT '\(k.rawValue)',id FROM \(table);
                CREATE TRIGGER \(index)_ins AFTER INSERT ON \(table) BEGIN
                    INSERT INTO kr_pending VALUES('\(k.rawValue)',new.id) ON CONFLICT DO NOTHING;
                END;
                CREATE TRIGGER \(index)_upd AFTER UPDATE OF \(k.indexedFields) ON \(table) WHEN \(changed) BEGIN
                    INSERT INTO kr_pending VALUES('\(k.rawValue)',new.id) ON CONFLICT DO NOTHING;
                END;
                CREATE TRIGGER \(index)_del AFTER DELETE ON \(table) BEGIN
                    INSERT INTO kr_pending VALUES('\(k.rawValue)',old.id) ON CONFLICT DO NOTHING;
                END;
                """)
        }
        try db.execute(sql:"""
            CREATE TRIGGER kr_source_refs AFTER UPDATE OF title,author ON source
            WHEN old.title IS NOT new.title OR old.author IS NOT new.author BEGIN
                INSERT INTO kr_pending SELECT 'highlight',id FROM highlight WHERE sourceId=new.id ON CONFLICT DO NOTHING;
            END;
            """)
    }

    @discardableResult
    func indexBatch() throws -> Bool {
        try writer.write { db in
            guard let name = try String.fetchOne(db,sql:"SELECT kind FROM kr_pending LIMIT 1"),
                  let k = GlobalSearchKind(rawValue:name) else { return false }
            let queue = "SELECT item FROM kr_pending WHERE kind='\(name)' ORDER BY item LIMIT 128"
            let join = k == .highlight ? " LEFT JOIN source s ON s.id=x.sourceId" : ""
            try db.execute(sql:"""
                DELETE FROM \(k.indexName) WHERE rowid IN (\(queue));
                INSERT INTO \(k.indexName)(rowid,body) SELECT x.id,\(k.documentSQL)
                  FROM \(k.searchTable) x\(join) WHERE x.id IN (\(queue));
                DELETE FROM kr_pending WHERE kind='\(name)' AND item IN (\(queue));
                """)
            return true
        }
    }

    static func indexedFilter(_ kind: GlobalSearchKind, term: String, original: String) -> (String,String) {
        let fts = term.unicodeScalars.count >= 3
        let test = fts ? "\(kind.indexName) MATCH :needle" : "instr(body,:needle)>0"
        let needle = fts ? "\"" + term.replacingOccurrences(of:"\"",with:"\"\"") + "\"" : term
        let alias = kind.searchAlias
        let live: String
        switch kind {
        case .card,.highlight,.note: live = "\(alias).deletedAt IS NULL AND "
        default: live = ""
        }
        // Pending rows still use the exact original predicate. Exclude their stale postings.
        let dirty = "SELECT item FROM kr_pending WHERE kind='\(kind.rawValue)'"
        let predicate = original.trimmingCharacters(in:.whitespacesAndNewlines).dropFirst(6)
        let sql = """
             WHERE \(live)\(alias).id IN (
                SELECT rowid FROM \(kind.indexName) WHERE \(test) AND rowid NOT IN (\(dirty))
                UNION ALL SELECT \(alias).id FROM \(kind.searchTable) \(alias)
                \(kind == .highlight ? "LEFT JOIN source s ON s.id=h.sourceId" : "")
                WHERE \(alias).id IN (\(dirty)) AND (\(predicate)))
            """
        return (" " + sql,needle)
    }
}
