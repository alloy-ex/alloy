defmodule Alloy.Provider.HTTP do
  @moduledoc false
  # Request plumbing and shared wire helpers for the built-in HTTP providers:
  # JSON POST and SSE streaming with Req's own retries switched off (Retry owns
  # retries and deadlines), plus common map/URL/tool-argument/usage utilities.

  alias Alloy.Cancel
  alias Alloy.Provider
  alias Alloy.Provider.{Auth, Error, SSE}
  alias Alloy.Provider.HTTP.Managed

  @type headers :: Managed.headers()
  @type managed_result :: Managed.managed_result()

  @spec request_opts(map()) :: keyword()
  def request_opts(config) when is_map(config) do
    [
      deadline: Map.get(config, :alloy_request_deadline),
      cancel_token: Map.get(config, :alloy_cancel_token)
    ]
  end

  @spec post_json(String.t(), headers(), map(), keyword(), keyword()) ::
          {:ok, term()} | {:error, Error.t()}
  def post_json(url, headers, body, req_options, opts \\ []) do
    deadline = Keyword.get(opts, :deadline)
    cancel_token = Keyword.get(opts, :cancel_token)

    cond do
      Cancel.cancelled?(cancel_token) ->
        Managed.cancelled_error("Request cancelled")

      is_integer(deadline) or not is_nil(cancel_token) ->
        Managed.post_json(url, headers, body, req_options, deadline, cancel_token)

      true ->
        Managed.decode_post_result(
          Managed.request_encoded(url, headers, Jason.encode!(body), req_options)
        )
    end
  end

  @spec stream_sse(
          String.t(),
          headers(),
          map(),
          map(),
          (map(), SSE.sse_event() -> map()),
          keyword(),
          keyword()
        ) ::
          {:ok, map()} | {:error, Error.t()}
  def stream_sse(url, headers, body, initial_acc, handle_event, req_options, opts \\ []) do
    deadline = Keyword.get(opts, :deadline)
    cancel_token = Keyword.get(opts, :cancel_token)

    cond do
      Cancel.cancelled?(cancel_token) ->
        Managed.cancelled_error("Stream cancelled")

      is_integer(deadline) or not is_nil(cancel_token) ->
        Managed.stream_sse(
          url,
          headers,
          body,
          initial_acc,
          handle_event,
          req_options,
          deadline,
          cancel_token
        )

      true ->
        handler = SSE.req_stream_handler(initial_acc, handle_event)

        Managed.decode_sse_result(
          Managed.request_encoded(
            url,
            headers,
            Jason.encode!(body),
            [into: handler] ++ req_options
          ),
          initial_acc
        )
    end
  end

  @spec maybe_put(map(), term(), term()) :: map()
  def maybe_put(map, _key, nil), do: map
  def maybe_put(map, key, value), do: Map.put(map, key, value)

  @spec maybe_put_unless_empty_list(map(), term(), term()) :: map()
  def maybe_put_unless_empty_list(map, _key, value) when value in [nil, []], do: map
  def maybe_put_unless_empty_list(map, key, value), do: Map.put(map, key, value)

  @spec maybe_put_unless_empty_map(map(), term(), term()) :: map()
  def maybe_put_unless_empty_map(map, _key, value) when value in [nil, %{}], do: map
  def maybe_put_unless_empty_map(map, key, value), do: Map.put(map, key, value)

  @spec maybe_put_new(map(), term(), term()) :: map()
  def maybe_put_new(map, _key, nil), do: map
  def maybe_put_new(map, key, value), do: Map.put_new(map, key, value)

  @spec non_neg_int(term()) :: non_neg_integer()
  def non_neg_int(n) when is_integer(n) and n >= 0, do: n
  def non_neg_int(_other), do: 0

  @spec record_sticky_error(map(), Error.kind(), String.t()) :: map()
  def record_sticky_error(%{sticky_error: %Error{}} = acc, _kind, _message), do: acc

  def record_sticky_error(acc, kind, message) do
    %{acc | sticky_error: %Error{kind: kind, message: message}}
  end

  @spec stringify_extra_body(term()) :: map()
  def stringify_extra_body(extra_body) when is_map(extra_body) and not is_struct(extra_body) do
    Map.new(extra_body, fn
      {key, value} when is_atom(key) -> {Atom.to_string(key), value}
      {key, value} -> {key, value}
    end)
  end

  def stringify_extra_body(_), do: %{}

  @spec merge_extra_body(map(), map(), String.t()) :: map()
  def merge_extra_body(body, extra_body, nested_key)
      when is_map(body) and is_map(extra_body) and is_binary(nested_key) do
    case {Map.get(body, nested_key), Map.get(extra_body, nested_key)} do
      {base_nested, extra_nested}
      when is_map(base_nested) and is_map(extra_nested) and not is_struct(extra_nested) ->
        merged_nested = Map.merge(base_nested, Provider.stringify_keys(extra_nested))

        body
        |> Map.merge(extra_body)
        |> Map.put(nested_key, merged_nested)

      _other ->
        Map.merge(body, extra_body)
    end
  end

  @spec join_url(String.t(), String.t()) :: String.t()
  def join_url(base_url, "") when is_binary(base_url), do: base_url

  def join_url(base_url, path) when is_binary(base_url) and is_binary(path) do
    String.trim_trailing(base_url, "/") <> "/" <> String.trim_leading(path, "/")
  end

  @spec uri_with_scheme?(term(), [String.t()]) :: boolean()
  def uri_with_scheme?(uri, schemes) when is_binary(uri) and is_list(schemes) do
    case URI.parse(uri) do
      %URI{scheme: scheme, host: host}
      when is_binary(scheme) and is_binary(host) and host != "" ->
        String.downcase(scheme) in schemes

      _ ->
        false
    end
  end

  def uri_with_scheme?(_other, _schemes), do: false

  @spec http_url?(term()) :: boolean()
  def http_url?(uri), do: uri_with_scheme?(uri, ["http", "https"])

  # Account-scoped provider File API URIs look like ordinary HTTPS URLs but
  # require the uploading provider's credentials and fail if another provider
  # attempts to fetch them as public URLs.
  @spec provider_file_uri?(term()) :: boolean()
  def provider_file_uri?(uri) when is_binary(uri) do
    case URI.parse(uri) do
      %URI{scheme: scheme, host: host, path: path}
      when is_binary(scheme) and is_binary(host) and is_binary(path) ->
        String.downcase(scheme) in ["http", "https"] and
          String.downcase(host) == "generativelanguage.googleapis.com" and
          String.contains?(path, "/files/")

      _ ->
        false
    end
  end

  def provider_file_uri?(_other), do: false

  @spec public_http_url?(term()) :: boolean()
  def public_http_url?(uri), do: http_url?(uri) and not provider_file_uri?(uri)

  @spec decode_tool_arguments(term(), String.t(), keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def decode_tool_arguments(args, name, opts \\ [])

  def decode_tool_arguments("", _name, _opts), do: {:ok, %{}}

  def decode_tool_arguments(args, name, opts) when is_binary(args) do
    case Jason.decode(args) do
      {:ok, input} when is_map(input) ->
        {:ok, input}

      {:ok, _non_map} ->
        {:error,
         %Error{
           kind: :malformed_reply,
           message: "Tool call arguments for #{name} must be a JSON object"
         }}

      {:error, reason} ->
        prefix = Keyword.get(opts, :message_prefix, "Invalid JSON in tool call arguments for")

        message =
          if Keyword.get(opts, :include_reason, false),
            do: "#{prefix} #{name}: #{Exception.message(reason)}",
            else: "#{prefix} #{name}"

        {:error, %Error{kind: :malformed_reply, message: message}}
    end
  end

  def decode_tool_arguments(args, _name, _opts) when is_map(args), do: {:ok, args}

  def decode_tool_arguments(_args, name, _opts) do
    {:error,
     %Error{
       kind: :malformed_reply,
       message: "Invalid tool call arguments payload for #{name}"
     }}
  end

  # Decodes raw binary HTTP 200 bodies via `Alloy.Provider.decode_body/1` while
  # passing pre-decoded terms (e.g. from `req_options: [decode_body: true]`)
  # straight through so each provider's `parse_response/1` handles them.
  @spec decode_response_body(term()) :: {:ok, term()} | {:error, Error.t()}
  def decode_response_body(body) when is_binary(body), do: Provider.decode_body(body)
  def decode_response_body(body), do: {:ok, body}

  @spec decode_truncated_arguments(term()) :: map()
  def decode_truncated_arguments(args) when is_binary(args) and args != "" do
    case Jason.decode(args) do
      {:ok, map} when is_map(map) -> map
      _ -> %{}
    end
  end

  def decode_truncated_arguments(_other), do: %{}

  @spec truncated_tool_call_id(non_neg_integer()) :: String.t()
  def truncated_tool_call_id(index) when is_integer(index) and index >= 0 do
    "truncated_#{index}_#{System.unique_integer([:positive])}"
  end

  @spec map_ok(Enumerable.t(), (term() -> {:ok, term()} | {:error, term()})) ::
          {:ok, [term()]} | {:error, term()}
  def map_ok(enumerable, fun) when is_function(fun, 1) do
    case Enum.reduce_while(enumerable, {:ok, []}, &map_ok_step(&1, &2, fun)) do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      {:error, _} = err -> err
    end
  end

  defp map_ok_step(item, {:ok, acc}, fun) do
    case fun.(item) do
      {:ok, value} -> {:cont, {:ok, [value | acc]}}
      {:error, _} = err -> {:halt, err}
    end
  end

  @spec resolve_api_key(map()) :: {:ok, String.t()} | {:error, Error.t()}
  defdelegate resolve_api_key(config), to: Auth

  @spec resolve_optional_api_key(map()) :: {:ok, String.t() | nil} | {:error, Error.t()}
  defdelegate resolve_optional_api_key(config), to: Auth

  @spec resolve_auth_scheme(map()) :: {:ok, :api_key | :bearer} | {:error, Error.t()}
  defdelegate resolve_auth_scheme(config), to: Auth

  @spec cache_adjusted_usage(
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: map()
  def cache_adjusted_usage(total_input, output, cache_read, cache_write) do
    %{
      input_tokens: max(total_input - cache_read - cache_write, 0),
      output_tokens: output,
      cache_read_input_tokens: cache_read,
      cache_creation_input_tokens: cache_write
    }
  end

  @spec run_managed(integer() | nil, Cancel.t() | nil, (-> term())) :: managed_result()
  defdelegate run_managed(deadline, cancel_token, fun), to: Managed

  @spec cancelled_error(String.t()) :: {:error, Error.t()}
  defdelegate cancelled_error(message), to: Managed

  @spec maybe_override_cancelled(
          {:ok, term()} | {:error, Error.t()},
          Cancel.t() | nil,
          String.t()
        ) :: {:ok, term()} | {:error, Error.t()}
  defdelegate maybe_override_cancelled(result, cancel_token, message), to: Managed

  @spec shutdown_error() :: {:error, Error.t()}
  defdelegate shutdown_error(), to: Managed
end
