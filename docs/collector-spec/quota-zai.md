# Z.ai / 智谱 GLM 额度

`collector/quotas/zai.py`。默认关，`TOKEI_ZAI_QUOTA` / `zai_quota_enabled` 打开。结果在顶层 `zai`。

## 凭据和地址

- 区域：`Z_AI_REGION` / `zai_region`，`global`（默认，`https://api.z.ai`）或 `bigmodel-cn`（`https://open.bigmodel.cn`），
  不分大小写；其他值不查。
- 范围：`Z_AI_USAGE_SCOPE` / `zai_usage_scope`，`personal`（默认）或 `team`；其他值不查。
- Key：`Z_AI_API_KEY` / `zai_api_key`；国内站没有时再看 `BIGMODEL_API_KEY`。
  团队范围还要 `Z_AI_ORGANIZATION` / `zai_organization` 和 `Z_AI_PROJECT` / `zai_project`，缺一不查。
- 请求头 `Authorization: Bearer <Key>`；团队范围加 `Bigmodel-Organization`、`Bigmodel-Project`。
- 缓存指纹：`zai-usage-v1` + Key + 区域 + 范围 + 组织 + 项目 + 额度地址（缓存键仍是 `zai`）。

## 三个请求

1. 额度：`<base>/api/monitor/usage/quota/limit`，团队范围加 `?type=2`。失败（网络、非 2xx、非 JSON）走兜底。
2. 余额（只国内站）：`https://www.bigmodel.cn/api/biz/account/query-customer-account-report`，超时 5 秒，失败忽略。
3. 模型用量：`<base>/api/monitor/usage/model-usage?startTime=<30 天前 00:00:00>&endTime=<当前小时:59:59>`（本地时间），
   团队范围加 `type=3`；超时 15 秒、上限 8 MiB，失败时用量为空。

## 额度字段 → 窗口

- 只有 `success == true` 且 `code == 200` 才解析，否则额度部分是空字典（但仍挂上 `usage`，见下）。
- `data.limits[]` 只收 `TOKENS_LIMIT`、`CREDIT_LIMIT`、`TIME_LIMIT`，且 `unit`、`number`、`percentage` 都是整数。
  给了 `usage`（总量）> 0 时用实数重算百分比：有 `remaining` 时 已用 = max(总量 − 剩余, currentValue)，否则 已用 = currentValue。
  窗口长度 = number × 单位分钟（1→1440、3→60、5→1、6→10080）；`TIME_LIMIT` 且 unit=5、number=1 时按 30 天。
  重置 `nextResetTime`。说明 `<总量> limit · <剩余> remaining`。
- token/积分类按窗口从短到长：最长的是“周期”，有两条以上时最短的是“会话”；`TIME_LIMIT` 取最后一条为 MCP。
  窗口：主窗口（会话 > 周期 > MCP，标题“会话额度”或“额度”）；会话和周期都有时加“周期额度”；
  有 MCP 且有 token 类时加“MCP”。
- 明细：周期（Token/Credit quota）、会话、MCP 各一行 `<百分比>% used`；MCP 的 `usageDetails` 前 20 项里
  `modelCode` 是字符串、`usage` ≥ 0 的逐个列出。国内站余额成功时加 “Account balance”（availableBalance 优先，否则 balance），
  secondary 列充值、赠送（> 0 才列）、消费。
- 套餐名：`planName`、`plan`、`plan_type`、`packageName`、`level` 里第一个非空字符串。`source = "zai-api"`。

## 模型用量 → `usage`

`data.x_time[]`（ISO 时间，按本地时区）与每个 `modelDataList[].tokensUsage[]` 按下标对齐，正数才算；
按本地日期汇总成 `{tokens, models, hours[24]}`，模型名空的记 `unknown`。再按公共口径第 6 节算七个范围，
今年和全部标 `coverage: "近30天"`。`usage.days` 原样留着逐日数据（含 `hours`）。

## 缓存

公共规则：300 秒内用缓存；额度请求失败用 1 小时内的缓存兜底，否则抛出。额度不可用但用量非零时也会存。

## 不归这里的

旧脚本 `_compute_locked` 还把 `zai.usage.days` 写进扫描缓存（`_cache_dashboard_days`，用量看板用），
那是用量看板的事，新采集器的额度来源不做。
