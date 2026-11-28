# Upgrading to Alloy 0.17

Alloy 0.17 slims the core library down to a pure BEAM/HTTP agent harness by
removing optional domain subsystems that belong in application code or
dedicated companion packages.

## Breaking Changes

### 1. Removed `Alloy.Provider.Codex` (CLI subprocess provider)

`Alloy.Provider.Codex`, `Alloy.Provider.CodexRunner`, `Alloy.Provider.CodexSession`,
and `Alloy.OSProcess` have been removed from core. Alloy now ships 5 pure-HTTP
providers (`Anthropic`, `OpenAI`, `Gemini`, `XAI`, and `OpenAICompat`) with zero
OS subprocess spawning.

**Migration:** If you drive a local CLI agent such as `codex`, implement the
`Alloy.Provider` behaviour in your application (or copy the `v0.16.0` Codex
modules from git tag `v0.16.0` into your own app namespace).

### 2. Removed built-in local coding tools (`Alloy.Tool.Core.*`)

`Alloy.Tool.Core.Bash`, `Alloy.Tool.Core.Read`, `Alloy.Tool.Core.Write`, and
`Alloy.Tool.Core.Edit` have been removed from core.

**Migration:**
- Define application-owned tools via `Alloy.Tool` or `Alloy.Tool.inline/1` with
  your own sandbox/isolation policy.
- `Alloy.Tool.resolve_path/2` (with symlink-safe `:allowed_paths` enforcement)
  remains in core for custom file tools.
- Tools that stream incremental output can call `context[:on_tool_update].(chunk)`
  to emit v1 `:tool_update` events.
- If you want the exact `v0.16.0` implementations, copy `lib/alloy/tool/core/`
  from git tag `v0.16.0` into your application namespace.

### 3. Removed `Alloy.Memory` and the `:memory` shorthand option

`Alloy.Memory`, `Alloy.Memory.Router`, and the top-level `:memory` option on
`Alloy.run/2` / `Alloy.Agent.Config.from_opts/1` have been removed.

**Migration:** `Alloy.Tool` still supports `native_types/0` (and `native_types:`
on `Alloy.Tool.inline/1`), so you can mount Anthropic's native `memory_20250818`
tool (or any custom memory tool) directly in `:tools`:

```elixir
memory_tool =
  Alloy.Tool.inline(
    name: "memory",
    description: "Read and update persistent agent memory",
    input_schema: %{type: "object", properties: %{command: %{type: "string"}}},
    concurrent?: false,
    native_types: %{anthropic: "memory_20250818"},
    execute: &MyApp.MemoryRouter.execute/2
  )

Alloy.run(prompt, provider: provider, tools: [memory_tool])
```

### 4. Minimal `Alloy.ModelMetadata` default catalog

`Alloy.ModelMetadata` no longer embeds a static table of vendor model IDs,
output limits, capability flags, or indicative pricing:

- `Alloy.ModelMetadata.context_window/1` now returns `nil` for all models, so
  runs default to `200_000` tokens (`Alloy.ModelMetadata.default_context_window/0`).
- `Alloy.ModelMetadata.max_output_tokens/1`, `capabilities/1`, and `pricing/1`
  were removed (the optional callbacks on `Alloy.ModelCatalog` remain intact,
  so `Alloy.ModelCatalog.info/2` returns `nil` for those fields when using the
  default catalog).
- `:model_metadata_overrides` entries without `:suffix_patterns` now use exact
  model-name matching; pass `suffix_patterns:` explicitly if you want prefix or
  dated-snapshot matching.

**Migration:** Pass explicit `:max_tokens`, `:model_metadata_overrides`, or a
custom `Alloy.ModelCatalog` implementation (for example backed by `llm_db` —
see [Using `llm_db` as an `Alloy.ModelCatalog`](recipes/llm-db-catalog.md)).

### 5. Removed `v0.13` migration option guards

The legacy `v0.13` deprecation error guards for `:max_budget_cents`,
`Alloy.Provider.Anthropic`'s `:extended_thinking`, and `:auth_path` have been
retired. `:max_budget_cents` now raises the standard unknown-option
`ArgumentError`, and provider-config maps no longer special-case
`:extended_thinking` or `:auth_path`.
