# Cursor 额度

`collector/quotas/cursor.py`。默认关，`TOKEI_CURSOR_QUOTA` / `cursor_quota_enabled` 打开。结果放在输出顶层 `cursor`。

## 和 Grok Bot 一起跑

旧脚本里 Cursor 和 Grok Bot 是同一个后台任务：先查 Cursor、核对账号，再查 Grok Bot。新采集器里两个来源各有
`fetch(ctx)`，但都转到 `cursor._shared(ctx)`：同一个 `ctx`（同一轮）只跑一次，先 Cursor 后 Grok Bot，
谁先被调用谁触发，另一个线程等结果。这样保住两件事：

- Cursor 查询会把 Grok Bot 的周期额度写进缓存的 `grok_bot` 位置（见下文），Grok Bot 兜底时读得到；
- 出错各记各的：`cursor_quota`、`grok_bot_quota`。

只请求其中一个来源时，另一个开着也会一起跑（与旧脚本一致）。`cursor.bundle(ctx)` 返回
`{cursor, grok_bot, errors, state}`，`state` 是 Cursor 查询前后的账号身份（旧脚本的 `cursor_state`，见最后一节）。

## 凭据

1. 手动 Cookie：`TOKEI_CURSOR_COOKIE` 或 `cursor_cookie`（去首尾空白）。从其中 `WorkosCursorSessionToken`
   的值（URL 解码后取最后一个 `::` 之后）解出令牌里的 `sub`、`email`；解不出也照样用。凭据指纹 `cursor` + 整个 Cookie。
2. 否则读 Cursor 应用的 `~/Library/Application Support/Cursor/User/globalStorage/state.vscdb`
   （`TOKEI_CURSOR_AUTH_DB` 可指定，多个用冒号隔开，取第一个存在的），只读打开（WAL 侧车已清掉时用 immutable），
   取 `ItemTable` 里 `cursorAuth/accessToken`。令牌 `sub` 最后一个 `|` 之后是用户 ID，只许字母数字和 `._-`；
   `exp` 必须比现在晚 60 秒以上。Cookie 拼成 `WorkosCursorSessionToken=<用户ID>%3A%3A<令牌>`，
   账号 = 令牌里的邮箱，没有就用 `sub`。凭据指纹 `cursor` + sub + 令牌。

缓存指纹 = `sha256("cursor-usage-v1\0<凭据指纹>")`。

## 接口（https://cursor.com，请求头 `Cookie`）

| 接口 | 用途 | 失败时 |
|---|---|---|
| `GET /api/usage-summary` | 套餐、两个池子的百分比、按量预算、账单周期 | 整次查询失败（走兜底） |
| `GET /api/auth/me` | `sub`、`email` | 忽略 |
| `GET /api/usage?user=<用户ID>` | 老套餐的请求次数（`gpt-4` 那栏） | 忽略 |
| `POST /api/dashboard/get-sand-usage-status`（加 `Origin`，体 `{}`） | Grok Bot 周期额度 | 忽略 |
| `POST /api/dashboard/get-filtered-usage-events`（加 `Origin`） | 今年的用量事件 | 用上次的逐日用量 |

用户 ID：`auth/me` 的 `sub` → 凭据的 sub → 凭据的用户 ID，取最后一个 `|` 之后。

用量事件：体 `{page, pageSize: 1000, startDate: 今年 1 月 1 日零点毫秒, endDate: 现在毫秒}`（数字写成字符串），
超时 15 秒、响应上限 16 MiB，最多 200 页；某页少于 1000 条或为空就结束。`totalUsageEventsCount` 负数、
翻页中途变了、200 页没拉完、条数比总数少，都算失败。条数比总数多时是翻页期间新事件把旧事件挤到下一页：
按页边界去掉重叠，去完必须正好等于总数，否则失败。

## 换算

- `membershipType` → 套餐名 `Cursor <名字>`：enterprise→Enterprise、express→Start、free→Free、
  free_trial→Pro Trial、hobby→Hobby、pro/pro_student→Pro、pro_plus→Pro+、team→Team、ultra→Ultra，其余原样。
- 总百分比：`totalPercentUsed` → auto 与 api 两者的平均 → api → auto → `plan.used ÷ plan.limit` →
  `individualUsage.overall` 或 `teamUsage.pooled` 的 used ÷ limit（这时金额也用它）→ 0。
- 老套餐（`/api/usage` 的 `gpt-4` 有 `numRequestsTotal`（没有就 `numRequests`）且 `maxRequestUsage` > 0）：
  一个“总额度”窗口，`<已用> / <上限> requests`。
- 新套餐：`autoPercentUsed` → “Cursor 模型”窗口，`apiPercentUsed` → “第三方模型”窗口；重置 = `billingCycleEnd`，
  窗口长度 = 账单周期分钟数。金额单位美分：上限 > 0 时“套餐用量 `$已花 / $上限`”；`plan.used` 和总百分比折算差超过
  5 个百分点时（`used` 常常就是套餐面额），已花 = 上限 × api 百分比（没有就用总百分比）。
- 按量预算：个人 `onDemand.limit` > 0 用个人的，否则团队 `onDemand.limit` > 0 用团队的，“按量预算 `$已用 / $上限`”。
- 账号：`auth/me` 的 `email` → 凭据里的账号；这次不是邮箱、而缓存里同一账号存过邮箱时沿用缓存的。
- `usage`：用量事件按本地日期汇总（每条 = 一次请求，token = 输入 + 输出 + 缓存读 + 缓存写，`totalCents` ÷ 100 = 成本，
  另记每小时 token），再按公共口径算七个范围。拉失败时用缓存里同一账号的 `usage`（有逐日就按今天重算范围，
  只有范围且非零就原样用），都没有就是全零。
- `available` 恒为真，`source = "cursor-api"`。`usage-summary` 不是对象时结果为空（只可能带上 `usage`）。

## 缓存

公共缓存规则：同一指纹 300 秒内直接用（有窗口用满时放宽到 1 小时），联网失败用 1 小时内的缓存兜底（`stale`）。
存缓存时额外记 `sub_marker`（`sha256("cursor-acct-sub-v1\0<sub>")`）和 `usage_ok`（用量事件这次是否拉成功）。
指纹相同、但缓存里的账号和这次对不上（同一 Cookie 换了号）时，不用缓存、直接返回空。

`get-sand-usage-status` 给出有效额度时（见 quota-grok-bot.md 的换算，来源标 `cursor-sand-api`），
同时用 Cursor 的指纹写进缓存的 `grok_bot` 位置——不管 Grok Bot 开没开。

## 账号一致性（`state`）

查询要几秒，期间可能在 Cursor 里换了号。查询后重新读一次凭据，比较“查询时”和“此刻”两个身份：
双方都有 sub 指纹就比 sub，否则比凭据指纹；账号（小写）相同，或一边邮箱一边 sub 且 sub 相同，才算一致。
查询时的身份还会合并缓存条目（同指纹时）和结果里的账号。不一致时这次的 Cursor 结果作废（空字典）。

`state = {request_info, current_info, consistent}`，身份 = `{conflict, marker, sub_marker, account, acct_key, usage_ok}`，
`acct_key` = sub 指纹，没有就是缓存指纹；没有凭据时 `{None, None, True}`；Cursor 关着时 `{}`。
逐日用量看板（`_update_cursor_provider_days`，不在本模块）据此决定：开关、`consistent`、`request_info.acct_key`
和 `usage_ok`，加上 Cursor 结果的 `usage.days`、`stale`、有没有 `usage` 键，以及 errors 里有没有 `cursor_quota`。

## 不搬的

- Linux 的 `~/.config/Cursor/...`、Windows 的 `%APPDATA%\Cursor\...` 数据库位置。
- 旧脚本 `fetch_cursor_quota` 里“凭据取自环境时再核对一次身份”的分支：一起跑时传入了凭据，这个分支走不到。
- 旧 `_grok_bot_quota_from_cursor`（从 Cursor 结果里找 `cursor-grok-bot` 窗口）：Cursor 结果从来没有这个窗口，
  且只在非 macOS 走到。
