// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "WeChatRedPacketWatcher",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(
            name: "WatcherCore",
            targets: ["WatcherCore"]
        ),
        .executable(
            name: "WeChatRedPacketWatcher",
            targets: ["WeChatRedPacketWatcher"]
        )
    ],
    targets: [
        .target(
            name: "WatcherCore",
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        .executableTarget(
            name: "WeChatRedPacketWatcher",
            dependencies: ["WatcherCore"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("UserNotifications")
            ]
        ),
        .testTarget(
            name: "WatcherCoreTests",
            dependencies: ["WatcherCore"]
        )
    ],
    swiftLanguageModes: [.v5]
)
