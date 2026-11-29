# Event envelope specification (v1)

Every event Alloy emits to an `:on_event` callback is wrapped in a
versioned envelope built by `Alloy.Events`. The envelope is part of
Alloy's **protocol surface**: anything documented here is something you
can build UIs and pipelines against, and changes to it follow semver.
Anything *not* documented here (raw payload internals beyond the listed
fields) may change between minor versions.

## Where you receive envelopes

- `Alloy.stream/3` — pass `:on_event` in opts; the callback receives
  every envelope for the run.
- `Alloy.run/2` — pass `:on_event` in opts; the callback receives lifecycle and
  tool envelopes (`:turn_start`, `:turn_end`, `:tool_start`, `:tool_update`,
  `:tool_end`), while streaming delta envelopes (`:text_delta`,
  `:thinking_delta`, `:tool_call_delta`) are produced only by `Alloy.stream/3`.
- `alloy_agent` — `AlloyAgent.Server` passes the same envelopes to its
  callers and PubSub subscribers.

A lower-level analogue is fired for every envelope via `:telemetry` as
`[:alloy, :event]` with measurements `%{seq: seq}` and metadata
`%{v:, event:, correlation_id:, turn:}`. Note that `:thinking_delta`,
`:tool_call_delta`, and `:tool_update` envelopes (and their `[:alloy, :event]`
telemetry) are only produced when `:on_event` is subscribed, so unsubscribed
`Alloy.stream/3` callers preserve retry/fallback resilience across non-text
deltas (while `:text_delta`, `:turn_start`, `:turn_end`, `:tool_start`, and
`:tool_end` always fire telemetry). When `:on_event` is subscribed, emitting
any streaming delta marks the provider attempt as having emitted output and
disables retries and provider fallbacks for that turn.

## Envelope shape

```elixir
%{
  v: 1,                     # envelope version — always 1 for this spec
  seq: 42,                  # monotonically increasing within a run, starts at 1
  correlation_id: "req-x",  # identifies the run (see below)
  turn: 3,                  # agent-loop turn the event belongs to
  ts_ms: 1781234567890,     # System.system_time(:millisecond) at emission
  event: :text_delta,       # event type (atom, see catalog)
  payload: "Hello"          # event-specific payload (see catalog)
}
```

Field guarantees:

- **`v`** — version discriminator. Match on it: `%{v: 1} = envelope`.
- **`seq`** — strictly increasing within one run (atomics-backed). Use it
  to re-order events that arrive out of order (e.g., over PubSub). Do not
  assume contiguity across event types.
- **`correlation_id`** — stable for the whole run. Derived with this
  precedence: `context[:request_id]`, then `context[:correlation_id]`,
  then a generated `"<agent_id>:<random>"`. Set `:request_id` in the
  agent `context:` to correlate envelopes with your own request IDs.
- **`turn`** — the loop turn (1-based) the event was produced in.
- **`ts_ms`** — wall-clock emission time. For ordering, prefer `seq`.

## Event catalog

| `event` | `payload` | Emitted when |
|---|---|---|
| `:turn_start` | `%{turn:}` | a turn begins in `Alloy.Agent.Turn` (both `run/2` and `stream/3`) |
| `:turn_end` | `%{turn:, status:, stop_reason:, usage:}` | a turn finishes; `status` is `:running` if the loop continues or the final status otherwise (`:completed`, `:max_turns`, `:halted`, `:cancelled`, or `:error` — also `:error` if an unhandled exception aborts the turn before re-raising); `stop_reason` is `nil` if the turn ended before a provider response (including when a `:turn_end` callback on a `:running` turn exhausts `:timeout_ms` or cancels `:cancel_token`, causing the next turn to stop immediately with zero usage while `Result.turns` still counts completed model turns); `usage` is the per-turn `%Alloy.Usage{}` delta (preserving already-accounted response usage and `stop_reason` on post-response exceptions) |
| `:text_delta` | `String.t()` — text fragment | streaming providers emit assistant text |
| `:thinking_delta` | `String.t()` — reasoning fragment | streaming providers emit reasoning/thinking deltas (Anthropic, OpenAI/xAI Responses, Gemini, OpenAICompat) |
| `:tool_call_delta` | `%{id:, index:, name:, arguments_delta:}` | streaming providers emit best-effort tool-call headers and argument JSON preview deltas (`id` and `name` are non-empty strings, `index` is provider-scoped — e.g. Anthropic content-block index, OpenAI Responses `output_index`, Gemini tool ordinal, Chat Completions `tool_calls[].index` — correlate calls alongside `id`; for zero-argument tools, concatenated `arguments_delta` may be `""` or `"{}"` depending on the provider; authoritative decoded tool arguments always arrive in `:tool_start` and `result.messages`) |
| `:tool_start` | `%{id:, name:, input:}` (plus optional `:parent_call_id` for nested calls) | a tool call begins executing |
| `:tool_update` | `%{id:, name:, chunk:, start_event_seq:}` (plus optional `:parent_call_id` for nested calls) | a running tool emits incremental output via `context[:on_tool_update]`; marshalled to the caller process strictly between `:tool_start` and `:tool_end` |
| `:tool_end` | `%{id:, name:, input:, duration_ms:, error:, start_event_seq:}` (plus optional `:parent_call_id` for nested calls) | a tool call finishes; `error` is `nil` on success, a string otherwise; `start_event_seq` links back to the matching `:tool_start` envelope |
| `:runtime_event` | `term()` — the raw event | anything emitted that isn't a recognized tuple; a forward-compatibility escape hatch |

Consumers should match on the `event` atoms they know and ignore the
rest — new event types may be added in minor versions, and unknown raw
events arrive as `:runtime_event` rather than being dropped.

## Pass-through rule

If a payload handed to the event system is already a v1 envelope
(`%{v: 1, ...}`), it passes through unchanged — sequence numbers and
correlation IDs are not reassigned. This is how tool events keep the
`seq` allocated at execution time.

## Example: consuming events in a LiveView

```elixir
Alloy.stream(prompt, fn _chunk -> :ok end,
  provider: provider,
  context: %{request_id: socket.assigns.request_id},
  on_event: fn
    %{v: 1, event: :text_delta, payload: text} ->
      send(self(), {:append_text, text})

    %{v: 1, event: :tool_start, payload: %{name: name}} ->
      send(self(), {:tool_running, name})

    %{v: 1, event: :tool_end, payload: %{name: name, error: error}} ->
      send(self(), {:tool_done, name, error})

    %{v: 1} ->
      :ok
  end
)
```
