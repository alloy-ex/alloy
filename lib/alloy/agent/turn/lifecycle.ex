defmodule Alloy.Agent.Turn.Lifecycle do
  @moduledoc false
  # Turn termination, middleware halting, failure, refusal, deadline/cancel
  # guards, and run completion (until_tool, follow_up, structured output) for
  # Alloy.Agent.Turn.

  alias Alloy.Agent.State
  alias Alloy.Agent.Turn.{Output, Tools}
  alias Alloy.Cancel
  alias Alloy.Internal.{Deadline, Sanitize}
  alias Alloy.{Message, Middleware}
  alias Alloy.Message.Validator
  alias Alloy.Provider.Error

  @type step :: {:continue, State.t()} | {:halt, State.t()}

  # Checks cancellation first, then run deadline once at least one turn has
  # completed, so termination precedence stays identical before a turn, after a
  # turn, and after [:alloy, :turn, :stop] telemetry.
  @spec check_run_interrupt(State.t()) :: :ok | {:halt, State.t()}
  def check_run_interrupt(%State{} = state) do
    cond do
      Cancel.cancelled?(state.config.cancel_token) ->
        {:halt, State.cancel(state)}

      state.turn > 0 and Deadline.expired?(state.run_deadline) ->
        {:halt, fail(state, timeout_error(state))}

      true ->
        :ok
    end
  end

  # Resolve run-level termination limits (cancellation first, then deadline, then
  # max_turns) before publishing :turn_end so the final turn never reports :running.
  @spec finalize_turn_limits(step()) :: step()
  def finalize_turn_limits({:continue, %State{} = next_state}) do
    case check_run_interrupt(next_state) do
      {:halt, _} = halted ->
        halted

      :ok when next_state.turn >= next_state.config.max_turns ->
        {:halt, %{next_state | status: :max_turns}}

      :ok ->
        {:continue, next_state}
    end
  end

  def finalize_turn_limits({:halt, _state} = step), do: step

  # Recheck cancellation and run deadline after [:alloy, :turn, :stop] telemetry
  # finishes and before :turn_end is published so a slow stop handler flips the
  # single turn verdict instead of synthesizing a phantom follow-up turn.
  @spec recheck_post_span_deadline(step()) :: step()
  def recheck_post_span_deadline({tag, %State{turn: t, status: status} = next_state} = step)
      when t > 0 and (tag == :continue or status == :max_turns) do
    case check_run_interrupt(next_state) do
      {:halt, _} = halted -> halted
      :ok -> step
    end
  end

  def recheck_post_span_deadline(step), do: step

  @spec check_cancelled(State.t()) :: :ok | {:halt, State.t()}
  def check_cancelled(state) do
    if Cancel.cancelled?(state.config.cancel_token),
      do: {:halt, State.cancel(state)},
      else: :ok
  end

  @spec check_deadline(State.t()) :: :ok | {:halt, State.t()}
  def check_deadline(state) do
    if Deadline.expired?(state.run_deadline),
      do: {:halt, fail(state, timeout_error(state))},
      else: :ok
  end

  @spec timeout_error(State.t()) :: Error.t()
  def timeout_error(state) do
    %Error{
      kind: :timeout,
      message: "Agent run timed out after #{state.config.timeout_ms}ms"
    }
  end

  @spec record_turn_progress(keyword(), atom() | nil, Alloy.Usage.t()) :: :ok
  def record_turn_progress(opts, stop_reason, usage) do
    if key = Keyword.get(opts, :turn_progress_key) do
      Process.put(key, {stop_reason, usage})
    end

    :ok
  end

  @spec account_response(State.t(), map()) :: State.t()
  def account_response(state, %{stop_reason: stop_reason, usage: usage} = response) do
    %{state | stop_reason: stop_reason}
    |> State.increment_turn()
    |> State.merge_usage(usage)
    |> State.merge_provider_state(Map.get(response, :provider_state))
    |> State.put_provider_response_metadata(Map.get(response, :response_metadata))
  end

  # A halt keeps what earlier middleware in the chain did, such as a
  # compaction whose summary request was already billed.
  @spec run_middleware(atom(), State.t()) :: step()
  def run_middleware(hook, %State{} = state) do
    case Middleware.run_hook(hook, state) do
      {:halted, reason, halted} ->
        if halted.status == :cancelled or Cancel.cancelled?(halted.config.cancel_token),
          do: {:halt, State.cancel(halted)},
          else: {:halt, halt(halted, reason)}

      %State{status: :cancelled} = cancelled ->
        {:halt, State.cancel(cancelled)}

      %State{} = state ->
        {:continue, state}
    end
  end

  @spec halt(State.t(), term()) :: State.t()
  def halt(%State{} = state, reason),
    do: %{state | status: :halted, error: "Halted by middleware: #{reason}"}

  # Result.error stays a string for compatibility; the structured error is
  # kept alongside it for callers that want the kind, status or code.
  @spec fail(State.t(), Error.t() | term()) :: State.t()
  def fail(state, %Error{} = error) do
    state
    |> State.put_provider_error(error)
    |> fail(Exception.message(error))
  end

  def fail(state, reason) do
    state = %{state | status: :error, error: reason}

    case Middleware.run_hook(:on_error, state) do
      {:halted, halted_reason, halted} -> halt(halted, halted_reason)
      %State{} = state -> state
    end
  end

  # Refused output must be discarded, so the response's messages are not kept.
  @spec refuse(State.t(), map(), keyword()) :: State.t()
  def refuse(state, response, opts) do
    details = get_in(response, [:response_metadata, :stop_details])

    reason =
      case details do
        nil ->
          "The model refused to continue (stop_reason: refusal)"

        details ->
          "The model refused to continue (stop_reason: refusal): #{Sanitize.inspect_bounded(details)}"
      end

    accounted = account_response(state, response)
    record_turn_progress(opts, accounted.stop_reason, accounted.usage)

    if Cancel.cancelled?(accounted.config.cancel_token) do
      State.cancel(accounted)
    else
      accounted
      |> Output.maybe_record_refusal_output_error(reason)
      |> fail(reason)
    end
  end

  # Answers every unanswered tool call with an error so the transcript stays
  # valid for a follow-up request, then fails the run.
  @spec abandon_tool_calls(State.t(), [map()], Error.t() | String.t()) :: State.t()
  def abandon_tool_calls(state, calls, failure) do
    reason = if is_struct(failure, Error), do: Exception.message(failure), else: failure

    state
    |> Tools.answer_tool_calls(calls, [], reason)
    |> fail(failure)
  end

  # Once a final answer or stop_after_tool outcome has already completed, do not
  # discard it on timeout (which would push callers to retry completed side
  # effects). When until_tool or :follow_up requires another turn, returning
  # {:continue, state} enters finalize_turn_limits/1 to enforce cancellation,
  # deadline, and max_turns before starting it.
  @spec finish(State.t(), [Message.t()]) :: step()
  def finish(state, new_msgs) do
    cond do
      Output.structured_output_refusal?(state, new_msgs) ->
        message = "The model refused to produce structured output"
        error = %{kind: :refusal, message: message, decoded: nil}
        {:halt, state |> State.merge_run_metadata(%{output_error: error}) |> fail(message)}

      Tools.until_tool_pending?(state) ->
        reminder =
          Message.user(
            "Continue. You must call the #{state.config.until_tool} tool before finishing."
          )

        {:continue, State.append_messages(state, [reminder])}

      true ->
        maybe_follow_up_or_complete(state, new_msgs)
    end
  end

  defp maybe_follow_up_or_complete(
         %State{
           stop_reason: :end_turn,
           config: %{follow_up: follow_up}
         } = state,
         new_msgs
       )
       when is_function(follow_up, 1) and not is_map_key(state.run_metadata, :final_tool) do
    if Output.refusal_response?(new_msgs) do
      complete_run(state, new_msgs)
    else
      poll_follow_up(state, follow_up, new_msgs)
    end
  end

  defp maybe_follow_up_or_complete(state, new_msgs), do: complete_run(state, new_msgs)

  defp poll_follow_up(state, follow_up, new_msgs) do
    outcome = Validator.poll_callback(:follow_up, follow_up, state)

    cond do
      Cancel.cancelled?(state.config.cancel_token) ->
        {:halt, State.cancel(state)}

      Deadline.expired?(state.run_deadline) ->
        {:halt, fail(state, timeout_error(state))}

      true ->
        resolve_follow_up_outcome(outcome, state, new_msgs)
    end
  end

  defp resolve_follow_up_outcome({:ok, []}, state, new_msgs), do: complete_run(state, new_msgs)

  defp resolve_follow_up_outcome({:ok, follow_up_msgs}, state, _new_msgs),
    do: {:continue, State.append_messages(state, follow_up_msgs)}

  defp resolve_follow_up_outcome({:error, reason}, state, _new_msgs),
    do: {:halt, fail(state, reason)}

  defp complete_run(state, new_msgs) do
    case Output.decode_structured_output(state, new_msgs) do
      {:ok, state} -> finish_after_completion(state)
      {:error, state, reason} -> {:halt, fail(state, reason)}
    end
  end

  defp finish_after_completion(state) do
    case run_middleware(:after_completion, state) do
      {:continue, state} ->
        if Cancel.cancelled?(state.config.cancel_token),
          do: {:halt, State.cancel(state)},
          else: {:halt, %{state | status: :completed}}

      {:halt, state} ->
        {:halt, state}
    end
  end
end
