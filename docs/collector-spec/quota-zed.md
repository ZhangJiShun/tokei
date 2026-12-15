# Zed 额度

`collector/quotas/zed.py`。默认关，`TOKEI_ZED_QUOTA` / `zed_quota_enabled` 打开。

## 凭据和地址

- 用户 ID：`TOKEI_ZED_USER_ID` 或 `zed_user_id`；访问令牌：`TOKEI_ZED_ACCESS_TOKEN` 或 `zed_access_token`。
- Zed 设置文件：`TOKEI_ZED_SETTINGS` / `zed_settings_path`，默认 `~/.config/zed/settings.json`。
  `server_url`（默认 `https://zed.dev`，去尾部 `/`）和 `credentials_url`。
- 官方服务器（`https://zed.dev`、`https://staging.zed.dev`）查 `https://cloud.zed.dev/client/users/me`；
  自建服务器查 `<server_url>/client/users/me`，且 `credentials_url` 若给了必须就是这台服务器，
  地址必须是 https、有主机名、不带用户名密码、查询串和片段，否则不查（不把凭据发给别处）。
- 请求头：`Authorization: <用户 ID> <令牌>`，`User-Agent: Tokei/1.0`（Zed Cloud 拒收 urllib 默认 UA）。
- 缓存指纹：`zed` + 用户 ID + 令牌 + 服务标识（`credentials_url` 或服务器地址）+ 接口地址。

## 返回字段 → 窗口

- `plan.usage.edit_predictions`：`limit`（或 `limit.limited`）为 `unlimited` → “Edit Predictions” 0%、说明 Unlimited；
  否则 limit > 0 时 用量 = min(used, limit)，百分比 = 用量 ÷ limit，说明 `<用量> / <limit> predictions`。
- `plan.subscription_period.started_at / ended_at`：都有且结束晚于开始 → “订阅周期”窗口，
  已用 = 已过去的比例，重置 = 结束时刻，窗口长度 = 分钟数。
- `plan.has_overdue_invoices == true` → “账单”行，用量未知，说明 Overdue invoices。
- 明细：`user.name`（账号）；`organizations[]` 里 id、名字和 `plans_by_organization[id]` 都有的组织逐个列出，
  默认组织标“当前组织”。套餐名：组织套餐去重后用 ` + ` 连接，没有就用 `plan.plan_v3`。
  套餐 ID 有固定中文/英文名对照，不认识的按下划线拆词首字母大写。
- `account = user.github_login`，`source = "zed-cloud"`，`updated` = 查询时刻。
- `available`：有窗口、或 `plan` 非空、或有组织套餐。

## 缓存

公共缓存规则（见 quota-common.md 第 4 节）：300 秒内直接用缓存；联网失败用 1 小时内的缓存兜底。
