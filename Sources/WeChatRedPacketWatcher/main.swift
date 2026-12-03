import AppKit
import Foundation
import OSLog

private let entryLogger = Logger(subsystem: "com.jiang.wechat-redpacket-watcher", category: "main")

// 单实例防重：同一 Bundle Identifier 已有运行实例时直接退出，避免重复响铃弹窗
if let bundleID = Bundle.main.bundleIdentifier {
    let currentPID = ProcessInfo.processInfo.processIdentifier
    let duplicates = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        .filter { $0.processIdentifier != currentPID }
    if !duplicates.isEmpty {
        entryLogger.info("检测到已有运行中的实例，当前进程退出")
        exit(0)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
