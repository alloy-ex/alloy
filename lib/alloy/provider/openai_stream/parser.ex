defmodule Alloy.Provider.OpenAIStream.Parser do
  @moduledoc false
  # Shared Chat Completions content-part extraction, thought-signature parsing,
  # usage normalization, and response/tool-block assembly for OpenAIStream and
  # OpenAICompat.

  alias Alloy.Message
  alias Alloy.Provider.{Error, HTTP}

  @spec completion_response([Message.content_block()], String.t() | nil, map()) ::
          Alloy.Provider.completion_response()
  def completion_response(content_blocks, finish_reason, usage) do
    put_stop_details(
      %{
        stop_reason: stop_reason(finish_reason, content_blocks),
        messages: [%Message{role: :assistant, content: content_blocks}],
        usage: parse_usage(usage)
      },
      finish_reason
    )
  end

  @spec assemble_content_blocks(
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          [Message.content_block()]
        ) :: [Message.content_block()]
  def assemble_content_blocks(reasoning, content_thinking, text, refusal, tool_blocks) do
    reasoning_blocks =
      if reasoning != "", do: [%{type: "thinking", thinking: reasoning}], else: []

    content_thinking_blocks =
      if content_thinking != "",
        do: [%{type: "thinking", thinking: content_thinking, source: "content_part"}],
        else: []

    text_blocks = if text != "", do: [%{type: "text", text: text}], else: []

    refusal_blocks =
      if refusal != "", do: [%{type: "text", text: refusal, refusal: true}], else: []

    reasoning_blocks ++ content_thinking_blocks ++ text_blocks ++ refusal_blocks ++ tool_blocks
  end

  @spec build_truncated_tool_call(
          non_neg_integer(),
          term(),
          term(),
          term(),
          String.t() | nil
        ) :: Message.content_block()
  def build_truncated_tool_call(index, raw_id, raw_name, raw_args, thought_signature) do
    id =
      if is_binary(raw_id) and raw_id != "",
        do: raw_id,
        else: HTTP.truncated_tool_call_id(index)

    name = if is_binary(raw_name) and raw_name != "", do: raw_name, else: "truncated"

    block = %{
      type: "tool_use",
      id: id,
      name: name,
      input: HTTP.decode_truncated_arguments(raw_args)
    }

    if is_binary(thought_signature),
      do: Map.put(block, :thought_signature, thought_signature),
      else: block
  end

  @spec validate_optional_string(term(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def validate_optional_string(nil, _msg), do: {:ok, ""}
  def validate_optional_string(text, _msg) when is_binary(text), do: {:ok, text}
  def validate_optional_string(_invalid, msg), do: {:error, msg}

  @spec extract_content_parts(term()) ::
          {:ok, String.t(), String.t(), String.t()} | {:error, String.t()}
  def extract_content_parts(nil), do: {:ok, "", "", ""}
  def extract_content_parts(text) when is_binary(text), do: {:ok, text, "", ""}

  def extract_content_parts(parts) when is_list(parts) do
    Enum.reduce_while(parts, {:ok, "", "", ""}, fn part, {:ok, text_acc, thinking_acc, ref_acc} ->
      case extract_content_part(part) do
        {:ok, :text, t} -> {:cont, {:ok, text_acc <> t, thinking_acc, ref_acc}}
        {:ok, :thinking, t} -> {:cont, {:ok, text_acc, thinking_acc <> t, ref_acc}}
        {:ok, :refusal, t} -> {:cont, {:ok, text_acc, thinking_acc, ref_acc <> t}}
        {:ok, :ignore} -> {:cont, {:ok, text_acc, thinking_acc, ref_acc}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  def extract_content_parts(_invalid),
    do: {:error, "Invalid content in Chat Completions payload"}

  @spec extract_thought_signature(map()) :: {:ok, String.t() | nil} | {:error, String.t()}
  def extract_thought_signature(tc) when is_map(tc) do
    case Map.fetch(tc, "extra_content") do
      :error -> {:ok, nil}
      {:ok, nil} -> {:ok, nil}
      {:ok, extra} when is_map(extra) -> extract_google_thought_signature(extra)
      {:ok, _invalid} -> {:error, "Invalid extra_content in Chat Completions tool call"}
    end
  end

  # Refused output is discarded by the loop; do not fail with a retryable
  # :malformed_reply on partial tool calls cut off by content filtering.
  @spec build_streamed_tool_blocks(map(), String.t() | nil) ::
          {:ok, [Message.content_block()]} | {:error, Error.t()}
  def build_streamed_tool_blocks(_tool_calls, "content_filter"), do: {:ok, []}

  # Under finish_reason: "length", tool-call JSON (or id/name) may be cut off
  # mid-stream. Keep the truncated tool_use block(s) with input: %{} so Turn
  # sees stop_reason: :max_tokens and abandons them cleanly with its max_tokens
  # error instead of retrying a deterministic truncation.
  def build_streamed_tool_blocks(tool_calls, "length") do
    blocks =
      tool_calls
      |> Enum.sort_by(fn {index, _} -> index end)
      |> Enum.map(fn {index, tc} ->
        build_truncated_tool_call(
          index,
          tc.id,
          tc.name,
          tc.arguments_buffer,
          tc.thought_signature
        )
      end)

    {:ok, blocks}
  end

  def build_streamed_tool_blocks(tool_calls, _finish_reason) do
    tool_calls
    |> Enum.sort_by(fn {index, _} -> index end)
    |> HTTP.map_ok(fn {_index, tc} -> decode_streamed_tool_block(tc) end)
  end

  defp decode_streamed_tool_block(%{id: id, name: name} = tc)
       when is_binary(id) and id != "" and is_binary(name) and name != "" do
    # Treat empty buffer as an empty-input tool call (no-arg tools send "" not "{}").
    # Treat non-empty invalid JSON or non-object JSON as :malformed_reply.
    with {:ok, input} <-
           HTTP.decode_tool_arguments(
             tc.arguments_buffer,
             name,
             message_prefix: "Invalid tool call JSON for",
             include_reason: true
           ) do
      block = %{type: "tool_use", id: id, name: name, input: input}

      {:ok,
       if(is_binary(tc.thought_signature),
         do: Map.put(block, :thought_signature, tc.thought_signature),
         else: block
       )}
    end
  end

  defp decode_streamed_tool_block(_tc) do
    {:error,
     %Error{
       kind: :protocol_error,
       message: "Malformed streamed tool call: missing id or function name"
     }}
  end

  defp extract_content_part(%{"type" => "text", "text" => text}) when is_binary(text),
    do: {:ok, :text, text}

  defp extract_content_part(%{"type" => "text"}),
    do: {:error, "Invalid text content part in Chat Completions payload"}

  defp extract_content_part(%{"type" => "refusal", "refusal" => text}) when is_binary(text),
    do: {:ok, :refusal, text}

  defp extract_content_part(%{"type" => "refusal"}),
    do: {:error, "Invalid refusal content part in Chat Completions payload"}

  defp extract_content_part(%{"type" => "thinking", "thinking" => text}) when is_binary(text),
    do: {:ok, :thinking, text}

  defp extract_content_part(%{"type" => "thinking", "text" => text}) when is_binary(text),
    do: {:ok, :thinking, text}

  defp extract_content_part(%{"type" => "thinking", "thinking" => nested}) when is_list(nested) do
    case extract_content_parts(nested) do
      {:ok, nested_text, nested_thinking, _nested_refusal} ->
        {:ok, :thinking, nested_text <> nested_thinking}

      {:error, _} ->
        {:error, "Invalid thinking content part in Chat Completions payload"}
    end
  end

  defp extract_content_part(%{"type" => "thinking"}),
    do: {:error, "Invalid thinking content part in Chat Completions payload"}

  # Forward-compatible: skip well-formed non-text/thinking parts (e.g. Mistral
  # reference, image_url, document_url, file, or audio chunks).
  defp extract_content_part(%{"type" => type}) when is_binary(type) and type != "",
    do: {:ok, :ignore}

  defp extract_content_part(_invalid),
    do: {:error, "Invalid content part in Chat Completions payload"}

  defp extract_google_thought_signature(extra) do
    extra
    |> Map.fetch("google")
    |> parse_google_extra()
  end

  defp parse_google_extra(:error), do: {:ok, nil}
  defp parse_google_extra({:ok, nil}), do: {:ok, nil}

  defp parse_google_extra({:ok, %{"thought_signature" => sig}}) when is_binary(sig) and sig != "",
    do: {:ok, sig}

  defp parse_google_extra({:ok, %{"thought_signature" => sig}}) when is_nil(sig) or sig == "",
    do: {:ok, nil}

  defp parse_google_extra({:ok, %{"thought_signature" => _invalid}}),
    do: {:error, "Invalid extra_content.google.thought_signature in Chat Completions tool call"}

  defp parse_google_extra({:ok, google}) when is_map(google), do: {:ok, nil}

  defp parse_google_extra({:ok, _invalid}),
    do: {:error, "Invalid extra_content.google in Chat Completions tool call"}

  # Alloy.Usage follows Anthropic: input_tokens excludes cache reads and
  # writes, which have their own fields. OpenAI-style servers count both
  # inside prompt_tokens, so they are taken out here.
  defp parse_usage(usage) when is_map(usage) do
    details =
      case usage["prompt_tokens_details"] do
        map when is_map(map) -> map
        _ -> %{}
      end

    HTTP.cache_adjusted_usage(
      HTTP.non_neg_int(usage["prompt_tokens"]),
      HTTP.non_neg_int(usage["completion_tokens"]),
      HTTP.non_neg_int(details["cached_tokens"]),
      HTTP.non_neg_int(details["cache_write_tokens"])
    )
  end

  defp stop_reason("length", _blocks), do: :max_tokens
  defp stop_reason("content_filter", _blocks), do: :refusal
  defp stop_reason(reason, _blocks) when reason in ["tool_calls", "function_call"], do: :tool_use

  # Some Chat Completions-compatible servers (such as Gemini's OpenAI-compat
  # endpoint and Ollama) emit "stop", nil, or a provider-specific reason
  # alongside tool calls; treat present tool calls as :tool_use unless the
  # finish reason is "length" or "content_filter".
  defp stop_reason(_reason, blocks) do
    if Enum.any?(blocks, &match?(%{type: "tool_use"}, &1)), do: :tool_use, else: :end_turn
  end

  defp put_stop_details(response, "content_filter") do
    Map.put(response, :response_metadata, %{stop_details: %{"finish_reason" => "content_filter"}})
  end

  defp put_stop_details(response, _finish_reason), do: response
end
