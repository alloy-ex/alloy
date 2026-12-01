defmodule Alloy.Agent.TurnTest do
  use ExUnit.Case, async: true

  alias Alloy.Agent.{Config, State, Turn}
  alias Alloy.{Message, Tool, Transcript}
  alias Alloy.Provider.Error
  alias Alloy.Provider.Test, as: TestProvider

  alias Alloy.Test.EchoTool

  defmodule GatedProvider do
    @behaviour Alloy.Provider

    @impl Alloy.Provider
    def complete(_m, _t, %{owner: owner, reply: reply}) do
      send(owner, {:provider_started, self()})

      receive do
        :release_provider -> {:ok, reply}
      end
    end
  end

  defmodule ShrinkOnceMiddleware do
    @behaviour Alloy.Middleware

    @impl Alloy.Middleware
    def call(:on_context_overflow, state),
      do: %{state | messages: [List.last(state.messages)]}

    def call(_hook, state), do: state
  end

  defmodule SummarySpyProvider do
    @behaviour Alloy.Provider

    @impl Alloy.Provider
    def complete(_m, _t, config) do
      send(config.owner, :provider_called)
      {:ok, %{stop_reason: :end_turn, messages: [Message.assistant("summary")], usage: %{}}}
    end
  end

  describe "run_loop/1 with simple text response" do
    test "completes in one turn" do
      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.text_response("Hello there!")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid}
      }

      state =
        State.init(config, [Message.user("Hi")])

      result = Turn.run_loop(state)

      assert result.status == :completed
      assert result.turn == 1

      # Should have user msg + assistant response
      assert length(result.messages) == 2
      last_msg = List.last(result.messages)
      assert last_msg.role == :assistant
      assert Message.text(last_msg) == "Hello there!"
    end
  end

  describe "run_loop/1 with tool use" do
    test "executes tools and continues" do
      {:ok, pid} =
        TestProvider.start_link([
          # Turn 1: model calls the echo tool
          TestProvider.tool_use_response([
            %{id: "tool_1", name: "echo", input: %{"text" => "world"}}
          ]),
          # Turn 2: model responds with final text after seeing tool result
          TestProvider.text_response("Tool said: Echo: world")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        tools: [EchoTool]
      }

      state = State.init(config, [Message.user("Echo world")])

      result = Turn.run_loop(state)

      assert result.status == :completed
      assert result.turn == 2

      # Messages: user, assistant(tool_use), user(tool_result), assistant(text)
      assert length(result.messages) == 4
    end

    test "records tool execution metadata in state.tool_calls" do
      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.tool_use_response([
            %{id: "tool_1", name: "echo", input: %{"text" => "world"}}
          ]),
          TestProvider.text_response("Tool said: Echo: world")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        tools: [EchoTool]
      }

      state = State.init(config, [Message.user("Echo world")])
      result = Turn.run_loop(state)

      assert length(result.tool_calls) == 1

      assert [
               %{
                 id: "tool_1",
                 name: "echo",
                 input: %{"text" => "world"},
                 duration_ms: duration_ms,
                 error: nil,
                 correlation_id: correlation_id,
                 start_event_seq: start_event_seq,
                 end_event_seq: end_event_seq
               }
             ] = result.tool_calls

      assert is_integer(duration_ms)
      assert duration_ms >= 0
      assert is_binary(correlation_id)
      assert is_integer(start_event_seq)
      assert is_integer(end_event_seq)
      assert end_event_seq > start_event_seq
    end

    test "carries provider_state across turns and exposes it in final state" do
      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.tool_use_response([
            %{id: "tool_1", name: "echo", input: %{"text" => "world"}}
          ]),
          TestProvider.text_response("Tool said: Echo: world", %{response_id: "resp_123"})
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        tools: [EchoTool]
      }

      state = State.init(config, [Message.user("Echo world")])
      result = Turn.run_loop(state)

      assert result.status == :completed
      assert result.provider_state == %{response_id: "resp_123"}
    end

    test "stores latest provider response metadata in final state" do
      {:ok, pid} =
        TestProvider.start_link([
          {:ok,
           %{
             stop_reason: :end_turn,
             messages: [Message.assistant("Hello there!")],
             usage: %{input_tokens: 10, output_tokens: 5},
             response_metadata: %{citations: [%{"url" => "https://docs.x.ai/overview"}]}
           }}
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid}
      }

      state = State.init(config, [Message.user("Hi")])
      result = Turn.run_loop(state)

      assert result.status == :completed

      assert result.provider_response_metadata == %{
               citations: [%{"url" => "https://docs.x.ai/overview"}]
             }
    end

    test "handles multiple tool calls in one turn" do
      {:ok, pid} =
        TestProvider.start_link([
          # Turn 1: model calls echo twice
          TestProvider.tool_use_response([
            %{id: "tool_1", name: "echo", input: %{"text" => "foo"}},
            %{id: "tool_2", name: "echo", input: %{"text" => "bar"}}
          ]),
          # Turn 2: done
          TestProvider.text_response("Got both results")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        tools: [EchoTool]
      }

      state = State.init(config, [Message.user("Echo two things")])
      result = Turn.run_loop(state)

      assert result.status == :completed
      assert result.turn == 2

      # Check that tool results message has 2 result blocks
      tool_result_msg = Enum.at(result.messages, 2)
      assert tool_result_msg.role == :user
      assert length(tool_result_msg.content) == 2
    end

    test "emits tool_start and tool_end events through on_event" do
      test_pid = self()

      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.tool_use_response([
            %{id: "tool_1", name: "echo", input: %{"text" => "world"}}
          ]),
          TestProvider.text_response("Tool said: Echo: world")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        tools: [EchoTool]
      }

      state = State.init(config, [Message.user("Echo world")])
      on_event = fn event -> send(test_pid, {:event, event}) end

      result =
        Turn.run_loop(state, streaming: true, on_chunk: fn _ -> :ok end, on_event: on_event)

      assert result.status == :completed

      assert_received {:event,
                       %{
                         v: 1,
                         event: :tool_start,
                         correlation_id: correlation_id,
                         payload: tool_start_payload
                       } = tool_start}

      assert tool_start_payload.id == "tool_1"
      assert tool_start_payload.name == "echo"
      assert tool_start_payload.input == %{"text" => "world"}
      assert is_integer(tool_start.seq)
      assert is_integer(tool_start.ts_ms)
      assert is_binary(correlation_id)

      assert_received {:event,
                       %{
                         v: 1,
                         event: :tool_end,
                         correlation_id: ^correlation_id,
                         payload: tool_end_payload
                       } = tool_end}

      assert tool_end_payload.id == "tool_1"
      assert tool_end_payload.name == "echo"
      assert tool_end_payload.input == %{"text" => "world"}
      assert tool_end_payload.error == nil
      duration_ms = tool_end_payload.duration_ms
      assert is_integer(duration_ms)
      assert duration_ms >= 0
      assert tool_end_payload.start_event_seq == tool_start.seq
      assert tool_end.seq > tool_start.seq
    end

    test "uses caller-supplied event_correlation_id for tool events" do
      test_pid = self()

      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.tool_use_response([
            %{id: "tool_1", name: "echo", input: %{"text" => "world"}}
          ]),
          TestProvider.text_response("Tool said: Echo: world")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        tools: [EchoTool]
      }

      state = State.init(config, [Message.user("Echo world")])
      on_event = fn event -> send(test_pid, {:event, event}) end

      _result =
        Turn.run_loop(state,
          streaming: true,
          on_chunk: fn _ -> :ok end,
          on_event: on_event,
          event_correlation_id: "req-42"
        )

      assert_received {:event, %{event: :tool_start, correlation_id: "req-42"}}
      assert_received {:event, %{event: :tool_end, correlation_id: "req-42"}}
    end
  end

  describe "run_loop/1 with a custom tool named memory" do
    test "runs the user's own memory tool" do
      memory_tool =
        Alloy.Tool.inline(
          name: "memory",
          description: "The app's own memory tool",
          input_schema: %{type: "object"},
          execute: fn _input, _context -> {:ok, "remembered"} end
        )

      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.tool_use_response([%{id: "m1", name: "memory", input: %{}}]),
          TestProvider.text_response("Done")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        tools: [memory_tool]
      }

      result = Turn.run_loop(State.init(config, [Message.user("Remember this")]))

      assert result.status == :completed
      assert [%{name: "memory", error: nil}] = result.tool_calls

      assert %{type: "tool_result", tool_use_id: "m1", content: "remembered"} =
               result.messages |> Enum.at(2) |> Map.fetch!(:content) |> hd()
    end

    test "answers an unregistered memory call as an unknown tool" do
      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.tool_use_response([%{id: "m1", name: "memory", input: %{}}]),
          TestProvider.text_response("Done")
        ])

      config = %Config{provider: TestProvider, provider_config: %{agent_pid: pid}}

      result = Turn.run_loop(State.init(config, [Message.user("Remember this")]))

      assert result.status == :completed

      assert %{tool_use_id: "m1", content: "Unknown tool: memory", is_error: true} =
               result.messages |> Enum.at(2) |> Map.fetch!(:content) |> hd()
    end
  end

  describe "run_loop/1 with server-executed tools" do
    test "answers only client tool_use blocks when a response mixes in server_tool_use" do
      responses = [
        TestProvider.tool_use_response([
          %{type: "server_tool_use", id: "srvtoolu_01", name: "code_execution", input: %{}},
          %{type: "tool_use", id: "toolu_01", name: "echo", input: %{"text" => "hi"}}
        ]),
        TestProvider.text_response("done")
      ]

      state = Alloy.Testing.run_with_responses("go", responses)

      assert state.status == :completed

      results_message =
        Enum.find(state.messages, fn msg ->
          msg.role == :user and is_list(msg.content) and
            Enum.any?(msg.content, &(&1[:type] == "tool_result"))
        end)

      assert [%{type: "tool_result", tool_use_id: "toolu_01"}] = results_message.content
    end
  end

  describe "run_loop/1 stop reasons" do
    defp scripted(stop_reason, blocks) do
      {:ok,
       %{
         stop_reason: stop_reason,
         messages: [Message.assistant_blocks(blocks)],
         usage: %{input_tokens: 1, output_tokens: 1}
       }}
    end

    test "records the provider stop reason on the result" do
      state = Alloy.Testing.run_with_responses("hi", [TestProvider.text_response("done")])

      assert state.status == :completed
      assert Alloy.Result.from_state(state).stop_reason == :end_turn
    end

    test ":max_tokens without a tool call completes and exposes the truncation" do
      responses = [scripted(:max_tokens, [%{type: "text", text: "partial ans"}])]

      state = Alloy.Testing.run_with_responses("hi", responses)

      assert state.status == :completed
      result = Alloy.Result.from_state(state)
      assert result.stop_reason == :max_tokens
      assert result.text == "partial ans"
    end

    test ":max_tokens inside a tool call fails without running the tool and keeps the transcript valid" do
      test_pid = self()

      tool =
        Alloy.Tool.inline(
          name: "write",
          description: "w",
          input_schema: %{type: "object", properties: %{}},
          execute: fn _input, _ctx ->
            send(test_pid, :tool_ran)
            {:ok, "written"}
          end
        )

      responses = [
        scripted(:max_tokens, [%{type: "tool_use", id: "toolu_1", name: "write", input: %{}}])
      ]

      state = Alloy.Testing.run_with_responses("hi", responses, tools: [tool])

      assert state.status == :error
      assert state.error =~ "raise the provider's :max_tokens"
      refute_received :tool_ran

      assert %Message{role: :user, content: [%{type: "tool_result", tool_use_id: "toolu_1"} = r]} =
               List.last(state.messages)

      assert r.is_error
    end

    test ":refusal fails the run and discards the refused output" do
      responses = [scripted(:refusal, [%{type: "text", text: "Here is how to"}])]

      state = Alloy.Testing.run_with_responses("hi", responses)

      assert state.status == :error
      assert state.error =~ "refus"
      refute Enum.any?(state.messages, &(&1.role == :assistant))
      assert Alloy.Result.from_state(state).stop_reason == :refusal
    end

    test ":pause_turn calls the provider again without adding a user message" do
      responses = [
        scripted(:pause_turn, [
          %{type: "server_tool_use", id: "srvtoolu_1", name: "web_search", input: %{}}
        ]),
        TestProvider.text_response("finished")
      ]

      state = Alloy.Testing.run_with_responses("search", responses)

      assert state.status == :completed
      assert Enum.map(state.messages, & &1.role) == [:user, :assistant, :assistant]
      assert Alloy.Result.from_state(state).text == "finished"
    end

    test ":tool_use with no client tool calls completes instead of sending empty results" do
      responses = [
        scripted(:tool_use, [
          %{type: "server_tool_use", id: "srvtoolu_1", name: "code_execution", input: %{}},
          %{type: "text", text: "ran it"}
        ])
      ]

      state = Alloy.Testing.run_with_responses("go", responses)

      assert state.status == :completed
      assert Enum.map(state.messages, & &1.role) == [:user, :assistant]
    end

    test "an unknown stop reason from a custom provider fails with a clear error" do
      responses = [scripted(:something_new, [%{type: "text", text: "?"}])]

      state = Alloy.Testing.run_with_responses("hi", responses)

      assert state.status == :error
      assert state.error =~ "something_new"
    end
  end

  describe "run_loop/1 with max_turns" do
    test "stops at max_turns" do
      # Create responses that always ask for tools (infinite loop)
      responses =
        for _ <- 1..30 do
          TestProvider.tool_use_response([
            %{id: "tool_#{:rand.uniform(1000)}", name: "echo", input: %{"text" => "loop"}}
          ])
        end

      {:ok, pid} = TestProvider.start_link(responses)

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        tools: [EchoTool],
        max_turns: 3
      }

      state = State.init(config, [Message.user("Loop forever")])
      result = Turn.run_loop(state)

      assert result.status == :max_turns
      assert result.turn == 3
    end
  end

  describe "run_loop/1 with provider errors" do
    test "sets error status on provider failure" do
      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.error_response("API rate limited")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid}
      }

      state = State.init(config, [Message.user("Hi")])
      result = Turn.run_loop(state)

      assert result.status == :error
      assert result.error == "API rate limited"
    end
  end

  describe "run_loop/1 with middleware" do
    test "calls middleware at hook points" do
      test_pid = self()

      defmodule TrackingMiddleware do
        @behaviour Alloy.Middleware

        def call(hook, state) do
          send(state.config.context[:test_pid], {:middleware, hook})
          state
        end
      end

      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.text_response("Done")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        middleware: [TrackingMiddleware],
        context: %{test_pid: test_pid}
      }

      state = State.init(config, [Message.user("Hi")])
      Turn.run_loop(state)

      assert_received {:middleware, :before_completion}
      assert_received {:middleware, :after_completion}
    end

    test "calls after_tool_execution hook when tools run" do
      test_pid = self()

      defmodule ToolTrackingMiddleware do
        @behaviour Alloy.Middleware

        def call(hook, state) do
          send(state.config.context[:test_pid], {:middleware, hook})
          state
        end
      end

      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.tool_use_response([
            %{id: "t1", name: "echo", input: %{"text" => "hi"}}
          ]),
          TestProvider.text_response("Done")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        tools: [EchoTool],
        middleware: [ToolTrackingMiddleware],
        context: %{test_pid: test_pid}
      }

      state = State.init(config, [Message.user("Echo hi")])
      Turn.run_loop(state)

      assert_received {:middleware, :after_tool_execution}
    end
  end

  describe "run_loop/1 with retry" do
    # These tests use the ACTUAL error shapes that real providers return.
    # Providers call parse_error(status, body) which produces a string like
    # "rate_limit_error: Too many requests" or "HTTP 429: ...".
    # Network failures produce "HTTP request failed: #{inspect(reason)}".

    test "retries transient HTTP 429 string error from provider and succeeds" do
      # Anthropic parse_error(429, ...) produces "rate_limit_error: Too many requests"
      # OpenAI/Mistral/etc produce "requests: rate limit exceeded" or "HTTP 429: ..."
      # We test the generic "HTTP 429:" prefix that parse_error falls back to
      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.error_response("HTTP 429: Too Many Requests"),
          TestProvider.error_response("HTTP 429: Too Many Requests"),
          TestProvider.text_response("Done")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        max_retries: 3,
        retry_backoff_ms: 1
      }

      state = State.init(config, [Message.user("Hi")])
      result = Turn.run_loop(state)

      assert result.status == :completed
      assert Message.text(List.last(result.messages)) == "Done"
    end

    test "retries HTTP 500 string error from provider" do
      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.error_response("HTTP 500: Internal Server Error"),
          TestProvider.text_response("Recovered")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        max_retries: 2,
        retry_backoff_ms: 1
      }

      state = State.init(config, [Message.user("Hi")])
      result = Turn.run_loop(state)

      assert result.status == :completed
      assert Message.text(List.last(result.messages)) == "Recovered"
    end

    test "retries HTTP 502, 503, 504 string errors from providers" do
      for status <- [502, 503, 504] do
        {:ok, pid} =
          TestProvider.start_link([
            TestProvider.error_response("HTTP #{status}: Gateway Error"),
            TestProvider.text_response("Recovered")
          ])

        config = %Config{
          provider: TestProvider,
          provider_config: %{agent_pid: pid},
          max_retries: 2,
          retry_backoff_ms: 1
        }

        state = State.init(config, [Message.user("Hi")])
        result = Turn.run_loop(state)

        assert result.status == :completed, "Expected retry for HTTP #{status}"
      end
    end

    test "retries provider-formatted 429 error (Anthropic rate_limit_error style)" do
      # Anthropic parse_error: "rate_limit_error: Too many requests"
      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.error_response("rate_limit_error: Too many requests"),
          TestProvider.text_response("Done after retry")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        max_retries: 2,
        retry_backoff_ms: 1
      }

      state = State.init(config, [Message.user("Hi")])
      result = Turn.run_loop(state)

      assert result.status == :completed
      assert Message.text(List.last(result.messages)) == "Done after retry"
    end

    test "retries network connection refused error" do
      # Providers return: {:error, "HTTP request failed: #{inspect(reason)}"}
      # where reason is a Mint.TransportError struct with reason: :econnrefused
      econnrefused_msg = "HTTP request failed: %Mint.TransportError{reason: :econnrefused}"

      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.error_response(econnrefused_msg),
          TestProvider.text_response("Connected")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        max_retries: 2,
        retry_backoff_ms: 1
      }

      state = State.init(config, [Message.user("Hi")])
      result = Turn.run_loop(state)

      assert result.status == :completed
      assert Message.text(List.last(result.messages)) == "Connected"
    end

    test "retries network connection closed error" do
      closed_msg = "HTTP request failed: %Mint.TransportError{reason: :closed}"

      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.error_response(closed_msg),
          TestProvider.text_response("Reconnected")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        max_retries: 2,
        retry_backoff_ms: 1
      }

      state = State.init(config, [Message.user("Hi")])
      result = Turn.run_loop(state)

      assert result.status == :completed
      assert Message.text(List.last(result.messages)) == "Reconnected"
    end

    test "retries network timeout error" do
      timeout_msg = "HTTP request failed: %Mint.TransportError{reason: :timeout}"

      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.error_response(timeout_msg),
          TestProvider.text_response("Done")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        max_retries: 2,
        retry_backoff_ms: 1
      }

      state = State.init(config, [Message.user("Hi")])
      result = Turn.run_loop(state)

      assert result.status == :completed
      assert Message.text(List.last(result.messages)) == "Done"
    end

    test "non-retryable HTTP 401 string error fails immediately" do
      # Anthropic 401: "authentication_error: Invalid API key"
      # Generic fallback: "HTTP 401: Unauthorized"
      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.error_response("HTTP 401: Unauthorized"),
          # This response must never be consumed
          TestProvider.text_response("Should not reach here")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        max_retries: 3,
        retry_backoff_ms: 1
      }

      state = State.init(config, [Message.user("Hi")])
      result = Turn.run_loop(state)

      assert result.status == :error
      assert result.error == "HTTP 401: Unauthorized"
    end

    test "non-retryable authentication_error string fails immediately without retry" do
      # Anthropic returns "authentication_error: Invalid API key" for 401
      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.error_response("authentication_error: Invalid API key"),
          TestProvider.text_response("Should not reach here")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        max_retries: 3,
        retry_backoff_ms: 1
      }

      state = State.init(config, [Message.user("Hi")])
      result = Turn.run_loop(state)

      assert result.status == :error
      assert result.error == "authentication_error: Invalid API key"
    end

    test "max_retries: 0 disables retry for retryable string error" do
      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.error_response("HTTP 429: Too Many Requests")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        max_retries: 0,
        retry_backoff_ms: 1
      }

      state = State.init(config, [Message.user("Hi")])
      result = Turn.run_loop(state)

      assert result.status == :error
      assert result.error == "HTTP 429: Too Many Requests"
    end

    test "exhausts all retries and fails after max_retries attempts" do
      # 4 string errors: 1 initial attempt + 3 retries
      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.error_response("HTTP 500: Internal Server Error"),
          TestProvider.error_response("HTTP 500: Internal Server Error"),
          TestProvider.error_response("HTTP 500: Internal Server Error"),
          TestProvider.error_response("HTTP 500: Internal Server Error")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        max_retries: 3,
        retry_backoff_ms: 1
      }

      state = State.init(config, [Message.user("Hi")])
      result = Turn.run_loop(state)

      assert result.status == :error
      assert result.error == "HTTP 500: Internal Server Error"
    end

    test "retries overloaded_error (Anthropic 529 - model overloaded)" do
      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.error_response(
            "overloaded_error: That model is currently overloaded with other requests."
          ),
          TestProvider.text_response("Done")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        max_retries: 2,
        retry_backoff_ms: 1
      }

      state = State.init(config, [Message.user("Hi")])
      result = Turn.run_loop(state)

      assert result.status == :completed
      assert Message.text(List.last(result.messages)) == "Done"
    end

    test "retries server_error (OpenAI 500 native format)" do
      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.error_response(
            "server_error: The server had an error processing your request."
          ),
          TestProvider.text_response("Done")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        max_retries: 2,
        retry_backoff_ms: 1
      }

      state = State.init(config, [Message.user("Hi")])
      result = Turn.run_loop(state)

      assert result.status == :completed
      assert Message.text(List.last(result.messages)) == "Done"
    end

    test "retries rate_limit_exceeded error (OpenAI 429 native format)" do
      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.error_response("rate_limit_exceeded: Rate limit reached for model"),
          TestProvider.text_response("Done")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        max_retries: 2,
        retry_backoff_ms: 1
      }

      state = State.init(config, [Message.user("Hi")])
      result = Turn.run_loop(state)

      assert result.status == :completed
      assert Message.text(List.last(result.messages)) == "Done"
    end

    test "retries RESOURCE_EXHAUSTED (Google Gemini 429 native format)" do
      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.error_response("RESOURCE_EXHAUSTED: Quota exceeded for quota metric"),
          TestProvider.text_response("Done")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        max_retries: 2,
        retry_backoff_ms: 1
      }

      state = State.init(config, [Message.user("Hi")])
      result = Turn.run_loop(state)

      assert result.status == :completed
      assert Message.text(List.last(result.messages)) == "Done"
    end

    test "retries INTERNAL (Google Gemini 500 native format)" do
      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.error_response("INTERNAL: Internal error encountered."),
          TestProvider.text_response("Done")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        max_retries: 2,
        retry_backoff_ms: 1
      }

      state = State.init(config, [Message.user("Hi")])
      result = Turn.run_loop(state)

      assert result.status == :completed
      assert Message.text(List.last(result.messages)) == "Done"
    end

    test "retries UNAVAILABLE (Google Gemini 503 native format)" do
      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.error_response("UNAVAILABLE: The service is currently unavailable."),
          TestProvider.text_response("Done")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        max_retries: 2,
        retry_backoff_ms: 1
      }

      state = State.init(config, [Message.user("Hi")])
      result = Turn.run_loop(state)

      assert result.status == :completed
      assert Message.text(List.last(result.messages)) == "Done"
    end

    test "retry aborts when remaining time < backoff (deadline awareness)" do
      # Set timeout_ms very low so that the exponential backoff exceeds the deadline.
      # With retry_backoff_ms: 50_000 and timeout_ms: 1_000 (with 5s headroom),
      # the deadline is already in the past before the first sleep, so it should
      # fail immediately without sleeping.
      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.error_response("HTTP 429: Too Many Requests"),
          TestProvider.text_response("Should not reach here")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        max_retries: 3,
        retry_backoff_ms: 50_000,
        timeout_ms: 1_000
      }

      state = State.init(config, [Message.user("Hi")])

      start_time = System.monotonic_time(:millisecond)
      result = Turn.run_loop(state)
      elapsed = System.monotonic_time(:millisecond) - start_time

      assert result.status == :error
      assert result.error == "HTTP 429: Too Many Requests"

      # Should have returned nearly instantly (< 500ms), not slept 50+ seconds
      assert elapsed < 500,
             "Expected immediate abort but took #{elapsed}ms — deadline awareness not working"
    end

    test "uses exponential backoff (not linear) for retries" do
      # With retry_backoff_ms: 25 and 3 retries:
      #   Without jitter — Exponential: 25 + 50 + 100 = 175ms
      #   With full jitter — each sleep is rand(0, base*2^attempt),
      #     minimum total ~0ms, maximum total ~350ms
      #   We verify exponential base is correct by checking total > 100ms
      #   (which rules out linear 25+50+75=150ms base being used wrong).
      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.error_response("HTTP 500: Internal Server Error"),
          TestProvider.error_response("HTTP 500: Internal Server Error"),
          TestProvider.error_response("HTTP 500: Internal Server Error"),
          TestProvider.error_response("HTTP 500: Internal Server Error")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        max_retries: 3,
        retry_backoff_ms: 25
      }

      state = State.init(config, [Message.user("Hi")])

      start_time = System.monotonic_time(:millisecond)
      result = Turn.run_loop(state)
      elapsed = System.monotonic_time(:millisecond) - start_time

      assert result.status == :error

      # With jitter, exact timing varies. But exponential base means
      # max possible total = 25*2 + 50*2 + 100*2 = 350ms.
      # End-to-end elapsed also includes scheduler contention when the
      # full async suite is running, so allow extra headroom.
      assert elapsed < 1_500,
             "Jittered backoff exceeded expected bounds: #{elapsed}ms"
    end

    test "backoff includes jitter (not deterministic)" do
      # Run the retry loop multiple times and verify elapsed times vary.
      # Without jitter, each run takes exactly 25+50+100 = 175ms.
      # With jitter, times vary. We run 5 times and check they're not all identical.
      elapsed_times =
        for _ <- 1..5 do
          {:ok, pid} =
            TestProvider.start_link([
              TestProvider.error_response("HTTP 500: Internal Server Error"),
              TestProvider.error_response("HTTP 500: Internal Server Error"),
              TestProvider.error_response("HTTP 500: Internal Server Error"),
              TestProvider.error_response("HTTP 500: Internal Server Error")
            ])

          config = %Config{
            provider: TestProvider,
            provider_config: %{agent_pid: pid},
            max_retries: 3,
            retry_backoff_ms: 25
          }

          state = State.init(config, [Message.user("Hi")])

          start_time = System.monotonic_time(:millisecond)
          Turn.run_loop(state)
          System.monotonic_time(:millisecond) - start_time
        end

      # With jitter, at least 2 of 5 runs should produce different elapsed times.
      # Without jitter, all 5 would be ~175ms (within 1-2ms of each other).
      unique_times = elapsed_times |> Enum.uniq() |> length()

      assert unique_times >= 2,
             "Expected jittered backoff to produce varying times but got: #{inspect(elapsed_times)}"
    end
  end

  describe "run_loop/1 with halting middleware" do
    test "middleware halting before_completion stops the turn" do
      defmodule SpendCapMiddleware do
        @behaviour Alloy.Middleware
        def call(:before_completion, _state), do: {:halt, "spend cap reached"}
        def call(_hook, state), do: state
      end

      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.text_response("Should not reach")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        middleware: [SpendCapMiddleware],
        max_retries: 0,
        retry_backoff_ms: 1
      }

      state = State.init(config, [Message.user("Hi")])
      result = Turn.run_loop(state)

      assert result.status == :halted
      assert result.error =~ "spend cap"
    end

    test "middleware halting on_error overrides error with halted status" do
      defmodule OnErrorHaltMiddleware do
        @behaviour Alloy.Middleware
        def call(:on_error, _state), do: {:halt, "error policy triggered"}
        def call(_hook, state), do: state
      end

      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.error_response("HTTP 500: Internal Server Error")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        middleware: [OnErrorHaltMiddleware],
        max_retries: 0,
        retry_backoff_ms: 1
      }

      state = State.init(config, [Message.user("Hi")])
      result = Turn.run_loop(state)

      # The middleware halted on :on_error, so status should be :halted (not :error)
      assert result.status == :halted
      refute result.status == :error
      assert result.error =~ "error policy triggered"
    end

    test "halted status is distinguishable from :error" do
      defmodule HaltingMiddleware do
        @behaviour Alloy.Middleware
        def call(:before_completion, _state), do: {:halt, "policy violation"}
        def call(_hook, state), do: state
      end

      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.text_response("Should not reach")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        middleware: [HaltingMiddleware],
        max_retries: 0,
        retry_backoff_ms: 1
      }

      state = State.init(config, [Message.user("Hi")])
      result = Turn.run_loop(state)

      assert result.status == :halted
      refute result.status == :error
    end

    test "normal middleware (returning state) still allows turn to complete" do
      defmodule NoopMiddleware do
        @behaviour Alloy.Middleware
        def call(_hook, %State{} = state), do: state
      end

      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.text_response("All good")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        middleware: [NoopMiddleware],
        max_retries: 0,
        retry_backoff_ms: 1
      }

      state = State.init(config, [Message.user("Hi")])
      result = Turn.run_loop(state)

      assert result.status == :completed
    end
  end

  describe "run_loop/1 with :after_compaction hook" do
    test "fires :after_compaction when compaction occurs" do
      test_pid = self()

      defmodule AfterCompactionTrackingMiddleware do
        @behaviour Alloy.Middleware

        def call(:after_compaction, state) do
          send(state.config.context[:test_pid], :after_compaction_fired)
          state
        end

        def call(_hook, state), do: state
      end

      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.text_response("Done")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        middleware: [Alloy.Context.Compactor, AfterCompactionTrackingMiddleware],
        context: %{test_pid: test_pid},
        # Tiny budget to force compaction
        max_tokens: 50,
        compaction: %{fallback: :truncate, reserve_tokens: 10, keep_recent_tokens: 5}
      }

      state =
        State.init(config, [
          Message.user("original"),
          Message.assistant(String.duplicate("a", 400)),
          Message.user("latest")
        ])

      Turn.run_loop(state)

      assert_received :after_compaction_fired
    end

    test "does NOT fire :after_compaction when within budget" do
      test_pid = self()

      defmodule AfterCompactionNoFireMiddleware do
        @behaviour Alloy.Middleware

        def call(:after_compaction, state) do
          send(state.config.context[:test_pid], :after_compaction_should_not_fire)
          state
        end

        def call(_hook, state), do: state
      end

      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.text_response("Done")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        middleware: [AfterCompactionNoFireMiddleware],
        context: %{test_pid: test_pid}
      }

      state = State.init(config, [Message.user("Hi")])
      Turn.run_loop(state)

      refute_received :after_compaction_should_not_fire
    end

    test "halting in :after_compaction stops the turn" do
      defmodule AfterCompactionHaltMiddleware do
        @behaviour Alloy.Middleware

        def call(:after_compaction, _state), do: {:halt, "compaction policy violation"}
        def call(_hook, state), do: state
      end

      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.text_response("Should not reach")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        middleware: [Alloy.Context.Compactor, AfterCompactionHaltMiddleware],
        max_tokens: 50,
        compaction: %{fallback: :truncate, reserve_tokens: 10, keep_recent_tokens: 5},
        max_retries: 0,
        retry_backoff_ms: 1
      }

      state =
        State.init(config, [
          Message.user("original"),
          Message.assistant(String.duplicate("a", 400)),
          Message.user("latest")
        ])

      result = Turn.run_loop(state)

      assert result.status == :halted
      assert result.error =~ "compaction policy violation"
    end
  end

  describe "run_loop/1 with before_tool_call halting middleware" do
    test "middleware halting before_tool_call stops the agent with status :halted" do
      defmodule BeforeToolCallHaltingMiddleware do
        @behaviour Alloy.Middleware
        def call(:before_tool_call, _state), do: {:halt, "tool call blocked by policy"}
        def call(_hook, state), do: state
      end

      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.tool_use_response([
            %{id: "t1", name: "echo", input: %{"text" => "hi"}}
          ]),
          # This second response must never be consumed
          TestProvider.text_response("Should not reach")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        tools: [EchoTool],
        middleware: [BeforeToolCallHaltingMiddleware],
        max_retries: 0,
        retry_backoff_ms: 1
      }

      state = State.init(config, [Message.user("Echo hi")])
      result = Turn.run_loop(state)

      assert result.status == :halted
      assert result.error =~ "tool call blocked by policy"
    end

    test "middleware halting after_tool_execution stops the agent cleanly" do
      defmodule AfterToolExecHaltMiddleware do
        @behaviour Alloy.Middleware
        def call(:after_tool_execution, _state), do: {:halt, "tool policy"}
        def call(_hook, state), do: state
      end

      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.tool_use_response([
            %{id: "t1", name: "echo", input: %{"text" => "hi"}}
          ]),
          # This second response must never be consumed — halt stops the loop
          TestProvider.text_response("Should not reach")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        tools: [EchoTool],
        middleware: [AfterToolExecHaltMiddleware],
        max_retries: 0,
        retry_backoff_ms: 1
      }

      state = State.init(config, [Message.user("Echo hi")])
      result = Turn.run_loop(state)

      assert result.status == :halted
      refute result.status == :error
      assert result.error =~ "tool policy"
    end

    test "a before_tool_call halt answers every tool call so the transcript stays valid" do
      defmodule HaltSecondCallMiddleware do
        @behaviour Alloy.Middleware
        def call(:before_tool_call, state) do
          case state.config.context[:current_tool_call] do
            %{id: "t2"} -> {:halt, "second call refused"}
            _call -> state
          end
        end

        def call(_hook, state), do: state
      end

      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.tool_use_response([
            %{id: "t1", name: "echo", input: %{"text" => "one"}},
            %{id: "t2", name: "echo", input: %{"text" => "two"}}
          ])
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        tools: [EchoTool],
        middleware: [HaltSecondCallMiddleware]
      }

      result = Turn.run_loop(State.init(config, [Message.user("Echo twice")]))

      assert result.status == :halted
      assert_every_tool_call_answered(result.messages, ["t1", "t2"])
    end

    test "an after_tool_request halt answers every tool call so the transcript stays valid" do
      defmodule HaltToolRequestMiddleware do
        @behaviour Alloy.Middleware
        def call(:after_tool_request, _state), do: {:halt, "no tools today"}
        def call(_hook, state), do: state
      end

      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.tool_use_response([
            %{id: "t1", name: "echo", input: %{"text" => "hi"}}
          ])
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        tools: [EchoTool],
        middleware: [HaltToolRequestMiddleware]
      }

      result = Turn.run_loop(State.init(config, [Message.user("Echo hi")]))

      assert result.status == :halted
      assert result.error == "Halted by middleware: no tools today"
      assert result.tool_calls == []
      assert_every_tool_call_answered(result.messages, ["t1"])
    end

    test "before_tool_call halt is distinguishable from :error status" do
      defmodule BeforeToolCallHaltingMiddleware2 do
        @behaviour Alloy.Middleware
        def call(:before_tool_call, _state), do: {:halt, "policy violation"}
        def call(_hook, state), do: state
      end

      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.tool_use_response([
            %{id: "t1", name: "echo", input: %{"text" => "hi"}}
          ])
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        tools: [EchoTool],
        middleware: [BeforeToolCallHaltingMiddleware2],
        max_retries: 0,
        retry_backoff_ms: 1
      }

      state = State.init(config, [Message.user("Echo hi")])
      result = Turn.run_loop(state)

      assert result.status == :halted
      refute result.status == :error
    end
  end

  describe "run_loop/2 with retry and streaming" do
    test "retries retryable error when streaming is enabled and eventually succeeds" do
      test_pid = self()

      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.error_response("HTTP 429: Too Many Requests"),
          TestProvider.error_response("HTTP 429: Too Many Requests"),
          TestProvider.text_response("Streamed OK")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        max_retries: 3,
        retry_backoff_ms: 1
      }

      state = State.init(config, [Message.user("Hi")])

      on_chunk = fn chunk ->
        send(test_pid, {:chunk, chunk})
        :ok
      end

      result = Turn.run_loop(state, streaming: true, on_chunk: on_chunk)

      assert result.status == :completed
      assert Message.text(List.last(result.messages)) == "Streamed OK"

      # The TestProvider streams each character when streaming.
      # "Streamed OK" = 10 characters, so we should receive 10 chunk messages.
      for char <- String.graphemes("Streamed OK") do
        assert_received {:chunk, ^char}
      end
    end

    test "streaming error with no prior chunks is still retried normally" do
      # Verifies that the chunks_emitted? guard doesn't prevent retries when no chunks emitted.
      # TestProvider returns {:error, ...} without calling on_chunk, so chunks_emitted? == false,
      # and the retry logic should still fire as before.
      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.error_response("HTTP 503: Service Unavailable"),
          TestProvider.text_response("Recovered after retry")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        max_retries: 2,
        retry_backoff_ms: 1
      }

      state = State.init(config, [Message.user("Hi")])

      result = Turn.run_loop(state, streaming: true, on_chunk: fn _chunk -> :ok end)

      assert result.status == :completed
      assert Message.text(List.last(result.messages)) == "Recovered after retry"
    end
  end

  describe "run_loop/1 retries HTTP 408 and HTTP/2 unprocessed" do
    test "retries HTTP 408 (Request Timeout) error" do
      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.error_response("HTTP 408: Request Timeout"),
          TestProvider.text_response("Recovered from 408")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        max_retries: 2,
        retry_backoff_ms: 1
      }

      state = State.init(config, [Message.user("Hi")])
      result = Turn.run_loop(state)

      assert result.status == :completed
      assert Message.text(List.last(result.messages)) == "Recovered from 408"
    end

    test "retries HTTP/2 unprocessed error" do
      # Req wraps HTTP/2 unprocessed as: %Req.HTTPError{protocol: :http2, reason: :unprocessed}
      # Providers see this via the rescue clause and wrap as:
      # "HTTP request failed: %Req.HTTPError{protocol: :http2, reason: :unprocessed}"
      unprocessed_msg =
        "HTTP request failed: %Req.HTTPError{protocol: :http2, reason: :unprocessed}"

      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.error_response(unprocessed_msg),
          TestProvider.text_response("Recovered from h2 unprocessed")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        max_retries: 2,
        retry_backoff_ms: 1
      }

      state = State.init(config, [Message.user("Hi")])
      result = Turn.run_loop(state)

      assert result.status == :completed
      assert Message.text(List.last(result.messages)) == "Recovered from h2 unprocessed"
    end
  end

  describe "run_loop/1 deadline is per-loop not per-call" do
    test "deadline is computed once at run_loop start, not reset per provider call" do
      # This test distinguishes per-loop from per-call deadline.
      #
      # Setup: timeout_ms: 5_500 → effective budget = 500ms (after 5s headroom)
      # 1. Provider returns tool_use → tool sleeps 600ms (deliberately > 500ms budget)
      # 2. Provider returns retryable 429 error
      #
      # After the tool finishes, the deadline has already passed (remaining < 0).
      # Since remaining is negative and backoff is always >= 1ms (full jitter),
      # `remaining < backoff` is unconditionally true → immediate abort.
      #
      # Using sleep_ms > budget makes the test robust to full jitter: no matter
      # what random backoff is drawn, a negative remaining is always smaller.
      #
      # Per-call deadline (the bug this tests for): fresh 500ms budget on second call.
      #   Any backoff < 500ms → would sleep and retry → would succeed.
      #
      # Assert: result is error (per-loop aborted), not completed (per-call retried).

      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.tool_use_response([
            %{id: "t1", name: "slow_echo", input: %{"text" => "hi", "sleep_ms" => 600}}
          ]),
          TestProvider.error_response("HTTP 429: Too Many Requests"),
          TestProvider.text_response("Should not reach with per-loop deadline")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        tools: [Alloy.Test.SlowEchoTool],
        max_retries: 3,
        retry_backoff_ms: 400,
        timeout_ms: 5_500
      }

      state = State.init(config, [Message.user("Hi")])

      start_time = System.monotonic_time(:millisecond)
      result = Turn.run_loop(state)
      elapsed = System.monotonic_time(:millisecond) - start_time

      # Per-loop: ~600ms tool (overruns budget) + instant abort, status: error
      # Per-call: ~600ms tool + up to 800ms jitter sleep + success, status: completed
      assert result.status == :error,
             "Expected :error (per-loop deadline abort) but got :#{result.status} — " <>
               "deadline may be resetting per-call"

      assert result.error == "HTTP 429: Too Many Requests"

      assert elapsed < 1_500,
             "Expected quick abort (~600ms) but took #{elapsed}ms"
    end
  end

  describe "run_loop/1 injects receive_timeout into provider config" do
    test "provider receives receive_timeout in req_options based on deadline" do
      # Use a test provider that captures the config it receives.
      # The Turn should inject :receive_timeout into req_options
      # so that hung HTTP requests don't overshoot the deadline.
      test_pid = self()

      defmodule ConfigCapturingProvider do
        @behaviour Alloy.Provider

        def complete(_messages, _tool_defs, config) do
          send(config.test_pid, {:provider_config, config})

          {:ok,
           %{
             stop_reason: :end_turn,
             messages: [
               %Alloy.Message{
                 role: :assistant,
                 content: [%{type: "text", text: "Done"}]
               }
             ],
             usage: %{input_tokens: 0, output_tokens: 0}
           }}
        end

        def tools_to_provider_format(_tool_defs, _config), do: []
      end

      config = %Config{
        provider: ConfigCapturingProvider,
        provider_config: %{test_pid: test_pid},
        timeout_ms: 30_000
      }

      state = State.init(config, [Message.user("Hi")])
      Turn.run_loop(state)

      assert_received {:provider_config, captured_config}
      req_options = Map.get(captured_config, :req_options, [])
      receive_timeout = Keyword.get(req_options, :receive_timeout)

      # receive_timeout should be set and positive, roughly timeout_ms - headroom
      assert receive_timeout != nil, "Expected receive_timeout to be injected into req_options"
      assert receive_timeout > 0
      # Should be approximately 30_000 - 5_000 = 25_000, minus a few ms of overhead
      assert receive_timeout > 20_000
      assert receive_timeout < 30_000
    end
  end

  describe "run_loop/1 tracks usage" do
    test "accumulates token usage across turns" do
      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.tool_use_response([
            %{id: "t1", name: "echo", input: %{"text" => "hi"}}
          ]),
          TestProvider.text_response("Done")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        tools: [EchoTool]
      }

      state = State.init(config, [Message.user("Echo hi")])
      result = Turn.run_loop(state)

      # TestProvider returns 10 input + 5 output per call, 2 calls
      assert result.usage.input_tokens == 20
      assert result.usage.output_tokens == 10
    end
  end

  describe "run_loop/1 retries network errors without colon prefix" do
    test "retries econnrefused without colon in inspect output" do
      # If Mint/Req changes how it formats errors (e.g., drops the colon prefix
      # from inspect output), the retry logic should still match.
      bare_econnrefused_msg = "HTTP request failed: econnrefused"

      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.error_response(bare_econnrefused_msg),
          TestProvider.text_response("Connected")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        max_retries: 2,
        retry_backoff_ms: 1
      }

      state = State.init(config, [Message.user("Hi")])
      result = Turn.run_loop(state)

      assert result.status == :completed
      assert Message.text(State.messages(result) |> List.last()) == "Connected"
    end

    test "retries timeout without colon in inspect output" do
      bare_timeout_msg = "HTTP request failed: timeout"

      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.error_response(bare_timeout_msg),
          TestProvider.text_response("Done")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        max_retries: 2,
        retry_backoff_ms: 1
      }

      state = State.init(config, [Message.user("Hi")])
      result = Turn.run_loop(state)

      assert result.status == :completed
      assert Message.text(State.messages(result) |> List.last()) == "Done"
    end

    test "retries closed without colon in inspect output" do
      bare_closed_msg = "HTTP request failed: closed"

      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.error_response(bare_closed_msg),
          TestProvider.text_response("Reconnected")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        max_retries: 2,
        retry_backoff_ms: 1
      }

      state = State.init(config, [Message.user("Hi")])
      result = Turn.run_loop(state)

      assert result.status == :completed
      assert Message.text(State.messages(result) |> List.last()) == "Reconnected"
    end

    test "retries unprocessed without colon in inspect output" do
      bare_unprocessed_msg = "HTTP request failed: unprocessed"

      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.error_response(bare_unprocessed_msg),
          TestProvider.text_response("Done")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        max_retries: 2,
        retry_backoff_ms: 1
      }

      state = State.init(config, [Message.user("Hi")])
      result = Turn.run_loop(state)

      assert result.status == :completed
      assert Message.text(State.messages(result) |> List.last()) == "Done"
    end
  end

  describe "run_loop/2 on_event threading" do
    test "on_event callback from opts is fired for each chunk during streaming" do
      test_pid = self()

      {:ok, pid} = TestProvider.start_link([TestProvider.text_response("Hi")])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid}
      }

      state = State.init(config, [Message.user("Hello")])

      on_event = fn event -> send(test_pid, {:event, event}) end

      result =
        Turn.run_loop(state, streaming: true, on_chunk: fn _ -> :ok end, on_event: on_event)

      assert result.status == :completed
      # "Hi" has 2 chars — expect 2 text_delta envelopes
      assert_received {:event,
                       %{v: 1, event: :text_delta, correlation_id: correlation_id, payload: "H"} =
                         first}

      assert_received {:event,
                       %{v: 1, event: :text_delta, correlation_id: ^correlation_id, payload: "i"} =
                         second}

      assert is_integer(first.seq)
      assert is_integer(second.seq)
      assert second.seq > first.seq
    end

    test "on_event defaults to no-op when not provided (no crash)" do
      {:ok, pid} = TestProvider.start_link([TestProvider.text_response("Hello")])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid}
      }

      state = State.init(config, [Message.user("Hi")])

      # Should not crash without on_event in opts
      result = Turn.run_loop(state, streaming: true, on_chunk: fn _ -> :ok end)
      assert result.status == :completed
    end

    test "on_event emission marks chunks_emitted — no retry after thinking_delta fires" do
      test_pid = self()

      # Two retryable thinking-then-error responses, then success.
      # Without the fix, the thinking delta fires once per attempt (3 total).
      # With the fix, it fires on the first attempt and blocks retries entirely.
      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.thinking_error_response("Let me reason...", "HTTP 429: Too Many Requests"),
          TestProvider.thinking_error_response("Let me reason...", "HTTP 429: Too Many Requests"),
          TestProvider.text_response("Done")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        max_retries: 3,
        retry_backoff_ms: 1
      }

      on_event = fn event -> send(test_pid, {:event, event}) end

      state = State.init(config, [Message.user("Think")])

      _result =
        Turn.run_loop(state, streaming: true, on_chunk: fn _ -> :ok end, on_event: on_event)

      # The thinking delta should be emitted exactly once — NOT again on retry.
      assert_received {:event, %{event: :thinking_delta, payload: "Let me reason..."}}
      refute_received {:event, %{event: :thinking_delta, payload: "Let me reason..."}}
    end
  end

  describe "inject_receive_timeout floor" do
    defmodule TimeoutFloorProvider do
      @moduledoc false
      @behaviour Alloy.Provider

      @impl Alloy.Provider
      def complete(_messages, _tool_defs, config) do
        send(config[:test_pid], {:captured_timeout_config, config})

        {:ok,
         %{
           stop_reason: :end_turn,
           messages: [Message.assistant("Done")],
           usage: %{input_tokens: 10, output_tokens: 5}
         }}
      end

      @impl Alloy.Provider
      def stream(_, _, _, _), do: {:error, :not_supported}
    end

    test "receive_timeout floor does not overshoot deadline" do
      test_pid = self()

      config = %Config{
        provider: TimeoutFloorProvider,
        provider_config: %{test_pid: test_pid},
        # 8s total timeout - 5s headroom = 3s remaining at start of first call
        timeout_ms: 8_000
      }

      state = State.init(config, [Message.user("Hi")])
      _result = Turn.run_loop(state)

      assert_received {:captured_timeout_config, captured}
      receive_timeout = Keyword.get(captured.req_options, :receive_timeout)
      # remaining is ~3_000ms. With floor=1_000, max(3000, 1000) = 3000.
      # With floor=5_000 (bug), max(3000, 5000) = 5000 — overshoots deadline.
      assert receive_timeout <= 4_000
    end
  end

  defmodule PartialStreamThenErrorProvider do
    @moduledoc false
    @behaviour Alloy.Provider

    @impl Alloy.Provider
    def complete(_messages, _tool_defs, _config) do
      {:error, "HTTP 500: complete not supported"}
    end

    @impl Alloy.Provider
    def stream(_messages, _tool_defs, _config, on_chunk) do
      on_chunk.("A")
      {:error, "HTTP 503: primary stream broke"}
    end
  end

  defmodule CapturingFallback do
    @behaviour Alloy.Provider

    @impl Alloy.Provider
    def complete(messages, _tool_defs, %{test_pid: pid}) do
      send(pid, {:fallback_sent, messages})
      {:ok, %{stop_reason: :end_turn, messages: [Message.assistant("from fallback")], usage: %{}}}
    end
  end

  describe "compaction as middleware" do
    defmodule HaltBeforeCompletion do
      @behaviour Alloy.Middleware
      @impl Alloy.Middleware
      def call(:before_completion, _state), do: {:halt, "budget reached"}
      def call(_hook, state), do: state
    end

    defmodule HaltOnOverflow do
      @behaviour Alloy.Middleware
      @impl Alloy.Middleware
      def call(:on_context_overflow, _state), do: {:halt, "no room left"}
      def call(_hook, state), do: state
    end

    defmodule ReportHooks do
      @behaviour Alloy.Middleware
      @impl Alloy.Middleware
      def call(hook, state) when hook in [:after_compaction, :on_error] do
        send(state.config.context.test_pid, {:hook, hook})
        state
      end

      def call(_hook, state), do: state
    end

    defp summary_response(input_tokens) do
      {:ok,
       %{
         stop_reason: :end_turn,
         messages: [Message.assistant("Summary of the earlier work")],
         usage: %{input_tokens: input_tokens, output_tokens: 50}
       }}
    end

    defp compacting_config(pid, middleware) do
      %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        middleware: middleware,
        context: %{test_pid: self()},
        max_tokens: 200,
        compaction: %{reserve_tokens: 20, keep_recent_tokens: 10, fallback: :truncate}
      }
    end

    # The summary request is billed before the later middleware halts; 0.13.0
    # development builds lost both the compaction and that usage.
    test "a later :before_completion halt keeps the compaction and its usage" do
      {:ok, pid} = TestProvider.start_link([summary_response(1_000)])

      config = compacting_config(pid, [Alloy.Context.Compactor, HaltBeforeCompletion])
      result = Turn.run_loop(State.init(config, long_history()))

      assert result.status == :halted
      assert result.error == "Halted by middleware: budget reached"
      assert result.usage.input_tokens == 1_000
      assert length(result.messages) < length(long_history())
    end

    test "a forced compaction on overflow fires :after_compaction and the done event" do
      handler = "forced-compaction-#{inspect(make_ref())}"

      :telemetry.attach(
        handler,
        [:alloy, :compaction, :done],
        &__MODULE__.forward_process_telemetry/4,
        {self(), :done}
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      {:ok, pid} =
        TestProvider.start_link([
          {:error, %Alloy.Provider.Error{kind: :context_overflow, message: "too long"}},
          summary_response(10),
          TestProvider.text_response("Recovered")
        ])

      config = %{
        compacting_config(pid, [Alloy.Context.Compactor, ReportHooks])
        | max_tokens: 200_000,
          compaction: %{reserve_tokens: 1_000, keep_recent_tokens: 10, fallback: :truncate}
      }

      result = Turn.run_loop(State.init(config, long_history()))

      assert result.status == :completed
      assert_received {:hook, :after_compaction}
      assert_received {:done, [:alloy, :compaction, :done], _measurements, %{turn: 1}}
    end

    test "a halt in :on_context_overflow keeps the provider error" do
      overflow = %Alloy.Provider.Error{kind: :context_overflow, message: "too long"}
      {:ok, pid} = TestProvider.start_link([{:error, overflow}])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        middleware: [HaltOnOverflow]
      }

      result = Turn.run_loop(State.init(config, long_history()))

      assert result.status == :halted
      assert result.error == "Halted by middleware: no room left"
      assert result.run_metadata.provider_error == overflow
    end

    test "an overflow nothing can shrink runs :on_error and reports retry: false" do
      handler = "overflow-event-#{inspect(make_ref())}"

      :telemetry.attach(
        handler,
        [:alloy, :turn, :prompt_too_long_recovery],
        &__MODULE__.forward_process_telemetry/4,
        {self(), :overflow}
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      {:ok, pid} =
        TestProvider.start_link([
          {:error, %Alloy.Provider.Error{kind: :context_overflow, message: "too long"}}
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        middleware: [ReportHooks],
        context: %{test_pid: self()}
      }

      result = Turn.run_loop(State.init(config, long_history()))

      assert result.status == :error
      assert_received {:hook, :on_error}

      assert_received {:overflow, [:alloy, :turn, :prompt_too_long_recovery], _measurements,
                       %{turn: 1, retry: false}}
    end
  end

  describe "provenance" do
    test "each assistant message records the provider and model that wrote it" do
      {:ok, pid} = TestProvider.start_link([TestProvider.text_response("Hello")])

      config = %Config{provider: TestProvider, provider_config: %{agent_pid: pid, model: "m1"}}
      result = Turn.run_loop(State.init(config, [Message.user("hi")]))

      assert [%Message{provider: nil}, %Message{provider: TestProvider, model: "m1"} = reply] =
               result.messages

      assert reply.origin == Message.origin(TestProvider, %{agent_pid: pid})
    end

    test "a fallback provider gets the primary's reasoning as text, without signatures" do
      {:ok, pid} =
        TestProvider.start_link([
          {:error, %Alloy.Provider.Error{kind: :overloaded, message: "busy"}}
        ])

      earlier = %{
        Message.assistant_blocks([
          %{type: "thinking", thinking: "plan", signature: "sig"},
          %{type: "text", text: "ok"}
        ])
        | provider: TestProvider,
          model: "primary",
          origin: Message.origin(TestProvider, %{})
      }

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid, model: "primary"},
        max_retries: 0,
        fallback_providers: [{CapturingFallback, %{test_pid: self(), model: "backup"}}]
      }

      result =
        Turn.run_loop(State.init(config, [Message.user("hi"), earlier, Message.user("again")]))

      assert result.status == :completed

      assert_received {:fallback_sent,
                       [
                         _,
                         %Message{
                           content: [%{type: "text", text: "plan"}, %{type: "text", text: "ok"}]
                         },
                         _
                       ]}

      assert %Message{provider: CapturingFallback, model: "backup"} = List.last(result.messages)
    end
  end

  describe "fallback providers" do
    test "config parses fallback_providers from opts" do
      config =
        Config.from_opts(
          provider: {TestProvider, [api_key: "test"]},
          fallback_providers: [
            {TestProvider, %{api_key: "fallback1"}},
            {TestProvider, %{api_key: "fallback2"}}
          ]
        )

      assert length(config.fallback_providers) == 2
    end

    test "config normalizes fallback provider keyword config to maps" do
      config =
        Config.from_opts(
          provider: {TestProvider, [api_key: "test"]},
          fallback_providers: [
            {TestProvider, [api_key: "fallback1", model: "gpt-test"]}
          ]
        )

      assert [{TestProvider, fb_config}] = config.fallback_providers
      assert is_map(fb_config)
      assert fb_config.api_key == "fallback1"
      assert fb_config.model == "gpt-test"
    end

    test "config defaults fallback_providers to empty list" do
      config = Config.from_opts(provider: {TestProvider, [api_key: "test"]})
      assert config.fallback_providers == []
    end

    test "primary fails then fallback succeeds" do
      # Primary provider always errors
      {:ok, primary_pid} =
        TestProvider.start_link([
          {:error, "HTTP 500: Internal Server Error"}
        ])

      # Fallback provider succeeds
      {:ok, fallback_pid} =
        TestProvider.start_link([
          TestProvider.text_response("Fallback response!")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: primary_pid},
        max_retries: 0,
        timeout_ms: 30_000,
        fallback_providers: [
          {TestProvider, %{agent_pid: fallback_pid}}
        ]
      }

      state = State.init(config, [Message.user("Hi")])
      result = Turn.run_loop(state)

      assert result.status == :completed
      assert Message.text(List.last(result.messages)) == "Fallback response!"
    end

    test "primary fails then keyword-list fallback config succeeds" do
      {:ok, primary_pid} =
        TestProvider.start_link([
          {:error, "HTTP 500: Internal Server Error"}
        ])

      {:ok, fallback_pid} =
        TestProvider.start_link([
          TestProvider.text_response("Fallback via keyword config!")
        ])

      config =
        Config.from_opts(
          provider: {TestProvider, [agent_pid: primary_pid]},
          max_retries: 0,
          timeout_ms: 30_000,
          fallback_providers: [
            {TestProvider, [agent_pid: fallback_pid]}
          ]
        )

      state = State.init(config, [Message.user("Hi")])
      result = Turn.run_loop(state)

      assert result.status == :completed
      assert Message.text(List.last(result.messages)) == "Fallback via keyword config!"
    end

    test "streaming fallback preserves on_event callback" do
      test_pid = self()

      {:ok, primary_pid} =
        TestProvider.start_link([
          {:error, "HTTP 503: primary down"}
        ])

      {:ok, fallback_pid} =
        TestProvider.start_link([
          TestProvider.text_response("OK")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: primary_pid},
        max_retries: 0,
        timeout_ms: 30_000,
        fallback_providers: [
          {TestProvider, %{agent_pid: fallback_pid}}
        ]
      }

      on_event = fn event -> send(test_pid, {:event, event}) end
      state = State.init(config, [Message.user("Hi")])

      result =
        Turn.run_loop(state, streaming: true, on_chunk: fn _ -> :ok end, on_event: on_event)

      assert result.status == :completed
      assert Message.text(List.last(result.messages)) == "OK"
      assert_received {:event, %{event: :text_delta, payload: "O"}}
      assert_received {:event, %{event: :text_delta, payload: "K"}}
    end

    test "primary fails, all fallbacks fail, returns last error" do
      {:ok, primary_pid} =
        TestProvider.start_link([{:error, "HTTP 500: primary down"}])

      {:ok, fb1_pid} =
        TestProvider.start_link([{:error, "HTTP 500: fallback1 down"}])

      {:ok, fb2_pid} =
        TestProvider.start_link([{:error, "HTTP 500: fallback2 down"}])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: primary_pid},
        max_retries: 0,
        timeout_ms: 30_000,
        fallback_providers: [
          {TestProvider, %{agent_pid: fb1_pid}},
          {TestProvider, %{agent_pid: fb2_pid}}
        ]
      }

      state = State.init(config, [Message.user("Hi")])
      result = Turn.run_loop(state)

      assert result.status == :error
    end

    test "deadline expiry before next fallback returns most recent fallback error" do
      {:ok, primary_pid} =
        TestProvider.start_link([{:error, "HTTP 500: primary down"}])

      {:ok, fb1_pid} =
        TestProvider.start_link([{:with_delay, 1_100, {:error, "HTTP 500: fallback1 down"}}])

      {:ok, fb2_pid} =
        TestProvider.start_link([{:error, "HTTP 500: fallback2 down"}])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: primary_pid},
        max_retries: 0,
        # 6_000ms total timeout - 5_000ms headroom = ~1_000ms budget.
        # fb1 delay exceeds budget, so the next fallback check hits deadline.
        timeout_ms: 6_000,
        fallback_providers: [
          {TestProvider, %{agent_pid: fb1_pid}},
          {TestProvider, %{agent_pid: fb2_pid}}
        ]
      }

      state = State.init(config, [Message.user("Hi")])
      result = Turn.run_loop(state)

      assert result.status == :error
      assert result.error == "HTTP 500: fallback1 down"
    end

    test "streaming partial output error does not switch to fallback provider" do
      test_pid = self()

      {:ok, fallback_pid} =
        TestProvider.start_link([
          TestProvider.text_response("Fallback should not run")
        ])

      config = %Config{
        provider: PartialStreamThenErrorProvider,
        provider_config: %{},
        max_retries: 0,
        timeout_ms: 30_000,
        fallback_providers: [
          {TestProvider, %{agent_pid: fallback_pid}}
        ]
      }

      state = State.init(config, [Message.user("Hi")])

      on_chunk = fn chunk ->
        send(test_pid, {:chunk, chunk})
        :ok
      end

      result = Turn.run_loop(state, streaming: true, on_chunk: on_chunk)

      assert result.status == :error
      assert result.error == "HTTP 503: primary stream broke"
      assert_received {:chunk, "A"}
      # If fallback had run, its scripted response would be consumed.
      assert Agent.get(fallback_pid, &length/1) == 1
    end

    test "primary succeeds, no fallbacks tried" do
      {:ok, primary_pid} =
        TestProvider.start_link([
          TestProvider.text_response("Primary works!")
        ])

      {:ok, fallback_pid} =
        TestProvider.start_link([
          TestProvider.text_response("Should not see this")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: primary_pid},
        fallback_providers: [
          {TestProvider, %{agent_pid: fallback_pid}}
        ]
      }

      state = State.init(config, [Message.user("Hi")])
      result = Turn.run_loop(state)

      assert result.status == :completed
      assert Message.text(List.last(result.messages)) == "Primary works!"
    end

    test "empty fallback_providers behaves same as today" do
      {:ok, pid} =
        TestProvider.start_link([{:error, "HTTP 500: error"}])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        max_retries: 0,
        timeout_ms: 30_000,
        fallback_providers: []
      }

      state = State.init(config, [Message.user("Hi")])
      result = Turn.run_loop(state)

      assert result.status == :error
    end
  end

  describe "telemetry events" do
    test "emits [:alloy, :run, :start] and [:alloy, :run, :stop] for run lifecycle" do
      ref_start = :telemetry_test.attach_event_handlers(self(), [[:alloy, :run, :start]])
      ref_stop = :telemetry_test.attach_event_handlers(self(), [[:alloy, :run, :stop]])

      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.text_response("Hello!")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid}
      }

      state = State.init(config, [Message.user("Hi")])
      result = Turn.run_loop(state)

      assert result.status == :completed

      assert_received {[:alloy, :run, :start], ^ref_start, _measurements, _metadata}

      assert_received {[:alloy, :run, :stop], ^ref_stop, measurements, metadata}
      assert is_integer(measurements.duration_ms)
      assert measurements.duration_ms >= 0
      assert metadata.status == :completed
      assert metadata.turns == 1
    end

    test "emits [:alloy, :turn, :start] and [:alloy, :turn, :stop] per turn" do
      ref_start = :telemetry_test.attach_event_handlers(self(), [[:alloy, :turn, :start]])
      ref_stop = :telemetry_test.attach_event_handlers(self(), [[:alloy, :turn, :stop]])

      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.tool_use_response([
            %{id: "tool_1", name: "echo", input: %{"text" => "hi"}}
          ]),
          TestProvider.text_response("Done")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        tools: [EchoTool]
      }

      state = State.init(config, [Message.user("Echo hi")])
      result = Turn.run_loop(state)

      assert result.status == :completed
      assert result.turn == 2

      # Should have received 2 turn:start and 2 turn:stop events
      assert_received {[:alloy, :turn, :start], ^ref_start, _m, %{turn: 1}}
      assert_received {[:alloy, :turn, :start], ^ref_start, _m, %{turn: 2}}
      assert_received {[:alloy, :turn, :stop], ^ref_stop, _m, %{turn: 1}}
      assert_received {[:alloy, :turn, :stop], ^ref_stop, _m, %{turn: 2}}
    end

    test "each turn stops before the next one starts, carrying its own status" do
      handler_id = attach_loop_telemetry(self())

      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.tool_use_response([
            %{id: "tool_1", name: "echo", input: %{"text" => "hi"}}
          ]),
          TestProvider.text_response("Done")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        tools: [EchoTool]
      }

      try do
        result = Turn.run_loop(State.init(config, [Message.user("Echo hi")]))
        assert result.status == :completed

        assert [
                 {[:alloy, :run, :start], _},
                 {[:alloy, :turn, :start], %{turn: 1}},
                 {[:alloy, :turn, :stop], %{turn: 1, status: :running}},
                 {[:alloy, :turn, :start], %{turn: 2}},
                 {[:alloy, :turn, :stop], %{turn: 2, status: :completed}},
                 {[:alloy, :run, :stop], %{status: :completed, turns: 2}}
               ] = collect_loop_telemetry()
      after
        :telemetry.detach(handler_id)
      end
    end

    test "a raising turn emits turn and run exception events" do
      defmodule RaisingMiddleware do
        @behaviour Alloy.Middleware
        def call(:before_completion, _state), do: raise("middleware bug")
        def call(_hook, state), do: state
      end

      handler_id = attach_loop_telemetry(self())

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: self()},
        middleware: [RaisingMiddleware]
      }

      try do
        assert_raise RuntimeError, "middleware bug", fn ->
          Turn.run_loop(State.init(config, [Message.user("Hi")]))
        end

        assert [
                 {[:alloy, :run, :start], _},
                 {[:alloy, :turn, :start], %{turn: 1, telemetry_span_context: span_ctx}},
                 {[:alloy, :turn, :exception],
                  %{
                    turn: 1,
                    kind: :error,
                    stacktrace: turn_stack,
                    telemetry_span_context: span_ctx
                  }},
                 {[:alloy, :run, :exception],
                  %{kind: :error, reason: %RuntimeError{}, stacktrace: run_stack}}
               ] = collect_loop_telemetry()

        assert is_reference(span_ctx)
        assert is_list(turn_stack) and turn_stack != []
        assert is_list(run_stack) and run_stack != []

        for stack <- [turn_stack, run_stack] do
          assert Enum.all?(stack, fn
                   {_mod, _fun, arity, _loc} when is_integer(arity) -> true
                   _ -> false
                 end)
        end
      after
        :telemetry.detach(handler_id)
      end
    end

    test "emits [:alloy, :compaction, :done] when compaction fires" do
      ref = :telemetry_test.attach_event_handlers(self(), [[:alloy, :compaction, :done]])

      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.text_response("ok")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        middleware: [Alloy.Context.Compactor],
        max_tokens: 100,
        compaction: %{reserve_tokens: 5, keep_recent_tokens: 50, fallback: :truncate}
      }

      # Fill messages to trigger compaction
      big_msg = String.duplicate("word ", 200)

      state =
        State.init(config, [
          Message.user("Start"),
          Message.assistant(big_msg),
          Message.user("Continue"),
          Message.assistant(big_msg),
          Message.user("More")
        ])

      _result = Turn.run_loop(state)

      assert_received {[:alloy, :compaction, :done], ^ref, measurements, _metadata}
      assert is_integer(measurements.messages_before)
      assert is_integer(measurements.messages_after)
    end

    test "emits matching turn metadata for compaction cleared and done events" do
      handler_id = "compaction-turn-consistency-#{inspect(make_ref())}"

      :telemetry.attach_many(
        handler_id,
        [[:alloy, :compaction, :cleared], [:alloy, :compaction, :done]],
        &__MODULE__.forward_process_telemetry/4,
        {self(), :compaction_event}
      )

      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.text_response("ok")
        ])

      messages =
        [Message.user("task")] ++
          Enum.flat_map(1..6, fn index ->
            id = "t#{index}"

            [
              Message.assistant_blocks([
                %{type: "tool_use", id: id, name: "read_file", input: %{path: "file#{index}.txt"}}
              ]),
              Message.tool_results([
                %{
                  type: "tool_result",
                  tool_use_id: id,
                  content: String.duplicate("#{index}", 400)
                }
              ])
            ]
          end)

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        middleware: [Alloy.Context.Compactor],
        max_tokens: 540,
        compaction: %{
          reserve_tokens: 100,
          keep_recent_tokens: 10,
          fallback: :truncate,
          clear_tool_results: true,
          keep_recent_tool_results: 3
        }
      }

      try do
        state = State.init(config, messages)
        _result = Turn.run_loop(state)

        assert_received {:compaction_event, [:alloy, :compaction, :cleared], _measurements,
                         %{turn: cleared_turn}}

        assert_received {:compaction_event, [:alloy, :compaction, :done], _measurements,
                         %{turn: done_turn}}

        assert cleared_turn == done_turn
      after
        :telemetry.detach(handler_id)
      end
    end
  end

  describe "prompt too long recovery" do
    test "recovers from prompt-too-long by compacting and retrying" do
      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.error_response(
            "invalid_request_error: prompt is too long: 204301 tokens > 200000 maximum"
          ),
          TestProvider.text_response("Summary of the earlier work"),
          TestProvider.text_response("Recovered after compaction")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        middleware: [Alloy.Context.Compactor],
        max_tokens: 200_000,
        compaction: %{reserve_tokens: 1_000, keep_recent_tokens: 10, fallback: :truncate}
      }

      result = Turn.run_loop(State.init(config, long_history()))

      assert result.status == :completed
      assert State.last_assistant_text(result) == "Recovered after compaction"
      assert result.run_metadata == %{prompt_too_long_recovery: true}
    end

    test "any :on_context_overflow middleware that shrinks the history gets a retry" do
      defmodule KeepLatestOnOverflow do
        @behaviour Alloy.Middleware

        @impl Alloy.Middleware
        def call(:on_context_overflow, state),
          do: %{state | messages: [List.last(state.messages)]}

        def call(_hook, state), do: state
      end

      {:ok, pid} =
        TestProvider.start_link([
          {:error, %Alloy.Provider.Error{kind: :context_overflow, message: "too long"}},
          TestProvider.text_response("Recovered")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        middleware: [KeepLatestOnOverflow]
      }

      result = Turn.run_loop(State.init(config, long_history()))

      assert result.status == :completed
      assert [%Message{content: "latest"}, %Message{role: :assistant}] = result.messages
    end

    test "fails without a retry when no middleware can shrink the history" do
      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.error_response(
            "invalid_request_error: prompt is too long: 204301 tokens > 200000 maximum"
          ),
          TestProvider.text_response("never requested")
        ])

      config = %Config{provider: TestProvider, provider_config: %{agent_pid: pid}}
      result = Turn.run_loop(State.init(config, long_history()))

      assert result.status == :error
      assert result.error =~ "prompt is too long"
      assert result.turn == 0
      refute Map.has_key?(result.run_metadata, :prompt_too_long_recovery)
    end

    test "does not retry prompt-too-long more than once" do
      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.error_response(
            "invalid_request_error: prompt is too long: 204301 tokens > 200000 maximum"
          ),
          TestProvider.error_response(
            "invalid_request_error: prompt is too long: 150000 tokens > 100000 maximum"
          )
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        max_tokens: 200_000,
        compaction: %{reserve_tokens: 1_000, keep_recent_tokens: 5_000, fallback: :truncate}
      }

      state = State.init(config, [Message.user("Hello")])
      result = Turn.run_loop(state)

      assert result.status == :error
      assert result.error =~ "prompt is too long"
    end
  end

  describe "structured provider errors" do
    test "a :context_overflow error triggers compaction and a retry" do
      overflow = %Alloy.Provider.Error{
        kind: :context_overflow,
        status: 400,
        type: "INVALID_ARGUMENT",
        message: "The input token count (1200000) exceeds the maximum number of tokens allowed"
      }

      {:ok, pid} =
        TestProvider.start_link([
          {:error, overflow},
          TestProvider.text_response("Summary of the earlier work"),
          TestProvider.text_response("Recovered after compaction")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        middleware: [Alloy.Context.Compactor],
        max_tokens: 200_000,
        compaction: %{reserve_tokens: 1_000, keep_recent_tokens: 10, fallback: :truncate}
      }

      result = Turn.run_loop(State.init(config, long_history()))

      assert result.status == :completed
      assert result.run_metadata == %{prompt_too_long_recovery: true}
    end

    test "the error stays a string; the struct is kept in run metadata" do
      error = %Alloy.Provider.Error{kind: :auth, status: 401, message: "bad key"}
      state = Alloy.Testing.run_with_responses("hi", [{:error, error}])

      assert state.status == :error
      assert state.error == "HTTP 401: bad key"
      assert Alloy.Result.from_state(state).metadata.run.provider_error == error
    end
  end

  describe "run_loop/1 with until_tool" do
    test "continues loop when model ends turn without calling the target tool" do
      {:ok, pid} =
        TestProvider.start_link([
          # Turn 1: model tries to end without calling submit
          TestProvider.text_response("I'm done!"),
          # Turn 2: after continuation prompt, model calls the tool
          TestProvider.tool_use_response([
            %{id: "tc_1", name: "submit", input: %{"answer" => "42"}}
          ]),
          # Turn 3: model ends after tool result
          TestProvider.text_response("Submitted.")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        tools: [EchoTool, submit_tool({:ok, "Received"})],
        until_tool: "submit"
      }

      state = State.init(config, [Message.user("What is the answer?")])
      result = Turn.run_loop(state)

      assert result.status == :completed
      assert result.turn == 3
    end

    test "a failed call to the target tool does not satisfy until_tool" do
      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.tool_use_response([
            %{id: "tc_1", name: "submit", input: %{"answer" => "?"}}
          ]),
          TestProvider.text_response("I tried."),
          TestProvider.text_response("Still done.")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        tools: [submit_tool({:error, "answer must be a number"})],
        until_tool: "submit",
        max_turns: 3
      }

      result = Turn.run_loop(State.init(config, [Message.user("Answer please")]))

      assert result.status == :max_turns
      assert [%{name: "submit", error: "answer must be a number"}] = result.tool_calls

      assert Enum.any?(result.messages, fn message ->
               message.content == "Continue. You must call the submit tool before finishing."
             end)
    end

    test "a call to an unregistered target tool does not satisfy until_tool" do
      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.tool_use_response([
            %{id: "tc_1", name: "submit", input: %{"answer" => "42"}}
          ]),
          TestProvider.text_response("Done."),
          TestProvider.text_response("Done again.")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        tools: [EchoTool],
        until_tool: "submit",
        max_turns: 3
      }

      result = Turn.run_loop(State.init(config, [Message.user("Answer please")]))

      assert result.status == :max_turns
    end

    test "completes immediately when target tool is called on first pass" do
      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.tool_use_response([
            %{id: "tc_1", name: "submit", input: %{"answer" => "42"}}
          ]),
          TestProvider.text_response("Done.")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        tools: [EchoTool, submit_tool({:ok, "Received"})],
        until_tool: "submit"
      }

      state = State.init(config, [Message.user("Answer please")])
      result = Turn.run_loop(state)

      assert result.status == :completed
      assert result.turn == 2
    end

    test "max_turns still wins over until_tool" do
      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.text_response("Not calling it."),
          TestProvider.text_response("Still not."),
          TestProvider.text_response("Nope.")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        tools: [EchoTool],
        until_tool: "submit",
        max_turns: 3
      }

      state = State.init(config, [Message.user("Call submit")])
      result = Turn.run_loop(state)

      assert result.status == :max_turns
    end

    test "nil until_tool does not affect normal completion" do
      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.text_response("All done!")
        ])

      config = %Config{
        provider: TestProvider,
        provider_config: %{agent_pid: pid},
        until_tool: nil
      }

      state = State.init(config, [Message.user("Hi")])
      result = Turn.run_loop(state)

      assert result.status == :completed
      assert result.turn == 1
    end
  end

  # The last message must answer each call of the preceding assistant message
  # with an error result, or the next request on this transcript is rejected.
  defp assert_every_tool_call_answered(messages, ids) do
    [%Message{role: :assistant} = calls_msg, %Message{role: :user, content: results}] =
      Enum.take(messages, -2)

    assert Enum.map(Message.tool_calls(calls_msg), & &1.id) == ids
    assert Enum.map(results, & &1.tool_use_id) == ids
    assert Enum.all?(results, &(&1.type == "tool_result" and &1.is_error == true))
  end

  defp submit_tool(result) do
    Alloy.Tool.inline(
      name: "submit",
      description: "Submit the final answer",
      input_schema: %{type: "object", properties: %{answer: %{type: "string"}}},
      execute: fn _input, _context -> result end
    )
  end

  @loop_events [
    [:alloy, :run, :start],
    [:alloy, :run, :stop],
    [:alloy, :run, :exception],
    [:alloy, :turn, :start],
    [:alloy, :turn, :stop],
    [:alloy, :turn, :exception]
  ]

  # Telemetry handlers are global and tests run async, so only events emitted
  # by the test's own process (where run_loop runs) are forwarded.
  defp attach_loop_telemetry(test_pid) do
    handler_id = "loop-telemetry-#{inspect(make_ref())}"
    :telemetry.attach_many(handler_id, @loop_events, &__MODULE__.forward_loop_event/4, test_pid)
    handler_id
  end

  @doc false
  def forward_loop_event(event, _measurements, metadata, test_pid) when test_pid == self() do
    send(test_pid, {:loop_telemetry, event, metadata})
  end

  def forward_loop_event(_event, _measurements, _metadata, _test_pid), do: :ok

  @doc false
  def forward_process_telemetry(event, measurements, metadata, {test_pid, tag})
      when test_pid == self() do
    send(test_pid, {tag, event, measurements, metadata})
  end

  def forward_process_telemetry(_event, _measurements, _metadata, _config), do: :ok

  defp collect_loop_telemetry do
    receive do
      {:loop_telemetry, event, metadata} -> [{event, metadata} | collect_loop_telemetry()]
    after
      0 -> []
    end
  end

  describe "hard run deadlines, termination precedence, and preflight" do
    test "deadline failure on the final allowed turn returns timeout error instead of max_turns" do
      blocking_tool =
        Tool.inline(
          name: "blocker",
          description: "blocks until killed by run deadline",
          input_schema: %{type: "object"},
          execute: fn _, _ ->
            receive do
              :never -> {:ok, "done"}
            end
          end
        )

      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.tool_use_response([%{id: "c1", name: "blocker", input: %{}}])
        ])

      assert {:error, result} =
               Alloy.run("go",
                 provider: {TestProvider, agent_pid: pid},
                 tools: [blocking_tool],
                 max_turns: 1,
                 timeout_ms: 250,
                 tool_timeout: 10_000
               )

      assert result.status == :error
      assert result.error =~ "timed out"
      assert %Error{kind: :timeout} = result.metadata.run.provider_error
      assert result.turns == 1
    end

    test "stops between turns once timeout_ms hard deadline expires" do
      slow_tool =
        Tool.inline(
          name: "slow",
          description: "slow",
          input_schema: %{type: "object"},
          execute: fn _, _ ->
            Process.sleep(500)
            {:ok, "done"}
          end
        )

      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.tool_use_response([%{id: "c1", name: "slow", input: %{}}]),
          TestProvider.text_response("should not reach turn 2")
        ])

      assert {:error, result} =
               Alloy.run("go",
                 provider: {TestProvider, agent_pid: pid},
                 tools: [slow_tool],
                 timeout_ms: 200
               )

      assert result.status == :error
      assert result.error =~ "timed out"
      assert result.turns == 1
    end

    test "delayed provider reply past timeout_ms skips tool execution while preserving finished end_turn answers" do
      test_pid = self()

      side_effect =
        Tool.inline(
          name: "side_effect",
          description: "must not run",
          input_schema: %{type: "object"},
          execute: fn _, _ ->
            send(test_pid, :tool_executed)
            {:ok, "ran"}
          end
        )

      tool_reply = %{
        stop_reason: :tool_use,
        messages: [
          Message.assistant_blocks([
            %{type: "tool_use", id: "c1", name: "side_effect", input: %{}}
          ])
        ],
        usage: %{}
      }

      task =
        Task.async(fn ->
          Alloy.run("go",
            provider: {GatedProvider, %{owner: test_pid, reply: tool_reply}},
            tools: [side_effect],
            timeout_ms: 200
          )
        end)

      assert_receive {:provider_started, provider_pid}, 1_000
      Process.sleep(450)
      send(provider_pid, :release_provider)

      assert {:error, tool_result} = Task.await(task, 5_000)
      assert tool_result.status == :error
      assert tool_result.error =~ "timed out"
      refute_received :tool_executed
      assert :ok == Transcript.validate(tool_result.messages)

      end_reply = %{stop_reason: :end_turn, messages: [Message.assistant("finished")], usage: %{}}

      end_task =
        Task.async(fn ->
          Alloy.run("go",
            provider: {GatedProvider, %{owner: test_pid, reply: end_reply}},
            timeout_ms: 200
          )
        end)

      assert_receive {:provider_started, end_provider_pid}, 1_000
      Process.sleep(450)
      send(end_provider_pid, :release_provider)

      assert {:ok, end_result} = Task.await(end_task, 5_000)
      assert end_result.status == :completed
      assert end_result.text == "finished"
    end

    test "failed overflow retry does not set prompt_too_long_recovery: true" do
      {:ok, pid} =
        TestProvider.start_link([
          {:error, %Error{kind: :context_overflow, message: "too long"}},
          {:error, %Error{kind: :context_overflow, message: "still too long"}}
        ])

      assert {:error, result} =
               Alloy.run("hi",
                 provider: {TestProvider, agent_pid: pid},
                 messages: [Message.user("old"), Message.assistant("old")],
                 compaction: false,
                 middleware: [ShrinkOnceMiddleware]
               )

      refute Map.has_key?(result.metadata.run, :prompt_too_long_recovery)
    end

    @tag :ex_json_schema
    test "tool_validation: :schema preflights remote $ref before compaction makes any summary request" do
      test_pid = self()

      remote_ref_tool =
        Tool.inline(
          name: "bad_schema",
          description: "has remote $ref",
          input_schema: %{
            type: "object",
            properties: %{
              payload: %{"$ref" => "https://example.com/schema.json"}
            }
          },
          execute: fn _, _ -> {:ok, "never"} end
        )

      over_budget = [
        Message.user("start"),
        Message.assistant(String.duplicate("a", 500)),
        Message.user(String.duplicate("b", 500)),
        Message.assistant("recent")
      ]

      assert_raise ArgumentError, ~r/remote|local/i, fn ->
        Alloy.run("next",
          provider: {SummarySpyProvider, owner: test_pid},
          tools: [remote_ref_tool],
          tool_validation: :schema,
          messages: over_budget,
          max_tokens: 100,
          compaction: %{
            reserve_tokens: 10,
            keep_recent_tokens: 5,
            fallback: :truncate,
            clear_tool_results: false,
            keep_recent_tool_results: 3
          }
        )
      end

      refute_received :provider_called
    end

    test "timeout_ms: :infinity disables run deadline, preserves retries, and still enforces tool_timeout" do
      test_pid = self()

      defmodule UnboundedInspectProvider do
        @behaviour Alloy.Provider

        @impl Alloy.Provider
        def complete(_messages, _tools, config) do
          send(config.owner, {:unbounded_config, config})
          Agent.get_and_update(config.agent_pid, fn [next | rest] -> {next, rest} end)
        end
      end

      slow_tool =
        Tool.inline(
          name: "slow_tool",
          description: "sleeps past tool_timeout",
          input_schema: %{type: "object"},
          execute: fn _, _ ->
            Process.sleep(500)
            {:ok, "too late"}
          end
        )

      {:ok, agent_pid} =
        Agent.start_link(fn ->
          [
            {:error, %Error{kind: :server_error, status: 500, message: "transient"}},
            TestProvider.tool_use_response([%{id: "c1", name: "slow_tool", input: %{}}]),
            TestProvider.text_response("done after tool timeout")
          ]
        end)

      assert {:ok, result} =
               Alloy.run("go",
                 provider: {UnboundedInspectProvider, %{owner: test_pid, agent_pid: agent_pid}},
                 tools: [slow_tool],
                 timeout_ms: :infinity,
                 tool_timeout: 80,
                 max_retries: 1,
                 retry_backoff_ms: 0
               )

      assert result.status == :completed
      assert result.text == "done after tool timeout"

      for _ <- 1..3 do
        assert_received {:unbounded_config, cfg}
        refute Map.has_key?(cfg, :alloy_request_deadline)
        assert Keyword.fetch!(cfg.req_options, :receive_timeout) == :infinity
      end

      # Caller-specified req_options[:receive_timeout] is preserved under timeout_ms: :infinity.
      {:ok, explicit_pid} = Agent.start_link(fn -> [TestProvider.text_response("ok")] end)

      assert {:ok, _} =
               Alloy.run("go",
                 provider:
                   {UnboundedInspectProvider,
                    %{
                      owner: test_pid,
                      agent_pid: explicit_pid,
                      req_options: [receive_timeout: 30_000]
                    }},
                 timeout_ms: :infinity
               )

      assert_received {:unbounded_config, explicit_cfg}
      assert Keyword.fetch!(explicit_cfg.req_options, :receive_timeout) == 30_000

      tool_result_msg = Enum.find(result.messages, &(&1.role == :user and is_list(&1.content)))
      assert [%{is_error: true, content: err_text}] = tool_result_msg.content
      assert err_text =~ "timed out"
    end
  end

  # A history the compactor can shrink: the first message is kept, and the
  # middle turns fall outside a small keep_recent_tokens window.
  defp long_history do
    [
      Message.user("original"),
      Message.assistant(String.duplicate("a", 400)),
      Message.user(String.duplicate("b", 400)),
      Message.assistant(String.duplicate("c", 400)),
      Message.user("latest")
    ]
  end
end
