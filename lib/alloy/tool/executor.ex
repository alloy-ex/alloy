defmodule Alloy.Tool.Executor do
  @moduledoc """
  Executes tool calls and returns result messages.

  Calls run in the order the model made them. Consecutive calls to tools
  that are safe to run concurrently (the default; see
  `c:Alloy.Tool.concurrent?/0`) run in parallel; a call to a tool that
  returns `concurrent?: false` waits for everything before it and runs
  alone.

  `:tool_concurrency` limits parallel calls (defaults to the scheduler count).
  `:tool_validation` defaults to required-key checks; `:schema` enables optional
  JSON Schema validation. Each dispatched call outcome passes through
  `:after_tool_call` middleware before transcript and event publication. If the
  run's `:timeout_ms` deadline expires before a batch starts, unstarted calls
  (including middleware-blocked calls in that batch) still receive matching
  error `tool_result` blocks in the transcript (preserving any `:before_tool_call`
  block reason) without emitting `:tool_start`/`:tool_end`, running
  `:after_tool_call`, or appearing in `result.tool_calls`.

  Each call runs in an unlinked task under `Alloy.TaskSupervisor`, bounded
  by the agent's `:tool_timeout`. A tool that raises, exits, throws or
  times out produces an `is_error` tool result instead of crashing the
  agent.
  """

  alias Alloy.Agent.State
  alias Alloy.Cancel
  alias Alloy.Internal.Deadline
  alias Alloy.{Message, Middleware}
  alias Alloy.Tool.Executor.{Batch, Options, Runner}
  alias Alloy.Tool.{Inline, Registry}

  @doc """
  Executes a single tool call through the same pipeline as `execute_all/4`.

  Runs `:before_tool_call` middleware, input required-key and optional JSON
  Schema validation, supervised worker execution bounded by `:tool_timeout` and
  `:run_deadline` with cooperative `:cancel_token` cancellation, crash/exit
  sanitization, incremental `:tool_update` marshalling back to the caller
  process, `:after_tool_call` middleware, result truncation, and `:tool_start` /
  `:tool_update` / `:tool_end` events.

  `tool_call` is a map with `:id`, `:name`, and `:input` (the same shape
  returned by `Alloy.Message.tool_calls/1`).

  ## Options

  - `:tool_fns` — tool registry map overriding `state.tool_fns`
  - `:tool_timeout` — positive integer ms overriding `state.config.tool_timeout`
  - `:run_deadline` — monotonic ms deadline; clamped to `state.run_deadline`
    when the outer state already carries a deadline
  - `:cancel_token` — `Alloy.Cancel.t()` or `nil`; combined with
    `state.config.cancel_token` so passing `nil` or a child token never disarms
    outer cancellation
  - `:parent_call_id` — optional non-empty UTF-8 `String.t()` attached as
    `:parent_call_id` on emitted `:tool_start`, `:tool_update`, and `:tool_end`
    events, tool telemetry metadata, and returned tool-call metadata
  - `:on_event` — `(event -> any())` or `nil`, invoked in the caller process
    with raw `{:tool_start | :tool_update | :tool_end, map()}` tuples (not
    wrapped in `Alloy.Events` v1 envelopes and not rescued; to emit v1
    envelopes inside an existing host stream, pass
    `on_event: &Alloy.Events.emit(event_opts, turn, &1)` together with
    `:event_subscriber?`, `:event_seq_ref`, `:event_correlation_id`, and
    `:event_turn` from `Alloy.Events.normalize_opts/2`)
  - `:event_subscriber?` — boolean or `nil` enabling `:tool_update` streaming
    (defaults to `is_function(opts[:on_event], 1)`)
  - `:event_seq_ref`, `:event_correlation_id`, `:event_turn` — event envelope
    coordination options (`nil` uses defaults)

  ## Returns

  - `{:ok, result_block, tool_call_meta}` — `result_block` is a normalized
    `tool_result` content block (`%{type: "tool_result", ...}`), and
    `tool_call_meta` is the execution metadata map (or `nil` if the call was not
    started because `:cancel_token` was already cancelled or `:run_deadline` had
    already expired)
  - `{:halted, reason}` — `:before_tool_call` middleware halted execution

  ## Example

      {:ok, result_block, meta} =
        Alloy.Tool.Executor.run_tool(
          %{id: "child_1", name: "read", input: %{"file_path" => "mix.exs"}},
          state,
          parent_call_id: parent_call_id
        )
  """
  @spec run_tool(map(), State.t(), keyword()) ::
          {:ok, map(), map() | nil} | {:halted, String.t()}
  def run_tool(tool_call, %State{} = state, opts \\ [])
      when is_map(tool_call) and not is_struct(tool_call) and is_list(opts) do
    normalized_call = Options.validate_tool_call!(tool_call)
    tool_fns = Options.validate_tool_fns!(Keyword.get(opts, :tool_fns, state.tool_fns))
    {run, _inline_tools} = Options.build_run(tool_fns, state, Keyword.delete(opts, :tool_schemas))

    with {:ok, [tagged]} <- tag_tool_calls(run.state, [normalized_call]) do
      [{result_block, meta}] = Batch.run([tagged], run)
      {:ok, result_block, meta}
    end
  end

  @doc """
  Executes `tool_calls` against `tool_fns` and returns a user `Alloy.Message`
  holding matching `tool_result` blocks in call order, or `{:halted, reason}`
  if `:before_tool_call` middleware halts the round.

  Equivalent to `execute_all/4` with default options (`[]`), discarding the
  per-call execution metadata list.
  """
  @spec execute_all([map()], %{String.t() => Registry.tool()}, State.t()) ::
          Message.t() | {:halted, String.t()}
  def execute_all(tool_calls, tool_fns, %State{} = state) do
    case execute_all(tool_calls, tool_fns, state, []) do
      {:ok, msg, _meta} -> msg
      {:halted, _} = h -> h
    end
  end

  @doc """
  Executes `tool_calls` against `tool_fns` and returns
  `{:ok, result_message, tool_call_metadata}` or `{:halted, reason}`.

  Consecutive calls to concurrency-safe tools (`c:Alloy.Tool.concurrent?/0`)
  run in parallel up to `:tool_concurrency`; sequential tools wait for earlier
  calls and run alone in call order. Accepts the same execution and event
  coordination options as `run_tool/3` (`:tool_timeout`, `:run_deadline`,
  `:cancel_token`, `:parent_call_id`, `:on_event`, `:event_subscriber?`,
  `:event_seq_ref`, `:event_correlation_id`, `:event_turn`).
  """
  @spec execute_all([map()], %{String.t() => Registry.tool()}, State.t(), keyword()) ::
          {:ok, Message.t(), [map()]} | {:halted, String.t()}
  def execute_all(tool_calls, tool_fns, %State{} = state, opts) when is_list(opts) do
    {run, inline_tools} = Options.build_run(tool_fns, state, opts)

    with {:ok, tagged} <- tag_tool_calls(run.state, tool_calls) do
      {results, meta} =
        tagged
        |> batches(inline_tools, state.config.tool_concurrency == 1)
        |> Enum.flat_map(&Batch.run(&1, run))
        |> Enum.unzip()

      {:ok, Message.tool_results(results), Enum.reject(meta, &is_nil/1)}
    end
  end

  @doc false
  @spec execute_all_for_turn([map()], %{String.t() => Registry.tool()}, State.t(), keyword()) ::
          {:ok, Message.t(), [map()], [Message.t()]}
          | {:deadline_expired, Message.t(), [map()]}
          | {:steering_error, Message.t(), [map()], String.t()}
          | {:halted, String.t()}
  def execute_all_for_turn(tool_calls, tool_fns, %State{} = state, opts) when is_list(opts) do
    {run, inline_tools} = Options.build_run(tool_fns, state, opts)
    poll_steering = Keyword.get(opts, :poll_steering)

    with {:ok, tagged} <- tag_tool_calls(run.state, tool_calls) do
      batches = batches(tagged, inline_tools, state.config.tool_concurrency == 1)
      run_batches(batches, run, poll_steering, [], [])
    end
  end

  defp run_batches([], _run, _poll_steering, results_rev, metas_rev) do
    {:ok, Message.tool_results(Enum.reverse(results_rev)), Enum.reverse(metas_rev), []}
  end

  defp run_batches([batch | rest], run, poll_steering, results_rev, metas_rev) do
    {batch_results, batch_metas} = batch |> Batch.run(run) |> Enum.unzip()
    next_results_rev = Enum.reverse(batch_results, results_rev)
    next_metas_rev = batch_metas |> Enum.reject(&is_nil/1) |> Enum.reverse(metas_rev)

    if is_function(poll_steering, 1) and
         not Cancel.cancelled?(run.cancel_token) and
         not Deadline.expired?(run.run_deadline) do
      steering_state = State.append_tool_calls(run.state, Enum.reverse(next_metas_rev))

      handle_steering_poll(
        poll_steering.(steering_state),
        rest,
        run,
        poll_steering,
        next_results_rev,
        next_metas_rev
      )
    else
      run_batches(rest, run, poll_steering, next_results_rev, next_metas_rev)
    end
  end

  defp handle_steering_poll(outcome, rest, run, poll_steering, next_results_rev, next_metas_rev) do
    cond do
      Cancel.cancelled?(run.cancel_token) ->
        skipped = skip_batches(rest, "Not executed: Cancelled")
        all_results = Enum.reverse(next_results_rev, skipped)
        {:ok, Message.tool_results(all_results), Enum.reverse(next_metas_rev), []}

      Deadline.expired?(run.run_deadline) ->
        skipped = skip_batches(rest, Runner.deadline_skipped_message(run))
        all_results = Enum.reverse(next_results_rev, skipped)
        {:deadline_expired, Message.tool_results(all_results), Enum.reverse(next_metas_rev)}

      true ->
        apply_steering_outcome(
          outcome,
          rest,
          run,
          poll_steering,
          next_results_rev,
          next_metas_rev
        )
    end
  end

  defp apply_steering_outcome(
         {:ok, []},
         rest,
         run,
         poll_steering,
         next_results_rev,
         next_metas_rev
       ) do
    run_batches(rest, run, poll_steering, next_results_rev, next_metas_rev)
  end

  defp apply_steering_outcome(
         {:ok, steering_msgs},
         rest,
         _run,
         _poll_steering,
         next_results_rev,
         next_metas_rev
       ) do
    skipped = skip_batches(rest, "Skipped due to steering message.")
    all_results = Enum.reverse(next_results_rev, skipped)
    {:ok, Message.tool_results(all_results), Enum.reverse(next_metas_rev), steering_msgs}
  end

  defp apply_steering_outcome(
         {:error, reason},
         rest,
         _run,
         _poll_steering,
         next_results_rev,
         next_metas_rev
       ) do
    skipped = skip_batches(rest, "Not executed: #{reason}")
    all_results = Enum.reverse(next_results_rev, skipped)
    {:steering_error, Message.tool_results(all_results), Enum.reverse(next_metas_rev), reason}
  end

  defp skip_batches(batches, message) do
    batches
    |> List.flatten()
    |> Enum.map(&Runner.unexecuted_block(&1, message))
  end

  # Calls run in the order the model made them, so a sequential call sees
  # the effects of every call before it ([read f, edit f] reads first).
  # Consecutive concurrency-safe calls share a parallel batch unless
  # tool_concurrency: 1 is explicitly requested; sequential calls (and all
  # calls under explicit tool_concurrency: 1) run as their own single-call
  # batch so unstarted calls after deadline expiry never emit tool_start.
  defp batches(tagged, _tool_fns, true = _explicit_serial?), do: Enum.map(tagged, &[&1])

  defp batches(tagged, tool_fns, false = _explicit_serial?) do
    tagged
    |> Enum.chunk_by(&concurrent?(&1, tool_fns))
    |> Enum.flat_map(fn [first | _] = batch ->
      if concurrent?(first, tool_fns), do: [batch], else: Enum.map(batch, &[&1])
    end)
  end

  defp concurrent?({:execute, call}, tool_fns) do
    case Map.fetch(tool_fns, call[:name]) do
      {:ok, %Inline{concurrent?: concurrent?}} -> concurrent? != false
      :error -> true
    end
  end

  defp concurrent?({:blocked, _call, _reason}, _tool_fns), do: true

  defp tag_tool_calls(state, calls) do
    result =
      Enum.reduce_while(calls, {:ok, []}, fn call, {:ok, acc} ->
        tag_tool_call(state, call, acc)
      end)

    case result do
      {:ok, tagged} -> {:ok, Enum.reverse(tagged)}
      other -> other
    end
  end

  defp tag_tool_call(state, call, acc) do
    if Cancel.cancelled?(state.config.cancel_token) do
      {:cont, {:ok, [{:execute, call} | acc]}}
    else
      case Middleware.run_before_tool_call(state, call) do
        :ok -> {:cont, {:ok, [{:execute, call} | acc]}}
        :cancelled -> {:cont, {:ok, [{:execute, call} | acc]}}
        {:edit, modified_call} -> {:cont, {:ok, [{:execute, modified_call} | acc]}}
        {:block, reason} -> {:cont, {:ok, [{:blocked, call, reason} | acc]}}
        {:halted, reason} -> {:halt, {:halted, reason}}
      end
    end
  end
end
