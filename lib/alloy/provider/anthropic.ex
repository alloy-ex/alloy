defmodule Alloy.Provider.Anthropic do
  @moduledoc """
  Provider for Anthropic's Claude Messages API.

  Uses Req for HTTP calls. Since Anthropic's wire format uses content blocks
  (the most expressive format), this provider has the simplest normalization.

  ## Config

  Required:
  - `:api_key` - Anthropic API key string, or a 0-arity callback returning
    `String.t() | {:ok, String.t()} | {:error, term()}` invoked per HTTP
    attempt (inside a bounded worker when `:timeout_ms` is finite or
    `:cancel_token` is set).
    When passing a callback via `Alloy.run/2`, also set `:origin_key` to a
    stable non-empty string for account isolation.
  - `:model` - Model name (e.g., "claude-opus-4-6",
    "claude-sonnet-4-6", "claude-haiku-4-5")

  Optional:
  - `:auth_scheme` - `:api_key` (default, sends `x-api-key`) or `:bearer`
    (sends `Authorization: Bearer` for bearer-auth gateways/proxies or OAuth;
    pair with a stable `:origin_key` when passing via `Alloy.run/2`; Anthropic
    OAuth may also require an `anthropic-beta` header via `:extra_headers`)
  - `:origin_key` - Account identifier used for cross-origin provenance hashing
    (required for function `:api_key` and `auth_scheme: :bearer`; recommended
    for static keys when persisting transcripts with file attachments across key rotation)
  - `:max_tokens` - Max output tokens, thinking included (default: 16_000).
    Thinking is on by default on Claude 5.x models and counts toward this
    limit, so a low value can cut off the answer (`stop_reason: :max_tokens`).
    Raise it for long outputs or high effort.
  - `:system_prompt` - System prompt string
  - `:api_url` - Base URL (default: "https://api.anthropic.com")
  - `:api_version` - API version header (default: "2023-06-01")
  - `:extra_headers` - Additional headers as `[{name, value}]`. Every
    `anthropic-beta` value is merged into a single `anthropic-beta` header.
    Alloy adds `context-management-2025-06-27` itself when `:extra_body`
    sets `context_management`; the other features it drives are GA and
    need no beta.
  - `:extra_body` - Additional request body fields, merged last. A `"tools"`
    key here replaces every tool Alloy generates; use `:server_tools` to add
    tools instead.
  - `:web_search` - `true` or config map to append Anthropic's web search tool
    (defaults to `type: "web_search_20260209"`, `name: "web_search"`; override
    with `web_search: %{type: "web_search_20250305"}` on older models)
  - `:cache` - `true` / `"5m"` / `%{ttl: "5m"}` for 5-minute ephemeral prompt
    caching, `"1h"` / `%{ttl: "1h"}` for 1-hour TTL, or `false` (default)
  - `:reasoning` - portable reasoning config (`nil | :off | :low | :medium |
    :high | :xhigh | %{effort: ..., display: :summarized | :omitted}`). `:off`
    sends `thinking: %{"type" => "disabled"}` (note: models that cannot disable
    thinking reject `"disabled"`, so pass `reasoning: nil` or override via
    `:extra_body`); `:low`..`:xhigh` send `thinking: %{"type" => "adaptive"}`
    and `output_config.effort` (`:xhigh` maps to `"max"`). Explicit `:extra_body`
    takes precedence.
  - `:server_tools` - Raw tool maps sent after Alloy's own tools, for
    Anthropic-run tools such as web search, web fetch, tool search or an
    `mcp_toolset` (default: `[]`). For example
    `[%{"type" => "web_search_20260209", "name" => "web_search"}]`. Add any
    request fields or beta headers they need through `:extra_body` and
    `:extra_headers`.
  - `:req_options` - Additional options passed to Req (useful for testing)
  - `:on_event` - Streaming event callback `(event -> :ok)`. Called for each
    streaming delta. When used via `Alloy.stream/3`, `event` is a
    normalized envelope map:
      - `%{v: 1, seq:, correlation_id:, turn:, ts_ms:, event: :text_delta, payload: text}`
      - `%{v: 1, seq:, correlation_id:, turn:, ts_ms:, event: :thinking_delta, payload: text}`
      - `%{v: 1, seq:, correlation_id:, turn:, ts_ms:, event: :tool_call_delta,`
        `payload: %{id:, index:, name:, arguments_delta:}}`
    Pass it as the `:on_event` option of `Alloy.stream/3`.
    Note: direct callers of `Alloy.Provider.Anthropic.stream/4` (without Turn)
    receive provider-native tuples (for example `{:thinking_delta, text}` and
    `{:tool_call_delta, %{id:, index:, name:, arguments_delta:}}`).
  - `:code_execution` - `true` adds the server-side code execution tool
    (`code_execution_20260521`)

  ## Thinking

  Claude 5.x models think by default (adaptive thinking); Claude Opus 4.6 to
  4.8 and Sonnet 4.6 think once asked. Configure thinking with `:extra_body`:

      extra_body: %{
        "thinking" => %{"type" => "adaptive", "display" => "summarized"},
        "output_config" => %{"effort" => "high"}
      }

  `"display" => "summarized"` returns the thinking text; most current models
  default to `"omitted"`, which returns thinking blocks with an empty
  `thinking` field and only the signature. `output_config.effort` (`"low"`,
  `"medium"`, `"high"`, and on some models `"xhigh"` or `"max"`) sets how
  much the model thinks. Thinking counts toward `:max_tokens`. Thinking
  blocks come back in the message content and are sent back verbatim on
  later turns, as the API requires. See
  <https://platform.claude.com/docs/en/build-with-claude/thinking> and
  <https://platform.claude.com/docs/en/build-with-claude/effort>.

  ## Programmatic tool calling

  With `code_execution: true`, Claude can call your tools from code it runs
  in the sandbox. Opt a tool in with `allowed_callers: [:code_execution]`
  (sent as `"code_execution_20260120"`); `:human` and `:direct` are sent as
  `"direct"`, and strings pass through unchanged. Such calls arrive as
  ordinary tool calls with a `:caller` field, which Alloy sends back with the
  history. The response's container id is kept in `provider_state` as
  `:container_id` (with `:container_expires_at`) and sent as `"container"` on
  the next request, which the API requires while a programmatic call is
  waiting for its result. An expired container is not sent, so a session that
  resumes after the container was reclaimed gets a fresh one. See
  <https://platform.claude.com/docs/en/agents-and-tools/tool-use/programmatic-tool-calling>.

  ## Example

      Alloy.run("What is Elixir?",
        provider: {Alloy.Provider.Anthropic,
          api_key: System.get_env("ANTHROPIC_API_KEY"),
          model: "claude-sonnet-4-6"
        }
      )
  """

  @behaviour Alloy.Provider

  alias Alloy.{Message, Provider}
  alias Alloy.Provider.Anthropic.{Request, Response}
  alias Alloy.Provider.Anthropic.Stream, as: AnthropicStream
  alias Alloy.Provider.{Auth, HTTP}

  @default_api_url "https://api.anthropic.com"
  @default_api_version "2023-06-01"
  @context_management_beta "context-management-2025-06-27"
  @files_api_beta "files-api-2025-04-14"

  @typedoc """
  Configuration for the Anthropic provider. See the module doc for field
  semantics.
  """
  @type config :: %{
          required(:api_key) => Alloy.Provider.api_key(),
          required(:model) => String.t(),
          optional(:auth_scheme) => :api_key | :bearer,
          optional(:max_tokens) => pos_integer(),
          optional(:system_prompt) => String.t(),
          optional(:api_url) => String.t(),
          optional(:api_version) => String.t(),
          optional(:origin_key) => String.t(),
          optional(:extra_headers) => [{String.t(), String.t()}],
          optional(:extra_body) => map(),
          optional(:server_tools) => [map()],
          optional(:web_search) => boolean() | map(),
          optional(:req_options) => keyword(),
          optional(:on_event) => (term() -> :ok),
          optional(:cache) => boolean() | String.t() | map(),
          optional(:reasoning) => Alloy.Provider.reasoning(),
          optional(:code_execution) => boolean(),
          optional(:provider_state) => map()
        }

  @impl Alloy.Provider
  @spec complete([Message.t()], [Provider.tool_def()], config()) ::
          {:ok, Provider.completion_response()} | {:error, term()}
  def complete(messages, tool_defs, config) do
    with {:ok, auth_scheme} <- Auth.resolve_auth_scheme(config),
         {:ok, body} <- Request.build_body(messages, tool_defs, config),
         {:ok, api_key} <- Auth.resolve_api_key(config),
         {:ok, resp_body} <-
           HTTP.post_json(
             messages_url(config),
             build_headers(config, api_key, auth_scheme, body),
             body,
             Map.get(config, :req_options, []),
             HTTP.request_opts(config)
           ),
         {:ok, decoded} <- HTTP.decode_response_body(resp_body) do
      Response.parse(decoded)
    end
  end

  @doc """
  Stream a completion using Anthropic's SSE streaming API.

  Calls `on_chunk` for each text delta as it arrives. Accumulates all
  content blocks and returns the same `{:ok, completion_response()}` shape
  as `complete/3` once the stream finishes.
  """
  @impl Alloy.Provider
  @spec stream([Message.t()], [Provider.tool_def()], config(), (String.t() -> :ok)) ::
          {:ok, Provider.completion_response()} | {:error, term()}
  def stream(messages, tool_defs, config, on_chunk) when is_function(on_chunk, 1) do
    on_event = Map.get(config, :on_event, fn _ -> :ok end)

    with {:ok, auth_scheme} <- Auth.resolve_auth_scheme(config),
         {:ok, body} <- Request.build_body(messages, tool_defs, config),
         {:ok, api_key} <- Auth.resolve_api_key(config),
         body = Map.put(body, "stream", true),
         {:ok, sse_acc} <-
           HTTP.stream_sse(
             messages_url(config),
             build_headers(config, api_key, auth_scheme, body),
             body,
             AnthropicStream.initial_acc(on_chunk, on_event),
             &AnthropicStream.handle_raw_event/2,
             Map.get(config, :req_options, []),
             HTTP.request_opts(config)
           ),
         {:ok, raw_message} <- AnthropicStream.assemble_message(sse_acc) do
      Response.message_response(raw_message)
    end
  end

  defp messages_url(config),
    do: HTTP.join_url(Map.get(config, :api_url, @default_api_url), "/v1/messages")

  defp build_headers(config, api_key, auth_scheme, body) do
    {user_betas, other_headers} =
      config
      |> Map.get(:extra_headers, [])
      |> Enum.split_with(fn {name, _value} -> String.downcase(name) == "anthropic-beta" end)

    betas = Enum.map(user_betas, fn {_name, value} -> value end) ++ required_betas(body)

    [
      Auth.auth_header(api_key, auth_scheme, "x-api-key"),
      {"anthropic-version", Map.get(config, :api_version, @default_api_version)},
      {"content-type", "application/json"}
    ] ++ beta_header(betas) ++ other_headers
  end

  # Code execution, memory, tool search and tool use examples went GA on
  # 2026-02-17 and need no header; context editing and Files API require betas.
  defp required_betas(body) do
    betas = []

    betas =
      if Map.has_key?(body, "context_management"),
        do: [@context_management_beta | betas],
        else: betas

    betas = if has_file_document?(body), do: [@files_api_beta | betas], else: betas
    Enum.reverse(betas)
  end

  defp has_file_document?(%{"messages" => messages}) when is_list(messages) do
    Enum.any?(messages, fn
      %{"content" => blocks} when is_list(blocks) ->
        Enum.any?(blocks, &match?(%{"type" => "document", "source" => %{"type" => "file"}}, &1))

      _ ->
        false
    end)
  end

  defp has_file_document?(_body), do: false

  # The API reads one comma-separated anthropic-beta header.
  defp beta_header(values) do
    values
    |> Enum.flat_map(&String.split(&1, ","))
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> joined_beta_header()
  end

  defp joined_beta_header([]), do: []
  defp joined_beta_header(betas), do: [{"anthropic-beta", Enum.join(betas, ",")}]
end
