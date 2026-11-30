#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

CACHE_BASE="${TOKEI_TEST_SWIFT_CACHE:-}"
if [ -z "$CACHE_BASE" ]; then
  CACHE_HOME="${HOME:-}"
  case "$CACHE_HOME" in
    ""|*tokei-test-home-*)
      USER_NAME="$(id -un)"
      eval "CACHE_HOME=~$USER_NAME"
      ;;
  esac
  CACHE_BASE="$CACHE_HOME/Library/Caches/tokei-test-swift-cache"
fi
MODULE_CACHE="$CACHE_BASE/sync-integration-mc"
BIN_DIR="$CACHE_BASE/sync-integration-bins"
mkdir -p "$MODULE_CACHE" "$BIN_DIR"

SOURCES=(
  "Sources/Tokei/Model.swift"
  "Sources/Tokei/DashboardModels.swift"
  "Sources/TokeiCore/TokeiPaths.swift"
  "Sources/TokeiCore/QuotaPolicy.swift"
  "Sources/TokeiCore/AtomicFileStore.swift"
  "Sources/Tokei/SyncManager.swift"
  "Sources/Tokei/L10n.swift"
  "Tests/SyncManagerIntegrationCheck.swift"
)

SWIFTC_VER="$(swiftc --version 2>&1)"
SDK_SIG="${SDKROOT:-}"
if [ -z "$SDK_SIG" ] && command -v xcrun >/dev/null 2>&1; then
  SDK_SIG="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
fi
HASH="$(
  {
    printf '%s\n%s\n' "$SWIFTC_VER" "$SDK_SIG"
    for src in "${SOURCES[@]}"; do
      printf 'FILE:%s\n' "$src"
      cat "$src"
      printf '\0'
    done
  } | shasum -a 256 | awk '{print substr($1, 1, 24)}'
)"

OUTPUT="$BIN_DIR/SyncManagerIntegrationCheck_${HASH}"
if [ ! -x "$OUTPUT" ]; then
  TMP_BIN="$BIN_DIR/.SyncManagerIntegrationCheck_${HASH}.$$.tmp"
  trap 'rm -f "$TMP_BIN"' EXIT
  CLANG_MODULE_CACHE_PATH="$MODULE_CACHE" \
  SWIFT_MODULECACHE_PATH="$MODULE_CACHE" \
  SWIFTPM_MODULECACHE_OVERRIDE="$MODULE_CACHE" \
  swiftc -parse-as-library \
    -j 1 \
    -module-name SyncManagerIntegrationCheck \
    -module-cache-path "$MODULE_CACHE" \
    "${SOURCES[@]}" \
    -o "$TMP_BIN"
  mv -f "$TMP_BIN" "$OUTPUT"
  trap - EXIT
fi

exec "$OUTPUT" "$@"
