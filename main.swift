import AppKit
import Foundation
import ServiceManagement
import SQLite3
import UserNotifications

let wechatBundleID = "com.tencent.xinWeChat"

// MARK: - Persistent Settings

final class SettingsStore {
    static let shared = SettingsStore()
    private let defaults = UserDefaults.standard

    private enum Keys {
        static let groups = "watched_groups"
        static let keywords = "watched_keywords"
        static let soundPath = "alert_sound_path"
        static let activateWeChat = "activate_wechat"
        static let showPopup = "show_popup"
        static let isPaused = "is_paused"
    }

    init() {
        defaults.register(defaults: [
            Keys.groups: [String](),
            Keys.keywords: ["微信红包", "红包"],
            Keys.soundPath: "/System/Library/Sounds/Glass.aiff",
            Keys.activateWeChat: true,
            Keys.showPopup: true,
            Keys.isPaused: false
        ])
    }

    var groups: [String] {
        get { defaults.stringArray(forKey: Keys.groups) ?? [] }
        set { defaults.set(newValue, forKey: Keys.groups) }
    }

    var keywords: [String] {
        get {
            let arr = defaults.stringArray(forKey: Keys.keywords) ?? ["微信红包", "红包"]
            return arr.isEmpty ? ["微信红包", "红包"] : arr
        }
        set { defaults.set(newValue, forKey: Keys.keywords) }
    }

    var soundPath: String {
        get { defaults.string(forKey: Keys.soundPath) ?? "/System/Library/Sounds/Glass.aiff" }
        set { defaults.set(newValue, forKey: Keys.soundPath) }
    }

    var activateWeChat: Bool {
        get { defaults.bool(forKey: Keys.activateWeChat) }
        set { defaults.set(newValue, forKey: Keys.activateWeChat) }
    }

    var showPopup: Bool {
        get { defaults.bool(forKey: Keys.showPopup) }
        set { defaults.set(newValue, forKey: Keys.showPopup) }
    }

    var isPaused: Bool {
        get { defaults.bool(forKey: Keys.isPaused) }
        set { defaults.set(newValue, forKey: Keys.isPaused) }
    }
}

// MARK: - Models

struct NotificationContent {
    let title: String
    let subtitle: String
    let body: String
}

struct RecordRow {
    let recID: Int64
    let data: Data
}

struct AlertRecord {
    let time: String
    let title: String
    let body: String
}

// MARK: - SQLite & Plist Helpers

func candidateNotificationDBPaths() -> [String] {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    var paths = ["\(home)/Library/Group Containers/group.com.apple.usernoted/db2/db"]

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/getconf")
    proc.arguments = ["DARWIN_USER_DIR"]
    let pipe = Pipe()
    proc.standardOutput = pipe
    if (try? proc.run()) != nil {
        proc.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !out.isEmpty {
            paths.append((out as NSString).appendingPathComponent("com.apple.notificationcenter/db2/db"))
        }
    }
    return paths
}

/// 主动尝试 open() 受 TCC 保护的路径，促使 macOS 将本应用登记到「完全磁盘访问权限」列表中
func triggerFullDiskAccessRegistration() {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    let probePaths = [
        "\(home)/Library/Group Containers/group.com.apple.usernoted/db2/db",
        "\(home)/Library/Safari/Bookmarks.plist"
    ]
    for p in probePaths {
        let fd = open(p, O_RDONLY)
        if fd >= 0 {
            close(fd)
        }
    }
}

func locateReadableNotificationDB() -> (path: String, maxID: Int64)? {
    for path in candidateNotificationDBPaths() {
        let fd = open(path, O_RDONLY)
        if fd >= 0 {
            close(fd)
            if let maxID = queryMaxRecID(dbPath: path) {
                return (path, maxID)
            }
        }
    }
    return nil
}

func openReadOnlyDB(_ path: String) -> OpaquePointer? {
    var db: OpaquePointer?
    let uri = "file:\(path)?mode=ro"
    let rc = sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil)
    if rc != SQLITE_OK {
        if let db = db { sqlite3_close(db) }
        return nil
    }
    sqlite3_busy_timeout(db, 1000)
    return db
}

func queryMaxRecID(dbPath: String) -> Int64? {
    guard let db = openReadOnlyDB(dbPath) else { return nil }
    defer { sqlite3_close(db) }

    var stmt: OpaquePointer?
    let sql = "SELECT COALESCE(MAX(rec_id), 0) FROM record;"
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
        return nil
    }
    defer { sqlite3_finalize(stmt) }

    if sqlite3_step(stmt) == SQLITE_ROW {
        return sqlite3_column_int64(stmt, 0)
    }
    return 0
}

func queryNewWeChatRecords(dbPath: String, afterID: Int64) -> [RecordRow]? {
    guard let db = openReadOnlyDB(dbPath) else { return nil }
    defer { sqlite3_close(db) }

    let sql = """
    SELECT r.rec_id, r.data
    FROM record r
    JOIN app a ON r.app_id = a.app_id
    WHERE r.rec_id > ? AND a.identifier = ?
    ORDER BY r.rec_id ASC;
    """
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
        return nil
    }
    defer { sqlite3_finalize(stmt) }

    sqlite3_bind_int64(stmt, 1, afterID)
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    sqlite3_bind_text(stmt, 2, wechatBundleID, -1, transient)

    var rows: [RecordRow] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
        let recID = sqlite3_column_int64(stmt, 0)
        if let blob = sqlite3_column_blob(stmt, 1) {
            let size = Int(sqlite3_column_bytes(stmt, 1))
            rows.append(RecordRow(recID: recID, data: Data(bytes: blob, count: size)))
        }
    }
    return rows
}

func parseNotificationPlist(_ data: Data) -> NotificationContent? {
    guard let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
          let dict = obj as? [String: Any],
          let req = dict["req"] as? [String: Any] else {
        return nil
    }
    return NotificationContent(
        title: (req["titl"] as? String) ?? "",
        subtitle: (req["subt"] as? String) ?? "",
        body: (req["body"] as? String) ?? ""
    )
}

func splitCommaList(_ raw: String) -> [String] {
    let normalized = raw.replacingOccurrences(of: "，", with: ",")
    return normalized
        .split(separator: ",")
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
}

// MARK: - Watcher

final class RedPacketWatcher {
    enum State {
        case running
        case paused
        case permissionDenied
    }

    var onRedPacket: ((NotificationContent) -> Void)?
    var onStateChange: ((State) -> Void)?

    private(set) var state: State = .paused {
        didSet { onStateChange?(state) }
    }

    private var dbPath: String?
    private var lastID: Int64 = 0
    private var lastStamp: String = ""
    private var dirSource: DispatchSourceFileSystemObject?
    private var walSource: DispatchSourceFileSystemObject?
    private var timer: Timer?
    private var permissionPollTimer: Timer?

    func startOrRetry() {
        stopInternal()

        guard let found = locateReadableNotificationDB() else {
            triggerFullDiskAccessRegistration()
            state = .permissionDenied
            startPermissionPolling()
            return
        }
        permissionPollTimer?.invalidate()
        permissionPollTimer = nil
        dbPath = found.path
        lastID = found.maxID
        lastStamp = ""

        if SettingsStore.shared.isPaused {
            state = .paused
            return
        }

        setupKqueueWatch(path: found.path)
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.checkUpdates()
        }
        state = .running
    }

    private func startPermissionPolling() {
        permissionPollTimer?.invalidate()
        permissionPollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self = self, self.state == .permissionDenied else { return }
            if locateReadableNotificationDB() != nil {
                self.startOrRetry()
            }
        }
    }

    func setPaused(_ paused: Bool) {
        SettingsStore.shared.isPaused = paused
        if paused {
            stopInternal()
            if state != .permissionDenied {
                state = .paused
            }
        } else {
            startOrRetry()
        }
    }

    private func stopInternal() {
        dirSource?.cancel()
        dirSource = nil
        walSource?.cancel()
        walSource = nil
        timer?.invalidate()
        timer = nil
    }

    private func setupKqueueWatch(path: String) {
        let dbDir = (path as NSString).deletingLastPathComponent
        let dirFD = open(dbDir, O_EVTONLY)
        if dirFD >= 0 {
            let src = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: dirFD,
                eventMask: [.write, .extend, .rename],
                queue: .main
            )
            src.setEventHandler { [weak self] in
                self?.checkUpdates()
            }
            src.setCancelHandler { close(dirFD) }
            src.resume()
            dirSource = src
        }
        watchWALFile(path: path)
    }

    private func watchWALFile(path: String) {
        walSource?.cancel()
        walSource = nil

        let walFD = open(path + "-wal", O_EVTONLY)
        if walFD >= 0 {
            let src = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: walFD,
                eventMask: [.write, .extend, .delete, .rename],
                queue: .main
            )
            src.setEventHandler { [weak self] in
                guard let self = self else { return }
                let flags = src.data
                self.checkUpdates()
                if flags.contains(.delete) || flags.contains(.rename) {
                    self.watchWALFile(path: path)
                }
            }
            src.setCancelHandler { close(walFD) }
            src.resume()
            walSource = src
        }
    }

    private func fileStamp(_ path: String) -> String {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let mtime = attrs[.modificationDate] as? Date,
              let size = attrs[.size] as? NSNumber else {
            return ""
        }
        return "\(mtime.timeIntervalSince1970):\(size.int64Value)"
    }

    private func checkUpdates() {
        guard state == .running, let path = dbPath else { return }

        let stamp = "\(fileStamp(path))|\(fileStamp(path + "-wal"))"
        if stamp == lastStamp { return }
        lastStamp = stamp

        guard let rows = queryNewWeChatRecords(dbPath: path, afterID: lastID) else {
            return
        }

        let groups = SettingsStore.shared.groups
        let keywords = SettingsStore.shared.keywords

        for row in rows {
            if row.recID > lastID {
                lastID = row.recID
            }
            guard let content = parseNotificationPlist(row.data) else { continue }

            let groupMatch: Bool
            if groups.isEmpty {
                groupMatch = true
            } else {
                let target = "\(content.title) \(content.subtitle)"
                groupMatch = groups.contains { target.contains($0) }
            }

            let keywordTarget = "\(content.body) \(content.subtitle) \(content.title)"
            let keywordMatch = keywords.contains { keywordTarget.contains($0) }

            if groupMatch && keywordMatch {
                onRedPacket?(content)
            }
        }
    }
}

// MARK: - Editable TextField with Cmd+C/V/X/A support in LSUIElement App

final class ShortcutTextField: NSTextField {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.contains(.command), let chars = event.charactersIgnoringModifiers?.lowercased() {
            switch chars {
            case "a":
                return NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: self)
            case "c":
                return NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: self)
            case "v":
                return NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: self)
            case "x":
                return NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: self)
            default:
                break
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

// MARK: - Menu Bar App Delegate

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    private var statusItem: NSStatusItem!
    private let watcher = RedPacketWatcher()
    private var recentAlerts: [AlertRecord] = []
    private var activeSound: NSSound?

    private let soundOptions: [(name: String, path: String)] = [
        ("Glass（清脆，默认）", "/System/Library/Sounds/Glass.aiff"),
        ("Ping（短促）", "/System/Library/Sounds/Ping.aiff"),
        ("Hero（明快）", "/System/Library/Sounds/Hero.aiff"),
        ("Submarine（低沉）", "/System/Library/Sounds/Submarine.aiff"),
        ("Sosumi（经典）", "/System/Library/Sounds/Sosumi.aiff"),
        ("静音（不响铃）", "")
    ]

    func applicationDidFinishLaunching(_ notification: Notification) {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        watcher.onStateChange = { [weak self] _ in
            self?.refreshUI()
        }
        watcher.onRedPacket = { [weak self] content in
            self?.handleRedPacket(content)
        }

        watcher.startOrRetry()
        refreshUI()
    }

    // 允许前台状态下依然弹出系统横幅
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list])
    }

    // 点击横幅直接唤起微信
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        activateWeChatWindow()
        completionHandler()
    }

    // MARK: - UI & Menu

    private func refreshUI() {
        updateStatusIcon()
        rebuildMenu()
    }

    private func updateStatusIcon() {
        guard let button = statusItem.button else { return }
        switch watcher.state {
        case .running:
            button.title = "🧧"
            button.toolTip = "微信红包监听：运行中"
        case .paused:
            button.title = "🧧⏸"
            button.toolTip = "微信红包监听：已暂停"
        case .permissionDenied:
            button.title = "🧧⚠️"
            button.toolTip = "微信红包监听：需要完全磁盘访问权限"
        }
    }

    private func rebuildMenu() {
        let menu = NSMenu()
        let settings = SettingsStore.shared

        // 1. 状态行
        let groupSummary = settings.groups.isEmpty ? "全部微信群/私聊" : settings.groups.joined(separator: "、")
        let statusText: String
        switch watcher.state {
        case .running:
            statusText = "状态：监听中（\(groupSummary)）"
        case .paused:
            statusText = "状态：已暂停"
        case .permissionDenied:
            statusText = "状态：⚠️ 缺少「完全磁盘访问权限」"
        }
        let statusMenuItem = NSMenuItem(title: statusText, action: nil, keyEquivalent: "")
        statusMenuItem.isEnabled = false
        menu.addItem(statusMenuItem)

        // 2. 暂停 / 恢复 或 权限重检
        if watcher.state == .permissionDenied {
            let openPerm = NSMenuItem(
                title: "打开「完全磁盘访问权限」设置…",
                action: #selector(openFullDiskAccessSettings),
                keyEquivalent: ""
            )
            openPerm.target = self
            menu.addItem(openPerm)

            let retryItem = NSMenuItem(
                title: "已授权，重新启动监听",
                action: #selector(retryPermission),
                keyEquivalent: "r"
            )
            retryItem.target = self
            menu.addItem(retryItem)
        } else {
            let toggleTitle = watcher.state == .running ? "暂停监听" : "恢复监听"
            let toggleItem = NSMenuItem(title: toggleTitle, action: #selector(togglePause), keyEquivalent: "p")
            toggleItem.target = self
            menu.addItem(toggleItem)
        }

        menu.addItem(.separator())

        // 3. 过滤规则配置
        let editGroupsItem = NSMenuItem(title: "编辑监听群名…", action: #selector(editGroups), keyEquivalent: "g")
        editGroupsItem.target = self
        menu.addItem(editGroupsItem)

        let editKeywordsItem = NSMenuItem(
            title: "编辑触发关键词…（\(settings.keywords.joined(separator: "/"))）",
            action: #selector(editKeywords),
            keyEquivalent: ""
        )
        editKeywordsItem.target = self
        menu.addItem(editKeywordsItem)

        // 提示音二级菜单
        let soundMenu = NSMenu()
        for opt in soundOptions {
            let item = NSMenuItem(title: opt.name, action: #selector(selectSound(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = opt.path
            item.state = (settings.soundPath == opt.path) ? .on : .off
            soundMenu.addItem(item)
        }
        let soundRoot = NSMenuItem(title: "提示音", action: nil, keyEquivalent: "")
        soundRoot.submenu = soundMenu
        menu.addItem(soundRoot)

        // 开关项
        let activateItem = NSMenuItem(
            title: "收到红包自动唤起微信窗口",
            action: #selector(toggleActivateWeChat),
            keyEquivalent: ""
        )
        activateItem.target = self
        activateItem.state = settings.activateWeChat ? .on : .off
        menu.addItem(activateItem)

        let popupItem = NSMenuItem(
            title: "弹出系统通知横幅",
            action: #selector(togglePopup),
            keyEquivalent: ""
        )
        popupItem.target = self
        popupItem.state = settings.showPopup ? .on : .off
        menu.addItem(popupItem)

        let launchAtLoginItem = NSMenuItem(
            title: "开机自启",
            action: #selector(toggleLaunchAtLogin),
            keyEquivalent: ""
        )
        launchAtLoginItem.target = self
        launchAtLoginItem.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
        menu.addItem(launchAtLoginItem)

        menu.addItem(.separator())

        // 4. 最近捕获记录
        let recentMenu = NSMenu()
        if recentAlerts.isEmpty {
            let empty = NSMenuItem(title: "暂无捕获记录", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            recentMenu.addItem(empty)
        } else {
            for rec in recentAlerts {
                let text = "[\(rec.time)] \(rec.title): \(rec.body)"
                let item = NSMenuItem(title: String(text.prefix(60)), action: #selector(openWeChatOnly), keyEquivalent: "")
                item.target = self
                recentMenu.addItem(item)
            }
        }
        let recentRoot = NSMenuItem(title: "最近捕获的红包", action: nil, keyEquivalent: "")
        recentRoot.submenu = recentMenu
        menu.addItem(recentRoot)

        let testItem = NSMenuItem(title: "测试提醒效果", action: #selector(testAlert), keyEquivalent: "t")
        testItem.target = self
        menu.addItem(testItem)

        if watcher.state != .permissionDenied {
            let permItem = NSMenuItem(
                title: "打开「完全磁盘访问权限」设置…",
                action: #selector(openFullDiskAccessSettings),
                keyEquivalent: ""
            )
            permItem.target = self
            menu.addItem(permItem)
        }

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    // MARK: - Actions

    @objc private func togglePause() {
        watcher.setPaused(watcher.state == .running)
    }

    @objc private func retryPermission() {
        watcher.startOrRetry()
    }

    @objc private func editGroups() {
        let current = SettingsStore.shared.groups.joined(separator: ", ")
        if let result = promptInput(
            title: "编辑监听群名",
            message: "输入要监听的群名或联系人，多个用逗号分隔。\n留空并确定则监听全部微信群和私聊。",
            placeholder: "例如：家庭群, 摸鱼大队",
            defaultValue: current
        ) {
            SettingsStore.shared.groups = splitCommaList(result)
            refreshUI()
        }
    }

    @objc private func editKeywords() {
        let current = SettingsStore.shared.keywords.joined(separator: ", ")
        if let result = promptInput(
            title: "编辑触发关键词",
            message: "当微信通知正文包含以下任意关键词时触发提醒，多个用逗号分隔：",
            placeholder: "例如：微信红包, 红包",
            defaultValue: current
        ) {
            let parsed = splitCommaList(result)
            if !parsed.isEmpty {
                SettingsStore.shared.keywords = parsed
                refreshUI()
            }
        }
    }

    @objc private func selectSound(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        SettingsStore.shared.soundPath = path
        if !path.isEmpty {
            playSound(path)
        }
        refreshUI()
    }

    @objc private func toggleActivateWeChat() {
        SettingsStore.shared.activateWeChat.toggle()
        refreshUI()
    }

    @objc private func togglePopup() {
        SettingsStore.shared.showPopup.toggle()
        refreshUI()
    }

    @objc private func toggleLaunchAtLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
            } else {
                try service.register()
            }
        } catch {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "无法修改开机自启"
            alert.informativeText = "请确认已将 WeChatRedPacketWatcher.app 放入「应用程序」文件夹，或在系统设置「通用 → 登录项与扩展」中手动添加。\n\n详细原因：\(error.localizedDescription)"
            alert.addButton(withTitle: "打开登录项设置")
            alert.addButton(withTitle: "好")
            if alert.runModal() == .alertFirstButtonReturn,
               let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
                NSWorkspace.shared.open(url)
            }
        }
        refreshUI()
    }

    @objc private func openWeChatOnly() {
        activateWeChatWindow()
    }

    @objc private func testAlert() {
        let sample = NotificationContent(title: "测试群聊", subtitle: "", body: "[微信红包] 恭喜发财，大吉大利")
        handleRedPacket(sample, recordHistory: false)
    }

    @objc private func openFullDiskAccessSettings() {
        triggerFullDiskAccessRegistration()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
        // 同时在访达中高亮本 .app，若列表未自动出现可直接拖进系统设置窗口
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    // MARK: - Helpers

    private func promptInput(title: String, message: String, placeholder: String, defaultValue: String) -> String? {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")

        let input = ShortcutTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 26))
        input.stringValue = defaultValue
        input.placeholderString = placeholder
        alert.accessoryView = input
        alert.window.initialFirstResponder = input

        let response = alert.runModal()
        return response == .alertFirstButtonReturn ? input.stringValue : nil
    }

    private func handleRedPacket(_ content: NotificationContent, recordHistory: Bool = true) {
        let settings = SettingsStore.shared

        if recordHistory {
            let df = DateFormatter()
            df.dateFormat = "HH:mm:ss"
            let rec = AlertRecord(time: df.string(from: Date()), title: content.title, body: content.body)
            recentAlerts.insert(rec, at: 0)
            if recentAlerts.count > 5 {
                recentAlerts.removeLast()
            }
            rebuildMenu()
        }

        if !settings.soundPath.isEmpty {
            playSound(settings.soundPath)
        }

        if settings.activateWeChat {
            activateWeChatWindow()
        }

        if settings.showPopup {
            let notif = UNMutableNotificationContent()
            notif.title = "🧧 微信红包 - \(content.title)"
            notif.body = content.body
            let req = UNNotificationRequest(identifier: UUID().uuidString, content: notif, trigger: nil)
            UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
        }
    }

    private func playSound(_ path: String) {
        if let sound = NSSound(contentsOfFile: path, byReference: true) {
            activeSound = sound
            sound.play()
        }
    }

    private func activateWeChatWindow() {
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: wechatBundleID) {
            let openCfg = NSWorkspace.OpenConfiguration()
            openCfg.activates = true
            NSWorkspace.shared.openApplication(at: appURL, configuration: openCfg, completionHandler: nil)
        }
    }
}

// MARK: - Entry Point

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
