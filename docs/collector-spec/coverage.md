# 新采集器覆盖清单（第 4 批收尾时，2026-12-15）

第 5 批要拿 `collector/` 直接替换 `usage.30s.py`。这里对照旧脚本 `--json` 的输出和其他命令行模式，
列出每一块在新采集器里的着落，以及还没有着落的部分。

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

## 3. 还没有着落的（第 5 批切换前要处理）

> 第 5 批 C 已处理的：输出外壳、`--json` 后的同步快照、`--write-sync`、价格维护、`--import-grok-bot-usage`，
> 规格见 [shell-sync-pricing.md](shell-sync-pricing.md)；SwiftBar 文本输出确认 App 不再用，不实现。
> 下面保留原清单作对照。

输出外壳：
- 错误字段：旧脚本是 `_errors`，新采集器是 `errors`；旧脚本 qoder 的错误键叫 `qoder_ide`。
- 新采集器多 `_meta`；旧脚本 `--json` 多 `_pricing`（`_pricing_metadata()`：价目表更新时间、条数、官方核价来源）。
- 旧脚本拿不到扫描锁时写 `_errors.scan_lock`；新采集器没有扫描锁（各工具 ToolCache 原子写，不共享一个缓存文件）。
- `--local-only`（首屏只读本地、不联网）对应新采集器不带 `--quotas`；旧脚本 local_only 下额度字段给空字典/空值的形状要在
  DataLoader 一侧对上。供应商密钥从标准输入传入（`_read_provider_keys_from_stdin`）要确认第 3 批的 Context 已接上。

账本与逐日附加数据（第 5 批 A 已做，详见 `ledger.md`）：
- 账本（`ledger_reconcile` / `ledger_flush`）：已做，全部有账本的工具接入；错误键 `ledger`、`ledger_write` 同旧脚本。
- 逐日的 `projects`、`hours`：已做，对比脚本不再排除；`model_hours` 本机账本里全空，旧脚本合并它会出错，新模块做对了（有意差异）。
- 统计页用的缓存：Cursor、z.ai、Grok Bot 的账号逐日表已做（`~/.tokei/provider-days.json`，首次从旧缓存接历史）；
  Gemini、Grok 的逐日表统计页直接用 `--with-days`，不另存副本。
- **切换前还差一件**：`_record_local_quota_readings`（每次主刷新保存额度周期读数和锚点）和
  `_remember_antigravity_quota_usage`（Antigravity 逐次用量）的实现在第 5 批 B 的 `--quota-detail` 里，
  主刷新（`--json`）之后要调一次它们，否则详情页没打开时不会记录额度耗尽和回满。

其他命令行模式，
列出每一块在新采集器里的着落，以及还没有着落的部分。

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

## 3. 还没有着落的（第 5 批切换前要处理）

输出外壳：
- 错误字段：旧脚本是 `_errors`，新采集器是 `errors`；旧脚本 qoder 的错误键叫 `qoder_ide`。
- 新采集器多 `_meta`；旧脚本 `--json` 多 `_pricing`（`_pricing_metadata()`：价目表更新时间、条数、官方核价来源）。
- 旧脚本拿不到扫描锁时写 `_errors.scan_lock`；新采集器没有扫描锁（各工具 ToolCache 原子写，不共享一个缓存文件）。
- `--local-only`（首屏只读本地、不联网）对应新采集器不带 `--quotas`；旧脚本 local_only 下额度字段给空字典/空值的形状要在
  DataLoader 一侧对上。供应商密钥从标准输入传入（`_read_provider_keys_from_stdin`）要确认第 3 批的 Context 已接上。

账本与逐日附加数据：
- 账本（`ledger_reconcile` / `ledger_flush`，日志被清理后保留历史）：新采集器全部工具都没做；错误键 `ledger`、`ledger_write`。
- 逐日的 `projects`（项目路径）、`hours`、`model_hours`：全部工具都没做（对比脚本目前把它们排除在外）。
- 统计页用的缓存：`_cache_dashboard_days`（gemini、grok、zai 的逐日）、`_update_cursor_provider_days`、
  `_merge_grok_bot_provider_days`。
- `_remember_antigravity_quota_usage`（Gemini 扫描顺手给额度页记 Antigravity 用量）。
- `_record_local_quota_readings`（每次主刷新保存额度周期读数和锚点）。

其他命令行模式（App 也在调用）：
- `--dashboard`、`--daily-costs`、`--wrapped`、`--projects`、`--quota-detail`（都读旧脚本的扫描缓存）。
- `--write-sync` 和 `--json` 之后自动写同步快照（`_sync_safe_usage_payload` 去掉账号信息、附 `_dashboard`、`_ledger`、
  `_quota_anchors`、`_range_bounds`）；`--no-sync-snapshot`。
- 价格维护：`--update-prices`、`--auto-update-prices`（`--json` 结束后后台核价 `_schedule_pricing_refresh`）、`--update-unknown`。
- `--import-grok-bot-usage`。
- 不带参数的 SwiftBar 文本输出 `main()`。

第 4 批有意不照搬的副作用：
- DeepSeek Harness 扫描前清理解压缓存目录（`_deepseek_sweep_decompressed_cache`）——采集器只读，清理留给 App 或第 5 批另定。
- 豆包 Work 的 MANIFEST 记忆文件写在旧脚本的缓存目录；新采集器放在自己的 cache_dir。
- 各工具里旧脚本会让整个工具报错的坏数据（合法 JSON 但不是对象、用量字段是非数字字符串等），新采集器只跳过那一行，
  细节见各工具规格的“与旧脚本的不同”。

第 5 批切换时要知道的：
- OpenClaw 的 zstd 压缩事件只能用 Python 3.14 自带的 `compression.zstd`（或第三方 zstandard）解，系统 Python 3.9 上读不了，
  和旧脚本相同；打包成 .pyz 用系统 Python 跑时这部分会缺。
- Prime Agent 旧脚本算了计时但汇总时没用，`perf` 恒为空，新采集器照旧。
- MiniMax 的模型证据存在新采集器的缓存里，缓存规则版本升级或缓存被删会丢掉日志已轮转那部分的证据。
