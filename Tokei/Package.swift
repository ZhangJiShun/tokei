// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Tokei",
    platforms: [.macOS(.v13)],
    targets: [
        .target(
            name: "CZstd",
            path: "Sources/CZstd",
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("."),
                .define("ZSTD_DISABLE_ASM"),
            ]
        ),
        .target(
            name: "TokeiCore",
            path: "Sources/TokeiCore"
        ),
        .target(
            name: "TokeiUpdateSecurity",
            path: "Sources/TokeiUpdateSecurity"
        ),
        .target(
            name: "GrokBotBridge",
            path: "Sources/GrokBotBridge"
        ),
        .executableTarget(
            name: "TokeiGrokBotHelper",
            dependencies: ["GrokBotBridge"],
            path: "Sources/TokeiGrokBotHelper"
        ),
        .executableTarget(
            name: "Tokei",
            dependencies: ["CZstd", "TokeiCore", "TokeiUpdateSecurity", "GrokBotBridge"],
            path: "Sources/Tokei",
            // 图标、提示音由 package.sh 直接拷进 App 的 Contents/Resources（代码用 Bundle.main 读），
            // 不走 SwiftPM 资源包；声明排除，免得每次编译都报「23 个文件未处理」
            exclude: ["Resources"]
        )
    ]
)
