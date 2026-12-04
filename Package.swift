// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "WeChatRedPacketWatcher",
    platforms: [
        .macOS(.v14)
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
    dependencies: [
        .package(url: "https://github.com/fcjr/PermissionGuide.git", from: "0.1.1")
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
            dependencies: [
                "WatcherCore",
                .product(name: "PermissionGuide", package: "PermissionGuide")
            ],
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
