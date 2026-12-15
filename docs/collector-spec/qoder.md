# Qoder 系列用量采集规格

`collector/tools/qoder.py` 的依据，四个采集项：`qoderwork`、`qoder`（IDE）、`qodercli`、`qodercli_cn`。口径与旧脚本 `scan_qoder`、`scan_qoder_ide`、`scan_qodercli` 一致。都不估美元。

## 1. QoderWork（qoderwork）

- 库：`$TOKEI_QODER_DB` 或 `~/Library/Application Support/QoderWork/data/agents.db`，只读打开、`PRAGMA query_only`。
- 逐日（`created_at` 秒，本地日期）：只算 `role='assistant'` 且 `metadata != '{}'` 的消息——调用数、去重 `chat_id` 数（会话）、`metadata.inputTokens/outputTokens/durationMs/numTurns` 之和。
- 上下文：`sub_chats.ext.contextUsageSnapshot.percentage > 0` 的日均值；子代理数：每天 `sub_chats` 条数。模型：`app_settings` 里 `modelLevel`（去引号）。
- 某步查询失败（老版本缺表）就停在那里，前面的照用。
- 范围：各数相加；上下文% 按调用次数加权平均 ×100。

## 2. Qoder IDE（qoder）

- 默认不读，`~/.tokei/config.json` 的 `qoder_ide_enabled` 为真才读。库：`$TOKEI_QODER_IDE_DB` 或 `~/Library/Application Support/Qoder/SharedClientCache/cache/db/local.db`。
- `chat_message` 里 `token_info` 非空的行，按 `gmt_create`（毫秒）本地日期：`prompt_tokens`（含缓存）、`completion_tokens`、`cached_tokens` 之和，去重 `request_id`（调用数），行数（消息数）。
- 会话：每天出现的 `session_id`；`chat_session.session_type LIKE 'agent_sub_%'` 的算子代理。时长：每个请求（多于一条消息）首末消息间隔，按首条所在日相加，整除到秒。模型：最近一条 `model_info.model_key`。
- 范围：输入显示 prompt − cached；上下文% = cached ÷ prompt ×100。没开或没库时不输出 `days`。

## 3. Qoder CLI（qodercli / qodercli_cn）

- 目录：`$TOKEI_QODERCLI_DIR` 或 `~/.qoder/projects`；国内版 `$TOKEI_QODERCLI_CN_DIR` 或 `~/.qoder-cn/projects`。文件：`*/*.jsonl` 和 `*/*/subagents/*.jsonl`（后者算子代理）。
- 每行 JSON 对象（格式近似 Claude Code）：`runtime-config` 的 `model` 更新当前模型；只处理带可解析 `timestamp` 的 `user` / `assistant` 行。
- 活跃时长：相邻两行间隔在 (0, 300] 秒内的累加到当天。
- 用户行：设为下一次回复的触发时刻；非 `isMeta`、非 `isSidechain`、不以 `<` 开头的文本算一轮，并按字数估 token（汉字/全角 1 个、其余 4 字符 1 个）。
- 助手行：`usage.input_tokens`（含缓存读写）、`cache_read_input_tokens`、`cache_creation_input_tokens`（没有时用 `cache_creation.ephemeral_5m/1h` 之和）、`output_tokens`、`credits`（没有用 `original_credits`）。新输入 = input − 缓存读 − 缓存写。
- 同一次回复的多行合并：回复 ID 优先用 `usage.request_id`（同一消息 ID 之前按消息 ID 记的并过来），否则消息 ID → `uuid` → `id` → 文件:行号。合并时 token 取多的那行、点数和估算取大、工具 ID 取并集、开始取最早触发、结束取最后一行。跨文件（主会话与子代理）再按回复 ID 合并一次。
- 逐日：调用数、工具数、估算、点数、四类 token、`usage_calls`（有用量的调用）、按模型分行（有 token 或点数才进）、速度样本（输出 ÷ 触发到结束的秒数，端到端）；时长（毫秒）和用户轮的估算从文件级统计加进来。
- 范围：会话 = 有活动的主会话文件数，子代理 = 子代理文件数，轮数只算主会话；命中率 = 缓存读 ÷ (新输入 + 缓存读写)；模型行不带价（`pin/pout/pcr` 为 0.0）。整体模型取修改时间最新、写了模型的文件。

## 4. 增量缓存

QoderWork、IDE 按库缓存（`sqlite_signature`，含 WAL）；CLI 按文件缓存（大小|修改时间纳秒），存解析出的逐日统计和回复列表，跨文件合并每轮重算。

## 5. 与旧脚本的不同

- CLI 记录里出现 JSON 数组行（如 `[1, 2]`）：旧脚本 `AttributeError` 整个采集失败；新代码跳过这一行。对比样本里因此去掉了这一行，单元测试单独覆盖。
- 旧脚本把请求 ID 映射持久保存在缓存里、文件删除后仍沿用；新代码每轮从现存文件重建（结果在文件不删时相同）。
- 不做：项目、按小时分布、账本。

## 6. 对比结果（2026-12-15）

- 脱敏样本 `tests/collector/fixtures/qoder/home`：qoderwork / qoder / qodercli / qodercli_cn 逐日完全相同 79 / 87 / 443 / 258，差异 0。
- 本机没有 Qoder 数据：四项空结果 63 / 72 / 132 / 132 相同，差异 0。
