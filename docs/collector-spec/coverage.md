# 新采集器覆盖清单（第 5 批切换时，2026-12-16）

第 5 批拿 `collector/` 替换 `usage.30s.py`。这里对照旧脚本 `--json` 的输出和其他命令行模式，列出每一块在新采集器里的着落。

## 1. 用量工具（`compute()` 里的 `scan_*`）

| 输出键 | 旧脚本 | 新采集器 | 批次 |
|---|---|---|---|
| claude | scan_claude | tools/claude.py | 1 |
| codex | scan_codex | tools/codex.py | 1 |
| gemini | scan_gemini | tools/gemini.py | 2 |
| grok | scan_grok | tools/grok.py | 2 |
| qoderwork / qoder / qodercli / qodercli_cn | scan_qoder / scan_qoder_ide / scan_qodercli | tools/qoder.py | 2 |
| opencode | scan_opencode | tools/opencode.py | 2 |
| copilot | scan_copilot | tools/copilot.py | 2 |
| kimicode | scan_kimicode | tools/kimicode.py | 2 |
| qwencode | scan_qwencode | tools/qwencode.py | 2 |
| hermes | scan_hermes | tools/hermes.py | 4 |
| zcode | scan_zcode | tools/zcode.py | 4 |
| mimocode | scan_mimocode | tools/mimocode.py | 4 |
| devin（ranges） | scan_devin | tools/devin.py | 4 |
| minimax（ranges） | scan_minimax | tools/minimax.py | 4 |
| openclaw | scan_openclaw | tools/openclaw.py | 4 |
| pi | scan_pi | tools/pi.py | 4 |
| prime_agent | scan_prime_agent | tools/prime_agent.py | 4 |
| workbuddy / workbuddy_ai / codebuddy | scan_workbuddy* / scan_codebuddy | tools/workbuddy.py | 4 |
| grok_bot（ranges） | scan_grok_bot | tools/grok_bot.py | 4 |
| doubaowork | scan_doubaowork | tools/doubaowork.py | 4 |
| deepseek_harness | scan_deepseek_harness | tools/deepseek_harness.py | 4 |
| musecode | scan_musecode | tools/musecode.py | 4 |
| cmdcode | scan_cmdcode | tools/cmdcode.py | 4 |

`compute()` 里各工具的范围格式化（`claude_range`、`token_usage_range`、`hermes_range`、`openclaw_range`、
Grok Bot 的活动数）和 `_recalc_costs`（按价格表重算成本、单价、参照价）都在各工具自己的 `scan()` 里完成，
对比脚本比的就是 `compute()` 的最终结果。

## 2. 额度（第 3 批，`collector/quotas/`）

`scan_claude_plan`（claude 的 q5/q7/qf…）、Codex 额度与账户信息、重置卡、`scan_provider_quotas`
（zed、sub2api、zai、antigravity、devin、minimax、cursor、grok_bot、opencode_go）、Grok、Qwen Work、Kimi，
以及 `quota_identity`，都由 `--quotas` 查询并按 `quotas.PLACES` 放回与旧脚本相同的位置。

## 3. 其他部分与切换状态

- 输出外壳、`--json` 后的同步快照、`--write-sync`、价格维护、`--import-grok-bot-usage`：见 [shell-sync-pricing.md](shell-sync-pricing.md)。
  有意差别：错误字段是 `errors`（旧 `_errors`），多 `_meta`；没有扫描锁（各工具缓存各自原子写）；不带参数的 SwiftBar 文本输出
  不做（App、安装脚本都不用）。App 解码时删掉 `_` 开头的键。
- 账本与账号逐日表：见 [ledger.md](ledger.md)。
- 统计类命令 `--dashboard`、`--daily-costs`、`--wrapped`、`--projects`、`--quota-detail`：见 [commands.md](commands.md)。
  它们要的“每天按项目的用量”由各工具单独输出 `project_usage_days`（只在 `--with-days` 出现，不进账本），命令输入层换进逐日表。
- 主刷新（`--json`）之后记额度周期读数和锚点、Antigravity 逐次用量：`commands/refresh.py` 的 `after_refresh`
  （对应 `_record_local_quota_readings`、`_remember_antigravity_quota_usage`），出错不影响输出。

- 整工具结果复用（旧脚本的 scan memo）：`core/memo.py`，接在 Claude、Codex、Gemini、WorkBuddy 系列上（耗时大头）。
  键 = 采集器代码指纹 + 价格表内容指纹 + 时区 + 今天 + 账本恢复代 + 工具输入文件签名，并要求账本里本工具那一段不变；
  只有本轮没改账本才存。存在缓存目录的 `memo/<工具>.json`，`TOKEI_NO_SCAN_MEMO=1` 关闭。本机数据副本上热刷新
  0.59 秒（旧脚本 0.58 秒，不复用时 2.1 秒）。
- 账本不再每轮白写：CodeBuddy 不在无单价迁移名单里，以前每轮都“迁移”一次并标脏。

App 已改用新采集器：包内 `collector` 目录直接运行；`tokei-collector.pyz` 装到 `~/.tokei` 并随发布页上传，供 Linux 同步设备下载。
验证：
- `python3 scripts/collector_shadow.py`：本机数据的副本上旧脚本和新采集器各刷新一次，比 `--json` 输出、写回的 `ledger.json`、
  `quota_anchors.json`、`antigravity_quota_usage.json`，再比 `--dashboard`、`--projects`、`--quota-detail`。
- `python3 scripts/collector_compare_commands.py --diagnose-extras`：逐个工具对照 `hours` 和 `project_usage_days`。

第 4 批有意不照搬的副作用：
- DeepSeek Harness 解压缓存目录的清理（`_deepseek_sweep_decompressed_cache`）：采集器只读，改由 App 负责解压的那段
  每天做一次（`TokeiCore/DeepSeekCacheSweep.swift`）。
- 豆包 Work 的 MANIFEST 记忆文件写在旧脚本的缓存目录；新采集器放在自己的 cache_dir。
- 各工具里旧脚本会让整个工具报错的坏数据（合法 JSON 但不是对象、用量字段是非数字字符串等），新采集器只跳过那一行，
  细节见各工具规格的“与旧脚本的不同”。

第 5 批切换时要知道的：
- OpenClaw 的 zstd 压缩事件只能用 Python 3.14 自带的 `compression.zstd`（或第三方 zstandard）解，系统 Python 3.9 上读不了，
  和旧脚本相同；打包成 .pyz 用系统 Python 跑时这部分会缺。
- Prime Agent 旧脚本算了计时但汇总时没用，`perf` 恒为空，新采集器照旧。
- MiniMax 的模型证据存在新采集器的缓存里，缓存规则版本升级或缓存被删会丢掉日志已轮转那部分的证据。
