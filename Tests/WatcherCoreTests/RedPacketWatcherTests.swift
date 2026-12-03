import Foundation
import SQLite3
import Testing
@testable import WatcherCore

@Suite("RedPacketWatcher 异步监听与自愈测试")
struct RedPacketWatcherTests {
    private func makeIsolatedSettings() -> (SettingsStore, UserDefaults, String) {
        let suite = "com.jiang.watcher.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (SettingsStore(defaults: defaults), defaults, suite)
    }

    private func waitUntil(
        timeout: TimeInterval = 2.5,
        condition: @escaping () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() {
                return true
            }
            await MainActor.run {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    @Test("捕获真实微信红包通知且过滤群名误报")
    func testDetectsRealRedPacketAndIgnoresFalsePositive() async throws {
        let tempDir = try TestDBSupport.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (settings, defaults, suite) = makeIsolatedSettings()
        defer { defaults.removePersistentDomain(forName: suite) }

        let dbPath = tempDir.appendingPathComponent("db").path
        let db = try TestDBSupport.openRWDatabase(at: dbPath, walMode: true)
        defer { sqlite3_close(db) }
        try TestDBSupport.createSchema(on: db)
        let wechatAppID = try TestDBSupport.insertApp(on: db, identifier: wechatBundleID)

        var captured: [NotificationContent] = []
        let watcher = RedPacketWatcher(
            settingsStore: settings,
            dbLocator: { locateReadableNotificationDB(candidatePaths: [dbPath], busyTimeoutMs: 50) },
            pollInterval: 0.05,
            permissionPollInterval: 0.05,
            maxNotificationAge: nil,
            busyTimeoutMs: 50
        )
        defer { watcher.stop() }

        watcher.onRedPacket = { content in
            captured.append(content)
        }
        watcher.startOrRetry()

        let started = await waitUntil { watcher.state == .running }
        #expect(started)

        // 先插入一条群名带“红包”的普通聊天（应被忽略）
        let falsePositiveData = try TestDBSupport.makePlistData(title: "公司红包群", body: "午饭吃什么")
        try TestDBSupport.insertRecord(on: db, appID: wechatAppID, data: falsePositiveData)

        // 再插入一条真正的微信红包通知
        let realData = try TestDBSupport.makePlistData(title: "家庭群", body: "张三: [微信红包]恭喜发财")
        try TestDBSupport.insertRecord(on: db, appID: wechatAppID, data: realData)

        let received = await waitUntil { captured.count == 1 }
        #expect(received)
        #expect(captured.first?.title == "家庭群")
        #expect(captured.first?.body == "张三: [微信红包]恭喜发财")
    }

    @Test("短暂锁表失败后不推进文件快照并在解锁后成功补抓红包")
    func testRetriesAfterTransientSQLiteBusyWithoutSkipping() async throws {
        let tempDir = try TestDBSupport.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (settings, defaults, suite) = makeIsolatedSettings()
        defer { defaults.removePersistentDomain(forName: suite) }

        let dbPath = tempDir.appendingPathComponent("db").path
        let db = try TestDBSupport.openRWDatabase(at: dbPath, walMode: false)
        defer { sqlite3_close(db) }
        try TestDBSupport.createSchema(on: db)
        let wechatAppID = try TestDBSupport.insertApp(on: db, identifier: wechatBundleID)

        var captured: [NotificationContent] = []
        let watcher = RedPacketWatcher(
            settingsStore: settings,
            dbLocator: { locateReadableNotificationDB(candidatePaths: [dbPath], busyTimeoutMs: 30) },
            pollInterval: 0.05,
            permissionPollInterval: 0.05,
            maxNotificationAge: nil,
            busyTimeoutMs: 30
        )
        defer { watcher.stop() }

        watcher.onRedPacket = { captured.append($0) }
        watcher.startOrRetry()

        let started = await waitUntil { watcher.state == .running }
        #expect(started)

        // 在独占事务内写入记录并持有锁跨越数个轮询周期，触发查询失败
        try TestDBSupport.exec(db, sql: "BEGIN EXCLUSIVE;")
        let data = try TestDBSupport.makePlistData(title: "摸鱼群", body: "[微信红包] 速抢")
        try TestDBSupport.insertRecord(on: db, appID: wechatAppID, data: data)

        try await Task.sleep(nanoseconds: 180_000_000)
        #expect(captured.isEmpty)

        // 释放独占锁后，由于未推进 lastSnapshot，下个周期应自动补抓到这条红包
        try TestDBSupport.exec(db, sql: "COMMIT;")

        let received = await waitUntil { captured.count == 1 }
        #expect(received)
        #expect(captured.first?.title == "摸鱼群")
    }

    @Test("启动后新生成 WAL 文件以及数据库 rec_id 重置后均可正常恢复监听")
    func testAttachesLateWALAndRecoversFromDatabaseReset() async throws {
        let tempDir = try TestDBSupport.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (settings, defaults, suite) = makeIsolatedSettings()
        defer { defaults.removePersistentDomain(forName: suite) }

        let dbPath = tempDir.appendingPathComponent("db").path
        var db: OpaquePointer? = try TestDBSupport.openRWDatabase(at: dbPath, walMode: false)
        defer {
            if let db { sqlite3_close(db) }
        }
        try TestDBSupport.createSchema(on: db!)
        var wechatAppID = try TestDBSupport.insertApp(on: db!, identifier: wechatBundleID)
        let seedData = try TestDBSupport.makePlistData(title: "初始群", body: "普通消息")
        try TestDBSupport.insertRecord(on: db!, recID: 50, appID: wechatAppID, data: seedData)

        var captured: [NotificationContent] = []
        let watcher = RedPacketWatcher(
            settingsStore: settings,
            dbLocator: { locateReadableNotificationDB(candidatePaths: [dbPath], busyTimeoutMs: 50) },
            pollInterval: 0.05,
            permissionPollInterval: 0.05,
            maxNotificationAge: nil,
            busyTimeoutMs: 50
        )
        defer { watcher.stop() }

        watcher.onRedPacket = { captured.append($0) }
        watcher.startOrRetry()

        let started = await waitUntil { watcher.state == .running }
        #expect(started)

        // 1. 运行后再切换到 WAL 模式并写入红包
        try TestDBSupport.exec(db!, sql: "PRAGMA journal_mode=WAL;")
        let walData = try TestDBSupport.makePlistData(title: "WAL 群", body: "[微信红包] 到账")
        try TestDBSupport.insertRecord(on: db!, recID: 51, appID: wechatAppID, data: walData)

        let firstReceived = await waitUntil { captured.count == 1 }
        #expect(firstReceived)
        #expect(captured.last?.title == "WAL 群")

        // 2. 模拟系统重建通知数据库，rec_id 回落到 1（先在独立路径建表再替换，避免测试自身原地删库产生竞态）
        try TestDBSupport.exec(db!, sql: "PRAGMA wal_checkpoint(TRUNCATE);")
        sqlite3_close(db)
        db = nil

        let stagedPath = tempDir.appendingPathComponent("db.staged").path
        let stagedDB = try TestDBSupport.openRWDatabase(at: stagedPath, walMode: false)
        try TestDBSupport.createSchema(on: stagedDB)
        wechatAppID = try TestDBSupport.insertApp(on: stagedDB, identifier: wechatBundleID)
        let resetData = try TestDBSupport.makePlistData(title: "重建后群", body: "[微信红包] 复活")
        try TestDBSupport.insertRecord(on: stagedDB, recID: 1, appID: wechatAppID, data: resetData)
        sqlite3_close(stagedDB)

        try? FileManager.default.removeItem(atPath: dbPath + "-wal")
        try? FileManager.default.removeItem(atPath: dbPath + "-shm")
        _ = try FileManager.default.replaceItemAt(
            URL(fileURLWithPath: dbPath),
            withItemAt: URL(fileURLWithPath: stagedPath)
        )

        let secondReceived = await waitUntil { captured.count == 2 }
        #expect(secondReceived)
        #expect(captured.last?.title == "重建后群")
    }

    @Test("诊断回调准确记录群名不符与关键词不符的微信通知")
    func testDiagnosticCallbackRecordsMismatchReasons() async throws {
        let tempDir = try TestDBSupport.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (settings, defaults, suite) = makeIsolatedSettings()
        defer { defaults.removePersistentDomain(forName: suite) }
        settings.groups = ["自媒体"]

        let dbPath = tempDir.appendingPathComponent("db").path
        let db = try TestDBSupport.openRWDatabase(at: dbPath, walMode: true)
        defer { sqlite3_close(db) }
        try TestDBSupport.createSchema(on: db)
        let wechatAppID = try TestDBSupport.insertApp(on: db, identifier: wechatBundleID)

        var diagnostics: [WeChatDiagnosticEvent] = []
        var captured: [NotificationContent] = []
        let watcher = RedPacketWatcher(
            settingsStore: settings,
            dbLocator: { locateReadableNotificationDB(candidatePaths: [dbPath], busyTimeoutMs: 50) },
            pollInterval: 0.05,
            permissionPollInterval: 0.05,
            maxNotificationAge: nil,
            busyTimeoutMs: 50
        )
        defer { watcher.stop() }

        watcher.onWeChatDiagnostic = { diagnostics.append($0) }
        watcher.onRedPacket = { captured.append($0) }
        watcher.startOrRetry()

        let started = await waitUntil { watcher.state == .running }
        #expect(started)

        try TestDBSupport.insertRecord(
            on: db,
            appID: wechatAppID,
            data: try TestDBSupport.makePlistData(title: "其它群", body: "[微信红包]")
        )
        try TestDBSupport.insertRecord(
            on: db,
            appID: wechatAppID,
            data: try TestDBSupport.makePlistData(title: "自媒体交流群", body: "普通消息")
        )
        try TestDBSupport.insertRecord(
            on: db,
            appID: wechatAppID,
            data: try TestDBSupport.makePlistData(title: "自媒体交流群", body: "张三: 收到红包，请在手机上查看")
        )

        let done = await waitUntil { diagnostics.count == 3 && captured.count == 1 }
        #expect(done)
        #expect(diagnostics.map(\.decision) == [.groupMismatch, .keywordMismatch, .matched])
        #expect(captured.first?.body == "张三: 收到红包，请在手机上查看")
    }
}
