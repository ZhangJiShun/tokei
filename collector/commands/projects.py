"""项目足迹（`--projects`）：每个项目的会话数、token、成本、最近活跃日、常用模型和本地监听端口。
规格见 docs/collector-spec/commands.md 第 5 节。"""

import json
import os
import re
import subprocess
import sys

from ..core.models import display_name
from .daily import number
from .wrapped import PROJECT_TOOLS

# 项目足迹的模型显示名后缀（模型行形如「Opus 5 (Claude)」）
_LABELS = {"claude": "Claude", "codex": "Codex", "pi": "Pi", "prime_agent": "Prime Agent",
           "kimicode": "Kimi Code", "musecode": "Muse Code", "cmdcode": "Command Code",
           "workbuddy": "WorkBuddy", "workbuddy_ai": "WorkBuddy Intl.", "codebuddy": "CodeBuddy",
           "deepseek_harness": "DeepSeek Harness", "copilot": "GitHub Copilot", "devin": "Devin",
           "minimax": "MiniMax Code", "hermes": "Hermes", "opencode": "OpenCode", "mimocode": "MiMoCode",
           "grok": "Grok Build"}
# Kimi 的会话日志不带真实成本，项目足迹也不记
_NO_COST = {"kimicode"}


def contributions(inputs):
    """项目维度的原子贡献：某工具在某项目某天的 token / 成本 / 模型 / 会话。"""
    for tool in PROJECT_TOOLS:
        label = _LABELS[tool]
        for day_key, day in inputs.project_days(tool):
            for path, usage in (day.get("projects") or {}).items():
                if not path or path == "?" or not isinstance(usage, dict):
                    continue
                yield {
                    "tool": tool, "path": path, "day": day_key or "",
                    "tokens": int(number(usage.get("tokens"))),
                    "cost": 0.0 if tool in _NO_COST else float(number(usage.get("cost"))),
                    "cost_cny": float(number(usage.get("cost_cny"))),
                    "models": {f"{display_name(name)} ({label})": int(number(amount))
                               for name, amount in (usage.get("models") or {}).items()},
                    "sessions": [sid for sid in (usage.get("sessions") or []) if sid],
                }


def build_projects(inputs, ports=None):
    projects = {}
    sessions = {}
    for hit in contributions(inputs):
        info = projects.setdefault(hit["path"], {"tokens": 0, "cost": 0.0, "last_active": "", "model_tok": {},
                                                 "tools": set()})
        info["tools"].add(hit["tool"])
        info["tokens"] += hit["tokens"]
        info["cost"] += hit["cost"]
        if hit["cost_cny"]:
            info["cost_cny"] = info.get("cost_cny", 0) + hit["cost_cny"]
        if hit["day"] > info["last_active"]:
            info["last_active"] = hit["day"]
        for name, tokens in hit["models"].items():
            info["model_tok"][name] = info["model_tok"].get(name, 0) + tokens
        sessions.setdefault(hit["path"], set()).update(hit["sessions"])
    port_map = detect_local_servers(set(projects)) if ports is None else ports
    result = []
    for path, info in projects.items():
        top = max(info["model_tok"].items(), key=lambda kv: kv[1])[0] if info["model_tok"] else ""
        entry = {"path": path, "name": os.path.basename(path.rstrip("/")) or path,
                 "last_active": info["last_active"], "sessions": len(sessions.get(path, ())),
                 "tokens": info["tokens"], "cost": round(info["cost"], 2), "cost_cny": info.get("cost_cny", 0),
                 "top_model": top, "tools": sorted(info["tools"])}
        if path in port_map:
            entry["ports"] = sorted(port_map[path])
        result.append(entry)
    # 同一天活跃的项目按路径排，输出不随日志读取顺序变
    result.sort(key=lambda item: (item["last_active"], item["path"]), reverse=True)
    return result


def detect_local_servers(project_paths):
    """本机正在监听端口的进程，按工作目录归到最深的匹配项目；查不到就当没有。"""
    if not project_paths or sys.platform == "win32":
        return {}   # Windows 读不到其他进程的工作目录，对应不到项目
    try:
        listing = subprocess.run(["lsof", "-iTCP", "-sTCP:LISTEN", "-nP", "-F", "pn"], capture_output=True,
                                 text=True, timeout=10, check=True).stdout
        pid_ports, pid = {}, None
        for line in listing.splitlines():
            if line.startswith("p"):
                pid = line[1:]
            elif line.startswith("n") and pid:
                match = re.search(r":(\d+)$", line)
                if match and 1024 <= int(match.group(1)) <= 65535:
                    pid_ports.setdefault(pid, set()).add(int(match.group(1)))
        if not pid_ports:
            return {}
        cwds = subprocess.run(["lsof", "-a", "-d", "cwd", "-p", ",".join(pid_ports), "-F", "pn"],
                              capture_output=True, text=True, timeout=10, check=True).stdout
        pid_cwd, pid = {}, None
        for line in cwds.splitlines():
            if line.startswith("p"):
                pid = line[1:]
            elif line.startswith("n") and pid:
                pid_cwd[pid] = line[1:]
    except (OSError, subprocess.SubprocessError):
        return {}
    home = os.path.expanduser("~")
    ordered = sorted(project_paths, key=len, reverse=True)
    result = {}
    for pid, ports in pid_ports.items():
        cwd = pid_cwd.get(pid, "")
        if not cwd or cwd == home:
            continue
        for path in ordered:
            if path != home and (cwd == path or cwd.startswith(path + "/")):
                result.setdefault(path, set()).update(ports)
                break
    return result


def dumps(value):
    return json.dumps(value, ensure_ascii=False)
