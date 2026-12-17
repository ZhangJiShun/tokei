// swift-tools-version: 5.9
import PackageDescription

/// 只有源码的普通库目标：目录和目标同名。
func sourceOnlyLibrary(_ name: String) -> Target {
    .target(name: name, path: "Sources/" + name)
}

// Meta 的 zstd 解压库（C）。不用汇编优化，省得处理两种架构的汇编文件。
let zstdTarget: Target = .target(
    name: "CZstd",
    path: "Sources/CZstd",
    publicHeadersPath: "include",
    cSettings: [.headerSearchPath("."), .define("ZSTD_DISABLE_ASM")]
)

// Grok Bot 额度查询用的辅助可执行文件，打包时放进 App 的 Contents/Helpers。
let grokHelperTarget: Target = .executableTarget(
    name: "TokeiGrokBotHelper",
    dependencies: ["GrokBotBridge"],
    path: "Sources/TokeiGrokBotHelper"
)

let appTarget: Target = .executableTarget(
    name: "Tokei",
    dependencies: ["CZstd", "TokeiCore", "TokeiUpdateSecurity", "GrokBotBridge"],
    path: "Sources/Tokei",
    // 图标、提示音由 package.sh 直接拷进 App 的 Contents/Resources（代码用 Bundle.main 读），
    // 不走 SwiftPM 资源包；声明排除，免得每次编译都报「23 个文件未处理」
    exclude: ["Resources"]
)

let manifestTargets: [Target] = [
    zstdTarget,
    sourceOnlyLibrary("TokeiCore"),
    sourceOnlyLibrary("TokeiUpdateSecurity"),
    sourceOnlyLibrary("GrokBotBridge"),
    grokHelperTarget,
    appTarget,
]

let package: Package = Package(
    name: appTarget.name,
    platforms: [SupportedPlatform.macOS(.v13)],
    targets: manifestTargets
)
