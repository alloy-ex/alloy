defmodule Alloy.Provider.Anthropic.Response do
  @moduledoc false
  # Response and content-block decoding for Alloy.Provider.Anthropic and
  # Alloy.Provider.Anthropic.Stream.

  alias Alloy.Internal.Sanitize
  alias Alloy.{Message, Provider}
  alias Alloy.Provider.{Error, HTTP}

  @spec parse(map()) :: {:ok, Provider.completion_response()} | {:error, Error.t()}
  def parse(%{"type" => "message"} = resp), do: message_response(resp)
  def parse(%{"type" => "error"} = resp), do: {:error, Error.from_body(resp)}

  def parse(resp) do
    {:error,
     %Error{
       kind: :unknown,
       message: "Unexpected Anthropic response payload: #{Sanitize.inspect_bounded(resp)}"
     }}
  end

  # Shared by complete/3 and stream/4: `resp` is a Messages API message, or
  # the equivalent assembled from stream events.
  @spec message_response(map()) :: {:ok, Provider.completion_response()} | {:error, Error.t()}
  def message_response(resp) do
    stop_reason = parse_stop_reason(resp["stop_reason"])

    with {:ok, blocks} <- parse_content_blocks(resp["content"] || [], stop_reason) do
      response =
        %{
          stop_reason: stop_reason,
          messages: [%Message{role: :assistant, content: blocks}],
          usage: parse_usage(resp["usage"] || %{})
        }
        |> HTTP.maybe_put(:response_metadata, response_metadata(resp))
        |> HTTP.maybe_put(:provider_state, provider_state(resp))

      {:ok, response}
    end
  end

  # Turn feeds provider_state back in config, so the next request reuses
  # the container (see Request.maybe_put_container/2).
  defp provider_state(%{"container" => %{"id" => id} = container}) when is_binary(id),
    do: HTTP.maybe_put(%{container_id: id}, :container_expires_at, container["expires_at"])

  defp provider_state(_resp), do: nil

  # https://platform.claude.com/docs/en/build-with-claude/handling-stop-reasons
  defp parse_stop_reason("end_turn"), do: :end_turn
  defp parse_stop_reason("stop_sequence"), do: :end_turn
  defp parse_stop_reason("tool_use"), do: :tool_use
  defp parse_stop_reason("max_tokens"), do: :max_tokens
  defp parse_stop_reason("model_context_window_exceeded"), do: :max_tokens
  defp parse_stop_reason("refusal"), do: :refusal
  defp parse_stop_reason("pause_turn"), do: :pause_turn
  # The API may add stop reasons; an unknown one ends the turn rather than
  # failing a run that produced a usable response.
  defp parse_stop_reason(_stop_reason), do: :end_turn

  # stop_details is null for every stop reason except refusal.
  defp response_metadata(%{"stop_details" => %{} = details}), do: %{stop_details: details}
  defp response_metadata(_resp), do: nil

  defp parse_content_blocks(blocks, :refusal) when is_list(blocks) do
    {:ok, Enum.map(blocks, &parse_refusal_block/1)}
  end

  defp parse_content_blocks(blocks, _stop_reason) when is_list(blocks) do
    HTTP.map_ok(blocks, &parse_content_block/1)
  end

  defp parse_content_blocks(_non_list, _stop_reason) do
    {:error,
     %Error{
       kind: :protocol_error,
       message: "Invalid content list in Anthropic response"
     }}
  end

  defp parse_refusal_block(block) do
    case parse_content_block(block) do
      {:ok, parsed} -> parsed
      {:error, _} -> preserve_unknown_block(block)
    end
  end

  defp parse_content_block(%{"type" => "thinking", "thinking" => thinking} = block)
       when is_binary(thinking) do
    case Map.get(block, "signature") do
      sig when is_nil(sig) or is_binary(sig) ->
        {:ok, %{type: "thinking", thinking: thinking} |> HTTP.maybe_put(:signature, sig)}

      _invalid ->
        {:error,
         %Error{kind: :protocol_error, message: "Invalid thinking block in Anthropic response"}}
    end
  end

  defp parse_content_block(%{"type" => "thinking"}) do
    {:error,
     %Error{kind: :protocol_error, message: "Invalid thinking block in Anthropic response"}}
  end

  defp parse_content_block(%{"type" => "text", "text" => text}) when is_binary(text) do
    {:ok, %{type: "text", text: text}}
  end

  defp parse_content_block(%{"type" => "text"}) do
    {:error, %Error{kind: :protocol_error, message: "Invalid text block in Anthropic response"}}
  end

  # A programmatic call's `caller` must go back unchanged with the history.
  defp parse_content_block(
         %{"type" => "tool_use", "id" => id, "name" => name, "input" => input} = block
       )
       when is_binary(id) and is_binary(name) and is_map(input) do
    {:ok,
     %{type: "tool_use", id: id, name: name, input: input}
     |> HTTP.maybe_put(:caller, block["caller"])}
  end

  defp parse_content_block(%{"type" => "tool_use"}) do
    {:error,
     %Error{kind: :protocol_error, message: "Invalid tool_use block in Anthropic response"}}
  end

  defp parse_content_block(%{
         "type" => "server_tool_use",
         "id" => id,
         "name" => name,
         "input" => input
       })
       when is_binary(id) and is_binary(name) and is_map(input) do
    {:ok, %{type: "server_tool_use", id: id, name: name, input: input}}
  end

  defp parse_content_block(%{"type" => "server_tool_use"}) do
    {:error,
     %Error{
       kind: :protocol_error,
       message: "Invalid server_tool_use block in Anthropic response"
     }}
  end

  defp parse_content_block(block) when is_map(block), do: {:ok, preserve_unknown_block(block)}

  defp parse_content_block(_non_map) do
    {:error,
     %Error{kind: :protocol_error, message: "Invalid content block in Anthropic response"}}
  end

  defp preserve_unknown_block(block) when is_map(block) do
    # Unknown block type — preserve with string keys to avoid atom table
    # pollution from untrusted API responses. Only convert known keys.
    type = Map.get(block, "type", "unknown")
    %{type: type} |> Map.merge(Map.delete(block, "type"))
  end

  defp preserve_unknown_block(_other), do: %{type: "unknown"}

  defp parse_usage(usage) do
    %{
      input_tokens: Map.get(usage, "input_tokens", 0),
      output_tokens: Map.get(usage, "output_tokens", 0),
      cache_creation_input_tokens: Map.get(usage, "cache_creation_input_tokens", 0),
      cache_read_input_tokens: Map.get(usage, "cache_read_input_tokens", 0)
    }
  end
end
