// swift-tools-version:6.2
import PackageDescription

// 语言模式保持 Swift 5；平台从 macOS 26 起。
// macOS 26 的平台声明需要 tools-version 6.2 及以上。
let swift5: [SwiftSetting] = [.swiftLanguageMode(.v5)]

let package = Package(
    name: "A-ear",
    platforms: [.macOS(.v26), .iOS(.v26), .watchOS(.v26)],
    products: [
        .library(name: "AearCore", targets: ["AearCore"]),
        .library(name: "AearAudio", targets: ["AearAudio"]),
        .executable(name: "aearctl", targets: ["aearctl"]),
    ],
    dependencies: [
        // 本机声纹（CAM++，3D-Speaker 中文模型的 CoreML 版）。只要声纹：关掉 TTS、分离和文本规整，
        // 不链接它们的模型与预编译库。
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.5", traits: []),
    ],
    targets: [
        .target(name: "AearCore", swiftSettings: swift5),
        .target(
            name: "AearAudio",
            dependencies: ["AearCore", .product(name: "FluidAudio", package: "FluidAudio")],
            swiftSettings: swift5
        ),
        .executableTarget(name: "aearctl", dependencies: ["AearAudio"], swiftSettings: swift5),
        .testTarget(name: "AearCoreTests", dependencies: ["AearCore"], swiftSettings: swift5),
        .testTarget(name: "AearAudioTests", dependencies: ["AearAudio", "AearCore"], swiftSettings: swift5),
    ]
)
