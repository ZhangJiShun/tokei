# Prime Agent 用量采集规格

`collector/tools/prime_agent.py` 的依据。口径与旧脚本 `scan_prime_agent` 一致。格式与 Pi 相同（pi-ai 系），消息解析复用 `pi.py`（见 `pi.md` 第 2 节的模型、成本、token 规则）。成本不经过 `_recalc_costs` 重算。

## 1. 位置

- `$TOKEI_PRIME_AGENT_SESSION_DIR` 设了就只读它（不展开 `~`）。
- 否则代理目录 `$PRIME_AGENT_CODING_AGENT_DIR`（默认 `~/.prime/agent`），读：`$PRIME_AGENT_SESSION_DIR` 或 `$PRIME_AGENT_CODING_AGENT_SESSION_DIR`（都没有用 `<代理目录>/sessions`），以及 `<代理目录>/session-artifacts`。
- 只留存在的目录，按真实路径去重；递归找 `*.jsonl`（不进 `.` 开头的目录），换成真实路径后去重、排序。

## 2. 记录

只解析含 `"type"` 或 `"usage"` 的行；坏行、不是对象的行跳过。

- `session`：会话 ID 取 `id`（转成字符串）；没有用文件名。
- `model_change`：记下当前模型 `provider/modelId`（规则同 Pi 的请求名）。
- 助手消息的用量同 Pi；模型说不出来（`unknown`）时用当前模型，`model_change` 之前就是空——这种用量进合计、不进模型行。
- 每条用量的键：`当时的会话 ID:记录 ID`，记录 ID 依次取外层 `id`、`message.id`、`message.responseId`；都没有用行号（从 1 起，所有行都计数）。
- 读不了的文件：会话记成文件路径，没有用量。

## 3. 去重与选副本

- 同一个会话 ID 有多份文件（sessions/ 与 session-artifacts/ 各一份）时只取用量记录最多的那份，一样多取路径排在前面的。
- 选出的副本之间按键全局去重。

## 4. 汇总

- 逐日：token、成本、模型行，外加当天有用量的会话列表 `sessions`（排好序）。
- 范围：共用的 `token_range`；会话数是各天会话的并集，“全部”还要加上所有被选中的会话（没有用量的也算）。
- 不出速度统计：旧脚本解析时算了计时，汇总时没有用上，范围的 `perf` 恒为空，这里照旧。
- 缓存按文件（修改时间纳秒:大小 + 价格指纹），存每条用量。

## 5. 与旧脚本的不同

- 旧脚本遇到“解析出来不是对象的行”等坏数据会抛异常、整个 Prime Agent 记为出错；新采集器只跳过这一项（同 Pi）。样本不含这些情况。
- 不做：项目（`cwd`）、按小时分布、账本。
- 会话文件这一轮读不了时本轮按路径记一个空会话（与旧脚本相同），但不写缓存，下一轮重读。

## 6. 对比结果（2026-12-15）

本机没有 Prime Agent 数据：空结果完全相同 89，差异 0，热缓存一致。

脱敏样本 `tests/collector/fixtures/prime_agent/home`：sessions 与 session-artifacts 两处副本（残缺副本被舍弃、更全的副本在 artifacts 里）、`model_change` 补模型、`model_change` 之前没有模型、外层 id / message.id 重复去重、无 id 按行号各算一次、按价估成本、全 0、坏行、只有用户消息的会话、没有 session 行的文件、占位 responseModel。5 天，完全相同 420，差异 0；热缓存重跑一致。

## 按项目用量与小时分布（统计类命令用）

`--with-days` 的输出里多一个顶层键 `project_usage_days`：`{日期: {项目路径: {tokens, cost, cost_cny, models: {模型原名: token}, sessions: [会话标识]}}}`，没有项目路径的用量记在 `""` 下（形状与用法见 `commands.md` 第 2 节）。它以 `days` 结尾，不进账本；逐日表里的 `projects`（项目名列表）保持原样。一个会话文件一个项目，会话标识是选中的那份副本的文件路径；和天表一样按记录 ID 去重（同一文件里重复写的记录只算一次）。`days[日期]["hours"]` 本来就有。与旧脚本缓存的不同：旧脚本算 `hours` 和按项目用量的缓存没去重，重复记录会算两遍，而旧脚本主刷新的逐日表是去重的；这里统一去重，与主刷新零差异优先。
