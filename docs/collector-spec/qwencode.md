# Qwen Code 用量采集规格

`collector/tools/qwencode.py` 的依据。口径与旧脚本 `scan_qwencode` 一致。

## 1. 位置

- 主目录：`$QWEN_HOME`，默认 `~/.qwen`。
- 逐次记录：运行时目录下的 `usage/token-usage-*.jsonl`。运行时目录 = `$QWEN_RUNTIME_DIR`，否则 `settings.json` 的 `advanced.runtimeOutputDir`（须是绝对路径或 `~` 开头），否则主目录。
- 会话累计：主目录下的 `usage_record.jsonl`。

## 2. 记录

- **逐次**（`schemaVersion == 1`，要有 `id`、`sessionId`）：`model`（没有记 `unknown`）、`timestamp`（ISO 或秒/毫秒）、`localDate`（合法日期优先，否则用 timestamp 的本地日期；都没有就丢）、`inputTokens`（含缓存）、`cachedTokens`、`outputTokens`、`thoughtsTokens`。同一 `id` 以最后一行为准。
- **累计**（`version == 1`，要有 `sessionId` 和可解析的 `timestamp` 或 `startTime`）：`models{模型: 同上四个数}`、`project`。同一会话取最后一行。
- token：总输入为 0 而缓存 > 0 时总输入 = 缓存；缓存截到不超过总输入；新输入 = 总输入 − 缓存；思考单独记。成本：模型有价时 (新输入×输入价 + 缓存×缓存读价 + (输出 + 思考)×输出价)/1e6，没有公开价的记 0。

## 3. 两种来源合并

- 只有累计的会话：整份累计记一条（日期、小时取累计时刻）。
- 两者都有：累计按模型减去该会话所有逐次记录，各项截到 ≥ 0，缓存读写不超过剩余总输入；剩余作为“时间不明”的一条（小时为空）。剩余全为 0 不出条目。
- 同一（会话, 日期, 小时）的条目合成一条（缓存小，相加顺序与旧口径一致）。

## 4. 汇总

- 逐日：四类 token、成本、按模型分行。逐日数据不含会话；范围的会话数来自现存日志条目。
- 范围用共用的 `token_range`，再按模型行以当前价格重算成本：in×输入 + (out + reason)×输出 + cr×缓存读（旧 `_recalc_costs`，Qwen 的输出含思考）。
- 缓存：所有来源文件（路径:修改时间:大小）加价格表指纹合成一个签名，文件或价格变了就整体重算（缓存里存的是估算后的成本）。

## 5. 与旧脚本的不同

- 速度：旧脚本给逐次记录附了 `apiDurationMs` 计时，但合并同小时条目时把计时丢了，实际从未产生速度样本；新代码照此不输出速度（要补上属于口径变更，需单独决定）。
- 不做：项目、按小时分布、账本。

## 6. 对比结果（2026-12-15）

本机没有 Qwen 数据（空结果 89 相同）。脱敏样本 `tests/collector/fixtures/qwencode/home`（自定义运行时目录、重复 ID、只有缓存数、缓存大于输入、坏行、新旧版本号、累计补差额与截断、毫秒 startTime、无价模型）：7 天，完全相同 497，差异 0；热缓存重跑一致。样本内容是虚构的。
