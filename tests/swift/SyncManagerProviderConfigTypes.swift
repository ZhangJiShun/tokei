import Foundation

// 只做类型检查：设置页调用的这几个配置写入口，签名不能变。
private func settingsPageCallSites() {
    let toggled: Bool = SyncManager.setProviderQuotaEnabled("zed", enabled: false)
    let stored: String? = SyncManager.providerSetting("zai_region")
    let written: Bool = SyncManager.setProviderSetting(nil, forKey: "zai_region")
    _ = (toggled, stored, written)
}
