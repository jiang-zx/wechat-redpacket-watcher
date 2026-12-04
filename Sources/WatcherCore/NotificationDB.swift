import Darwin
import Foundation
import OSLog
import SQLite3

private let dbLogger = Logger(subsystem: "com.jiang.wechat-redpacket-watcher", category: "db")

/// 文件状态签名，用于判断数据库主文件与 WAL 文件是否发生实质变化或 inode 轮替
public struct FileSignature: Equatable, Sendable {
    public let inode: UInt64
    public let size: Int64
    public let mtimeSec: Int
    public let mtimeNsec: Int

    public init(inode: UInt64, size: Int64, mtimeSec: Int, mtimeNsec: Int) {
        self.inode = inode
        self.size = size
        self.mtimeSec = mtimeSec
        self.mtimeNsec = mtimeNsec
    }

    public static func read(at path: String) -> FileSignature? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return FileSignature(
            inode: UInt64(st.st_ino),
            size: Int64(st.st_size),
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec
        )
    }
}

/// 通知数据库及其 WAL 文件的状态快照
public struct DBFileSnapshot: Equatable, Sendable {
    public let db: FileSignature?
    public let wal: FileSignature?

    public init(db: FileSignature?, wal: FileSignature?) {
        self.db = db
        self.wal = wal
    }

    public static func read(dbPath: String) -> DBFileSnapshot {
        DBFileSnapshot(
            db: FileSignature.read(at: dbPath),
            wal: FileSignature.read(at: dbPath + "-wal")
        )
    }
}

/// 增量查询微信通知记录的结果
public struct WeChatQueryResult: Equatable, Sendable {
    public let rows: [RecordRow]
    public let maxRecID: Int64
    public let didReset: Bool

    public init(rows: [RecordRow], maxRecID: Int64, didReset: Bool) {
        self.rows = rows
        self.maxRecID = maxRecID
        self.didReset = didReset
    }
}

/// 通过 Darwin 原生 confstr 获取当前用户临时/缓存根目录，避免启动 getconf 子进程
public func darwinUserDir() -> String? {
    let requiredLen = confstr(_CS_DARWIN_USER_DIR, nil, 0)
    guard requiredLen > 0 else { return nil }

    var buffer = [CChar](repeating: 0, count: requiredLen)
    let written = confstr(_CS_DARWIN_USER_DIR, &buffer, buffer.count)
    guard written > 0 else { return nil }

    let dir = String(cString: buffer).trimmingCharacters(in: .whitespacesAndNewlines)
    return dir.isEmpty ? nil : dir
}

/// 返回可能的 macOS 通知中心数据库路径列表
public func candidateNotificationDBPaths(
    homeDir: String = FileManager.default.homeDirectoryForCurrentUser.path,
    darwinDir: String? = darwinUserDir()
) -> [String] {
    var paths = ["\(homeDir)/Library/Group Containers/group.com.apple.usernoted/db2/db"]
    if let darwinDir, !darwinDir.isEmpty {
        paths.append((darwinDir as NSString).appendingPathComponent("com.apple.notificationcenter/db2/db"))
    }
    return paths
}

/// 主动尝试 open() 受 TCC 保护的路径，促使 macOS 将本应用登记到「完全磁盘访问权限」列表中
public func triggerFullDiskAccessRegistration() {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    let probePaths = [
        "\(home)/Library/Group Containers/group.com.apple.usernoted/db2/db",
        "\(home)/Library/Safari/Bookmarks.plist"
    ]
    for path in probePaths {
        let fd = open(path, O_RDONLY)
        if fd >= 0 {
            close(fd)
        }
    }
}

/// 以只读 URI 模式打开 SQLite 数据库
func openReadOnlyDB(_ path: String, busyTimeoutMs: Int32 = 1000) -> OpaquePointer? {
    var db: OpaquePointer?
    let uri = "file:\(path)?mode=ro"
    let rc = sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil)
    guard rc == SQLITE_OK else {
        if let db {
            let msg = String(cString: sqlite3_errmsg(db))
            dbLogger.debug("打开通知数据库失败 (\(path)): \(msg, privacy: .public)")
            sqlite3_close(db)
        }
        return nil
    }
    sqlite3_busy_timeout(db, busyTimeoutMs)
    return db
}

private func queryMaxRecID(on db: OpaquePointer) -> Int64? {
    var stmt: OpaquePointer?
    let sql = "SELECT COALESCE(MAX(rec_id), 0) FROM record;"
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
        let msg = String(cString: sqlite3_errmsg(db))
        dbLogger.error("准备 MAX(rec_id) 查询失败: \(msg, privacy: .public)")
        return nil
    }
    defer { sqlite3_finalize(stmt) }

    let stepRC = sqlite3_step(stmt)
    guard stepRC == SQLITE_ROW else {
        let msg = String(cString: sqlite3_errmsg(db))
        dbLogger.error("执行 MAX(rec_id) 查询失败 (code=\(stepRC)): \(msg, privacy: .public)")
        return nil
    }
    return sqlite3_column_int64(stmt, 0)
}

private func queryRecordSequence(on db: OpaquePointer) -> Int64? {
    var stmt: OpaquePointer?
    let sql = "SELECT seq FROM sqlite_sequence WHERE name = 'record';"
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
        return nil
    }
    defer { sqlite3_finalize(stmt) }

    if sqlite3_step(stmt) == SQLITE_ROW {
        return sqlite3_column_int64(stmt, 0)
    }
    return nil
}

/// 查询通知中心数据库中当前最大的 rec_id
public func queryMaxRecID(dbPath: String, busyTimeoutMs: Int32 = 1000) -> Int64? {
    guard let db = openReadOnlyDB(dbPath, busyTimeoutMs: busyTimeoutMs) else { return nil }
    defer { sqlite3_close(db) }
    return queryMaxRecID(on: db)
}

/// 定位可读的通知中心数据库并返回当前最大 rec_id
public func locateReadableNotificationDB(
    candidatePaths: [String] = candidateNotificationDBPaths(),
    busyTimeoutMs: Int32 = 1000
) -> (path: String, maxID: Int64)? {
    for path in candidatePaths {
        let fd = open(path, O_RDONLY)
        if fd >= 0 {
            close(fd)
            if let maxID = queryMaxRecID(dbPath: path, busyTimeoutMs: busyTimeoutMs) {
                return (path, maxID)
            }
        }
    }
    return nil
}

/// 增量拉取微信通知记录，同时结合 sqlite_sequence 与 inode 变化精准判断 rec_id 重置
public func pollNewWeChatRecords(
    dbPath: String,
    afterID: Int64,
    bundleID: String = wechatBundleID,
    busyTimeoutMs: Int32 = 1000,
    forceResetCheck: Bool = false
) -> WeChatQueryResult? {
    guard let db = openReadOnlyDB(dbPath, busyTimeoutMs: busyTimeoutMs) else { return nil }
    defer { sqlite3_close(db) }

    guard let currentMaxID = queryMaxRecID(on: db) else {
        return nil
    }

    let seq = queryRecordSequence(on: db)
    let didReset = (forceResetCheck && currentMaxID < afterID) || (seq != nil && seq! < afterID)
    if !didReset && currentMaxID <= afterID {
        return WeChatQueryResult(rows: [], maxRecID: afterID, didReset: false)
    }

    let effectiveAfterID: Int64 = didReset ? 0 : afterID

    // 系统 usernoted 会把 app identifier 存成小写，必须不区分大小写匹配
    let sql = """
    SELECT r.rec_id, r.data
    FROM record r
    JOIN app a ON r.app_id = a.app_id
    WHERE r.rec_id > ? AND a.identifier = ? COLLATE NOCASE
    ORDER BY r.rec_id ASC;
    """
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
        let msg = String(cString: sqlite3_errmsg(db))
        dbLogger.error("准备增量查询失败: \(msg, privacy: .public)")
        return nil
    }
    defer { sqlite3_finalize(stmt) }

    sqlite3_bind_int64(stmt, 1, effectiveAfterID)
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    sqlite3_bind_text(stmt, 2, bundleID, -1, transient)

    var rows: [RecordRow] = []
    var stepRC = sqlite3_step(stmt)
    while stepRC == SQLITE_ROW {
        let recID = sqlite3_column_int64(stmt, 0)
        if let blob = sqlite3_column_blob(stmt, 1) {
            let size = Int(sqlite3_column_bytes(stmt, 1))
            rows.append(RecordRow(recID: recID, data: Data(bytes: blob, count: size)))
        }
        stepRC = sqlite3_step(stmt)
    }

    // 必须校验循环以 SQLITE_DONE 正常结束，否则中途遇到 SQLITE_BUSY 会静默丢数据
    guard stepRC == SQLITE_DONE else {
        let msg = String(cString: sqlite3_errmsg(db))
        dbLogger.error("读取微信通知记录未正常完成 (code=\(stepRC)): \(msg, privacy: .public)")
        return nil
    }

    let newMaxID = max(currentMaxID, rows.last?.recID ?? currentMaxID)
    return WeChatQueryResult(rows: rows, maxRecID: newMaxID, didReset: didReset)
}

/// 解析通知中心数据库 record.data 中的二进制/XML Plist 载荷
public func parseNotificationPlist(_ data: Data) -> NotificationContent? {
    guard let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
          let dict = obj as? [String: Any],
          let req = dict["req"] as? [String: Any] else {
        return nil
    }
    let deliveredDate: Date?
    if let date = (dict["date"] as? Date) ?? (req["date"] as? Date) {
        deliveredDate = date
    } else if let cfSeconds = (dict["date"] as? Double) ?? (req["date"] as? Double),
              cfSeconds > 1_000_000 {
        deliveredDate = Date(timeIntervalSinceReferenceDate: cfSeconds)
    } else {
        deliveredDate = nil
    }
    return NotificationContent(
        title: (req["titl"] as? String) ?? "",
        subtitle: (req["subt"] as? String) ?? "",
        body: (req["body"] as? String) ?? "",
        deliveredDate: deliveredDate
    )
}
