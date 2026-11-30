# Domain Glossary

## Tool Usage

- **Tool**: An AI coding application whose locally persisted model activity is reported separately by Tokei. Prime Agent and Pi Coding Agent are distinct tools even though they share a session format.
- **Session**: One persisted session JSONL file. A Prime Agent root session and each RLM child session are separate sessions.
- **Usage Event**: The usage attached to one persisted assistant message. It represents one provider response and is the unit Tokei adds to token and cost totals.
- **Attributed Child Usage**: A Prime Agent parent-session bookkeeping event that summarizes usage produced by a child session. It is not a usage event and is excluded when the child session's own usage events are available.
- **Project**: The working directory recorded by a session header. Usage from root and child sessions is assigned to that recorded directory.
- **Actual Cost**: Cost persisted with a usage event by the tool. Tokei uses the model price table only when actual cost is absent.

## Architecture & SSOT (macOS Fork)

- **Dual-Zone Upstream Boundary (ADR-001)**: Separates upstream-shared paths (`usage.30s.py`, `Model.swift`, `DataLoader.swift`, `SyncManager.swift`, `Updater.swift`, etc.) from local-owned macOS modules so upstream merges remain low-conflict while local layers stay strictly acyclic and decoupled.
- **TokeiCore (ADR-002)**: Standalone SwiftPM library target (`Tokei/Sources/TokeiCore/`) containing pure Foundation registries, domain logic, and infrastructure primitives with compiler-enforced zero SwiftUI/AppKit dependencies.
- **Four Core SSOTs (ADR-004)**:
  - `ToolRegistry`: Canonical AI tool metadata, identifiers, aliases, and RGB brand colors.
  - `TokeiPaths`: Canonical filesystem locations under `~/.tokei/` and `~/Library/Application Support/Tokei/`.
  - `AppPreferences`: Typed `UserDefaults` keys and default values.
  - `QuotaPolicy`: Canonical quota staleness TTLs, warning/danger thresholds, and alert evaluation.
- **UsageMetrics**: Canonical cross-tool token aggregation and cached formatting (`Fmt`) shared by status bar, overview, and dashboard.
- **WakeSchedulerRuntime**: Unified activity probe, scheduling, offline-safe notifications, and login script helper shared by Claude and Codex auto-wake managers.
- **Chinese-Only L10n (ADR-003)**: Keeps the `L(_:_:)` signature for upstream compatibility while returning formatted Simplified Chinese directly without `.lproj` string tables.
