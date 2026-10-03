#!/bin/sh
# Detached worktree preview only. Never invokes project code, commits or pushes.
exec python3 "$(dirname "$0")/sync_preview.py" "$@"
