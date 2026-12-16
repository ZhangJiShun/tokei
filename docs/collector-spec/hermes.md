# Hermes Agent 用量采集规格

`collector/tools/hermes.py` 的依据。口径与旧脚本 `scan_hermes` / `compute()` 里 `hermes_range` 和 `_recalc_costs` 的 hermes 分支一致。

## 1. 位置

- 数据库：`~/.hermes/state.db`（旧布局）和 `~/.hermes/profiles/*/state.db`（每个 profile 一份），没有环境变量。各库各算，不跨库去重。
- 速度日志：`~/.hermes/logs/agent.log` 和 `~/.hermes/profiles/*/logs/agent.log`。

## 2. 数据库

只读打开；没有 `sessions` 表的库不算。各表缺的列用默认值（数字 0、文本空、实际成本 NULL）。

- **会话表** `sessions`：id、`started_at`（秒，大于 1e11 当毫秒）、model、四类 token 和推理、`estimated_cost_usd`、`actual_cost_usd`。
- **明细表**：先读 v22 迁移中断时留下的 `session_model_usage_v21`，再读 `session_model_usage`（v22 多了 `task`，子任务的用量）。按（会话, 模型, 计费 provider, 计费地址, 计费方式, task）去重：同键已有一条且它的 token 合计更多就保留旧的，否则用新的。
- 会话没有主循环明细（task 为空）的，用会话表的汇总当一条主循环记录。
- 成本：`actual_cost_usd` 不是 NULL 就用它（哪怕是 0），否则 `estimated_cost_usd`。一个会话的明细都没成本、会话表有成本时，挂到主循环里与会话同模型的那条（没有就第一条）。
- 归日：会话开始时刻 = 会话表 `started_at`，没有就用该会话明细里最早的 `first_seen` / `last_seen`；拿不到的不算。整个会话的用量都算在开始那天（本地日期）。
- 模型名按价格表身份归并（认不出保留原名，空名只进合计）。
- 会话数：当天开始、且在会话表里的会话个数（整数）；明细里孤立的会话只计 token。
- 中途读错（坏值、坏库）：到出错为止已读到的日子保留，会话数只在整库读完时才填（旧脚本如此）。不是 SQLite 的文件整库不算。

## 3. 速度

agent.log 里每行 `API call #N: model=… out=… latency=…s` 是一个端到端样本（latency 含排队和重试，out 已含推理），按行首日期归日。只进范围的速度汇总，不进逐日。

## 4. 汇总与成本

- 逐日：in/out/cr/cw/reason/cost/sessions(整数)/models；不带 credits、cost_cny 合计。
- 范围：同旧 `hermes_range`：命中率、token、成本、会话数（逐日相加）、模型行（带价）、速度；没有 `cost_cny`、`credits`。
- 范围的模型行：有日志成本的行保留原值（不取整），有价时只填单价；没成本的行按价格表算 in×输入 + (out + reason)×输出 + 缓存读 + 缓存写（取整 6 位）；都没有的单价记 0。同一模型行里部分会话有成本、部分没有时，只用有的那部分成本（旧口径如此，照旧）。
- 缓存：每个库一条（`sqlite_signature` + 价格表指纹，模型名归并依赖价格表）；每个日志一条（修改时间纳秒:大小）。

## 5. 与旧脚本的不同

- 无。日志读失败时旧脚本保留上次缓存的样本，这里直接不算这份日志（只影响速度，且只在读文件出错时）。不做：项目（cwd）、按小时分布、账本。

## 6. 对比结果（2026-12-15）

本机没有 Hermes 数据。脱敏样本 `tests/collector/fixtures/hermes/home`（旧布局只有会话表且缺列、profile 里新旧两张明细表并存的去重两个方向、子任务明细、毫秒开始时间、实际成本 0 优先、会话成本挂到明细、没有开始时间用 first_seen、孤立明细、无价模型、没有模型名、没有 sessions 表的库、不是 SQLite 的坏库、两份 agent.log 含被丢弃的样本）：6 天，完全相同 680，差异 0；热缓存重跑一致。样本内容是虚构的。

## 按项目的用量（project_usage_days）

`--with-days` 的输出里多一个顶层键 `project_usage_days`：`{日期: {项目路径: {tokens, cost, cost_cny, models: {模型原名: token}, sessions: [会话标识]}}}`（形状与用法见 `commands.md` 第 2 节），以 `days` 结尾，不进账本。项目是会话表的 `cwd`（只认绝对路径，没有的不进这张表），一天的用量按会话开始那天计；token 含推理，模型行是归一后的模型名（认不出记 `unknown`），成本取库里记的（实际成本优先）。缓存里每天的项目是新增的（缓存规则版本升到 3）。`days[日期]["hours"]` 本来就有。
