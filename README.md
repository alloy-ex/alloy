# Alloy

[![Hex.pm](https://img.shields.io/hexpm/v/alloy.svg)](https://hex.pm/packages/alloy)
[![CI](https://github.com/alloy-ex/alloy/actions/workflows/ci.yml/badge.svg)](https://github.com/alloy-ex/alloy/actions/workflows/ci.yml)
[![Docs](https://img.shields.io/badge/hex-docs-blue.svg)](https://hexdocs.pm/alloy)
[![License](https://img.shields.io/hexpm/l/alloy.svg)](LICENSE)

**Minimal, OTP-native agent loop for Elixir.**

Alloy is the completion-tool-call loop and nothing else. Send messages to any LLM, execute tool calls, loop until done. Swap providers with one line. No opinions on sessions, persistence, memory, scheduling, or UI — those belong in your application, where OTP already gives you the runtime.

Alloy is a harness, not a framework. Pure BEAM/HTTP, four runtime dependencies, ~17,800 lines — small enough to inspect end-to-end, and everything beyond the loop is a [recipe](https://hexdocs.pm/alloy/sub-agents.html) built on the primitives, not a subsystem.

```elixir
{:ok, result} = Alloy.run("What's the weather in Sydney?",
  provider: {Alloy.Provider.OpenAI, api_key: System.get_env("OPENAI_API_KEY"), model: "gpt-5.4"},
  tools: [MyApp.Tools.Weather]
)

result.text #=> "It's 22°C and clear in Sydney."
```

## Why Alloy?

Most agent frameworks try to be everything — sessions, memory, RAG, multi-agent orchestration, scheduling, UI. Alloy does one thing well: the agent loop. The BEAM makes the rest cheaper than a framework can: sub-agents are supervised function calls ([recipe](https://hexdocs.pm/alloy/sub-agents.html)), MCP servers mount as tools ([recipe](https://hexdocs.pm/alloy/mcp-tools.html)), parallel tool execution is `Task.Supervisor`, and crash isolation is just processes.

## Design Boundary

Alloy stays minimal by owning protocol and loop concerns, not application
workflows.

What belongs in Alloy:
- Provider wire-format translation
- Tool-call / completion loop mechanics
- Normalized message blocks
- Opaque provider-owned state such as stored response IDs
- Provider response metadata such as citations or server-side tool telemetry

What does not belong in Alloy:
- Sessions and persistence policy
- File storage, indexing, or retrieval workflows
- UI rendering for citations, search, or artifacts
- Scheduling, background job orchestration, or dashboards
- Tenant plans, quotas, billing, or hosted infrastructure policy

Rule of thumb: if the feature is required to speak a provider API correctly,
and could help any Alloy consumer, it likely belongs here. If it needs a
database table, product defaults, UI decisions, or tenancy logic, it belongs in
your application layer.

## Non-goals

Alloy does not own multi-agent orchestration; use the
[sub-agents recipe](https://hexdocs.pm/alloy/sub-agents.html), where an agent
spawns itself via a function call. Alloy does not ship filesystem or shell
tools, CLI subprocess runners, or memory stores — your application owns its
tools and sandbox boundary. Sessions, persistence, scheduling, hosted queues,
dashboards, and UI stay in your application layer. The library stays small so
those choices remain yours.

## What's in the box

- **5 HTTP providers** — Anthropic, Gemini, OpenAI, xAI, and OpenAICompat (works with any OpenAI-compatible API: Ollama, OpenRouter, DeepSeek, Mistral, Groq, Together, etc.)
- **Composable tools** — `Alloy.Tool` behaviour (with `resolve_path/2` for safe path enforcement and `native_types/0` for provider-native tools), inline tools (`Alloy.Tool.inline/1`), and reusable single-tool execution (`Alloy.Tool.Executor.run_tool/3`) with native `:parent_call_id` and streaming `:tool_update` events
- **Multimodal & major-lab wire parity** — portable image URLs and PDF/document blocks (`data:`, `uri:`, or origin-scoped `file_id:`), dynamic 0-arity `:api_key` callbacks with `:origin_key` isolation, Anthropic `:cache` TTL / `:web_search`, OpenAI/xAI prompt cache keys, and Gemini provider-config `:cached_content`, `:google_search`, `:url_context`, and `:code_execution` (note: top-level `code_execution: true` on `Alloy.run/2` applies to Anthropic only)
- **Portable `:reasoning` & uniform v1 streaming** — single `:reasoning` knob across all 5 providers plus versioned `:turn_start`, `:turn_end`, `:text_delta`, `:thinking_delta`, `:tool_call_delta`, `:tool_start`, `:tool_update`, and `:tool_end` envelopes (`docs/events.md`)
- **Interactive loop controls** — lock-free cooperative cancellation (`Alloy.Cancel`), mid-run `:steering` between tool batches, and completion `:follow_up` queues alongside `:output_schema`, `until_tool`, and `stop_after_tool`
- **Middleware** — custom hooks, tool blocking, argument editing, result rewriting
- **Context compaction** — middleware, on by default: tool-result clearing plus summary-based compaction when approaching token limits, with configurable reserve and fallback to truncation
- **Prompt caching** — Anthropic `cache: true` / `cache: %{ttl: "1h"}`, OpenAI/xAI `:prompt_cache_key`, and Gemini `:cached_content`
- **Reasoning blocks** — OpenAI encrypted reasoning, Anthropic and Gemini signed thinking, and DeepSeek/Kimi/GLM `reasoning_content` are kept as blocks and sent back the way each API requires
- **Tool guardrails** — `concurrent?/0` controls parallel execution, `max_result_chars/0` caps output, prompt-too-long auto-recovery, and optional JSON Schema validation (`tool_validation: :schema`)
- **Structured output** — portable `:output_schema` (translated to each provider's native JSON Schema field and decoded into `result.output`) plus `until_tool` / `stop_after_tool` for tool-enforced output
- **Provider passthrough** — `extra_body` injects arbitrary provider-specific params (response_format, temperature, reasoning_effort)
- **Telemetry** — run, turn, provider, tool, event, and compaction lifecycle events for OTEL/logging/metrics (see [OpenTelemetry recipe](docs/recipes/opentelemetry.md))
- **Budget limits** — a small `:before_completion` middleware [recipe](#budget-limits) prices usage and halts the run
- **Pluggable model catalog** — `Alloy.ModelCatalog` behaviour with required `context_window/1`, optional `max_output_tokens/1`, `capabilities/1`, and `pricing/1`, plus `Alloy.ModelCatalog.info/2` (see [`llm_db` recipe](docs/recipes/llm-db-catalog.md))
- **Small, inspectable core** — 100% pure BEAM/HTTP, 4 mandatory runtime dependencies (`req`, `mint`, `jason`, `telemetry`) plus optional `ex_json_schema`

## Installation

Add `alloy` to your dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:alloy, "~> 0.17"}
  ]
end
```

Upgrading from 0.16? See [Upgrading to 0.17](docs/upgrading-to-0.17.md).
For a supervised agent process — sessions, async dispatch over
Phoenix.PubSub, backpressure, and ready-made memory stores — see
[`alloy_agent`](https://github.com/alloy-ex/alloy_agent) (and
[Upgrading to 0.13](docs/upgrading-to-0.13.md) for the runtime split).

## Quick Start

Prefer a runnable version? [![Run in Livebook](https://livebook.dev/badge/v1/blue.svg)](https://livebook.dev/run?url=https%3A%2F%2Fraw.githubusercontent.com%2Falloy-ex%2Falloy%2Fmain%2Flivebooks%2Fquickstart.livemd)

### Simple completion

```elixir
{:ok, result} = Alloy.run("What is 2+2?",
  provider: {Alloy.Provider.Anthropic, api_key: "sk-ant-...", model: "claude-sonnet-5-5"}
)

result.text #=> "4"
```

### Agent with tools

```elixir
{:ok, result} = Alloy.run("Look up order #42 and check its shipping status",
  provider: {Alloy.Provider.Gemini,
    api_key: "...", model: "gemini-3.8-flash"},
  tools: [MyApp.Tools.GetOrder, MyApp.Tools.CheckShipping],
  max_turns: 10
)
```

For new Gemini integrations, Google recommends `gemini-3.8-flash` or
`gemini-3.5-flash-lite`; 2.5 access is restricted to prior active users. See
[provider compatibility](docs/provider-compatibility.md).

### Swap providers in one line

```elixir
# The same tools and conversation work with any provider
opts = [tools: [MyApp.Tools.Lookup], max_turns: 10]

# Anthropic
Alloy.run("Look up account 42", [{:provider, {Alloy.Provider.Anthropic, api_key: "...", model: "claude-sonnet-5-5"}} | opts])

# OpenAI (Responses API)
Alloy.run("Look up account 42", [{:provider, {Alloy.Provider.OpenAI, api_key: "...", model: "gpt-6.1-sol"}} | opts])

# Gemini
Alloy.run("Look up account 42", [{:provider, {Alloy.Provider.Gemini, api_key: "...", model: "gemini-3.8-flash"}} | opts])

# xAI (Responses API; its Chat Completions API is legacy and returns no reasoning)
Alloy.run("Look up account 42", [{:provider, {Alloy.Provider.XAI, api_key: "...", model: "grok-4.7"}} | opts])

# DeepSeek (thinking mode; reasoning_content is sent back as the API requires)
Alloy.run("Look up account 42", [{:provider, {Alloy.Provider.OpenAICompat, api_key: "...", api_url: "https://api.deepseek.com", model: "deepseek-v4-pro"}} | opts])

# Any OpenAI-compatible API (Ollama, OpenRouter, Mistral, Groq, etc.)
Alloy.run("Look up account 42", [{:provider, {Alloy.Provider.OpenAICompat, api_url: "http://localhost:11434", model: "llama4"}} | opts])
```

### Streaming

For a one-shot run, use `Alloy.stream/3`:

```elixir
{:ok, result} =
  Alloy.stream("Explain OTP", fn chunk ->
    IO.write(chunk)
  end,
    provider: {Alloy.Provider.OpenAI, api_key: "...", model: "gpt-5.4"}
  )
```

All built-in HTTP providers stream incrementally. If a custom provider doesn't implement
`stream/4`, the turn loop falls back to `complete/3` automatically.

`Alloy.run/2` remains the buffered convenience API. Use `Alloy.stream/3`
when you want the same one-shot flow with token streaming.

### Provider-owned state

Some provider APIs keep state on their side, such as stored OpenAI/xAI
response IDs or an Anthropic code-execution container. That transport
concern lives in Alloy; your app decides whether and how to persist it.

Results expose provider-owned state in `result.metadata.provider_state`.
Pass it back with the conversation when you continue a run, and the provider
reuses what it needs (for example the code-execution container):

```elixir
{:ok, next_result} =
  Alloy.run("Keep going",
    messages: result.messages,
    provider: {Alloy.Provider.Anthropic,
      api_key: System.get_env("ANTHROPIC_API_KEY"),
      model: "claude-sonnet-5-5",
      provider_state: result.metadata.provider_state
    }
  )
```

By default every request carries the full conversation. To continue an
OpenAI or xAI response stored server-side instead, pass its ID as
`previous_response_id:` together with **only the new messages**: the server
prepends the stored conversation, so sending the full history too would
duplicate it and bill it twice.

```elixir
{:ok, next_result} =
  Alloy.run("Keep going",
    provider: {Alloy.Provider.XAI,
      api_key: System.get_env("XAI_API_KEY"),
      model: "grok-4.7",
      previous_response_id: result.metadata.provider_state.response_id
    }
  )
```

Without `previous_response_id` (and with `store` not `true`), the OpenAI and
xAI providers run stateless: they request encrypted reasoning and send
returned reasoning items back verbatim before their related function calls;
`result.text` ignores those opaque blocks.

### Provider-native tools and citations

Responses-compatible providers can expose built-in server-side tools without
leaking those wire details into your app layer.

For xAI search tools:

```elixir
{:ok, result} =
  Alloy.run("Summarise the latest xAI docs updates",
    provider: {Alloy.Provider.XAI,
      api_key: System.get_env("XAI_API_KEY"),
      model: "grok-4.7",
      web_search: %{allowed_domains: ["docs.x.ai"]},
      include: ["inline_citations"]
    }
  )
```

Citation metadata is exposed in two places:
- `result.metadata.provider_response.citations` for provider-level citation data
- assistant text blocks may include `:annotations` for inline citation spans

### Overriding model metadata

Alloy defaults to a 200,000-token compaction budget unless you pass
`max_tokens:`, `model_metadata_overrides:`, or a custom `model_catalog:`.
Override context windows directly in config for exact models or custom suffix
patterns:

```elixir
{:ok, result} = Alloy.run("Summarise this repository",
  provider: {Alloy.Provider.OpenAI, api_key: "...", model: "gpt-5.4"},
  model_metadata_overrides: %{
    "gpt-5.4" => 922_000,
    "acme-reasoner" => %{limit: 640_000, suffix_patterns: ["", ~r/^-\d{4}\.\d{2}$/]}
  }
)
```

Set `max_tokens` explicitly when you want a fixed compaction budget. Otherwise
Alloy derives it from the current model, including after
`Alloy.Agent.Config.with_provider/2` switches to a different provider model.

### Cooperative cancellation, steering, and follow-up

Control long-running interactive loops without killing the host process:

```elixir
token = Alloy.Cancel.new()

task =
  Task.async(fn ->
    Alloy.run("Analyze the customer report and file a summary",
      provider: {Alloy.Provider.Anthropic, api_key: "...", model: "claude-sonnet-5-5"},
      tools: [MyApp.Tools.FetchReport, MyApp.Tools.SaveSummary],
      reasoning: :medium,
      cancel_token: token,
      steering: fn _state -> MyApp.Queue.pop_steering(run_id) end,
      follow_up: fn _state -> MyApp.Queue.pop_follow_up(run_id) end
    )
  end)

# From another process (e.g. a LiveView cancel button):
Alloy.Cancel.cancel(token)
{:error, %Alloy.Result{status: :cancelled, error: :cancelled}} = Task.await(task)
```

### Pluggable model catalog

Alloy is a harness, not a model database — the minimal default catalog
(`Alloy.ModelMetadata`) falls back to `200_000` tokens with zero hardcoded
vendor tables. For live vendor context windows, output limits, capabilities,
and pricing, implement `Alloy.ModelCatalog` and pass it via `model_catalog:`.
See the [`llm_db` catalog recipe](docs/recipes/llm-db-catalog.md) for a full
provider-scoped [`LLMDB`](https://hex.pm/packages/llm_db) adapter and
`Alloy.ModelCatalog.info/2` usage:

```elixir
{:ok, result} = Alloy.run("Summarise this repository",
  provider: {Alloy.Provider.Anthropic, api_key: "...", model: "claude-sonnet-4-6"},
  model_catalog: MyApp.LlmDbCatalog.Anthropic
)

Alloy.ModelCatalog.info(MyApp.LlmDbCatalog.Anthropic, "claude-sonnet-4-6")
```

Resolution order: explicit `max_tokens` → `model_metadata_overrides` →
`model_catalog` → default window. Returning `nil` for an unknown model is
fine — Alloy falls back to the default.

Use `compaction:` when you want to tune how much room Alloy reserves before it
compacts older context:

```elixir
{:ok, result} = Alloy.run("Summarise this repository",
  provider: {Alloy.Provider.OpenAI, api_key: "...", model: "gpt-5.4"},
  compaction: [
    reserve_tokens: 12_000,
    keep_recent_tokens: 8_000,
    clear_tool_results: true,
    keep_recent_tool_results: 3,
    fallback: :truncate
  ]
)
```

Alloy first clears old `tool_result` content in one batch, preserving the
newest `keep_recent_tool_results` results, then only calls the summarizer if
the run is still over budget. Batched clearing matters with prompt caching:
clearing invalidates cached prefixes, so Alloy amortizes that cost instead of
dripping changes across turns. The estimate counts the system prompt, tool
definitions and every message block.

Whenever compaction changes history, every thinking block is removed,
including the turn in progress: Claude 5.x rejects signed thinking whose
earlier history changed, and removing all of it is the documented way to
keep the transcript valid. Under manual thinking, which requires the turn in
progress to start with thinking, that turn keeps it. Compaction never splits
a tool call from its result.

Set `summary_system_prompt:` and `summary_prompt:` inside `compaction:` when
your application needs to own the handoff format. Both values must be strings;
omitting them uses Alloy's default summary prompts.

Compaction is ordinary middleware, `Alloy.Context.Compactor`, which
`Alloy.run/2` puts last in `:middleware` so it budgets inputs prepared by
earlier middleware. Pass `compaction: false` to turn it
off (for example when your application manages context itself), or list the
compactor in `:middleware` to choose where it runs. When the provider rejects
a request as too long, the loop runs the `:on_context_overflow` hook — the
compactor forces a compaction there — and retries once if the history
changed.

### Budget limits

Price the accumulated usage in `:before_completion` middleware, which runs
before every provider request, and halt when the run reaches its limit:

```elixir
defmodule MyApp.BudgetGuard do
  @behaviour Alloy.Middleware

  # USD per million tokens for the model you run.
  @input_per_m 3.0
  @output_per_m 15.0

  @impl true
  def call(:before_completion, state) do
    limit = Map.fetch!(state.config.context, :max_budget_cents)
    usage = Alloy.Usage.estimate_cost(state.usage, @input_per_m, @output_per_m)

    if usage.estimated_cost_cents >= limit,
      do: {:halt, "budget of #{limit} cents reached"},
      else: state
  end

  def call(_hook, state), do: state
end

Alloy.run(prompt,
  provider: provider,
  middleware: [MyApp.BudgetGuard],
  context: %{max_budget_cents: 50}
)
```

A halted run returns `{:error, result}` with `status: :halted`.
`estimate_cost/3` prices input and output tokens only; `usage.input_tokens`
is uncached input, so add your provider's cache read and write prices
(`cache_read_input_tokens`, `cache_creation_input_tokens`) if you use prompt
caching. (The `max_budget_cents:` option was removed in 0.13: no built-in
provider reports a cost, so it never fired with them.)

### Anthropic prompt caching

Enable prompt caching to save 60-90% on input tokens. Alloy automatically adds
`cache_control` breakpoints to the system prompt, the last tool definition
that is not `defer_loading`, and the end of the conversation:

```elixir
{:ok, result} = Alloy.run("Explain this codebase",
  provider: {Alloy.Provider.Anthropic,
    api_key: "...", model: "claude-sonnet-5-5",
    cache: true
  },
  tools: [MyApp.Tools.Lookup],
  system_prompt: "You are a senior Elixir developer."
)

# Cache usage is reported in result.usage
result.usage.cache_creation_input_tokens  #=> 1500
result.usage.cache_read_input_tokens      #=> 1500  (on subsequent calls)
```

### Reasoning model support (DeepSeek, Kimi, GLM)

OpenAI-compatible reasoning models that return `reasoning_content` are parsed
into thinking blocks, and the reasoning is sent back on later assistant
messages, which DeepSeek's thinking mode requires during tool calls:

```elixir
{:ok, result} = Alloy.run("Solve this step by step",
  provider: {Alloy.Provider.OpenAICompat,
    api_url: "https://api.deepseek.com",
    api_key: "...", model: "deepseek-v4-pro"
  }
)

# Thinking blocks are preserved in message content
[thinking, text] = hd(result.messages).content
thinking.type     #=> "thinking"
thinking.thinking #=> "Step 1: Let me consider..."
text.type         #=> "text"
text.text         #=> "The answer is 42."
```

### Provider-specific parameters (extra_body)

Pass arbitrary provider-specific parameters via `extra_body`. It merges last,
so it can override any default field:

```elixir
{:ok, result} = Alloy.run("Return JSON",
  provider: {Alloy.Provider.OpenAICompat,
    api_url: "https://api.deepseek.com",
    api_key: "...", model: "deepseek-v4-pro",
    extra_body: %{
      "response_format" => %{"type" => "json_object"},
      "temperature" => 0.3
    }
  }
)
```

Works for any provider param: `reasoning_effort`, `max_completion_tokens`,
`presence_penalty`, etc.

### Telemetry

Alloy emits telemetry events for observability. Attach handlers for OTEL,
logging, or custom metrics:

```elixir
:telemetry.attach_many("my-handler", [
  [:alloy, :run, :start],
  [:alloy, :run, :stop],
  [:alloy, :run, :exception],
  [:alloy, :turn, :start],
  [:alloy, :turn, :stop],
  [:alloy, :turn, :exception],
  [:alloy, :provider, :request],
  [:alloy, :compaction, :cleared],
  [:alloy, :compaction, :done],
  [:alloy, :tool, :start],
  [:alloy, :tool, :stop],
  [:alloy, :event]
], &MyApp.Telemetry.handle_event/4, nil)
```

| Event | Measurements | Metadata |
|-------|-------------|----------|
| `[:alloy, :run, :start]` | `system_time` | `model`, `telemetry_span_context` |
| `[:alloy, :run, :stop]` | `duration_ms` | `status`, `turns`, `model`, `telemetry_span_context` |
| `[:alloy, :run, :exception]` | `duration_ms` | `kind`, `reason`, `stacktrace`, `model`, `telemetry_span_context` |
| `[:alloy, :turn, :start]` | `system_time`, `monotonic_time` | `turn`, `telemetry_span_context` |
| `[:alloy, :turn, :stop]` | `duration`, `monotonic_time` | `turn`, `status`, `telemetry_span_context` |
| `[:alloy, :turn, :exception]` | `duration`, `monotonic_time` | `turn`, `kind`, `reason`, `stacktrace`, `telemetry_span_context` |
| `[:alloy, :provider, :request]` | `duration_ms` | `provider`, `model`, `streaming`, `attempt`, `result` |
| `[:alloy, :compaction, :cleared]` | `results_cleared`, `bytes_cleared` | `turn` |
| `[:alloy, :compaction, :done]` | `messages_before`, `messages_after` | `turn` |
| `[:alloy, :tool, :start]` | `event_seq` | `correlation_id`, `turn`, `tool_id`, `tool_name`, optional `parent_call_id` |
| `[:alloy, :tool, :stop]` | `event_seq`, `duration_ms` | `correlation_id`, `turn`, `tool_id`, `tool_name`, `error`, `start_event_seq`, optional `parent_call_id` |
| `[:alloy, :turn, :prompt_too_long_recovery]` | — | `turn`, `retry` |
| `[:alloy, :event]` | `seq` | `v`, `event`, `correlation_id`, `turn` |

Each turn's stop fires when that turn ends. A turn the loop continues past
reports `status: :running`; the run's outcome is on `[:alloy, :run, :stop]`.
`[:alloy, :run, :exception]` and `[:alloy, :turn, :exception]` strip function
arguments from `:stacktrace` while carrying the raw `:reason` (matching
`:telemetry.span/3`), so telemetry handlers exporting to external backends
should record only the exception module or crash kind. See
[OpenTelemetry tracing recipe](docs/recipes/opentelemetry.md) for a
copy-pasteable GenAI OTel bridge.

### Structured output with `:output_schema` or `until_tool`

Pass `:output_schema` to request native JSON Schema output across Anthropic,
OpenAI, xAI, OpenAICompat, and Gemini and decode/validate the result into
`result.output`:

```elixir
schema = %{
  type: "object",
  properties: %{answer: %{type: "string"}, confidence: %{type: "number"}},
  required: ["answer", "confidence"],
  additionalProperties: false
}

{:ok, result} = Alloy.run("What is the capital of France?",
  provider: {Alloy.Provider.Anthropic, api_key: "...", model: "claude-sonnet-5-5"},
  output_schema: schema
)

result.output
#=> %{"answer" => "Paris", "confidence" => 0.99}
```

Invalid, truncated, refused, missing, or non-conforming output fails terminally
with `{:error, result}` (`output: nil`, `result.metadata.run.output_error`);
full Draft 4/6/7 validation runs when optional `:ex_json_schema` is loaded
(otherwise top-level `type`/`required` only). `:name` and `:strict` (default
`true`) apply to OpenAI, xAI, and OpenAICompat and are ignored on Anthropic
and Gemini. See `Alloy.OutputSchema` and
[Provider compatibility](docs/provider-compatibility.md) for full failure,
strict-mode, and tool-combination details.

Or force the model to call a specific tool before the loop completes using
`until_tool` (optionally paired with `stop_after_tool`):

```elixir
defmodule SubmitAnswer do
  @behaviour Alloy.Tool
  def name, do: "submit_answer"
  def description, do: "Submit your final answer as structured data."
  def input_schema do
    %{type: "object", properties: %{
      answer: %{type: "string"},
      confidence: %{type: "number", minimum: 0, maximum: 1}
    }, required: ["answer", "confidence"]}
  end
  def execute(input, _ctx), do: {:ok, "Received: #{input["answer"]}"}
end

{:ok, result} = Alloy.run("What is the capital of France?",
  provider: {Alloy.Provider.Anthropic, api_key: "...", model: "claude-sonnet-5-5"},
  tools: [SubmitAnswer],
  until_tool: "submit_answer"
)
```

The target tool's call has to succeed: a call that errors, is blocked by
middleware, or names an unknown tool does not satisfy `until_tool`.

### Middleware: editing tool arguments

Edits pass through later middleware; block and halt stop the chain. See
[loop controls](docs/loop-controls.md) for result hooks, schema validation,
successful tool completion, request preparation, and transcript repair.

Middleware can return `{:edit, modified_call}` from `:before_tool_call` to rewrite
tool arguments before execution (e.g., policy enforcement, input sanitization):

```elixir
defmodule SanitizeBash do
  @behaviour Alloy.Middleware

  def call(:before_tool_call, state) do
    call = state.config.context[:current_tool_call]

    if call[:name] == "bash" && String.contains?(call[:input]["command"], "rm ") do
      {:edit, %{call | input: %{"command" => "echo 'rm commands are blocked'"}}}
    else
      state
    end
  end

  def call(_hook, state), do: state
end
```

### Supervised agents and async dispatch

A GenServer agent with conversation state, PubSub broadcast for LiveView,
and request queueing lives in the
[`alloy_agent`](https://github.com/alloy-ex/alloy_agent) project
(not yet published to Hex as of this release):

```elixir
{:ok, agent} = AlloyAgent.start_link(
  provider: {Alloy.Provider.Anthropic, api_key: "...", model: "claude-sonnet-5-5"},
  tools: [MyApp.Tools.Lookup, MyApp.Tools.Update]
)

{:ok, response} = AlloyAgent.chat(agent, "What does this project do?")
```

Without it, `Alloy.run/2` inside your own `Task.Supervisor` or GenServer is
all a supervised agent needs: pass `messages: previous_result.messages` to
continue a conversation.

## Providers

| Vendor | Recommended Module | Example Models |
|--------|---------------------|----------------|
| Anthropic | `Alloy.Provider.Anthropic` | `claude-opus-5-5`, `claude-sonnet-5-5`, `claude-haiku-5-5` |
| Gemini | `Alloy.Provider.Gemini` | `gemini-3.8-flash`, `gemini-3.5-flash-lite` |
| OpenAI | `Alloy.Provider.OpenAI` | `gpt-6.1-sol`, `gpt-6-astra`, `gpt-6-luna` |
| xAI | `Alloy.Provider.XAI` | `grok-4.7`, `grok-4.3` |
| Other OpenAI-compatible APIs | `Alloy.Provider.OpenAICompat` | DeepSeek `deepseek-v4-pro`, Moonshot `kimi-k2.6`, plus Ollama, OpenRouter, Mistral, Groq, Together |

The table lists current example IDs, not a built-in catalog or a live-tested
model allowlist. Alloy uses a 200,000-token compaction budget by default; set
`max_tokens`, `model_metadata_overrides`, or a `model_catalog` (such as
[`llm_db`](docs/recipes/llm-db-catalog.md)) for model-specific windows. Check
[provider compatibility](docs/provider-compatibility.md) for context overrides,
adaptive thinking, and MCP version constraints.

Use `Alloy.Provider.OpenAI` for OpenAI Responses and `Alloy.Provider.XAI` for
xAI Responses. Current OpenAI models (GPT-5.4 and later) only call tools with
reasoning on through the Responses API, so use `Alloy.Provider.OpenAI` rather
than `OpenAICompat` for them. Use `Alloy.Provider.Gemini` for Gemini's native
GenerateContent API, and `Alloy.Provider.OpenAICompat` for chat-completions
compatible APIs and local runtimes: set `api_url`, `model`, and optionally
`api_key` and `chat_path`.

No built-in provider sends a default output cap except Anthropic, whose API
requires one (16,000 tokens by default). Reasoning counts against the cap on
current models, so set `:max_tokens` only when you want a hard limit; a
truncated answer completes with `result.stop_reason == :max_tokens`.

**Portable reasoning & Anthropic thinking.** Use top-level (or provider-level)
`:reasoning` (`:off | :low | :medium | :high | :xhigh | %{effort: ..., display: ...}`)
across all 5 built-in HTTP providers. Explicit `extra_body` overrides
`:reasoning` when you need vendor-specific controls:

```elixir
{Alloy.Provider.Anthropic,
 api_key: "...",
 model: "claude-sonnet-5-5",
 reasoning: %{effort: :high, display: :summarized}}
```

## Tools

Tool calls run in the order the model made them; consecutive calls to
concurrency-safe tools run in parallel. Input that is not a map, or is
missing a schema's `required` keys, is returned to the model as an error
before `execute/2` runs.

### Custom tools

```elixir
defmodule MyApp.Tools.WebSearch do
  @behaviour Alloy.Tool

  @impl true
  def name, do: "web_search"

  @impl true
  def description, do: "Search the web for information"

  @impl true
  def input_schema do
    %{
      type: "object",
      properties: %{query: %{type: "string", description: "Search query"}},
      required: ["query"],
      additionalProperties: false
    }
  end

  @impl true
  def strict?, do: true

  @impl true
  def execute(%{"query" => query}, _context) do
    # Your implementation here
    {:ok, "Results for: #{query}"}
  end
end
```

Prefer strict mode for tools that have stable schemas. Set `strict?/0` on a
module tool, or `strict: true` on an inline tool, and include
`additionalProperties: false` in the top-level JSON Schema. Alloy validates
that requirement instead of silently rewriting your schema. OpenAI strict mode
also requires every property to be listed in `required`.

For Anthropic advanced tool use, add `input_examples/0` or `input_examples:`
with representative argument maps to improve parameter selection. Set
`defer_loading?/0` or `defer_loading: true` for tools that should be exposed
through Anthropic's deferred-loading path; other providers ignore these fields.

### Inline tools

For one-off tools, or tools discovered at runtime (an MCP server's tool
list, user-defined actions from a database), define a tool as data with
`Alloy.Tool.inline/1` — no module needed. Inline tools and tool modules
mix freely in `tools:`:

```elixir
weather =
  Alloy.Tool.inline(
    name: "get_weather",
    description: "Get current weather for a location",
    input_schema: %{
      type: "object",
      properties: %{location: %{type: "string"}},
      required: ["location"]
    },
    execute: fn %{"location" => loc}, _context ->
      {:ok, MyApp.Weather.current(loc)}
    end
  )

{:ok, result} = Alloy.run("What's the weather in Sydney?",
  provider: provider,
  tools: [weather, MyApp.Tools.Lookup]
)
```

Optional fields mirror the behaviour's optional callbacks: `concurrent?:`,
`max_result_chars:`, `allowed_callers:`, `result_type:`. See
`Alloy.Tool.Inline` for details.

### Code execution (Anthropic)

Enable Anthropic's server-side code execution sandbox:

```elixir
{:ok, result} = Alloy.run("Calculate the first 20 Fibonacci numbers",
  provider: {Alloy.Provider.Anthropic, api_key: "...", model: "claude-sonnet-5-5"},
  code_execution: true
)
```

Anthropic runs server tools itself, so Alloy never answers their calls. To let
Claude call one of your tools from inside code execution (programmatic tool
calling), set `allowed_callers: [:code_execution]` on the tool; Alloy keeps
the code-execution container across turns in `provider_state`. Add other
server tools — web search, web fetch, `mcp_toolset`, tool search — with the
provider's `:server_tools` option, alongside your own tools:

```elixir
{Alloy.Provider.Anthropic,
 api_key: "...",
 model: "claude-sonnet-5-5",
 server_tools: [%{type: "web_search_20260209", name: "web_search", max_uses: 5}]}
```

## Architecture

```
Alloy.run/2                    One-shot agent loop (pure function)
Alloy.Agent.Turn               Single turn: call provider → execute tools → return
Alloy.Provider                 Behaviour: translate wire format ↔ Alloy.Message
Alloy.Tool                     Behaviour: name, description, input_schema, execute
Alloy.Middleware               Pipeline: custom hooks, tool blocking
Alloy.Context.Compactor        Compaction middleware (on by default)
```

The supervised runtime (GenServer agents, PubSub, sessions, memory stores)
is the separate [`alloy_agent`](https://github.com/alloy-ex/alloy_agent)
package.

Sessions, persistence, multi-agent coordination, scheduling, skills, and UI
belong in your application layer. See [Anvil](https://github.com/alloy-ex/anvil)
for a reference Phoenix application built on Alloy.

## License

MIT — see [LICENSE](LICENSE).

## Releases

Published package versions are available on [Hex](https://hex.pm/packages/alloy)
and release notes live in [CHANGELOG.md](CHANGELOG.md).
