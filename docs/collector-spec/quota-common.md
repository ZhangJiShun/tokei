# 额度来源：公共口径

本页是 `collector/quotas/` 的公共部分（`__init__.py`、`common.py`、`context.py`）的依据，
各来源自己的事实见同目录 `quota-<来源>.md`。口径与旧脚本 `usage.30s.py` 一致。

## 1. 怎么跑

- 命令行 `--quotas all` 或 `--quotas zed,grok,…` 打开额度查询（默认不查）。全部来源在后台线程里并发跑，
  整体限时 30 秒；没答的来源在 `errors` 里记 `<错误键>: TimeoutError: no answer within 30s`，结果为空字典。
  用守护线程，卡死的查询不会让进程退不出去。
- 某个来源抛异常：`errors[<错误键>] = "<异常类名>: <信息>"`，结果为空字典，其他来源照常。
  错误键：`claude_plan`、`codex_quota`、`grok_quota`、`qwenwork_quota`、`kimi_quota`、其余 `<来源>_quota`。
- 结果位置与旧脚本相同：Zed / Sub2API / Z.ai / Antigravity / Cursor / 千问办公在顶层同名键；
  Devin、MiniMax、Grok Bot 在 `<工具>.quota`；OpenCode Go 在 `opencode.quota`；
  Claude、Codex、Grok、Kimi 拆成工具下的多个字段（见各来源规格）。顶层 `quota_identity` 收各来源的账户指纹。
- 工具用量结果里下划线开头的键是给额度查询用的中间数据，组装完删掉，不输出。
- 只支持 macOS：旧脚本里 Windows / Linux 的凭据位置和 Linux 宿主经标准输入传密钥的通道不搬。

与旧脚本有意不同的地方（对比工具按这些口径比，样本里不算差异）：

- 限时范围：旧脚本只有 `scan_provider_quotas` 里那批来源受 30 秒总限时，Claude 订阅额度、千问办公、
  Kimi、Codex 额度在它外面各自串行跑；新的全部进同一个并发运行器、同一个 30 秒限时。
- 错误键：旧脚本 Codex 额度出错记在 `errors.codex`（和用量扫描共用），新的记 `codex_quota`，
  用量扫描的错误仍在 `codex`，两者不再互相覆盖。
- Cursor 与 Grok Bot 共用一次查询（同一个本机辅助进程）：整体超时时两个错误键
  `cursor_quota`、`grok_bot_quota` 都记；旧脚本只记 `cursor_quota`。

## 2. 开关

每个供应商一个环境变量（`TOKEI_<供应商>_QUOTA`）：`0` 强制关、`1` 强制开；否则看 `~/.tokei/config.json`
的 `<供应商>_quota_enabled`。默认开：Antigravity、Devin；`claude_cli` 和 `opencode_go` 必须配置值严格为 `true`；
其余默认关。密钥类配置：环境变量优先（去空白、空的当没有），其次 `config.json` 同名配置项。

## 3. 数字换算

- 数字：整数、浮点或数字字符串 → 有限浮点；布尔、空、非数字、无穷 → 无。整数：上面结果恰为整数才算。
- 百分比：限制到 0–100，保留 6 位小数。
- 时间：数字大于 1e11 当毫秒；非正数当没有；字符串按 ISO 解析（`Z` 当 UTC）。
- 金额：美元写 `$1,234.50`，其他币种写 `1,234.50 CNY`。
- 额度窗口 = `{id, title, used_pct, reset, window_minutes, detail, usage_known}`，`window_minutes` 只收正数。

## 4. 供应商额度缓存 `~/.tokei/provider_quota_cache.json`

`{"version": 1, "providers": {<供应商>: {"marker", "fetched_at", "quota", "attempted_at"?, "attempt_result"?}}}`，
文件权限 0600，先写临时文件再改名。

- `marker` 是凭据指纹：`sha256("<供应商>\0<凭据各部分>")`，换了账号或密钥就不用旧结果；不存凭据本身。
- 读：指纹对不上、`fetched_at` 比现在晚 5 分钟以上、超过允许年龄 → 不用。允许年龄一般是 300 秒；
  所有窗口都还没到重置时间、且有（非模型专属的）窗口用满时，在抓取后 1 小时内放宽到 1 小时。
- 联网失败时用 1 小时内的缓存兜底，标 `stale: true`、`source: "cache"`；没有可兜底的就把异常抛出去。
- 写：只存 `available` 为真或带非零用量的结果（个别来源允许存“不可用”）。
- 失败记录：`attempted_at` + `attempt_result`（`empty` / `failed`），同一凭据的已存额度保留。

## 5. JSON 请求

- 不跟随跳转（所有来源一律如此）：旧脚本 Codex（订阅、用量、重置卡三个请求）、Kimi、Grok 用 urllib 默认
  打开方式，会先跟随跳转再核对最终地址；新的收紧为不跟随，跳转应答按非 2xx 处理（Grok 照旧记失败、回退缓存），
  避免带着凭据的请求被引到别处。守门测试：`tests/collector/test_quota_common.py` 用本机测试服务返回 302，
  断言拿到的就是 302；另查 `Context.request` 没有开启跳转的参数。
- 目标是本机回环地址时不走系统代理，本机 https 可以不校验证书（本机服务的自签证书）。
- 有请求体时按紧凑 JSON 发，默认 `Content-Type: application/json`；默认 `Accept: application/json`。
- 非 2xx 抛 `RuntimeError("HTTP <码>")`（个别调用要状态码时照样解析响应体）；
  响应超过上限（默认 2 MiB）抛 `ValueError("provider response too large")`，
  不是 JSON 抛 `ValueError("provider response was not valid JSON")`。

## 6. 供应商后台给的逐日用量 → 七个范围

输入 `{日期: {tokens, in, out, cr, cw, reason, cost, requests, models: {模型: {…}}}}`。
`tokens` 缺失或为 0 时用五项之和；负数、非整数当 0；成本负数当 0。模型按显示名合并，
按 token 从多到少、同数按名字排序；成本保留 6 位小数；命中率 = cr ÷ (in + cr + cw) × 100。
后台只给得出最近一段时，今年和全部两个范围标 `coverage`。

## 7. 新旧对比

额度是联网实时数据，不能直接比线上结果。`tests/collector/fixtures/quotas/<来源>/<样本>/` 是录好的样本
（固定时刻、环境变量、HTTP 应答、命令输出、临时 HOME 里的文件），新旧两边各算一遍，
比较返回值、发出的请求、跑过的命令和写下的状态文件：`python3 scripts/collector_compare.py --quotas`。

Codex 额度的上半段（从本机日志里取最新额度读数、逐日逐小时用量）不靠样本，跟着用量对比一起在真实日志上比：
`python3 scripts/collector_compare.py` 末尾的「codex 额度中间数据」一节，新 `codex.scan()["_quota_inputs"]`
对旧 `_codex_core_scan_tracked` 的 `latest_limits` / `g_limits` / `reserve_limits` 和逐日用量。
