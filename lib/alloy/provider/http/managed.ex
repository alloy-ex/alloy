defmodule Alloy.Provider.HTTP.Managed do
  @moduledoc false
  # OwnedWorker-managed HTTP POST and SSE streaming loops with wall-clock
  # deadlines, cooperative cancellation, and single-chunk backpressure for
  # Alloy.Provider.HTTP.

  alias Alloy.Cancel
  alias Alloy.Internal.Deadline
  alias Alloy.OwnedWorker
  alias Alloy.Provider.{Error, SSE}

  @cancel_poll_ms 25

  @type headers :: [{String.t(), String.t()}]
  @type managed_result ::
          {:ok, term()}
          | :cancelled
          | :expired
          | :timeout
          | {:shutdown, term()}
          | {:worker_exit, term()}

  @spec run_managed(integer() | nil, Cancel.t() | nil, (-> term())) :: managed_result()
  def run_managed(deadline, cancel_token, fun)
      when (is_integer(deadline) or is_nil(deadline)) and is_function(fun, 0) do
    cond do
      Cancel.cancelled?(cancel_token) ->
        :cancelled

      Deadline.expired?(deadline) ->
        :expired

      true ->
        owner = OwnedWorker.start(deadline, fun, cancel_token: cancel_token)
        await_monitored_post(owner, deadline, cancel_token)
    end
  end

  @spec post_json(String.t(), headers(), map(), keyword(), integer() | nil, Cancel.t() | nil) ::
          {:ok, term()} | {:error, Error.t()}
  def post_json(url, headers, body, req_options, deadline, cancel_token) do
    encoded_body = Jason.encode!(body)

    case run_managed(deadline, cancel_token, fn ->
           request_encoded(
             url,
             headers,
             encoded_body,
             maybe_clamp_receive_timeout(req_options, deadline)
           )
         end) do
      {:ok, result} ->
        maybe_override_cancelled(
          decode_post_result(result),
          cancel_token,
          "Request cancelled"
        )

      :cancelled ->
        cancelled_error("Request cancelled")

      {:shutdown, _reason} ->
        shutdown_error()

      {:worker_exit, reason} ->
        propagate_worker_exit(reason)

      timeout when timeout in [:expired, :timeout] ->
        {:error, %Error{kind: :timeout, message: "Request exceeded deadline"}}
    end
  end

  @spec stream_sse(
          String.t(),
          headers(),
          map(),
          map(),
          (map(), SSE.sse_event() -> map()),
          keyword(),
          integer() | nil,
          Cancel.t() | nil
        ) :: {:ok, map()} | {:error, Error.t()}
  def stream_sse(
        url,
        headers,
        body,
        initial_acc,
        handle_event,
        req_options,
        deadline,
        cancel_token
      ) do
    encoded_body = Jason.encode!(body)

    cond do
      Cancel.cancelled?(cancel_token) ->
        cancelled_error("Stream cancelled")

      Deadline.expired?(deadline) ->
        {:error, %Error{kind: :timeout, message: "Stream exceeded request deadline"}}

      true ->
        run_managed_sse(
          url,
          headers,
          encoded_body,
          initial_acc,
          handle_event,
          req_options,
          deadline,
          cancel_token
        )
    end
  end

  @spec request_encoded(String.t(), headers(), binary(), keyword()) ::
          {:ok, Req.Response.t()} | {:error, Exception.t()}
  def request_encoded(url, headers, encoded_body, req_options) do
    # Leave response body decoding to Alloy.Provider.decode_body/1 and
    # Error.from_response/3 so malformed JSON with `content-type: application/json`
    # classifies as :malformed_reply and non-200 error statuses are never masked
    # by a Req JSON decode error.
    [url: url, method: :post, headers: headers, body: encoded_body, decode_body: false]
    |> Keyword.merge(req_options)
    |> Keyword.put(:retry, false)
    |> Req.request()
  end

  @spec decode_post_result({:ok, map()} | {:error, term()}) :: {:ok, term()} | {:error, Error.t()}
  def decode_post_result({:ok, %{status: 200, body: resp_body}}), do: {:ok, resp_body}

  def decode_post_result({:ok, resp}),
    do: {:error, Error.from_response(resp.status, resp.headers, resp.body)}

  def decode_post_result({:error, reason}), do: {:error, Error.from_transport(reason)}

  @spec decode_sse_result({:ok, map()} | {:error, term()}, map()) ::
          {:ok, map()} | {:error, Error.t()}
  def decode_sse_result({:ok, %{status: 200} = resp} = result, initial_acc) do
    finish_stream_result(result, Map.get(resp.private, :sse_acc, initial_acc))
  end

  def decode_sse_result(result, initial_acc), do: finish_stream_result(result, initial_acc)

  @spec cancelled_error(String.t()) :: {:error, Error.t()}
  def cancelled_error(message), do: {:error, %Error{kind: :cancelled, message: message}}

  @spec maybe_override_cancelled(
          {:ok, term()} | {:error, Error.t()},
          Cancel.t() | nil,
          String.t()
        ) :: {:ok, term()} | {:error, Error.t()}
  def maybe_override_cancelled({:error, _} = err, cancel_token, message) do
    if Cancel.cancelled?(cancel_token), do: cancelled_error(message), else: err
  end

  def maybe_override_cancelled(ok, _cancel_token, _message), do: ok

  # Dedicated non-retryable :shutdown kind (never produced from provider
  # payloads) so Retry neither retries nor spawns fallback workers against a
  # shutting-down supervisor.
  @spec shutdown_error() :: {:error, Error.t()}
  def shutdown_error do
    {:error, %Error{kind: :shutdown, message: "HTTP request interrupted by shutdown"}}
  end

  defp run_managed_sse(
         url,
         headers,
         encoded_body,
         initial_acc,
         handle_event,
         req_options,
         deadline,
         cancel_token
       ) do
    caller = self()
    tag = make_ref()
    req_options = maybe_clamp_receive_timeout(req_options, deadline)

    # Synchronous per-chunk acknowledgement on 200 streams keeps at most one
    # chunk in flight (preserving backpressure while running callbacks in the
    # caller). Non-200 chunks stay scoped to each Req response's private map so
    # redirect bodies never contaminate a later error response.
    into_fn = fn {:data, chunk}, {req, resp} ->
      if Map.get(resp, :status, 200) == 200 do
        forward_sse_chunk(caller, tag, chunk, req, resp)
      else
        SSE.append_error_chunk(chunk, req, resp)
      end
    end

    owner =
      OwnedWorker.start(
        deadline,
        fn -> request_encoded(url, headers, encoded_body, [into: into_fn] ++ req_options) end,
        cancel_token: cancel_token
      )

    sse = %{
      owner: owner,
      ref: owner.ref,
      tag: tag,
      handle_event: handle_event,
      deadline: deadline,
      cancel_token: cancel_token
    }

    outcome =
      try do
        await_sse(sse, initial_acc)
      catch
        kind, reason ->
          cleanup_sse_worker(owner, owner.ref, tag)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    case outcome do
      {:propagate, reason} -> propagate_worker_exit(reason)
      result -> result
    end
  end

  defp forward_sse_chunk(caller, tag, chunk, req, resp) do
    ack = make_ref()
    send(caller, {tag, :chunk, self(), ack, chunk})

    receive do
      {^ack, :ok} -> {:cont, {req, resp}}
      {^ack, :halt} -> {:halt, {req, resp}}
    end
  end

  defp await_monitored_post(%Task{ref: ref} = owner, deadline, cancel_token) do
    if Cancel.cancelled?(cancel_token) do
      OwnedWorker.cancel(owner)
      flush_task_reply(ref)
      :cancelled
    else
      wait_ms = next_wait_ms(deadline, cancel_token)

      receive do
        {^ref, {:ok, result}} ->
          _ = Task.ignore(owner)
          {:ok, result}

        {^ref, {:worker_exit, reason}} ->
          _ = Task.ignore(owner)
          classify_worker_exit(reason)

        {^ref, :timeout} ->
          _ = Task.ignore(owner)
          :timeout

        {^ref, :cancelled} ->
          _ = Task.ignore(owner)
          :cancelled

        {:DOWN, ^ref, :process, _pid, reason} ->
          if OwnedWorker.shutdown_reason?(reason),
            do: {:shutdown, reason},
            else: {:worker_exit, reason}
      after
        wait_ms ->
          handle_post_wait_timeout(owner, ref, deadline, cancel_token)
      end
    end
  end

  defp classify_worker_exit(reason) do
    if worker_shutdown_reason?(reason),
      do: {:shutdown, reason},
      else: {:worker_exit, reason}
  end

  defp handle_post_wait_timeout(owner, ref, deadline, cancel_token) do
    cond do
      Cancel.cancelled?(cancel_token) ->
        OwnedWorker.cancel(owner)
        flush_task_reply(ref)
        :cancelled

      Deadline.expired?(deadline) ->
        OwnedWorker.cancel(owner)
        flush_task_reply(ref)
        :timeout

      true ->
        await_monitored_post(owner, deadline, cancel_token)
    end
  end

  defp await_sse(
         %{
           owner: owner,
           ref: ref,
           tag: tag,
           deadline: deadline,
           cancel_token: cancel_token
         } = sse,
         acc
       ) do
    if Cancel.cancelled?(cancel_token) do
      abort_sse_cancelled(owner, ref, tag)
    else
      wait_ms = next_wait_ms(deadline, cancel_token)

      receive do
        {^tag, :chunk, worker, ack, chunk} ->
          handle_sse_chunk(sse, worker, ack, chunk, acc)

        {^ref, {:ok, req_result}} ->
          _ = Task.ignore(owner)

          maybe_override_cancelled(
            finish_stream_result(req_result, acc),
            cancel_token,
            "Stream cancelled"
          )

        {^ref, {:worker_exit, reason}} ->
          _ = Task.ignore(owner)
          flush_chunks(tag)

          if worker_shutdown_reason?(reason),
            do: shutdown_error(),
            else: {:propagate, reason}

        {^ref, :timeout} ->
          _ = Task.ignore(owner)
          flush_chunks(tag)
          {:error, %Error{kind: :timeout, message: "Stream exceeded request deadline"}}

        {^ref, :cancelled} ->
          _ = Task.ignore(owner)
          flush_chunks(tag)
          cancelled_error("Stream cancelled")

        {:DOWN, ^ref, :process, _pid, reason} ->
          flush_chunks(tag)

          if OwnedWorker.shutdown_reason?(reason),
            do: shutdown_error(),
            else: {:propagate, reason}
      after
        wait_ms ->
          handle_sse_wait_timeout(sse, acc)
      end
    end
  end

  defp handle_sse_chunk(
         %{
           owner: owner,
           ref: ref,
           tag: tag,
           handle_event: handle_event,
           deadline: deadline,
           cancel_token: cancel_token
         } = sse,
         worker,
         ack,
         chunk,
         acc
       ) do
    cond do
      Cancel.cancelled?(cancel_token) ->
        send(worker, {ack, :halt})
        abort_sse_cancelled(owner, ref, tag)

      Deadline.expired?(deadline) ->
        send(worker, {ack, :halt})
        abort_sse_timeout(owner, ref, tag)

      true ->
        apply_sse_chunk(sse, worker, ack, chunk, acc, handle_event)
    end
  end

  defp apply_sse_chunk(
         %{owner: owner, ref: ref, tag: tag, deadline: deadline, cancel_token: cancel_token} = sse,
         worker,
         ack,
         chunk,
         acc,
         handle_event
       ) do
    case SSE.apply_chunk_until(acc, chunk, handle_event, deadline, cancel_token) do
      {:ok, %{sse_handler_error: %Error{} = error}} ->
        send(worker, {ack, :halt})
        cleanup_sse_worker(owner, ref, tag)
        {:error, error}

      {:ok, next_acc} ->
        send(worker, {ack, :ok})
        await_sse(sse, next_acc)

      {:cancelled, _partial_acc} ->
        send(worker, {ack, :halt})
        abort_sse_cancelled(owner, ref, tag)

      {:timeout, _partial_acc} ->
        send(worker, {ack, :halt})
        abort_sse_timeout(owner, ref, tag)
    end
  end

  defp handle_sse_wait_timeout(
         %{owner: owner, ref: ref, tag: tag, deadline: deadline, cancel_token: cancel_token} =
           sse,
         acc
       ) do
    cond do
      Cancel.cancelled?(cancel_token) -> abort_sse_cancelled(owner, ref, tag)
      Deadline.expired?(deadline) -> abort_sse_timeout(owner, ref, tag)
      true -> await_sse(sse, acc)
    end
  end

  defp abort_sse_timeout(owner, ref, tag) do
    cleanup_sse_worker(owner, ref, tag)
    {:error, %Error{kind: :timeout, message: "Stream exceeded request deadline"}}
  end

  defp abort_sse_cancelled(owner, ref, tag) do
    cleanup_sse_worker(owner, ref, tag)
    cancelled_error("Stream cancelled")
  end

  defp cleanup_sse_worker(owner, ref, tag) do
    OwnedWorker.cancel(owner)
    flush_task_reply(ref)
    flush_chunks(tag)
  end

  defp flush_task_reply(ref) do
    receive do
      {^ref, _reply} -> flush_task_reply(ref)
    after
      0 -> :ok
    end
  end

  defp flush_chunks(tag) do
    receive do
      {^tag, :chunk, _worker, _ack, _chunk} -> flush_chunks(tag)
    after
      0 -> :ok
    end
  end

  defp next_wait_ms(deadline, nil), do: Deadline.next_wait_ms(deadline, :infinity)
  defp next_wait_ms(deadline, _cancel_token), do: Deadline.next_wait_ms(deadline, @cancel_poll_ms)

  defp maybe_clamp_receive_timeout(req_options, nil), do: req_options

  defp maybe_clamp_receive_timeout(req_options, deadline) when is_integer(deadline) do
    remaining = max(Deadline.remaining_ms(deadline), 1)
    clamp_receive_timeout(req_options, remaining)
  end

  defp clamp_receive_timeout(req_options, remaining) do
    case Keyword.get(req_options, :receive_timeout) do
      existing when is_integer(existing) and existing > 0 ->
        Keyword.put(req_options, :receive_timeout, min(existing, remaining))

      _other ->
        Keyword.put(req_options, :receive_timeout, remaining)
    end
  end

  defp worker_shutdown_reason?({:worker_crash, :exit, reason, _stacktrace}),
    do: OwnedWorker.shutdown_reason?(reason)

  defp worker_shutdown_reason?(reason),
    do: OwnedWorker.shutdown_reason?(reason)

  @spec propagate_worker_exit(term()) :: {:error, Error.t()}
  defp propagate_worker_exit(:normal) do
    {:error, %Error{kind: :unknown, message: "HTTP worker exited normally without a reply"}}
  end

  defp propagate_worker_exit({:worker_crash, :exit, :normal, _stacktrace}) do
    {:error, %Error{kind: :unknown, message: "HTTP worker exited normally without a reply"}}
  end

  defp propagate_worker_exit({:worker_crash, kind, reason, stacktrace}) do
    :erlang.raise(kind, reason, stacktrace)
  end

  # External worker/owner kills (e.g. max_heap_size, Process.exit/2, or linked
  # process crashes) return a typed error with a sanitized reason instead of
  # crashing the caller or leaking exception payloads/stacktrace arguments.
  defp propagate_worker_exit(reason) do
    {:error,
     %Error{
       kind: :unknown,
       message: "HTTP worker exited unexpectedly: #{OwnedWorker.format_exit_reason(reason)}"
     }}
  end

  defp finish_stream_result({:ok, %{status: 200}}, %{sse_handler_error: %Error{} = error}),
    do: {:error, error}

  defp finish_stream_result({:ok, %{status: 200}}, acc), do: {:ok, acc}

  defp finish_stream_result({:ok, resp}, acc) do
    {:error, Error.from_response(resp.status, resp.headers, error_body(resp, acc))}
  end

  defp finish_stream_result({:error, reason}, _acc),
    do: {:error, Error.from_transport(reason)}

  # With an `into:` handler, non-200 chunks are captured verbatim under
  # :sse_error_body so multi-paragraph or HTML error bodies are never split
  # or discarded by the SSE parser.
  defp error_body(%{body: ""} = resp, initial_acc) do
    case Map.fetch(resp.private, :sse_error_body) do
      {:ok, chunks} ->
        IO.iodata_to_binary(chunks)

      :error ->
        resp.private
        |> Map.get(:sse_acc, initial_acc)
        |> Map.get(:buffer, "")
    end
  end

  defp error_body(resp, _initial_acc), do: resp.body
end
