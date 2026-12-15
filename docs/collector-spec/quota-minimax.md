# MiniMax 额度

`collector/quotas/minimax.py`。默认关，`TOKEI_MINIMAX_QUOTA` / `minimax_quota_enabled` 打开。结果在 `minimax.quota`。

## 凭据和地址

- Token Plan 的 Subscription Key（`sk-cp-…`）：`TOKEI_MINIMAX_API_KEY` 或 `minimax_api_key`。请求头 `Authorization: Bearer <Key>`，超时 8 秒。
- 区域：`TOKEI_MINIMAX_REGION` / `minimax_region`（`cn` 或 `global`，不分大小写）指定时只试这一个；
  否则看缓存里最近一次存下的结果（不论凭据、不论多旧）`region == "global"` 就先国际区，不然先中国区。
- 每个区域两个入口，依次试：
  - 中国区 `https://www.minimaxi.com/v1/api/openplatform/coding_plan/remains`、`https://www.minimax.cn/v1/token_plan/remains`
  - 国际区 `https://api.minimax.io/v1/api/openplatform/coding_plan/remains`、`https://www.minimax.io/v1/token_plan/remains`
  非 2xx 或非 JSON 换下一个入口（两个都不行抛最后一个错误）；网络不通直接抛出。
- `base_resp.status_code`：1004 表示 Key 属于另一个区域，换区再试；空或 0 正常；其他值抛 `RuntimeError`。
  两个区域都 1004 → `PermissionError`。
- 缓存指纹：`minimax-remains-v1` + Key。

## 返回字段 → 窗口

`model_remains[]`：文字额度取 `model_name == "general"` 的一项，没有就取第一项名字里不含 video 的；
视频额度取名字含 video 且 `current_interval_total_count` > 0 的第一项。每个窗口（前缀 `current_interval` / `current_weekly`）按顺序认：

1. `<前缀>_status == 3`：不限量，0%，说明“不限量”；
2. `<前缀>_remaining_percent`（可带 %）：已用 = 100 − 剩余；
3. `<前缀>_used_percent` / `_total_percent`：已用 ÷ 总额（有加赠时总额 > 100），总额无效时直接用已用；
4. `<前缀>_total_count` / `_usage_count`（后者实际是剩余次数）：已用 = 总 − 剩余，说明 `<已用>/<总> 次`。

重置：`end_time` / `weekly_end_time`，没有时 现在 + `remains_time` / `weekly_remains_time`（毫秒）。
窗口：5小时额度（300 分钟）、周额度（10080）、视频额度（长度空）。
`available` = 有窗口；`plan = "Token Plan"`，`region` 记查通的区域，`source = "minimax-api"`。

## 缓存与节流

- 300 秒内用缓存；同一凭据 300 秒内问过且没拿到（失败或查空）就不再问，直接给 1 小时内的兜底缓存或空。
- 查空（没有窗口）记 `attempt_result: "empty"`、返回兜底或空；出错记 `failed`，有兜底给兜底，否则抛出。
