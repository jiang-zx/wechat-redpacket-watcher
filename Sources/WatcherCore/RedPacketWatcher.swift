import Darwin
import Foundation
import OSLog

/// 监听 macOS 通知中心数据库并在后台串行队列执行查询与匹配
public final class RedPacketWatcher {
    public enum State: Equatable, Sendable {
        case running
        case paused
        case permissionDenied
    }

    public var onRedPacket: ((NotificationContent) -> Void)?
    public var onStateChange: ((State) -> Void)?
    public var onWeChatDiagnostic: ((WeChatDiagnosticEvent) -> Void)?

    public private(set) var state: State = .paused

    private let logger = Logger(subsystem: "com.jiang.wechat-redpacket-watcher", category: "watcher")
    private let workQueue = DispatchQueue(
        label: "com.jiang.wechat-redpacket-watcher.watcher",
        qos: .utility
    )

    private let settingsStore: SettingsStore
    private let dbLocator: () -> (path: String, maxID: Int64)?
    private let pollInterval: TimeInterval
    private let permissionPollInterval: TimeInterval
    private let maxNotificationAge: TimeInterval?
    private let busyTimeoutMs: Int32
    private let nowProvider: () -> Date

    // 以下状态仅允许在 workQueue 上读写
    private var internalState: State = .paused
    private var dbPath: String?
    private var lastID: Int64 = 0
    private var lastDBInode: UInt64?
    private var lastSnapshot: DBFileSnapshot?
    private var dirSource: DispatchSourceFileSystemObject?
    private var walSource: DispatchSourceFileSystemObject?
    private var walInode: UInt64?
    private var pollTimer: DispatchSourceTimer?
    private var permissionTimer: DispatchSourceTimer?

    public init(
        settingsStore: SettingsStore = .shared,
        dbLocator: @escaping () -> (path: String, maxID: Int64)? = { locateReadableNotificationDB() },
        pollInterval: TimeInterval = 1.0,
        permissionPollInterval: TimeInterval = 2.0,
        maxNotificationAge: TimeInterval? = 300,
        busyTimeoutMs: Int32 = 1000,
        nowProvider: @escaping () -> Date = { Date() }
    ) {
        self.settingsStore = settingsStore
        self.dbLocator = dbLocator
        self.pollInterval = pollInterval
        self.permissionPollInterval = permissionPollInterval
        self.maxNotificationAge = maxNotificationAge
        self.busyTimeoutMs = busyTimeoutMs
        self.nowProvider = nowProvider
    }

    deinit {
        dirSource?.cancel()
        walSource?.cancel()
        pollTimer?.cancel()
        permissionTimer?.cancel()
    }

    public func startOrRetry() {
        workQueue.async { [weak self] in
            self?.startOrRetryOnQueue()
        }
    }

    public func setPaused(_ paused: Bool) {
        settingsStore.isPaused = paused
        workQueue.async { [weak self] in
            guard let self else { return }
            if paused {
                self.stopWatchSourcesAndPollTimer()
                if self.internalState != .permissionDenied {
                    self.setState(.paused)
                }
            } else {
                self.startOrRetryOnQueue()
            }
        }
    }

    /// 系统从休眠唤醒后重建 kqueue 监听并补查通知
    public func handleSystemWake() {
        workQueue.async { [weak self] in
            guard let self, self.internalState == .running, let path = self.dbPath else { return }
            self.logger.info("检测到系统唤醒，重新挂载 kqueue 并检查通知更新")
            self.setupKqueueWatch(path: path)
            self.checkUpdatesOnQueue()
        }
    }

    public func stop() {
        workQueue.async { [weak self] in
            self?.stopAllOnQueue()
        }
    }

    // MARK: - Private (workQueue only)

    private func setState(_ newState: State) {
        internalState = newState
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.state = newState
            self.onStateChange?(newState)
        }
    }

    private func startOrRetryOnQueue() {
        stopWatchSourcesAndPollTimer()

        guard let found = dbLocator() else {
            triggerFullDiskAccessRegistration()
            setState(.permissionDenied)
            startPermissionPollingOnQueue()
            return
        }

        stopPermissionTimer()
        dbPath = found.path
        lastID = found.maxID
        lastDBInode = FileSignature.read(at: found.path)?.inode
        lastSnapshot = nil

        if settingsStore.isPaused {
            setState(.paused)
            return
        }

        setupKqueueWatch(path: found.path)
        startPollTimerOnQueue()
        setState(.running)
        // 启动后立即对齐一次文件快照，防止错过启动瞬间的写入
        checkUpdatesOnQueue()
    }

    private func stopWatchSourcesAndPollTimer() {
        dirSource?.cancel()
        dirSource = nil
        walSource?.cancel()
        walSource = nil
        walInode = nil
        pollTimer?.cancel()
        pollTimer = nil
    }

    private func stopPermissionTimer() {
        permissionTimer?.cancel()
        permissionTimer = nil
    }

    private func stopAllOnQueue() {
        stopWatchSourcesAndPollTimer()
        stopPermissionTimer()
    }

    private func startPollTimerOnQueue() {
        pollTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: workQueue)
        timer.schedule(
            deadline: .now() + pollInterval,
            repeating: pollInterval,
            leeway: .milliseconds(200)
        )
        timer.setEventHandler { [weak self] in
            self?.checkUpdatesOnQueue()
        }
        timer.resume()
        pollTimer = timer
    }

    private func startPermissionPollingOnQueue() {
        stopPermissionTimer()
        let timer = DispatchSource.makeTimerSource(queue: workQueue)
        timer.schedule(
            deadline: .now() + permissionPollInterval,
            repeating: permissionPollInterval,
            leeway: .milliseconds(250)
        )
        timer.setEventHandler { [weak self] in
            guard let self, self.internalState == .permissionDenied else { return }
            if self.dbLocator() != nil {
                self.startOrRetryOnQueue()
            }
        }
        timer.resume()
        permissionTimer = timer
    }

    private func setupKqueueWatch(path: String) {
        dirSource?.cancel()
        dirSource = nil

        let dbDir = (path as NSString).deletingLastPathComponent
        let dirFD = open(dbDir, O_EVTONLY)
        if dirFD >= 0 {
            let src = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: dirFD,
                eventMask: [.write, .extend, .rename],
                queue: workQueue
            )
            src.setEventHandler { [weak self] in
                self?.checkUpdatesOnQueue()
            }
            src.setCancelHandler {
                close(dirFD)
            }
            src.resume()
            dirSource = src
        } else {
            logger.debug("无法监听数据库目录 \(dbDir, privacy: .public)，将依赖定时轮询")
        }

        watchWALFile(path: path)
    }

    private func watchWALFile(path: String) {
        walSource?.cancel()
        walSource = nil
        walInode = nil

        let walPath = path + "-wal"
        let walFD = open(walPath, O_EVTONLY)
        guard walFD >= 0 else { return }

        walInode = FileSignature.read(at: walPath)?.inode

        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: walFD,
            eventMask: [.write, .extend, .delete, .rename],
            queue: workQueue
        )
        src.setEventHandler { [weak self] in
            guard let self else { return }
            let flags = src.data
            if flags.contains(.delete) || flags.contains(.rename) {
                self.watchWALFile(path: path)
            }
            self.checkUpdatesOnQueue()
        }
        src.setCancelHandler {
            close(walFD)
        }
        src.resume()
        walSource = src
    }

    private func reconcileWALWatchIfNeeded(path: String, snapshot: DBFileSnapshot) {
        if let walSig = snapshot.wal {
            if walSource == nil || walInode != walSig.inode {
                watchWALFile(path: path)
            }
        } else if walSource != nil {
            walSource?.cancel()
            walSource = nil
            walInode = nil
        }
    }

    private func checkUpdatesOnQueue() {
        guard internalState == .running, let path = dbPath else { return }

        let snapshot = DBFileSnapshot.read(dbPath: path)
        reconcileWALWatchIfNeeded(path: path, snapshot: snapshot)

        if snapshot == lastSnapshot {
            return
        }

        let dbInodeChanged = lastDBInode != nil
            && snapshot.db?.inode != nil
            && snapshot.db?.inode != lastDBInode

        guard let result = pollNewWeChatRecords(
            dbPath: path,
            afterID: lastID,
            busyTimeoutMs: busyTimeoutMs,
            forceResetCheck: dbInodeChanged
        ) else {
            // 查库失败时保留旧的 lastSnapshot，下一次 kqueue 或定时器唤醒时继续补查，避免漏报
            return
        }

        lastSnapshot = snapshot
        if let dbInode = snapshot.db?.inode {
            lastDBInode = dbInode
        }

        if result.didReset {
            logger.warning("检测到通知数据库 rec_id 重置（原游标 \(self.lastID) -> 当前最大 \(result.maxRecID)）")
            lastID = result.maxRecID
        } else if result.maxRecID > lastID {
            lastID = result.maxRecID
        }

        guard !result.rows.isEmpty else { return }

        let settings = settingsStore.snapshot()
        let now = nowProvider()

        for row in result.rows {
            guard let content = parseNotificationPlist(row.data) else {
                logger.debug("跳过无法解析的微信通知记录 rec_id=\(row.recID)")
                continue
            }
            let decision = NotificationMatcher.evaluate(
                content,
                groups: settings.groups,
                keywords: settings.keywords,
                now: now,
                maxAge: maxNotificationAge
            )
            logger.info("读取微信通知 rec_id=\(row.recID), decision=\(decision.rawValue, privacy: .public), title=\(content.title, privacy: .private), body=\(content.body, privacy: .private)")
            let diagnostic = WeChatDiagnosticEvent(recID: row.recID, content: content, decision: decision)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.onWeChatDiagnostic?(diagnostic)
                if decision == .matched {
                    self.onRedPacket?(content)
                }
            }
        }
    }
}
