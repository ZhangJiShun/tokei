# Kimi Code 额度

`collector/quotas/kimi.py`，错误键 `kimi_quota`。默认就查（有凭据即可），`TOKEI_KIMI_LIVE_QUOTA=0` 关掉。

## 凭据和地址

- 目录：`TOKEI_KIMI_DIR`、`KIMI_CODE_HOME`、`KIMI_SHARE_DIR` 第一个非空的；都没有时依次试 `~/.kimi-code`、`~/.kimi`
  （按真实路径去重）。凭据 `<目录>/credentials/kimi-code.json`，取第一个 `access_token` 非空的文件。
- `expires_at` 秒或毫秒（大于 1e11 当毫秒），现在 ≥ 过期时刻算过期。**只读不代刷**（refresh_token 会轮换），
  过期时不发请求。账户指纹 `auth_key` = `sha256(access token)`。
- 接口：`KIMI_CODE_BASE_URL`（去空白），默认 `https://api.kimi.com/coding/v1`。必须 https、有主机名，
  不带用户名密码、查询串、片段。路径（去尾部 `/`）以 `/usages` 结尾原样用；以 `/coding/v1` 结尾补 `/usages`；
  以 `/coding` 结尾补 `/v1/usages`；其余补 `/coding/v1/usages`。
- 请求：`GET`，`Accept: application/json`、`User-Agent: Tokei`、`Authorization: Bearer <token>`，限时 3 秒，
  响应上限 256 KiB，不跟随跳转（跳转按失败算，令牌不跟去别处）。

## 回答 → 两格额度

- 新写法 `usages`：5 小时格 `limit_5h`，订阅格依次取 `limit_month_total`、`limit_month`、`limit_7d` 第一个可用的。
  每格 `used_ratio`（0–1，可以是字符串；负数、非有限数不要；大于 1 按 1）× 100 = 已用百分比，`reset_time`/`resetTime`（ISO）= 重置。
- 老写法补缺：5 小时格取 `limits[]` 里窗口（`duration` × `timeUnit` 分/时/天/周）等于 300 分钟的第一条的 `detail`；
  订阅格取 `usage`。`{limit, used, remaining}`：缺 used 时 = limit − remaining；limit ≤ 0 不要；
  百分比限 0–100；重置取 `resetTime`/`reset_time`/`resetAt`/`reset_at`。
- 两格都没有 → 回答无效。套餐 = `user.membership.level`，`user_id` = `user.userId`。

## 缓存 `~/.tokei/kimi_quota_cache.json`

成功时整份写 `{fetched_at, limits, plan, user_id, auth_key, source: "live"}`；失败时记 `last_failure_at`
（令牌不同就先清空旧内容）。只用同一 `auth_key` 的存档。

1. 5 分钟内的存档直接用（任一格用满且没到重置时刻时放宽到 1 小时；任一格已过重置时刻则不放宽）。
2. 令牌过期、或同一令牌 5 分钟内失败过 → 不请求，走兜底。
3. 请求失败（网络、非 2xx、太大、不是 JSON、回答无效）→ 记失败，走兜底。
4. 兜底：5 分钟内的存档，或只要还有一格没到重置时刻、不论多旧都用。

## 输出

`fetch` 返回 `{p5, pw, r5, rw, p5_stale, pw_stale, q_updated, plan, _identity}`，没有读数时为 `{}`：
- `p5`/`r5` = 5 小时格的百分比和重置，`pw`/`rw` = 订阅格。
- 过期标记：重置时刻已过（窗口翻篇，读数必然失真；Kimi 按调用次数计，没法用本机用量证明已回满），
  或读数超过 30 分钟没更新。
- `q_updated` = 读数抓取时刻（整数秒）；`_identity` = 缓存里正好记着这份读数时的 `auth_key`。

`place` 放进 `result.kimicode` 的 `p5/pw/r5/rw/q_updated/p5_stale/pw_stale/plan`（没有读数时为空和 False，
与旧脚本 `_kimi_quota_values(None)` 一致），指纹进 `quota_identity.kimicode`。`ranges` 属于用量部分。
