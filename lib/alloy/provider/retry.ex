defmodule Alloy.Provider.Retry do
  @moduledoc """
  Provider retry, backoff, fallback, and streaming dispatch logic.

  Handles exponential backoff with full jitter, retryable error
  classification, fallback provider chains, and receive-timeout
  injection. Extracted from `Alloy.Agent.Turn` to separate
  provider-oriented concerns from agent loop control flow.
  """

  alias Alloy.Agent.State
  alias Alloy.Cancel
  alias Alloy.Internal.Deadline
  alias Alloy.Message
  alias Alloy.Provider.Error
  alias Alloy.Provider.Retry.Budget

  @doc """
  Call a provider with retry, backoff, and fallback logic.

  Single entry point for all provider calls. Retries on transient errors
  with exponential backoff and jitter, then falls back to configured
  fallback providers if the primary provider fails.

  Returns `{:ok, response}` or `{:error, reason}`.
  """
  @spec call_with_retry(State.t(), module(), map(), boolean(), function(), integer() | nil) ::
          {:ok, map()} | {:error, term()}
  def call_with_retry(state, provider, provider_config, streaming?, on_chunk, deadline) do
    {result, _messages, _chunks_emitted?} =
      call_with_retry_attributed(state, provider, provider_config, streaming?, on_chunk, deadline)

    result
  end

  @doc false
  @spec call_with_retry_attributed(
          State.t(),
          module(),
          map(),
          boolean(),
          function(),
          integer() | nil
        ) ::
          {{:ok, map()} | {:error, term()}, [Message.t()], boolean()}
  def call_with_retry_attributed(state, provider, provider_config, streaming?, on_chunk, deadline) do
    primary_origin = Message.origin(provider, provider_config)
    base_messages = Message.attribute_file_blocks(state.messages, primary_origin, provider)
    base_state = %{state | messages: base_messages}
    cancel_token = effective_cancel_token(state, provider_config)
    provider_config = maybe_put_cancel_token(provider_config, cancel_token)

    {result, chunks_emitted?} =
      do_provider_call(%{
        state: normalize_for(base_state, provider, provider_config),
        provider: provider,
        provider_config: provider_config,
        streaming?: streaming?,
        on_chunk: on_chunk,
        retries_left: state.config.max_retries,
        deadline: deadline
      })

    case classify_attempt_outcome(result, chunks_emitted?, cancel_token) do
      {:ok, response, emitted?} ->
        {{:ok, response}, base_messages, emitted?}

      {:halt_error, error, emitted?} ->
        {error, base_messages, emitted?}

      {:fallback, error} ->
        try_fallback_providers(
          base_state,
          provider_config,
          primary_origin,
          streaming?,
          on_chunk,
          deadline,
          error
        )
    end
  end

  @doc false
  @spec retryable?(term()) :: boolean()
  def retryable?(%Error{} = error), do: Error.retryable?(error)

  # String errors from custom providers (built-in providers return
  # %Alloy.Provider.Error{}). The generic format is "HTTP <status>: <body>".
  # Retryable: 408 (request timeout), 429 (rate limit), and 5xx server errors.
  def retryable?("HTTP 408:" <> _), do: true
  def retryable?("HTTP 429:" <> _), do: true
  def retryable?("HTTP 500:" <> _), do: true
  def retryable?("HTTP 502:" <> _), do: true
  def retryable?("HTTP 503:" <> _), do: true
  def retryable?("HTTP 504:" <> _), do: true

  # Anthropic-formatted rate limit errors: "rate_limit_error: ..."
  def retryable?("rate_limit_error:" <> _), do: true

  # OpenAI-formatted rate limit errors: "rate_limit_exceeded: ..."
  def retryable?("rate_limit_exceeded:" <> _), do: true

  # Anthropic 529 — model overloaded, always transient.
  def retryable?("overloaded_error:" <> _), do: true

  # OpenAI 500 server error.
  def retryable?("server_error:" <> _), do: true

  # Google Gemini — rate limited (429), internal error (500), unavailable (503).
  def retryable?("RESOURCE_EXHAUSTED:" <> _), do: true
  def retryable?("INTERNAL:" <> _), do: true
  def retryable?("UNAVAILABLE:" <> _), do: true

  # Network-level failures from Req/Finch/Mint.
  # Providers wrap these as: "HTTP request failed: #{inspect(reason)}"
  # Match the bare atom name (e.g. "econnrefused") rather than the
  # inspect-formatted version (":econnrefused") so that changes in
  # Req/Mint struct formatting don't silently break retry matching.
  def retryable?("HTTP request failed: " <> rest) do
    String.contains?(rest, "econnrefused") or
      String.contains?(rest, "closed") or
      String.contains?(rest, "timeout") or
      String.contains?(rest, "unprocessed")
  end

  # Atom :timeout kept for any caller that passes atoms directly.
  def retryable?(:timeout), do: true
  def retryable?(_), do: false

  @doc false
  @spec supports_streaming?(module()) :: boolean()
  def supports_streaming?(provider) when is_atom(provider) do
    Code.ensure_loaded(provider) == {:module, provider} and
      function_exported?(provider, :stream, 4)
  end

  # ── Private ───────────────────────────────────────────────────────────────

  defp try_fallback_providers(
         state,
         provider_config,
         primary_origin,
         streaming?,
         on_chunk,
         deadline,
         last_error
       ) do
    runtime_overrides =
      Map.take(provider_config, [
        :system_prompt,
        :on_event,
        :alloy_on_text_event,
        :alloy_request_deadline,
        :alloy_cancel_token,
        :output_schema
      ])

    cancel_token = effective_cancel_token(state, provider_config)

    ctx = %{
      state: state,
      runtime_overrides: runtime_overrides,
      primary_origin: primary_origin,
      streaming?: streaming?,
      on_chunk: on_chunk,
      deadline: deadline,
      cancel_token: cancel_token
    }

    Enum.reduce_while(
      state.config.fallback_providers,
      {last_error, state.messages, false},
      fn fallback, {acc_err, messages_acc, _emitted?} ->
        cond do
          Cancel.cancelled?(cancel_token) ->
            {:halt, {{:error, cancelled_error()}, messages_acc, false}}

          Deadline.expired?(deadline) ->
            {:halt, {acc_err, messages_acc, false}}

          true ->
            run_fallback_attempt(ctx, fallback, messages_acc)
        end
      end
    )
  end

  defp run_fallback_attempt(ctx, {fb_provider, fb_config}, messages_acc) do
    %{
      state: state,
      runtime_overrides: runtime_overrides,
      primary_origin: primary_origin,
      streaming?: streaming?,
      on_chunk: on_chunk,
      deadline: deadline,
      cancel_token: cancel_token
    } = ctx

    fb_provider_config =
      fb_config
      |> Map.merge(runtime_overrides)
      |> maybe_put_reasoning(state.config.reasoning)

    fb_streaming? = streaming? and supports_streaming?(fb_provider)
    fb_origin = Message.origin(fb_provider, fb_provider_config)
    attempt_messages = Message.attribute_file_blocks(messages_acc, fb_origin, fb_provider)
    attributed_state = %{state | messages: attempt_messages}

    {result, chunks_emitted?} =
      do_provider_call(%{
        state: normalize_for(attributed_state, fb_provider, fb_provider_config),
        provider: fb_provider,
        provider_config: fb_provider_config,
        streaming?: fb_streaming?,
        on_chunk: on_chunk,
        retries_left: state.config.max_retries,
        deadline: deadline
      })

    handle_fallback_outcome(
      classify_attempt_outcome(result, chunks_emitted?, cancel_token),
      fb_provider,
      fb_provider_config,
      primary_origin,
      attempt_messages
    )
  end

  defp handle_fallback_outcome(
         {:ok, response, emitted?},
         fb_provider,
         fb_provider_config,
         primary_origin,
         attempt_messages
       ) do
    isolated = isolate_fallback_state(response, fb_provider, fb_provider_config, primary_origin)
    {:halt, {{:ok, isolated}, attempt_messages, emitted?}}
  end

  defp handle_fallback_outcome(
         {:halt_error, error, emitted?},
         _fb_provider,
         _fb_provider_config,
         _primary_origin,
         attempt_messages
       ) do
    {:halt, {error, attempt_messages, emitted?}}
  end

  defp handle_fallback_outcome(
         {:fallback, error},
         _fb_provider,
         _fb_provider_config,
         _primary_origin,
         attempt_messages
       ) do
    {:cont, {error, attempt_messages, false}}
  end

  defp classify_attempt_outcome({:ok, response}, chunks_emitted?, _cancel_token) do
    {:ok, response, chunks_emitted?}
  end

  # Preserve explicit :cancelled errors (e.g. custom provider cancellation guidance)
  # even when chunks were emitted; convert non-cancelled errors after cancel.
  defp classify_attempt_outcome(
         {:error, %Error{kind: :cancelled}} = error,
         chunks_emitted?,
         _cancel_token
       ) do
    {:halt_error, error, chunks_emitted?}
  end

  # Once any streamed output/event was emitted, never switch providers:
  # mixing chunks from multiple providers in one stream breaks turn semantics.
  defp classify_attempt_outcome({:error, _reason} = error, true, cancel_token) do
    if Cancel.cancelled?(cancel_token),
      do: {:halt_error, {:error, cancelled_error()}, true},
      else: {:halt_error, error, true}
  end

  # Do not spawn fallback workers against a supervisor that is shutting down.
  defp classify_attempt_outcome({:error, %Error{kind: :shutdown}} = error, false, _cancel_token) do
    {:halt_error, error, false}
  end

  defp classify_attempt_outcome({:error, _reason} = error, false, cancel_token) do
    if Cancel.cancelled?(cancel_token),
      do: {:halt_error, {:error, cancelled_error()}, false},
      else: {:fallback, error}
  end

  defp isolate_fallback_state(response, fb_provider, fb_config, primary_origin) do
    if Message.origin(fb_provider, fb_config) == primary_origin,
      do: response,
      else: Map.delete(response, :provider_state)
  end

  defp maybe_put_reasoning(provider_config, nil), do: provider_config

  defp maybe_put_reasoning(provider_config, reasoning) do
    Map.put_new(provider_config, :reasoning, reasoning)
  end

  defp do_provider_call(
         %{
           state: state,
           provider_config: provider_config,
           streaming?: streaming?,
           deadline: deadline
         } = call_ctx
       ) do
    cancel_token = effective_cancel_token(state, provider_config)

    if Cancel.cancelled?(cancel_token) do
      {{:error, cancelled_error()}, false}
    else
      case Budget.apply_request_deadline(provider_config, deadline, streaming?) do
        :expired ->
          {{:error, %Error{kind: :timeout, message: "Request deadline exceeded"}}, false}

        {:ok, updated_config} ->
          execute_provider_attempt(%{call_ctx | provider_config: updated_config})
      end
    end
  end

  defp execute_provider_attempt(
         %{
           state: state,
           provider: provider,
           provider_config: provider_config,
           streaming?: streaming?,
           on_chunk: on_chunk,
           retries_left: retries_left
         } = call_ctx
       ) do
    provider_start = System.monotonic_time(:millisecond)

    {result, chunks_emitted?} =
      Budget.call_provider(provider, state, provider_config, streaming?, on_chunk)

    :telemetry.execute(
      [:alloy, :provider, :request],
      %{duration_ms: System.monotonic_time(:millisecond) - provider_start},
      %{
        provider: provider,
        model: Map.get(provider_config, :model),
        streaming: streaming?,
        attempt: state.config.max_retries - retries_left + 1,
        result: if(match?({:ok, _}, result), do: :ok, else: :error)
      }
    )

    case result do
      {:ok, response} ->
        {{:ok, record_origin(response, provider, provider_config)}, chunks_emitted?}

      {:error, reason} when retries_left > 0 ->
        maybe_retry_attempt(reason, chunks_emitted?, call_ctx)

      {:error, _reason} = error ->
        {error, chunks_emitted?}
    end
  end

  defp maybe_retry_attempt(%Error{kind: :cancelled} = error, chunks_emitted?, _ctx),
    do: {{:error, error}, chunks_emitted?}

  defp maybe_retry_attempt(reason, chunks_emitted?, ctx) do
    cancel_token = effective_cancel_token(ctx.state, ctx.provider_config)

    cond do
      Cancel.cancelled?(cancel_token) ->
        {{:error, cancelled_error()}, chunks_emitted?}

      retryable?(reason) and not chunks_emitted? ->
        schedule_retry_attempt(reason, ctx, cancel_token)

      true ->
        {{:error, reason}, chunks_emitted?}
    end
  end

  defp schedule_retry_attempt(reason, ctx, cancel_token) do
    attempt = ctx.state.config.max_retries - ctx.retries_left + 1

    backoff =
      Budget.compute_backoff_ms(attempt, ctx.state.config.retry_backoff_ms, reason, ctx.deadline)

    if Budget.retry_budget_exhausted?(ctx.deadline, backoff) do
      # Not enough time left — return the error rather than sleeping
      # past the turn deadline.
      {{:error, reason}, false}
    else
      case Budget.sleep_backoff(backoff, cancel_token) do
        :cancelled -> {{:error, cancelled_error()}, false}
        :ok -> do_provider_call(%{ctx | retries_left: ctx.retries_left - 1})
      end
    end
  end

  # Normalized once per provider rather than per attempt: retries resend the
  # same history.
  defp normalize_for(%State{} = state, provider, provider_config),
    do: %{state | messages: Message.normalize_for(state.messages, provider, provider_config)}

  # Provenance lets a later request to a different provider (a fallback, or
  # a model switch) rewrite blocks only this provider can read.
  defp record_origin(%{messages: messages} = response, provider, provider_config) do
    model = Map.get(provider_config, :model)
    origin = Message.origin(provider, provider_config)

    stamp = fn %Message{} = message ->
      %{message | provider: provider, model: model, origin: origin}
    end

    %{response | messages: Enum.map(messages, stamp)}
  end

  defp effective_cancel_token(state, provider_config) do
    Map.get(provider_config, :alloy_cancel_token) || state.config.cancel_token
  end

  defp maybe_put_cancel_token(provider_config, nil), do: provider_config

  defp maybe_put_cancel_token(provider_config, cancel_token),
    do: Map.put(provider_config, :alloy_cancel_token, cancel_token)

  defp cancelled_error, do: %Error{kind: :cancelled, message: "Request cancelled"}
end
