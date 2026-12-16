# MiMoCode 用量采集规格

`collector/tools/mimocode.py` 的依据。口径与旧脚本 `scan_mimocode` / `compute()` 里 mimocode 那一段一致。

## 1. 位置

- `$TOKEI_MIMOCODE_DB` 设了就只看它（文件不在就没有数据）。
- 否则数据目录：`$MIMOCODE_HOME/data`；否则 `$XDG_DATA_HOME/mimocode`；否则 macOS 依次 `~/Library/Application Support/mimocode`、`~/.local/share/mimocode`（其他系统反过来）。
- 按目录顺序找 `mimocode.db`；某个目录没有它但有 `mimocode-<渠道>.db`（渠道只含字母数字和 `._-`）就取其中修改时间最新的。只用找到的第一个库。
- 本机实际数据在 `~/.local/share/mimocode/mimocode.db`（约 1.8 GB）；`~/.mimocode` 只有 `bin/` 和 `.gitignore`，是安装目录，不是数据目录。

## 2. 记录

库结构与 OpenCode 相同，直接用 `collector/tools/opencode.py` 的 `read_database`（见 `opencode.md` 第 2、3 节）：新版 `session_message` 表优先、老版 `message` 表补，按消息 ID 去重；消息自带成本为 0 时按价格表估；DeepSeek 官方直连按官方人民币价；速度取流式时刻或 `part` 表步骤计时。不读老版 JSON 文件。

## 3. 成本

范围里的模型行按本次价格表重算（同旧 `_recalc_costs`）：in×输入 + (out + reason)×输出 + 缓存读 + 缓存写，取整到 6 位；无价模型保留原成本、单价 0。DeepSeek 官方直连的行逐日记人民币，范围里也照旧按美元价重算（`cost_cny` 保留）。

## 4. 汇总与缓存

范围用 `token_range` 再 `reprice_rows`。整库一个缓存条目（`sqlite_signature` + 价格表指纹）。

## 5. 与旧脚本的不同

- 无。旧脚本在 Windows 上还会看 `%LOCALAPPDATA%` / `%APPDATA%`，采集器只跑在 macOS，未实现。不做：项目、按小时分布、账本。
- 库读坏时与旧脚本一样整个工具报错。

## 6. 对比结果（2026-12-15）

- 本机真实数据 `~/.local/share/mimocode/mimocode.db`：69 天，完全相同 3913，差异 0；热缓存重跑一致。
- 脱敏样本 `tests/collector/fixtures/mimocode/home`（Application Support 与 `~/.local/share` 两份库只读前者、新旧两张表重复消息、流式计时、自带成本的无价模型、成本为 0 按价估、DeepSeek 官方价、user 消息、坏 JSON 行）：3 天，完全相同 452，差异 0；热缓存重跑一致。坏 JSON 行让新旧两边的步骤计时都作废（同 OpenCode），步骤计时由真实数据覆盖。渠道库取最新、环境变量换目录由单元测试覆盖。

## 按项目的用量与小时分布

MiMoCode 的逐日表里本来就带字典形状的 `projects`（沿用 OpenCode 的会话工作目录读法，命令输入层没有 `project_usage_days` 时照用），所以不另出 `project_usage_days`。`days[日期]["hours"]` 本来就有。
