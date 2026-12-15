# Devin 额度

`collector/quotas/devin.py`。默认开，`TOKEI_DEVIN_QUOTA=0` 或 `devin_quota_enabled: false` 关掉。结果在 `devin.quota`。
不联网、不用凭据，只读桌面端存在本机的套餐快照。

## 读哪里

- Devin 桌面端是改名后的 Windsurf 编辑器（VS Code 分支）。支持目录：`TOKEI_DEVIN_SUPPORT`（可多个），
  `~/Library/Application Support/Devin`、`~/Library/Application Support/Windsurf`；
  取含 `User/globalStorage/state.vscdb` 的目录里修改时间最新的一个。
- 数据库只读打开（WAL 侧车已被清掉时改用 immutable）；表 `ItemTable` 里先找
  `windsurf.reactSettings.cachedPlanInfoData%`，没有再找 `windsurf.settings.cachedPlanInfo%`。
  值是 JSON（文本或 UTF-8 字节）。登录过几个账号就有几行，取 `endTimestamp` 最大的一行，能解析的行数即“本机账号”数。
- 快照落款 = 最近一次启动：`logs/` 下以本地时刻命名的目录（`20260914T092003`），取最新的。不用目录修改时间。

## 换算

- 没有启动记录、或启动时刻在未来 → 空；启动超过 24 小时 → `{"status": "cache_expired", "source", "updated"}`。
- 日 / 周窗口：`daily|weeklyRemainingPercent`（布尔不算数字），已用 = 100 − 剩余；`hideDailyQuota`/`hideWeeklyQuota` 为真不出；
  重置 `daily|weeklyResetAtUnix`，已过重置时刻的窗口丢掉。长度 1440 / 10080。
- 消息额度：`totalMessages` > 0 且 `remainingMessages` ≥ 0（付费套餐写 −1 表示不适用），说明 `剩余 N / M 条`。
- 明细：`overageBalanceMicros` ÷ 1,000,000 美元为“超额余额”；账号多于一个时加“本机账号”。
- 既没窗口也没明细 → 空。`plan = "Devin <planName>"`，`account = accountIdentityText`（形如 邮箱 - 团队），
  `source = "devin-app-cache"`，`updated` = 启动时刻，启动超过 10 分钟 `stale: true`。
- 开着但读不到任何结果 → `{"status": "desktop_cache_missing"}`。

## 缓存

不用供应商额度缓存（本身就是读本机快照）。
