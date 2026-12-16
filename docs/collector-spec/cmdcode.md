# Command Code 用量采集规格

`collector/tools/cmdcode.py` 的依据。口径与旧脚本 `scan_cmdcode` 一致。

## 1. 位置

根目录 `$TOKEI_CMDCODE_DIR`，未设时 `~/.commandcode`。转录 `projects/<项目>/<会话>.jsonl`；名字以 `hooks-audit-` 开头的（钩子审计日志）和去掉 `.jsonl` 后还带点的（副本）不读。

## 2. 记录

只解析含 `"assistant"`、`"session"`、`"model_change"` 字样的行。

- `type == "session"`：第一个 `id`（或 `sessionId`）作会话 ID；`model` 设为当前模型。`type == "model_change"`：换当前模型。
- 助手消息：`message.role`（或顶层 `role`）为 `assistant`，且 `type` 为空或 `message`。会话 ID 还没有时取消息的 `sessionId` / `session_id`。整份都没有就用文件路径。
- `usage`（顶层，或 `message.usage`）：`inputTokens`、`outputTokens`、`cacheReadTokens`、`cacheWriteTokens` 四桶独立（整数化，布尔、坏值、负数记 0）；`costUsd` 是真实成本（布尔、坏值、负数、超过 100 万记 0）。四桶为 0 且成本为 0 跳过。没有推理桶。
- 时刻：`timestamp`（或 `message.timestamp`）ISO 字符串，`Z` 按 UTC，不带时区的也按 UTC；认不出跳过。本地日期。
- 模型：顶层 `model` → `message.model` → 当前模型；记账名为价格表规范 ID（认不得用原名），没有则只进合计。

## 3. 去重

消息身份：有消息 ID（`id` / `messageId` / `message.id`）用（ID, 时刻原文）；否则用（时刻原文, usage 原样, 模型）。文件内同一身份只留第一条；跨文件按路径排序先到先得（续接会话重放的旧消息只算一次）。

## 4. 汇总

每个文件先按自己剩下的事件记逐日，再并进总逐日；会话 ID 记在该文件有用量的日子上（排序）。范围用共用 `token_range`，成本用日志值，不重算。缓存按文件存事件列表（修改时间纳秒:大小 + 价格表指纹，因模型名依赖价格表）；跨文件去重每次在汇总时重做。

## 5. 与旧脚本的不同

- 无（输出层面）。缓存里的身份是新实现自己的哈希写法，只用于去重，判定相同与否的规则与旧脚本一致。不做：项目（`cwd`）、按小时分布、账本。
- 会话文件这一轮读不了时本轮记空、不写缓存，下一轮重读（旧脚本把空结果缓存下来，文件不变就一直是 0）。

## 6. 对比结果（2026-12-15）

本机没有 Command Code 数据。脱敏样本 `tests/collector/fixtures/cmdcode/home`（由同目录 `make_fixture.py` 生成）：两个项目、会话记录 / model_change / 消息自带模型、usage 在顶层或 message 里、文件内与跨文件重复、无 ID 去重、只有成本、不带时区、坏 JSON / 用户消息 / 全 0 / 时间坏 / 坏成本 / 带类型的非消息记录、副本与钩子审计文件、会话 ID 回落到文件路径。5 天，完全相同 390，差异 0；热缓存重跑一致。

## 按项目用量与小时分布（统计类命令用）

`--with-days` 的输出里多一个顶层键 `project_usage_days`：`{日期: {项目路径: {tokens, cost, cost_cny, models: {模型原名: token}, sessions: [会话标识]}}}`，没有项目路径的用量记在 `""` 下（形状与用法见 `commands.md` 第 2 节）。它以 `days` 结尾，不进账本；逐日表里的 `projects`（项目名列表）保持原样。一个转录文件一个项目（`cwd`），会话标识是会话 ID；事件跨文件按身份去重后再按文件、按天加总。`days[日期]["hours"]` 本来就有。
