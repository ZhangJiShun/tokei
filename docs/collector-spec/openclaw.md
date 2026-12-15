# OpenClaw 用量采集规格

`collector/tools/openclaw.py` 的依据。口径与旧脚本 `scan_openclaw` 一致。成本以日志为准，日志没有时按价格表估（不经过 `_recalc_costs` 重算）。

## 1. 位置

状态目录：`$OPENCLAW_STATE_DIR`，否则 `~/.openclaw`。

- 库的候选：`$TOKEI_OPENCLAW_DB`（可多个，系统路径分隔符隔开）、`state/openclaw.sqlite`（全局库）、`tasks/runs.sqlite`（任务库），按真实路径去重，只留存在的文件。
- 任务库：候选里第一个有 `task_runs` 表且带 `status`、`created_at` 列的库。
- 代理库：候选里第一个有 `agent_databases(path)` 表的库是登记表。每行 `path` 去掉首尾空白、展开 `~` 和环境变量；相对路径相对“`agents` 目录真实路径的上一级”；换成真实路径后去重。空白行跳过。
- 旧版会话：`agents/*/sessions/*.jsonl`，不含 `*.trajectory.jsonl`（轨迹日志）。

所有库只读打开（`PRAGMA query_only=ON`）。

## 2. 记录

**任务数**：`task_runs` 中 `created_at > 0`（毫秒）的行，按 SQLite `localtime` 换成本地日期；每行算一个任务，`lower(status)` 为 completed / succeeded / success 算成功，failed / error 算失败，其余只算总数。

**代理库**：`transcript_events` 必须有 `session_id`、`seq`、`created_at`，且至少有 `event_json`、`event_zstd` 之一，否则整库跳过；按 `session_id, seq` 读。正文两种互斥存储：`event_json` 不为空就用它（文本或 BLOB 都按 JSON 解析），否则解压 `event_zstd`。解压要求以 zstd 帧头开头、窗口不超过 2^22、解出不超过 4 MiB、恰好一个完整帧，不满足跳过该行。解码器只用标准库 `compression.zstd`（Python 3.14+），其次第三方 `zstandard`；都没有时压缩事件读不了（与旧脚本相同，不调 `zstd` 命令行）。`session_windows(session_id, model)` 给出会话的默认模型。

**旧版 JSONL**：只解析含 `"usage"` 或 `"type"` 的行。`type == "session"` 且 `id` 是非空字符串时，整个文件的会话 ID 取它（以最后一个为准），否则用文件名去掉 `.jsonl`。

**一条用量**（两种来源同一规则）：事件里 `message.role == "assistant"` 且 `message.usage` 是对象。

- 时间：事件 `timestamp`（落盘时刻）→ 库里的 `created_at` → `message.timestamp`（开始请求时刻），数字大于 1e10 当毫秒；都没有跳过。
- token：`input`、`output`、`cacheRead`、`cacheWrite`、`reasoningTokens`，负数和坏值算 0。`reasoningTokens` 已含在 `output` 里，只单列、不进合计。
- 模型：`message.responseModel` → `message.model` → 会话窗口的模型，取第一个非空白的；能在价格表里认出身份就用身份 ID，否则原样，都没有记 `unknown`。
- 成本：`usage.cost` 是对象时取 `total`（负数和坏值当 0），不大于 0 时取 `input + output + cacheRead + cacheWrite` 分项之和；是数字时直接用。仍不大于 0、且模型 ID 正好在价格表里时，按 `in/out/cache_read/cache_write` 单价估。
- 计时：事件 `timestamp`（ISO）减 `message.timestamp`，在 (0.2, 1800] 秒内时作为一条速度样本（不含首字延迟）。

## 3. 去重与选副本

- 同一库的同一会话内、同一个 JSONL 文件内：事件 `id`（非空字符串）相同只算一次；没有 `id` 时，文本正文按原文、压缩正文按规范化后的 JSON（键排序、紧凑）判重。
- 同一个会话 ID 可能在多个代理库和 JSONL 里各有一份：每份算（四类 token 合计，用量事件数，是否来自库）三元组，取最大的那份；完全相同取先出现的（库按登记顺序、再按 JSONL 路径排序）。

## 4. 汇总

- 逐日：被选中的副本按天合并（四类 token、reason、成本、模型行、速度）；当天有用量的会话进当天会话集合。
- 范围：七个范围的 token、成本、命中率、会话数、模型行（同 `token_range` 的归并、排序与单价）、速度，加 `tasks / completed / failed`；没有 `cost_cny`、`credits`，模型行这两项是整数 0（与旧脚本一致）。
- 缓存（ToolCache，按条目）：任务库按库文件和 `-wal` 的签名；代理库按库签名 + 是否有 zstd 解码器 + 价格指纹；JSONL 按修改时间纳秒、大小 + 价格指纹。重读失败（库被锁）时沿用旧条目；登记表一时读不了时，已缓存的代理库照用。

## 5. 与旧脚本的不同

- 旧版 JSONL 里解析出的不是 JSON 对象的行（如 `["type"]`），旧脚本会抛异常、整个 OpenClaw 记为出错；新采集器跳过这一行。样本里不放这种行（放了对比会报旧脚本出错）。
- `OPENCLAW_STATE_DIR` 设成空字符串时旧脚本会把当前工作目录当状态目录；新采集器当作没设。
- 不做：项目、按小时分布、账本。

## 6. 对比结果（2026-12-15）

本机没有 OpenClaw 用量数据（`~/.openclaw` 只有无关目录）：空结果完全相同 96，差异 0，热缓存一致。

脱敏样本 `tests/collector/fixtures/openclaw/home`（由同目录 `make_home.py` 生成，需 Python 3.14+ 造 zstd 正文）：任务库（大小写、空状态、created_at=0）、登记表（相对路径、`~` 路径、重复、不存在、没有 transcript_events 的坏库、空白行）、`event_json` 与 `event_zstd` 两种正文（按 id 去重、无 id 文本按原文去重、无 id 压缩按规范化 JSON 去重、截断的压缩块、坏 JSON、两列都空）、缺事件时间用 created_at、会话窗口模型、日志成本 / 分项成本 / 按价估 / 没有价、旧结构只有 event_json 的库、JSONL（session 行定会话 ID、重复行、坏行、文件名当会话 ID、只有 message.timestamp）、跨来源选副本（JSONL 更多时取 JSONL、一样多时取库）、被忽略的轨迹日志。8 天，完全相同 815，差异 0；热缓存重跑一致。系统 Python 3.9 没有 zstd 解码器时压缩事件跳过（与旧脚本相同），测试按解码器有无断言。
