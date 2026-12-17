# Grok Build 用量采集规格

`collector/tools/grok.py` 的依据。口径与旧脚本 `scan_grok` 一致。根目录 `$GROK_HOME`，默认 `~/.grok`。

## 1. 会话指标（sessions/<项目>/<会话>/）

- `summary.json`：`updated_at`（没有用 `created_at`）定日期（本地时区），`info.id` 是会话 ID（没有用文件路径），`current_model_id` 是模型。读不了或没时间 → 不算这个会话。
- `signals.json`：`turnCount`、`toolCallCount`、`sessionDurationSeconds`、`contextTokensUsed`、`contextWindowTokens`、`errorCount`、`toolFailureCount`、`cancellationCount`、`avgTimeToFirstTokenMs`、`avgResponseTimeMs`、`latencySampleCount`。
- 兜底：`updates.jsonl` 里 `params._meta.totalTokens` 的最大值当上下文占用；`events.jsonl` 数 `turn_started`（轮数）、`tool_completed`（工具数、`outcome` 非 success 计错误）、`turn_ended`（cancelled / error）。
- 错误数 = max(signals 错误 + 工具失败, 轮错误, 工具错误)；取消 = max(signals, 事件)。延迟按 平均值 × 样本数 累加，展示时再除。
- 项目：上级目录 `.cwd` 的内容，否则目录名 URL 解码；不是绝对路径就留空。
- 同一会话 ID 多份 summary：取修改时间最新的。整体“当前模型”取修改时间最新的会话的模型。

## 2. 统一日志 logs/unified.jsonl

- 推理记录：`msg == "shell.turn.inference_done"`，`ctx` 至少有一个 token 字段，`sid` 非空、`ts` 可解析。`prompt_tokens`（含缓存）、`cached_prompt_tokens`、`completion_tokens`（含推理）、`reasoning_tokens`，缓存截到不超过提示、推理截到不超过输出。ID = `sid:ts:loop_index:attempts:四个数`，重复 ID 只算一次。`model_elapsed_ms > 0` → 生成秒数（端到端，含首字等待）。
- 逐轮计时：按 `sid:pid` 收 `turn.phase_transition`（from、to、phase_elapsed_ms，相同的相邻重复去掉），遇到 `turn.complete` 结算：要求 `ok == true`、0 < `elapsed_ms` ≤ 上限、没被取消/移出队列；从轮起点（完成时刻 − elapsed）逐个切换检查“与上一时刻的间隔 ≈ 阶段时长”（容差 0.2 秒）、生成阶段（thinking/responding）前后衔接，任一不符整轮作废。生成秒数 = 生成阶段时长之和，调用次数 = waiting_model → 生成阶段 的次数。
- 增量读：只读到最后一个完整行；同一文件（设备号+inode）且上次结尾指纹不变就续读（沿用 Codex 的 `_complete_offset`、`_guard`）。日志轮转后已结算的计时保留（它们的轮次可能还在 usage.json 里）；超过上限时长没收尾的轮次丢掉。

## 3. 逐轮用量 usage.json（新版本）

位置：`sessions/*/*/usage.json`、`agent-host/sessions/*/usage.json`、`agent-host-daemon/sessions/*/usage.json`。项目取同目录 `meta.json` 的第一个绝对路径 `workspacePaths`。

- 每轮：`endedAt` 可解析、输入 + 输出 > 0 才算。`inputTokens`（含缓存读写）、`outputTokens`（含推理）、`cachedReadTokens`、`cacheCreationTokens`、`reasoningTokens`、`modelCalls`、`costUsdTicks`（1e-10 美元）。
- 分模型：`modelUsage` 只有一个模型且数字与整轮相同 → 用整轮的数（成本更全）；分模型加起来对不上整轮（token 或 ticks）→ 整轮记一行，模型取 `primaryModelId`（多模型时记 `unknown`）。
- 同一会话 ID 多份：按（最后一轮时间，轮数，有无项目，修改时间）取最大。

**与推理日志合并**：同一会话按时间切轮，某轮（上一轮结束后到本轮结束）内的推理记录若已覆盖这一轮（调用次数够，或 token 不少于本轮），用推理记录；否则用 usage.json 这一轮并替换掉那几条推理记录。单模型的轮次若在结束后 2 秒内恰好对上一条完整计时、且起止和调用数吻合，附推算的生成秒数（标“估算”，不含首字等待）。没有会话目录指标的会话，轮数从这里补 1。

## 4. 成本与汇总

- 成本：记录带 ticks 就用 ticks ÷ 1e10；否则按价格表（无价模型记 0）：in×输入 + cr×缓存读 + cw×缓存写 + (out + reason)×输出；单次调用提示（输入 + 缓存读 + 缓存写）≥ 20 万 token 时整次 ×2，只对官方价格页列出该档位的型号生效：grok-4.7、4.6、4.5、4.3，以及 grok-4.20 的 0309-reasoning、0309-non-reasoning、multi-agent-0309（见 `price_data.GROK_LONG_PROMPT_TIERS`，依据 docs.grok.com/developers/pricing）。
- 记录模型：记录自己的 → 会话指标的模型 → 当前模型 → `grok`。
- 逐日：token、成本、按模型分行、速度样本（样本数 = 调用次数）、tokens、calls、turns；逐日数据不含会话集合（与旧脚本一致）。
- 范围：会话 = 指标会话 ∪ 有用量的会话；`usage_available` = 有 token 或有调用；没有用量时 `tokens` 显示上下文占用。上下文% = 占用 ÷ 窗口。最后按模型行重算成本，但保留日志自带的成本（旧 `_recalc_costs` 的 keep_logged：按请求翻倍的计价汇总后算不回来）。

## 5. 与旧脚本的不同

- 无（逐字段零差异）。不做：项目、按小时分布、账本。

## 6. 对比结果（2026-12-15）

- 本机真实数据：26 天，完全相同 826，差异 0。
- 脱敏样本 `tests/collector/fixtures/grok/home`（覆盖估算计时、长提示翻倍、多模型拆分、unknown 行、agent-host 会话）：3 天，完全相同 622，差异 0。热缓存重跑与冷启动一致。

## 按项目的用量（project_usage_days）

`--with-days` 的输出里多一个顶层键 `project_usage_days`：`{日期: {项目路径: {tokens, cost, cost_cny, models: {模型原名: token}, sessions: [会话标识]}}}`（形状与用法见 `commands.md` 第 2 节），以 `days` 结尾，不进账本。用量记录按所属项目分桶（记录自带的项目，没有就用会话的项目；没有项目的不进这张表）；有项目的会话在摘要所在那天也留一笔空记录（token 0、只有会话标识），当天没用量的会话照样算在项目里；会话标识输出成列表。`days[日期]["hours"]` 本来就有。
