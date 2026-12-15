# Grok Bot 用量采集规格

`collector/tools/grok_bot.py` 的依据。口径与旧脚本 `scan_grok_bot` 一致。只数活动（会话、调用、提问、工具、活跃时长），没有 token 和成本：快照里没有模型、token、计费字段，不能拿文字长度冒充 token。额度见 `quota-grok-bot.md`。

## 1. 位置

`$TOKEI_GROK_BOT_DIR`（可多个，按系统路径分隔符）在前，默认位置在后：`~/Library/Application Support/Grok Bot/sand-client-persistence`、`$APPDATA/Grok Bot/sand-client-persistence`（没设 APPDATA 用 `~/AppData/Roaming`）、`~/.config/Grok Bot/sand-client-persistence`。存在的目录换成真实路径去重。

每个目录下一层的 `*.blob`（不递归，跳过 `.` 开头）。文件换成真实路径；软链接指到所在目录外的不读；多个目录指到同一文件只读一次。

## 2. 记录

每个 blob 是 JSON：`{"schemaVersion": …, "value": …}`。大小为 0 或超过 64 MiB、读不了、不是 UTF-8、坏 JSON、`value` 不是对象的，都当不相关。

- **花名册**：`value.rows` 是列表。每行（对象且 `id` 是非空字符串）记会话 ID 和标记：`lastMessageId`、`newestEntryId`、`lastEntry.id`、`lastEntry.requestId` 里的非空字符串。
- **会话快照**：没有 `rows`、`value.entries` 是列表。条目（对象）的 `timestampMs` 是数字或数字字符串、> 0；大于 1e11 按毫秒，否则按秒。按本地日期分天：
  - 条目键：`id`（非空字符串），没有就用（此前带 ID 的条目数, 毫秒时刻）。
  - 提问 turns：`kind == "message"` 且 `role == "user"` 的条目键去重计数。
  - 调用 calls：`kind == "send-message"` 的 `requestId`（没有用条目键）去重计数——同一请求的多条只算一次。
  - 工具 tools：`send-message` 且 `message.type == "connector"` 的条目键去重计数。
  - 活跃时长 duration：当天所有条目时刻去重排序，相邻间隔在 (0, 300] 秒内的取整秒相加。
  - 标记：带 ID 条目的前 4 个和后 64 个 ID。
  - 指纹：SHA-256（带 ID 条目数、第一个 ID、最后一个 ID，以 `\0` 连接）。
- 其他（设置、字符串值等）不相关。

## 3. 去重与会话归属

- 同一会话可能被存成几份快照（不同键）：指纹相同的只留修改时间最新的一份（同时刻留路径排序靠前的）。
- 认会话：快照按路径顺序逐个找第一个还没被认领、与它有共同标记的花名册行（花名册行按 blob 路径顺序、行内顺序排列），认领后不再给别人。只有一份快照、一行花名册且没对上时，也认作同一会话。认不出来的会话 ID 用指纹。

## 4. 汇总

- 逐日 `days`：`{sessions: [会话 ID…], calls, turns, tools, duration}`（旧脚本不进账本，对比脚本不比逐日）。
- 范围：`{"in": 0, "out": 0, "sessions": 会话数, "calls", "turns", "tools", "duration"}`，与旧脚本 `compute()` 里 grok_bot 的格式化一致。
- 缓存：按文件，签名 = 修改时间纳秒:大小；条目里存解析结果和修改时间（去重比新旧用）。

## 5. 与旧脚本的不同

- 处理顺序按路径排序。旧脚本按 `glob` 返回顺序（APFS 上不保证有序）和缓存里的先后，只在“同一指纹的几份快照修改时间完全相同”或“一份快照的标记同时对上几行花名册”这种并列情况下结果才可能不同；新采集器固定按路径排序，结果确定。
- JSON 嵌套过深（`RecursionError`）旧脚本会整个工具报错，新采集器当不相关。
- 不做：按小时分布、账本。

## 6. 对比结果（2026-12-15）

- 本机真实数据（22 个 blob：1 份花名册、7 份会话快照，其余是设置类；全部范围 7 个会话）：范围字段完全相同 49，差异 0；热缓存重跑与冷启动完全一致。
- 脱敏样本 `tests/collector/fixtures/grok_bot/home`（花名册含坏行与标记在 lastEntry 的行、同指纹的两份快照、认不出会话的快照、无 ID 条目、秒级字符串时间戳、坏时间戳、同一 requestId 多条、connector 工具、超 5 分钟的间隔、设置类 blob、字符串值、坏 JSON、空文件、非 UTF-8、entries 不是列表、非 .blob 文件）：完全相同 49，差异 0；热缓存一致。超大文件、软链接出界、一份快照配一行花名册的兜底由单元测试覆盖。

样本按真实格式构造，内容、ID 全是虚构的，不含任何真实对话。
