defmodule Alloy.Tool.Executor.Runner do
  @moduledoc false
  # Single-call tool lifecycle for Alloy.Tool.Executor: event/telemetry start,
  # input & schema validation, execution & crash sanitization, truncation,
  # :after_tool_call middleware, and result/metadata formatting.

  alias Alloy.Internal.{Deadline, Sanitize}
  alias Alloy.{Message, Middleware}
  alias Alloy.Tool.{Inline, Validation}

  require Logger

  @type tagged_call :: {:execute, map()} | {:blocked, map(), String.t()}
  @type started_call :: %{
          index: non_neg_integer(),
          tag: tagged_call(),
          call: map(),
          start_seq: pos_integer(),
          started_at: integer()
        }
  @type outcome :: {:ok, term(), map() | nil} | {:error, term(), term()}

  @spec start({tagged_call(), non_neg_integer()}, map()) :: started_call()
  def start({tag, index}, run) do
    call = call_from(tag)
    seq = :atomics.add_get(run.seq_ref, 1, 1)

    start_event =
      %{
        id: call[:id],
        name: call[:name],
        input: Map.get(call, :input, %{}),
        event_seq: seq,
        correlation_id: run.corr_id
      }
      |> maybe_put_parent_call_id(run.parent_call_id)

    run.on_event.({:tool_start, start_event})

    telemetry_meta =
      %{
        correlation_id: run.corr_id,
        turn: run.turn,
        tool_id: call[:id],
        tool_name: call[:name]
      }
      |> maybe_put_parent_call_id(run.parent_call_id)

    :telemetry.execute([:alloy, :tool, :start], %{event_seq: seq}, telemetry_meta)

    %{
      index: index,
      tag: tag,
      call: call,
      start_seq: seq,
      started_at: System.monotonic_time(:millisecond)
    }
  end

  # Runs inside the task. Returns {:ok, text, structured_data | nil} or
  # {:error, model_visible_message, diagnostic_message}.
  @spec invoke({:execute, map()}, map()) :: outcome()
  def invoke({:execute, call}, run) do
    with {:ok, tool} <- fetch_tool(run.tool_fns, call[:name]),
         input = Map.get(call, :input, %{}),
         :ok <- check_input(input, tool),
         :ok <- Validation.check(input, call[:name], run.schemas) do
      execute_tool(tool, input, call, run.context)
    end
  end

  @spec finish(started_call(), outcome(), map()) :: {non_neg_integer(), {map(), map()}}
  def finish(started, outcome, run) do
    %{call: call, start_seq: start_seq} = started

    {block, error, structured_data} =
      case outcome do
        {:ok, text, data} ->
          {Message.tool_result_block(call[:id], valid_text(text), false), nil, data}

        {:error, visible, diagnostic} ->
          {Message.tool_result_block(call[:id], valid_text(visible), true),
           valid_text(diagnostic || visible), nil}
      end

    original = %{
      content: block.content,
      data: structured_data,
      is_error: Map.get(block, :is_error, false)
    }

    result = Middleware.run_after_tool_call(run.state, call, original)

    block = %{block | content: bounded_result(result.content, original.content, call, run)}

    meta =
      %{
        id: call[:id],
        name: call[:name],
        input: Map.get(call, :input, %{}),
        duration_ms: max(System.monotonic_time(:millisecond) - started.started_at, 0),
        error: result_error(error, original, result)
      }
      |> maybe_put_parent_call_id(run.parent_call_id)

    end_seq = emit_end(meta, start_seq, run)

    meta =
      meta
      |> Map.merge(%{
        correlation_id: run.corr_id,
        start_event_seq: start_seq,
        end_event_seq: end_seq
      })
      |> maybe_put_structured_data(result.data)

    {started.index, {block, meta}}
  end

  @spec emit_update(term(), term(), pos_integer(), String.t(), map()) :: :ok
  def emit_update(call_id, name, start_seq, chunk, run) do
    seq = :atomics.add_get(run.seq_ref, 1, 1)

    event =
      %{
        id: call_id,
        name: name,
        chunk: valid_text(chunk),
        start_event_seq: start_seq,
        event_seq: seq,
        correlation_id: run.corr_id
      }
      |> maybe_put_parent_call_id(run.parent_call_id)

    run.on_event.({:tool_update, event})
    :ok
  end

  @spec unexecuted_block(tagged_call(), String.t()) :: map()
  def unexecuted_block({:blocked, call, reason}, _message),
    do: Message.tool_result_block(call[:id], "Blocked: #{reason}", true)

  def unexecuted_block({:execute, call}, message),
    do: Message.tool_result_block(call[:id], message, true)

  @spec deadline_skipped_message(map()) :: String.t()
  def deadline_skipped_message(%{outer_deadline_governs?: true} = run) do
    case run.state.config.timeout_ms do
      timeout_ms when is_integer(timeout_ms) ->
        "Not executed: Agent run timed out after #{timeout_ms}ms"

      _infinity ->
        "Not executed: Agent run deadline was reached"
    end
  end

  def deadline_skipped_message(_run) do
    "Not executed: Agent run deadline was reached"
  end

  @spec deadline_skipped_outcome(map()) :: {:error, String.t(), nil}
  def deadline_skipped_outcome(run) do
    {:error, deadline_skipped_message(run), nil}
  end

  @spec worker_exit_outcome(map(), term(), map(), boolean()) :: {:error, String.t(), nil}
  def worker_exit_outcome(call, {:worker_crash, :exit, reason, _trace}, run, capped?) do
    exit_outcome(call, reason, run, capped?)
  end

  def worker_exit_outcome(call, {:worker_crash, :throw, value, _trace}, run, capped?) do
    exit_outcome(call, {:nocatch, value}, run, capped?)
  end

  def worker_exit_outcome(call, {:worker_crash, :error, exception, _trace}, run, capped?) do
    exit_outcome(call, exception, run, capped?)
  end

  def worker_exit_outcome(call, reason, run, capped?) do
    exit_outcome(call, reason, run, capped?)
  end

  @spec exit_outcome(map(), term(), map(), boolean()) :: {:error, String.t(), nil}
  def exit_outcome(call, :timeout, run, true = _deadline_capped?) do
    run_deadline_timeout_outcome(call, run)
  end

  def exit_outcome(call, :timeout, run, false = _deadline_capped?) do
    if Deadline.expired?(run.run_deadline) do
      run_deadline_timeout_outcome(call, run)
    else
      {:error,
       "Tool #{call[:name]} timed out after #{run.timeout}ms. " <>
         "Try a smaller input or raise :tool_timeout.", nil}
    end
  end

  def exit_outcome(call, reason, _run, _deadline_capped?) do
    {:error,
     "Tool #{call[:name]} crashed during execution: #{Sanitize.exit_summary(reason)}. " <>
       "Check the input and try again.", nil}
  end

  defp fetch_tool(tool_fns, name) do
    case Map.fetch(tool_fns, name) do
      {:ok, %Inline{} = tool} -> {:ok, tool}
      :error -> {:error, "Unknown tool: #{name}", nil}
    end
  end

  # Only the shape every tool's execute/2 relies on: an object holding the
  # schema's required keys. Types are not checked or coerced; third-party
  # schemas are too loose for that to be safe.
  defp check_input(input, %Inline{name: name, input_schema: schema}) when is_map(input) do
    present = MapSet.new(Map.keys(input), &to_string/1)

    case Enum.reject(required_keys(schema), &(&1 in present)) do
      [] ->
        :ok

      missing ->
        {:error,
         "Missing required parameter(s) for #{name}: #{Enum.join(missing, ", ")}. " <>
           "Call the tool again with every required parameter.", nil}
    end
  end

  defp check_input(input, %Inline{name: name}) do
    {:error, "Input for #{name} must be a JSON object, got: #{Sanitize.inspect_bounded(input)}",
     nil}
  end

  defp required_keys(schema) do
    case Map.get(schema, :required, Map.get(schema, "required")) do
      keys when is_list(keys) -> Enum.map(keys, &to_string/1)
      _none -> []
    end
  end

  defp execute_tool(%Inline{execute: execute} = tool, input, call, context) do
    case execute.(input, context) do
      {:ok, text, data} when is_map(data) -> {:ok, maybe_truncate(text, tool), data}
      {:ok, text} -> {:ok, maybe_truncate(text, tool), nil}
      {:error, reason} -> {:error, reason, nil}
    end
  rescue
    e ->
      stacktrace = Sanitize.stacktrace(__STACKTRACE__)
      summary = Sanitize.exception_summary(e, 500)
      formatted_trace = Exception.format_stacktrace(stacktrace)

      diagnostic_header = "** #{Sanitize.exception_header(e, 500)}"

      Logger.error("Tool #{call[:name]} crashed: #{summary}\n#{formatted_trace}")

      {:error, tool_crash_message(call[:name], summary, stacktrace),
       "#{diagnostic_header}\n#{formatted_trace}"}
  end

  defp run_deadline_timeout_outcome(call, %{outer_deadline_governs?: true} = run) do
    detail =
      case run.state.config.timeout_ms do
        timeout_ms when is_integer(timeout_ms) -> " (#{timeout_ms}ms)"
        _infinity -> ""
      end

    {:error, "Tool #{call[:name]} timed out because the run deadline#{detail} was reached.", nil}
  end

  defp run_deadline_timeout_outcome(call, _run) do
    {:error, "Tool #{call[:name]} timed out because the run deadline was reached.", nil}
  end

  defp result_error(nil, _original, _result), do: nil
  defp result_error(error, result, result), do: error
  defp result_error(_error, _original, result), do: result.content

  defp bounded_result(content, content, _call, _run), do: content

  defp bounded_result(content, _original, call, run) do
    case Map.fetch(run.tool_fns, call[:name]) do
      {:ok, %Inline{} = tool} -> maybe_truncate(valid_text(content), tool)
      :error -> valid_text(content)
    end
  end

  # Tool output is sent back to the provider as JSON on every later turn.
  # One invalid byte (a binary file, `cat` of a latin-1 log) would make
  # every request of the session fail to encode, so it is replaced here.
  defp valid_text(text) when is_binary(text), do: String.replace_invalid(text)
  defp valid_text(other), do: other

  defp emit_end(meta, start_seq, run) do
    seq = :atomics.add_get(run.seq_ref, 1, 1)

    event =
      Map.merge(meta, %{event_seq: seq, correlation_id: run.corr_id, start_event_seq: start_seq})

    run.on_event.({:tool_end, event})

    telemetry_meta =
      %{
        correlation_id: run.corr_id,
        turn: run.turn,
        tool_id: meta.id,
        tool_name: meta.name,
        error: meta.error,
        start_event_seq: start_seq
      }
      |> maybe_put_parent_call_id(run.parent_call_id)

    :telemetry.execute(
      [:alloy, :tool, :stop],
      %{event_seq: seq, duration_ms: meta.duration_ms},
      telemetry_meta
    )

    seq
  end

  defp call_from({:execute, c}), do: c
  defp call_from({:blocked, c, _}), do: c

  defp tool_crash_message(tool_name, summary, stacktrace) do
    "Tool #{tool_name} crashed: #{summary} " <>
      "(#{format_top_stack_frame(stacktrace)}). Check the input and try again."
  end

  defp format_top_stack_frame([{module, function, arity, info} | _]) when is_integer(arity) do
    file = info |> Keyword.get(:file, "unknown") |> to_string() |> Path.basename()
    line = Keyword.get(info, :line, "?")

    "#{inspect(module)}.#{function}/#{arity} at #{file}:#{line}"
  end

  defp format_top_stack_frame([{fun, arity, info} | _]) when is_integer(arity) do
    file = info |> Keyword.get(:file, "unknown") |> to_string() |> Path.basename()
    line = Keyword.get(info, :line, "?")

    "#{inspect(fun)}/#{arity} at #{file}:#{line}"
  end

  defp format_top_stack_frame(_stacktrace), do: "unknown location"

  defp maybe_put_structured_data(meta, nil), do: meta
  defp maybe_put_structured_data(meta, data), do: Map.put(meta, :structured_data, data)

  defp maybe_put_parent_call_id(map, nil), do: map

  defp maybe_put_parent_call_id(map, parent_call_id),
    do: Map.put(map, :parent_call_id, parent_call_id)

  defp maybe_truncate(text, %Inline{max_result_chars: max_result_chars}) when is_binary(text) do
    case max_result_chars do
      max when is_integer(max) and max > 0 ->
        len = String.length(text)

        if len > max do
          head = div(max * 4, 5)
          tail = max - head

          String.slice(text, 0, head) <>
            "\n\n[truncated " <>
            Integer.to_string(len) <>
            " -> " <>
            Integer.to_string(max) <>
            " chars]\n\n" <>
            String.slice(text, -tail, tail)
        else
          text
        end

      _unlimited_or_nil ->
        text
    end
  end

  defp maybe_truncate(text, _tool), do: text
end
