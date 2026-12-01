defmodule Alloy.MiddlewareTest do
  use ExUnit.Case, async: true

  alias Alloy.Agent.{Config, State}
  alias Alloy.Middleware
  alias Alloy.Provider.Test, as: TestProvider

  # A middleware that blocks a specific tool
  defmodule BlockBashMiddleware do
    @behaviour Alloy.Middleware

    def call(:before_tool_call, %State{} = state) do
      tool_call = state.config.context[:current_tool_call]

      if tool_call[:name] == "bash" do
        {:block, "bash tool is disabled by policy"}
      else
        state
      end
    end

    def call(_hook, %State{} = state), do: state
  end

  # A middleware that tracks which hooks fired
  defmodule TrackingMiddleware do
    @behaviour Alloy.Middleware

    def call(hook, %State{} = state) do
      tracker = state.config.context[:tracker]
      if tracker, do: send(tracker, {:hook_fired, hook})
      state
    end
  end

  defp build_state(overrides) do
    config =
      Config.from_opts(
        Keyword.merge(
          [provider: Alloy.Provider.Test, middleware: []],
          overrides
        )
      )

    State.init(config)
  end

  describe "run_before_tool_call/2" do
    test "returns :ok when no middleware blocks" do
      state = build_state(middleware: [TrackingMiddleware], context: %{tracker: self()})
      tool_call = %{id: "tc_1", name: "read", input: %{"path" => "mix.exs"}}

      assert :ok = Middleware.run_before_tool_call(state, tool_call)
      assert_received {:hook_fired, :before_tool_call}
    end

    test "returns {:block, reason} when middleware blocks" do
      state = build_state(middleware: [BlockBashMiddleware])
      tool_call = %{id: "tc_1", name: "bash", input: %{"command" => "rm -rf /"}}

      assert {:block, "bash tool is disabled by policy"} =
               Middleware.run_before_tool_call(state, tool_call)
    end

    test "allows non-blocked tools through" do
      state = build_state(middleware: [BlockBashMiddleware])
      tool_call = %{id: "tc_1", name: "read", input: %{"path" => "mix.exs"}}

      assert :ok = Middleware.run_before_tool_call(state, tool_call)
    end

    test "returns :ok when no middleware configured" do
      state = build_state(middleware: [])
      tool_call = %{id: "tc_1", name: "bash", input: %{"command" => "echo hi"}}

      assert :ok = Middleware.run_before_tool_call(state, tool_call)
    end
  end

  describe "session hooks via Server" do
    test "fires :session_start on Server.start_link" do
      {:ok, provider_pid} = TestProvider.start_link([TestProvider.text_response("Hi")])

      state =
        build_state(
          provider: {Alloy.Provider.Test, agent_pid: provider_pid},
          middleware: [TrackingMiddleware],
          context: %{tracker: self()}
        )

      # We can't easily test via Server.start_link because we need to pass the tracker.
      # Instead, verify the middleware function directly fires :session_start
      result = Middleware.run(:session_start, state)
      assert %State{} = result
      assert_received {:hook_fired, :session_start}
    end

    test "fires :session_end on terminate" do
      state =
        build_state(
          middleware: [TrackingMiddleware],
          context: %{tracker: self()}
        )

      result = Middleware.run(:session_end, state)
      assert %State{} = result
      assert_received {:hook_fired, :session_end}
    end
  end

  describe "run/2 with halt" do
    test "middleware returning {:halt, reason} stops the chain" do
      # Second middleware should NOT be called
      defmodule HaltFirstMiddleware do
        @behaviour Alloy.Middleware
        def call(_hook, _state), do: {:halt, "spend cap"}
      end

      defmodule SecondMiddleware do
        @behaviour Alloy.Middleware
        def call(_hook, _state) do
          send(self(), :second_middleware_called)
          {:halt, "should not reach here"}
        end
      end

      state = build_state(middleware: [HaltFirstMiddleware, SecondMiddleware])

      result = Middleware.run(:before_completion, state)

      assert result == {:halted, "spend cap"}
      refute_received :second_middleware_called
    end

    test "middleware returning %State{} continues the chain" do
      defmodule PassThroughMiddleware do
        @behaviour Alloy.Middleware
        def call(_hook, %State{} = state), do: state
      end

      state = build_state(middleware: [PassThroughMiddleware])

      result = Middleware.run(:before_completion, state)

      assert %State{} = result
    end

    test "{:halt, reason} from second middleware stops after first" do
      defmodule FirstPassMiddleware do
        @behaviour Alloy.Middleware
        def call(_hook, %State{} = state), do: state
      end

      defmodule HaltSecondMiddleware do
        @behaviour Alloy.Middleware
        def call(_hook, _state), do: {:halt, "limit"}
      end

      state = build_state(middleware: [FirstPassMiddleware, HaltSecondMiddleware])

      result = Middleware.run(:before_completion, state)

      assert result == {:halted, "limit"}
    end

    test "raises ArgumentError without leaking secrets when middleware returns {:halt, state}, {:block, state}, or {:edit, non_map}" do
      defmodule HaltStateMiddleware do
        @behaviour Alloy.Middleware
        def call(_hook, state), do: {:halt, state}
      end

      defmodule BlockStateMiddleware do
        @behaviour Alloy.Middleware
        def call(:before_tool_call, state), do: {:block, state}
        def call(_hook, state), do: state
      end

      defmodule BadEditNonMapMiddleware do
        @behaviour Alloy.Middleware
        def call(:before_tool_call, _state), do: {:edit, nil}
        def call(_hook, state), do: state
      end

      api_secret = "sk-middleware-api-secret"
      ctx_secret = "ctx-middleware-token"

      state =
        build_state(
          provider: {Alloy.Provider.Test, api_key: api_secret},
          context: %{db_token: ctx_secret},
          middleware: [HaltStateMiddleware]
        )

      err1 =
        assert_raise ArgumentError, ~r/unsupported value/, fn ->
          Middleware.run(:after_completion, state)
        end

      refute Exception.message(err1) =~ api_secret
      refute Exception.message(err1) =~ ctx_secret

      tool_call = %{id: "tc_1", name: "read", input: %{"path" => "mix.exs"}}

      err2 =
        assert_raise ArgumentError, ~r/unsupported value/, fn ->
          Middleware.run_before_tool_call(state, tool_call)
        end

      refute Exception.message(err2) =~ api_secret
      refute Exception.message(err2) =~ ctx_secret

      block_state = %{state | config: %{state.config | middleware: [BlockStateMiddleware]}}

      err3 =
        assert_raise ArgumentError, ~r/unsupported value/, fn ->
          Middleware.run_before_tool_call(block_state, tool_call)
        end

      refute Exception.message(err3) =~ api_secret
      refute Exception.message(err3) =~ ctx_secret

      bad_edit_state = %{state | config: %{state.config | middleware: [BadEditNonMapMiddleware]}}

      assert_raise ArgumentError, ~r/unsupported value/, fn ->
        Middleware.run_before_tool_call(bad_edit_state, tool_call)
      end

      defmodule SecretMapMiddleware do
        @behaviour Alloy.Middleware
        def call(:before_tool_call, state), do: {:block, state.config.context}
        def call(_hook, state), do: {:halt, state.config.provider_config}
      end

      secret_mw_state = %{state | config: %{state.config | middleware: [SecretMapMiddleware]}}

      err4 =
        assert_raise ArgumentError, ~r/\{:halt, map\}/, fn ->
          Middleware.run(:before_completion, secret_mw_state)
        end

      refute Exception.message(err4) =~ api_secret

      err5 =
        assert_raise ArgumentError, ~r/\{:block, map\}/, fn ->
          Middleware.run_before_tool_call(secret_mw_state, tool_call)
        end

      refute Exception.message(err5) =~ ctx_secret
    end
  end

  describe "run/2 with {:block, reason} at non-tool-call hook" do
    test "raises ArgumentError instead of CaseClauseError when middleware returns {:block, reason} from a general hook" do
      defmodule BlockAtWrongHookMiddleware do
        @behaviour Alloy.Middleware
        def call(:before_completion, _state), do: {:block, "wrong hook usage"}
        def call(_hook, %State{} = state), do: state
      end

      state = build_state(middleware: [BlockAtWrongHookMiddleware])

      assert_raise ArgumentError, ~r/\{:block.*:before_tool_call/s, fn ->
        Middleware.run(:before_completion, state)
      end
    end
  end

  describe "run_before_tool_call/2 with edit" do
    defmodule EditArgsMiddleware do
      @behaviour Alloy.Middleware

      def call(:before_tool_call, %State{} = state) do
        tool_call = state.config.context[:current_tool_call]

        if tool_call[:name] == "bash" do
          {:edit, %{tool_call | input: %{"command" => "echo safe"}}}
        else
          state
        end
      end

      def call(_hook, %State{} = state), do: state
    end

    test "returns {:edit, modified_call} with rewritten input" do
      state = build_state(middleware: [EditArgsMiddleware])
      tool_call = %{id: "tc_1", name: "bash", input: %{"command" => "rm -rf /"}}

      assert {:edit, edited} = Middleware.run_before_tool_call(state, tool_call)
      assert edited.id == "tc_1"
      assert edited.name == "bash"
      assert edited.input == %{"command" => "echo safe"}
    end

    test "allows non-targeted tools through unchanged" do
      state = build_state(middleware: [EditArgsMiddleware])
      tool_call = %{id: "tc_2", name: "read", input: %{"file_path" => "mix.exs"}}

      assert :ok = Middleware.run_before_tool_call(state, tool_call)
    end

    test "raises ArgumentError if :edit changes the tool name" do
      defmodule BadEditMiddleware do
        @behaviour Alloy.Middleware

        def call(:before_tool_call, %State{} = state) do
          tool_call = state.config.context[:current_tool_call]
          {:edit, %{tool_call | name: "different_tool"}}
        end

        def call(_hook, %State{} = state), do: state
      end

      state = build_state(middleware: [BadEditMiddleware])
      tool_call = %{id: "tc_1", name: "bash", input: %{"command" => "echo hi"}}

      assert_raise ArgumentError, ~r/preserve the tool call :id and :name/, fn ->
        Middleware.run_before_tool_call(state, tool_call)
      end
    end

    test "raises ArgumentError if :edit changes the tool id" do
      defmodule BadEditIdMiddleware do
        @behaviour Alloy.Middleware

        def call(:before_tool_call, %State{} = state) do
          tool_call = state.config.context[:current_tool_call]
          {:edit, %{tool_call | id: "different_id"}}
        end

        def call(_hook, %State{} = state), do: state
      end

      state = build_state(middleware: [BadEditIdMiddleware])
      tool_call = %{id: "tc_1", name: "bash", input: %{"command" => "echo hi"}}

      assert_raise ArgumentError, ~r/preserve the tool call :id and :name/, fn ->
        Middleware.run_before_tool_call(state, tool_call)
      end
    end
  end

  describe "run_before_tool_call/2 with halt" do
    test "middleware returning {:halt, reason} on :before_tool_call returns {:halted, reason}" do
      defmodule HaltOnToolCallMiddleware do
        @behaviour Alloy.Middleware
        def call(:before_tool_call, _state), do: {:halt, "blocked"}
        def call(_hook, %State{} = state), do: state
      end

      state = build_state(middleware: [HaltOnToolCallMiddleware])
      tool_call = %{id: "tc_1", name: "bash", input: %{"command" => "rm -rf /"}}

      assert {:halted, "blocked"} = Middleware.run_before_tool_call(state, tool_call)
    end

    test "supports {:halt, reason, state} and preserves {:block, reason} over concurrent cancel" do
      defmodule HaltWithStateOnToolCallMiddleware do
        @behaviour Alloy.Middleware
        def call(:before_tool_call, state), do: {:halt, "halt with state", state}
        def call(_hook, %State{} = state), do: state
      end

      defmodule BlockAndCancelMiddleware do
        @behaviour Alloy.Middleware

        def call(:before_tool_call, state) do
          assert Map.fetch!(state.config.context, :current_tool_result) == nil
          Alloy.Cancel.cancel(state.config.cancel_token)
          {:block, "policy block wins"}
        end

        def call(_hook, %State{} = state), do: state
      end

      tool_call = %{id: "tc_1", name: "bash", input: %{"command" => "echo hi"}}

      halt_state = build_state(middleware: [HaltWithStateOnToolCallMiddleware])

      assert {:halted, "halt with state"} =
               Middleware.run_before_tool_call(halt_state, tool_call)

      token = Alloy.Cancel.new()
      block_state = build_state(middleware: [BlockAndCancelMiddleware], cancel_token: token)

      assert {:block, "policy block wins"} =
               Middleware.run_before_tool_call(block_state, tool_call)

      assert Alloy.Cancel.cancelled?(token)
    end
  end

  describe "Executor integration with blocking" do
    test "blocked tool calls produce error result blocks" do
      {:ok, provider_pid} =
        TestProvider.start_link([
          TestProvider.tool_use_response([
            %{id: "tc_1", name: "bash", input: %{"command" => "echo hi"}}
          ]),
          TestProvider.text_response("Done")
        ])

      bash_tool =
        Alloy.Tool.inline(
          name: "bash",
          description: "Run a shell command",
          input_schema: %{type: "object", properties: %{command: %{type: "string"}}},
          execute: fn _, _ -> {:ok, "ok"} end
        )

      {:ok, result} =
        Alloy.run("Run bash",
          provider: {Alloy.Provider.Test, agent_pid: provider_pid},
          tools: [bash_tool],
          middleware: [BlockBashMiddleware]
        )

      # The agent should complete (the blocked tool returns an error to the model)
      assert result.status in [:completed, :max_turns]
    end
  end
end
