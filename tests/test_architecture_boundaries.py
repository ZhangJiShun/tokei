"""Enforceable architecture guardrails for Tokei's Swift codebase.

Turns established architectural invariants into automated checks:
1. Strict acyclic file dependency DAG (0 mutual cycles, 0 strongly connected components).
2. Entrypoint isolation (main.swift has 0 incoming file references).
3. Zero `NSApp.delegate as? AppDelegate` service-locator back-references.
4. Pure logic / model files remain free of SwiftUI / AppKit imports.
"""
from __future__ import annotations

import collections
import re
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "Tokei" / "Sources" / "Tokei"
CORE_SRC = ROOT / "Tokei" / "Sources" / "TokeiCore"

TOP_LEVEL_DECL = re.compile(
    r"^(?:(?:public|internal|final|indirect|@MainActor)\s+)*"
    r"(?:struct|class|enum|protocol|actor|typealias)\s+([A-Za-z_][A-Za-z0-9_]*)",
    re.M,
)

PURE_MODEL_AND_LOGIC_FILES = (
    "AccountQuotaLogic.swift",
    "AppPreferences.swift",
    "AtomicFileStore.swift",
    "AutoWakeCore.swift",
    "BrightnessLogic.swift",
    "ClaudeDesktopSwitcher.swift",
    "CodexWakeCore.swift",
    "WakeCore.swift",
    "DashboardAggregator.swift",
    "DashboardModels.swift",
    "DisplayLayoutLogic.swift",
    "FSEventWatcher.swift",
    "JSONIntegrity.swift",
    "QuotaAlertPolicy.swift",
    "QuotaDialGeometry.swift",
    "QuotaPace.swift",
    "QuotaPolicy.swift",
    "RefreshPolicy.swift",
    "SubprocessRunner.swift",
    "SubscriptionQuotaState.swift",
    "TabBarRevealLogic.swift",
    "TokeiPaths.swift",
    "ToolRegistry.swift",
    "UsageEmptyState.swift",
    "UsageMetrics.swift",
    "WipeScreenGuard.swift",
)


def _all_swift_files() -> list[Path]:
    files = list(SRC.glob("*.swift"))
    if CORE_SRC.is_dir():
        files.extend(CORE_SRC.glob("*.swift"))
    return sorted(files, key=lambda p: p.name)


def _strip_comments(text: str) -> str:
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
    return re.sub(r"//.*", "", text)


def _build_dependency_graph():
    files = _all_swift_files()
    sym_to_file: dict[str, set[str]] = collections.defaultdict(set)
    for path in files:
        cleaned = _strip_comments(path.read_text(encoding="utf-8"))
        for match in TOP_LEVEL_DECL.finditer(cleaned):
            sym = match.group(1)
            if len(sym) <= 2:
                continue
            sym_to_file[sym].add(path.name)

    unique_syms = {s: next(iter(fs)) for s, fs in sym_to_file.items() if len(fs) == 1}
    pattern = re.compile(
        r"\b(" + "|".join(sorted(unique_syms.keys(), key=len, reverse=True)) + r")\b"
    )
    adj: dict[str, set[str]] = collections.defaultdict(set)
    edges: dict[tuple[str, str], set[str]] = collections.defaultdict(set)
    for path in files:
        src = path.name
        cleaned = _strip_comments(path.read_text(encoding="utf-8"))
        for match in pattern.finditer(cleaned):
            sym = match.group(1)
            dst = unique_syms[sym]
            if dst != src:
                adj[src].add(dst)
                edges[(src, dst)].add(sym)
    return [p.name for p in files], adj, edges


class ArchitectureBoundaryTests(unittest.TestCase):
    def test_zero_file_dependency_cycles(self):
        nodes, adj, edges = _build_dependency_graph()

        mutual = [
            f"{a} <-> {b} ({sorted(edges[(a, b)])} / {sorted(edges[(b, a)])})"
            for a, bs in adj.items()
            for b in bs
            if a in adj.get(b, set()) and a < b
        ]
        self.assertEqual(mutual, [], "检测到 Swift 文件双向循环依赖：\n" + "\n".join(sorted(mutual)))

        # Tarjan strongly connected components
        index = 0
        indices: dict[str, int] = {}
        lowlink: dict[str, int] = {}
        stack: list[str] = []
        on_stack: set[str] = set()
        sccs: list[list[str]] = []

        def strongconnect(v: str):
            nonlocal index
            indices[v] = lowlink[v] = index
            index += 1
            stack.append(v)
            on_stack.add(v)
            for w in sorted(adj.get(v, set())):
                if w not in indices:
                    strongconnect(w)
                    lowlink[v] = min(lowlink[v], lowlink[w])
                elif w in on_stack:
                    lowlink[v] = min(lowlink[v], indices[w])
            if lowlink[v] == indices[v]:
                comp: list[str] = []
                while True:
                    w = stack.pop()
                    on_stack.remove(w)
                    comp.append(w)
                    if w == v:
                        break
                if len(comp) > 1:
                    sccs.append(sorted(comp))

        for node in nodes:
            if node not in indices:
                strongconnect(node)

        self.assertEqual(
            sccs,
            [],
            "检测到 Swift 文件强连通循环依赖环：\n" + "\n".join(str(c) for c in sccs),
        )

    def test_main_swift_has_zero_incoming_dependencies(self):
        _, adj, edges = _build_dependency_graph()
        callers = [
            f"{src} -> main.swift ({sorted(edges[(src, 'main.swift')])})"
            for src, dsts in sorted(adj.items())
            if "main.swift" in dsts
        ]
        self.assertEqual(callers, [], "不允许任何文件反向依赖入口 main.swift：\n" + "\n".join(callers))

    def test_no_app_delegate_service_locator_casts(self):
        offenders: list[str] = []
        for path in _all_swift_files():
            for lineno, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
                code = line.split("//")[0]
                if "as? AppDelegate" in code or "as! AppDelegate" in code:
                    offenders.append(f"{path.name}:{lineno}: {line.strip()}")
        self.assertEqual(
            offenders,
            [],
            "禁止用 `NSApp.delegate as? AppDelegate` 反向定位，改用显式回调注入：\n"
            + "\n".join(offenders),
        )

    def test_pure_logic_and_model_files_do_not_import_ui_frameworks(self):
        by_name = {p.name: p for p in _all_swift_files()}
        offenders: list[str] = []
        for name in PURE_MODEL_AND_LOGIC_FILES:
            path = by_name.get(name)
            self.assertIsNotNone(path, f"缺少预期纯逻辑文件：{name}")
            src = path.read_text(encoding="utf-8")
            for forbidden in ("import SwiftUI", "import AppKit"):
                if forbidden in src:
                    offenders.append(f"{name}: {forbidden}")
        self.assertEqual(offenders, [], "纯领域/模型文件禁止依赖 UI 框架：\n" + "\n".join(offenders))

    def test_canonical_infra_primitives_prevent_raw_fsevents_cgeventtap_and_unsafe_process_wait(self):
        raw_fsevents: list[str] = []
        raw_event_taps: list[str] = []
        unsafe_waits: list[str] = []
        for path in _all_swift_files():
            src = path.read_text(encoding="utf-8")
            if path.name != "FSEventWatcher.swift" and "FSEventStreamCreate(" in src:
                raw_fsevents.append(path.name)
            if path.name != "SystemEventTap.swift" and "CGEvent.tapCreate(" in src:
                raw_event_taps.append(path.name)
            lines = src.splitlines()
            for idx, line in enumerate(lines):
                if re.search(r"try\?\s+\w+\.run\(\)", line):
                    window = "\n".join(lines[idx : idx + 4])
                    if ".waitUntilExit()" in window:
                        unsafe_waits.append(f"{path.name}:{idx + 1}")
        self.assertEqual(raw_fsevents, [], f"禁止直接调 FSEventStreamCreate，统一使用 FSEventWatcher：{raw_fsevents}")
        self.assertEqual(raw_event_taps, [], f"禁止直接调 CGEvent.tapCreate，统一使用 SystemEventTap：{raw_event_taps}")
        self.assertEqual(unsafe_waits, [], f"禁止 try? proc.run() 后直接 waitUntilExit()（会触发不可捕获 ObjC 崩溃）：{unsafe_waits}")

    def test_tokei_core_target_contains_zero_ui_imports(self):
        self.assertTrue(CORE_SRC.is_dir(), "独立 SwiftPM 目标 TokeiCore 必须存在")
        core_files = sorted(CORE_SRC.glob("*.swift"))
        self.assertGreaterEqual(len(core_files), 13, "TokeiCore 应包含全部已拆出的纯核心模块")
        offenders: list[str] = []
        for path in core_files:
            src = path.read_text(encoding="utf-8")
            for forbidden in ("import SwiftUI", "import AppKit"):
                if forbidden in src:
                    offenders.append(f"{path.name}: {forbidden}")
        self.assertEqual(offenders, [], "TokeiCore 目标禁止导入任何 UI 框架：\n" + "\n".join(offenders))

    def test_monitor_brightness_uses_dlsym_not_silgen_name(self):
        src = (SRC / "MonitorBrightness.swift").read_text(encoding="utf-8")
        cleaned = _strip_comments(src)
        self.assertNotIn(
            "@_silgen_name",
            cleaned,
            "MonitorBrightness 禁止使用 @_silgen_name 直接链接私有 IOAVService 符号，必须走 dlsym",
        )
        self.assertIn("dlsym(", cleaned)
        self.assertIn("AVServiceAPI", cleaned)

    def test_macos13_compatibility_forbids_macos14_only_apis(self):
        forbidden_tokens = (
            "phaseAnimator",
            "scrollTransition",
            "sensoryFeedback",
            "KeyframeAnimator",
            "ContentUnavailableView",
            ".symbolEffect(",
        )
        offenders: list[str] = []
        for path in _all_swift_files():
            cleaned = _strip_comments(path.read_text(encoding="utf-8"))
            for token in forbidden_tokens:
                if token in cleaned:
                    offenders.append(f"{path.name}: {token}")
        self.assertEqual(
            offenders,
            [],
            "最低支持 macOS 13，禁止使用 macOS 14+ 独有 API：\n" + "\n".join(offenders),
        )

    def test_tokei_directory_permission_guard_retained(self):
        src = (SRC / "AppDelegate.swift").read_text(encoding="utf-8")
        self.assertIn("restrictTokeiDirectory", src)
        self.assertIn("0o700", src)

    def test_publish_script_app_paths_match_current_tree(self):
        script = (ROOT / "scripts" / "publish-public.sh").read_text(encoding="utf-8")
        match = re.search(r"APP_PATHS=\((.*?)\)", script, flags=re.S)
        self.assertIsNotNone(match, "scripts/publish-public.sh 缺少 APP_PATHS 定义")
        raw_items = match.group(1).replace("\\\n", " ").split()
        self.assertIn("Tokei/Sources", raw_items)
        missing = [item for item in raw_items if not (ROOT / item).exists()]
        self.assertEqual(missing, [], f"APP_PATHS 包含不存在的残留路径：{missing}")

    def test_no_personal_agents_path_in_shipped_code_or_scripts(self):
        targets = list(_all_swift_files()) + [ROOT / "scripts" / "sync-claude-sessions"]
        offenders: list[str] = []
        for path in targets:
            for lineno, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
                if ".agents/" in line:
                    offenders.append(f"{path.relative_to(ROOT)}:{lineno}: {line.strip()}")
        self.assertEqual(
            offenders,
            [],
            "交付代码与内置脚本禁止残留个人 ~/.agents/ 路径：\n" + "\n".join(offenders),
        )

    def test_all_shell_scripts_pass_bash_syntax_check(self):
        scripts = sorted(
            list((ROOT / "scripts").glob("*.sh"))
            + [
                ROOT / "Tokei" / "package.sh",
                ROOT / "Tokei" / "generate_update_metadata.sh",
                ROOT / "Tokei" / "Tests" / "run-sync-integration-checks.sh",
            ]
        )
        self.assertTrue(scripts)
        for script in scripts:
            proc = subprocess.run(
                ["bash", "-n", str(script)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(
                proc.returncode,
                0,
                f"bash -n 检查失败 {script.relative_to(ROOT)}:\n{proc.stderr}",
            )

    def test_shell_variables_not_glued_to_non_ascii(self):
        # `$latest）` 在部分语言环境下会被 bash 当成变量名的一部分，set -u 时直接报 unbound variable 中断脚本
        # （bash -n 查不出来）。紧跟中文/全角字符的变量必须写成 `${latest}）`。
        scripts = sorted(
            list((ROOT / "scripts").glob("*.sh"))
            + [p for p in (ROOT / "scripts" / "hooks").glob("*") if p.is_file()]
            + list((ROOT / "Tokei").rglob("*.sh"))
        )
        pattern = re.compile(r"\$[A-Za-z_][A-Za-z0-9_]*[^\x00-\x7F]")
        offenders = []
        for script in scripts:
            for lineno, line in enumerate(script.read_text(encoding="utf-8").splitlines(), 1):
                if pattern.search(line):
                    offenders.append(f"{script.relative_to(ROOT)}:{lineno}: {line.strip()}")
        self.assertEqual(
            offenders,
            [],
            "变量后面紧跟中文或全角字符时要加花括号，例如把 $latest） 改成 ${latest}）：\n" + "\n".join(offenders),
        )

    def test_claude_md_remains_symlink_to_agents_md(self):
        claude_md = ROOT / "CLAUDE.md"
        self.assertTrue(claude_md.is_symlink(), "CLAUDE.md 必须保持为指向 AGENTS.md 的软链接")
        self.assertEqual(claude_md.readlink().as_posix(), "AGENTS.md")

    def test_swift_tests_reuse_shared_harness_not_raw_swiftc(self):
        allowed_raw_swiftc = {"test_grok_bot_real_keychain.py"}
        raw_call = re.compile(r'subprocess\.\w+\(\s*\[\s*["\']swiftc["\']')
        offenders = []
        for path in sorted((ROOT / "tests").glob("test_*.py")):
            if path.name in allowed_raw_swiftc:
                continue
            text = path.read_text(encoding="utf-8")
            if raw_call.search(text):
                offenders.append(path.name)
        self.assertEqual(
            offenders,
            [],
            "新增纯核心 Swift 单测须复用 tests/_swift_harness.py，禁止手写临时目录冷编 swiftc："
            + ", ".join(offenders),
        )

    def test_no_windows_directory_or_non_macos_ci_workflows(self):
        self.assertFalse((ROOT / "windows").exists(), "个人 macOS fork 禁止引入 windows/ 目录")
        wf_dir = ROOT / ".github" / "workflows"
        if wf_dir.is_dir():
            bad = [
                p.name
                for p in sorted(wf_dir.glob("*"))
                if p.is_file() and re.search(r"(linux|windows)", p.name, re.I)
            ]
            self.assertEqual(bad, [], f"禁止引入非 macOS 工作流：{bad}")

    def test_no_cross_process_env_sniffing(self):
        forbidden = (
            re.compile(r"\bps\s+(?:-?eww|eww)\b"),
            re.compile(r"\bKERN_PROCARGS\b"),
            re.compile(r"/proc/[^/\s]+/environ"),
        )
        targets = _all_swift_files() + [ROOT / "usage.30s.py"]
        offenders = []
        for path in targets:
            text = path.read_text(encoding="utf-8")
            cleaned = _strip_comments(text) if path.suffix == ".swift" else text
            for idx, line in enumerate(cleaned.splitlines(), 1):
                for pat in forbidden:
                    if pat.search(line):
                        offenders.append(f"{path.relative_to(ROOT)}:{idx}: {line.strip()}")
        self.assertEqual(
            offenders,
            [],
            "禁止读取其他进程的环境变量（安全边界）：\n" + "\n".join(offenders),
        )

    def test_local_scripts_never_invoke_upstream_release_sh(self):
        offenders = []
        for script in sorted((ROOT / "scripts").glob("*.sh")):
            for idx, line in enumerate(script.read_text(encoding="utf-8").splitlines(), 1):
                code = line.split("#", 1)[0]
                if "release.sh" in code:
                    offenders.append(f"{script.relative_to(ROOT)}:{idx}: {line.strip()}")
        self.assertEqual(
            offenders,
            [],
            "本地脚本禁止调用上游 release.sh：\n" + "\n".join(offenders),
        )

    def test_panel_geometry_and_brightness_overlay_invariants(self):
        theme = _strip_comments((SRC / "Theme.swift").read_text(encoding="utf-8"))
        self.assertRegex(theme, r"static\s+let\s+panelWidth\s*:\s*CGFloat\s*=\s*380\b")
        self.assertRegex(theme, r"static\s+let\s+panelCornerRadius\s*:\s*CGFloat\s*=\s*44\b")
        self.assertRegex(theme, r"static\s+let\s+miniPanelCornerRadius\s*:\s*CGFloat\s*=\s*26\b")
        self.assertRegex(theme, r"static\s+let\s+popoverCornerRadius\s*:\s*CGFloat\s*=\s*22\b")
        self.assertRegex(theme, r"static\s+let\s+cardRadius\s*:\s*CGFloat\s*=\s*18\b")
        page_share = _strip_comments((SRC / "PageShareImage.swift").read_text(encoding="utf-8"))
        self.assertIn("Theme.cardRadius", page_share, "单卡分享图必须复用 Theme.cardRadius，防止和展开卡片圆角漂移")
        hover_card = _strip_comments((SRC / "StatusHoverCard.swift").read_text(encoding="utf-8"))
        self.assertIn("cornerRadius: Theme.miniPanelCornerRadius", hover_card, "迷你悬停面板必须使用独立圆角，避免被主面板大圆角切角")
        brightness_popover = _strip_comments((SRC / "BrightnessPopover.swift").read_text(encoding="utf-8"))
        self.assertIsNone(
            re.search(r"\b(NSWindow|NSPanel)\s*\(", brightness_popover),
            "快捷/亮度弹层必须画在面板内部 SwiftUI 叠层里，禁止另开 NSWindow/NSPanel",
        )

    def test_no_new_raw_app_storage_keys_duplicating_app_preferences(self):
        # 已有历史欠账只减不增；新增视图偏好须统一写 @AppStorage(AppPreferences.<key>.name)。
        known_raw_debt = {
            ("AccountQuotaCards.swift", "claudeHideSignedOut"),
            ("AccountsPageView.swift", "grokBotQuotaEnabled"),
            ("AccountsPageView.swift", "grokLiveQuotaEnabled"),
            ("AppStore.swift", "showAllDevices"),
            ("AppStore.swift", "syncEnabled"),
            ("DashboardView.swift", "hideProjects"),
            ("PanelView.swift", "autoPricingEnabled"),
            ("PanelView.swift", "autoSync"),
            ("PanelView.swift", "claudeHideSignedOut"),
            ("PanelView.swift", "codexLiveQuotaEnabled"),
            ("PanelView.swift", "codexSubscriptionLookupEnabled"),
            ("PanelView.swift", "deviceName"),
            ("PanelView.swift", "doubaoWorkQuotaEnabled"),
            ("PanelView.swift", "grokBotQuotaEnabled"),
            ("PanelView.swift", "grokLiveQuotaEnabled"),
            ("PanelView.swift", "panelAutoCollapse"),
            ("PanelView.swift", "panelBackdropMotion"),
            ("PanelView.swift", "quotaAlertPredict"),
            ("PanelView.swift", "quotaAlertQuiet"),
            ("PanelView.swift", "quotaAlertQuietEnd"),
            ("PanelView.swift", "quotaAlertQuietStart"),
            ("PanelView.swift", "quotaAlertThreshold"),
            ("PanelView.swift", "qwenWorkQuotaEnabled"),
            ("PanelView.swift", "sitReminderInterval"),
            ("PanelView.swift", "sitReminderOn"),
            ("PanelView.swift", "syncDir"),
            ("PanelView.swift", "syncInterval"),
            ("ProjectTrailView.swift", "hideProjects"),
        }
        prefs_text = (CORE_SRC / "AppPreferences.swift").read_text(encoding="utf-8")
        pref_names = set(re.findall(r'PrefKey\(\s*"([^"]+)"', prefs_text))
        found: set[tuple[str, str]] = set()
        for path in sorted(SRC.glob("*.swift")):
            cleaned = _strip_comments(path.read_text(encoding="utf-8"))
            for match in re.finditer(r'@AppStorage\(\s*"([^"]+)"', cleaned):
                key = match.group(1)
                if key in pref_names:
                    found.add((path.name, key))
        new_offenders = sorted(f"{fn}: @AppStorage(\"{key}\")" for fn, key in (found - known_raw_debt))
        self.assertEqual(
            new_offenders,
            [],
            "新增 @AppStorage 必须引用 AppPreferences.<key>.name（禁止手写字符串字面量）：\n"
            + "\n".join(new_offenders),
        )

    def test_no_unbounded_color_clear_column_placeholder(self):
        # Color.clear 在横向默认无限伸展（maxWidth: .infinity）：拿它做按钮/文字列的空态占位时，
        # 如果没写固定 width:（或只写了 minWidth:/height:），会把同行元素挤歪。应改用同字号隐藏文本 .hidden() 或显式 frame(width:)。
        group_min_width = re.compile(
            r"Group\s*\{[^{}]*(?:\{[^{}]*\}[^{}]*)*Color\.clear(?!\s*\.frame\(\s*width:)[^{}]*(?:\{[^{}]*\}[^{}]*)*\}\s*\.frame\(\s*minWidth:"
        )
        control_else_clear = re.compile(
            r"if\b[^{]+\{\s*(?:Button|Text|Image|Label)\b[^{}]*(?:\{[^{}]*\}[^{}]*)*\}\s*else\s*\{\s*Color\.clear(?:\.frame\((?!\s*width:)[^)]*\))?\s*\}"
        )
        offenders: list[str] = []
        for path in sorted(SRC.glob("*.swift")):
            cleaned = _strip_comments(path.read_text(encoding="utf-8"))
            for pat in (group_min_width, control_else_clear):
                for m in pat.finditer(cleaned):
                    lineno = cleaned.count("\n", 0, m.start()) + 1
                    offenders.append(f"{path.name}:{lineno}")
        self.assertEqual(
            sorted(set(offenders)),
            [],
            "禁止用未限制横向宽度的 Color.clear 做控件列空态占位（会在 HStack 中吞掉弹性宽度导致错位）；"
            "请改用同字号 Text(...).hidden() 或显式 Color.clear.frame(width: ..., height: ...)：\n"
            + "\n".join(sorted(set(offenders))),
        )


if __name__ == "__main__":
    unittest.main()
