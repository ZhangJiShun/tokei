# Sub2API 额度

`collector/quotas/sub2api.py`。默认关，`TOKEI_SUB2API_QUOTA` / `sub2api_quota_enabled` 打开。结果在顶层 `sub2api`。

## 凭据和地址

- API Key：环境变量 `SUB2API_API_KEY` 或配置 `sub2api_api_key`；站点地址：`SUB2API_BASE_URL` 或 `sub2api_base_url`。
  （这两个环境变量没有 `TOKEI_` 前缀，与旧脚本相同。）
- 地址只收 https，或本机回环地址（127.0.0.1、::1、localhost）上的 http；不能带用户名密码、查询串、片段。
- 接口地址：站点路径去掉尾部 `/`，不以 `/v1` 或 `/v1/usage` 结尾就补 `/v1`，再补 `/usage`；
  查询串 `days=30&timezone=<时区>`。时区：`TZ` 环境变量 → `/etc/localtime` 指向的 zoneinfo 名 → Python 给的时区名 → `UTC`。
- 请求头 `Authorization: Bearer <Key>`，超时 15 秒。
- 缓存指纹：`sub2api` + Key + 接口地址。

## 返回字段 → 窗口

- `isValid == false`：当作 Key 被拒，抛 `PermissionError`（有 1 小时内的缓存则兜底）。
- 金额单位 `unit`（默认 USD）。每个窗口：用量和上限都是数字且上限 > 0 才出，百分比 = 用量 ÷ 上限，
  说明 `<用量> / <上限>`（按金额格式）。
- 有 `subscription`：日 / 周 / 月三个窗口，字段 `<daily|weekly|monthly>_usage_usd` 与 `_limit_usd`，
  窗口长度 1440 / 10080 / 43200 分钟。没有 `subscription` 才看 `quota.used / quota.limit`（单位可用 `quota.unit` 覆盖），
  窗口“额度”。
- `rate_limits[]`：每项 `window`（没有就 `rate-<序号>`）、`used`、`limit`、`reset_at`；
  `5h`/`1d`/`7d`（不分大小写）有固定标题和长度，其余标题 `<名字> 限额`、长度空。窗口 ID 用原样的名字。
- 明细：`balance`（余额）；`usage.today / usage.total` 的请求数和 Token 数（缺省当 0，不是整数则抛 `ValueError`），
  `actual_cost` 非零时挂在 Token 行的 secondary；`subscription.expires_at` 或顶层 `expires_at` → “套餐到期”（epoch 秒的字符串）。
- `plan = planName`，`source = "sub2api"`，`available`：有窗口、明细或套餐名。

## 缓存

公共规则：300 秒内用缓存；失败用 1 小时内的缓存兜底，否则抛出。
