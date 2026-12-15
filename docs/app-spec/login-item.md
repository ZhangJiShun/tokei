# 开机自启：行为规格

`Tokei/Sources/Tokei/LoginItemManager.swift`，设置页「开机自启」开关和诊断命令行。

## 两种登记方式

1. **系统登录项**（`SMAppService.mainApp`）：默认用它。
2. **自写启动项**：`~/Library/LaunchAgents/com.tokei.app.login.plist`，内容只有：标签 `com.tokei.app.login`、命令 `/usr/bin/open <App 路径>`、登录时运行、交互类进程、只在图形会话加载；文件权限 644。登记时先卸载旧项、解除禁用，再 `launchctl bootstrap gui/<uid>`，加载失败报「系统未能加载登录项（：原因）」；App 路径不是 `.app` 或不存在报「找不到 Tokei.app……」。撤销 = 卸载并删文件。
   - 状态：文件不是为当前 App 路径写的 → 未登记；是的，且 `launchctl print` 成功 → 已生效，否则 → 待批准。

选哪种：已经有启动项文件就继续用它；否则用系统登录项，系统报「找不到这个 App」时改用启动项。

## 开关状态

- 用户意愿单独记在偏好 `launchAtLoginRequested`。
- 开关为开 = 已生效或待批准；待批准时提示去系统设置批准。看到已登记就把意愿记为「要」。
- 只有真正生效才清掉错误提示；想要却找不到 App 时提示「找不到可注册的 Tokei.app，请将应用移到「应用程序」后重试」。
- 拨开关：清掉旧提示、记意愿；要开且未登记 → 登记；要开但找不到 App → 提示；要关且已登记或待批准 → 撤销。完成后刷新，半秒后再刷新一次（系统状态有延迟）。
- 启动时：想要自启但未登记（升级换路径、被系统清掉）→ 自动补登记。
- 离屏截图用一个永远「未登记」、不碰系统和真实偏好的替身。

## 命令行

`Tokei --login-item-status | --login-item-register | --login-item-unregister [--login-item-output <文件>]`：
注册 / 撤销时同步改意愿偏好；已经是目标状态就不重复操作。输出一行 `<方式>:<状态>`（方式 `serviceManagement` / `launchAgent`，状态 `notRegistered` / `enabled` / `requiresApproval` / `notFound`），出错时第二行 `error=<原因>`；给了输出文件就另写一份。命令执行最多等 5 秒，标准错误并进输出。
