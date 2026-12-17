#!/bin/bash
# 编译并运行多设备同步层的集成检查（Tokei/Tests/SyncIntegrationChecks.swift）。
# 编译产物按「源码 + 编译器 + SDK」的指纹缓存，源码没变就直接复用。
set -o errexit -o nounset -o pipefail
package_dir="$(cd "$(dirname "$0")/.." && pwd)"
cd "$package_dir"

# 测试会把 HOME 指到临时目录；缓存要放在真实用户目录下，才能跨测试复用。
if [ -n "${TOKEI_TEST_SWIFT_CACHE:-}" ]; then
  cache_root="$TOKEI_TEST_SWIFT_CACHE"
else
  real_home="${HOME:-}"
  case "$real_home" in
    ""|*tokei-test-home-*) real_home="$(/usr/bin/dscl . -read "/Users/$(id -un)" NFSHomeDirectory | awk '{print $2}')" ;;
  esac
  cache_root="$real_home/Library/Caches/tokei-test-swift-cache"
fi
module_cache="$cache_root/sync-integration-mc"
binaries="$cache_root/sync-integration-bins"
mkdir -p "$module_cache" "$binaries"

sources=(
  Sources/TokeiCore/TokeiPaths.swift
  Sources/TokeiCore/QuotaPolicy.swift
  Sources/TokeiCore/AtomicFileStore.swift
  Sources/Tokei/Model.swift
  Sources/Tokei/DashboardModels.swift
  Sources/Tokei/L10n.swift
  Sources/Tokei/SyncModels.swift
  Sources/Tokei/SyncManager.swift
  Sources/Tokei/SyncSettingsFile.swift
  Sources/Tokei/SyncPeerLoader.swift
  Sources/Tokei/SyncPeriods.swift
  Sources/Tokei/SyncUsageMerge.swift
  Sources/Tokei/SyncGitTransaction.swift
  Tests/SyncIntegrationChecks.swift
)

sdk="${SDKROOT:-}"
if [ -z "$sdk" ] && command -v xcrun >/dev/null 2>&1; then
  sdk="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
fi
fingerprint="$(
  {
    swiftc --version 2>&1
    printf 'sdk=%s\n' "$sdk"
    for source in "${sources[@]}"; do
      printf '== %s\n' "$source"
      cat "$source"
    done
  } | shasum -a 256 | cut -c1-24
)"

binary="$binaries/sync-checks-$fingerprint"
if [ ! -x "$binary" ]; then
  partial="$binary.partial.$$"
  trap 'rm -f "$partial"' EXIT
  CLANG_MODULE_CACHE_PATH="$module_cache" SWIFT_MODULECACHE_PATH="$module_cache" \
    swiftc -parse-as-library -j 1 \
      -module-name SyncIntegrationChecks \
      -module-cache-path "$module_cache" \
      "${sources[@]}" -o "$partial"
  mv -f "$partial" "$binary"
  trap - EXIT
fi

exec "$binary" "$@"
