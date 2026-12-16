# DeepSeek Harness 用量采集规格

`collector/tools/deepseek_harness.py` 的依据。口径与旧脚本 `scan_deepseek_harness` 一致。统计 token 和成本（官方直连记人民币、其余记美元）。

## 1. 位置

- 解压副本目录：`$TOKEI_DSH_DECOMPRESSED_DIR`，默认 `~/.tokei/cache/dsh-sessions`。Tokei App（macOS）把原始会话解压到这里，并在根目录放 `manifest.json`（键是原始文件的相对路径）。读其中所有 `**/*.jsonl`。
- 原始会话目录：`$TOKEI_DSH_DIR`，默认 `~/.dsh/sessions`，结构 `<工作目录编码>/session-<UUID>/session.jsonl.zstd` 或 `session.v4.jsonl.zstd`（同目录还有 `session.lock`）。读 `**/*.jsonl.zstd`，边解压边读（`core/compressed.open_zstd`：3.14 自带模块 → zstandard → zstd 命令）。
- **二选一**：解压目录存在（哪怕是空的）就只读它，否则才读原始目录；两个都没有就是空结果。递归查找跳过 `.` 开头的文件和目录。

## 2. 记录

每行一个 JSON 事件，`type` 决定含义，`time` 是毫秒时间戳。只解析含 `"type"` 且含以下任一字样的行：`"session"`、`"request/header"`、`"step/start"`、`"llm/retry-started"`、`"assistant/chunk"`、`"assistant/message"`。坏 JSON、非对象跳过。

- `session`：`id` 是会话 ID（没有就用文件名去掉 `.zstd`、再去掉最后一个扩展名，如 `session`、`session.v4`）。
- `request/header`：`data.header.config.model` / `.provider` 更新此后调用的默认模型和通道；初始 `deepseek-v4-pro` / `deepseek-official`。
- 一次调用（按 `data.turn`、`data.step` 定位，两者转整数失败就跳过；`time` 转整数失败或无法换成本地时间也跳过）：
  - `assistant/message`（优先级 2）：`data.usage`；模型、通道取 `data.message.source.model` / `.provider`（空则用默认）。经网关选路由组时 `source.model` 是 `group/<id>` 这种分组名，真正作答的模型在 `source.replayState.response.responseModel`（或 `replay_state` / `response_model`），它点出了具体模型（不是 `group/` 开头、最后一段不是 auto/default/unknown/none）时用它。
  - `assistant/chunk` 且 `data.chunk.type == "usage"`（优先级 1）：`data.chunk.usage`，模型和通道用当前默认值。
  - 用量字段：`inputTokens`、`outputTokens`、`cacheReadTokens`、`cacheWriteTokens`、`reasoningTokens`，取整、负数记 0。推理含在输出里：`reason = min(reasoning, output)`，`out = output − reason`。四个数（输入、输出、缓存读、缓存写）全 0 的跳过。
  - 日期：毫秒时间戳的本地日期。
- 计时（速度统计用）：每个（turn, step）记 `step/start` 或 `llm/retry-started` 的时刻为开始（重试时清掉之前的计时重新开始）、第一个 `chunk.type == "block-start"` 为首块、最后一个 `chunk.type == "finish"` 为结束（没有就用调用自己的时刻）。开始 ≤ 首块 ≤ 结束时：生成秒数 = 结束 − 首块，首字秒数 = 首块 − 开始；否则开始早于结束时生成秒数 = 结束 − 开始、无首字。样本记 out + reason 个输出 token，走共用的速度统计（太短、太快、太慢的丢掉）。

## 3. 去重

- 文件内：同一（turn, step）只留一条：优先级高的替换低的，同级后出现的替换先出现的。所以有最终 message 就用它，流中断只剩 usage 块时用块。
- 跨文件：所有文件的调用按（时刻, 文件路径）排序，同一（会话 ID, turn, step）只算第一条。同一会话目录里 `session.jsonl` 和 `session.v4.jsonl` 并存、互有重叠时靠这个去重。

## 4. 汇总与金额

- 成本逐次计算：通道是 `deepseek-official` 且模型是官方价表里的型号（`core/deepseek_price`：V4 Pro / V4 Flash 及其别名）时，按调用时刻取人民币官方价（2026-08-16 16:00 UTC 前旧价；之后分峰谷；Flash 自 2026-09-10 04:00 UTC 降价），记进 `cost_cny`；否则查价格表（美元，没有价格记 0），记进 `cost`。公式都是 输入×in + 输出（含推理）×out + 缓存读×cache_read + 缓存写×cache_write（每百万 token）。
- 逐日：五类 token、`cost`、`cost_cny`、按模型分行、速度统计。逐日不带会话列表（与旧脚本一致）。
- 范围：共用的 `token_range`；会话数 = 范围内各天有调用的会话 ID 去重。之后与旧脚本 `_recalc_costs` 对本工具的处理相同：模型行成本保持逐次算好的值（不按单价重算），`pin/pout/pcr` 一律 0，`pref` 按价格表查到的价格 ID 与模型身份不同时注明参照；范围 `cost` = 各模型行 `cost` 之和、保留 6 位小数。
- 缓存：按文件，签名 = 修改时间纳秒:大小:价格表指纹（缓存里存了按价格算好的成本）。读不了的文件（含坏的 .zstd，读到半途出错）整个跳过、不进缓存。

## 5. 与旧脚本的不同

- **不清理解压目录**：旧脚本每次扫描先调 `_deepseek_sweep_decompressed_cache()`，按 `manifest.json` 删掉目录里不在清单中的陈旧 `.jsonl`（修改时间超过一定时长）和空子目录。这是有副作用的写操作，新采集器只读，不做。对结果的影响：清单外的陈旧副本旧脚本会删掉后不再统计、新采集器会统计。本机解压目录 15 个 `.jsonl` 全在清单里，没有差异；对比脚本先跑旧脚本（会在快照里清理）再跑新采集器，所以对比本身看不出这一项，样本里也就不放清单外的文件。清理应由 App 或单独的维护任务负责。
- 用量字段是非数字字符串、事件不是 JSON 对象时，旧脚本会抛异常、整个工具报错；新采集器把坏值当 0 / 跳过该行。
- 不做：项目名（`session.cwd`）、按小时分布、账本对账，以及旧脚本账本里人民币迁移的修补（属账本）。
- 会话文件这一轮读不了（比如原始 .zstd 还在写、最后一帧不完整）时沿用上次读好的结果（与旧脚本热启动相同），下一轮再试。

## 6. 对比结果（2026-12-15）

- 本机真实数据（解压目录 15 个会话文件，2026-08 至 2026-10，含 deepseek-official 与 deepseek-account 两种通道、网关字段）：逐日 6 天，完全相同 515，差异 0；热缓存重跑与冷启动完全一致。
- 脱敏样本 `tests/collector/fixtures/deepseek_harness/home`（解压目录与原始 .zstd 并存、usage 块与最终消息、只剩 usage 块的中断步、`session.jsonl` 与 `session.v4.jsonl` 跨文件重复、重试计时、网关分组按 responseModel 归因、回包模型为 auto、无价格的模型、无 session 事件和 request/header 的会话、新旧价切换与 Flash 降价前后、峰谷时段、全 0、缺 turn、坏行、坏 .zstd）：逐日 7 天，完全相同 834，差异 0；热缓存一致。
- 同一样本去掉解压目录（只剩原始 .zstd，其中一份是坏的）：逐日 1 天，完全相同 256，差异 0；热缓存一致。

样本按真实格式构造，内容、路径、ID 全是虚构的。

## 按项目的用量（project_usage_days）

`--with-days` 的输出里多一个顶层键 `project_usage_days`：`{日期: {项目路径: {tokens, cost, cost_cny, models: {模型原名: token}, sessions: [会话标识]}}}`（形状与用法见 `commands.md` 第 2 节），以 `days` 结尾，不进账本。一个会话文件一个项目（会话事件里的 `cwd`，没有记 `""`），会话标识是会话 ID（没有就用文件路径）；美元成本和人民币成本分开记（官方直连只有人民币）；模型行是调用的原模型名。`days[日期]["hours"]` 本来就有。
