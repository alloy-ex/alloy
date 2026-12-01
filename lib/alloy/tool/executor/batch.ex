defmodule Alloy.Tool.Executor.Batch do
  @moduledoc false
  # Bounded concurrent batch scheduler for Alloy.Tool.Executor.
  #
  # Runs each tool call inside an `OwnedWorker` that enforces per-tool and run
  # deadlines, monitors the caller, and marshals incremental `:tool_update`
  # chunks back to the caller process via a per-call `Process.alias/0` with
  # bounded in-flight credits.

  alias Alloy.Cancel
  alias Alloy.Internal.Deadline
  alias Alloy.OwnedWorker
  alias Alloy.Tool.Executor.Runner

  require Logger

  @max_inflight_tool_updates 256
  @cancel_poll_ms 25

  defguardp is_worker_reply(reply)
            when reply in [:timeout, :cancelled] or
                   (is_tuple(reply) and tuple_size(reply) == 2 and
                      elem(reply, 0) in [:ok, :worker_exit])

  # Every tool runs in an unlinked, supervised task: a tool that raises,
  # exits or throws, or overruns :tool_timeout, becomes an error result
  # instead of taking down the agent process that called the executor. If
  # that process is killed (a cancelled turn), the tasks are killed too.
  #
  # tool_start is emitted here, before the tasks in a batch exist, and tool_end
  # after each finishes, so on_event always runs in the caller process and every
  # tool_start pairs with a tool_end even on timeout. Sequential calls (and all
  # calls when tool_concurrency: 1) are singleton batches, so expired calls emit
  # no events and are omitted from tool_calls. Inside an already-dispatched
  # parallel batch (tool_concurrency > 1), a queued call dequeued after expiry
  # skips tool execution and emits its matching error tool_end. Parallelism uses
  # the configured cap, defaulting to schedulers_online; a queued call's duration
  # includes its wait.
  @spec run([Runner.tagged_call()], map()) :: [{map(), map() | nil}]
  def run(batch, run) do
    cond do
      Cancel.cancelled?(run.cancel_token) ->
        Enum.map(batch, &{Runner.unexecuted_block(&1, "Not executed: Cancelled"), nil})

      Deadline.expired?(run.run_deadline) ->
        msg = Runner.deadline_skipped_message(run)
        Enum.map(batch, &{Runner.unexecuted_block(&1, msg), nil})

      true ->
        started = batch |> Enum.with_index() |> Enum.map(&Runner.start(&1, run))
        execute_batch_tasks(started, batch, run)
    end
  end

  # Each tool runs inside an `OwnedWorker` that independently enforces the
  # tool's deadline (`min(now + tool_timeout, run_deadline)`), monitors the
  # caller, and kills the worker immediately on expiry, caller death, or cancel
  # even if the caller is busy inside a slow `:on_event` callback.
  #
  # Incremental `:tool_update` messages are gated on subscriber presence and
  # routed through a per-call process alias (`Process.alias/0`) with a bounded
  # in-flight credit counter. The alias is unaliased the instant the call
  # completes, times out, or aborts so surviving child processes cannot keep
  # replenishing the caller's mailbox during draining or after `:tool_end`.
  defp execute_batch_tasks(started, batch, run) do
    ctx = %{
      run: run,
      max_concurrency: min(length(batch), run.concurrency)
    }

    results = await_batch(%{}, %{}, started, [], ctx)

    results
    |> Enum.sort_by(fn {index, _pair} -> index end)
    |> Enum.map(fn {_index, pair} -> pair end)
  end

  defp await_batch(running, _aliases, [], done, _ctx) when map_size(running) == 0, do: done

  defp await_batch(running, aliases, pending, done, ctx)
       when map_size(running) < ctx.max_concurrency and pending != [] do
    {running, aliases, pending, done} = fill_slots(running, aliases, pending, done, ctx)
    await_batch(running, aliases, pending, done, ctx)
  end

  defp await_batch(running, aliases, pending, done, ctx) do
    # Prioritize terminal worker messages ahead of queued :alloy_tool_update
    # messages so a burst of updates with a slow :on_event callback cannot delay
    # timeout, cancellation, or completion handling.
    receive do
      {ref, reply} when is_map_key(running, ref) and is_worker_reply(reply) ->
        complete_worker(ref, reply, running, aliases, pending, done, ctx)

      {:DOWN, ref, :process, _pid, reason} when is_map_key(running, ref) ->
        complete_worker(ref, {:down, reason}, running, aliases, pending, done, ctx)
    after
      0 ->
        await_batch_blocking(running, aliases, pending, done, ctx)
    end
  end

  defp await_batch_blocking(running, aliases, pending, done, ctx) do
    if Cancel.cancelled?(ctx.run.cancel_token) do
      abort_batch_cancelled(running, pending, done, ctx)
    else
      wait_ms = if ctx.run.cancel_token, do: @cancel_poll_ms, else: :infinity

      receive do
        {ref, reply} when is_map_key(running, ref) and is_worker_reply(reply) ->
          complete_worker(ref, reply, running, aliases, pending, done, ctx)

        {:DOWN, ref, :process, _pid, reason} when is_map_key(running, ref) ->
          complete_worker(ref, {:down, reason}, running, aliases, pending, done, ctx)

        {:alloy_tool_update, call_alias, call_id, name, start_seq, chunk}
        when is_map_key(aliases, call_alias) ->
          handle_tool_update(
            {call_alias, call_id, name, start_seq, chunk},
            running,
            aliases,
            pending,
            done,
            ctx
          )
      after
        wait_ms ->
          if Cancel.cancelled?(ctx.run.cancel_token),
            do: abort_batch_cancelled(running, pending, done, ctx),
            else: await_batch(running, aliases, pending, done, ctx)
      end
    end
  end

  defp abort_batch_cancelled(running, pending, done, ctx) do
    # Kill every running worker and flush all aliases/replies before invoking
    # :after_tool_call / :on_event so a throwing callback cannot leak siblings.
    stopped =
      running
      |> Enum.map(fn {ref, entry} ->
        if entry.update_alias, do: Process.unalias(entry.update_alias)
        OwnedWorker.cancel(entry.owner)
        Process.demonitor(ref, [:flush])
        flush_worker_reply(ref)
        flush_alias_updates(entry.update_alias)
        entry
      end)
      |> Enum.sort_by(& &1.started.index)

    done_after_running =
      Enum.reduce(stopped, done, fn entry, acc ->
        outcome = {:error, "Tool #{entry.started.call[:name]} was cancelled.", nil}
        [Runner.finish(entry.started, outcome, ctx.run) | acc]
      end)

    Enum.reduce(pending, done_after_running, fn started, acc ->
      outcome =
        case started.tag do
          {:blocked, _call, reason} -> {:error, "Blocked: #{reason}", nil}
          {:execute, _call} -> {:error, "Not executed: Cancelled", nil}
        end

      [Runner.finish(started, outcome, ctx.run) | acc]
    end)
  end

  defp flush_worker_reply(ref) do
    receive do
      {^ref, _reply} -> flush_worker_reply(ref)
    after
      0 -> :ok
    end
  end

  defp handle_tool_update(
         {call_alias, call_id, name, start_seq, chunk},
         running,
         aliases,
         pending,
         done,
         ctx
       ) do
    ref = Map.fetch!(aliases, call_alias)
    %{inflight: inflight, deadline: call_deadline} = Map.fetch!(running, ref)
    :atomics.sub(inflight, 1, 1)

    _ =
      unless Cancel.cancelled?(ctx.run.cancel_token) or
               Deadline.expired?(ctx.run.run_deadline) or
               Deadline.expired?(call_deadline) do
        run_or_cleanup(running, fn ->
          Runner.emit_update(call_id, name, start_seq, chunk, ctx.run)
        end)
      end

    await_batch(running, aliases, pending, done, ctx)
  end

  defp complete_worker(ref, signal, running, aliases, pending, done, ctx) do
    {entry, next_running} = Map.pop!(running, ref)
    next_aliases = deactivate_update_alias(aliases, entry.update_alias)
    maybe_demonitor(ref, signal)
    {outcome, emit_queued?} = worker_outcome(signal, entry, ctx.run)
    done_entry = finish_or_cleanup(entry, outcome, emit_queued?, ctx.run, next_running)
    await_batch(next_running, next_aliases, pending, [done_entry | done], ctx)
  end

  defp maybe_demonitor(_ref, {:down, _reason}), do: :ok

  defp maybe_demonitor(ref, _signal) do
    Process.demonitor(ref, [:flush])
    :ok
  end

  defp worker_outcome({:ok, outcome}, _entry, _run), do: {outcome, true}

  defp worker_outcome(:timeout, entry, run),
    do: {Runner.exit_outcome(entry.started.call, :timeout, run, entry.deadline_capped?), false}

  defp worker_outcome(:cancelled, entry, _run),
    do: {{:error, "Tool #{entry.started.call[:name]} was cancelled.", nil}, false}

  defp worker_outcome({:worker_exit, reason}, entry, run),
    do:
      {Runner.worker_exit_outcome(entry.started.call, reason, run, entry.deadline_capped?), false}

  defp worker_outcome({:down, reason}, entry, run),
    do: {Runner.exit_outcome(entry.started.call, reason, run, entry.deadline_capped?), false}

  defp finish_or_cleanup(entry, outcome, emit_queued?, run, remaining_running) do
    run_or_cleanup(remaining_running, fn ->
      if emit_queued? do
        drain_call_updates(entry.update_alias, entry.started.start_seq, run)
      else
        flush_alias_updates(entry.update_alias)
      end

      Runner.finish(entry.started, outcome, run)
    end)
  after
    flush_alias_updates(entry.update_alias)
  end

  defp run_or_cleanup(running, fun) do
    fun.()
  catch
    kind, reason ->
      cleanup_running(running)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp cleanup_running(running) do
    Enum.each(running, fn {_ref, %{owner: owner, update_alias: call_alias}} ->
      if call_alias, do: Process.unalias(call_alias)
      OwnedWorker.cancel(owner)
      flush_alias_updates(call_alias)
    end)
  end

  defp deactivate_update_alias(aliases, nil), do: aliases

  defp deactivate_update_alias(aliases, call_alias) do
    Process.unalias(call_alias)
    Map.delete(aliases, call_alias)
  end

  defp fill_slots(running, aliases, [], done, _ctx), do: {running, aliases, [], done}

  defp fill_slots(running, aliases, pending, done, ctx)
       when map_size(running) >= ctx.max_concurrency,
       do: {running, aliases, pending, done}

  defp fill_slots(
         running,
         aliases,
         [%{tag: {:blocked, _call, reason}} = started | rest],
         done,
         ctx
       ) do
    entry =
      run_or_cleanup(running, fn ->
        Runner.finish(started, {:error, "Blocked: #{reason}", nil}, ctx.run)
      end)

    fill_slots(running, aliases, rest, [entry | done], ctx)
  end

  defp fill_slots(running, aliases, [started | rest], done, ctx) do
    if Cancel.cancelled?(ctx.run.cancel_token) do
      entry =
        run_or_cleanup(running, fn ->
          Runner.finish(started, {:error, "Not executed: Cancelled", nil}, ctx.run)
        end)

      fill_slots(running, aliases, rest, [entry | done], ctx)
    else
      fill_slot_with_budget(running, aliases, started, rest, done, ctx)
    end
  end

  defp fill_slot_with_budget(running, aliases, started, rest, done, ctx) do
    case task_deadline(ctx.run) do
      :expired ->
        entry =
          run_or_cleanup(running, fn ->
            Runner.finish(started, Runner.deadline_skipped_outcome(ctx.run), ctx.run)
          end)

        fill_slots(running, aliases, rest, [entry | done], ctx)

      {deadline, deadline_capped?} ->
        {call_run, call_alias, inflight} = maybe_attach_tool_updates(ctx.run, started)

        owner =
          try do
            OwnedWorker.start(deadline, fn -> Runner.invoke(started.tag, call_run) end,
              cancel_token: ctx.run.cancel_token
            )
          catch
            kind, reason ->
              if call_alias, do: Process.unalias(call_alias)
              cleanup_running(running)
              :erlang.raise(kind, reason, __STACKTRACE__)
          end

        entry = %{
          owner: owner,
          started: started,
          deadline: deadline,
          deadline_capped?: deadline_capped?,
          update_alias: call_alias,
          inflight: inflight
        }

        next_aliases = if call_alias, do: Map.put(aliases, call_alias, owner.ref), else: aliases
        fill_slots(Map.put(running, owner.ref, entry), next_aliases, rest, done, ctx)
    end
  end

  defp task_deadline(%{run_deadline: nil, timeout: timeout}) do
    {System.monotonic_time(:millisecond) + timeout, false}
  end

  defp task_deadline(%{run_deadline: run_deadline, timeout: timeout}) do
    now = System.monotonic_time(:millisecond)

    if run_deadline <= now do
      :expired
    else
      tool_deadline = now + timeout
      {min(tool_deadline, run_deadline), run_deadline < tool_deadline}
    end
  end

  defp maybe_attach_tool_updates(%{emit_tool_updates?: false} = run, _started) do
    {run, nil, nil}
  end

  defp maybe_attach_tool_updates(run, started) do
    call_alias = Process.alias()
    # Slot 1: in-flight updates, Slot 2: drop warning logged?
    inflight = :atomics.new(2, signed: false)
    call_id = started.call[:id]
    call_name = started.call[:name]
    start_seq = started.start_seq

    on_update = fn
      chunk when is_binary(chunk) and byte_size(chunk) > 0 ->
        dispatch_tool_update(inflight, call_alias, call_id, call_name, start_seq, chunk)

      _other ->
        :ok
    end

    {%{run | context: Map.put(run.context, :on_tool_update, on_update)}, call_alias, inflight}
  end

  defp dispatch_tool_update(inflight, call_alias, call_id, call_name, start_seq, chunk) do
    if :atomics.add_get(inflight, 1, 1) <= @max_inflight_tool_updates do
      send(call_alias, {:alloy_tool_update, call_alias, call_id, call_name, start_seq, chunk})
    else
      :atomics.sub(inflight, 1, 1)
      maybe_log_dropped_tool_update(inflight, call_name, call_id)
    end

    :ok
  end

  defp maybe_log_dropped_tool_update(inflight, call_name, call_id) do
    if :atomics.compare_exchange(inflight, 2, 0, 1) == :ok do
      Logger.warning(
        "[Alloy.Tool.Executor] Tool #{call_name} (#{call_id}) dropped :tool_update chunks " <>
          "after reaching #{@max_inflight_tool_updates} in-flight updates; " <>
          "further drops for this call suppressed."
      )
    end
  end

  defp drain_call_updates(nil, _start_seq, _run), do: :ok

  defp drain_call_updates(call_alias, start_seq, run) do
    if Cancel.cancelled?(run.cancel_token) or Deadline.expired?(run.run_deadline) do
      flush_alias_updates(call_alias)
    else
      receive do
        {:alloy_tool_update, ^call_alias, call_id, name, ^start_seq, chunk} ->
          Runner.emit_update(call_id, name, start_seq, chunk, run)
          drain_call_updates(call_alias, start_seq, run)
      after
        0 -> :ok
      end
    end
  end

  defp flush_alias_updates(nil), do: :ok

  defp flush_alias_updates(call_alias) do
    receive do
      {:alloy_tool_update, ^call_alias, _id, _name, _seq, _chunk} ->
        flush_alias_updates(call_alias)
    after
      0 -> :ok
    end
  end
end
