// swift-tools-version: 6.0
import PackageDescription

// AppUpdater：从 tShot 的自研更新器（GitHub + Gitee 多源 + Ed25519 验签 + 原位替换/备份回滚）抽取的
// 独立可复用 SwiftPM 包。唯一外部依赖是同一作者的 AppWatchdog（同样零第三方依赖、纯系统框架）：
// 更新替换前停掉目标 App 的守护 agent + 清旧主进程的 running 标记（没有守护的 App = no-op）。
// 其余只用系统框架（Foundation / CryptoKit / Security / AppKit）。
let package = Package(
    name: "AppUpdater",
    platforms: [.macOS(.v14)],
    products: [
        // 纯逻辑：appcast 解析/验签、多源竞速、下载校验、解压校验、安装替换/回滚、偏好持久化。
        // 不 import AppKit / SwiftUI，可脱离界面单测。
        .library(name: "AppUpdaterCore", targets: ["AppUpdaterCore"]),
        // AppKit 层：更新说明面板、下载进度面板、检查中 HUD、进度条流程控制器（UpdaterController）、设置区视图。
        .library(name: "AppUpdaterUI", targets: ["AppUpdaterUI"]),
    ],
    dependencies: [
        .package(url: "https://github.com/gabinlin1990/AppWatchdog.git", exact: "0.1.0"),
    ],
    targets: [
        .target(
            name: "AppUpdaterCore",
            dependencies: [
                .product(name: "AppWatchdog", package: "AppWatchdog"),
            ],
            path: "Sources/AppUpdaterCore"
        ),
        .target(
            name: "AppUpdaterUI",
            dependencies: ["AppUpdaterCore"],
            path: "Sources/AppUpdaterUI"
        ),
        .testTarget(
            name: "AppUpdaterCoreTests",
            dependencies: [
                "AppUpdaterCore",
                "AppUpdaterUI",
                .product(name: "AppWatchdog", package: "AppWatchdog"),
            ],
            path: "Tests/AppUpdaterCoreTests"
        ),
    ],
    swiftLanguageModes: [.v5]
)
