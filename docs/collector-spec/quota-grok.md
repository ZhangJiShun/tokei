# Grok 额度

`collector/quotas/grok.py`，错误键 `grok_quota`。本机日志每次都读；联网（CLI 和账单接口）要打开实时额度：
`TOKEI_GROK_LIVE_QUOTA`（`0` 关 / `1` 开），否则看 `config.json` 的 `grok_live_quota_enabled`，默认关。

## 位置和凭据

- Grok 目录：`GROK_HOME`，默认 `~/.grok`（`~` 展开、转绝对路径）。
- 登录文件 `<Grok 目录>/auth.json`：取第一个键名（`::` 前、去尾部 `/`）为 `https://auth.x.ai`、
  值里 `key` 或 `access_token` 非空的条目（企业 SSO 等别的签发方跳过）。`expires_at`（ISO）离现在不足 60 秒算过期。
  **只读不代刷**：refresh_token 会轮换，抢刷会把 Grok CLI 自己的登录顶掉。
- 账户指纹 = `sha256(access token)`，放读数的 `_identity`，组装时进 `quota_identity.grok`（64 位十六进制才放）。

## 三个来处

1. **Grok CLI**：`<Grok 目录>/bin/grok` 或 `~/.grok/bin/grok`（普通可执行文件）且 `auth.json` 存在时，
   跑 `grok usage --json`（工作目录 = Grok 目录，环境只带 HOME/TMPDIR/LANG 等少数变量 + `PATH=默认`、
   `GROK_HOME`、`NO_COLOR=1`，限时 7 秒，输出超过 32 KiB 不要）。
   回答 `{"status": "ok", "usedPercent", "resetsAt", "period": "weekly"|"monthly", "plan"}`：
   百分比 0–100、重置时刻在将来、周期认得才算数；套餐名可打印且 1–80 字才留。
   结果 `{available, pct, reset, window: week|month, plan, products: [], source: "cli", updated, stale: false}`。
   存在供应商额度缓存的 `grok_cli` 下，指纹 = `sha256("grok-cli-quota-v1\0<程序路径>\0<auth.json 路径:修改时间纳秒:大小>")`；
   跑命令前后 auth.json 变了（CLI 续期或换号）就不存。5 分钟内、还没过重置时刻的读数直接用；
   5 分钟内问过（`attempted_at`）就不再跑，用 1 小时内、还没过重置时刻的读数（标 stale）。
2. **账单接口**：`GET https://cli-chat-proxy.grok.com/v1/billing?format=credits`，
   请求头 `Accept: application/json`、`User-Agent: Tokei`、`Authorization: Bearer <token>`，限时 3 秒，响应上限 1 MiB，
   不跟随跳转（跳转按失败算，令牌不跟去别处）。回答的 `config` 按下节换算，套餐 = `subscriptionTier` 或 `plan`，`source: "live"`。
3. **本机日志**：`<Grok 目录>/logs/unified.jsonl` 尾部 2 MiB（从中间开始时丢掉第一行），
   找 `msg == "billing: fetched credits config"` 且 `ctx.config` 是对象的行，取 `ts` 字符串最大的一条
   （非字符串 `ts` 只在还没有可比时间戳时被顶掉）。套餐 = `ctx.subscriptionTier` 或 `ctx.plan`，
   `updated` = 该行 `ts`，`source: "log"`。

## 账单配置 → 读数

- 重置 = `currentPeriod.end` 或 `billingPeriodEnd`（ISO）。
- 百分比 `creditUsagePercent`：缺这个键时（protobuf JSON 省略 0 值），只有 `isUnifiedBillingUser == true`
  且账期有开始和结束时才当 0%，否则读不出；值为空、不是数、非有限数都读不出。限制到 0–100。
- `productUsage[]`：名字取 `product` 或 `name`（空的跳过），`usagePercent` 限 0–100，读不出为空。
- 窗口：`currentPeriod.type` 含 `WEEKLY` → week，含 `MONTH` → month，其余 week。
- 套餐：给定的套餐名，否则 `config.subscriptionTier` / `config.plan`。`stale` = 重置时刻已过。

## 取舍顺序

1. 实时开着：CLI 有新鲜读数就用；否则看自己存的读数（`~/.tokei/grok_quota_cache.json`
   `{fetched_at, source, quota}`）——同一令牌、5 分钟内（用满且没到重置时刻放宽到 1 小时）的 live 读数直接用；
   没有令牌、令牌过期（返回兜底或 `{"auth_expired": true}`，不敲接口）、同一令牌 5 分钟内失败过（`last_failure_at`）都不请求；
   请求成功就存下（带 `_identity`）。401 → 兜底或 `{"auth_expired": true}`；其他失败记 `last_failure_at` 后兜底。
   兜底 = CLI 的旧读数，或同一令牌 5 分钟内的存档，标 stale。
2. 实时结果有百分比、且（不过期，或日志没有/日志也过期）就用实时结果。
3. 日志读数没过期就存进 `grok_quota_cache.json`（会盖掉实时存档）。日志有读数就用日志；
   否则用 1 小时内存下的读数（`source: "cache"`，stale）。拿日志或旧读数顶上时去掉 `_identity`，
   原是实时读数的标 stale；实时开着却只能给本地值时加 `auth_expired: true`。都没有 → `{}` 或 `{"auth_expired": true}`。

## 输出位置

`result.grok`：`pct`、`reset`、`plan`、`products`（空时 `[]`）、`window`、`source`、`q_updated`（= `updated`）、
`stale`、`auth_expired`（布尔）。`ranges`、`model` 属于用量部分。
