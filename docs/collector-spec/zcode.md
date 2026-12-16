# ZCode CLI 用量采集规格

`collector/tools/zcode.py` 的依据。口径与旧脚本 `scan_zcode` / `compute()` 里 zcode 那一段一致。

## 1. 位置

`$TOKEI_ZCODE_DB`，否则 `~/.zcode/cli/db/db.sqlite`。只读打开；ZCode 正常退出会清掉 `-wal`，库头仍是 WAL 模式，此时按 immutable 打开（共用 `open_sqlite`）。

## 2. 记录

`model_usage` 表，每次模型调用一行（按 `started_at` 升序读）：`input_tokens`（含两类缓存）、`output_tokens`（含推理）、`reasoning_tokens`、`cache_creation_input_tokens`、`cache_read_input_tokens`、`started_at` / `completed_at`（毫秒）、`session_id`、`model_id`。

- 数字一律取非负整数，坏值算 0。
- 时刻取 `completed_at`，没有用 `started_at`；都没有跳过；本地日期归日。
- 新输入 = 输入 − 缓存读 − 缓存写（不低于 0）；可见输出 = 输出 − 推理（不低于 0）。
- 新输入 + 输出 + 缓存读 + 缓存写 = 0 的跳过。
- 模型名：价格表认得就换成标准 ID（含家族关键词），否则原名；空名记 `unknown`。
- 会话：`session_id`，空的用行 `id`。
- 速度：`completed_at > started_at > 0` 时记一个端到端样本（秒 = 两者之差，token = 含推理的输出），没有首字时刻。

## 3. 成本

- 逐日：每次调用按价格表估，新输入×输入价 + 含推理的输出×输出价 + 缓存读 + 缓存写；无价记 0。库里没有成本。
- 范围：模型行按本次价格表重算（同旧 `_recalc_costs`）：in×输入 + (out + reason)×输出 + 缓存读 + 缓存写，取整到 6 位；无价模型保留原成本、单价 0。推理多于输出的调用在两处口径会略有不同，照旧。

## 4. 汇总与缓存

范围用共用的 `token_range` 再 `reprice_rows`。整库一个缓存条目（`sqlite_signature` + 价格表指纹，因为模型名归并和估算成本依赖价格表）。

## 5. 与旧脚本的不同

- 无。库读坏（不是 SQLite 等）时与旧脚本一样整个工具报错。不做：按小时分布、账本。

## 6. 对比结果（2026-12-15）

- 本机真实数据 `~/.zcode/cli/db/db.sqlite`（1190 次调用，都在 8 月前后）：5 天，完全相同 304，差异 0；热缓存重跑一致。
- 脱敏样本 `tests/collector/fixtures/zcode/home`（推理多于输出、缓存多于输入、没有完成时刻、全 0 行、没有时间的行、空会话、无价模型、大小写不同的模型名）：5 天，完全相同 579，差异 0；热缓存重跑一致。样本内容是虚构的。

## 小时分布

ZCode 的库里没有工作目录，没有按项目的用量。`days[日期]["hours"]`（逐次调用按完成时刻的小时累加 token）本来就有。
