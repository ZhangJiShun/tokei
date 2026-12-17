# Grok Bot 额度

`collector/quotas/grok_bot.py`（查询和换算）+ `grok_bot_helper.py`（原生助手和事件存档）。
默认关，`TOKEI_GROK_BOT_QUOTA` / `grok_bot_quota_enabled` 打开。结果放在 `grok_bot.quota`。
与 Cursor 同一轮先后一起跑，见 quota-cursor.md 第一节。

## 账号和授权

- 当前账号：`~/Library/Application Support/Grok Bot/sand-secrets.json`（`TOKEI_GROK_BOT_SECRETS` 可指定），
  文件和其中 `cursor-accounts` 字符串都不超过 2 MiB；`cursor-accounts` 解析后 `active` 必须是 64 位小写十六进制、
  且在 `accounts` 里有对应对象。只读账号目录，不读令牌。
- 授权标记：`~/.tokei/grok_bot_keychain_authorized`（`TOKEI_GROK_BOT_AUTH_MARKER` 可指定）。用户在 Tokei 设置里
  授权时 App 写下；不跟随链接取修改时间（纳秒），作为“授权代际”。
- 缓存指纹 = `sha256("grok-bot-account-v1\0<账号>\0<代际>")`。

## 原生助手

Tokei App 自带的可执行文件，凭授权读钥匙串、拉额度和用量事件。Python 这边不碰钥匙串。

- 找助手：`TOKEI_GROK_BOT_HELPER_BLOCKED=1` → 不用；`TOKEI_GROK_BOT_HELPER`（App 给的，已校验）存在且可执行才用，
  不存在不换别的；否则问 `/Applications/Tokei.app/Contents/MacOS/Tokei --grok-bot-helper-version`（3 秒，版本须 ≥ 4，
  更老的 App 不认识后面的参数会打开界面），再 `--grok-bot-resolve-helper`（4 秒），返回
  `{"blocked": false, "helper": 路径}` 且路径可执行才用。
- 启动：后台常驻（新会话、输出丢弃），`/bin/sh -c` 让它执行 `--grok-bot-data-json [--since <毫秒>]`，
  输出写 `~/.tokei/grok_bot_helper.json.<pid>.tmp`，成功后改名为 `grok_bot_helper.json`。
  每次给它一份授权标记的临时副本（`~/.tokei/.grok-bot-consent-*`，环境变量 `TOKEI_GROK_BOT_AUTH_MARKER` 指向它，
  退出时删掉）：老版本助手遇到钥匙串临时出错会删标记。启动前授权标记必须还在。
- 状态文件 `~/.tokei/grok_bot_helper.state.json`：`{pid, started, marker, minimum_start}`，取走结果或判定失败后加
  `done: true`。同一指纹、未完成、进程还活着（本进程起的问 Popen，否则发 0 号信号；超过 600 秒算死）时不重复启动。
- 补拉起点：`grok_bot_events/` 里今年最近一天的前一天零点，不早于年初；没有存档从年初拉。
  状态里同一指纹的 `minimum_start` 在今年年初到现在之间时，起点不早于它。
- 取结果：结果文件存在、状态的指纹是当前指纹才取，取走即删。超过 64 MiB 不解析，`minimum_start` 设为
  昨天零点（不早于年初），下次只拉最近的；不是 JSON 对象当没有。
- 等待：这次刚启动时最多等 8 秒（每 0.2 秒看一次），等不到就算“后台还在跑”，下一轮取。

助手结果（字段以旧脚本解析为准）：`quotaFetched`、`sandUsage`（同 Cursor 的 `get-sand-usage-status`）、
`usageFetched`、`usageEventsDisplay`（Cursor 用量事件格式，另带 `eventKey`）、`totalUsageEventsCount`、
`usageStartDate`（毫秒字符串）、`updated`（秒）。

## 用量事件存档 `~/.tokei/grok_bot_events/<日期>.json`

- 有 `usageFetched` 时记本次拉取状态 `usage_fetch`：`unavailable`；拉到了是 `partial` / `complete`，
  带 `received_events`、`reported_events`（非负时）、`complete_from_day`（完整时，起点当天零点或次日）、`latest_day`。
- 事件按本地日期分组，只要今年、不早于起点，按 `eventKey`（没有就用整条事件）去重；
  总数 = 给出条数 = 去重后条数才算完整。
- 完整：起点之后、本次没有事件的日子删掉存档；有事件的日子以本次为准（起点前那天仍合并旧的）。
  不完整：只补不删，旧存档里本次没给的事件保留。内容没变不重写。
- 不是今年的存档文件删掉。之后用今年存档的全部事件代替本次事件，`latest_day` 改为存档里最近有事件的日子。

## 换算

- `sandUsage`：`usagePercent` 为空或 `hasNonZeroIncludedLimit` 为假 → 没有额度。否则一个“本周期额度”窗口：
  重置 = `nextResetTimestampUtc`，窗口长度 = 它减 `currentPeriodStart` 的分钟数；套餐 = `grokPlanLabel` →
  `planLabel` → `plan`（去空白）。`source = "grok-bot-api"`（Cursor 顺带存的标 `cursor-sand-api`），
  `updated` = 结果里的 `updated`，没有就是现在。
- `usage`：存档事件用 Cursor 的事件汇总（见 quota-cursor.md），“全部”范围标 `coverage: "本年"`。
  有非零用量而没有额度时，给一个 `available: false` 的结果带上用量。

## 查询流程

1. 兜底值 = 1 小时内最近一次存下的结果（不管指纹，`stale`），没有就取任意时间存下的、带非零 token 的用量
   （`available: false`、`source: "cache"`）。
2. `TOKEI_GROK_BOT_HELPER_BLOCKED=1`、没有当前账号、没有授权标记 → 兜底值（不试探钥匙串）。
3. 同一指纹 300 秒内有缓存：有跑完的结果就用新结果；否则缓存已过 150 秒就在后台先启动助手续上；返回缓存。
4. 兜底值换成同一指纹 1 小时内的缓存（有的话）。同一指纹 300 秒内记过“结果为空”→ 空；记过“失败”→ 兜底值。
5. 取结果或启动助手：后台还在跑 → 兜底值；拿到结果 → 换算后存缓存并返回。只拉到用量、额度没拉到
   （`quotaFetched: false`）且同一指纹 1 小时内有可用额度时，沿用那份额度（保留它的抓取时间），换上新用量。
   结果换算后为空：额度明确拉到了（或结果里没提）→ 记“结果为空”返回空，否则记“失败”。
   上一次助手死了没留下结果、或拿不到结果 → 记“失败”，返回兜底值。

## 不搬的

- Windows 原生桥接（授权身份、按账号分目录的事件存档、Windows 进程检测）。
- 非 macOS 时借用 Cursor 登录查 Grok Bot 的分支：macOS 上自身助手失效时一律只给兜底值，不访问其他应用的凭据。
- 账单导出（`--import-grok-bot-usage`、`grok_bot_exports/`）的存取不在额度模块：导入见 `shell-sync-pricing.md` 第 4 节，
  并入逐日用量由 `collector/grok_bot_import.days_with_exports` 在读出时做（口径见 `ledger.md`），
  它会让输出里的 `usage` 和 `usage_fetch` 带上导出那几天（`latest_day`、`latest_usage`）。
