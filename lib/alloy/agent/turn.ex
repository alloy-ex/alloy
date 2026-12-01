defmodule Alloy.Agent.Turn do
  @moduledoc """
  The core agent loop.

  Sends messages to a provider, executes tool calls, and loops until
  the provider signals completion or the turn limit is reached.

  This is a pure function — no GenServer, no process overhead.
  """

  alias Alloy.Agent.State
  alias Alloy.Agent.Turn.{Lifecycle, Output, Telemetry, Tools}
  alias Alloy.Cancel
  alias Alloy.Events
  alias Alloy.Internal.Deadline
  alias Alloy.{OutputSchema, Provider, Usage}
  alias Alloy.Provider.{Error, Retry}

  require Logger

  # Buffer subtracted from timeout_ms when computing the retry deadline.
  # Stops retries 5s before timeout_ms and caps non-streaming receive_timeout
  # (once timeout_ms > 8_000, with a 3s floor for shorter runs) to leave
  # cleanup headroom. Streaming requests, tool execution, and turn boundaries
  # are bounded by the absolute run_deadline (started + timeout_ms).
  # Note: timeout_ms values <= this constant effectively disable retries.
  @deadline_headroom_ms 5_000

  @doc """
  Run the agent loop until completion, halt, cancellation, error, or max turns.

  Takes an initialized `State` with messages and returns the final state with
  status set to `:completed`, `:halted`, `:cancelled`, `:error`, or `:max_turns`.

  Each turn is reported as `[:alloy, :turn, :start]` and `[:alloy, :turn, :stop]`,
  or `[:alloy, :turn, :exception]` when the turn raises, using the same
  measurements and `telemetry_span_context` metadata shape as `:telemetry.span/3`
  with argument-stripped stacktraces (`:reason` still carries the raw exception
  or exit term, so handlers exporting externally should sanitize it). A turn's
  stop event fires when that turn ends; its `:status` is `:running` when the
  loop goes on to another turn and the final status otherwise.

  ## Options

    - `:streaming` - boolean, whether to use streaming (default: `false`)
    - `:on_chunk` - function called for each streamed chunk (default: no-op)
    - `:on_event` - function called with event envelopes:
      `%{v: 1, seq:, correlation_id:, turn:, ts_ms:, event:, payload:}`
      (default: no-op)
  """
  @spec run_loop(State.t(), keyword()) :: State.t()
  def run_loop(%State{} = state, opts \\ []) do
    opts = Events.normalize_opts(state, opts)

    # Compute deadlines ONCE for the entire loop (or nil when timeout_ms: :infinity):
    # - `deadline` leaves headroom so retries never overshoot the caller timeout
    # - `run_deadline` is the absolute wall-clock bound for requests, tools, and turns
    {deadline, hard_deadline} = compute_deadlines(state.config.timeout_ms)

    normalized_config = %{
      state.config
      | output_schema: OutputSchema.normalize!(state.config.output_schema),
        reasoning: Provider.normalize_reasoning!(state.config.reasoning)
    }

    state = %{
      state
      | config: normalized_config,
        status: :running,
        deadline: deadline,
        run_deadline: hard_deadline,
        error: nil,
        stop_reason: nil,
        provider_response_metadata: %{},
        run_metadata: %{}
    }

    Telemetry.run_span(state.config.provider_config[:model], fn -> loop(state, opts) end)
  end

  defp compute_deadlines(:infinity), do: {nil, nil}

  defp compute_deadlines(timeout_ms) when is_integer(timeout_ms) do
    now = System.monotonic_time(:millisecond)
    hard = now + timeout_ms
    {hard - @deadline_headroom_ms, hard}
  end

  defp loop(%State{turn: turn, config: config} = state, opts) do
    cond do
      turn == 0 and Cancel.cancelled?(config.cancel_token) ->
        State.cancel(state)

      turn >= config.max_turns ->
        %{state | status: :max_turns}

      true ->
        case run_turn(state, opts) do
          {:continue, state} -> loop(state, opts)
          {:halt, state} -> state
        end
    end
  end

  # One turn: one provider response and the tool calls it asks for. Every
  # step returns {:continue, state} to start another turn or {:halt, state}
  # with the final status set.
  defp run_turn(%State{} = state, opts) do
    turn = state.turn + 1
    usage_before = state.usage
    progress_key = {:alloy_turn_progress, make_ref()}

    step =
      try do
        Events.emit(opts, turn, {:turn_start, %{turn: turn}})

        Telemetry.turn_span(turn, fn -> execute_turn_span(state, opts, progress_key) end)
        |> Lifecycle.recheck_post_span_deadline()
      catch
        kind, reason ->
          emit_turn_crash_event(opts, turn, progress_key, usage_before)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    Process.delete(progress_key)
    {_, step_state} = step
    turn_stop_reason = if step_state.turn == turn, do: step_state.stop_reason, else: nil

    Events.emit(
      opts,
      turn,
      {:turn_end,
       %{
         turn: turn,
         status: Telemetry.step_status(step),
         stop_reason: turn_stop_reason,
         usage: Usage.diff(step_state.usage, usage_before)
       }}
    )

    step
  end

  defp execute_turn_span(state, opts, progress_key) do
    case Lifecycle.check_run_interrupt(state) do
      {:halt, _} = halted ->
        halted

      :ok ->
        state
        |> complete(Keyword.put(opts, :turn_progress_key, progress_key), false)
        |> Lifecycle.finalize_turn_limits()
    end
  end

  defp emit_turn_crash_event(opts, turn, progress_key, usage_before) do
    {stop_reason, usage} =
      case Process.delete(progress_key) do
        {sr, u} -> {sr, Usage.diff(u, usage_before)}
        nil -> {nil, %Usage{}}
      end

    try do
      Events.emit(
        opts,
        turn,
        {:turn_end,
         %{
           turn: turn,
           status: :error,
           stop_reason: stop_reason,
           usage: usage
         }}
      )
    catch
      _, _ -> :ok
    end
  end

  defp complete(%State{} = state, opts, overflow_retried?) do
    # On turn 0, preflight tool validation (optional dependency + local-ref/schema
    # check) before :before_completion so compaction cannot spend a summary request
    # on a misconfigured tool set. On later turns, validate once after
    # :before_completion so middleware that swaps tools does not thrash the cache.
    {pre_key, schemas, state} = maybe_preflight_tool_schemas(state, overflow_retried?)

    with {:continue, state} <- Lifecycle.run_middleware(:before_completion, state),
         :ok <- Lifecycle.check_cancelled(state),
         :ok <- Lifecycle.check_deadline(state) do
      Lifecycle.record_turn_progress(opts, nil, state.usage)
      {schemas, state} = Tools.refresh_tool_schemas(state, pre_key, schemas)
      post_key = Tools.tool_schema_key(state)

      {result, attributed_messages, emitted?} = request(state, opts)
      state = %{state | messages: attributed_messages}

      handle_completion_result(
        result,
        state,
        {post_key, schemas},
        opts,
        overflow_retried?,
        emitted?
      )
    end
  end

  defp maybe_preflight_tool_schemas(%State{turn: 0} = state, false) do
    {prepared, updated} = Tools.prepare_tool_schemas(state)
    {Tools.tool_schema_key(updated), prepared, updated}
  end

  defp maybe_preflight_tool_schemas(state, _overflow_retried?), do: {nil, nil, state}

  defp handle_completion_result(
         {:ok, %{stop_reason: :refusal} = response},
         state,
         _schemas,
         opts,
         _,
         _
       ) do
    {:halt, Lifecycle.refuse(state, response, opts)}
  end

  defp handle_completion_result(
         {:ok, %{stop_reason: stop_reason, messages: new_msgs} = response},
         state,
         prepared_schemas,
         opts,
         _overflow_retried?,
         _emitted?
       ) do
    next_state =
      state
      |> State.append_messages(new_msgs)
      |> Lifecycle.account_response(response)

    Lifecycle.record_turn_progress(opts, next_state.stop_reason, next_state.usage)

    if Cancel.cancelled?(next_state.config.cancel_token) do
      {:halt, Tools.cancel_after_response(next_state, new_msgs)}
    else
      continue_after(next_state, stop_reason, new_msgs, prepared_schemas, opts)
    end
  end

  defp handle_completion_result(
         {:error, reason},
         state,
         _schemas,
         opts,
         overflow_retried?,
         emitted?
       ) do
    handle_provider_error(reason, state, opts, overflow_retried? or emitted?)
  end

  defp request(%State{} = state, opts) do
    provider = state.config.provider
    provider_config = Output.build_provider_config(state)
    provider_event_turn = state.turn + 1

    streaming? = Keyword.get(opts, :streaming, false) && Retry.supports_streaming?(provider)
    on_chunk = Keyword.get(opts, :on_chunk, fn _chunk -> :ok end)
    on_event = fn raw_event -> Events.emit(opts, provider_event_turn, raw_event) end

    # Only attach provider-side :on_event when a caller passed :on_event.
    # Otherwise silent provider deltas (:thinking_delta / :tool_call_delta)
    # would flip chunks_emitted? and disable retries/fallbacks even though
    # no caller subscribed to structured events.
    emit_provider_events? = streaming? and Keyword.get(opts, :event_subscriber?, false)

    provider_config =
      provider_config
      |> put_if(is_integer(state.run_deadline), :alloy_request_deadline, state.run_deadline)
      |> put_if(state.config.cancel_token != nil, :alloy_cancel_token, state.config.cancel_token)
      |> put_if(streaming?, :alloy_on_text_event, on_event)
      |> put_if(emit_provider_events?, :on_event, on_event)

    Retry.call_with_retry_attributed(
      state,
      provider,
      provider_config,
      streaming?,
      on_chunk,
      state.deadline
    )
  end

  defp put_if(map, true, key, value), do: Map.put(map, key, value)
  defp put_if(map, false, _key, _value), do: map

  defp continue_after(state, :tool_use, new_msgs, prepared_schemas, opts) do
    case Tools.extract_tool_calls(new_msgs) do
      # Only server-executed tools ran: there is nothing for the client to
      # answer, and an empty tool-results message is rejected by every API.
      [] -> Lifecycle.finish(state, new_msgs)
      calls -> handle_tool_use(state, calls, prepared_schemas, opts)
    end
  end

  defp continue_after(state, :end_turn, new_msgs, _prepared_schemas, _opts),
    do: Lifecycle.finish(state, new_msgs)

  defp continue_after(state, :pause_turn, _new_msgs, _prepared_schemas, _opts),
    do: {:continue, state}

  defp continue_after(state, :max_tokens, new_msgs, _prepared_schemas, _opts) do
    case Tools.extract_tool_calls(new_msgs) do
      [] ->
        Lifecycle.finish(state, new_msgs)

      calls ->
        reason =
          "Output hit the max_tokens limit while writing a tool call; raise the provider's :max_tokens"

        {:halt, Lifecycle.abandon_tool_calls(state, calls, reason)}
    end
  end

  defp continue_after(state, stop_reason, _new_msgs, _prepared_schemas, _opts) do
    {:halt,
     Lifecycle.fail(
       state,
       "Provider returned an unsupported stop_reason: #{inspect(stop_reason)}"
     )}
  end

  defp handle_provider_error(%Error{kind: :cancelled} = error, state, _opts, _overflow_retried?),
    do: {:halt, state |> State.put_provider_error(error) |> State.cancel()}

  defp handle_provider_error(reason, state, opts, false = _overflow_retried?) do
    cond do
      Cancel.cancelled?(state.config.cancel_token) ->
        {:halt, State.cancel(state)}

      prompt_too_long?(reason) ->
        recover_from_overflow(reason, state, opts)

      true ->
        {:halt, Lifecycle.fail(state, reason)}
    end
  end

  defp handle_provider_error(reason, state, _opts, true = _overflow_retried?) do
    if Cancel.cancelled?(state.config.cancel_token),
      do: {:halt, State.cancel(state)},
      else: {:halt, Lifecycle.fail(state, reason)}
  end

  # The provider rejected the prompt as too long. :on_context_overflow
  # middleware (compaction, unless it is turned off) may shrink the history;
  # the request is retried once, and only if the messages changed. The
  # middleware's own changes (a summary request's usage) are kept either way.
  defp recover_from_overflow(reason, state, opts) do
    case Lifecycle.run_middleware(:on_context_overflow, state) do
      {:halt, %State{status: :cancelled} = cancelled} ->
        Telemetry.overflow_event(state, false)
        {:halt, cancelled}

      {:halt, halted} ->
        Telemetry.overflow_event(state, false)
        {:halt, State.put_provider_error(halted, reason)}

      {:continue, %State{messages: messages} = unchanged} when messages == state.messages ->
        Telemetry.overflow_event(state, false)
        cancel_or_fail(unchanged, reason)

      {:continue, shrunk} ->
        retry_shrunk_prompt(state, shrunk, opts)
    end
  end

  defp cancel_or_fail(state, reason) do
    if Cancel.cancelled?(state.config.cancel_token),
      do: {:halt, State.cancel(state)},
      else: {:halt, Lifecycle.fail(state, reason)}
  end

  defp retry_shrunk_prompt(original_state, shrunk, opts) do
    if Cancel.cancelled?(shrunk.config.cancel_token) do
      Telemetry.overflow_event(original_state, false)
      {:halt, State.cancel(shrunk)}
    else
      Logger.info("[Turn] Prompt too long — history shrunk by middleware, retrying")
      Telemetry.overflow_event(original_state, true)
      tag_overflow_recovery(complete(shrunk, opts, true))
    end
  end

  defp tag_overflow_recovery({:halt, %State{status: status} = failed})
       when status in [:error, :halted, :cancelled],
       do: {:halt, failed}

  defp tag_overflow_recovery({next, recovered}),
    do: {next, State.merge_run_metadata(recovered, %{prompt_too_long_recovery: true})}

  defp handle_tool_use(%State{} = state, tool_calls, prepared_schemas, opts) do
    cond do
      Cancel.cancelled?(state.config.cancel_token) ->
        {:halt, Tools.cancel_tool_calls(state, tool_calls)}

      Deadline.expired?(state.run_deadline) ->
        {:halt, Lifecycle.abandon_tool_calls(state, tool_calls, Lifecycle.timeout_error(state))}

      true ->
        run_after_tool_request(state, tool_calls, prepared_schemas, opts)
    end
  end

  defp run_after_tool_request(state, tool_calls, prepared_schemas, opts) do
    case Lifecycle.run_middleware(:after_tool_request, state) do
      {:continue, state} ->
        if Cancel.cancelled?(state.config.cancel_token),
          do: {:halt, Tools.cancel_tool_calls(state, tool_calls)},
          else: execute_tools(state, tool_calls, prepared_schemas, opts)

      {:halt, %State{status: :cancelled} = cancelled} ->
        {:halt, Tools.cancel_tool_calls(cancelled, tool_calls)}

      {:halt, state} ->
        {:halt, Tools.answer_tool_calls(state, tool_calls, [])}
    end
  end

  defp execute_tools(%State{} = state, tool_calls, {prev_key, prev_schemas}, opts) do
    # Refresh against the effective tool set only if :after_tool_request
    # middleware changed tools or validation mode.
    {schemas, state} = Tools.refresh_tool_schemas(state, prev_key, prev_schemas)

    case Tools.run_executor(tool_calls, state, schemas, opts) do
      {:halted, reason} ->
        if Cancel.cancelled?(state.config.cancel_token),
          do: {:halt, Tools.cancel_tool_calls(state, tool_calls)},
          else:
            {:halt, state |> Lifecycle.halt(reason) |> Tools.answer_tool_calls(tool_calls, [])}

      {:steering_error, result_blocks, tool_call_meta, reason} ->
        failed =
          state
          |> Tools.answer_tool_calls(tool_calls, result_blocks)
          |> State.append_tool_calls(tool_call_meta)
          |> Lifecycle.fail(reason)

        {:halt, failed}

      {:deadline_expired, result_blocks, tool_call_meta} ->
        state
        |> Tools.answer_tool_calls(tool_calls, result_blocks)
        |> State.append_tool_calls(tool_call_meta)
        |> finish_tool_round(:deadline_expired)

      {:ok, result_blocks, tool_call_meta, steering_msgs} ->
        steered? = steering_msgs != []

        state
        |> Tools.answer_tool_calls(tool_calls, result_blocks)
        |> State.append_tool_calls(tool_call_meta)
        |> then(&if(steered?, do: State.append_messages(&1, steering_msgs), else: &1))
        |> finish_tool_round({:ok, tool_call_meta, steered?})
    end
  end

  defp finish_tool_round(state, outcome) do
    with :ok <- Lifecycle.check_cancelled(state),
         {:continue, next_state} <- Lifecycle.run_middleware(:after_tool_execution, state),
         :ok <- Lifecycle.check_cancelled(next_state) do
      finalize_tool_round_outcome(next_state, outcome)
    end
  end

  defp finalize_tool_round_outcome(state, :deadline_expired),
    do: {:halt, Lifecycle.fail(state, Lifecycle.timeout_error(state))}

  defp finalize_tool_round_outcome(state, {:ok, _tool_call_meta, true}),
    do: {:continue, state}

  defp finalize_tool_round_outcome(state, {:ok, tool_call_meta, false}),
    do: maybe_finish_after_tool({:continue, state}, tool_call_meta)

  defp maybe_finish_after_tool({:continue, state} = next, calls) do
    case Tools.select_final_tool(state, calls) do
      {:ok, final_tool} ->
        state
        |> State.merge_run_metadata(%{final_tool: final_tool})
        |> Lifecycle.finish([])

      :none ->
        next
    end
  end

  defp prompt_too_long?(%Error{kind: kind}), do: kind == :context_overflow
  defp prompt_too_long?(reason) when is_binary(reason), do: Error.overflow_text?(reason)
  defp prompt_too_long?(_reason), do: false
end
