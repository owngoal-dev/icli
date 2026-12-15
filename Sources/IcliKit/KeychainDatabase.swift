import Foundation
import SQLite3

public func listKeychainDatabaseMetadata(className: String? = nil) throws -> [String: Any] {
    enum Kind { case text, nonNullInt, int }
    let common: [(String, String, Kind)] = [
        ("agrp", "group", .text), ("labl", "label", .text), ("cdat", "createdStr", .text),
        ("mdat", "modifiedStr", .text), ("pdmn", "protection", .text), ("length(data)", "valueSize", .nonNullInt),
    ]
    let tables: [(name: String, className: String, alias: String?, cols: [(String, String, Kind)])] = [
        ("genp", "generic_password", "generic", [("acct", "account", .text), ("svce", "service", .text)] + common),
        ("inet", "internet_password", "internet", [("acct", "account", .text)] + common + [
            ("srvr", "server", .text), ("ptcl", "protocol", .text), ("port", "port", .int), ("path", "path", .text),
        ]),
        ("cert", "certificate", nil, common), ("keys", "key", nil, common),
    ]
    let selected = tables.filter { className == nil || className == $0.name || className == $0.className || className == $0.alias }
    try ensure(!selected.isEmpty, "unknown keychain database class: \(className ?? "")")
    // iOS processes read the real filesystem directly, even on RootHide (no /rootfs prefix).
    var db: OpaquePointer?
    let openStatus = sqlite3_open_v2("/var/Keychains/keychain-2.db", &db, SQLITE_OPEN_READONLY, nil)
    defer { sqlite3_close(db) } // sqlite3_close(NULL) is a no-op.
    guard openStatus == SQLITE_OK, let database = db else {
        let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "SQLite status \(openStatus)"
        throw IcliError.failed("cannot read keychain database: \(message)")
    }
    var items: [[String: Any]] = [], counts: [String: Int] = [:]
    for table in selected {
        let sql = "SELECT " + (["rowid"] + table.cols.map(\.0)).joined(separator: ", ") + " FROM \(table.name)"
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) } // sqlite3_finalize(NULL) is a no-op.
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let stmt = statement else {
            throw IcliError.failed("cannot query keychain \(table.name): \(String(cString: sqlite3_errmsg(database)))")
        }
        var count = 0
        while true {
            let step = sqlite3_step(stmt); if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else {
                throw IcliError.failed("cannot read keychain \(table.name): \(String(cString: sqlite3_errmsg(database)))")
            }
            var item: [String: Any] = [
                "class": table.className, "table": table.name, "source": "database",
                "valueEncoding": "protected", "protectedMetadata": true, "rowid": sqlite3_column_int64(stmt, 0),
            ]
            for (offset, (_, key, kind)) in table.cols.enumerated() {
                let i = Int32(offset + 1), type = sqlite3_column_type(stmt, i)
                switch kind {
                case .text where type == SQLITE_TEXT:
                    // Never decode BLOB attribute columns; they may be encrypted.
                    if let bytes = sqlite3_column_text(stmt, i) {
                        let value = String(decoding: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(stmt, i))), as: UTF8.self)
                        if !value.isEmpty { item[key] = value }
                    }
                case .nonNullInt where type != SQLITE_NULL: item[key] = sqlite3_column_int64(stmt, i)
                case .int where type == SQLITE_INTEGER: item[key] = sqlite3_column_int64(stmt, i)
                default: break
                }
            }
            items.append(item); count += 1
        }
        counts[table.name] = count
    }
    return ["items": items, "count": items.count, "counts": counts, "source": "database"]
}
