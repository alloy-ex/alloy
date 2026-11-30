defmodule Alloy.Provider.OpenAI do
  @moduledoc """
  Provider for OpenAI's Responses API.

  Normalizes OpenAI's response output items (assistant messages + function
  calls) to Alloy's content-block format. Use this provider, not
  `Alloy.Provider.OpenAICompat`, for OpenAI models: starting with GPT-5.4,
  Chat Completions does not support tool calling with reasoning enabled.

  ## Config

  Required:
  - `:api_key` - OpenAI API key string, or a 0-arity callback returning
    `String.t() | {:ok, String.t()} | {:error, term()}` invoked per HTTP
    attempt (inside a bounded worker when `:timeout_ms` is finite or
    `:cancel_token` is set).
    When passing a callback via `Alloy.run/2`, also set `:origin_key` to a
    stable non-empty string for account isolation.
  - `:model` - Model name (e.g., "gpt-6-astra", "gpt-6.1-sol", "gpt-5.4")

  Optional:
  - `:origin_key` - Account identifier used for cross-origin provenance hashing
    (required for function `:api_key`; recommended for static keys when
    persisting transcripts with file attachments across key rotation)
  - `:prompt_cache_key` - Optional cache routing key for Responses prompt caching
  - `:prompt_cache_retention` - Optional cache retention policy (e.g. `"in_memory"`, `"24h"`)
  - `:max_tokens` - Max output tokens, reasoning tokens included. Omitted
    unless set, so the model's own limit applies: a small cap can leave a
    reasoning model with no tokens for its answer
  - `:system_prompt` - System prompt string
  - `:api_url` - Base URL (default: "https://api.openai.com"). Can point to
    compatible Responses APIs; for xAI use `Alloy.Provider.XAI`
  - `:provider_state` - opaque provider-owned state carried across turns.
    Each response's ID is recorded as `%{response_id: "..."}`; it is
    informational and never sent back automatically
  - `:store` - Persist the response server-side when supported
  - `:include` - Additional response fields to include
  - `:tool_choice` - Provider-native tool selection mode
  - `:parallel_tool_calls` - Whether the provider may issue tool calls in parallel
  - `:previous_response_id` - Continue a stored response (see "Chaining
    responses" below)
  - `:reasoning` - Portable reasoning config (`nil | :off | :low | :medium |
    :high | :xhigh | %{effort: ..., display: :summarized | :omitted}`). Maps
    `:effort` onto `reasoning.effort` (`:off` sends `"none"`) and
    `display: :summarized` (when effort is not `:off`) onto
    `reasoning.summary: "auto"`. Explicit `:extra_body` takes precedence.
  - `:built_in_tools` - provider-native tool definitions to append to custom
    function tools
  - `:web_search` - `true` or a config map to append a `web_search` tool
  - `:x_search` - `true` or a config map to append an `x_search` tool
  - `:extra_headers` - Additional headers as `[{name, value}]`
  - `:extra_body` - Additional request body fields, merged last
  - `:req_options` - Additional options passed to Req

  ## Conversation state

  By default every request carries the full conversation, like every other
  Alloy provider. In this stateless mode (`store` not `true` and no
  `:previous_response_id`), Alloy requests encrypted reasoning content and
  replays every output item: reasoning items are kept as
  `%{type: "reasoning", raw: item}` blocks and other non-message items
  (built-in tool calls, compaction items) as `%{type: "output_item", raw:
  item}` blocks. An assistant message's `phase` is kept on its text blocks
  and always sent back.

  ## Chaining responses

  To continue a response stored server-side instead, pass its ID as
  `:previous_response_id` together with only the messages added since that
  response. The server prepends the stored conversation, so sending the full
  history as well would duplicate it (and bill it twice). The ID of the
  latest response is in `result.metadata.provider_state.response_id`. A
  chained response must have been created with `store` enabled (the API's
  default). Tool-loop turns within one run keep the same
  `:previous_response_id`, so they still send only the run's new messages.

  ## Example

      Alloy.run("Summarize this code.",
        provider: {Alloy.Provider.OpenAI,
          api_key: System.get_env("OPENAI_API_KEY"),
          model: "gpt-5.4"
        }
      )

  """

  @behaviour Alloy.Provider

  alias Alloy.{Message, Provider}
  alias Alloy.Provider.{Auth, Error, HTTP}
  alias Alloy.Provider.OpenAI.{Request, Response}
  alias Alloy.Provider.OpenAI.Stream, as: ResponsesStream

  @default_api_url "https://api.openai.com"

  @typedoc """
  Configuration for the OpenAI provider. See the module doc for field
  semantics.
  """
  @type config :: %{
          required(:api_key) => Provider.api_key(),
          required(:model) => String.t(),
          optional(:max_tokens) => pos_integer(),
          optional(:system_prompt) => String.t(),
          optional(:api_url) => String.t(),
          optional(:origin_key) => String.t(),
          optional(:provider_state) => map(),
          optional(:store) => boolean(),
          optional(:include) => [String.t()],
          optional(:tool_choice) => String.t() | map(),
          optional(:parallel_tool_calls) => boolean(),
          optional(:previous_response_id) => String.t(),
          optional(:prompt_cache_key) => String.t(),
          optional(:prompt_cache_retention) => String.t(),
          optional(:reasoning) => Provider.reasoning(),
          optional(:on_event) => (term() -> :ok),
          optional(:built_in_tools) => [map()],
          optional(:web_search) => boolean() | map(),
          optional(:x_search) => boolean() | map(),
          optional(:extra_headers) => [{String.t(), String.t()}],
          optional(:extra_body) => map(),
          optional(:req_options) => keyword()
        }

  @impl Alloy.Provider
  @spec complete([Message.t()], [Provider.tool_def()], config()) ::
          {:ok, Provider.completion_response()} | {:error, term()}
  def complete(messages, tool_defs, config) do
    with {:ok, body} <- Request.build_body(messages, tool_defs, config),
         {:ok, api_key} <- Auth.resolve_api_key(config),
         {:ok, resp_body} <-
           HTTP.post_json(
             responses_url(config),
             headers(config, api_key),
             body,
             Map.get(config, :req_options, []),
             HTTP.request_opts(config)
           ),
         {:ok, decoded} <- HTTP.decode_response_body(resp_body) do
      Response.parse(decoded)
    end
  end

  @impl Alloy.Provider
  @spec stream([Message.t()], [Provider.tool_def()], config(), (String.t() -> :ok)) ::
          {:ok, Provider.completion_response()} | {:error, term()}
  def stream(messages, tool_defs, config, on_chunk) when is_function(on_chunk, 1) do
    with {:ok, body} <- Request.build_body(messages, tool_defs, config),
         {:ok, api_key} <- Auth.resolve_api_key(config) do
      ResponsesStream.stream(
        responses_url(config),
        headers(config, api_key),
        body,
        on_chunk,
        config
      )
    end
  end

  @doc false
  @spec parse_response(term()) :: {:ok, Provider.completion_response()} | {:error, Error.t()}
  defdelegate parse_response(resp), to: Response, as: :parse

  @doc false
  @spec parse_output_mode(map()) :: :refusal | :truncated | :normal
  defdelegate parse_output_mode(resp), to: Response

  defp responses_url(config),
    do: HTTP.join_url(Map.get(config, :api_url, @default_api_url), "/v1/responses")

  defp headers(config, api_key) do
    [{"authorization", "Bearer #{api_key}"}, {"content-type", "application/json"}] ++
      Map.get(config, :extra_headers, [])
  end
end
