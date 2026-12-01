defmodule Alloy.Provider.OpenAI.Stream do
  @moduledoc false
  # OpenAI Responses API SSE stream parser. Shared by `Alloy.Provider.OpenAI`
  # and `Alloy.Provider.XAI`.
  #
  # Emits text chunks via `on_chunk`, reasoning deltas via `{:thinking_delta, _}`,
  # and best-effort streaming tool-call previews via `{:tool_call_delta, _}`.
  # Authoritative decoded tool inputs always come from `OpenAI.parse_response/1`
  # on the terminal response event.

  alias Alloy.Provider.{Error, HTTP, OpenAI}
  alias Alloy.Provider.OpenAI.Response

  @terminal_events ["response.completed", "response.incomplete", "response.failed"]

  @spec stream(
          String.t(),
          HTTP.headers(),
          map(),
          (String.t() -> :ok),
          OpenAI.config()
        ) :: {:ok, Alloy.Provider.completion_response()} | {:error, term()}
  def stream(url, headers, body, on_chunk, config) when is_function(on_chunk, 1) do
    has_on_event? = is_function(Map.get(config, :on_event), 1)

    initial_acc = %{
      buffer: "",
      response: nil,
      stream_error: nil,
      sticky_error: nil,
      calls: %{},
      has_on_event?: has_on_event?,
      on_chunk: on_chunk,
      on_event: if(has_on_event?, do: config.on_event, else: fn _ -> :ok end)
    }

    with {:ok, acc} <-
           HTTP.stream_sse(
             url,
             headers,
             Map.put(body, "stream", true),
             initial_acc,
             &handle_stream_event/2,
             Map.get(config, :req_options, []),
             HTTP.request_opts(config)
           ) do
      build_stream_response(acc)
    end
  end

  # --- SSE Event Dispatch ---

  defp handle_stream_event(acc, %{data: "[DONE]"}), do: acc
  defp handle_stream_event(%{stream_error: %Error{}} = acc, _event), do: acc

  # Once a malformed chunk is recorded, suppress deltas while still allowing
  # explicit API errors ("error" / "response.failed") to take precedence.
  defp handle_stream_event(%{sticky_error: %Error{}} = acc, %{event: event_name, data: data}) do
    case Jason.decode(data) do
      {:ok, parsed} when is_map(parsed) ->
        handle_post_malformed_event(acc, event_name || Map.get(parsed, "type"), parsed)

      _ ->
        acc
    end
  end

  defp handle_stream_event(acc, %{event: event_name, data: data}) do
    if String.trim(data) == "" do
      acc
    else
      case Jason.decode(data) do
        {:ok, parsed} when is_map(parsed) ->
          process_stream_event(acc, event_name || Map.get(parsed, "type"), parsed)

        {:ok, _non_map} ->
          HTTP.record_sticky_error(acc, :protocol_error, "Malformed payload in OpenAI SSE event")

        {:error, _} ->
          HTTP.record_sticky_error(acc, :malformed_reply, "Malformed JSON in OpenAI SSE event")
      end
    end
  end

  defp handle_post_malformed_event(acc, "error", payload),
    do: process_stream_event(acc, "error", payload)

  defp handle_post_malformed_event(
         acc,
         "response.failed",
         %{"response" => %{"error" => _}} = payload
       ),
       do: %{acc | stream_error: Error.from_body(payload["response"])}

  defp handle_post_malformed_event(acc, _event_type, _payload), do: acc

  defp process_stream_event(acc, "response.output_text.delta", %{"delta" => delta})
       when is_binary(delta) and delta != "" do
    acc.on_chunk.(delta)
    acc
  end

  defp process_stream_event(%{has_on_event?: true} = acc, event_type, %{"delta" => delta})
       when event_type in [
              "response.reasoning_summary_text.delta",
              "response.reasoning_text.delta"
            ] and is_binary(delta) and delta != "" do
    acc.on_event.({:thinking_delta, delta})
    acc
  end

  defp process_stream_event(
         %{has_on_event?: true} = acc,
         event_type,
         %{"item" => %{"type" => "function_call"} = item} = payload
       )
       when event_type in ["response.output_item.added", "response.output_item.done"] do
    handle_function_call_item(acc, item, Map.get(payload, "output_index"), event_type)
  end

  defp process_stream_event(
         %{has_on_event?: true} = acc,
         "response.function_call_arguments.delta",
         %{"delta" => delta} = payload
       )
       when is_binary(delta) and delta != "" do
    handle_function_call_delta(acc, payload["item_id"], Map.get(payload, "output_index"), delta)
  end

  defp process_stream_event(acc, event_type, %{"response" => response})
       when event_type in @terminal_events and is_map(response) do
    %{acc | response: response}
  end

  defp process_stream_event(acc, "error", %{"error" => %{}} = payload) do
    %{acc | stream_error: Error.from_body(payload)}
  end

  defp process_stream_event(acc, "error", payload) do
    %{acc | stream_error: Error.from_body(%{"error" => payload})}
  end

  defp process_stream_event(acc, _event_type, _payload), do: acc

  # --- Function Call Streaming Previews ---

  defp handle_function_call_item(acc, item, index, event_type) do
    item_id = item["id"]
    call_id = Map.get(item, "call_id")
    name = item["name"]

    cond do
      not valid_call_header?(index, call_id, name) ->
        acc

      event_type == "response.output_item.added" and not valid_added_args?(item) ->
        acc

      event_type == "response.output_item.done" and not Map.has_key?(acc.calls, call_id) and
          not decodable_item_args?(item, name) ->
        # Defer malformed whole-item calls so parse_response/1 can fail before
        # flipping chunks_emitted? and suppressing retries.
        acc

      true ->
        emit_call_item(acc, item, item_id, call_id, index, name, event_type)
    end
  end

  defp emit_call_item(acc, item, item_id, call_id, index, name, event_type) do
    existing = Map.get(acc.calls, call_id)

    meta =
      if existing do
        existing
      else
        acc.on_event.(
          {:tool_call_delta, %{id: call_id, index: index, name: name, arguments_delta: ""}}
        )

        %{
          id: call_id,
          item_id: normalize_item_id(item_id),
          index: index,
          name: name,
          emitted_args: ""
        }
      end

    args = item_args_string(item, event_type)
    updated_meta = emit_prefix_suffix(acc, meta, args)
    put_call(acc, item_id, call_id, updated_meta)
  end

  defp handle_function_call_delta(acc, raw_item_id, raw_index, delta) do
    item_id = normalize_item_id(raw_item_id)

    case lookup_call(acc.calls, item_id, raw_index) do
      %{id: id, item_id: known_item_id, index: idx, name: name, emitted_args: emitted} = meta
      when (is_nil(raw_index) or raw_index === idx) and
             (is_nil(item_id) or is_nil(known_item_id) or item_id == known_item_id) ->
        acc.on_event.(
          {:tool_call_delta, %{id: id, index: idx, name: name, arguments_delta: delta}}
        )

        updated_meta = %{meta | item_id: known_item_id || item_id, emitted_args: emitted <> delta}
        put_call(acc, item_id, id, updated_meta)

      _ ->
        acc
    end
  end

  defp emit_prefix_suffix(acc, %{emitted_args: emitted} = meta, args) do
    cond do
      args == "" or args == emitted ->
        meta

      String.starts_with?(args, emitted) ->
        prefix_len = byte_size(emitted)
        suffix = binary_part(args, prefix_len, byte_size(args) - prefix_len)

        acc.on_event.(
          {:tool_call_delta,
           %{id: meta.id, index: meta.index, name: meta.name, arguments_delta: suffix}}
        )

        %{meta | emitted_args: args}

      true ->
        meta
    end
  end

  defp put_call(acc, raw_item_id, call_id, meta) do
    item_id = normalize_item_id(raw_item_id)

    calls =
      acc.calls
      |> Map.put(call_id, meta)
      |> Map.put({:index, meta.index}, call_id)
      |> then(fn map ->
        if item_id, do: Map.put(map, {:item_id, item_id}, call_id), else: map
      end)

    %{acc | calls: calls}
  end

  defp lookup_call(calls, item_id, index) do
    call_id =
      (item_id && Map.get(calls, {:item_id, item_id})) ||
        (is_integer(index) and index >= 0 and Map.get(calls, {:index, index}))

    if call_id, do: Map.get(calls, call_id)
  end

  defp normalize_item_id(item_id) when is_binary(item_id) and item_id != "", do: item_id
  defp normalize_item_id(_), do: nil

  defp valid_call_header?(index, call_id, name) do
    is_integer(index) and index >= 0 and is_binary(call_id) and call_id != "" and
      is_binary(name) and name != ""
  end

  defp valid_added_args?(item) do
    case Map.fetch(item, "arguments") do
      :error -> true
      {:ok, args} when is_binary(args) or is_map(args) -> true
      {:ok, _} -> false
    end
  end

  defp decodable_item_args?(item, name) do
    match?({:ok, _}, HTTP.decode_tool_arguments(Map.get(item, "arguments", ""), name))
  end

  defp item_args_string(item, event_type) do
    case Map.get(item, "arguments") do
      args when is_binary(args) and args != "" -> args
      args when is_map(args) and map_size(args) > 0 -> Jason.encode!(args)
      args when is_map(args) and event_type != "response.output_item.added" -> Jason.encode!(args)
      _ -> ""
    end
  end

  # --- Terminal Flush & Response Building ---

  defp flush_completed_calls(%{has_on_event?: false}, _response), do: :ok

  defp flush_completed_calls(acc, %{"output" => output} = response) when is_list(output) do
    if Response.parse_output_mode(response) == :refusal do
      :ok
    else
      _ =
        output
        |> Enum.with_index()
        |> Enum.reduce(acc, &maybe_emit_completed_call/2)

      :ok
    end
  end

  defp flush_completed_calls(_acc, _response), do: :ok

  defp maybe_emit_completed_call({%{"type" => "function_call"} = item, idx}, current) do
    call_id = Map.get(item, "call_id") || item["id"]
    name = item["name"]

    if valid_call_header?(idx, call_id, name) do
      emit_call_item(current, item, item["id"], call_id, idx, name, "response.completed")
    else
      current
    end
  end

  defp maybe_emit_completed_call(_other, current), do: current

  defp build_stream_response(%{stream_error: %Error{} = error}), do: {:error, error}
  defp build_stream_response(%{sticky_error: %Error{} = error}), do: {:error, error}

  defp build_stream_response(%{response: response} = acc) when is_map(response) do
    with {:ok, parsed} <- Response.parse(response) do
      :ok = flush_completed_calls(acc, response)
      {:ok, parsed}
    end
  end

  # Without a terminal event the connection was cut mid-response; returning
  # the text received so far would pass off a fragment as a complete answer.
  defp build_stream_response(_acc) do
    {:error,
     %Error{kind: :network, message: "Responses stream ended before the response completed"}}
  end
end
