import AppKit
import Foundation
import OSLog
import PermissionGuide
import ServiceManagement
import UserNotifications
import WatcherCore

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate, NSMenuDelegate {
    private static let alertTimeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()

    private let logger = Logger(subsystem: "com.jiang.wechat-redpacket-watcher", category: "app")
    private var statusItem: NSStatusItem!
    private let statusMenu = NSMenu()
    private let watcher = RedPacketWatcher()
    private var permissionManager: PermissionManager?
    private var recentAlerts: [AlertRecord] = []
    private var recentDiagnostics: [(time: String, event: WeChatDiagnosticEvent)] = []
    private var activeSound: NSSound?
    private var notificationAuthStatus: UNAuthorizationStatus = .notDetermined
    private var hasLoggedNotificationAuthStatus = false
    private var wakeObserver: NSObjectProtocol?

    private var hasBundleIdentifier: Bool {
        Bundle.main.bundleIdentifier != nil
    }

    private let soundOptions: [(name: String, path: String)] = [
        ("Glass（清脆，默认）", "/System/Library/Sounds/Glass.aiff"),
        ("Ping（短促）", "/System/Library/Sounds/Ping.aiff"),
        ("Hero（明快）", "/System/Library/Sounds/Hero.aiff"),
        ("Submarine（低沉）", "/System/Library/Sounds/Submarine.aiff"),
        ("Sosumi（经典）", "/System/Library/Sounds/Sosumi.aiff"),
        ("静音（不响铃）", "")
    ]

    func applicationDidFinishLaunching(_ notification: Notification) {
        if hasBundleIdentifier {
            let center = UNUserNotificationCenter.current()
            center.delegate = self
            requestNotificationAuthorization()
            refreshNotificationAuthorizationStatus()
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusMenu.delegate = self
        statusItem.menu = statusMenu

        watcher.onStateChange = { [weak self] _ in
            self?.refreshUI()
        }
        watcher.onRedPacket = { [weak self] content in
            self?.handleRedPacket(content)
        }
        watcher.onWeChatDiagnostic = { [weak self] event in
            self?.recordDiagnostic(event)
        }

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.watcher.handleSystemWake()
        }

        watcher.startOrRetry()
        refreshUI()
    }

    func applicationWillTerminate(_ notification: Notification) {
        watcher.stop()
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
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

    // MARK: - NSMenuDelegate

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === statusMenu else { return }
        refreshNotificationAuthorizationStatus()
        populateMenu(menu)
    }

    // MARK: - UI & Menu

    private func requestNotificationAuthorization(openSettingsIfDenied: Bool = false) {
        guard hasBundleIdentifier else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { [weak self] granted, error in
            guard let self else { return }
            if let error {
                let nsError = error as NSError
                self.logger.error(
                    "请求系统通知权限失败: \(nsError.localizedDescription, privacy: .public) (domain=\(nsError.domain, privacy: .public), code=\(nsError.code))"
                )
            } else {
                self.logger.info("系统通知权限请求完成: granted=\(granted)")
            }
            self.refreshNotificationAuthorizationStatus()
            if openSettingsIfDenied && !granted {
                DispatchQueue.main.async {
                    self.openNotificationPreferencesPane()
                }
            }
        }
    }

    private func refreshNotificationAuthorizationStatus() {
        guard hasBundleIdentifier else { return }
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            DispatchQueue.main.async {
                guard let self else { return }
                let changed = self.notificationAuthStatus != settings.authorizationStatus
                if !self.hasLoggedNotificationAuthStatus || changed {
                    self.hasLoggedNotificationAuthStatus = true
                    self.logger.info(
                        "当前系统通知权限状态: authorizationStatus=\(settings.authorizationStatus.rawValue), alertSetting=\(settings.alertSetting.rawValue)"
                    )
                }
                self.notificationAuthStatus = settings.authorizationStatus
                if changed {
                    self.populateMenu(self.statusMenu)
                }
            }
        }
    }

    private func refreshUI() {
        updateStatusIcon()
        populateMenu(statusMenu)
    }

    private func updateStatusIcon() {
        guard let button = statusItem?.button else { return }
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

    private func populateMenu(_ menu: NSMenu) {
        menu.removeAllItems()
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

        if settings.showPopup && notificationAuthStatus == .denied {
            let notifWarnItem = NSMenuItem(
                title: "⚠️ 系统通知权限未开启，前往设置…",
                action: #selector(openNotificationSettings),
                keyEquivalent: ""
            )
            notifWarnItem.target = self
            menu.addItem(notifWarnItem)
        }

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
                let fullText = "[\(rec.time)] \(rec.title): \(rec.body)"
                let item = NSMenuItem(
                    title: String(fullText.prefix(60)),
                    action: #selector(openWeChatOnly),
                    keyEquivalent: ""
                )
                item.target = self
                item.toolTip = fullText
                recentMenu.addItem(item)
            }
            recentMenu.addItem(.separator())
            let clearItem = NSMenuItem(title: "清空记录", action: #selector(clearRecentAlerts), keyEquivalent: "")
            clearItem.target = self
            recentMenu.addItem(clearItem)
        }

        // 排查子菜单：显示最近从通知库读到的微信消息及命中/过滤原因
        recentMenu.addItem(.separator())
        let diagMenu = NSMenu()
        if recentDiagnostics.isEmpty {
            let emptyDiag = NSMenuItem(
                title: "暂未读到新的微信通知（请确认微信群未开免打扰）",
                action: nil,
                keyEquivalent: ""
            )
            emptyDiag.isEnabled = false
            diagMenu.addItem(emptyDiag)
        } else {
            let groupsText = settings.groups.isEmpty ? "全部" : settings.groups.joined(separator: "、")
            let keywordsText = settings.keywords.joined(separator: "、")
            for entry in recentDiagnostics {
                let tag = decisionLabel(entry.event.decision)
                let content = entry.event.content
                let fullSummary = "[\(entry.time)][\(tag)] \(content.title): \(content.body)"
                let item = NSMenuItem(
                    title: String(fullSummary.prefix(60)),
                    action: nil,
                    keyEquivalent: ""
                )
                item.isEnabled = false
                item.toolTip = "\(fullSummary)\n当前监听群：\(groupsText)\n当前关键词：\(keywordsText)"
                diagMenu.addItem(item)
            }
        }
        let diagRoot = NSMenuItem(title: "排查：最近读到的微信通知", action: nil, keyEquivalent: "")
        diagRoot.submenu = diagMenu
        recentMenu.addItem(diagRoot)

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
            message: "当微信通知正文包含以下任意关键词时触发提醒，多个用逗号分隔（留空将恢复默认：[微信红包]、收到红包、[红包]）：",
            placeholder: "例如：[微信红包], 收到红包, [红包]",
            defaultValue: current
        ) {
            let parsed = splitCommaList(result)
            SettingsStore.shared.keywords = parsed.isEmpty ? SettingsStore.defaultKeywords : parsed
            refreshUI()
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
            logger.error("修改开机自启失败: \(error.localizedDescription, privacy: .public)")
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

    @objc private func clearRecentAlerts() {
        recentAlerts.removeAll()
        refreshUI()
    }

    @objc private func testAlert() {
        let sample = NotificationContent(title: "测试群聊", subtitle: "", body: "[微信红包] 恭喜发财，大吉大利")
        handleRedPacket(sample, recordHistory: false)
    }

    /// 以「能否真正读到通知库」判断磁盘权限，避免第三方探针在 macOS 27 上误判
    private func hasFullDiskAccess() -> Bool {
        locateReadableNotificationDB() != nil
    }

    @objc private func openFullDiskAccessSettings() {
        triggerFullDiskAccessRegistration()
        // 打开系统设置并显示可拖拽的本 App 图标，用户直接拖入权限列表即可
        Task { @MainActor in
            let manager = permissionManager ?? PermissionManager(permissions: [.fullDiskAccess])
            permissionManager = manager
            if hasFullDiskAccess() {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                    NSWorkspace.shared.open(url)
                }
                return
            }
            await manager.guide(
                to: .fullDiskAccess,
                isGranted: { [weak self] in self?.hasFullDiskAccess() ?? false }
            )
        }
    }

    @objc private func openNotificationSettings() {
        if notificationAuthStatus == .notDetermined && hasBundleIdentifier {
            requestNotificationAuthorization(openSettingsIfDenied: true)
            return
        }
        openNotificationPreferencesPane()
    }

    private func openNotificationPreferencesPane() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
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

    private func recordDiagnostic(_ event: WeChatDiagnosticEvent) {
        let timeStr = Self.alertTimeFormatter.string(from: Date())
        recentDiagnostics.insert((time: timeStr, event: event), at: 0)
        if recentDiagnostics.count > 5 {
            recentDiagnostics.removeLast()
        }
        populateMenu(statusMenu)
    }

    private func decisionLabel(_ decision: MatchDecision) -> String {
        switch decision {
        case .matched:
            return "命中"
        case .groupMismatch:
            return "群名不符"
        case .keywordMismatch:
            return "关键词不符"
        case .stale:
            return "已过期"
        }
    }

    private func handleRedPacket(_ content: NotificationContent, recordHistory: Bool = true) {
        let settings = SettingsStore.shared

        if recordHistory {
            let timeStr = Self.alertTimeFormatter.string(from: Date())
            let rec = AlertRecord(time: timeStr, title: content.title, body: content.body)
            recentAlerts.insert(rec, at: 0)
            if recentAlerts.count > 5 {
                recentAlerts.removeLast()
            }
            populateMenu(statusMenu)
        }

        if !settings.soundPath.isEmpty {
            playSound(settings.soundPath)
        }

        if settings.activateWeChat {
            activateWeChatWindow()
        }

        if settings.showPopup && hasBundleIdentifier {
            let notif = UNMutableNotificationContent()
            notif.title = "🧧 微信红包 - \(content.title)"
            notif.body = content.body
            let req = UNNotificationRequest(identifier: UUID().uuidString, content: notif, trigger: nil)
            UNUserNotificationCenter.current().add(req) { [weak self] error in
                if let error {
                    self?.logger.error("发送系统通知失败: \(error.localizedDescription, privacy: .public)")
                }
            }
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
