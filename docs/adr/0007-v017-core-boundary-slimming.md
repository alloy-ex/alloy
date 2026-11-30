# ADR 0007: v0.17 Core Boundary Slimming

- **Date:** 2026-11-28
- **Status:** Accepted

## Context

After shipping `v0.16.0` (major-lab wire parity, uniform v1 streaming events,
cooperative cancellation, `:steering`/`:follow_up`, `Executor.run_tool/3`, and
pluggable `Alloy.ModelCatalog`), a product-footprint audit of `lib/` showed that
four optional domain subsystems accounted for ~3,500 lines (~16.4%) of core
library code and all OS subprocess management:

1. `Alloy.Provider.Codex` (`codex.ex`, `codex_runner.ex`, `codex_session.ex`) —
   the only provider spawning an external OS CLI binary and maintaining local
   thread continuation state.
2. `Alloy.Tool.Core.{Bash,Read,Write,Edit}` (+ `Bash.OutputWorker`) —
   coding-agent filesystem and shell tools carrying POSIX process-group cleanup,
   restricted-shell heuristics, and output spill callbacks.
3. `Alloy.OSProcess` — POSIX signal-group wrapper used solely by `CodexRunner`
   and `Tool.Core.Bash`.
4. `Alloy.ModelMetadata`'s static vendor model/pricing regex tables (which rot
   on every vendor model launch despite `Alloy.ModelCatalog` + `llm_db`) and
   `Alloy.Memory` (a single-vendor `/memories` tool contract on top of
   `Tool.native_types/0`).

## Decision

For `v0.17.0`, remove these domain modules and retired `v0.13` option guards
from `alloy` core so the core Hex package is a 100% pure BEAM/HTTP agent
harness:

- **Remove** `Alloy.Provider.Codex*`, `Alloy.Tool.Core.*`, `Alloy.OSProcess`,
  `Alloy.Memory*`, `Alloy.Provider.OpenAI.JSONPrefix`, and the `:memory` /
  `:max_budget_cents` / `:extended_thinking` / `:auth_path` shims.
- **Simplify** `Alloy.Provider.OpenAI.Stream` (~764 L → ~320 L) to straight
  pass-through SSE streaming with exact byte-prefix catch-up, treating
  `:tool_call_delta` as a best-effort UI preview while authoritative decoded
  arguments always come from `OpenAI.parse_response/1`.
- **Shrink** `Alloy.ModelMetadata` to a minimal default `Alloy.ModelCatalog`
  (`default_context_window/0` = `200_000`, `context_window/1` = `nil`, plus
  `override_window/2` for `:model_metadata_overrides`), keeping the full
  `Alloy.ModelCatalog` behaviour and `llm_db` recipe intact.
- **Retain** `Alloy.Tool.resolve_path/2`, `Tool.native_types/0`, `Alloy.Testing`,
  `Alloy.Provider.Test`, all 5 native HTTP providers, and all security/SSRF/CVE
  guards (`{:mint, "~> 1.11"}`, local-only `$ref` preflight, secret redaction).

## Consequences

- `alloy` drops from ~21.2k to ~16.9k lines across `lib/` (with large core,
  provider, HTTP, compaction, config, and validation modules decomposed into
  cohesive internal modules under strict Credo defaults) and carries zero OS
  subprocess or POSIX signal-group code.
- Breaking changes are documented in `docs/upgrading-to-0.17.md`; downstream
  apps that want Codex, local coding tools, or `/memories` own them or mount
  them through `Alloy.Provider` and `Alloy.Tool` without modifying `alloy`.
