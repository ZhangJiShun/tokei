# OpenCode 用量采集规格

`collector/tools/opencode.py` 的依据。口径与旧脚本 `scan_opencode` 一致。

## 1. 位置

- 数据目录：`$OPENCODE_DATA_DIR`，否则 `$XDG_DATA_HOME/opencode`（`XDG_DATA_HOME` 不是绝对路径时用 `~/.local/share`），另加 `$TOKEI_OPENCODE_DATA_DIR`。
- 数据库：先找各目录的 `opencode.db`；没有就找 `opencode-<渠道>.db`（渠道只含字母数字和 `._-`，按名取第一个）。只读打开。
- 老版本 JSON：`$TOKEI_OPENCODE_DIR` 和各目录的 `storage/message/ses_*/msg_*.json`。

## 2. 一条助手消息

- 只算 `role == "assistant"`；时间取 `time.created`（毫秒），没有用表行的 `time_created`；本地日期。
- `tokens.input`（不含缓存）、`output`、`reasoning`、`cache.read`、`cache.write`。模型 `modelID`，会话 `sessionID`（没有用表行的 `session_id`）。
- 成本：消息自带 `cost` 非 0 就用；否则模型有价时按 in×输入 + (out + reasoning)×输出 + 缓存读 + 缓存写 估。
- `providerID` 是 `deepseek` / `deepseek-official` 且模型是官方价表型号（v4 pro / flash 各写法）：按 `collector/core/deepseek_price.py` 的官方人民币价算 `cost_cny`（旧价、峰谷时段、Flash 降价按调用时刻），美元记 0。

## 3. 数据库读取

- 先读新版表 `session_message`（`type='assistant'`；`model` 对象里的 `id`、`providerID` 转成老字段），再读老版表 `message`；按消息 ID 去重（新消息只写新表，旧消息两边都有）。
- 速度样本：新版消息有 `time.created ≤ firstToken < streamed` 且无 `error` → 一个样本（流式秒 = streamed − firstToken，首字 = firstToken − created，token = out + reasoning）。否则用老版 `part` 表的步骤：每个 step-finish 一个样本，生成 = 首段（reasoning/text 的 `time.start` 最小值）到 step-finish 写入时刻，首字 = 请求起点到首段；请求起点第一步是消息创建时刻，之后是上一步结束。
- 逐日：token、成本、人民币、按模型分行、会话集合、速度样本。

## 4. JSON 文件

数据库里已有的消息 ID 跳过（文件名去扩展名或文件里的 `id`）；同一 ID 只算一次。遍历顺序同旧脚本（`glob`，不排序）。

## 5. 汇总与缓存

范围用共用的 `token_range`（同旧 `token_usage_range`：命中率、模型行带价、速度汇总）。数据库按 `sqlite_signature` 缓存逐日结果和消息 ID；JSON 按文件（修改时间:大小）缓存单条结果。缓存里存的是按价格估算后的成本，所以签名都拼上价格表指纹（内置价、目录、覆盖表、别名、官方价），价格一变就重算，热缓存与冷启动一致。

## 6. 与旧脚本的不同

- 无。不做：项目、按小时分布、账本。

## 7. 对比结果（2026-12-15）

- 本机真实数据：2 天，完全相同 658，差异 0（含步骤计时）。
- 脱敏样本 `tests/collector/fixtures/opencode/home`（新旧两张表、JSON 文件、DeepSeek 官方价、坏 JSON 行）：3 天，完全相同 596，差异 0。样本里的坏 JSON 行让新旧两边的步骤计时都返回空，步骤计时由真实数据覆盖。

## 按项目的用量（project_usage_days）

`--with-days` 的输出里多一个顶层键 `project_usage_days`：`{日期: {项目路径: {tokens, cost, cost_cny, models: {模型原名: token}, sessions: [会话标识]}}}`（形状与用法见 `commands.md` 第 2 节），以 `days` 结尾，不进账本。项目是会话的工作目录（`session` / `session_v2` 表的 `directory`，只认绝对路径；老版 JSON 文件的消息没有项目）；token 含推理；成本只记美元（DeepSeek 官方直连的人民币不分项目）。缓存里每天的项目是新增的（缓存规则版本升到 3）。`days[日期]["hours"]` 本来就有。
