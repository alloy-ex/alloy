defmodule Alloy.Agent.Turn do
  @moduledoc """
  The core agent loop.

  Sends messages to a provider, executes tool calls, and loops until
  the provider signals completion or the turn limit is reached.

  This is a pure function — no GenServer, no process overhead.
  """

  alias Alloy.Agent.State
  alias Alloy.Agent.Turn.{Output, Telemetry, Tools}
  alias Alloy.Cancel
  alias Alloy.Events
  alias Alloy.Internal.{Deadline, Sanitize}
  alias Alloy.{Message, Middleware, OutputSchema, Provider, Usage}
  alias Alloy.Message.Validator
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
    {deadline, hard_deadline} =
      case state.config.timeout_ms do
        :infinity ->
          {nil, nil}

        timeout_ms when is_integer(timeout_ms) ->
          now = System.monotonic_time(:millisecond)
          hard = now + timeout_ms
          {hard - @deadline_headroom_ms, hard}
      end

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

        Telemetry.turn_span(turn, fn ->
          case check_run_interrupt(state) do
            {:halt, _} = halted ->
              halted

            :ok ->
              state
              |> complete(Keyword.put(opts, :turn_progress_key, progress_key), false)
              |> finalize_turn_limits()
          end
        end)
        |> recheck_post_span_deadline()
      catch
        kind, reason ->
          stacktrace = __STACKTRACE__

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

          :erlang.raise(kind, reason, stacktrace)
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

  # Checks cancellation first, then run deadline once at least one turn has
  # completed, so termination precedence stays identical before a turn, after a
  # turn, and after [:alloy, :turn, :stop] telemetry.
  defp check_run_interrupt(%State{} = state) do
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
  defp finalize_turn_limits({:continue, %State{} = next_state}) do
    case check_run_interrupt(next_state) do
      {:halt, _} = halted ->
        halted

      :ok when next_state.turn >= next_state.config.max_turns ->
        {:halt, %{next_state | status: :max_turns}}

      :ok ->
        {:continue, next_state}
    end
  end

  defp finalize_turn_limits({:halt, _state} = step), do: step

  # Recheck cancellation and run deadline after [:alloy, :turn, :stop] telemetry
  # finishes and before :turn_end is published so a slow stop handler flips the
  # single turn verdict instead of synthesizing a phantom follow-up turn.
  defp recheck_post_span_deadline({tag, %State{turn: t, status: status} = next_state} = step)
       when t > 0 and (tag == :continue or status == :max_turns) do
    case check_run_interrupt(next_state) do
      {:halt, _} = halted -> halted
      :ok -> step
    end
  end

  defp recheck_post_span_deadline(step), do: step

  defp complete(%State{} = state, opts, overflow_retried?) do
    # On turn 0, preflight tool validation (optional dependency + local-ref/schema
    # check) before :before_completion so compaction cannot spend a summary request
    # on a misconfigured tool set. On later turns, validate once after
    # :before_completion so middleware that swaps tools does not thrash the cache.
    {pre_key, schemas, state} =
      if state.turn == 0 and not overflow_retried? do
        {prepared, updated} = Tools.prepare_tool_schemas(state)
        {Tools.tool_schema_key(updated), prepared, updated}
      else
        {nil, nil, state}
      end

    with {:continue, state} <- run_middleware(:before_completion, state),
         :ok <- check_cancelled(state),
         :ok <- check_deadline(state) do
      record_turn_progress(opts, nil, state.usage)
      {schemas, state} = Tools.refresh_tool_schemas(state, pre_key, schemas)
      post_key = Tools.tool_schema_key(state)

      {result, attributed_messages, emitted?} = request(state, opts)
      state = %{state | messages: attributed_messages}

      case result do
        {:ok, %{stop_reason: :refusal} = response} ->
          {:halt, refuse(state, response, opts)}

        {:ok, %{stop_reason: stop_reason, messages: new_msgs} = response} ->
          next_state =
            state
            |> State.append_messages(new_msgs)
            |> account_response(response)

          record_turn_progress(opts, next_state.stop_reason, next_state.usage)

          if Cancel.cancelled?(next_state.config.cancel_token) do
            {:halt, Tools.cancel_after_response(next_state, new_msgs)}
          else
            continue_after(next_state, stop_reason, new_msgs, {post_key, schemas}, opts)
          end

        {:error, reason} ->
          handle_provider_error(reason, state, opts, overflow_retried? or emitted?)
      end
    end
  end

  defp record_turn_progress(opts, stop_reason, usage) do
    if key = Keyword.get(opts, :turn_progress_key) do
      Process.put(key, {stop_reason, usage})
    end

    :ok
  end

  defp request(%State{} = state, opts) do
    provider = state.config.provider
    provider_config = Output.build_provider_config(state)
    provider_event_turn = state.turn + 1

    streaming? = Keyword.get(opts, :streaming, false) && Retry.supports_streaming?(provider)
    on_chunk = Keyword.get(opts, :on_chunk, fn _chunk -> :ok end)

    on_event = fn raw_event ->
      Events.emit(opts, provider_event_turn, raw_event)
    end

    # Only attach provider-side :on_event when a caller passed :on_event.
    # Otherwise silent provider deltas (:thinking_delta / :tool_call_delta)
    # would flip chunks_emitted? and disable retries/fallbacks even though
    # no caller subscribed to structured events.
    emit_provider_events? = streaming? and Keyword.get(opts, :event_subscriber?, false)

    provider_config =
      provider_config
      |> then(fn cfg ->
        if is_integer(state.run_deadline),
          do: Map.put(cfg, :alloy_request_deadline, state.run_deadline),
          else: cfg
      end)
      |> then(fn cfg ->
        if state.config.cancel_token,
          do: Map.put(cfg, :alloy_cancel_token, state.config.cancel_token),
          else: cfg
      end)
      |> then(fn cfg ->
        if streaming?, do: Map.put(cfg, :alloy_on_text_event, on_event), else: cfg
      end)
      |> then(fn cfg ->
        if emit_provider_events?, do: Map.put(cfg, :on_event, on_event), else: cfg
      end)

    Retry.call_with_retry_attributed(
      state,
      provider,
      provider_config,
      streaming?,
      on_chunk,
      state.deadline
    )
  end

  defp account_response(state, %{stop_reason: stop_reason, usage: usage} = response) do
    %{state | stop_reason: stop_reason}
    |> State.increment_turn()
    |> State.merge_usage(usage)
    |> State.merge_provider_state(Map.get(response, :provider_state))
    |> State.put_provider_response_metadata(Map.get(response, :response_metadata))
  end

  defp continue_after(state, :tool_use, new_msgs, prepared_schemas, opts) do
    case Tools.extract_tool_calls(new_msgs) do
      # Only server-executed tools ran: there is nothing for the client to
      # answer, and an empty tool-results message is rejected by every API.
      [] -> finish(state, new_msgs)
      calls -> handle_tool_use(state, calls, prepared_schemas, opts)
    end
  end

  defp continue_after(state, :end_turn, new_msgs, _prepared_schemas, _opts),
    do: finish(state, new_msgs)

  defp continue_after(state, :pause_turn, _new_msgs, _prepared_schemas, _opts),
    do: {:continue, state}

  defp continue_after(state, :max_tokens, new_msgs, _prepared_schemas, _opts) do
    case Tools.extract_tool_calls(new_msgs) do
      [] ->
        finish(state, new_msgs)

      calls ->
        reason =
          "Output hit the max_tokens limit while writing a tool call; raise the provider's :max_tokens"

        {:halt, abandon_tool_calls(state, calls, reason)}
    end
  end

  defp continue_after(state, stop_reason, _new_msgs, _prepared_schemas, _opts) do
    {:halt, fail(state, "Provider returned an unsupported stop_reason: #{inspect(stop_reason)}")}
  end

  # Refused output must be discarded, so the response's messages are not kept.
  defp refuse(state, response, opts) do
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
  defp abandon_tool_calls(state, calls, failure) do
    reason = if is_struct(failure, Error), do: Exception.message(failure), else: failure

    state
    |> Tools.answer_tool_calls(calls, [], reason)
    |> fail(failure)
  end

  # Result.error stays a string for compatibility; the structured error is
  # kept alongside it for callers that want the kind, status or code.
  defp fail(state, %Error{} = error) do
    state
    |> State.put_provider_error(error)
    |> fail(Exception.message(error))
  end

  defp fail(state, reason) do
    state = %{state | status: :error, error: reason}

    case Middleware.run_hook(:on_error, state) do
      {:halted, halted_reason, halted} -> halt(halted, halted_reason)
      %State{} = state -> state
    end
  end

  # A halt keeps what earlier middleware in the chain did, such as a
  # compaction whose summary request was already billed.
  defp run_middleware(hook, %State{} = state) do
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

  defp halt(%State{} = state, reason),
    do: %{state | status: :halted, error: "Halted by middleware: #{reason}"}

  defp handle_provider_error(%Error{kind: :cancelled} = error, state, _opts, _overflow_retried?),
    do: {:halt, state |> State.put_provider_error(error) |> State.cancel()}

  defp handle_provider_error(reason, state, opts, false = _overflow_retried?) do
    cond do
      Cancel.cancelled?(state.config.cancel_token) ->
        {:halt, State.cancel(state)}

      prompt_too_long?(reason) ->
        recover_from_overflow(reason, state, opts)

      true ->
        {:halt, fail(state, reason)}
    end
  end

  defp handle_provider_error(reason, state, _opts, true = _overflow_retried?) do
    if Cancel.cancelled?(state.config.cancel_token),
      do: {:halt, State.cancel(state)},
      else: {:halt, fail(state, reason)}
  end

  # The provider rejected the prompt as too long. :on_context_overflow
  # middleware (compaction, unless it is turned off) may shrink the history;
  # the request is retried once, and only if the messages changed. The
  # middleware's own changes (a summary request's usage) are kept either way.
  defp recover_from_overflow(reason, state, opts) do
    case run_middleware(:on_context_overflow, state) do
      {:halt, %State{status: :cancelled} = cancelled} ->
        Telemetry.overflow_event(state, false)
        {:halt, cancelled}

      {:halt, halted} ->
        Telemetry.overflow_event(state, false)
        {:halt, State.put_provider_error(halted, reason)}

      {:continue, %State{messages: messages} = unchanged} when messages == state.messages ->
        Telemetry.overflow_event(state, false)

        if Cancel.cancelled?(unchanged.config.cancel_token),
          do: {:halt, State.cancel(unchanged)},
          else: {:halt, fail(unchanged, reason)}

      {:continue, shrunk} ->
        if Cancel.cancelled?(shrunk.config.cancel_token) do
          Telemetry.overflow_event(state, false)
          {:halt, State.cancel(shrunk)}
        else
          Logger.info("[Turn] Prompt too long — history shrunk by middleware, retrying")
          Telemetry.overflow_event(state, true)

          case complete(shrunk, opts, true) do
            {:halt, %State{status: status} = failed}
            when status in [:error, :halted, :cancelled] ->
              {:halt, failed}

            {next, recovered} ->
              {next, State.merge_run_metadata(recovered, %{prompt_too_long_recovery: true})}
          end
        end
    end
  end

  defp handle_tool_use(%State{} = state, tool_calls, prepared_schemas, opts) do
    cond do
      Cancel.cancelled?(state.config.cancel_token) ->
        {:halt, Tools.cancel_tool_calls(state, tool_calls)}

      Deadline.expired?(state.run_deadline) ->
        {:halt, abandon_tool_calls(state, tool_calls, timeout_error(state))}

      true ->
        case run_middleware(:after_tool_request, state) do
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
  end

  defp execute_tools(%State{} = state, tool_calls, {prev_key, prev_schemas}, opts) do
    # Refresh against the effective tool set only if :after_tool_request
    # middleware changed tools or validation mode.
    {schemas, state} = Tools.refresh_tool_schemas(state, prev_key, prev_schemas)

    case Tools.run_executor(tool_calls, state, schemas, opts) do
      {:halted, reason} ->
        if Cancel.cancelled?(state.config.cancel_token),
          do: {:halt, Tools.cancel_tool_calls(state, tool_calls)},
          else: {:halt, state |> halt(reason) |> Tools.answer_tool_calls(tool_calls, [])}

      {:steering_error, result_blocks, tool_call_meta, reason} ->
        failed =
          state
          |> Tools.answer_tool_calls(tool_calls, result_blocks)
          |> State.append_tool_calls(tool_call_meta)
          |> fail(reason)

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
    with :ok <- check_cancelled(state),
         {:continue, next_state} <- run_middleware(:after_tool_execution, state),
         :ok <- check_cancelled(next_state) do
      finalize_tool_round_outcome(next_state, outcome)
    end
  end

  defp finalize_tool_round_outcome(state, :deadline_expired),
    do: {:halt, fail(state, timeout_error(state))}

  defp finalize_tool_round_outcome(state, {:ok, _tool_call_meta, true}),
    do: {:continue, state}

  defp finalize_tool_round_outcome(state, {:ok, tool_call_meta, false}),
    do: maybe_finish_after_tool({:continue, state}, tool_call_meta)

  defp maybe_finish_after_tool({:continue, state} = next, calls) do
    case Tools.select_final_tool(state, calls) do
      {:ok, final_tool} ->
        state
        |> State.merge_run_metadata(%{final_tool: final_tool})
        |> finish([])

      :none ->
        next
    end
  end

  defp prompt_too_long?(%Error{kind: kind}), do: kind == :context_overflow
  defp prompt_too_long?(reason) when is_binary(reason), do: Error.overflow_text?(reason)
  defp prompt_too_long?(_reason), do: false

  # Once a final answer or stop_after_tool outcome has already completed, do not
  # discard it on timeout (which would push callers to retry completed side
  # effects). When until_tool or :follow_up requires another turn, returning
  # {:continue, state} enters finalize_turn_limits/1 to enforce cancellation,
  # deadline, and max_turns before starting it.
  defp finish(state, new_msgs) do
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
        case outcome do
          {:ok, []} -> complete_run(state, new_msgs)
          {:ok, follow_up_msgs} -> {:continue, State.append_messages(state, follow_up_msgs)}
          {:error, reason} -> {:halt, fail(state, reason)}
        end
    end
  end

  defp complete_run(state, new_msgs) do
    case Output.decode_structured_output(state, new_msgs) do
      {:ok, state} ->
        case run_middleware(:after_completion, state) do
          {:continue, state} ->
            if Cancel.cancelled?(state.config.cancel_token),
              do: {:halt, State.cancel(state)},
              else: {:halt, %{state | status: :completed}}

          {:halt, state} ->
            {:halt, state}
        end

      {:error, state, reason} ->
        {:halt, fail(state, reason)}
    end
  end

  defp check_cancelled(state) do
    if Cancel.cancelled?(state.config.cancel_token),
      do: {:halt, State.cancel(state)},
      else: :ok
  end

  defp check_deadline(state) do
    if Deadline.expired?(state.run_deadline),
      do: {:halt, fail(state, timeout_error(state))},
      else: :ok
  end

  defp timeout_error(state) do
    %Error{
      kind: :timeout,
      message: "Agent run timed out after #{state.config.timeout_ms}ms"
    }
  end
end
