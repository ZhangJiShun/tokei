# 历史账本与逐日附加数据（第 5 批 A）

新采集器对应旧脚本的 `ledger_reconcile` / `ledger_flush`，加上每个工具逐日的 `hours`、`projects`、版本号，
以及账号额度逐日表。代码在 `collector/core/ledger.py`、`collector/core/provider_days.py` 和各工具模块里。

核心要求只有一条：**用户机器上多年的历史账本，换成新采集器后一个数都不能少、不能重复算。**
所以文件位置、格式、合并规则、来源编号的算法都与旧脚本逐字相同；新旧交替运行也互相认得。

## 1. 文件与格式

- `~/.tokei/ledger.json`（`TOKEI_HOME` 可改目录；`--ledger-file` 指定别处；`--no-ledger` 完全不碰账本）。
- 紧凑 JSON：`{"v":1,"tools":{工具键:{日期:当天记录}},"<工具>_schema":整数,"<工具>_unpriced_schema":整数,"_restore_generation":字符串}`。
  逗号冒号后无空格、不允许 NaN。工具键与输出里的工具名只有一处不同：Qoder IDE 的账本键是 `qoder_ide`。
- 旁边有 `ledger.json.lock`（写盘时的文件锁）和 `ledger.json.bak.1`～`.3`（最近三份备份，一小时内最多轮转一次，
  只有校验通过的账本才会进备份）。
- 日期键只收 `2025-01-01` 到「明天」之间的；范围外的天不存。

## 2. 当天记录

通用 token 账：`in out cr cw reason cost cost_cny credits models hours perf sessions projects` 等；
各工具另带自己的版本号字段（`_cost_version`、`_ledger_version`、`_role_pricing_version`、`_accounting_version`、`_updated`）。
带"来源快照"的工具另有 `_sources`：`{sha256(来源标识): 该来源当天的贡献}`，来源标识是会话 ID、文件名或事件 ID，
**每个工具的标识写法必须与旧脚本一致**（否则旧账本里的来源会被当成"另一批"，历史重复计入）。

## 3. 对账（`Ledger.reconcile(tool, 实时逐日, 来源快照)`）

1. 没有来源快照的工具：按天取高水位。实时那天的版本号不低于账本、合计也不低于账本时，用实时的覆盖账本；
   否则保留账本里的那一天。账本里有、实时没有的天原样保留（日志被清理后的历史）。
2. 有来源快照的工具：账本里已有的来源，本轮没出现的原样保留，本轮出现的用新的替换，再重新求和；
   旧版没有来源的记录并入 `legacy` 余额。Claude（口径版本 ≥ 2）和 Codex（≥ 7）的新口径可以比账本小——它们的旧口径算多了。
3. `_sources` 只留 45 天，更早的天只保留合计。
4. 对每个工具每次调用都会在账本里占一个空位（`touch`），所以没数据的工具也有键。
5. 工具内部的整体迁移在对账前做：Qoder CLI 的账本口径升级时重建一次（`prepare_qodercli`）；WorkBuddy、Pi、Qwen Code 按现价
   重算一次旧版"猜价"的成本（`prepare_unpriced`）；Codex 的混账迁移、Copilot 旧日记录升级。

## 4. 落盘（`Ledger.flush`）

- 只有今天变了时，距账本文件上次修改不到 600 秒不写；其余变化（历史天、迁移）立即写。
- 持文件锁（最多等 60 秒），**重新读一遍磁盘上的账本**再按天并入，所以两个进程同时跑不会互相覆盖；
  `_restore_generation` 变了（用户恢复过账本）就以磁盘为准；schema 迁移以最新的为准。
- 先写临时文件再改名，进程被杀不会留下半份账本。
- 失败信息：`errors.ledger_write = "账本写入失败,本轮历史用量未保存: …"`；本轮结果照常输出。
- 打开时账本读不出来（JSON 坏了、版本不认识、数值非法）：`errors.ledger = "LedgerReadError: …"`，本轮只读日志、**不写盘**，
  原文件原样留给用户恢复。
- 账本文件不存在时，采用本机设备在同步目录里那份校验通过的快照里的 `_ledger`（换机后接回历史）。

## 5. 与旧脚本有意不同的地方

1. `model_hours`（`{模型: 24 个整数}`）：旧脚本把它当普通列表取并集，会生成过不了自己校验的账本；新模块逐小时相加。
   本机账本里 `model_hours` 全为空，不受影响。
2. 落盘时发现磁盘账本读不出来：旧脚本抛异常；新模块返回 `ledger_write` 错误、不写盘。
3. 迭代顺序固定（同成本的模型行按名字排）：旧脚本依赖集合顺序，同分时每次运行可能不同。

## 6. 账号额度逐日表（`core/provider_days.py`）

旧脚本把 Cursor、z.ai、Grok Bot 三家的逐日用量记在旧扫描缓存的三个键里。新采集器写
`~/.tokei/provider-days.json`：`{"cursor"|"zai"|"grok_bot": {日期: 当天}, "_cursor_account": 账号标识}`（统计页命令读它）。
**文件不存在时，从旧扫描缓存（`~/.tokei/cache/scan_cache.d/manifest.json` 指向的三份）原样接过历史**，之后不再碰旧缓存。

- Cursor：查询前后是同一个账号才采用这次的逐日；没开启或账号对不上就清空；这次没取到而账号没变，保留上次的。
- z.ai：每次整份替换成这次额度结果里的逐日。
- Grok Bot：并进历史、不删旧的；这次某天的合计比已存的少（旧采集器换掉过事件文件）就不覆盖，
  除非这次是完整查询且那天不早于 `complete_from_day`。合并后的天再算出输出里的 `usage` 和 `usage_fetch.latest_*`。
- 只在命令行正式运行（带账本）且查了对应额度来源时更新；写失败记 `errors.provider_days`。
- 手动导入的账单：`grok_bot_exports/<账号标记>.json` 在读出时并入逐日表（`grok_bot_import.days_with_exports`），
  同一天导出的 token 合计更大才采用导出的，只补缺口、不叠加，也不写回 `provider-days.json`。
  两处用到：上面算输出里的 `usage` 和 `usage_fetch.latest_*` 时，以及统计命令读逐日表时（`commands/inputs.gather`）。
- 不做：Windows 下按账号分的缓存键（新采集器只有 macOS）。

Gemini、Grok 的逐日表旧脚本也塞进缓存（`_gemini_dashboard_days`、`_grok_dashboard_days`）给统计页读：新采集器的统计页命令直接
用 `--with-days` 的逐日表，不需要这两份副本，所以不另存。

## 7. 没在本批做的

- `_record_local_quota_readings`（每次主刷新保存额度周期读数和锚点）和 `_remember_antigravity_quota_usage`
  （Antigravity 逐次用量）：它们的实现已经在第 5 批 B 的 `--quota-detail`（`quota_cycles.record_anchor`、
  `quota_detail.remember_antigravity_usage`）里，并且写同一个 `quota_cycles.json`、`antigravity_quota_usage.json`。
  两边各写一份会各自演化，所以这里不重复。**切换 App 时必须在主刷新后调一次那两个函数**（旧脚本是每次主刷新都做，
  详情页关着时也要记住额度耗尽和回满）——这一项记在 `coverage.md`。
- 把整个账本做进同步快照（`_ledger`）：属于第 5 批 C。

## 8. 验证

- `scripts/collector_compare.py`：逐日（含 `projects`/`hours`）和范围零差异；`--ledger-seed 账本 [--drop-before 日期]`
  是账本场景：以旧脚本写出的账本为起点，删掉一部分日志，新旧各跑一次，比范围结果和写回的账本，再热跑一次确认文件不再变。
- `tests/collector/test_ledger.py`：账本核心的单元测试，期望值来自旧脚本在同一输入上的结果
  （夹具 `tests/collector/fixtures/ledger/`）。永久测试不依赖旧脚本（旧脚本将被删除）。

## 9. 审查后补充

- `--with-days` 输出的逐日表去掉了账本内部的 `_sources`（Claude、Codex 主账与 Reserve）。
- `provider-days.json` 文件在但读不出来时，本轮不更新、不用旧缓存覆盖，报 `errors.provider_days`；Cursor 认不出账号（异常）时保留上次的逐日表。
- Gemini 里旧脚本的 `_reprice_antigravity_ledger`（价格或角色口径再升版本时，对账本里已归档的 Antigravity 天重算成本）本批没做；
  当前账本已是最新口径，没有影响，下次升口径前要补。
- `--ledger-file` 取绝对路径。
