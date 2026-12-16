# Kimi Code CLI 用量采集规格

`collector/tools/kimicode.py` 的依据。口径与旧脚本 `scan_kimicode` 一致。只统计 token，不估成本。

## 1. 位置

根目录：`$TOKEI_KIMI_DIR` / `$KIMI_CODE_HOME` / `$KIMI_SHARE_DIR`（取第一个设置的），否则 `~/.kimi-code` 和旧目录 `~/.kimi`（按真实路径去重）。

每个会话目录 `sessions/<工作目录哈希>/<会话>/`：根 `wire.jsonl`（协议 1）和 `agents/<代理>/wire.jsonl`（协议 1.5）。不读 `server/events` 等镜像目录。

## 2. 两种记录

- **协议 1**（根 wire）：行带 `timestamp`（秒或毫秒，或 ISO）和 `message`。`StatusUpdate.payload.token_usage` 的 `input_other`、`output`、`input_cache_read`、`input_cache_creation`；`SubagentEvent.payload.event` 递归展开，代理名（`agent_id` / `parent_tool_call_id` / `task_tool_call_id`）接在作用域后。同一文件内（作用域, `message_id`）重复只算一次。
- **协议 1.5**（代理 wire）：`type == "usage.record"`，`time`、`usage.inputOther/output/inputCacheRead/inputCacheCreation`、`model`（空白当没有）。
- 四个数全 0 的跳过；时间解析不了的跳过；只解析含 `usage.record` / `StatusUpdate` / `SubagentEvent` 字样的行。

## 3. 去重（过渡版本两种并存）

同一会话既有根 wire 又有代理 wire 时，先把代理 wire 每条记录的键计成多重集，根 wire 里命中的跳过并抵扣。键：usage.record 为（时刻毫秒, 模型, 四个数）；StatusUpdate 有 message_id 为（作用域, ID），否则（时刻毫秒, 作用域, 四个数）。跨形态的镜像（根是协议 1、代理是 1.5）认不出来，与旧脚本相同。

## 4. 汇总

- 会话 ID：代理 wire 取会话目录 `state.json` 的 `id`（没有用目录名）；根 wire 用目录名。
- 逐日：四类 token、按模型分行（只有协议 1.5 有模型）、当天有用量的会话列表。范围用共用的 `token_range`，成本恒为 0。
- 缓存按文件（修改时间纳秒:大小；有镜像关系的根 wire 再拼上代理 wire 的签名）。

## 5. 与旧脚本的不同

- 无。不做：项目（`kimi.json` 的 work_dirs）、按小时分布、账本；额度（`_kimi_*quota*`）属第 3 批。

## 6. 对比结果（2026-12-15）

本机没有 Kimi 数据（空结果 89 相同）。脱敏样本 `tests/collector/fixtures/kimicode/home`（协议 1 含子代理与重复消息、协议 1.5 毫秒时间戳与 state.json、两种并存的镜像去重、旧目录 `~/.kimi`、被忽略的 server/events）：7 天，完全相同 289，差异 0；热缓存重跑一致。样本按真实格式构造，内容是虚构的。

## 按项目用量与小时分布（统计类命令用）

`--with-days` 的输出里多一个顶层键 `project_usage_days`：`{日期: {项目路径: {tokens, cost, cost_cny, models: {模型原名: token}, sessions: [会话标识]}}}`，没有项目路径的用量记在 `""` 下（形状与用法见 `commands.md` 第 2 节）。它以 `days` 结尾，不进账本；逐日表里的 `projects`（项目名列表）保持原样。一个 wire 文件一个项目（协议 1.5 取会话目录 `state.json` 的 `cwd`，协议 1 用目录名反查 `kimi.json`），会话标识是会话 ID；成本一律记 0（日志不带成本）。`days[日期]["hours"]` 本来就有。
