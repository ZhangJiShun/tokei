# 额度查询凭据：行为规格

管两个文件：`Tokei/Sources/Tokei/ProviderCredentialStore.swift`（用户自己填的额度密钥、Zed 登录凭据）和
`Tokei/Sources/GrokBotBridge/GrokBotQuotaBridge.swift`（Grok Bot 桌面端的登录令牌与额度）。
两者都碰钥匙串和令牌，属于高危代码：改动要做安全审查。

共同红线：

- 令牌、密钥、密码只在内存里用：不写日志、不打印、不写进 `~/.tokei` 的任何文件（Grok Bot 只写一个授权时刻标记）。
- 后台读取一律**不弹钥匙串授权框**：查询带「不许交互」的认证上下文和「需要认证就失败」，并在加锁期间关掉进程级的钥匙串交互开关，执行完恢复原值；关不掉就不读。只有用户在设置里主动点「授权」时才允许系统弹框。
- 读不到（钥匙串锁着、用户取消、临时失败）只当这次没有，**绝不清除已有的授权或密钥**。

## 1. 用户填的额度密钥（sub2api、z.ai、MiniMax）

- 位置：登录钥匙串的通用密码，服务名 `com.tokei.app.provider-api-key.v2`，账户名 = 来源名（`sub2api` / `zai` / `minimax`）。新建的条目设为「仅本机、开机解锁后可读」，不随 iCloud 钥匙串同步。不读旧服务名（早期临时签名版本建的条目读取时可能让系统卡住）。
- 读：取出后去掉首尾空白；空、或等于「已清除」标记 `__TOKEI_PROVIDER_CLEARED_V1__` 都当没有。
- 写：先改已有条目，没有再新建。清空（传空白）写「已清除」标记而不删条目。写完立即作废下面的环境变量缓存。
- 测试版（编译开关 `TOKEI_PROVIDER_CREDENTIAL_STORE_TEST`）用一次性服务名和临时钥匙串文件，碰不到真实密钥。

## 2. 交给采集器的环境变量

只有开启了查询的来源才读钥匙串、才导出：

| 来源 | 导出变量 |
|---|---|
| sub2api | `SUB2API_API_KEY` |
| z.ai | `Z_AI_API_KEY` |
| MiniMax | `TOKEI_MINIMAX_API_KEY` |
| Zed | `TOKEI_ZED_USER_ID`、`TOKEI_ZED_ACCESS_TOKEN` |

开没开：环境变量 `TOKEI_<来源大写>_QUOTA` 为 `1` / `0` 时以它为准；否则看 App 配置（`~/.tokei/config.json`）里的 `<来源>_quota_enabled` 是否为真；都没有为关。OpenCode Go（`opencode_go`）不认环境变量，配置里必须是 JSON 的 `true`（数字 1 不算），它本身不导出变量。

结果缓存最多 60 秒；配置文件的修改时间或大小、Zed 设置文件的修改时间、上面四个开关环境变量任何一个变了，立即重算。

## 3. Zed 的登录凭据（只读 Zed 自己存的）

- 条目名：Zed 设置 `~/.config/zed/settings.json` 里的 `credentials_url`，其次 `server_url`（去空白后非空），默认 `https://zed.dev`。
- 先按服务器找互联网密码，再按服务名找通用密码。账户名（去空白后非空）= 用户 ID，密码（非空）= 访问令牌。
- `Tokei --zed-authorize`：允许弹框读一次，读到输出 `ok` 退出 0，否则 `unavailable` 退出 2。`--zed-verify`：同样但不弹框。

## 4. Grok Bot 桥接（小助手进程）

运行在单独签名的助手里，命令行：

| 参数 | 行为 |
|---|---|
| `--grok-bot-helper-version` | 输出协议版本 `5` |
| `--grok-bot-authorize` | 允许弹框读主密码；读到合格令牌即成功，并把本助手加进钥匙串条目的解密白名单（去掉同路径的旧记录再加，临时签名升级后路径不变但签名变了）。输出 `ok` / `unavailable`，退出 0 / 2 |
| `--grok-bot-verify` | 不弹框读得到 → 写授权标记（`~/.tokei/grok_bot_keychain_authorized`，内容为时刻，权限 600；写失败保留旧标记），输出同上 |
| `--grok-bot-data-json [--since <毫秒>]` | 需要授权标记；输出额度 + 用量事件 JSON（排序键），失败退出 2 |
| `--grok-bot-quota-json` | 需要授权标记；只输出额度 JSON |

取令牌：钥匙串通用密码「Grok Bot Safe Storage」= 主密码 → 读 `~/Library/Application Support/Grok Bot/sand-secrets.json`（≤ 2 MB；测试可用 `TOKEI_GROK_BOT_SECRETS` 改路径，授权标记可用 `TOKEI_GROK_BOT_AUTH_MARKER` 改路径）→ 解开 `cursor-machine-id`（只许字母数字和 `._:-`，≤ 512 字）和 `cursor-accounts` 里当前账号的 `cursor-access-token`。存储值是 base64 密文，或 `scoped:v1:…:<base64>`（取最后一段）。解密：`v10`/`v11` 前缀，AES-128-CBC、PKCS#7、IV 为 16 个空格，密钥 = PBKDF2-SHA1(主密码, `saltysalt`, 1003 轮, 16 字节)。令牌必须是合格 JWT（URL 安全字符、≤ 32768 字、`sub` 末段是合格用户 ID、有数字 `exp`），且 1 分钟后仍未过期。测试版（`TOKEI_GROK_BOT_KEYCHAIN_TEST`）必须注入隔离的钥匙串查询，否则直接崩溃。

联网：只 POST 到 `https://api2.cursor.sh`（主机名不对不发），临时会话、无 Cookie 无缓存、**拒绝一切重定向**；请求体 ≤ 2 MB。只收 HTTP 200 且是 JSON 对象的响应，额度响应 ≤ 2 MB（4 秒超时），用量每页 ≤ 16 MB（10 秒超时）；等待超过超时 + 2 秒就取消。请求头带 Grok Bot 客户端身份（类型 `sand`、本机安装的版本号，找不到按 0.30.0）、`x-ghost-mode: true`、按时间和机器 ID 算的校验头、随机请求 ID。

用量：从今年 1 月 1 日（本地时区）或 `--since`（只认今年之内、不晚于现在）拉到现在，每页 1000 条，最多 100 页；任何一页失败、服务器报的总数前后不一致、翻满 100 页还没完，都当这次没拿到用量。额度和用量都没拿到才算失败。输出字段：`quotaFetched`、`usageFetched`、`updated`（秒），以及拿到的 `sandUsage`、`usageEventsDisplay`、`totalUsageEventsCount`、`usageStartDate`。

事件清洗（其余字段一律丢弃，提示词等内容不出助手进程）：clientType 写了但不是 sand 的不要；时间戳必须是正整数；四项 token（输入、输出、缓存写、缓存读）负数按 0；花费（分）非负才留；token 全 0 且没有正的整数项的不要；模型名去空白后 1–200 字才留；另附原事件排序键 JSON 的 SHA-256 作去重键。
