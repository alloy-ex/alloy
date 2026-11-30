defmodule Alloy.Context.Compactor do
  @moduledoc """
  Summary-based context compaction.

  When the conversation approaches the configured reserve threshold, Alloy
  preserves the first message, keeps a recent verbatim token window, and
  replaces older context with a structured handoff summary. If summary
  generation fails, Alloy falls back to deterministic truncation.

  Compaction never splits a tool round: a kept tool result always keeps the
  assistant tool call before it, and truncation keeps the turn in progress
  whole. Because compaction edits earlier history, it removes every
  `thinking` and `redacted_thinking` block it keeps, including the turn in
  progress: signed thinking is bound to the history it was produced after.
  Under manual thinking (`"type" => "enabled"` in `:extra_body`), which
  requires the turn in progress to start with thinking and whose models do
  not check history, that turn keeps its thinking. If the compacted request
  is still over budget, the largest retained tool results are shortened,
  keeping their beginning and a `[tool result truncated: ...]` marker.

  Compaction options live under `compaction:`:

    * `:clear_tool_results` - clear old bulky tool-result content before
      summary generation (default `true`)
    * `:keep_recent_tool_results` - newest tool results to preserve verbatim
      when clearing (default `3`)
    * `:summary_system_prompt` - system prompt used for summary generation
    * `:summary_prompt` - user prompt instructions appended after the
      serialized conversation
  """

  @behaviour Alloy.Middleware

  alias Alloy.Agent.State
  alias Alloy.Cancel
  alias Alloy.Context.Compactor.{Estimator, Summary, Trim}
  alias Alloy.Internal.Sanitize
  alias Alloy.{Message, Middleware}
  alias Alloy.Provider.Error

  require Logger

  @doc false
  @spec default_summary_system_prompt() :: String.t()
  def default_summary_system_prompt, do: Summary.default_system_prompt()

  @doc false
  @spec default_summary_prompt() :: String.t()
  def default_summary_prompt, do: Summary.default_prompt()

  @doc """
  Prefix used for synthetic handoff summary messages inserted by the compactor.
  """
  @spec summary_prefix() :: String.t()
  def summary_prefix, do: Summary.prefix()

  @doc """
  Compaction as middleware.

  On `:before_completion` it compacts when the history nears the budget;
  on `:on_context_overflow` (the provider rejected the request as too long)
  it compacts regardless of the estimate. Either way, when the messages
  changed it emits `[:alloy, :compaction, :done]` and runs the
  `:after_compaction` hook. Every other hook returns the state unchanged.
  """
  @impl Middleware
  @spec call(Middleware.hook(), State.t()) :: State.t() | {:halt, String.t(), State.t()}
  def call(:before_completion, %State{} = state) do
    case maybe_compact(state) do
      {:unchanged, unchanged} ->
        unchanged

      {:compacted, %State{messages: messages} = compacted} when messages == state.messages ->
        compacted

      {:compacted, compacted} ->
        after_compaction(state, compacted)
    end
  end

  def call(:on_context_overflow, %State{} = state) do
    case force_compact(state) do
      %State{messages: messages} = compacted when messages == state.messages -> compacted
      compacted -> after_compaction(state, compacted)
    end
  end

  def call(_hook, state), do: state

  @doc """
  Forces compaction regardless of reserve budget.
  Used when the provider rejects the prompt as too long.

  The token estimate is not trusted here, because the provider has just
  rejected a prompt the estimate allowed: clearing old tool results is
  always followed by summarization (or truncation).

  Accepts the same options as `maybe_compact/2`.
  """
  @spec force_compact(State.t(), keyword()) :: State.t()
  def force_compact(%State{} = state, opts \\ []) do
    original = State.messages(state)

    if Cancel.cancelled?(state.config.cancel_token) do
      cancel_compaction_state(state, original, nil)
    else
      {_fits_estimate, messages} = maybe_clear_tool_results(original, state, opts)

      case summarize_or_fallback(state, messages, opts) do
        {:cancelled, next_state, err} ->
          cancel_compaction_state(next_state, original, err)

        {:ok, next_state, compacted} ->
          finalize_or_cancel(next_state, compacted, original,
            force_shrink?: compacted == original
          )
      end
    end
  end

  @doc """
  Compacts state messages when the estimated prompt exceeds
  `max_tokens - reserve_tokens`.

  The estimate counts the system prompt, the tool definitions and every
  message at roughly four bytes per token.

  The summary is requested through `Alloy.Provider.Retry` (retries,
  backoff and fallback providers), and its token usage is added to
  `state.usage`.

  ## Options

    * `:turn` - turn number reported in compaction telemetry
      (default: `state.turn + 1`)
    * `:deadline` - monotonic time in milliseconds by which the summary
      request must finish (default: `state.deadline`, or now plus
      `config.timeout_ms` when that is unset)

  Returns `{:compacted, state}` when compaction occurred, or
  `{:unchanged, state}` when already within budget.
  """
  @spec maybe_compact(State.t(), keyword()) :: {:compacted | :unchanged, State.t()}
  def maybe_compact(%State{} = state, opts \\ []) do
    messages = State.messages(state)

    cond do
      Cancel.cancelled?(state.config.cancel_token) ->
        {:unchanged, cancel_compaction_state(state, messages, nil)}

      Estimator.within_reserve?(messages, state) ->
        {:unchanged, state}

      true ->
        finish_maybe_compact(compact_messages_in_state(state, messages, opts), messages)
    end
  end

  @doc """
  Compacts messages, preserving the first message and the most recent N messages.

  This helper intentionally stays deterministic and provider-free so it can serve
  as the fallback truncation strategy.

  The preserved window never starts with a tool result: it is extended back to
  the assistant message that made the call, so it may hold more than N messages.

  ## Options
    * `:keep_recent` - minimum number of recent messages to preserve (default 10)
  """
  @spec compact_messages([Message.t()], keyword()) :: [Message.t()]
  defdelegate compact_messages(messages, opts \\ []), to: Trim

  defp finish_maybe_compact(%State{status: :cancelled} = compacted, _messages),
    do: {:unchanged, compacted}

  defp finish_maybe_compact(compacted, messages) do
    if Cancel.cancelled?(compacted.config.cancel_token) do
      {:unchanged, cancel_compaction_state(compacted, messages, nil)}
    else
      {:compacted, compacted}
    end
  end

  defp after_compaction(%State{} = before, %State{} = compacted) do
    :telemetry.execute(
      [:alloy, :compaction, :done],
      %{messages_before: length(before.messages), messages_after: length(compacted.messages)},
      %{turn: before.turn + 1}
    )

    # A halt in :after_compaction still keeps the compaction and the usage
    # of its summary request, so it is passed on with that state.
    case Middleware.run_hook(:after_compaction, compacted) do
      {:halted, reason, halted} -> {:halt, reason, halted}
      %State{} = state -> state
    end
  end

  defp compact_messages_in_state(%State{} = state, messages, opts) do
    original = messages

    case maybe_clear_tool_results(messages, state, opts) do
      {:done, cleared_messages} ->
        finalize_or_cancel(state, cleared_messages, original)

      {:continue, cleared_or_orig} ->
        case summarize_or_fallback(state, cleared_or_orig, opts) do
          {:cancelled, next_state, err} -> cancel_compaction_state(next_state, original, err)
          {:ok, next_state, compacted} -> finalize_or_cancel(next_state, compacted, original)
        end
    end
  end

  defp finalize_or_cancel(state, compacted, original, opts \\ []) do
    if Cancel.cancelled?(state.config.cancel_token) do
      cancel_compaction_state(state, original, nil)
    else
      finalized = finalize(state, compacted, opts)

      if Cancel.cancelled?(finalized.config.cancel_token),
        do: cancel_compaction_state(finalized, original, nil),
        else: finalized
    end
  end

  defp cancel_compaction_state(state, original, err) do
    %{State.put_provider_error(state, err) | messages: original}
    |> State.cancel()
  end

  # Every compaction path edits earlier history, so signed thinking kept
  # after the edit no longer matches the history it was produced after, and
  # Claude Fable 5.1, Opus 5.5, Sonnet 5.5 and Haiku 5.5 reject it for
  # accounts created on or after 2026-08-31. That includes the turn in
  # progress. Removing all of it is a documented valid change, and those
  # models think adaptively, which does not require the turn in progress to
  # start with thinking. Manual thinking ("enabled" with a budget) does
  # require it, and the models that accept manual thinking do not check the
  # history, so there the turn in progress keeps its thinking. See
  # https://platform.claude.com/docs/en/build-with-claude/preserved-thinking
  defp finalize(%State{} = state, messages, opts) do
    force_shrink? = Keyword.get(opts, :force_shrink?, false)

    messages =
      messages
      |> Trim.strip_thinking(Trim.manual_thinking?(state))
      |> Trim.fit_tool_results(state, force_shrink?)

    %{state | messages: messages}
  end

  defp maybe_clear_tool_results(
         messages,
         %State{
           turn: turn,
           config: %{
             compaction:
               %{
                 clear_tool_results: true,
                 keep_recent_tokens: keep_recent_tokens
               } = compaction
           }
         } = state,
         opts
       ) do
    keep_recent_tool_results = Map.get(compaction, :keep_recent_tool_results, 3)
    telemetry_turn = Keyword.get(opts, :turn, turn + 1)

    {cleared_messages, cleared} =
      Trim.clear_tool_results(messages,
        keep_recent_tokens: keep_recent_tokens,
        keep_recent_tool_results: keep_recent_tool_results
      )

    if cleared.results_cleared > 0 do
      :telemetry.execute([:alloy, :compaction, :cleared], cleared, %{turn: telemetry_turn})

      if Estimator.within_reserve?(cleared_messages, state),
        do: {:done, cleared_messages},
        else: {:continue, cleared_messages}
    else
      {:continue, messages}
    end
  end

  defp maybe_clear_tool_results(messages, _state, _opts), do: {:continue, messages}

  defp summarize_or_fallback(%State{} = state, messages, opts) do
    keep_recent_tokens = state.config.compaction.keep_recent_tokens

    if Cancel.cancelled?(state.config.cancel_token) do
      {:cancelled, state, nil}
    else
      do_summarize_or_fallback(state, messages, keep_recent_tokens, opts)
    end
  end

  defp do_summarize_or_fallback(state, messages, keep_recent_tokens, opts) do
    case Summary.prepare(messages, keep_recent_tokens) do
      {:ok, prepared} ->
        summarize_prepared(state, prepared, messages, opts)

      :noop ->
        if Cancel.cancelled?(state.config.cancel_token),
          do: {:cancelled, state, nil},
          else: {:ok, state, Trim.fallback_compact(state, messages)}
    end
  end

  defp summarize_prepared(state, prepared, messages, opts) do
    fire_on_compaction(prepared.messages_to_summarize, state)

    if Cancel.cancelled?(state.config.cancel_token) do
      {:cancelled, state, nil}
    else
      {result, usage} = Summary.summarize(prepared, state, opts)
      state = State.merge_usage(state, usage)
      handle_summary_result(result, state, prepared, messages)
    end
  end

  defp handle_summary_result(
         {:error, %Error{kind: :cancelled} = err},
         state,
         _prepared,
         _messages
       ) do
    {:cancelled, state, err}
  end

  defp handle_summary_result(result, state, prepared, messages) do
    if Cancel.cancelled?(state.config.cancel_token) do
      {:cancelled, state, nil}
    else
      apply_summary_outcome(result, state, prepared, messages)
    end
  end

  defp apply_summary_outcome({:ok, summary_text}, state, prepared, _messages) do
    {:ok, state, [prepared.first, Summary.build_message(summary_text) | prepared.recent]}
  end

  defp apply_summary_outcome({:error, reason}, state, _prepared, messages) do
    Logger.warning(
      "summary compaction failed, falling back to truncation: #{Sanitize.inspect_bounded(reason)}"
    )

    {:ok, state, Trim.fallback_compact(state, messages)}
  end

  # Fires the on_compaction callback with the messages that are about to be
  # summarized. Any crash in the callback is swallowed — compaction must always proceed.
  defp fire_on_compaction(_middle, %State{config: %{on_compaction: nil}}), do: :ok

  defp fire_on_compaction(
         middle,
         %State{config: %{on_compaction: callback}} = state
       )
       when is_function(callback, 2) do
    callback.(middle, state)
  rescue
    e ->
      stacktrace = Sanitize.stacktrace(__STACKTRACE__)

      Logger.warning(
        "on_compaction callback crashed #{Sanitize.exception_header(e, 500, ": ")}\n" <>
          "Stacktrace: #{Exception.format_stacktrace(stacktrace)}"
      )

      :ok
  catch
    kind, payload ->
      stacktrace = Sanitize.stacktrace(__STACKTRACE__)

      Logger.warning(
        "on_compaction callback error (#{kind}): #{Sanitize.exit_summary(payload)}\n" <>
          "Stacktrace: #{Exception.format_stacktrace(stacktrace)}"
      )

      :ok
  end

  defp fire_on_compaction(_, _), do: :ok
end
