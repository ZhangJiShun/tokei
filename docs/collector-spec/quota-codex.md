# Codex 额度

`collector/quotas/codex.py`。没有开关，`--quotas codex` 就查；口径与旧脚本 `usage.30s.py`
（`scan_codex` 的额度部分和 `_compute_locked` 里 Codex 那段）一致。

## 读数从哪来

两份读数，谁新用谁：

1. **日志读数**：Codex 每次用量通知里带 `rate_limits`（形状 `{limit_id, limit_name, primary, secondary,
   credits, plan_type, rate_limit_reached_type}`，窗口是 `{used_percent, window_minutes, resets_at}`）。
   `collector/tools/codex.py` 逐文件记下三种最新的一条，放在工具结果的中间键 `_quota_inputs.limits`
   （见 codex.md 第 8 节）：
   - `codex`：`limit_id == "codex"` 的主额度读数；
   - `any`：任意一条；
   - `reserve`：Reserve 额度（`limit_name` 去空白小写是 `gpt-reserve`，或 `limit_id` 去空白是 `base_model_inference`）。

   全部文件（含没被选为正本的副本）里按时间（ISO 字符串比较，同时间先到先得）取最新。
   没有 `codex` 读数时用 `any`，但 `any` 是 Reserve 的不用。套餐 = 读数的 `plan_type`。
2. **实时读数**：`GET https://chatgpt.com/backend-api/wham/usage`。

`_quota_inputs` 缺失（这一轮没跑 Codex 用量）时按“日志里什么都没有”处理，实时读数照查。

## 凭据

- `~/.codex/auth.json`：`tokens.access_token`（或顶层 / `accessToken`），`id_token` 同理。
  账户 ID：`account_id` 字段 → 访问令牌声明 `https://api.openai.com/auth.chatgpt_account_id` → `id_token` 的同一声明。
- 账户指纹 = sha256(账户 ID，没有就用令牌 `sub`，再没有用令牌本身)；令牌指纹 = sha256(访问令牌)。
  JWT 只解中间段、不验签。
- 请求头：`Accept: application/json`、`User-Agent: Tokei`、`Authorization: Bearer <令牌>`，
  有账户 ID 时加 `ChatGPT-Account-Id`（订阅查询不加）。超时 3 秒，响应上限 256 KiB，不跟随跳转（3xx 按失败）。
- `~/.codex/config.toml` 顶层 `model_provider` 明确不是 `openai`（如 cc Switch 中转）= 第三方 provider：
  不查实时额度并删掉实时缓存，额度、Reserve 额度、套餐、账号都清空（读数时间 `q_updated` 照旧保留）；
  只有 `[model_providers.x]` 段、没把 `model_provider` 指过去的仍算官方。重置卡不受影响（账号级资产）。

## 实时额度

- 关：`TOKEI_CODEX_LIVE_QUOTA=0`（同时关掉登录过期提示和重置卡）；`ctx.local_only` 为真时不联网。
- 返回 → 读数：`rate_limit.primary_window` / `secondary_window` 各换成一个窗口：`used_percent` 转浮点；
  `limit_window_seconds` ÷ 60 四舍五入成 `window_minutes`；`reset_at` 取整，没有时用 现在 + `reset_after_seconds`。
  两个窗口都没有 → 无效响应（按失败）。`limit_id` 固定 `codex`，带上 `credits`、`plan_type`、`rate_limit_reached_type`。
- 缓存 `~/.tokei/codex_quota_cache.json`：`{fetched_at, limits, plan, account_key, auth_key, source: "live"}`。
  5 分钟内、同账户同令牌直接用；读数“用满”时放宽到 1 小时。
  用满 = 没有窗口已过重置时刻，且有窗口 ≥ 100%（或接口给了 `rate_limit_reached_type`，此时以所有未来重置时刻为准）；
  `credits.has_credits` 且余额 > 0 不算用满。
- 失败（网络、非 2xx、非 JSON、太大、无效）：在同一文件记 `last_failure_at`、账户、令牌指纹；
  401/403 记 `auth_expired: true`（其他失败去掉它）。5 分钟内同账户同令牌不再问。
  失败和退避期间用同账户的缓存兜底：5 分钟内，或窗口还没到重置时刻的旧读数也用。
- 实时读数胜出条件：抓取时刻不早于日志读数时刻（日志没时间也算胜出）。胜出时 `q_updated` = 抓取时刻，
  套餐 = 接口 `plan_type`（没有用读数里的，再没有用日志的）；缓存文件里的读数与抓取时刻正对得上时，
  账户指纹放进 `quota_identity.codex`（只有最终有额度读数时才给）。
- `auth_expired`：实时额度开着、不是第三方 provider，缓存里 `auth_expired` 为真且账户、令牌指纹都对得上。

## 换算成输出

- 窗口归类看时长：`window_minutes == 10080`（或没写时长的 `secondary`）是周窗口 → `pw`/`rw`，其余 → `p5`/`r5`。
  新套餐可能只有一个周窗口放在 primary。
- 窗口已翻篇（现在 > 重置时刻）：看重置之后本机又用了多少 token（in 含缓存 + out，主账）：
  0 → 百分比归零、重置时刻清空（确实回满了）；用过 → `*_stale: true`（读数不准）。
  “之后”从重置所在那天的那个整点算起（整点内重置前的也算上，宁多勿少），之后的日子整天算；
  那天没有小时分布就整天算。算这个用的是 `_quota_inputs.days.main`。
- 没翻篇但读数旧：超过 30 分钟（该窗口 ≥ 100% 时 1 小时）→ `*_stale: true`。
- Reserve：`reserve_quota = {used_percent, resets_at, window_minutes, plan, updated, stale}`，
  窗口看 primary 的时长（10080 是周，否则 5 小时），翻篇规则同上（用 `days.reserve`），不按读数年龄标过期。
- 输出字段（`place()` 放进 `result["codex"]`）：`reserve_quota`、`p5`、`pw`、`r5`、`rw`、`q_updated`、
  `p5_stale`、`pw_stale`、`plan`、`account`、`reset_cards`（张数 > 0 才给，否则 null）、
  `auth_expired`（为真才有这个键）。查询整体出错时这些字段为空（stale 为 false）。

## 重置卡

- `GET https://chatgpt.com/backend-api/wham/rate-limit-reset-credits`，同样的请求头。
- 只数 `credits[]` 里 `status == "available"`、`is_supported_by_plan` 不是 false、`expires_at` 能解析且还没过期的，
  → `{count, expires（升序秒）, updated}`。`credits` 不是列表 → 无效响应。
- 状态 `~/.tokei/codex_reset_cards_cache.json`（0600）：`{account_key, auth_key, fetched_at, last_attempt_at,
  next_attempt_at, cards, last_error?}`。换账户整份重来；同账户换了令牌立即重试。
  成功后下次 = min(6 小时后, 最早到期那张 + 60 秒)；老版本存的更晚期限压到成功后 6 小时；
  失败记 `last_error`（401/403 `auth`、404/410 `unsupported`、其他 `request`），6 小时后重试。
  没到时间就用缓存里还没过期的卡。
- 意外异常记进 `errors.codex_reset_cards`（经 `place()`），其余字段照常。

## 账号

- `account = {email, subscription_until}`：第三方 provider 或解不出 `id_token` → null；
  邮箱必须含 `@`，两项都空 → null。
- 订阅到期日先看 `id_token` 的 `chatgpt_subscription_active_until`；缺失或已过（令牌只是登录那刻的快照），
  问 `GET https://chatgpt.com/backend-api/accounts/check/v4-2023-04-27?timezone_offset_min=0`：
  `accounts[<账户 ID>]` → `accounts.default` → 第一个对象，取 `entitlement.expires_at`。
- 状态 `~/.tokei/codex_subscription_cache.json`：`{account_key, last_attempt_at, until}`。
  缓存的日期没过期就直接用；`local_only` 只读缓存；查过 30 分钟内不再问；查不到也记下尝试时刻。
  `TOKEI_CODEX_SUBSCRIPTION_LOOKUP=0` 关掉查询。

## 与旧脚本的差别

- 旧脚本缓存文件内容不是对象时会让整个 Codex 采集出错，新代码按空缓存处理。
- 旧脚本 `rate_limits` 不是对象（但非空）时会让那个日志文件解析出错，新代码跳过这条读数。
- 旧脚本跟随跳转后核对最终地址必须是 chatgpt.com，新代码不跟随跳转（3xx 直接按失败），效果相同或更严。
- 账本（日志被清理后保留的历史）这一批不做：算“重置后又用了多少”只看现存日志，只影响最近一周内日志被删的情况。
- Windows / Linux 的路径不搬。
