defmodule Alloy.Provider.Retry.Budget do
  @moduledoc false
  # Request deadline budgeting, exponential backoff with cancellable sleep, and
  # guarded streaming callback dispatch for Alloy.Provider.Retry.

  alias Alloy.Agent.State
  alias Alloy.Cancel
  alias Alloy.Internal.{Deadline, Sanitize}
  alias Alloy.Provider.Error

  require Logger

  # Cap per-retry delay when timeout_ms: :infinity so a hostile or distant
  # Retry-After header (e.g. hours/days) aborts instead of sleeping forever.
  @max_unbounded_retry_delay_ms 60_000
  @cancel_poll_ms 25

  @spec compute_backoff_ms(pos_integer(), non_neg_integer(), term(), integer() | nil) ::
          non_neg_integer()
  def compute_backoff_ms(attempt, retry_backoff_ms, reason, deadline) do
    base = round(retry_backoff_ms * :math.pow(2, attempt - 1))
    # Full jitter: uniform random in [1, 2*base] when base > 0 (0 when
    # retry_backoff_ms: 0) — prevents thundering herd when multiple agents
    # hit the same rate limit simultaneously. Never retry sooner than the
    # provider's Retry-After.
    jitter = if base > 0, do: :rand.uniform(base * 2), else: 0
    retry_after = retry_after_ms(reason)

    if is_nil(deadline) do
      max(min(jitter, @max_unbounded_retry_delay_ms), retry_after)
    else
      max(jitter, retry_after)
    end
  end

  @spec retry_budget_exhausted?(integer() | nil, non_neg_integer()) :: boolean()
  def retry_budget_exhausted?(nil, backoff), do: backoff > @max_unbounded_retry_delay_ms

  def retry_budget_exhausted?(deadline, backoff) when is_integer(deadline) do
    remaining = Deadline.remaining_ms(deadline)
    remaining == 0 or remaining < backoff
  end

  @spec sleep_backoff(non_neg_integer(), Cancel.t() | nil) :: :ok | :cancelled
  def sleep_backoff(0, cancel_token),
    do: if(Cancel.cancelled?(cancel_token), do: :cancelled, else: :ok)

  def sleep_backoff(ms, nil) when ms > 0 do
    Process.sleep(ms)
    :ok
  end

  def sleep_backoff(ms, cancel_token) when ms > 0 do
    sleep_until(System.monotonic_time(:millisecond) + ms, cancel_token)
  end

  # Calls the provider and returns {result, chunks_emitted?}.
  # For streaming calls, wraps on_chunk to detect whether any chunks were
  # delivered before the call returned. This prevents retrying mid-stream
  # failures that already produced partial output.
  @spec call_provider(module(), State.t(), map(), boolean(), function()) ::
          {{:ok, map()} | {:error, term()}, boolean()}
  def call_provider(provider, state, provider_config, true = _streaming?, on_chunk) do
    # Slot 1: chunks_emitted?, Slot 2: on_chunk warning logged?, Slot 3: on_event warning logged?
    ref = :atomics.new(3, signed: false)

    {on_text_event, provider_config} = Map.pop(provider_config, :alloy_on_text_event)
    original_on_event = Map.get(provider_config, :on_event)
    text_event_cb = on_text_event || original_on_event

    wrapped_chunk = fn chunk ->
      :atomics.put(ref, 1, 1)
      notify(:on_chunk, on_chunk, chunk, ref, 2)

      if is_function(text_event_cb, 1) do
        notify(:on_event, text_event_cb, {:text_delta, chunk}, ref, 3)
      end
    end

    provider_config = wrap_on_event(provider_config, original_on_event, ref)
    result = provider.stream(state.messages, state.tool_defs, provider_config, wrapped_chunk)
    {result, :atomics.get(ref, 1) == 1}
  end

  def call_provider(provider, state, provider_config, false = _streaming?, _on_chunk) do
    provider_config = Map.delete(provider_config, :alloy_on_text_event)
    {provider.complete(state.messages, state.tool_defs, provider_config), false}
  end

  # Sets :receive_timeout in req_options (standard Req option) and keeps
  # Alloy's internal :alloy_request_deadline outside req_options so custom
  # providers forwarding req_options directly to Req never see unknown keys.
  # Never renews an expired request deadline.
  @spec apply_request_deadline(map(), integer() | nil, boolean()) :: {:ok, map()} | :expired
  def apply_request_deadline(provider_config, retry_deadline, streaming?) do
    now = System.monotonic_time(:millisecond)

    case resolve_request_budget(provider_config, retry_deadline, streaming?, now) do
      :unbounded ->
        req_options =
          provider_config
          |> Map.get(:req_options, [])
          |> Keyword.put_new(:receive_timeout, :infinity)

        {:ok, Map.put(provider_config, :req_options, req_options)}

      :expired ->
        :expired

      {:ok, timeout, request_deadline} ->
        req_options =
          provider_config
          |> Map.get(:req_options, [])
          |> Keyword.update(:receive_timeout, timeout, fn
            existing when is_integer(existing) and existing > 0 -> min(existing, timeout)
            _other -> timeout
          end)

        {:ok,
         provider_config
         |> Map.put(:req_options, req_options)
         |> Map.put(:alloy_request_deadline, request_deadline)}
    end
  end

  defp wrap_on_event(provider_config, original_on_event, ref)
       when is_function(original_on_event, 1) do
    wrapped_on_event = fn event ->
      :atomics.put(ref, 1, 1)
      notify(:on_event, original_on_event, event, ref, 3)
    end

    Map.put(provider_config, :on_event, wrapped_on_event)
  end

  defp wrap_on_event(provider_config, _other, _ref),
    do: Map.delete(provider_config, :on_event)

  # The caller's streaming callbacks run inside the provider's stream
  # handler. If one raises there, the handler loses the delta it was
  # accumulating, so the stored message silently misses text. A raising (so
  # buggy) UI callback is logged at most once per stream call and the stream
  # carries on. A throw or exit is deliberate control flow and still stops
  # the stream, as it always has.
  defp notify(name, callback, payload, ref, log_slot) do
    callback.(payload)
    :ok
  rescue
    exception ->
      if :atomics.compare_exchange(ref, log_slot, 0, 1) == :ok do
        sanitized_trace = Sanitize.stacktrace(__STACKTRACE__)

        Logger.warning(
          "[Alloy] #{name} callback failed (#{Sanitize.exception_summary(exception, 500)}); " <>
            "the stream continues (further failures in this stream suppressed).\n" <>
            Exception.format_stacktrace(sanitized_trace)
        )
      end

      :ok
  end

  defp resolve_request_budget(provider_config, retry_deadline, streaming?, now) do
    case Map.get(provider_config, :alloy_request_deadline) do
      hard_deadline when is_integer(hard_deadline) ->
        resolve_hard_deadline(hard_deadline, retry_deadline, streaming?, now)

      _none when is_integer(retry_deadline) ->
        remaining = retry_deadline - now
        if remaining <= 0, do: :expired, else: {:ok, remaining, retry_deadline}

      _none ->
        :unbounded
    end
  end

  defp resolve_hard_deadline(hard_deadline, retry_deadline, streaming?, now) do
    hard_remaining = hard_deadline - now

    if hard_remaining <= 0 do
      :expired
    else
      # Finch's HTTP/2 pool treats :receive_timeout as a total request timer
      # rather than an idle timer, so streaming calls receive the full
      # hard_remaining budget (bounded by HTTP's own hard wall-clock timer).
      # Non-streaming calls follow retry_deadline (which Turn sets 5s ahead
      # of hard_deadline) with a 3s floor clamped to hard_remaining so short
      # runs scale monotonically without discarding most of their budget.
      receive_timeout =
        if streaming? or not is_integer(retry_deadline) do
          hard_remaining
        else
          min(hard_remaining, max(retry_deadline - now, 3_000))
        end

      {:ok, receive_timeout, hard_deadline}
    end
  end

  defp retry_after_ms(%Error{retry_after_ms: ms}) when is_integer(ms), do: ms
  defp retry_after_ms(_reason), do: 0

  defp sleep_until(target_ms, cancel_token) do
    if Cancel.cancelled?(cancel_token) do
      :cancelled
    else
      case Deadline.next_wait_ms(target_ms, @cancel_poll_ms) do
        0 ->
          :ok

        wait_ms ->
          Process.sleep(wait_ms)
          sleep_until(target_ms, cancel_token)
      end
    end
  end
end
