defmodule Alloy.Agent.Turn.Telemetry do
  @moduledoc false
  # Telemetry spans and recovery events emitted by Alloy.Agent.Turn.
  #
  # :telemetry.span/3 accepts extra stop measurements only from telemetry 1.3,
  # and the run stop event has always carried :duration_ms, so both run and
  # turn spans are emitted with the same start/stop/exception shape and
  # argument-stripped stacktraces.

  alias Alloy.Agent.State
  alias Alloy.Internal.Sanitize

  @type step :: {:continue, State.t()} | {:halt, State.t()}

  @spec run_span(String.t() | nil, (-> State.t())) :: State.t()
  def run_span(model, fun) do
    started = System.monotonic_time(:millisecond)
    duration_ms = fn -> %{duration_ms: System.monotonic_time(:millisecond) - started} end

    %State{} =
      emit_span(
        [:alloy, :run],
        %{system_time: System.system_time()},
        %{model: model},
        duration_ms,
        fn final_state -> %{status: final_state.status, turns: final_state.turn} end,
        fun
      )
  end

  @spec turn_span(pos_integer(), (-> step())) :: step()
  def turn_span(turn, fun) do
    start_mono = System.monotonic_time()

    native_duration = fn ->
      stop_mono = System.monotonic_time()
      %{duration: stop_mono - start_mono, monotonic_time: stop_mono}
    end

    emit_span(
      [:alloy, :turn],
      %{monotonic_time: start_mono, system_time: System.system_time()},
      %{turn: turn},
      native_duration,
      fn step -> %{status: step_status(step)} end,
      fun
    )
  end

  @spec overflow_event(State.t(), boolean()) :: :ok
  def overflow_event(%State{turn: turn}, retry?) do
    :telemetry.execute(
      [:alloy, :turn, :prompt_too_long_recovery],
      %{},
      %{turn: turn + 1, retry: retry?}
    )
  end

  @spec step_status(step()) :: State.status()
  def step_status({:continue, %State{}}), do: :running
  def step_status({:halt, %State{status: status}}), do: status

  defp emit_span(prefix, start_measurements, base_meta, end_measurements_fn, stop_meta_fn, fun) do
    span_ctx = make_ref()
    base_meta = Map.put(base_meta, :telemetry_span_context, span_ctx)

    :telemetry.execute(prefix ++ [:start], start_measurements, base_meta)

    try do
      result = fun.()

      :telemetry.execute(
        prefix ++ [:stop],
        end_measurements_fn.(),
        Map.merge(base_meta, stop_meta_fn.(result))
      )

      result
    catch
      kind, reason ->
        exception_meta =
          Map.merge(base_meta, %{
            kind: kind,
            reason: reason,
            stacktrace: Sanitize.stacktrace(__STACKTRACE__)
          })

        :telemetry.execute(prefix ++ [:exception], end_measurements_fn.(), exception_meta)
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end
end
