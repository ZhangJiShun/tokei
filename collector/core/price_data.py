"""内置价格数据：每百万 token 的美元单价与模型别名。

这些是厂商公开的价格事实（核对来源见注释），价格文件缺失时作兜底；
pricing.json（OpenRouter 目录）和 pricing_overrides.json 会覆盖它们。
"""

# 价格表 ID → {in, out, cache_read, cache_write[, write1h]}
BASE_PRICES = {'anthropic/claude-fable-5.2': {'in': 8.0, 'out': 40.0, 'cache_read': 0.2, 'cache_write': 10.0},
 'anthropic/claude-fable-5.1': {'in': 10.0,
                                'out': 50.0,
                                'cache_read': 0.25,
                                'cache_write': 12.5,
                                'write1h': 20.0},
 'anthropic/claude-sonnet-5': {'in': 2.0, 'out': 10.0, 'cache_read': 0.2, 'cache_write': 2.5},
 'anthropic/claude-sonnet-5.5': {'in': 2.0, 'out': 10.0, 'cache_read': 0.1, 'cache_write': 2.5},
 'anthropic/claude-opus-5.5': {'in': 4.0, 'out': 20.0, 'cache_read': 0.2, 'cache_write': 5.0},
 'anthropic/claude-haiku-5.5': {'in': 0.1, 'out': 0.5, 'cache_read': 0.01, 'cache_write': 0.125},
 'anthropic/claude-opus-4.8': {'in': 5.0, 'out': 25.0, 'cache_read': 0.5, 'cache_write': 6.25},
 'anthropic/claude-sonnet-4.6': {'in': 3.0, 'out': 15.0, 'cache_read': 0.3, 'cache_write': 3.75},
 'anthropic/claude-haiku-4.5': {'in': 1.0, 'out': 5.0, 'cache_read': 0.1, 'cache_write': 1.25},
 'openai/gpt-5.6-sol': {'in': 5.0, 'out': 30.0, 'cache_read': 0.5, 'cache_write': 6.25},
 'openai/gpt-5.6-terra': {'in': 2.0, 'out': 12.0, 'cache_read': 0.2, 'cache_write': 2.5},
 'openai/gpt-5.6-luna': {'in': 0.2, 'out': 1.2, 'cache_read': 0.02, 'cache_write': 0.25},
 'openai/gpt-5.5': {'in': 5.0, 'out': 30.0, 'cache_read': 0.5, 'cache_write': 0.0},
 'openai/gpt-6-astra': {'in': 10.0, 'out': 50.0, 'cache_read': 1.0, 'cache_write': 12.5},
 'openai/gpt-6-sol': {'in': 2.0, 'out': 10.0, 'cache_read': 0.2, 'cache_write': 2.5},
 'openai/gpt-6.1-sol': {'in': 2.0, 'out': 10.0, 'cache_read': 0.1, 'cache_write': 2.5},
 'openai/gpt-6.1-terra': {'in': 1.0, 'out': 5.0, 'cache_read': 0.05, 'cache_write': 1.25},
 'openai/gpt-6-luna': {'in': 0.1, 'out': 0.5, 'cache_read': 0.01, 'cache_write': 0.125},
 'qwen/qwen3.8-max': {'in': 2.0, 'out': 6.0, 'cache_read': 0.25, 'cache_write': 2.5},
 'qwen/qwen3.7-max': {'in': 1.25, 'out': 3.75, 'cache_read': 0.25, 'cache_write': 1.5625},
 'deepseek/deepseek-v4-pro': {'in': 0.66, 'out': 1.98, 'cache_read': 0.022, 'cache_write': 0.0},
 'google/gemini-3.5-flash': {'in': 1.5, 'out': 9.0, 'cache_read': 0.15, 'cache_write': 0.0833},
 'google/gemini-3.1-pro-preview': {'in': 2.0, 'out': 12.0, 'cache_read': 0.2, 'cache_write': 0.375},
 'google/gemini-4-neon': {'in': 3.0, 'out': 15.0, 'cache_read': 0.15, 'cache_write': 0.0},
 'google/gemini-4-carbon': {'in': 4.0, 'out': 20.0, 'cache_read': 0.2, 'cache_write': 0.0},
 'google/gemini-4-argon': {'in': 4.0, 'out': 20.0, 'cache_read': 0.2, 'cache_write': 0.0},
 'google/gemini-4-hydrogen': {'in': 1.5, 'out': 7.5, 'cache_read': 0.075, 'cache_write': 0.0},
 'x-ai/grok-4.6': {'in': 2.0, 'out': 6.0, 'cache_read': 0.5, 'cache_write': 0.0},
 'x-ai/grok-4.5': {'in': 2.0, 'out': 6.0, 'cache_read': 0.3, 'cache_write': 0.0},
 'tencent/hy3': {'in': 0.14, 'out': 0.58, 'cache_read': 0.035, 'cache_write': 0.0},
 'stepfun/step-5-preview': {'in': 1.0, 'out': 2.7, 'cache_read': 0.05, 'cache_write': 0.0},
 'minimax/minimax-m2.7-highspeed': {'in': 0.6, 'out': 2.4, 'cache_read': 0.06, 'cache_write': 0.375},
 'tencent/hy3-preview': {'in': 0.063, 'out': 0.21, 'cache_read': 0.021, 'cache_write': 0.0}}

# OpenAI 官方价（developers.openai.com/api/docs/pricing），随采集器内置，用户自定义仍可覆盖。
BUILTIN_PRICE_FIXES = {
    **{m: dict(BASE_PRICES[m]) for m in (
        "openai/gpt-6-astra", "openai/gpt-6-sol", "openai/gpt-6.1-sol",
        "openai/gpt-6.1-terra", "openai/gpt-6-luna",
    )},
    "openai/gpt-5.6-sol": {"in": 5.0, "out": 30.0, "cache_read": 0.5, "cache_write": 6.25},
}

# 以前随安装包放进 ~/.tokei/pricing_overrides.json 的默认值（那份文件只在首次安装时复制、之后不再更新）。
# 用户文件里的值等于这些旧默认值时不算自定义，让位给内置修正和官方核价。
PREVIOUS_PRICE_FIXES = {
    "openai/gpt-5.6-sol": ({"in": 4.0, "out": 20.0, "cache_read": 0.4, "cache_write": 5.0},),
}

# 官方已公布、到日子才生效的调价：{价格表 ID: ((生效日 YYYY-MM-DD, 价格字段), ...)}。
# 到了生效日（本地日期）起按新价算，在价格表之上、用户自定义之下；不用等发版，后台刷新价格表也盖不掉。
# 和其他价格变化一样，各工具的周、月等范围按「当前价」整段重算。来源：ai.google.dev/gemini-api/docs/pricing
SCHEDULED_PRICE_CHANGES = {
    "google/gemini-3.8-flash": (("2027-01-01", {"in": 1.5, "out": 7.5, "cache_read": 0.15}),),
    "google/gemini-3.6-flash": (("2027-01-01", {"in": 1.5, "out": 7.5, "cache_read": 0.15}),),
}

# Antigravity 编排角色名 → 实际模型（antigravity.google/docs/models）
ANTIGRAVITY_ROLE_MODELS = {'gemini-pro-orchestrator-g1-pro': 'google/gemini-4-argon',
 'gemini-pro-orchestrator-argon': 'google/gemini-4-argon',
 'gemini-pro-orchestrator': 'google/gemini-4-carbon',
 'gemini-pro-orchestrator-neon': 'google/gemini-4-neon',
 'gemini-flash-worker-agy': 'google/gemini-4-hydrogen'}

# 带推理档后缀的写法（gemini-4-neon-high 等）→ 实际模型
EFFORT_LEVELS = (
    ("google/gemini-4-neon", ("low", "medium", "high", "xhigh")),
    ("google/gemini-4-carbon", ("low", "medium", "high")),
    ("google/gemini-4-hydrogen", ("low", "medium", "high", "xhigh")),
    ("anthropic/claude-opus-5.5", ("low", "medium", "high")),
    ("anthropic/claude-sonnet-5.5", ("low", "medium", "high")),
)

# 其他固定别名
EXTRA_ALIASES = {
    "gpt-5.6": "openai/gpt-5.6-sol",
    "qwen3.8-max-0902": "qwen/qwen3.8-max",
    "qwen3.8-max-2026-09-02": "qwen/qwen3.8-max",
    "qwen3.8-max-preview": "qwen/qwen3.8-max",
    "qwen3.8:27b": "qwen/qwen3.8-27b",
}

# 目录更新早于这一天时，Antigravity 相关模型用内置的核实价（旧目录里是促销价）
ANTIGRAVITY_PRICES_VERIFIED_ON = "2026-12-07"

# 名字里的家族关键字 → 代表价格（查不到具体型号时的保守估算）
FAMILY_FALLBACKS = [('fable', 'anthropic/claude-fable-5.1'),
 ('opus', 'anthropic/claude-opus-4.8'),
 ('sonnet', 'anthropic/claude-sonnet-5'),
 ('haiku', 'anthropic/claude-haiku-4.5'),
 ('gpt-5', 'openai/gpt-5.6-sol'),
 ('qwen', 'qwen/qwen3.8-max'),
 ('deepseek', 'deepseek/deepseek-v4-pro'),
 ('grok', 'x-ai/grok-4.6'),
 ('glm', 'z-ai/glm-5.2'),
 ('mimo', 'xiaomi/mimo-v2.5-pro'),
 ('hy3', 'tencent/hy3')]
DEFAULT_FALLBACK = "anthropic/claude-opus-4.8"
GEMINI_PRO_FALLBACK = "google/gemini-3.1-pro-preview"
GEMINI_FLASH_FALLBACK = "google/gemini-3.5-flash"

# 按单次请求提示长度分档：(提示 token 门槛, 超过后整次请求的倍数)；提示 = 输入 + 缓存读 + 缓存写
CLAUDE_LONG_PROMPT_TIERS = {'anthropic/claude-haiku-5.5': (100000, 5.0)}
# xAI 官方价格页（docs.grok.com/developers/pricing）：提示达到 20 万 token 的请求，
# 整次请求的输入、缓存读、输出都按 2 倍计；表里没有这个档位的型号不加。
GROK_LONG_PROMPT_TIERS = {f'x-ai/{name}': (200000, 2.0) for name in (
    'grok-4.7', 'grok-4.6', 'grok-4.5', 'grok-4.3',
    'grok-4.20-0309-reasoning', 'grok-4.20-0309-non-reasoning', 'grok-4.20-multi-agent-0309')}
# Anthropic Fast 模式的价格倍数
CLAUDE_FAST_MULTIPLIERS = {'anthropic/claude-fable-5.2': 2.0}
# Claude Code 网页搜索：$10 / 1000 次
CLAUDE_WEB_SEARCH_USD = 0.01

# 官方价文件只认这个来源
OPENAI_PRICING_SOURCE = "https://developers.openai.com/api/docs/pricing.md"
