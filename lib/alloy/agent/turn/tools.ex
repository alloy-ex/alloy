defmodule Alloy.Agent.Turn.Tools do
  @moduledoc false
  # Tool-round schema caching, executor invocation, tool-result transcript
  # repair, and :stop_after_tool / :until_tool checks for Alloy.Agent.Turn.

  alias Alloy.Agent.State
  alias Alloy.Events
  alias Alloy.Message
  alias Alloy.Message.Validator
  alias Alloy.Tool.{Executor, Validation}

  @spec extract_tool_calls([Message.t()]) :: [map()]
  def extract_tool_calls(messages) do
    Enum.flat_map(messages, &Message.tool_calls/1)
  end

  @spec tool_schema_key(State.t()) :: {map(), term()}
  def tool_schema_key(%State{tool_fns: tool_fns, config: %{tool_validation: mode}}),
    do: {tool_fns, mode}

  @spec refresh_tool_schemas(State.t(), term(), map() | nil) :: {map(), State.t()}
  def refresh_tool_schemas(state, prev_key, prev_schemas) do
    if tool_schema_key(state) == prev_key do
      {prev_schemas, state}
    else
      prepare_tool_schemas(state)
    end
  end

  @spec prepare_tool_schemas(State.t()) :: {map(), State.t()}
  def prepare_tool_schemas(state) do
    {schemas, cache} =
      Validation.prepare(state.tool_fns, state.config.tool_validation, state.tool_schema_cache)

    {schemas, %{state | tool_schema_cache: cache}}
  end

  @spec run_executor([map()], State.t(), map(), keyword()) ::
          {:ok, [map()], [map()], [Message.t()]}
          | {:deadline_expired, [map()], [map()]}
          | {:steering_error, [map()], [map()], String.t()}
          | {:halted, String.t()}
  def run_executor(calls, state, schemas, opts) do
    poll_steering =
      if is_function(state.config.steering, 1) do
        fn steering_state ->
          Validator.poll_callback(:steering, state.config.steering, steering_state)
        end
      end

    executor_opts =
      opts
      |> Keyword.take([:event_seq_ref, :event_correlation_id, :event_subscriber?])
      |> Keyword.merge(
        on_event: &Events.emit(opts, state.turn, &1),
        event_turn: state.turn,
        tool_schemas: schemas,
        run_deadline: state.run_deadline,
        cancel_token: state.config.cancel_token,
        poll_steering: poll_steering
      )

    case Executor.execute_all_for_turn(calls, state.tool_fns, state, executor_opts) do
      {:ok, %Message{content: blocks}, tool_call_meta, steering_msgs} ->
        {:ok, blocks, tool_call_meta, steering_msgs}

      {:deadline_expired, %Message{content: blocks}, tool_call_meta} ->
        {:deadline_expired, blocks, tool_call_meta}

      {:steering_error, %Message{content: blocks}, tool_call_meta, reason} ->
        {:steering_error, blocks, tool_call_meta, reason}

      {:halted, _reason} = halted ->
        halted
    end
  end

  # Appends one tool_result per call, in call order. A call without a result
  # (the loop halted, failed, or cancelled before it ran) is answered with an
  # error, because every API rejects a tool_use left unanswered and the
  # transcript must stay usable for the next request. Tool-call IDs are unique
  # per turn, so id-keyed lookup is safe.
  @spec answer_tool_calls(State.t(), [map()], [map()], String.t() | nil) :: State.t()
  def answer_tool_calls(%State{} = state, tool_calls, result_blocks, fallback_reason \\ nil) do
    by_id = Map.new(result_blocks, &{&1.tool_use_id, &1})
    reason = if is_nil(fallback_reason), do: state.error, else: fallback_reason

    results =
      Enum.map(tool_calls, fn %{id: id} ->
        Map.get_lazy(by_id, id, fn ->
          Message.tool_result_block(id, "Not executed: #{reason}", true)
        end)
      end)

    State.append_messages(state, Message.tool_results(results))
  end

  @spec cancel_after_response(State.t(), [Message.t()]) :: State.t()
  def cancel_after_response(state, new_msgs) do
    case extract_tool_calls(new_msgs) do
      [] -> State.cancel(state)
      calls -> cancel_tool_calls(state, calls)
    end
  end

  @spec cancel_tool_calls(State.t(), [map()]) :: State.t()
  def cancel_tool_calls(state, calls) do
    state
    |> answer_tool_calls(calls, [], "Cancelled")
    |> State.cancel()
  end

  @spec select_final_tool(State.t(), [map()]) :: {:ok, map()} | :none
  def select_final_tool(state, calls) do
    recent = Enum.take(state.tool_calls, -length(calls))
    selected = Enum.find(recent, &(&1.name == state.config.stop_after_tool and is_nil(&1.error)))

    with %{} <- selected,
         false <- until_tool_pending?(state),
         %{content: content} = block <- final_tool_block(state, selected.id),
         false <- Map.get(block, :is_error, false) do
      {:ok, selected |> Map.take([:id, :name, :structured_data]) |> Map.put(:content, content)}
    else
      _ -> :none
    end
  end

  @spec until_tool_pending?(State.t()) :: boolean()
  def until_tool_pending?(%State{config: %{until_tool: nil}}), do: false

  # Only a successful call counts: a failed, blocked or unknown call means the
  # model has not produced the required output yet.
  def until_tool_pending?(%State{config: %{until_tool: name}, tool_calls: calls}) do
    not Enum.any?(calls, fn call -> call[:name] == name and is_nil(call[:error]) end)
  end

  # Search trailing user messages since this round's assistant tool call so an
  # :after_tool_execution hook that appends a user note doesn't hide the result,
  # while stopping at the assistant message prevents matching an earlier round
  # that reused the same tool_use_id.
  defp final_tool_block(state, id) do
    state.messages
    |> Enum.reverse()
    |> Enum.take_while(&(&1.role == :user))
    |> Enum.find_value(fn
      %Message{content: blocks} when is_list(blocks) ->
        Enum.find(blocks, &(&1[:type] == "tool_result" and &1[:tool_use_id] == id))

      _message ->
        nil
    end)
  end
end
