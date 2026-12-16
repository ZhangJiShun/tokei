# Devin 采集说明

Devin 卡片有两个互不依赖的数据源，哪个有数据就显示哪个：

| 内容 | 来源 | 位置 |
|---|---|---|
| 额度 | 桌面端缓存的套餐信息 | 应用支持目录里的本地 SQLite |
| Token 用量 | Devin 命令行的会话库 | `~/.local/share/devin/cli/sessions.db` |

全程只读本机文件：不联网、不要凭据、不碰钥匙串，也不需要「完全磁盘访问」。卡片默认开启；设置里的 Devin 开关同时管卡片显示和额度读取（`devin_quota_enabled`），环境变量 `TOKEI_DEVIN_QUOTA=0` / `=1` 可强制关 / 开。

## 额度

Devin 的 Mac 版由 Windsurf 编辑器改名而来：bundle id 仍是 `com.exafunction.windsurf`，存储键也还叫 `windsurf.*`。它基于 VS Code，所以全局存储就是一个普通 SQLite 文件，最近一次拿到的套餐记在 `ItemTable` 里：

```sql
SELECT key, value FROM ItemTable
 WHERE key LIKE 'windsurf.reactSettings.cachedPlanInfoData%'
```

键名末尾带账号 id（`…cachedPlanInfoData:user-<32 位十六进制>`）；老键 `windsurf.settings.cachedPlanInfo` 只在新键查不到时兜底。支持目录同时找 `Application Support/Devin` 和 `Application Support/Windsurf`（改名前装过的机器留着后者），取修改时间最新的。

字段与展示的对应：

| 字段 | 展示 | 备注 |
|---|---|---|
| `dailyRemainingPercent` | 日额度（窗口 1440 分钟） | `hideDailyQuota` 为真则不显示 |
| `weeklyRemainingPercent` | 周额度（窗口 10080 分钟） | `hideWeeklyQuota` 为真则不显示 |
| `remainingMessages` / `totalMessages` | 消息额度 | 免费套餐的消息池，无周期无重置 |
| `overageBalanceMicros` | 超额余额 | 单位 micros，10,000,000 = 10 美元 |
| `planName` | 套餐名 | 如 `Devin Pro` |
| `accountIdentityText` | 账号行 | 形如 `someone@example.com - My Team` |

百分比和重置时间都是 Devin 自己给的，已用量直接用 `100 − 剩余`，不做推算。付费套餐会把消息数写成 `-1`，意思是「不适用」，任何一端为负都当作没有这一项；布尔字段也不当数字读，否则 `hideDailyQuota` 会被读成 1%。

### 读数只是启动那一刻的快照

这一行只在应用启动时写入，运行中不更新，所以读数的时间要按「启动时刻」算。启动时刻取自 `logs/` 下每次运行建立的目录名（形如 `20260920T214706`，本机时区），不用目录修改时间——会话进行一段时间后新增的日志文件会把修改时间往后推，读数就被误判成更新。

- 10 分钟内算当前读数，更久标为过期，卡片上写「额度更新于 …」。
- 已过重置时刻的窗口直接丢弃，因为那个数字属于已不存在的窗口；另一个窗口和没有重置的余额照常保留。
- 超过 24 小时没重启过就不再显示，重新打开一次 Devin 即可刷新。
- 拿不到可信启动时间的快照也不显示。数据库文件自己的修改时间会被其他键不断刷新，用它落款会把早上的读数显示成「刚刚」。

### 一台机器两个账号

两个账号都登录过时会有两行，文件里没有标出哪个是当前账号。取 `endTimestamp` 最晚的一行（仍在订阅期的优先于已过期的），并在明细里写明「本机账号 N 个（取订阅期最长的一个）」。

## Token 用量

会话库里 `message_nodes.chat_message` 存整条消息的 JSON，助手消息的 `metadata.metrics` 带着该次回复的用量：

```json
{ "role": "assistant", "metadata": {
    "generation_model": "swe-1-6-slow",
    "created_at": "2026-09-20T13:49:51.721142Z",
    "metrics": { "input_tokens": 21, "output_tokens": 92,
                 "cache_read_tokens": 29504, "cache_creation_tokens": null } } }
```

- 输入与两个缓存桶是并列关系（Anthropic 口径），不能相减。实测见过输入 21、缓存读 29504，相减会变成 0。
- 时间优先用消息自带的 `created_at`（微秒精度）；行上的 `created_at` 只到秒，作后备。没有时间戳的消息跳过，不用文件时间代替。模型名缺失时取 `sessions.model`。

### 兄弟节点重复

`message_nodes` 是一片森林（`node_id` / `parent_node_id`）。同一次回复可能被写成共用父节点的两个兄弟节点，用量和时间戳完全相同：

```
session       node_id  parent  meta_created_at                input_tokens
near-ravioli  26       25      2026-09-20T13:49:51.721142Z    17349
near-ravioli  27       25      2026-09-20T13:49:51.721142Z    17349
```

全部相加会让用量翻倍（实测 34,740，实际 17,370）。因此同一会话内「相同微秒时刻 + 相同用量 + 相同模型」只算一次；没有微秒时刻可比时按节点计，宁可多算也不漏。

### 口径版本

`_DEVIN_COST_VERSION` 同时是扫描缓存版本和账本每天记录的 `_cost_version`。解析口径一变就加 1：账本合并时认新版本而不是取较大值，否则旧版本（例如翻倍那版）留下的高值会一直压住修正后的数字。

## 未实现

Devin 还有 `GET https://app.devin.ai/api/<org>/billing/quota/usage` 这个实时额度接口，但需要从 Chromium 系浏览器的 localStorage（LevelDB）里取 Bearer token，而 Tokei 没有浏览器存储读取能力，所以没做。若以后实现要注意：它返回的是已用百分比（`daily_percentage`），本地缓存里是剩余百分比（`dailyRemainingPercent`），方向相反，别转换两次。
