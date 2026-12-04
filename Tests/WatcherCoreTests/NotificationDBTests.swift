import Foundation
import SQLite3
import Testing
@testable import WatcherCore

enum TestDBSupport {
    static func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WatcherDBTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func makePlistData(title: String, subtitle: String = "", body: String, date: Date? = nil) throws -> Data {
        var req: [String: Any] = [
            "titl": title,
            "subt": subtitle,
            "body": body
        ]
        var root: [String: Any] = ["req": req]
        if let date {
            root["date"] = date
            req["date"] = date
            root["req"] = req
        }
        return try PropertyListSerialization.data(fromPropertyList: root, format: .binary, options: 0)
    }

    static func openRWDatabase(at path: String, walMode: Bool = true) throws -> OpaquePointer {
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard rc == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            throw TestDBError.sqliteFailure("open failed: \(rc)")
        }
        sqlite3_busy_timeout(db, 2000)
        try exec(db, sql: walMode ? "PRAGMA journal_mode=WAL;" : "PRAGMA journal_mode=DELETE;")
        return db
    }

    static func createSchema(on db: OpaquePointer) throws {
        try exec(db, sql: """
        CREATE TABLE IF NOT EXISTS app (
            app_id INTEGER PRIMARY KEY AUTOINCREMENT,
            identifier TEXT NOT NULL UNIQUE
        );
        CREATE TABLE IF NOT EXISTS record (
            rec_id INTEGER PRIMARY KEY AUTOINCREMENT,
            app_id INTEGER NOT NULL,
            data BLOB NOT NULL
        );
        """)
    }

    static func insertApp(on db: OpaquePointer, identifier: String) throws -> Int64 {
        let sql = "INSERT OR IGNORE INTO app (identifier) VALUES (?);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw TestDBError.sqliteFailure("prepare insertApp failed")
        }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, identifier, -1, transient)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw TestDBError.sqliteFailure("step insertApp failed")
        }

        let query = "SELECT app_id FROM app WHERE identifier = ?;"
        var qStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &qStmt, nil) == SQLITE_OK else {
            throw TestDBError.sqliteFailure("prepare selectApp failed")
        }
        defer { sqlite3_finalize(qStmt) }
        sqlite3_bind_text(qStmt, 1, identifier, -1, transient)
        guard sqlite3_step(qStmt) == SQLITE_ROW else {
            throw TestDBError.sqliteFailure("step selectApp failed")
        }
        return sqlite3_column_int64(qStmt, 0)
    }

    @discardableResult
    static func insertRecord(on db: OpaquePointer, recID: Int64? = nil, appID: Int64, data: Data) throws -> Int64 {
        let sql: String
        if recID != nil {
            sql = "INSERT INTO record (rec_id, app_id, data) VALUES (?, ?, ?);"
        } else {
            sql = "INSERT INTO record (app_id, data) VALUES (?, ?);"
        }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw TestDBError.sqliteFailure("prepare insertRecord failed")
        }
        defer { sqlite3_finalize(stmt) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        if let recID {
            sqlite3_bind_int64(stmt, 1, recID)
            sqlite3_bind_int64(stmt, 2, appID)
            _ = data.withUnsafeBytes { raw in
                sqlite3_bind_blob(stmt, 3, raw.baseAddress, Int32(data.count), transient)
            }
        } else {
            sqlite3_bind_int64(stmt, 1, appID)
            _ = data.withUnsafeBytes { raw in
                sqlite3_bind_blob(stmt, 2, raw.baseAddress, Int32(data.count), transient)
            }
        }
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw TestDBError.sqliteFailure("step insertRecord failed")
        }
        return sqlite3_last_insert_rowid(db)
    }

    static func exec(_ db: OpaquePointer, sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "code \(rc)"
            sqlite3_free(errMsg)
            throw TestDBError.sqliteFailure(msg)
        }
    }

    enum TestDBError: Error {
        case sqliteFailure(String)
    }
}

@Suite("通知数据库与 Plist 解析测试")
struct NotificationDBTests {
    @Test("darwinUserDir 通过 confstr 返回非空路径且 candidateNotificationDBPaths 组合正确")
    func testDarwinUserDirAndCandidatePaths() {
        let dir = darwinUserDir()
        #expect(dir != nil)
        #expect(!(dir ?? "").isEmpty)

        let paths = candidateNotificationDBPaths(homeDir: "/Users/tester", darwinDir: "/var/folders/xx/0/")
        #expect(paths == [
            "/Users/tester/Library/Group Containers/group.com.apple.usernoted/db2/db",
            "/var/folders/xx/0/com.apple.notificationcenter/db2/db"
        ])
    }

    @Test("parseNotificationPlist 解析合法载荷、时间字段及异常数据")
    func testParseNotificationPlist() throws {
        let delivered = Date(timeIntervalSince1970: 1_700_000_000)
        let withDate = try TestDBSupport.makePlistData(
            title: "家庭群",
            subtitle: "子标题",
            body: "[微信红包] 恭喜发财",
            date: delivered
        )
        let parsedWithDate = parseNotificationPlist(withDate)
        #expect(parsedWithDate?.title == "家庭群")
        #expect(parsedWithDate?.subtitle == "子标题")
        #expect(parsedWithDate?.body == "[微信红包] 恭喜发财")
        #expect(parsedWithDate?.deliveredDate == delivered)

        let withoutDate = try TestDBSupport.makePlistData(title: "私聊", body: "[微信红包]")
        let parsedNoDate = parseNotificationPlist(withoutDate)
        #expect(parsedNoDate?.title == "私聊")
        #expect(parsedNoDate?.deliveredDate == nil)

        // Core Foundation Absolute Time (Double) 兼容 macOS usernoted 实际存储格式
        let cfTimestamp = 780_000_000.0
        let cfDatePlist = try PropertyListSerialization.data(
            fromPropertyList: [
                "date": cfTimestamp,
                "req": ["titl": "群聊", "body": "收到红包"]
            ],
            format: .binary,
            options: 0
        )
        let parsedCFDate = parseNotificationPlist(cfDatePlist)
        #expect(parsedCFDate?.deliveredDate == Date(timeIntervalSinceReferenceDate: cfTimestamp))

        let missingReq = try PropertyListSerialization.data(fromPropertyList: ["foo": "bar"], format: .binary, options: 0)
        #expect(parseNotificationPlist(missingReq) == nil)
        #expect(parseNotificationPlist(Data("not-a-plist".utf8)) == nil)
    }

    @Test("pollNewWeChatRecords 仅提取微信记录并在其他 App 写入时推进 maxRecID")
    func testPollFiltersWeChatAndAdvancesMaxID() throws {
        let tempDir = try TestDBSupport.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbPath = tempDir.appendingPathComponent("db").path
        let db = try TestDBSupport.openRWDatabase(at: dbPath, walMode: true)
        defer { sqlite3_close(db) }
        try TestDBSupport.createSchema(on: db)

        let wechatAppID = try TestDBSupport.insertApp(on: db, identifier: wechatBundleID)
        let otherAppID = try TestDBSupport.insertApp(on: db, identifier: "com.apple.mail")

        let wechatPayload = try TestDBSupport.makePlistData(title: "抢红包群", body: "[微信红包] 恭喜发财")
        let mailPayload = try TestDBSupport.makePlistData(title: "邮件", body: "新邮件提醒")

        let id1 = try TestDBSupport.insertRecord(on: db, recID: 1, appID: wechatAppID, data: wechatPayload)
        let id2 = try TestDBSupport.insertRecord(on: db, recID: 2, appID: otherAppID, data: mailPayload)
        #expect(id1 == 1)
        #expect(id2 == 2)

        let res1 = pollNewWeChatRecords(dbPath: dbPath, afterID: 0)
        #expect(res1?.didReset == false)
        #expect(res1?.maxRecID == 2)
        #expect(res1?.rows.count == 1)
        #expect(res1?.rows.first?.recID == 1)

        // 插入非微信记录后，应返回空微信行但 maxRecID 推进至 3
        _ = try TestDBSupport.insertRecord(on: db, recID: 3, appID: otherAppID, data: mailPayload)
        let res2 = pollNewWeChatRecords(dbPath: dbPath, afterID: 2)
        #expect(res2?.didReset == false)
        #expect(res2?.maxRecID == 3)
        #expect(res2?.rows.isEmpty == true)
    }

    @Test("回归：系统将 identifier 存为小写时仍能匹配微信记录")
    func testPollMatchesLowercasedIdentifier() throws {
        let tempDir = try TestDBSupport.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbPath = tempDir.appendingPathComponent("db").path
        let db = try TestDBSupport.openRWDatabase(at: dbPath, walMode: true)
        defer { sqlite3_close(db) }
        try TestDBSupport.createSchema(on: db)

        // macOS usernoted 实际存储为小写
        let wechatAppID = try TestDBSupport.insertApp(on: db, identifier: "com.tencent.xinwechat")
        let payload = try TestDBSupport.makePlistData(title: "抢红包群", body: "[微信红包] 恭喜发财")
        try TestDBSupport.insertRecord(on: db, recID: 1, appID: wechatAppID, data: payload)

        let result = pollNewWeChatRecords(dbPath: dbPath, afterID: 0)
        #expect(result?.rows.count == 1)
        #expect(result?.rows.first?.recID == 1)
    }

    @Test("pollNewWeChatRecords 检测到 rec_id 重置后自动回拨并读取新记录")
    func testPollDetectsRecIDReset() throws {
        let tempDir = try TestDBSupport.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbPath = tempDir.appendingPathComponent("db").path
        let db = try TestDBSupport.openRWDatabase(at: dbPath, walMode: true)
        defer { sqlite3_close(db) }
        try TestDBSupport.createSchema(on: db)

        let wechatAppID = try TestDBSupport.insertApp(on: db, identifier: wechatBundleID)
        let payload = try TestDBSupport.makePlistData(title: "测试群", body: "[微信红包] 新消息")
        try TestDBSupport.insertRecord(on: db, recID: 1, appID: wechatAppID, data: payload)

        let result = pollNewWeChatRecords(dbPath: dbPath, afterID: 100)
        #expect(result?.didReset == true)
        #expect(result?.maxRecID == 1)
        #expect(result?.rows.count == 1)
        #expect(result?.rows.first?.recID == 1)
    }

    @Test("回归：删除最新通知导致 MAX(rec_id) 下降时不误判为重置也不回拨游标")
    func testPollDoesNotTreatDeletedTailRecordAsReset() throws {
        let tempDir = try TestDBSupport.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbPath = tempDir.appendingPathComponent("db").path
        let db = try TestDBSupport.openRWDatabase(at: dbPath, walMode: true)
        defer { sqlite3_close(db) }
        try TestDBSupport.createSchema(on: db)

        let wechatAppID = try TestDBSupport.insertApp(on: db, identifier: wechatBundleID)
        let payload = try TestDBSupport.makePlistData(title: "测试群", body: "普通消息")
        try TestDBSupport.insertRecord(on: db, recID: 9, appID: wechatAppID, data: payload)
        try TestDBSupport.insertRecord(on: db, recID: 10, appID: wechatAppID, data: payload)

        // 模拟用户划掉最新通知，导致 MAX(rec_id) 从 10 降为 9，但 sqlite_sequence.seq 仍为 10
        try TestDBSupport.exec(db, sql: "DELETE FROM record WHERE rec_id = 10;")

        let result = pollNewWeChatRecords(dbPath: dbPath, afterID: 10)
        #expect(result?.didReset == false)
        #expect(result?.rows.isEmpty == true)
        #expect(result?.maxRecID == 10)
    }

    @Test("数据库被独占锁定时 pollNewWeChatRecords 返回 nil 而非伪空结果")
    func testPollReturnsNilWhenDatabaseExclusivelyLocked() throws {
        let tempDir = try TestDBSupport.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbPath = tempDir.appendingPathComponent("db").path
        let db = try TestDBSupport.openRWDatabase(at: dbPath, walMode: false)
        defer { sqlite3_close(db) }
        try TestDBSupport.createSchema(on: db)
        let wechatAppID = try TestDBSupport.insertApp(on: db, identifier: wechatBundleID)
        let payload = try TestDBSupport.makePlistData(title: "测试群", body: "[微信红包]")
        try TestDBSupport.insertRecord(on: db, recID: 1, appID: wechatAppID, data: payload)

        try TestDBSupport.exec(db, sql: "BEGIN EXCLUSIVE;")
        let resultWhileLocked = pollNewWeChatRecords(dbPath: dbPath, afterID: 0, busyTimeoutMs: 50)
        #expect(resultWhileLocked == nil)
        try TestDBSupport.exec(db, sql: "COMMIT;")

        let resultAfterCommit = pollNewWeChatRecords(dbPath: dbPath, afterID: 0, busyTimeoutMs: 50)
        #expect(resultAfterCommit?.rows.count == 1)
    }
}
