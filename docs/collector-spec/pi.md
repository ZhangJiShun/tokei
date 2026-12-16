# Pi Coding Agent 用量采集规格

`collector/tools/pi.py` 的依据。口径与旧脚本 `scan_pi` 一致。成本以日志为准，日志没有时按价格表估（不经过 `_recalc_costs` 重算）。消息解析（模型名、成本、计时）同时给 Prime Agent、OpenClaw 用。

## 1. 位置

会话目录（按真实路径去重，只留存在的）：

1. `$PI_CODING_AGENT_SESSION_DIR`，否则 `<代理目录>/sessions`；
2. `<代理目录>/sessions`，代理目录是 `$PI_CODING_AGENT_DIR`，否则 `~/.pi/agent`；
3. `~/.pi/agent/sessions`（始终在候选里）；
4. oh-my-pi：`$OMP_CODING_AGENT_SESSION_DIR`，否则 `~/.omp/agent/sessions`。

每个目录下递归找 `*.jsonl`（不进 `.` 开头的目录），同一路径只算一次。

## 2. 记录

只解析含 `"usage"`、`"type":"session"` 或 `"type": "session"` 的行；坏行、不是对象的行跳过。

- `type == "session"`：会话 ID 取 `id`；文件里没有就用文件名（含 `.jsonl`）。
- `type == "message"` 且 `message.role == "assistant"`、`message.usage` 非空：一条用量。
  - 时间：外层 `timestamp`，没有用 `message.timestamp`；只认 ISO 字符串，解析不了跳过。
  - token：`input`、`output`、`cacheRead`（或 `cache_read`）、`cacheWrite`（或 `cache_write`）、`reasoning`（或 `reason`、`reasoningTokens`），取第一个出现且不为 null 的字段。
  - 模型：`message.responseModel`（回包里真正作答的模型，裸名补 `provider/` 前缀）能点出具体模型就用它；`group/…` 分组名和 auto / default / unknown / none 不算。否则用请求名 `provider/model`（model 已带 `/` 时原样；只有一个就用那个；都没有 `unknown`）。
  - 成本：`usage.cost.total` 有限且非负就用它（显式 0 也算）；否则 `input + output + cacheRead + cacheWrite` 分项之和大于 0 就用它；否则模型有价按 `in/out/cache_read/cache_write` 估，没有价记 0。
  - 五类 token 全 0 且成本不大于 0 的跳过。
  - 计时：消息带 `duration`（毫秒，(0.2, 1800] 秒）时用它，再带 `ttft` 且小于 duration 时记生成时长 = duration − ttft、首字延迟 = ttft；只有 duration 时记含等待。没有 duration 用外层 `timestamp` 减 `message.timestamp`（含等待）。

同一文件里的重复行照算（Pi 不去重）。

## 3. 汇总

- 逐日：所有文件按天合并（token、成本、模型行、速度）。
- 会话：每个文件按其会话 ID 计入它有用量的每一天所在的范围；不同文件同一 ID 算一个。
- 范围：共用的 `token_range`。
- 缓存按文件（修改时间纳秒:大小 + 价格指纹）。

## 4. 与旧脚本的不同

- 旧脚本遇到“解析出来不是对象的行”、`usage` 里不能转整数的字符串、`usage.cost` 不是对象（如直接写个数字）、`message` 不是对象时会抛异常，整个 Pi 记为出错；新采集器只跳过 / 当 0 处理这一项。样本不含这些情况。
- 环境变量设成空字符串时旧脚本会把当前工作目录当会话目录；新采集器当作没设。
- 不做：项目（session 行的 `cwd`）、按小时分布、账本。

## 5. 对比结果（2026-12-15）

本机没有 Pi 会话（`~/.pi/agent` 下没有 sessions）：空结果完全相同 89，差异 0，热缓存一致。

脱敏样本 `tests/collector/fixtures/pi/home`：`~/.pi` 与 `~/.omp` 两个会话目录、子目录、被忽略的 `.` 目录、没有 session 行的文件、日志成本 / 分项成本 / 显式 0 / 按价估 / 没有价、网关路由组的 responseModel、占位 responseModel、duration+ttft / 只有 duration / 时间戳差三种计时、重复行、全 0、坏行、没有时间、`cacheRead` 与 `cache_read` 并存。5 天，完全相同 791，浮点尾差 4（最大 2e-19），差异 0；热缓存重跑一致。

## 按项目用量与小时分布（统计类命令用）

`--with-days` 的输出里多一个顶层键 `project_usage_days`：`{日期: {项目路径: {tokens, cost, cost_cny, models: {模型原名: token}, sessions: [会话标识]}}}`，没有项目路径的用量记在 `""` 下（形状与用法见 `commands.md` 第 2 节）。它以 `days` 结尾，不进账本；逐日表里的 `projects`（项目名列表）保持原样。一个会话文件一个项目（会话行的 `cwd`，缓存条目 `proj`），会话标识是文件路径，token 含推理，成本取逐日里的成本。`days[日期]["hours"]` 本来就有。
