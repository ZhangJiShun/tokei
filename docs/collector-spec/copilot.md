# GitHub Copilot CLI 用量采集规格

`collector/tools/copilot.py` 的依据。口径与旧脚本 `scan_copilot` 一致：只统计**输出 token（含推理）和高级请求次数**；输入、缓存口径不明（会话汇总与逐次记录对不上），只记原数（`_reported_*`）不进统计，不估成本。

## 1. 位置

根目录：`$TOKEI_COPILOT_DIR` 或 `~/.copilot`，另加 `$TOKEI_COPILOT_CLI_DIR`、`$COPILOT_HOME`、`$GITHUB_COPILOT_HOME`、`$TOKEI_COPILOT_HOME`（按真实路径去重）。递归找 `*.jsonl`、`*.db`、`*.sqlite`。

## 2. 数据库

`assistant_usage_events` 表（左连 `sessions` 取 cwd）：`session_id`、`model`、四类 token、`reasoning_tokens`、`created_at`（ISO 或秒/毫秒/微秒）。输出 = output − reasoning（reasoning 截到不超过 output）。读到一半出错就停在那里。签名含 WAL。

## 3. 事件日志（主要是 session-state/<会话>/events.jsonl）

- 会话 ID：行里的 `sessionId`/`session_id`（或 `data` 里的），否则 `events.jsonl` 的上级目录名，其余文件用文件名。项目：`cwd`/`project`/`workspace`/`gitRoot`/`context.cwd|gitRoot`。
- `session.start`：会话开始时刻。
- `session.shutdown`：`data.modelMetrics[模型].usage` 有合法 `outputTokens` → 权威汇总；`totalPremiumRequests` 记为高级请求（credits）。记在会话开始那天（没有开始时刻用 `sessionStartTime`，再没有用当天）。
- 其他带用量的行（`usage` 在顶层或 `data` 里，或 token 字段直接写在行上；老格式各项在 `usage.input` 里），且有时间 → 逐次记录。字段别名：inputTokens/input_tokens/prompt_tokens/input 等。
- 有权威汇总的会话只用汇总。

## 4. 跨文件去重

1. 数据库里出现的会话，日志里的记录全部不算。
2. 每个会话：有汇总就只留汇总记录。有 ID 的按（类型，ID）去重；没 ID 有时间的按（类型，时间，项目，用量）作键——同一文件里的重复照算，跨文件的相同记录只算一次（取各文件出现次数的最大值）；既没 ID 也没时间的分不清，整体取记录最多（再比 token、路径）的那个文件。

## 5. 汇总

逐日：输出、推理、高级请求、按模型分行、会话集合。范围：`coverage: "output_only"`，in/cr/cw/hit/cost/cost_cny 恒为 0；模型行不带价。

## 6. 与旧脚本的不同

- 无。不做：项目、按小时分布、账本；Windows/Linux 的 `APPDATA` 等路径不找（本 App 只跑 macOS）。

## 7. 对比结果（2026-12-15）

- 脱敏样本 `tests/collector/fixtures/copilot/home`（汇总与逐次记录、备份镜像、数据库优先、坏库）：4 天，完全相同 339，差异 0。
- 本机没有 Copilot 会话：空结果 83 相同，差异 0。

## 按项目的用量（project_usage_days）

`--with-days` 的输出里多一个顶层键 `project_usage_days`：`{日期: {项目路径: {tokens, cost, cost_cny, models: {模型原名: token}, sessions: [会话标识]}}}`（形状与用法见 `commands.md` 第 2 节），以 `days` 结尾，不进账本。只有输出和推理 token 计入（与其他统计口径一致）；项目来自日志里的 `cwd` / `project` / `workspace` / `gitRoot` 或数据库会话表的 `cwd`，没有项目的用量不进这张表；成本一律 0，模型行是原模型名。缓存里每天的项目现在带用量（缓存规则版本升到 3）。没有逐小时数据，不出 `hours`。
