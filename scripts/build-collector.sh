#!/bin/bash
# 把 collector/ 打成单文件 tokei-collector.pyz（python3 -m zipapp），只含 Python 标准库代码。
#   scripts/build-collector.sh            输出到 build/tokei-collector.pyz
#   scripts/build-collector.sh <输出路径>
# 运行：python3 build/tokei-collector.pyz --tools claude,codex
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-$REPO/build/tokei-collector.pyz}"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

mkdir -p "$STAGE/collector" "$(dirname "$OUT")"
# 只打包 .py 源码，不带 __pycache__ 等本机产物
(cd "$REPO/collector" && find . -name '*.py' | sort | while IFS= read -r f; do
    mkdir -p "$STAGE/collector/$(dirname "$f")"
    cp "$f" "$STAGE/collector/$f"
done)
cat > "$STAGE/__main__.py" <<'PY'
import sys

from collector.__main__ import main

sys.exit(main())
PY
python3 -m zipapp "$STAGE" --output "$OUT" --python "/usr/bin/env python3" --compress
echo "已生成 $OUT"
