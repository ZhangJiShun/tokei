# 查询命令：统计页、回顾页、项目足迹、额度周期详情

App 在主刷新（`--json`）之外还会调用几个命令行模式。旧脚本里它们读的是旧脚本自己的扫描缓存；新采集器不再有那份缓存，
改成读各工具的**逐日表**（`--with-days` 的输出）、**账本**和几份额度状态文件，加工成同样的 JSON。
代码在 `collector/commands/`，命令行入口在 `collector/__main__.py`（`--dashboard`、`--daily-costs`、`--wrapped`、
`--projects`、`--quota-detail`，统计类命令带 `--period`）。

## 1. App 怎么调用

| 命令 | 调用方 | 读哪些字段 |
|---|---|---|
| `--dashboard --period all\|1d\|7d\|30d\|365d` | `DashboardRepository`（统计页），超时 90 秒 | `daily`（逐日各工具成本与 token）、`models`、`provider_models`、`wrapped` |
| `--projects` | `ProjectTrailView`（项目足迹页），超时 90 秒 | 数组，每项 `path name last_active sessions tokens cost cost_cny top_model tools ports` |
| `--quota-detail` | `QuotaDetail`（额度周期详情），超时 30 秒 | `daily`、`cycles`、`devices`、`missing`、`now` |
| `--daily-costs`、`--wrapped` | 旧脚本里存在；`--dashboard` 就是两者合并，App 目前不单独调用 | 与 `--dashboard` 里对应部分相同 |

输出逐字段与旧脚本一致（key、取整、排序都一样），所以界面一行不用改。

## 2. 输入：逐日表、账本与附加字段

命令不扫日志。输入是 `Inputs`（`commands/inputs.py`）：

- **各工具的逐日表**：采集器 `--with-days` 的 `days`（Codex 另有 `reserve_days`）。每天的 token、成本、分模型明细。
- **账本**：旧账本形状 `{"tools": {名字: {日期: 当天}}}`，读 `~/.tokei/ledger.json`，只读。日志被清理后历史由它补回。
  账本名与工具名只有一处不同：Qoder IDE 在账本里叫 `qoder_ide`。
- **账号额度逐日表**：`~/.tokei/provider-days.json`，`{"cursor"|"zai"|"grok_bot": {日期: {tokens, cost, models}}}`，
  只给 `--dashboard`/`--daily-costs` 的 `provider_models` 和 Grok Bot 模型行用。
- **附加字段**（逐日明细那一块提供，缺了就当没有；这一块不在本批实现）：
  - 天表里的 `hours`：24 个整数，当天每小时的 token（回顾页的作息、永动机/夜猫子成就）。
  - 天表里的 `projects`：`{项目路径: {tokens, cost, cost_cny, models: {模型原名: token}, sessions: [会话标识]}}`。
    没有项目路径的用量放在 `""` 键下（回顾页的项目排行把它记在工具的缺省名下，如「Kimi Code」、Claude 记成「?」）。
    token 按各工具自己的口径数（Muse Code 的推理并进输出、OpenClaw 同理，其余是 输入+输出+缓存读写+推理）。
  - 某天只有会话、没有 token（所以逐日表里没有这一天）时，项目放在工具输出的 `project_days`（`{日期: {"projects": {…}}}`）。
  - `projects` 读哪些工具：Claude、Codex、Pi、Prime Agent、Kimi Code、Muse Code、Command Code、WorkBuddy 国内/国际版、
    CodeBuddy、DeepSeek Harness、Copilot、Devin、MiniMax Code、Hermes、OpenCode、MiMoCode、Grok。
    只有其中 Claude、Kimi Code、Muse Code、Command Code、WorkBuddy 三版、DeepSeek Harness 进回顾页的「项目排行」，
    其余只贡献每日项目名。
  - `hours` 读哪些工具：Claude、Codex（主账和 Reserve）、Gemini、Grok、Hermes、OpenClaw、OpenCode、ZCode、MiMoCode、Devin、
    MiniMax Code、Qwen Code、Kimi Code、Muse Code、Command Code、Pi、Prime Agent、WorkBuddy 三版、DeepSeek Harness、
    Qoder 四个。

**落地方式**：上面的 `projects` 字典不放在天表里（天表的 `projects` 是账本格式的项目名列表），而是各工具单独输出
`project_usage_days`（`{日期: {项目路径: …}}`，以 days 结尾，只在 `--with-days` 出现、不进账本）；`Inputs` 构造时把它
换进每天的 `projects`，没有用量的那天放进 `project_days`，命令代码不变。`hours` 直接在天表里。
对比脚本默认仍注入旧缓存算出的这两样来验证加工逻辑；`--diagnose-extras` 逐个工具对照新采集器自己给的是否一致，
`--no-inject` 用新采集器的真实输出跑全部命令。

## 3. `--daily-costs`（统计页的逐日成本与模型行）

`--period` 取起点：`1d` 今天，`7d` 本周一，`30d` 本月 1 号，`365d` 今年 1 月 1 日，其余（含 `all`）不限。早于起点的天不算。

逐日行（每天一行，按日期排）：每个工具一列成本（保留 2 位小数）、`total`（各列之和）、各工具的 token 分项
（`c_*` Claude，`x_*` Codex，`xr_*` Codex Reserve，`p_*` Pi，`pa_*` Prime Agent，`w_*`/`wa_*`/`cb_*` WorkBuddy 国内/国际/CodeBuddy，
`d_*` DeepSeek Harness，`q_*` Qwen Code，`g_*` Grok）、`cb_credits`（保留 3 位）、`tokens`（当天全部工具的 token 总数）、
`cost_cny`、`cny_by_tool`。

每个工具怎么进：
- 成本与分项列直接取该工具当天的值；`tokens` 各工具口径不同：Claude 输入+输出+缓存读写；Codex 输入+输出（输入已含缓存）；
  Gemini 未缓存输入+缓存+输出+思考；Muse Code、OpenClaw 不算 `reason`（推理已在输出里）；Qoder 工作台/IDE 输入+输出；其余 输入+输出+缓存读写+推理。
- Kimi Code、Qoder 系、Copilot 没有成本列（Copilot 只能靠账本补进来）。
- Codex 主账/Reserve 的天表先和账本合并：账本那天的体量（所有数值字段之和，不含成本）不小于实时的，就整天取账本。
- **账本高水位合并**（所有工具）：逐工具逐日，成本列取「实时与账本较大值」；token 只补「账本口径 token 超出实时」的差额，绝不相加。
  账本 token 口径 = `in+out+cr+cw+reason+thoughts`，Codex/OpenClaw/Muse Code 不含 `reason`。账本里没有的字段忽略。
- 模型行：按「显示名 (工具名)」聚合（Claude 不带括号），按成本降序、同成本按 token 降序；成本和 token 都为 0 的不列。
  Codex 没有任何模型行但总成本大于 0 时补一行「GPT-5.5 (Codex)」，Reserve 同理补「Luna Reserve (Codex Reserve)」。
  每行带 `cost_per_k`（成本 ÷ 每千输出 token，3 位）、`out_ratio`（输出占比，1 位）、`cost_cny`。
- Grok Bot 与账号额度（Cursor、z.ai）的模型行来自账号额度逐日表，按 token 降序，`provider_models` 单独列。
- 人民币只统计原生人民币计价的 DeepSeek Harness 和 OpenCode；账本里带 `cost_cny` 的天优先于实时。

## 4. `--wrapped` 与 `--dashboard`

`--wrapped`：总 token、总成本、活跃天数、连续天数（最长/当前；当前只在最近活跃日是今天或昨天时才算）、最忙的一天和前三天（带当天
前三个项目名）、最常用模型、24 小时与星期分布、项目排行（前 8）、夜猫子占比、成就列表。口径要点：
- 每天的 token/成本先取实时，再与账本逐日取较大值（天级整取，不相加），所以被清理的历史天仍计入总量、活跃天、连续天。
- 最常用模型、24 小时分布、星期分布、项目排行只看实时数据，不看账本。
- 每日项目名 = 各工具 `projects` 里有路径的项目名 ∪ 项目排行里各工具的缺省名 ∪ 账本里归档的项目名列表。
- 成就按最高档给出（token 里程碑、成本里程碑、连续打卡、单日爆发、项目维度、作息、资历），文案与阈值与旧脚本一致。
`--dashboard` = `--daily-costs` 的输出再加一个 `wrapped` 字段，同一个 `--period`。

## 5. `--projects`（项目足迹）

按项目路径聚合各工具 `projects`：会话数（各天各工具的会话标识去重）、token、成本、最近活跃日、用得最多的模型
（显示名带「(工具名)」后缀）、用过哪些工具、正在监听的本地端口（`lsof` 找监听进程，按工作目录归到最深的匹配项目，
只认 1024–65535 端口，Windows 不查）。Kimi Code 不记成本。按最近活跃日倒序，**同一天活跃的项目按路径倒序**
（旧脚本按日志读取顺序，不稳定，界面本来就只按日期分组，这是有意的小差异）。

## 6. `--quota-detail`（额度周期详情）

输出 `{daily, cycles, devices, missing, now}`：

- **额度数据**：优先用 `~/.tokei/last_usage.json`（一分钟内写的、claude/codex/grok 都在）；否则重新采一遍额度（联网）。
  重新采时若 Claude 账号读数不足两个，用 `claude_accounts.json` 补账号摘要；直接用 last_usage.json 时不补（与旧脚本一致）。
- **周期**：一个周期 = 两次「余量 100%」之间，起点取重置时刻往前一周（月窗口往前一个日历月）。重置时刻会不定期重锚，历史边界推不出来，
  只能观测一次记一次，记在 `~/.tokei/quota_cycles.json`（锚点）。本命令会把本机这轮读到的读数记进去（读改写加文件锁），
  对端设备的锚点只并进内存用来渲染，不回写。分钟快照 `quota_history.json` 用来补漏采的历史峰值。
- **各设备的账本**：本机账本加同步目录（`config.json` 的 `sync_dir`，默认 `~/.tokei/sync`）里其他设备的快照（跳过自己那份）。
- **窗口内的 token 与成本**：整天取账本；首尾半天，本机优先用带时间戳的事件（Claude、Codex 的逐次请求），
  对端和 Grok 用 `hours[24]` 或按覆盖小时数折算（`approx` 为真）。事件的 token 总量与账本对得上才算数；成本同样，
  对不上就按「当天成本 × 窗口内占比」折算。
- **Claude 多账号**：两个以上账号时，周期按账号各切各的（锚点键 `claude@<组织 ID>`），token 按换号时间线、文件自带组织标记、
  子任务继承主会话的顺序分给账号，归不了的记「未知」；日志保留期之前的周期 `tokens_known` 为假；token ÷ 已用% 偏离中位数三倍以上标 `suspect`。
- **Antigravity**：周窗口的锚点来自额度读数；窗口内用量来自会话库里逐次生成的记录，单独存在 `antigravity_quota_usage.json`
  （按稳定标识去重，保留约一年，日志被清理后还在）。
- **事件来源**：`quota_events.EventSource` 读 Claude、Codex、Gemini 自己的增量缓存（先跑过 `scan` 缓存才是新的），
  口径与各工具逐日汇总一致（Claude 先把 cost-state 换算成侧调用再全局去重；Codex 只认正本文件、跳过复制来的开头）。

## 7. 与旧脚本的有意差异

1. 项目足迹同一天活跃的项目排序按路径（见第 5 节）。
2. 额度详情里 Codex 周期（有半天落在窗口里的）的 `cost`：旧脚本缓存里每次请求的成本是解析当时按当时价格估的，
   和账本里留的历史高水位成本一致，半天窗口就用它；新采集器没有这份解析时的成本，按**当前价格**重算每次请求
   （与逐日成本同一套），价格变过的模型（例如 gpt-6-luna 降价后同一次请求只值一半）和账本对不上时，改按「当天成本 × 窗口内 token 占比」折算。
   本机真实数据上 9 个 Codex 周期的 `cost` 有差（相差在几美元到十几美元，token、用量百分比、周期边界全部一致）；对比脚本把
   Codex 周期的 `cost` 单列统计，其余字段零差异。
3. 逐日表里读不到的坏数据（非数字字段）当 0 处理，不让一条坏记录拖垮整页。
4. Codex 的项目路径：旧脚本只给最近一段时间的会话补工作目录，更早的记在 `""` 下；新采集器每个会话都从文件头的
   `session_meta` 读出工作目录（读到一次记进缓存）。本机真实数据上 23 天的项目归属不同，token、成本、模型、会话完全一致，
   项目足迹能认出更早的项目。
5. Prime Agent 同一记录 ID 重复写入时，旧脚本主刷新按 ID 去重、统计页却把重复的算两遍；新采集器统计页也按 ID 去重，
   和主刷新一致。
6. WorkBuddy 系列逐日的 `hours`：旧脚本逐日表里是全 0 占位（真实小时分布只在账本来源快照里），新采集器填真值。
7. 数据库型工具（Devin、MiniMax、Hermes、OpenCode、Copilot）分到项目上的 `cost_cny` 记 0，和旧脚本相同。

## 8. 验证

- `scripts/collector_compare_commands.py`：把本机日志克隆进临时目录，旧脚本扫一遍后用它自己的函数出结果，新采集器扫同一份快照出结果，
  逐字段比较 `--daily-costs`、`--wrapped`、`--dashboard`（五个统计范围）、`--projects` 和 `--quota-detail`（额度读数用录好的一份、时间冻结、
  状态文件各用一份相同的副本）。`hours`/`projects` 由旧缓存按第 2 节形状注入。
- `tests/collector/fixtures/commands/`：没数据的工具（Kimi Code、Muse Code、Command Code、Qwen Code、Copilot 等）用脱敏样本；
  `expected.json` 是旧脚本在同一份样本上的输出；`tests/collector/test_commands.py` 核对。样本由 `scripts/make_command_fixtures.py` 生成。
