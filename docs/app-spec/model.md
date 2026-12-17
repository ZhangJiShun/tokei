# 用量数据模型：行为规格

`Tokei/Sources/Tokei/Model.swift` 把采集器输出的 JSON（`~/.tokei/last_usage.json`、同步目录里各设备的快照）解成 `UsageSnapshot`，并放着全 App 共用的数字、时间、金额写法（`Fmt`、`nativeMoney`）。

这一层是**数据接口**：字段名、可缺性、默认值、坏数据怎么处理，必须和采集器、旧快照保持一致，旧文件要能照常解开。改字段先改本页，再改采集器和代码。

---

## 1. 解码规则的四种写法

下面各表用这几个记号：

| 记号 | 缺这个键 / 值为 null | 写了但类型不对 |
|---|---|---|
| **必** | 整个对象解码失败 | 失败 |
| **可** | 为空（nil） | 失败 |
| **默 x** | 取默认值 x | 失败 |
| **宽** | 为空 | 当成没写（为空），不影响别的字段 |
| **宽 x** | 取 x | 取 x |

「失败」会一路往上传：哪一层用了「宽」接住，就到那一层为止；否则整份 `UsageSnapshot` 解不开（同步快照这台设备不计入，本机数据保留上一份）。

编码（`JSONEncoder`）输出全部存储字段，空的可选字段不写。App 用排序键编码后的哈希判断「用量变没变」，所以编码结果也要稳定。

## 2. 时间范围与区间表

`TimeSpan`：`yesterday, today, week, last_week, month, year, all`（这个先后顺序就是 `allCases`）。界面可选的是 `displayCases`：今日、昨日、本周、上周、本月、本年。标签：今日 / 昨日 / 本周 / 上周 / 本月 / 本年 / 全部。

每个工具的 `ranges` 是一张区间表，键是上面七个名字：

- 一般工具：`today … year` 六项**必**，`all` **可**；取 `all` 时没有就用 `year`。
- Doubao Work：七项都是**宽**，坏了的那一项当空（0 个会话）。
- Qoder 系、通用 token 类工具有「空表」（六项为零、无 `all`），用于整个工具缺席时。

## 3. 各工具的区间

### Claude（`ClaudeSpan`）
`hit, in, out, cr, cw, cost, models, sessions` **必**；`perf` **可**。token 合计 = in+out+cr+cw。
模型行（`ClaudeModelRow`）：`name, in, out, cr, cw, cost, pin, pout` **必**；`pcr, web_searches, web_fetches` **可**。

### Codex（`CodexSpan`）
`hit, in, cached, out, reason, cost, sessions` **默 0**，`models` **默 []**，`perf` **宽**。token 合计 = in+cached+out；「有用量」= 会话或任一计数 > 0（账本里会话删了 token 还在）。

### Gemini（`GeminiSpan`）
`hit, in, out, cached, thoughts, cost, models, sessions` **必**；`perf` **可**。模型行 `name, in, out, cached, thoughts, cost, pin, pout` **必**，`pcr` **可**。

### Grok（`GrokSpan`）
`tokens, hit, in, out, cr, cw, reason, cost, usage_calls, usage_sessions, sessions` **默 0**，`usage_available` **默 false**，`models` **默 []**，`perf` **宽**；`turns, tools, duration, ctx_used, ctx_window, ctx, errors, cancellations, ttft, response` **可**。

### Qoder CLI / QoderWork / Grok Bot 本机（`QoderSpan`）
`in, out, cr, cw, credits, usage_calls, hit, sessions, calls, sub_agents, turns, duration, ctx, tools, est` **默 0**，`usage_available` **默 false**，`models` **默 []**，`perf` **宽**。

### Qoder Desktop（`QoderIdeSpan`）
`in, out, cached, sessions, sub_agents, calls, messages, ctx, duration` 全部 **默 0**。

### Hermes（`HermesSpan`）
`hit, in, out, cr, cw, reason, cost, sessions, models` **必**；`perf` **可**。

### OpenClaw（`OpenClawSpan`）
`tasks, completed, failed` **必**；`hit, in, out, cr, cw, reason, cost, sessions` **默 0**，`models` **默 []**，`perf` **宽**。

### 通用 token 类（`TokenUsageSpan`）
`tokens, hit, in, out, cr, cw, reason, cost, credits, requests, sessions` **默 0**，`models` **默 []**；`cost_cny, coverage` **可**；`perf` **宽**。token 合计：`tokens` > 0 用它，否则 in+out+cr+cw+reason。

### 通用模型行（`TokenModelRow`）
`name` **必**；`model_id, tokens, cost_cny, pref` **可**；`in, out, cr, cw, reason, cost, credits, pin, pout, pcr` **默 0**。行的身份是 `model_id`，没有就用 `name`。

### Doubao Work（`DoubaoWorkSpan`）
`sessions` **宽 0**（负数按 0），`session_ids` **宽**。会话 ID 必须全是 64 位十六进制才保留，转小写、去重、排序；有一个不合格就整列丢掉（nil = 不知道是哪些会话）。
两台设备合并：两边 ID 列表都「完整」（个数等于会话数，或会话 0 且列表为空）时取并集；否则只能取较大的会话数（云端缓存会重叠，不能相加）。

## 4. 速度（`SpeedReading` / `ModelSpeedReading`）

字段：`tps, n` **必**；`ttft, o, g, tn, th, en, estimated` **可**；`SpeedReading` 另有按模型的 `models` **可**。`SpeedReading` 是不可变的引用类型（一百多处引用，值类型会把 `UsageSnapshot` 撑大），相等 = 总体与按模型都相等。

按模型名找速度：先精确匹配；找不到时只比小写字母和数字（`GLM-5.3` 与 `glm 5.3` 视为同一个）。

两台设备合并（总体和每个模型同一套）：

1. 请求数相加；`en`、`estimated` 只要一边有就相加（缺的当 0），两边都没有仍为空。
2. 速度：两边都有 `o`、`g` 且秒数合计 > 0 时，速度 = 输出合计 ÷ 秒数合计，保留 1 位小数，`o`、`g` 记合计；否则按请求数加权两边速度（1 位小数）；请求数合计为 0 时速度为 0。
3. 首字延迟：两边都有直方图 `th` 时合并直方图（同桶相加），`tn` = 合计，`ttft` = 合并后中位数；否则按样本数加权两边的中位数，保留 2 位小数，样本数 = `tn`，没有 `tn` 时有 `ttft` 就用请求数、没有就是 0；两边样本数都为 0 时首字延迟为空。
4. 只有一边有数据时直接用那一边；模型表取并集，同名模型按上面合并，合并后为空表记为空。

直方图中位数（与采集器同一套分桶）：第 0 桶 [0, 0.05)，第 k 桶 [0.05×1.05^(k−1), 0.05×1.05^k)。忽略非整数桶名和计数 ≤ 0 的桶，按桶号排序，取第 ⌊(N+1)/2⌋ 和 ⌊(N+2)/2⌋ 个样本的位置在桶内线性插值（第 i 个样本在桶内的位置为 (i−0.5)/桶内个数），两者平均，保留 2 位小数；没有样本为空。

## 5. 各工具的整体

| 类型 | 字段规则 |
|---|---|
| `ClaudeReport` | `ranges, session_name, session_total` **必**；`q5, q5_reset, q7, q7_reset, qf, qf_reset, q_updated, q5_stale, q7_stale, qf_stale, subscription_until, subscription_source, billing_type, billing_interval, subscription_created_at, subscription_details_url, accounts` **可** |
| `ClaudeAccountReport` | `org, number, live` **必**；额度、订阅同上各项与 `email, plan` **可**。身份 = `org`。排序：正在登录的在前，其余按编号 |
| `CodexReport` | `ranges` **必**；`reserve_ranges, reserve_quota, p5, pw, r5, rw, q_updated, p5_stale, pw_stale, plan, account, reset_cards, auth_expired` **可**。「有额度数据」= p5、pw、reserve_quota 之一有值或重置卡张数 > 0 |
| `CodexLoginInfo` | `email, subscription_until` **可** |
| `CodexResetCardSet` | `count, expires` **必**，`updated` **可** |
| `CodexReserveReading` | `used_percent, resets_at, window_minutes, plan, updated, stale` **可** |
| `GeminiReport`、`HermesReport`、`OpenClawReport`、`TokenUsageReport` | `ranges` **必** |
| `GrokReport` | `ranges` **必**；`products` **默 []**；`model, pct, reset, plan, window, source, q_updated, stale, auth_expired` **可**。产品行：`name` **必**，`pct` **可** |
| `QoderReport`、`QoderIdeReport` | `ranges` **必**，`model` **可** |
| `KimiCodeReport` | `ranges` **必**；`p5, pw, r5, rw, q_updated, p5_stale, pw_stale, plan` **可**。有额度 = p5 或 pw 有值；有过期读数 = 任一 stale 为真 |
| `OpenCodeReport` | `ranges` **必**。`quota` 是对象且含 `available` 或 `status` 键时按 `ProviderQuotaReport` 解（解不开则整个 OpenCode 失败）；空对象、缺失或不是对象 = 没开额度查询（nil） |
| `GrokBotReport` | `ranges`（Qoder 区间）**宽 空表**，`quota` **宽 空额度** |
| `DevinReport`（MiniMax 同形） | `ranges`（通用区间）**宽 空表**，`quota` **宽 空额度**；两半互不兜底 |
| `DoubaoWorkReport` | `ranges` **宽 空表**，`source, updated, quota` **宽** |

## 6. 额度类

### 通用额度（`ProviderQuotaReport`，Antigravity、Cursor、Zed、sub2api、z.ai 及多个工具的 `quota`）
全部字段**宽**：`available` 默 false，`stale` 默 false，`windows`、`details` 默 []（数组里任何一项坏了，整列为空），`status, plan, account, usage, usage_fetch, source, updated` 为空。

- 窗口（`ProviderQuotaSlot`）：`id` **默 ""**，`title` **默 id**（这两项类型不对会让整列窗口失效）；`used_pct, reset, window_minutes, detail, cadence, group, scope, updated, stale` **宽**；`usage_known` **宽 true**。
- 明细（`ProviderQuotaNote`）：`label, value` **默 ""**，`secondary` **宽**。
- `usage_fetch`（`GrokBotFetchProgress`）：`status` **必**，`reported_events, received_events, latest_day, latest_usage, complete_from_day` **可**。
- 窗口过期 = 整体过期或窗口自己标了过期；窗口更新时间 = 窗口自己的（取整）否则整体的。
- 可记入额度历史的读数：整体可用且未过期；窗口 id 非空、用量已知、未过期、已用百分比是 0–100 的有限数、重置时间（若有）晚于现在。记为「剩余 = 100 − 已用」。

### QwenWork（`QwenWorkQuotaReport`）
全部**宽**：`available, exceeded, is_team, stale` 默 false，`segments` 默 []，`remaining, remaining_pct, expires_at, plan_expiration, shared, source, updated` 为空。分段：`id, kind` **默 ""**，其余（`total, used, remaining, percentage_used, unit, renews_at, expires_at`）**宽**。共享包：`total, used, remaining, percentage_used, unit, expires_at` **宽**；共享包单独显示，不加进个人余额。总量为 0 不代表用完（有的套餐只给剩余点数）。

### 豆包额度（`DoubaoQuotaSnapshot`）
`version, status` **必**，`updated, balance` **可**，`windows` **默 []**。解开后再校验，不合格整份额度失败（`DoubaoWorkReport` 里当没有额度）：`version` = 1；`status` ∈ connected / login_required / unavailable；窗口 ≤ 2 个、各自合格、类型不重复；额度包合格；已连接时必须有窗口或额度包，且 `updated` > 0。

- 窗口（全部**必**：`window_type, used_percent, start_time_ms, end_time_ms, less_than_one_percent`）合格：类型 1 或 2；已用是 0–100 的有限数；起止毫秒 ≥ 0，止 ≤ 32503680000000，止为 0 或 ≥ 起。类型 1 = 「5h」，2 = 「周」（id `5h` / `week`）；剩余 = 100 − 已用；重置时刻 = 止（秒），止为 0 则没有；已到重置时刻就不再显示。
- 额度包（`balance`）：`total` **可**，`summaries, items, has_more` **必**。合格：total 为空或非负有限数；汇总 ≤ 8 条、包 ≤ 20 个、各包合格、汇总剩余非负有限；total 与包至少有一样。汇总行 `category, remaining` **必**。包 `name, category, end_time_ms, time_type` **必**，`used, total, used_percent` **可**；合格：名字 ≤ 40 字、止时刻同窗口范围、用量与总量为空或非负有限、百分比为空或 0–100。
  - 包的剩余：有总量和已用 = max(0, 总量−已用)；只有百分比 = 总量×(100−百分比)/100；没有总量为空。剩余比例：总量 > 0 时 = 剩余÷总量（夹在 0–100），否则 100−百分比。名字为空时按类别叫「套餐 / 创作包 / 赠送」，都不是叫「额度包」。
  - 可用合计：有 `total` 用它，否则各包剩余相加（一个都算不出为空）。剩余比例 = 可用 ÷（可用 + 各包已用），发放为 0 时为空。
  - 包按到期先后排，没有到期时间的放最后，同时刻保持原顺序。只列前 N 包时，剩下的合计 = 可用 − 列出的剩余；只有确实还有没列出的（超过 N 包或 `has_more`）且剩下 ≥ 1 才显示。
  - 汇总文字：「套餐 7,200 · 赠送 7,243」，只列认识的类别，剩余四舍五入千分位。
- 读数新鲜 = 已连接且 `updated` 在现在之前 30 分钟到之后 5 分钟之间。摘要（只在新鲜时有）：只有额度包时「可用额度 18,900」；否则按类型排列未到重置的窗口，「5h 剩余 87.5% · 周 已用 <1%」（<1% 的写「已用 <1%」，剩余用 `%g`）。
- 有活动 = 任一范围会话 > 0，或有额度窗口，或有额度包。来源说明：有额度时「账号额度来自豆包官网；会话数来自本机缓存，未提供 Token 用量」，否则「仅统计已缓存的 Agent 会话，未提供 Token 用量」。活动名：累计范围叫「累计会话」，其余「<范围> 新建会话」。

## 7. `UsageSnapshot`（整份）

| 键 → 属性 | 规则 |
|---|---|
| `quota_identity` → `quotaIdentity` | **宽 [:]**（各额度来源的账户指纹） |
| `claude, codex, gemini, grok, hermes, openclaw, opencode` | **必** |
| `grok_bot` → `grokBot` | **默 空** |
| `zcode, mimocode, pi, prime_agent, workbuddy, workbuddy_ai, codebuddy, deepseek_harness, qwencode, musecode, cmdcode, copilot` | **默 空通用表** |
| `kimicode` | **默 空表、无额度** |
| `antigravity, cursor, zed, sub2api, zai` | **默 空额度**（里面各字段本身是宽的） |
| `doubaowork` → `doubaoWork` | **宽 空** |
| `qoderwork, qodercli, qodercli_cn`（`qodercliCN`） | **宽 空 Qoder 表**；QoderWork 只读自己的键，不拿 `qoder` 兜底 |
| `qoder` | **宽 空 Qoder Desktop 表** |
| `qwenwork` | **宽 空** |
| `devin, minimax` | **宽 空** |

实现约束（性能，不是接口）：

- 三十多个工具字段放在写时复制的堆存储里，`UsageSnapshot` 本身只有一排引用；值语义不变。全部内联会超过 30 KB，复制和临时值会撑爆 512 KB 的后台线程栈。
- 解码只走 `Usage.decode(from:)`：在 16 MB 栈的专用线程上做，调用方等它结束。别处不能直接 `JSONDecoder().decode(Usage.self…)`（有守卫测试）。

## 8. 共用写法（`Fmt`）

| 函数 | 写法 |
|---|---|
| `human(n)` | 中文：≥ 999,950,000,000 写「x.x万亿」，≥ 99,995,000「x.x亿」，≥ 9,995「x.x万」，否则整数。其他语言：同阈值「x.xT」，≥ 999,950,000「x.xB」，≥ 999,500「x.xM」，≥ 1,000「xK」（整数），否则整数。临界值直接进位到高一档 |
| `grouped(n)` | 千分位，分隔符固定逗号 |
| `credits(x)` | 整数就写整数；否则两位小数去掉末尾 0 和小数点 |
| `reset(e)` / `localTime(e)` | `MM-dd HH:mm`；空写「?」 |
| `resetOrTodayTime(e)` | 今天写 `HH:mm`，否则同 `reset`；空写「?」 |
| `day(e)` | `MM-dd`；空写「?」 |
| `span(minutes:)` | 负数按 0，四舍五入到分钟；≥ 1 天「5d18h」（按小时四舍五入），≥ 1 小时「2h05m」，否则「32m」 |
| `remaining(e)` | 已过「已到期」，否则 span（至少 1 分钟） |
| `countdown(e)` | 空「—」，已过「即将重置」，否则 span（至少 1 分钟） |
| `tps(x, estimated:)` | ≥ 10 取整，否则 1 位小数，后缀 ` tok/s`；估算的前面加「≈ 」 |
| `seconds(x)` | ≥ 10 取整，否则 1 位小数，后缀 `s` |
| `duration(ms)` | ≥ 1 小时「1h5m」，≥ 1 分钟「3m7s」，否则「12s」 |
| `price(x)` | `%g` |
| `weekdayLabels` | 中文「一…日」；其他语言用系统缩写（周一起），取不到用 Mon…Sun |
| `relativeDate(iso)` | 解不开原样返回；今天 / 昨天 / N天前（≤7）/ N周前（≤30）/ N月前 |
| `localTimeZoneCaption()` | 「本地 · <时区短名>」 |

日期格式器按「格式 + 时区 + 语言环境」缓存，切时区、切语言照样跟着变；缓存和千分位格式器共用一把锁。

金额（`nativeMoneyParts` / `nativeMoney`）：不换汇、不混加。有美元或两样都没有时，主 = 美元，次 = 「+ ¥x」（有人民币才有）；只有人民币时主 = 人民币。0 < 金额 < 0.005 写「<$0.01」，其余两位小数。`nativeMoney` = 主 + 空格 + 次。
