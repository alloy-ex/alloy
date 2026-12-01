defmodule Alloy.Provider.OpenAI.Response do
  @moduledoc false
  # Responses API output decoding for Alloy.Provider.OpenAI and
  # Alloy.Provider.OpenAI.Stream.

  alias Alloy.Internal.Sanitize
  alias Alloy.{Message, Provider}
  alias Alloy.Provider.{Error, HTTP}

  @spec parse(term()) :: {:ok, Provider.completion_response()} | {:error, Error.t()}
  def parse(%{"status" => "failed"} = resp), do: {:error, Error.from_body(resp)}

  def parse(%{"output" => output} = resp) when is_list(output) do
    provider_state = provider_state_from_response(resp)
    mode = parse_output_mode(resp)

    with {:ok, content_blocks} <- parse_output_to_blocks(output, mode) do
      {:ok,
       %{
         stop_reason: parse_stop_reason(resp, content_blocks),
         messages: [%Message{role: :assistant, content: content_blocks}],
         usage: parse_usage(resp["usage"]),
         provider_state: provider_state,
         response_metadata: response_metadata_from_response(resp)
       }}
    end
  end

  def parse(%{"output_text" => text} = resp) when is_binary(text) do
    content_blocks = if text == "", do: [], else: [%{type: "text", text: text}]

    {:ok,
     %{
       stop_reason: :end_turn,
       messages: [%Message{role: :assistant, content: content_blocks}],
       usage: parse_usage(resp["usage"]),
       provider_state: provider_state_from_response(resp),
       response_metadata: response_metadata_from_response(resp)
     }}
  end

  def parse(%{"error" => error} = resp) when is_map(error) or is_binary(error) do
    {:error, Error.from_body(resp)}
  end

  def parse(resp) do
    {:error,
     %Error{
       message: "Unexpected OpenAI response payload: #{Sanitize.inspect_bounded(resp)}"
     }}
  end

  @spec parse_output_mode(map()) :: :refusal | :truncated | :normal
  def parse_output_mode(%{
        "status" => "incomplete",
        "incomplete_details" => %{"reason" => "content_filter"}
      }),
      do: :refusal

  def parse_output_mode(%{"status" => "incomplete"}), do: :truncated
  def parse_output_mode(_resp), do: :normal

  defp parse_output_to_blocks(output, mode) do
    result =
      output
      |> Enum.with_index()
      |> HTTP.map_ok(fn {item, idx} -> parse_output_item(item, idx, mode) end)

    case result do
      {:ok, nested} -> {:ok, List.flatten(nested)}
      error -> error
    end
  end

  defp parse_output_item(
         %{"type" => "message", "role" => "assistant", "content" => content} = item,
         _idx,
         _mode
       )
       when is_list(content) or is_binary(content) do
    {:ok, content |> parse_assistant_content() |> Enum.map(&put_phase(&1, item["phase"]))}
  end

  # Refused output is discarded by the loop; drop partial function calls so the
  # refusal reaches Turn without triggering retries.
  defp parse_output_item(%{"type" => "function_call"}, _idx, :refusal), do: {:ok, []}

  # Under status: "incomplete" (e.g. max_output_tokens), a function_call may be
  # cut off mid-JSON or before id/name arrived. Parse leniently so Turn sees
  # stop_reason: :max_tokens and abandons the call cleanly instead of retrying
  # a deterministic truncation.
  defp parse_output_item(%{"type" => "function_call"} = call, idx, :truncated) do
    id = non_empty_string(call["call_id"] || call["id"], HTTP.truncated_tool_call_id(idx))
    name = non_empty_string(call["name"], "truncated")
    input = lenient_tool_arguments(Map.get(call, "arguments", ""), name)
    {:ok, [%{type: "tool_use", id: id, name: name, input: input}]}
  end

  defp parse_output_item(%{"type" => "function_call"} = call, _idx, :normal) do
    with {:ok, id} <- fetch_function_call_id(call),
         {:ok, name} <- fetch_function_call_name(call),
         {:ok, input} <- HTTP.decode_tool_arguments(Map.get(call, "arguments", ""), name) do
      {:ok, [%{type: "tool_use", id: id, name: name, input: input}]}
    end
  end

  defp parse_output_item(%{"type" => "reasoning"} = item, _idx, _mode) do
    {:ok, [%{type: "reasoning", raw: item}]}
  end

  # Built-in tool calls (web search, code interpreter, MCP), compaction items
  # and types added later are kept whole, so a stateless replay sends the
  # complete output back as the API expects.
  defp parse_output_item(%{"type" => _type} = item, _idx, _mode),
    do: {:ok, [%{type: "output_item", raw: item}]}

  defp parse_output_item(_item, _idx, _mode), do: {:ok, []}

  defp non_empty_string(value, _default) when is_binary(value) and value != "", do: value
  defp non_empty_string(_value, default), do: default

  defp lenient_tool_arguments(arguments, name) do
    case HTTP.decode_tool_arguments(arguments, name) do
      {:ok, map} -> map
      {:error, _} -> %{}
    end
  end

  defp fetch_function_call_id(call) do
    case call["call_id"] || call["id"] do
      id when is_binary(id) and id != "" ->
        {:ok, id}

      _missing ->
        {:error,
         %Error{
           kind: :protocol_error,
           message: "OpenAI function_call missing non-empty call_id/id"
         }}
    end
  end

  defp fetch_function_call_name(call) do
    case call["name"] do
      name when is_binary(name) and name != "" ->
        {:ok, name}

      _missing ->
        {:error,
         %Error{
           kind: :protocol_error,
           message: "OpenAI function_call missing non-empty name"
         }}
    end
  end

  defp parse_assistant_content(""), do: []
  defp parse_assistant_content(text) when is_binary(text), do: [%{type: "text", text: text}]

  defp parse_assistant_content(content) when is_list(content) do
    Enum.flat_map(content, fn
      %{"type" => "output_text", "text" => text} = item when is_binary(text) and text != "" ->
        [%{type: "text", text: text} |> maybe_put_annotations(item["annotations"])]

      %{"type" => "refusal", "refusal" => text} when is_binary(text) and text != "" ->
        [%{type: "text", text: text, refusal: true}]

      %{"type" => "refusal", "text" => text} when is_binary(text) and text != "" ->
        [%{type: "text", text: text, refusal: true}]

      _ ->
        []
    end)
  end

  defp parse_stop_reason(
         %{"status" => "incomplete", "incomplete_details" => %{"reason" => "content_filter"}},
         _content_blocks
       ),
       do: :refusal

  # Every other incomplete reason (max_output_tokens, max_messages) means the
  # output was cut short.
  defp parse_stop_reason(%{"status" => "incomplete"}, _content_blocks), do: :max_tokens

  defp parse_stop_reason(_resp, content_blocks) do
    if Enum.any?(content_blocks, &(&1.type == "tool_use")), do: :tool_use, else: :end_turn
  end

  # Alloy.Usage follows Anthropic: input_tokens excludes cache reads and
  # writes, which have their own fields. OpenAI counts both inside
  # input_tokens, so they are taken out here.
  defp parse_usage(%{} = usage) do
    details = usage["input_tokens_details"] || %{}
    cache_read = details["cached_tokens"] || 0
    cache_write = details["cache_write_tokens"] || 0

    HTTP.cache_adjusted_usage(
      usage["input_tokens"] || 0,
      usage["output_tokens"] || 0,
      cache_read,
      cache_write
    )
  end

  defp parse_usage(nil), do: parse_usage(%{})

  defp provider_state_from_response(%{"id" => id}) when is_binary(id) and id != "" do
    %{response_id: id}
  end

  defp provider_state_from_response(_resp), do: %{}

  defp response_metadata_from_response(resp) do
    %{}
    |> HTTP.maybe_put_unless_empty_list(:citations, Map.get(resp, "citations"))
    |> HTTP.maybe_put_unless_empty_list(
      :server_side_tool_usage,
      Map.get(resp, "server_side_tool_usage")
    )
    |> HTTP.maybe_put_unless_empty_list(:stop_details, stop_details(resp))
  end

  defp stop_details(%{"status" => "incomplete"} = resp), do: resp["incomplete_details"]
  defp stop_details(_resp), do: nil

  defp maybe_put_annotations(block, annotations)
       when is_list(annotations) and annotations != [] do
    Map.put(block, :annotations, annotations)
  end

  defp maybe_put_annotations(block, _annotations), do: block

  # gpt-5.3-codex and later label assistant messages as "commentary" or
  # "final_answer" and need the label back on every replayed message.
  defp put_phase(block, phase) when is_binary(phase), do: Map.put(block, :phase, phase)
  defp put_phase(block, _phase), do: block
end
