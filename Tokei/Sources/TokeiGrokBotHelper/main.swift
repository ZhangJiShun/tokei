import GrokBotBridge
import Darwin

// Grok Bot 额度助手：一个只做一件事的小程序，App 带着约定好的命令行参数启动它去读额度。
// 参数对不上（不是被 App 这样调用的）就以 2 退出，什么也不做。
guard GrokBotQuotaBridge.runIfRequested() else { exit(2) }
