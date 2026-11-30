defmodule Alloy.Provider.OpenAIStream do
  @moduledoc """
  Shared OpenAI-format SSE stream parser.

  Used by `Alloy.Provider.OpenAICompat` for Chat Completions providers
  such as DeepSeek, Mistral, OpenRouter, Gemini, and Ollama.
  The native OpenAI and xAI providers use Responses API parsing instead.
  Each compatible provider calls `stream/5` or `stream/6` with its own URL,
  headers, and optional streaming options (`:on_event`, `:deadline`,
  `:cancel_token`); this module handles SSE parsing and response
  normalization.

  ## OpenAI Streaming Format

      data: {"choices":[{"index":0,"delta":{"content":"chunk"}}]}
      data: {"choices":[{"index":0,"delta":{"tool_calls":[...]}}]}
      data: [DONE]

  Text deltas are emitted via `on_chunk`. Reasoning deltas (`{:thinking_delta,
  text}`) and tool call argument deltas (`{:tool_call_delta, event}`) are
  emitted via `:on_event` while being accumulated into the final response,
  which has the same shape as `complete/3`.
  """

  alias Alloy.Message
  alias Alloy.Provider.{Error, HTTP}
  alias Alloy.Provider.OpenAIStream.Parser

  @doc """
  Execute a streaming request against an OpenAI-compatible endpoint.

  Returns `{:ok, completion_response()} | {:error, term()}`.
  """
  @spec stream(
          String.t(),
          [{String.t(), String.t()}],
          map(),
          (String.t() -> :ok),
          keyword(),
          keyword()
        ) ::
          {:ok, Alloy.Provider.completion_response()} | {:error, term()}
  def stream(url, headers, body, on_chunk, req_options, opts \\ [])
      when is_function(on_chunk, 1) do
    body =
      body
      |> Map.put("stream", true)
      |> put_stream_options()

    initial_acc = %{
      buffer: "",
      content: "",
      reasoning_content: "",
      content_thinking: "",
      refusal: "",
      tool_calls: %{},
      last_tool_call_index: nil,
      finish_reason: nil,
      done?: false,
      stream_error: nil,
      sticky_error: nil,
      usage: %{},
      on_chunk: on_chunk,
      on_event: Keyword.get(opts, :on_event, fn _ -> :ok end)
    }

    with {:ok, acc} <-
           HTTP.stream_sse(url, headers, body, initial_acc, &handle_event/2, req_options, opts) do
      build_response(acc)
    end
  end

  @doc false
  @spec completion_response([Message.content_block()], String.t() | nil, map()) ::
          Alloy.Provider.completion_response()
  defdelegate completion_response(content_blocks, finish_reason, usage), to: Parser

  @doc false
  @spec assemble_content_blocks(
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          [Message.content_block()]
        ) :: [Message.content_block()]
  defdelegate assemble_content_blocks(reasoning, content_thinking, text, refusal, tool_blocks),
    to: Parser

  @doc false
  @spec build_truncated_tool_call(
          non_neg_integer(),
          term(),
          term(),
          term(),
          String.t() | nil
        ) :: Message.content_block()
  defdelegate build_truncated_tool_call(index, raw_id, raw_name, raw_args, thought_signature),
    to: Parser

  @doc false
  @spec validate_optional_string(term(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  defdelegate validate_optional_string(value, msg), to: Parser

  @doc false
  @spec extract_content_parts(term()) ::
          {:ok, String.t(), String.t(), String.t()} | {:error, String.t()}
  defdelegate extract_content_parts(content), to: Parser

  @doc false
  @spec extract_thought_signature(map()) :: {:ok, String.t() | nil} | {:error, String.t()}
  defdelegate extract_thought_signature(tc), to: Parser

  # Request usage by default, but preserve custom options and omit the field
  # entirely when the caller disables it for a less compatible endpoint.
  defp put_stream_options(%{"stream_options" => false} = body),
    do: Map.delete(body, "stream_options")

  defp put_stream_options(body),
    do: Map.put_new(body, "stream_options", %{"include_usage" => true})

  # ── SSE Event Handling ───────────────────────────────────────────────

  defp handle_event(acc, %{data: "[DONE]"}), do: %{acc | done?: true}

  defp handle_event(%{stream_error: %Error{}} = acc, _event), do: acc

  # Once a malformed chunk is recorded, stop emitting chunks while still
  # allowing an in-band API error chunk to take precedence.
  defp handle_event(%{sticky_error: %Error{}} = acc, %{data: data}) do
    case Jason.decode(data) do
      {:ok, %{"error" => error} = event} when is_map(error) or is_binary(error) ->
        %{acc | stream_error: Error.from_body(event)}

      _ ->
        acc
    end
  end

  defp handle_event(acc, %{data: data}) do
    if String.trim(data) == "" do
      acc
    else
      decode_sse_chunk(acc, data)
    end
  end

  defp decode_sse_chunk(acc, data) do
    case Jason.decode(data) do
      {:ok, parsed} when is_map(parsed) ->
        process_event(acc, parsed)

      {:ok, _non_map} ->
        record_protocol_error(acc, "Malformed payload in Chat Completions SSE chunk")

      {:error, _} ->
        record_malformed_error(acc, "Malformed JSON in Chat Completions SSE chunk")
    end
  end

  # Servers report failures after the 200 status line as an error chunk
  # (OpenRouter adds finish_reason "error" alongside it).
  defp process_event(acc, %{"error" => error} = event) when is_map(error) or is_binary(error) do
    %{acc | stream_error: Error.from_body(event)}
  end

  defp process_event(acc, %{"choices" => [choice | _]} = event) when is_map(choice) do
    case Map.fetch(choice, "delta") do
      {:ok, delta} when is_map(delta) ->
        apply_choice_delta(acc, delta, choice, event)

      :error ->
        acc
        |> put_choice_finish_reason(choice)
        |> put_event_usage(event)

      {:ok, _non_map} ->
        record_protocol_error(acc, "Invalid choice delta in Chat Completions SSE chunk")
    end
  end

  defp process_event(acc, %{"choices" => [_non_map | _]}) do
    record_protocol_error(acc, "Invalid choice in Chat Completions SSE chunk")
  end

  defp process_event(acc, %{"choices" => choices})
       when choices != nil and not is_list(choices) do
    record_protocol_error(acc, "Invalid choices in Chat Completions SSE chunk")
  end

  # Usage event: handles both empty choices (`"choices" => []`) and top-level
  # usage-only chunks; ordered before the catch-all after non-empty / invalid
  # choices clauses have already matched.
  defp process_event(acc, %{"usage" => usage}) when is_map(usage) do
    %{acc | usage: usage}
  end

  defp process_event(acc, _event), do: acc

  defp apply_choice_delta(acc, delta, choice, event) do
    # Validate delta text fields and tool_calls before emitting text deltas so
    # a malformed field on the same chunk cannot leak text before failing.
    with {:ok, text, content_thinking, content_refusal} <-
           Parser.extract_content_parts(Map.get(delta, "content")),
         {:ok, reasoning} <-
           Parser.validate_optional_string(
             Map.get(delta, "reasoning_content"),
             "Invalid delta reasoning_content in Chat Completions SSE chunk"
           ),
         {:ok, refusal} <-
           Parser.validate_optional_string(
             Map.get(delta, "refusal"),
             "Invalid delta refusal in Chat Completions SSE chunk"
           ) do
      {acc, tool_events} = accumulate_tool_calls(acc, Map.get(delta, "tool_calls", []))
      combined_refusal = content_refusal <> refusal

      if acc.sticky_error do
        acc
      else
        emit_and_record_delta(
          acc,
          {text, reasoning, content_thinking, combined_refusal, tool_events},
          choice,
          event
        )
      end
    else
      {:error, message} -> record_protocol_error(acc, message)
    end
  end

  defp emit_and_record_delta(
         acc,
         {text, reasoning, content_thinking, combined_refusal, tool_events},
         choice,
         event
       ) do
    if reasoning != "", do: acc.on_event.({:thinking_delta, reasoning})
    if content_thinking != "", do: acc.on_event.({:thinking_delta, content_thinking})
    if text != "", do: acc.on_chunk.(text)
    Enum.each(tool_events, fn ev -> acc.on_event.({:tool_call_delta, ev}) end)

    acc
    |> append_non_empty(:content, text)
    |> append_non_empty(:reasoning_content, reasoning)
    |> append_non_empty(:content_thinking, content_thinking)
    |> append_non_empty(:refusal, combined_refusal)
    |> put_choice_finish_reason(choice)
    |> put_event_usage(event)
  end

  defp append_non_empty(acc, _key, ""), do: acc
  defp append_non_empty(acc, key, chunk), do: Map.update!(acc, key, &(&1 <> chunk))

  defp put_choice_finish_reason(acc, %{"finish_reason" => reason}) when is_binary(reason),
    do: %{acc | finish_reason: reason}

  defp put_choice_finish_reason(acc, _choice), do: acc

  defp put_event_usage(acc, %{"usage" => usage}) when is_map(usage), do: %{acc | usage: usage}
  defp put_event_usage(acc, _event), do: acc

  # ── Tool Call Accumulation ───────────────────────────────────────────

  # DeepInfra sends "tool_calls": null on chunks without a call.
  defp accumulate_tool_calls(acc, nil), do: {acc, []}
  defp accumulate_tool_calls(acc, []), do: {acc, []}

  defp accumulate_tool_calls(acc, tool_call_deltas) when is_list(tool_call_deltas) do
    {acc, events_rev} =
      Enum.reduce(tool_call_deltas, {acc, []}, &accumulate_tool_call_delta/2)

    {acc, Enum.reverse(events_rev)}
  end

  defp accumulate_tool_calls(acc, _invalid) do
    {record_protocol_error(acc, "Invalid tool_calls delta in Chat Completions SSE chunk"), []}
  end

  defp accumulate_tool_call_delta(tc_delta, {acc, events}) when is_map(tc_delta) do
    with {:ok, index} <- resolve_tool_call_index(tc_delta, acc),
         existing = fetch_or_init_tool_call(acc.tool_calls, index),
         {:ok, existing} <-
           merge_string_field(
             existing,
             :id,
             Map.fetch(tc_delta, "id"),
             "tool call id in Chat Completions SSE chunk"
           ),
         {:ok, sig} <- Parser.extract_thought_signature(tc_delta),
         with_sig = if(sig, do: %{existing | thought_signature: sig}, else: existing),
         {:ok, updated, args_delta} <-
           merge_function_delta(with_sig, Map.fetch(tc_delta, "function")) do
      {updated, next_events} = maybe_emit_tool_call_delta(updated, index, args_delta, events)

      next_acc = %{
        acc
        | tool_calls: Map.put(acc.tool_calls, index, updated),
          last_tool_call_index: index
      }

      {next_acc, next_events}
    else
      {:error, message} -> {record_protocol_error(acc, message), events}
    end
  end

  defp accumulate_tool_call_delta(_invalid, {acc, events}) do
    {record_protocol_error(acc, "Invalid tool call delta in Chat Completions SSE chunk"), events}
  end

  defp fetch_or_init_tool_call(tool_calls, index) do
    Map.get(tool_calls, index, %{
      id: nil,
      name: nil,
      arguments_buffer: "",
      thought_signature: nil,
      emitted_header?: false
    })
  end

  # Some providers (DeepInfra) repeat "id": null on every later chunk of the
  # same call; only a real non-empty string may set a field, while non-string
  # or conflicting values fail fast.
  defp merge_string_field(existing, _field, :error, _label), do: {:ok, existing}
  defp merge_string_field(existing, _field, {:ok, nil}, _label), do: {:ok, existing}
  defp merge_string_field(existing, _field, {:ok, ""}, _label), do: {:ok, existing}

  defp merge_string_field(existing, field, {:ok, value}, label) when is_binary(value) do
    case Map.fetch!(existing, field) do
      current when is_binary(current) and current != "" and current != value ->
        {:error, "Conflicting #{label}"}

      _ ->
        {:ok, Map.put(existing, field, value)}
    end
  end

  defp merge_string_field(_existing, _field, {:ok, _invalid}, label),
    do: {:error, "Invalid #{label}"}

  defp maybe_emit_tool_call_delta(%{id: id, name: name} = updated, _index, _args_delta, events)
       when not is_binary(id) or id == "" or not is_binary(name) or name == "" do
    {updated, events}
  end

  defp maybe_emit_tool_call_delta(
         %{emitted_header?: false} = updated,
         index,
         _args_delta,
         events
       ) do
    event = %{
      id: updated.id,
      index: index,
      name: updated.name,
      arguments_delta: updated.arguments_buffer
    }

    {%{updated | emitted_header?: true}, [event | events]}
  end

  defp maybe_emit_tool_call_delta(updated, index, args_delta, events) when args_delta != "" do
    event = %{
      id: updated.id,
      index: index,
      name: updated.name,
      arguments_delta: args_delta
    }

    {updated, [event | events]}
  end

  defp maybe_emit_tool_call_delta(updated, _index, "", events), do: {updated, events}

  # Some Chat Completions-compatible servers (notably Gemini's OpenAI-compat
  # endpoint) omit "index" on streamed tool call deltas. Reuse an existing
  # slot when the same non-empty "id" repeats across fragments, allocate a
  # fresh slot above all existing indices for an unseen "id" (safe with sparse
  # explicit indices), and extend the most recently touched call on id-less
  # deltas, while rejecting explicit non-integer indices.
  defp resolve_tool_call_index(tc_delta, acc) do
    case Map.fetch(tc_delta, "index") do
      {:ok, index} when is_integer(index) and index >= 0 -> {:ok, index}
      missing when missing in [:error, {:ok, nil}] -> infer_tool_call_index(tc_delta, acc)
      {:ok, _invalid} -> {:error, "Invalid tool call index in Chat Completions SSE chunk"}
    end
  end

  defp infer_tool_call_index(%{"id" => id}, acc) when is_binary(id) and id != "" do
    existing_index =
      Enum.find_value(acc.tool_calls, fn
        {i, %{id: ^id}} -> i
        _ -> nil
      end)

    {:ok, existing_index || next_unused_index(acc.tool_calls)}
  end

  defp infer_tool_call_index(_tc_delta, acc) do
    {:ok, acc.last_tool_call_index || next_unused_index(acc.tool_calls)}
  end

  defp next_unused_index(tool_calls) when map_size(tool_calls) == 0, do: 0
  defp next_unused_index(tool_calls), do: (tool_calls |> Map.keys() |> Enum.max()) + 1

  defp merge_function_delta(existing, :error), do: {:ok, existing, ""}
  defp merge_function_delta(existing, {:ok, nil}), do: {:ok, existing, ""}

  defp merge_function_delta(existing, {:ok, func}) when is_map(func) do
    with {:ok, with_name} <-
           merge_string_field(
             existing,
             :name,
             Map.fetch(func, "name"),
             "function name in Chat Completions tool call delta"
           ) do
      merge_function_args(with_name, Map.fetch(func, "arguments"))
    end
  end

  defp merge_function_delta(_existing, {:ok, _invalid}),
    do: {:error, "Invalid function payload in Chat Completions tool call delta"}

  defp merge_function_args(existing, :error), do: {:ok, existing, ""}

  defp merge_function_args(existing, {:ok, args}) when is_binary(args),
    do: {:ok, %{existing | arguments_buffer: existing.arguments_buffer <> args}, args}

  defp merge_function_args(existing, {:ok, _invalid}) do
    name = existing.name || "unknown"
    {:error, "Invalid tool call arguments delta for #{name}"}
  end

  defp record_malformed_error(acc, message),
    do: HTTP.record_sticky_error(acc, :malformed_reply, message)

  defp record_protocol_error(acc, message),
    do: HTTP.record_sticky_error(acc, :protocol_error, message)

  # ── Response Building ────────────────────────────────────────────────

  defp build_response(%{stream_error: %Error{} = error}), do: {:error, error}
  defp build_response(%{sticky_error: %Error{} = error}), do: {:error, error}

  # Neither a finish_reason nor [DONE]: the connection was cut mid-response,
  # so the partial output must not be passed off as a complete answer.
  defp build_response(%{finish_reason: nil, done?: false}) do
    {:error,
     %Error{
       kind: :network,
       message: "Chat Completions stream ended before the response completed"
     }}
  end

  defp build_response(acc) do
    with {:ok, tool_blocks} <-
           Parser.build_streamed_tool_blocks(acc.tool_calls, acc.finish_reason) do
      blocks =
        Parser.assemble_content_blocks(
          acc.reasoning_content,
          acc.content_thinking,
          acc.content,
          acc.refusal,
          tool_blocks
        )

      {:ok, Parser.completion_response(blocks, acc.finish_reason, acc.usage)}
    end
  end
end
