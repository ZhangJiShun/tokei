#!/bin/bash
# 快速测试分流脚本：
#   scripts/test-fast.sh         默认：仅跑纯 Python 快速回归（跳过调用 swiftc 的测试）
#   scripts/test-fast.sh --all   跑完整测试套（等价于 python3 -m unittest discover -s tests）
#   scripts/test-fast.sh --swift 只跑包含 swiftc / Swift 集成编译的测试
#   scripts/test-fast.sh --all-parallel  完整测试套，按模块多进程并行跑（约 1 分钟，用法见 scripts/test-parallel.py）
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO"

MODE="fast"
case "${1:-}" in
    "") MODE="fast" ;;
    --all) MODE="all" ;;
    --swift) MODE="swift" ;;
    --all-parallel) MODE="all-parallel" ;;
    -h|--help) sed -n '2,7p' "$0"; exit 0 ;;
    *) echo "未知参数: $1（支持 --all / --all-parallel / --swift / --help）" >&2; exit 1 ;;
esac

if [ "$MODE" = "all-parallel" ]; then
    exec python3 scripts/test-parallel.py
fi

if [ "$MODE" = "all" ]; then
    exec python3 -m unittest discover -s tests
fi

MODULES=()
while IFS= read -r mod; do
    [ -n "$mod" ] && MODULES+=("$mod")
done < <(python3 -c '
import glob, os, sys
mode = sys.argv[1]
for path in sorted(glob.glob("tests/test_*.py")):
    with open(path, encoding="utf-8") as f:
        src = f.read()
    has_swift = ("_swift_harness" in src) or ("swiftc" in src) or ("run-sync-integration-checks" in src)
    if (mode == "swift" and has_swift) or (mode == "fast" and not has_swift):
        print(os.path.splitext(os.path.basename(path))[0])
' "$MODE")

if [ "${#MODULES[@]}" -eq 0 ]; then
    echo "未找到匹配的测试模块（mode=${MODE}）" >&2
    exit 1
fi

echo "==> 运行 ${#MODULES[@]} 个测试模块（mode=${MODE}）"
PYTHONPATH=tests exec python3 -m unittest "${MODULES[@]}"
