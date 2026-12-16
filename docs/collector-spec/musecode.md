# Muse Code 用量采集规格

`collector/tools/musecode.py` 的依据。口径与旧脚本 `scan_musecode` 一致。

## 1. 位置

根目录 `$TOKEI_MUSE_DIR`，未设时 `~/.local/share/muse`。会话日志两种层级：`sessions/*/*/*/*/session.jsonl` 和 `sessions/*/session.jsonl`（其他层级不读）。

## 2. 记录

只解析含 `"model_completed"`、`"run.model.configured"`、`"runtime.session.metadata"` 字样的行。

- 会话 ID：上述行里第一个 `stream.id`（非空字符串）；整份都没有就用文件路径。
- `payload_type == "run.model.configured"`：`payload.record.run_stream.id` → `payload.record.model_id`（`same-as-main` 不算）。
- 用量：`payload_type == "runtime.session"`、`payload.kind == "run"`、`payload.event.kind == "model_completed"`，取 `event.usage`：`input_tokens` 含缓存；缓存读 = `cached_tokens`（键不存在才看 `cache_read_tokens`），截到不超过输入；新输入 = 输入 − 缓存读；输出 `output_tokens`、缓存写 `cache_write_tokens`、推理 `reasoning_tokens` 单独一桶。五项全 0 跳过。
- 去重：`source_run_record_id`（非空字符串）同一文件内只算第一次；没有 ID 的照算。
- 模型：`event.model`；为空或 `same-as-main` 时取该事件 `payload.run_id` 配置的模型；仍没有则无模型（只进合计，不进模型行）。记账名为价格表规范 ID（认不得用原名）。
- 时刻 `recorded_at`：秒、毫秒（>1e11）或微秒（>1e14）数字；ISO 等认不出的跳过（去重登记在前）。本地日期。
- 成本：日志没有，按价格表估：输入×入价 + 输出×出价 + 缓存读×读价 + 缓存写×写价（推理不计价，与旧脚本相同）；无模型时按 `unknown` 查价（通常查不到，记 0）。
- 计时：`event.duration_ms` > 0 时记一个端到端速度样本（输出 + 推理 token，不分首字）。

## 3. 汇总

逐日：各文件的逐日相加，会话 ID 为当天有用量的文件的会话 ID（排序）。范围用共用 `token_range`，不重算成本。缓存按文件（修改时间纳秒:大小 + 价格表指纹，因成本和模型名依赖价格表）。

## 4. 与旧脚本的不同

- 无（输出层面）。不做：项目（`workspace_root`）、按小时分布、账本。`payload.run_id` 不是字符串时当没配模型（旧脚本遇到不可哈希的值会整工具报错）。
- 会话文件这一轮读不了（权限、正在被替换）时本轮记空、不写缓存，下一轮重读。旧脚本把空结果按文件签名缓存下来，文件不变就一直是 0；新采集器保证有缓存和没缓存结果相同。

## 5. 对比结果（2026-12-15）

本机没有 Muse Code 数据。脱敏样本 `tests/collector/fixtures/musecode/home`（由同目录 `make_fixture.py` 生成）：两种层级与一个层级不对的文件、记录 ID 重复、运行配置模型 / 事件自带模型 / 无模型、两种缓存读写法与截断、秒 / 毫秒 / 微秒 / ISO 时间、坏 JSON、全 0、非 model_completed 事件、无 stream.id。5 天，完全相同 450，差异 0；热缓存重跑一致。

## 按项目用量与小时分布（统计类命令用）

`--with-days` 的输出里多一个顶层键 `project_usage_days`：`{日期: {项目路径: {tokens, cost, cost_cny, models: {模型原名: token}, sessions: [会话标识]}}}`，没有项目路径的用量记在 `""` 下（形状与用法见 `commands.md` 第 2 节）。它以 `days` 结尾，不进账本；逐日表里的 `projects`（项目名列表）保持原样。一个会话文件一个项目（`workspace_root`），会话标识是会话 ID（没有就用文件路径）；token 不含推理（已含在输出里）。`days[日期]["hours"]` 本来就有。
