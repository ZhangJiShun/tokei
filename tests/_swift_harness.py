"""Shared Swift compilation and execution harness for Tokei's unittest suite.

Replaces 48 copy-pasted `swiftc` subprocess wrappers with:
- Persistent shared Swift/Clang module cache (eliminates 50+ cold SDK PCM rebuilds).
- Content-addressed compiled binary cache (instant re-runs when source bytes are unchanged).
- Unified Command Line Tools SDKROOT compatibility detection (matches Tokei/package.sh).
- Automatic valid `-module-name` (prevents hyphenated-binary SIGKILL crashes).
"""
from __future__ import annotations

import functools
import hashlib
import os
import re
import shutil
import subprocess
import sys
import unittest
from pathlib import Path
from typing import Iterable, Mapping, Sequence

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "Tokei" / "Sources" / "Tokei"
CORE_SRC = ROOT / "Tokei" / "Sources" / "TokeiCore"
SWIFT_TESTS_DIR = ROOT / "tests" / "swift"
# 多设备同步层（规格 docs/app-spec/sync.md）。编译同步相关检查时整组带上。
SYNC_SOURCES = [SRC / name for name in (
    "SyncModels.swift", "SyncManager.swift", "SyncSettingsFile.swift", "SyncPeerLoader.swift",
    "SyncPeriods.swift", "SyncUsageMerge.swift", "SyncGitTransaction.swift",
)]


def sync_source_text() -> str:
    """同步层全部源码拼在一起，给按源码检查的测试用。"""
    return "\n".join(path.read_text(encoding="utf-8") for path in SYNC_SOURCES)


def skip_unless_macos_swift(reason: str = "Native Swift tests require macOS and swiftc"):
    return unittest.skipUnless(sys.platform == "darwin" and bool(shutil.which("swiftc")), reason)


@functools.lru_cache(maxsize=1)
def swiftc_path() -> str:
    path = shutil.which("swiftc")
    if not path:
        raise RuntimeError("swiftc is required")
    return path


@functools.lru_cache(maxsize=1)
def swiftc_version() -> str:
    res = subprocess.run([swiftc_path(), "--version"], capture_output=True, text=True, timeout=15)
    return (res.stdout + res.stderr).strip()


@functools.lru_cache(maxsize=1)
def resolved_sdkroot() -> str | None:
    explicit = os.environ.get("SDKROOT")
    if explicit:
        return explicit
    try:
        dev = subprocess.run(["xcode-select", "-p"], capture_output=True, text=True, timeout=10).stdout.strip()
        default_sdk = subprocess.run(
            ["xcrun", "--sdk", "macosx", "--show-sdk-path"],
            capture_output=True, text=True, timeout=10,
        ).stdout.strip()
    except OSError:
        return None
    if dev.endswith("/CommandLineTools") and default_sdk:
        swiftui_modules = Path(default_sdk) / "System/Library/Frameworks/SwiftUICore.framework/Versions/A/Modules"
        macros_plugin = Path(dev) / "usr/lib/swift/host/plugins/libSwiftUIMacros.dylib"
        if swiftui_modules.is_dir() and not macros_plugin.is_file():
            needs_compat = False
            for iface in swiftui_modules.rglob("*.swiftinterface"):
                try:
                    if 'type: "StateMacro"' in iface.read_text(encoding="utf-8", errors="ignore"):
                        needs_compat = True
                        break
                except OSError:
                    pass
            if needs_compat:
                compat = Path(dev) / "SDKs/MacOSX26.sdk"
                if compat.is_dir():
                    return str(compat)
    return default_sdk or None


def _persistent_home() -> Path:
    """Return a persistent user home even when collector tests point HOME at a temp sandbox."""
    home = os.environ.get("HOME", "")
    if home and "tokei-test-home-" not in Path(home).name:
        return Path(home)
    try:
        import pwd

        return Path(pwd.getpwuid(os.getuid()).pw_dir)
    except Exception:
        return Path.home()


@functools.lru_cache(maxsize=1)
def cache_root() -> Path:
    override = os.environ.get("TOKEI_TEST_SWIFT_CACHE")
    base = Path(override).expanduser() if override else (_persistent_home() / "Library/Caches/tokei-test-swift-cache")
    toolchain_sig = hashlib.sha256(
        f"{swiftc_version()}\n{resolved_sdkroot() or ''}".encode("utf-8")
    ).hexdigest()[:12]
    root = base / f"v1-{toolchain_sig}"
    (root / "module-cache").mkdir(parents=True, exist_ok=True)
    (root / "bins").mkdir(parents=True, exist_ok=True)
    (root / "typecheck").mkdir(parents=True, exist_ok=True)
    return root


def swift_compile_env(base_env: Mapping[str, str] | None = None) -> dict[str, str]:
    env = dict(os.environ if base_env is None else base_env)
    sdk = resolved_sdkroot()
    if sdk and "SDKROOT" not in env:
        env["SDKROOT"] = sdk
    mc = str(cache_root() / "module-cache")
    env["CLANG_MODULE_CACHE_PATH"] = mc
    env["SWIFT_MODULECACHE_PATH"] = mc
    env["SWIFTPM_MODULECACHE_OVERRIDE"] = mc
    return env


def _normalize_module_name(name: str) -> str:
    cleaned = re.sub(r"[^A-Za-z0-9_]", "_", name)
    if not cleaned or cleaned[0].isdigit():
        cleaned = "M_" + cleaned
    return cleaned


def _content_hash(
    mode: str,
    sources: Sequence[Path],
    *,
    parse_as_library: bool,
    frameworks: Sequence[str],
    extra_flags: Sequence[str],
    module_name: str,
) -> str:
    h = hashlib.sha256()
    h.update(f"mode={mode}\n".encode())
    h.update(f"swiftc={swiftc_version()}\n".encode())
    h.update(f"sdk={resolved_sdkroot() or ''}\n".encode())
    h.update(f"lib={parse_as_library}\n".encode())
    h.update(f"mod={module_name}\n".encode())
    h.update(("fw=" + ",".join(frameworks) + "\n").encode())
    h.update(("flags=" + "\0".join(extra_flags) + "\n").encode())
    for p in sources:
        resolved = p.resolve()
        h.update(f"file={p.name}\n".encode())
        h.update(resolved.read_bytes())
        h.update(b"\0")
    return h.hexdigest()[:24]


def _strip_swift_comments(text: str) -> str:
    text = re.sub(r"/\*.*?\*/", " ", text, flags=re.S)
    text = re.sub(r"//[^\n]*", "", text)
    return text


def _core_public_symbols() -> tuple[tuple[str, str], ...]:
    """Auto-discover public symbols declared under TokeiCore so new core files need no manual registration."""
    if not CORE_SRC.is_dir():
        return ()
    decl_pat = re.compile(
        r"^(?:public\s+)(?:final\s+|indirect\s+)?(?:struct|class|enum|protocol|actor|typealias)\s+([A-Za-z_][A-Za-z0-9_]*)",
        re.M,
    )
    discovered: list[tuple[str, str]] = []
    for path in sorted(CORE_SRC.glob("*.swift")):
        cleaned = _strip_swift_comments(path.read_text(encoding="utf-8"))
        for match in decl_pat.finditer(cleaned):
            discovered.append((match.group(1), path.name))
    return tuple(discovered)


_EXPLICIT_SSOT_SYMBOLS: tuple[tuple[str, str], ...] = (
    ("UsageMetrics", "UsageMetrics.swift"),
    ("SystemEventTap", "SystemEventTap.swift"),
    ("FullscreenCoverWindow", "FullscreenCoverWindow.swift"),
    ("WakeActivityProbe", "WakeSchedulerRuntime.swift"),
    ("WakeRuntimeSupport", "WakeSchedulerRuntime.swift"),
    ("WakeProcessRunner", "WakeSchedulerRuntime.swift"),
    ("ImageExport", "ImageExport.swift"),
    ("Theme", "Theme.swift"),
    ("LiquidGlassSurface", "LiquidGlass.swift"),
    ("LiquidContentSurface", "LiquidGlass.swift"),
    ("LiquidTrack", "LiquidGlass.swift"),
    ("LiquidSelectionLens", "LiquidGlass.swift"),
    ("LiquidIconPop", "LiquidGlass.swift"),
    ("LiquidFXValues", "LiquidGlass.swift"),
    ("LiquidFXTimeline", "LiquidGlass.swift"),
    ("CardChrome", "LiquidGlass.swift"),
    ("PanelSwitchButtonStyle", "LiquidGlass.swift"),
    ("Motion", "Motion.swift"),
    ("BrandTile", "BrandMark.swift"),
    ("BrandMarkShape", "BrandMark.swift"),
    ("BrandMark", "BrandMark.swift"),
    ("SyncSetupService", "SyncSetupService.swift"),
)

_PURE_SSOT_SYMBOLS: tuple[tuple[str, str], ...] = tuple(
    dict.fromkeys(_core_public_symbols() + _EXPLICIT_SSOT_SYMBOLS)
)


def _locate_source(filename: str) -> Path | None:
    for root in (CORE_SRC, SRC):
        candidate = root / filename
        if candidate.is_file():
            return candidate
    return None


def _resolve_sources(sources: Iterable[str | Path]) -> list[Path]:
    out: list[Path] = []
    seen: set[Path] = set()
    for item in sources:
        p = Path(item)
        if not p.is_absolute():
            p = ROOT / p
        if not p.exists() and p.parent.resolve() == SRC.resolve():
            alt = CORE_SRC / p.name
            if alt.is_file():
                p = alt
        resolved = p.resolve()
        if resolved not in seen:
            seen.add(resolved)
            out.append(p)

    # Transitively include pure Foundation SSOT leaf files referenced by compiled sources.
    changed = True
    while changed:
        changed = False
        combined = ""
        for p in out:
            try:
                combined += "\n" + _strip_swift_comments(p.read_text(encoding="utf-8", errors="ignore"))
            except OSError:
                pass
        for symbol, filename in _PURE_SSOT_SYMBOLS:
            if re.search(r"\b(?:struct|class|enum|protocol|actor|typealias)\s+" + symbol + r"\b", combined):
                continue
            if re.search(r"\b" + symbol + r"\b", combined):
                dep = _locate_source(filename)
                if dep is not None and dep.resolve() not in seen:
                    seen.add(dep.resolve())
                    out.insert(0, dep)
                    changed = True
    return out


def compile_swift(
    sources: Iterable[str | Path],
    *,
    parse_as_library: bool = True,
    frameworks: Sequence[str] = (),
    extra_flags: Sequence[str] = (),
    module_name: str | None = None,
    timeout: int = 180,
    cwd: Path = ROOT,
    env: Mapping[str, str] | None = None,
) -> Path:
    """Compile Swift source files into a content-addressed cached executable."""
    paths = _resolve_sources(sources)
    mod = _normalize_module_name(module_name or paths[-1].stem)
    digest = _content_hash(
        "build",
        paths,
        parse_as_library=parse_as_library,
        frameworks=frameworks,
        extra_flags=extra_flags,
        module_name=mod,
    )
    target = cache_root() / "bins" / f"{mod}_{digest}"
    if target.is_file() and os.access(target, os.X_OK):
        return target

    tmp_bin = cache_root() / "bins" / f".{mod}_{digest}.{os.getpid()}.tmp"
    cmd: list[str] = [swiftc_path()]
    if parse_as_library:
        cmd.append("-parse-as-library")
    cmd.extend(["-module-name", mod, "-module-cache-path", str(cache_root() / "module-cache")])
    for fw in frameworks:
        cmd.extend(["-framework", fw])
    cmd.extend(extra_flags)
    cmd.extend(str(p) for p in paths)
    cmd.extend(["-o", str(tmp_bin)])

    res = subprocess.run(
        cmd,
        cwd=cwd,
        env=swift_compile_env(env),
        capture_output=True,
        text=True,
        timeout=timeout,
    )
    if res.returncode != 0:
        try:
            tmp_bin.unlink(missing_ok=True)
        except OSError:
            pass
        raise AssertionError(f"swiftc failed ({mod}):\n{res.stdout}\n{res.stderr}")
    os.replace(tmp_bin, target)
    return target


def typecheck_swift(
    sources: Iterable[str | Path],
    *,
    frameworks: Sequence[str] = (),
    extra_flags: Sequence[str] = (),
    timeout: int = 180,
    cwd: Path = ROOT,
    env: Mapping[str, str] | None = None,
) -> None:
    """Run `swiftc -typecheck` with shared module cache and content-addressed stamp."""
    paths = _resolve_sources(sources)
    mod = _normalize_module_name(paths[-1].stem)
    digest = _content_hash(
        "typecheck",
        paths,
        parse_as_library=False,
        frameworks=frameworks,
        extra_flags=extra_flags,
        module_name=mod,
    )
    stamp = cache_root() / "typecheck" / f"{mod}_{digest}.ok"
    if stamp.is_file():
        return

    cmd: list[str] = [
        swiftc_path(),
        "-typecheck",
        "-module-cache-path",
        str(cache_root() / "module-cache"),
    ]
    for fw in frameworks:
        cmd.extend(["-framework", fw])
    cmd.extend(extra_flags)
    cmd.extend(str(p) for p in paths)
    res = subprocess.run(
        cmd,
        cwd=cwd,
        env=swift_compile_env(env),
        capture_output=True,
        text=True,
        timeout=timeout,
    )
    if res.returncode != 0:
        raise AssertionError(f"swiftc -typecheck failed ({mod}):\n{res.stdout}\n{res.stderr}")
    stamp.write_text("ok\n", encoding="utf-8")


def run_swift_check(
    sources: Iterable[str | Path],
    *,
    args: Sequence[str] = (),
    env: Mapping[str, str] | None = None,
    cwd: Path | None = ROOT,
    parse_as_library: bool = True,
    frameworks: Sequence[str] = (),
    extra_flags: Sequence[str] = (),
    module_name: str | None = None,
    compile_timeout: int = 180,
    run_timeout: int = 30,
    check: bool = True,
) -> subprocess.CompletedProcess[str]:
    """Compile (or reuse cached binary) and run a Swift check executable."""
    binary = compile_swift(
        sources,
        parse_as_library=parse_as_library,
        frameworks=frameworks,
        extra_flags=extra_flags,
        module_name=module_name,
        timeout=compile_timeout,
    )
    res = subprocess.run(
        [str(binary), *map(str, args)],
        cwd=cwd,
        env=env,
        capture_output=True,
        text=True,
        timeout=run_timeout,
    )
    if check and res.returncode != 0:
        raise AssertionError(
            f"Swift check exited with {res.returncode} ({binary.name}):\n{res.stdout}\n{res.stderr}"
        )
    return res
