# Gemini CLI 与 Antigravity 用量采集规格

`collector/tools/gemini.py` 的依据。口径与旧脚本 `usage.30s.py` 的 `scan_gemini` 一致（额度 `scan_*_quota` 不在本页）。

## 1. 文件在哪

根目录（只保留存在的，按真实路径去重）：`$TOKEI_GEMINI_DIR`、`~/.gemini/tmp`、`~/.gemini/{antigravity-cli,antigravity,antigravity-ide,gemini-cli}/conversations`、`~/.t3/userdata/providers/antigravity/<账号>/antigravity-acp/conversations`（按名排序，跳过 `.` 开头）、`$TOKEI_ANTIGRAVITY_DIR`，以及 App 写进 `~/.tokei/antigravity_dirs.json` 的 `dirs`（只认绝对路径，来自运行中的 `agy --gemini-dir X`）。

在每个根下 `os.walk`（跟随软链接，按真实路径防环，跳过 `.` 开头的文件和目录），收这些文件的真实路径并排序：

- `*.db`（`conversation_summaries.db` 除外）：Antigravity 会话库；
- `session-*.json`：Gemini CLI 整份快照；
- `session-*.jsonl`，以及 `<根>/<项目>/chats/` 下任意深度的 `*.jsonl`：Gemini CLI 变更日志（子代理会话在以父会话命名的子目录里）。

## 2. 三种格式

**快照**（rank 1）：一个 JSON 对象，`sessionId`、`lastUpdated`、`messages[]`。

**变更日志**（rank 2）：逐行重放。带字符串 `id` 的行是一整条消息（按 id 覆盖）；`$set`（含 `messages` 时整体替换）；`$push.messages` 追加；`$rewindTo: <id>` 删掉这条及之后的消息（id 不存在就清空）；带 `sessionId` 的行是会话头（合并元数据、追加其 `messages`）。坏行跳过。

消息计入条件：`type == "gemini"`、`tokens` 是对象、有 `timestamp`。`tokens.input`（含缓存）、`output`、`cached`、`thoughts`；模型 `model`，没有记 `unknown`。

**Antigravity 会话库**（rank 3）：SQLite，只读打开。一个读事务里读 `trajectory_metadata_blob`、`gen_metadata(idx, data)`、`steps(idx, metadata)`。

- `trajectory_metadata_blob.data` 含 `/tokei-agy-wake` 的是 Tokei 自动唤醒产生的会话，整库不算（目录名须与 Swift `AntigravityWake.workDirectoryName` 一致）。
- `gen_metadata.data` 是 protobuf：字段 2（packed）是引用的步骤号，每个字段 1 是一条生成记录。生成记录：19 模型名；4 用量 {2 输入不含缓存、3 输出含思考、5 缓存读、9 思考、10 回复}；11 首字延迟、12 流式时长（Duration）；9→4→1 开始时间（秒）。
- 记录没写时间就借引用步骤的时间（`steps.metadata` 字段 1 的 Timestamp）。时间不在 2020-01-01 到 2^34 秒之间、任一数大于 1 亿 → 认为解错位，丢掉这条。模型名为空、超过 120 字符或含不可打印字符 → `unknown`。
- 输出 = 字段 10（没有时为 输出 − 思考）；输入记为 输入 + 缓存（与 CLI 同口径）。有首字和流式时长时产生一个速度样本（输出 token ÷ 流式秒，首字延迟另记）。
- protobuf 解析遇坏数据停在那里，前面的照用；一条记录出异常不连累同库其他记录。

## 3. 同一会话多份文件

会话 ID：快照/日志取 `sessionId`（没有用文件名），会话库取文件名去 `.db`。同一会话只取一份：按（rank，`lastUpdated` 或最新生成时间，文件修改时间）取最大。

## 4. 汇总

- 每条消息按本地日期入账，成本 = (输入 − 缓存)×输入价 + 缓存×缓存读价 + (输出 + 思考)×输出价（每百万 token，`PriceBook.price`）。
- 逐日：in（含缓存）、out、cached、thoughts、cost、按模型分行、会话集合、速度样本。
- 范围展示：命中率 = cached ÷ in × 100；输入显示不含缓存的部分。模型行按“分组键”合并：Antigravity 推理档写法（如 `-high`）合到实际模型；角色名（`ANTIGRAVITY_ROLE_MODELS`）保留原写法；归一化后属于 Antigravity 已核实模型的用归一化名；其余原样。行带 `pin/pout/pcr`，在价格表里的带 `model_id`。速度汇总按分组键的显示名。
- 最后按模型行以当前价格重算成本（旧 `_recalc_costs`：in×输入价 + (out + thoughts)×输出价 + cached×缓存读价），四舍五入到 6 位。

## 5. 增量缓存

按文件缓存：签名（会话库用 `sqlite_signature`，含 WAL；其余 修改时间纳秒:大小）、修改时间、rank、会话 ID、全部事件（只存 token 和时刻，成本每轮重算）。条目形状不对就重解析；文件消失删条目。文件变了但这一刻读不了（库被锁、快照写到一半）时沿用上次的结果，没有上次结果才跳过（同旧脚本）。

## 6. 与旧脚本的不同

- 会话快照 JSON 损坏：旧脚本整个 Gemini 采集抛异常、本轮无数据；新代码只跳过这一个文件。
- 不做：`_remember_antigravity_quota_usage`（为额度页记 Antigravity 用量，属第 3 批额度）、项目路径、按小时分布、账本。

## 7. 对比结果（2026-12-15，`scripts/collector_compare.py --tools gemini`）

本机真实数据：26 天，逐日字段完全相同 6553，差异 0；热缓存重跑与冷启动一致。
