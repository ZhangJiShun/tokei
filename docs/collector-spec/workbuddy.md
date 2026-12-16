# WorkBuddy / WorkBuddy 国际版 / CodeBuddy 用量采集规格

`collector/tools/workbuddy.py` 的依据（`scan`、`scan_ai`、`scan_codebuddy`）。三个工具会话文件格式相同，各读各的目录、各自统计。口径与旧脚本 `scan_workbuddy` / `scan_workbuddy_ai` / `scan_codebuddy` 加上 `compute()` 里 `token_usage_range` 和 `_recalc_costs` 的结果一致。

## 1. 位置

| 工具 | 会话目录 | 运行日志 |
|---|---|---|
| workbuddy | `~/.workbuddy/projects/**/*.jsonl` | `~/.workbuddy/logs/**/*.log` |
| workbuddy_ai（国际版） | `~/.workbuddy-ai/projects/**/*.jsonl` | `~/.workbuddy-ai/logs/**/*.log` |
| codebuddy | `$TOKEI_CODEBUDDY_DIR`，否则 `~/.codebuddy/projects`，下面 `**/*.jsonl` | 会话目录的上一级 `logs/**/*.log` |

`**` 递归，跳过以点开头的文件和目录（glob 默认行为）。WorkBuddy 两版没有换目录的环境变量。

## 2. 记录

每行一个 JSON 对象。只解析含 `"usage"`、`"rawUsage"`、`"cwd"` 字样的行；解析不了、不是对象的行跳过。

**用量来源**：同一次调用的用量可能写在三处——`message.usage`、`providerData.usage`（`providerData` 也可能在 `message` 里）、`providerData.rawUsage`，只取非空对象：

- 输入、输出：按上面顺序取第一处“输入 + 输出 > 0”的。输入键 `input_tokens / inputTokens / input / prompt_tokens`，输出键 `output_tokens / outputTokens / output / completion_tokens`（每处取第一个能读成整数的键，小数截断，负数当 0，布尔跳过）。
- 点数：三处 `credit / credits` 的最大值。三处都没有输入输出、但点数 > 0 的记录按 0 token 带点数记；连点数都没有的跳过。
- 缓存读：三处里下列各值的最大值——`cache_read_input_tokens / cacheReadInputTokens / cache_read / cacheRead / cached_tokens / cachedTokens`、`prompt_cache_hit_tokens`、`inputTokensDetails / input_tokens_details / prompt_tokens_details` 里 `cached_tokens` 之和（对象或对象数组）。
- 缓存写：三处 `cache_creation_input_tokens / cacheCreationInputTokens / cache_write_input_tokens / cacheWriteInputTokens / prompt_cache_write_tokens / cache_write / cacheWrite` 的最大值。
- 输入是否含缓存：任何一处 `total_tokens / totalTokens / total` 等于“选中的输入 + 输出”时，输入含缓存：缓存读不超过输入、缓存写不超过剩余，新输入 = 输入 − 缓存读 − 缓存写。否则输入原样当新输入（Anthropic 写法）。
- 推理 token 已含在输出里，不另计（reason 恒 0）。

**时间**：`timestamp`（没有就 `message.timestamp`）。数字大于 1e10 按毫秒，否则按秒；字符串按 ISO（`Z` 为 UTC）。没有或解析不了的记录跳过。日期按本地时区。

**模型**：WorkBuddy 两版 `providerData.requestModelName` → `requestModelId` → `providerData.model` → `message.model` → `model` → `unknown`；CodeBuddy 先取 `requestModelId` 再取 `requestModelName`（型号 ID 才能精确对上价格）。

**会话**：记录的 `sessionId`；没有就用本文件之前出现过的 `sessionId`，再没有用文件名（不含扩展名）。

## 3. 去重

同一次调用会被写进多个文件（会话分叉、重放）。去重键：

- CodeBuddy 且有 `providerData.messageId`：只按请求 ID（跨会话也算同一次）；
- 否则有请求 ID（`providerData.messageId`）或记录 ID（`id`）：（会话, 请求或记录 ID, 原始 `timestamp` 文本）；
- 都没有：（文件, 行号, 原始时间）。

所有文件的记录按（时刻, 文件路径）排序后逐条过，同一个键留 token 合计较大的一条，相同再比点数，完全相同留先出现的。最后按（时刻, 文件路径）顺序累加。

## 4. 汇总

- 逐日：四类 token、点数、按模型（原始模型名）分行、美元成本。成本 = 新输入×输入价 + 输出×输出价 + 缓存读×缓存读价 + 缓存写×缓存写价；WorkBuddy 两版按价格表查价（含家族、上一版本沿用），查不到记 0（不按 Opus 兜底估）；CodeBuddy 只认身份本身就在价格表里的型号，否则 0。
- 速度：运行日志里 `First meaningful token received: … requestId=<id>, ttft=<N>ms` 和 `Stream completed: … requestId=<id>, … elapsed=<N>ms` 两行都有的请求，生成时长 = elapsed − ttft、首字 = ttft；`requestId` 只认十六进制，对应记录的 `providerData.messageId`。日志里没有的请求退回端到端：会话里上一条用户消息（`type=message` 且 `role=user`）或工具结果（`type=function_call_result`）的时刻到这次调用的时刻，一个触发点只用一次。不含这几个关键字的行用正则从前 600 个字符里找触发点和 `timestamp`。多份日志同一请求 ID，按路径排序后面的为准。
- 范围：各天并入七个范围，会话数是范围内各天会话的并集。模型行用共用的 `token_range`，再按价格表重算成本和单价：WorkBuddy 两版同 `reprice_rows`（查不到价保留逐条算出的成本，即 0），CodeBuddy 查不到精确价的行成本、单价都记 0，`pref` 只在借用别的型号价时写。
- 缓存：每个工具一份，按文件（修改时间纳秒:大小）存逐条记录（不含成本，成本在汇总时按本次价格表算，所以价格变了不用作废缓存）；运行日志按文件存“请求 ID → 两个时长”。

## 5. 与旧脚本的不同

- 会话文件里某行是合法 JSON 但不是对象（数组、数字）且带关键字时，旧脚本会抛异常、整个工具这次出错；新采集器跳过这一行。正常数据不会出现，对比不受影响。
- 多份运行日志里同一请求 ID 的耗时冲突时，旧脚本取决于集合遍历顺序（不确定），新采集器按路径排序后者为准。
- 不做：项目名（`cwd`）、按小时分布、账本合并；旧脚本的 `_UNPRICED_COST_TOOLS` 账本迁移（`_prepare_unpriced_cost_ledger` 把账本里旧的 Opus 兜底成本按现价重算）属于账本，第 5 批处理——新采集器的成本口径已经是迁移后的口径。
- 会话文件或日志这一轮读不了时沿用上次读好的结果（与旧脚本热启动相同），下一轮再试；嵌套极深、解析器递归超限的行只跳过这一行。

## 6. 对比结果（2026-12-15）

- 本机真实数据：workbuddy（`~/.workbuddy/projects` 159 个会话文件，含运行日志）38 天，完全相同 1841，差异 0；workbuddy_ai、codebuddy 本机没有数据（空结果各 91 相同）。三者热缓存重跑与冷启动完全一致。
- 脱敏样本 `tests/collector/fixtures/workbuddy/home`（一个 HOME 里同时放三个工具）：workbuddy 5 天，完全相同 604；workbuddy_ai 2 天，完全相同 317；codebuddy 2 天，完全相同 328；差异均为 0，热缓存一致。覆盖：输入含缓存（OpenAI 写法 + 归一化写法）与不含缓存（Anthropic 写法）、只有点数的记录、坏行、没时间、全 0、秒级与 ISO 时间、无任何 ID 的记录、会话分叉的重复（相同 / 更大）、运行日志耗时（两行齐全 / 只有首字）、端到端回退、无公开价模型、CodeBuddy 跨会话同一请求 ID、型号 ID 优先、非精确价记 0。样本按真实格式构造，内容、路径、ID 是虚构的。

## 按项目的用量（project_usage_days）

`--with-days` 的输出里多一个顶层键 `project_usage_days`：`{日期: {项目路径: {tokens, cost, cost_cny, models: {模型原名: token}, sessions: [会话标识]}}}`（形状与用法见 `commands.md` 第 2 节），以 `days` 结尾，不进账本。没有工作目录的记录记在 `""` 下；一个会话文件一个项目（记录里的 `cwd`），会话标识是记录里的会话 ID（没有就用文件的会话）；token 不含点数，成本是按价格表估的（CodeBuddy 只认精确型号），模型行是记录里的原模型名。workbuddy、workbuddy_ai、codebuddy 同一个扫描、各出各的。每天的 `hours`（逐记录按小时累加 token）只补在对外输出的逐日表里，账本拿到的逐日记录不变（小时分布本来就在各会话的来源快照里）。
