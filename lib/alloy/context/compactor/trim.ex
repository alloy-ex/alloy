defmodule Alloy.Context.Compactor.Trim do
  @moduledoc false
  # Pure message-trimming, thinking-stripping, tool-result clearing, and
  # byte-budget truncation helpers for Alloy.Context.Compactor.

  alias Alloy.Agent.State
  alias Alloy.Context.Compactor.{Estimator, Summary}
  alias Alloy.Internal.Sanitize
  alias Alloy.Message

  @default_keep_recent 10
  @truncate_length 200
  @cleared_prefix "[tool result cleared: "

  # A shrunk tool result keeps at least this much of its beginning; the
  # marker appended after it is about this long.
  @min_kept_result_bytes 2_000
  @truncation_marker_bytes 64

  @spec compact_messages([Message.t()], keyword()) :: [Message.t()]
  def compact_messages(messages, opts \\ []) do
    keep_recent = Keyword.get(opts, :keep_recent, @default_keep_recent)

    if length(messages) <= keep_recent + 1 do
      messages
    else
      {first, middle, recent} = split_messages(messages, keep_recent)
      compacted_middle = Enum.flat_map(middle, &compact_message/1)
      [first | compacted_middle] ++ recent
    end
  end

  # The turn in progress is always kept whole, so its tool calls and results
  # stay together. If it is too large on its own, fit_tool_results/3 shrinks
  # its biggest results afterwards.
  @spec fallback_compact(State.t(), [Message.t()]) :: [Message.t()]
  def fallback_compact(%State{config: %{compaction: %{fallback: :truncate}}}, messages) do
    count = length(messages)
    in_flight_count = count - in_flight_start(messages)
    keep_recent = max(min(@default_keep_recent, max(1, count - 2)), in_flight_count)
    compact_messages(messages, keep_recent: keep_recent)
  end

  @spec strip_thinking([Message.t()], boolean()) :: [Message.t()]
  def strip_thinking(messages, false = _manual?), do: Enum.flat_map(messages, &drop_thinking/1)

  def strip_thinking(messages, true = _manual?) do
    {settled, in_flight} = Enum.split(messages, in_flight_start(messages))
    Enum.flat_map(settled, &drop_thinking/1) ++ in_flight
  end

  # extra_body is merged into the request with its keys stringified, so the
  # caller may have written either form.
  @spec manual_thinking?(State.t()) :: boolean()
  def manual_thinking?(%State{config: %{provider_config: provider_config}}) do
    case Map.get(provider_config, :extra_body) do
      %{"thinking" => thinking} -> manual_type?(thinking)
      %{thinking: thinking} -> manual_type?(thinking)
      _extra_body -> false
    end
  end

  # Last resort when the compacted request is still over budget, typically
  # one huge result in the round in progress: shrink the largest retained
  # tool results, keeping their beginning and a marker, until it fits.
  # Under forced overflow recovery, when clearing and summarization could not
  # change the messages at all (e.g. a single turn with dense code/CJK tool
  # output that fooled the bytes/4 estimate), shrink large tool results
  # unconditionally so the retry makes progress.
  @spec fit_tool_results([Message.t()], State.t(), boolean()) :: [Message.t()]
  def fit_tool_results(messages, %State{} = state, force_shrink?) do
    case Estimator.request_tokens(messages, state) - Estimator.budget_tokens(state) do
      overflow when overflow > 0 ->
        shrink_tool_results(messages, overflow * 4)

      _fits when force_shrink? ->
        force_shrink_tool_results(messages)

      _fits ->
        messages
    end
  end

  @spec clear_tool_results([Message.t()], keyword()) ::
          {[Message.t()], %{results_cleared: non_neg_integer(), bytes_cleared: non_neg_integer()}}
  def clear_tool_results(messages, opts) do
    keep_recent_tokens = Keyword.fetch!(opts, :keep_recent_tokens)
    keep_recent_tool_results = Keyword.fetch!(opts, :keep_recent_tool_results)

    case old_message_bounds(messages, keep_recent_tokens) do
      nil ->
        {messages, %{results_cleared: 0, bytes_cleared: 0}}

      {first_old, last_old} ->
        keep_positions =
          messages
          |> tool_result_positions()
          |> Enum.take(-keep_recent_tool_results)
          |> MapSet.new()

        clear_in_bounds(messages, first_old, last_old, keep_positions)
    end
  end

  defp clear_in_bounds(messages, first_old, last_old, keep_positions) do
    messages
    |> Enum.with_index()
    |> Enum.map_reduce(%{results_cleared: 0, bytes_cleared: 0}, fn {message, idx}, acc ->
      if idx >= first_old and idx <= last_old do
        clear_tool_results_in_message(message, idx, keep_positions, acc)
      else
        {message, acc}
      end
    end)
  end

  # Splits messages into {first, middle, recent} for truncation compaction.
  # The middle slice is what gets compacted; first and recent are preserved.
  defp split_messages([first | rest], keep_recent) do
    {middle, recent} = Enum.split(rest, max(length(rest) - keep_recent, 0))
    {middle, recent} = extend_to_round_start(middle, recent)
    {first, middle, recent}
  end

  # A kept tool result needs the assistant tool call before it, so the kept
  # window never starts in the middle of a tool round.
  defp extend_to_round_start(middle, [head | _] = recent) when middle != [] do
    if Summary.tool_result_message?(head) do
      {earlier, [call]} = Enum.split(middle, -1)
      extend_to_round_start(earlier, [call | recent])
    else
      {middle, recent}
    end
  end

  defp extend_to_round_start(middle, recent), do: {middle, recent}

  defp manual_type?(%{"type" => "enabled"}), do: true
  defp manual_type?(%{type: "enabled"}), do: true
  defp manual_type?(_thinking), do: false

  # The turn in progress is everything after the last real user message; a
  # conversation that ends with one has no turn in progress.
  defp in_flight_start(messages) do
    messages
    |> Enum.with_index(1)
    |> Enum.reduce(0, fn {message, next_index}, start ->
      if Summary.real_user_message?(message), do: next_index, else: start
    end)
  end

  # A message left with no content would be rejected, and a message holding
  # only thinking says nothing once the thinking is gone.
  defp drop_thinking(%Message{content: []}), do: []

  defp drop_thinking(%Message{content: blocks} = message) when is_list(blocks) do
    case Enum.reject(blocks, &Estimator.thinking_block?/1) do
      ^blocks -> [message]
      [] -> []
      kept -> [%{message | content: kept}]
    end
  end

  defp drop_thinking(message), do: [message]

  defp force_shrink_tool_results(messages) do
    total_reducible =
      messages
      |> shrinkable_results()
      |> Enum.reduce(0, fn {_pos, bytes}, acc ->
        acc + max(bytes - @min_kept_result_bytes - @truncation_marker_bytes, 0)
      end)

    if total_reducible > 0 do
      shrink_tool_results(messages, max(div(total_reducible, 2), 1))
    else
      messages
    end
  end

  defp shrink_tool_results(messages, excess_bytes) do
    {targets, _remaining} =
      messages
      |> shrinkable_results()
      |> Enum.sort_by(fn {_position, bytes} -> bytes end, :desc)
      |> Enum.reduce_while({%{}, excess_bytes}, fn {position, bytes}, {targets, remaining} ->
        keep = max(@min_kept_result_bytes, bytes - remaining - @truncation_marker_bytes)
        targets = Map.put(targets, position, keep)
        remaining = remaining - (bytes - keep - @truncation_marker_bytes)
        if remaining > 0, do: {:cont, {targets, remaining}}, else: {:halt, {targets, remaining}}
      end)

    messages
    |> Enum.with_index()
    |> Enum.map(fn {message, message_index} ->
      shrink_results_in_message(message, message_index, targets)
    end)
  end

  defp shrinkable_results(messages) do
    for {%Message{content: blocks}, message_index} when is_list(blocks) <-
          Enum.with_index(messages),
        {%{type: type, content: content}, block_index} <- Enum.with_index(blocks),
        type in ["tool_result", "server_tool_result"],
        is_binary(content),
        byte_size(content) > @min_kept_result_bytes + @truncation_marker_bytes do
      {{message_index, block_index}, byte_size(content)}
    end
  end

  defp shrink_results_in_message(%Message{content: blocks} = message, message_index, targets)
       when is_list(blocks) do
    blocks =
      blocks
      |> Enum.with_index()
      |> Enum.map(fn {block, block_index} ->
        case Map.fetch(targets, {message_index, block_index}) do
          {:ok, keep} -> %{block | content: truncate_result(block.content, keep)}
          :error -> block
        end
      end)

    %{message | content: blocks}
  end

  defp shrink_results_in_message(message, _message_index, _targets), do: message

  defp truncate_result(content, keep_bytes) do
    head = Sanitize.cap_bytes(content, keep_bytes)

    head <>
      "\n\n[tool result truncated: kept #{byte_size(head)} of #{byte_size(content)} bytes]"
  end

  defp old_message_bounds([_first | rest], keep_recent_tokens) do
    {previous_summary, tail} = Summary.pop_existing(rest)
    offset = if previous_summary, do: 2, else: 1

    if tail == [] do
      nil
    else
      cut_index = Summary.find_cut_point(tail, keep_recent_tokens)
      if cut_index > 0, do: {offset, offset + cut_index - 1}, else: nil
    end
  end

  defp old_message_bounds(_, _keep_recent_tokens), do: nil

  defp tool_result_positions(messages) do
    for {%Message{content: blocks}, message_index} when is_list(blocks) <-
          Enum.with_index(messages),
        {%{type: type}, block_index} <- Enum.with_index(blocks),
        type in ["tool_result", "server_tool_result"] do
      {message_index, block_index}
    end
  end

  defp clear_tool_results_in_message(
         %Message{content: blocks} = message,
         message_index,
         keep_positions,
         acc
       )
       when is_list(blocks) do
    {blocks, acc} =
      blocks
      |> Enum.with_index()
      |> Enum.map_reduce(acc, &clear_tool_block(&1, message_index, keep_positions, &2))

    {%{message | content: blocks}, acc}
  end

  defp clear_tool_results_in_message(message, _message_index, _keep_positions, acc),
    do: {message, acc}

  # Clearing it again would replace the original size with the size of the
  # marker and change bytes the provider has already cached.
  defp clear_tool_block({%{content: @cleared_prefix <> _} = block, _idx}, _msg_idx, _keep, acc),
    do: {block, acc}

  defp clear_tool_block({%{type: type} = block, block_idx}, msg_idx, keep_positions, acc)
       when type in ["tool_result", "server_tool_result"] do
    if MapSet.member?(keep_positions, {msg_idx, block_idx}) do
      {block, acc}
    else
      bytes = content_bytes(block)

      {
        %{block | content: "#{@cleared_prefix}#{bytes} bytes]"},
        %{results_cleared: acc.results_cleared + 1, bytes_cleared: acc.bytes_cleared + bytes}
      }
    end
  end

  defp clear_tool_block({block, _block_idx}, _msg_idx, _keep, acc), do: {block, acc}

  defp content_bytes(%{content: content}) when is_binary(content), do: byte_size(content)
  defp content_bytes(%{content: content}), do: content |> inspect() |> byte_size()
  defp content_bytes(_block), do: 0

  defp compact_message(%Message{content: blocks} = msg) when is_list(blocks) do
    compacted_blocks =
      blocks
      |> Enum.map(&compact_block/1)
      |> Enum.reject(&is_nil/1)

    case compacted_blocks do
      [] -> []
      kept -> [%{msg | content: kept}]
    end
  end

  defp compact_message(%Message{role: :assistant, content: text} = msg) when is_binary(text) do
    if String.length(text) > @truncate_length do
      [%{msg | content: String.slice(text, 0, @truncate_length) <> "..."}]
    else
      [msg]
    end
  end

  defp compact_message(msg), do: [msg]

  defp compact_block(%{type: type} = block) when type in ["tool_result", "server_tool_result"],
    do: %{block | content: "[compacted]"}

  defp compact_block(%{type: "thinking", signature: signature}) when is_binary(signature),
    do: nil

  defp compact_block(%{type: "redacted_thinking"}), do: nil

  defp compact_block(%{type: "thinking", thinking: text} = block)
       when byte_size(text) > @truncate_length,
       do: %{block | thinking: String.slice(text, 0, @truncate_length) <> "..."}

  defp compact_block(block), do: block
end
