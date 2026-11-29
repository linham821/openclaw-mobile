// swift-tools-version: 5.9
// 仅用于在本机（无 Xcode iOS SDK 时）对平台无关的核心层做类型检查：
//   swift build --target OpenClawCore
// App 本体仍然通过 OpenClawMobile.xcodeproj 构建。
import PackageDescription

let package = Package(
    name: "OpenClawMobileCoreCheck",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "OpenClawCore", targets: ["OpenClawCore"])
    ],
    targets: [
        .target(
            name: "OpenClawCore",
            path: "Sources/Core"
        )
    ]
)