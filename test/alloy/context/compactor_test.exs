defmodule Alloy.Context.CompactorTest do
  use ExUnit.Case, async: true

  alias Alloy.Agent.{Config, State}
  alias Alloy.Context.Compactor
  alias Alloy.Context.Compactor.Estimator
  alias Alloy.Message
  alias Alloy.Provider.{Anthropic, Error, OpenAI}
  alias Alloy.Provider.Test, as: TestProvider

  defmodule InspectSummaryConfigProvider do
    @behaviour Alloy.Provider

    @impl Alloy.Provider
    def complete(_messages, _tools, config) do
      send(config.owner, {:summary_config, config})
      {:ok, %{stop_reason: :end_turn, messages: [Message.assistant("summary")], usage: %{}}}
    end
  end

  defmodule FailingPrimarySummaryProvider do
    @behaviour Alloy.Provider

    @impl Alloy.Provider
    def complete(_messages, _tools, _config) do
      {:error, %Error{kind: :server_error, status: 500, message: "primary down"}}
    end
  end

  defmodule CountAfterCompaction do
    @behaviour Alloy.Middleware

    @impl Alloy.Middleware
    def call(:after_compaction, state) do
      send(state.config.context.owner, :after_compaction_fired)
      state
    end

    def call(_hook, state), do: state
  end

  defmodule ProbeProvider do
    @behaviour Alloy.Provider

    @impl Alloy.Provider
    def complete(
          messages,
          tool_defs,
          %{summary_response: summary_response, test_pid: test_pid} = config
        ) do
      send(test_pid, {:summary_request, messages, tool_defs, config})

      case summary_response do
        {:ok, text} when is_binary(text) ->
          TestProvider.text_response(text)

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp build_state(messages, opts) do
    provider = Keyword.get(opts, :provider, TestProvider)
    provider_config = Keyword.get(opts, :provider_config, %{})
    max_tokens = Keyword.get(opts, :max_tokens, 200_000)
    compaction = Keyword.get(opts, :compaction, [])
    on_compaction = Keyword.get(opts, :on_compaction)

    config =
      Config.from_opts(
        provider: {provider, provider_config},
        max_tokens: max_tokens,
        compaction: compaction,
        on_compaction: on_compaction,
        system_prompt: Keyword.get(opts, :system_prompt),
        retry_backoff_ms: Keyword.get(opts, :retry_backoff_ms, 1_000)
      )

    %State{
      config: config,
      messages: messages,
      tool_defs: Keyword.get(opts, :tool_defs, []),
      provider_state: Keyword.get(opts, :provider_state, %{})
    }
  end

  # 180 tokens of room: max_tokens 200 minus reserve 20.
  defp small_budget_state(messages, opts \\ []) do
    build_state(
      messages,
      Keyword.merge(
        [
          max_tokens: 200,
          compaction: [reserve_tokens: 20, keep_recent_tokens: 20],
          provider: ProbeProvider,
          provider_config: %{summary_response: {:ok, summary_text("Budget")}, test_pid: self()}
        ],
        opts
      )
    )
  end

  defp short_conversation do
    [Message.user("hi"), Message.assistant("hello"), Message.user("next")]
  end

  defp start_scripted_provider(responses) do
    {:ok, pid} = TestProvider.start_link(responses)
    pid
  end

  defp summary_text(label) do
    """
    ## Goal
    #{label} goal

    ## Constraints & Preferences
    - keep exact paths

    ## Progress
    ### Done
    - [x] #{label} done

    ### In Progress
    - [ ] #{label} in progress

    ### Blocked
    - (none)

    ## Key Decisions
    - **#{label} decision**: preserve evidence

    ## Evidence & References
    - /tmp/#{String.downcase(label)}.ex

    ## Next Steps
    1. Continue #{String.downcase(label)}

    ## Critical Context
    - #{label} context
    """
  end

  defp summary_message?(%Message{content: content}) when is_binary(content) do
    String.starts_with?(content, Compactor.summary_prefix())
  end

  defp summary_message?(_message), do: false

  defp tool_result_message?(%Message{role: :user, content: blocks}) when is_list(blocks) do
    Enum.any?(blocks, fn
      %{type: type} when type in ["tool_result", "server_tool_result"] -> true
      _ -> false
    end)
  end

  defp tool_result_message?(_message), do: false

  defp has_thinking?(%Message{content: blocks}) when is_list(blocks) do
    Enum.any?(blocks, &match?(%{type: type} when type in ["thinking", "redacted_thinking"], &1))
  end

  defp has_thinking?(_message), do: false

  defp assistant_tool_call_message?(%Message{role: :assistant, content: blocks})
       when is_list(blocks) do
    Enum.any?(blocks, fn
      %{type: type} when type in ["tool_use", "server_tool_use"] -> true
      _ -> false
    end)
  end

  defp assistant_tool_call_message?(_message), do: false

  defp tool_result_content(messages, id) do
    messages
    |> Enum.flat_map(fn
      %Message{content: blocks} when is_list(blocks) -> blocks
      _ -> []
    end)
    |> Enum.find_value(fn
      %{type: "tool_result", tool_use_id: ^id, content: content} -> content
      %{type: "server_tool_result", tool_use_id: ^id, content: content} -> content
      _ -> nil
    end)
  end

  defp bulky_tool_messages(count, size) do
    Enum.flat_map(1..count, fn index ->
      id = "t#{index}"

      [
        Message.assistant_blocks([
          %{type: "tool_use", id: id, name: "read_file", input: %{path: "file#{index}.txt"}}
        ]),
        Message.tool_results([
          %{type: "tool_result", tool_use_id: id, content: String.duplicate("#{index}", size)}
        ])
      ]
    end)
  end

  defp tool_pairs_intact?(messages) do
    Enum.with_index(messages)
    |> Enum.all?(fn
      {%Message{} = message, index} when index > 0 ->
        if tool_result_message?(message) do
          assistant_tool_call_message?(Enum.at(messages, index - 1))
        else
          true
        end

      {%Message{} = message, 0} ->
        not tool_result_message?(message)
    end)
  end

  describe "maybe_compact/1" do
    test "returns state unchanged when within reserve budget" do
      messages = [Message.user("hello"), Message.assistant("hi")]

      state =
        build_state(messages,
          max_tokens: 200,
          compaction: [reserve_tokens: 20, keep_recent_tokens: 20],
          provider: ProbeProvider,
          provider_config: %{summary_response: {:ok, summary_text("unused")}, test_pid: self()}
        )

      assert {:unchanged, ^state} = Compactor.maybe_compact(state)
      refute_received {:summary_request, _, _, _}
    end

    test "invokes the provider summarizer and stores a synthetic summary message" do
      messages = [
        Message.user("original request"),
        Message.assistant(String.duplicate("a", 900)),
        Message.user("middle question"),
        Message.assistant("recent reply"),
        Message.user("latest")
      ]

      state =
        build_state(messages,
          max_tokens: 250,
          compaction: [reserve_tokens: 25, keep_recent_tokens: 20],
          provider: ProbeProvider,
          provider_config: %{
            summary_response: {:ok, summary_text("Alpha")},
            test_pid: self(),
            persist_session: true
          },
          provider_state: %{response_id: "should-not-leak"}
        )

      {:compacted, compacted} = Compactor.maybe_compact(state)

      assert_received {:summary_request, [%Message{role: :user, content: prompt}], [], config}
      assert prompt =~ "<conversation>"
      assert prompt =~ "## Goal"
      refute Map.has_key?(config, :provider_state)
      refute Map.has_key?(config, :persist_session)

      assert hd(compacted.messages).content == "original request"
      assert Enum.at(compacted.messages, 1).role == :user
      assert summary_message?(Enum.at(compacted.messages, 1))
      assert Enum.at(compacted.messages, 1).content =~ "Alpha goal"
    end

    test "summary input excludes reasoning but retains visible text and tool evidence" do
      blocks = [
        %{type: "thinking", thinking: "private-reasoning", signature: "private-signature"},
        %{type: "redacted_thinking", data: "private-redacted"},
        %{"type" => "thinking", "thinking" => "private-string-reasoning"},
        %{"type" => "redacted_thinking", "data" => "private-string-redacted"},
        %{type: "text", text: "visible-decision " <> String.duplicate("a", 900)},
        %{type: "tool_use", id: "call-1", name: "read", input: %{path: "evidence.txt"}}
      ]

      messages = [
        Message.user("original request"),
        %Message{role: :assistant, content: blocks},
        %Message{
          role: :user,
          content: [%{type: "tool_result", tool_use_id: "call-1", content: "visible-evidence"}]
        },
        Message.user("middle question"),
        Message.assistant("recent reply"),
        Message.user("latest")
      ]

      state = small_budget_state(messages)
      assert {:compacted, _compacted} = Compactor.maybe_compact(state)
      assert_received {:summary_request, [%Message{content: prompt}], [], _config}
      refute prompt =~ "private-"
      assert prompt =~ "visible-decision"
      assert prompt =~ "evidence.txt"
      assert prompt =~ "visible-evidence"
    end

    test "uses custom summary prompts from compaction config" do
      messages = [
        Message.user("original request"),
        Message.assistant(String.duplicate("a", 900)),
        Message.user("latest")
      ]

      state =
        build_state(messages,
          max_tokens: 250,
          compaction: [
            reserve_tokens: 25,
            keep_recent_tokens: 20,
            summary_system_prompt: "My app owns the compaction system prompt.",
            summary_prompt: "CUSTOM HANDOFF FORMAT"
          ],
          provider: ProbeProvider,
          provider_config: %{summary_response: {:ok, summary_text("Custom")}, test_pid: self()}
        )

      {:compacted, _compacted} = Compactor.maybe_compact(state)

      assert_received {:summary_request, [%Message{role: :user, content: prompt}], [], config}
      assert config.system_prompt == "My app owns the compaction system prompt."
      assert prompt =~ "CUSTOM HANDOFF FORMAT"
    end

    test "clears bulky old tool results before summarizing and skips provider when enough" do
      messages =
        [Message.user("original")] ++
          bulky_tool_messages(5, 400) ++
          [Message.user("latest")]

      state =
        build_state(messages,
          max_tokens: 540,
          compaction: [reserve_tokens: 100, keep_recent_tokens: 10],
          provider: ProbeProvider,
          provider_config: %{summary_response: {:ok, summary_text("unused")}, test_pid: self()}
        )

      {:compacted, compacted} = Compactor.maybe_compact(state)

      refute_received {:summary_request, _, _, _}
      assert tool_result_content(compacted.messages, "t1") == "[tool result cleared: 400 bytes]"
      assert tool_result_content(compacted.messages, "t2") == "[tool result cleared: 400 bytes]"
      assert tool_result_content(compacted.messages, "t3") == String.duplicate("3", 400)
      assert tool_result_content(compacted.messages, "t4") == String.duplicate("4", 400)
      assert tool_result_content(compacted.messages, "t5") == String.duplicate("5", 400)
    end

    test "leaves tool results cleared by an earlier compaction untouched" do
      handler_id = "compaction-recleared-#{inspect(make_ref())}"

      :telemetry.attach(
        handler_id,
        [:alloy, :compaction, :cleared],
        &__MODULE__.forward_cleared_event/4,
        self()
      )

      [first_call, first_result | rest] = bulky_tool_messages(5, 400)

      already_cleared =
        Message.tool_results([
          %{type: "tool_result", tool_use_id: "t1", content: "[tool result cleared: 9000 bytes]"}
        ])

      messages =
        [Message.user("original"), first_call, already_cleared] ++
          rest ++ [Message.user("latest")]

      refute first_result == already_cleared

      state =
        build_state(messages,
          max_tokens: 540,
          compaction: [reserve_tokens: 100, keep_recent_tokens: 10],
          provider: ProbeProvider,
          provider_config: %{summary_response: {:ok, summary_text("unused")}, test_pid: self()}
        )

      try do
        {:compacted, compacted} = Compactor.maybe_compact(state)

        assert tool_result_content(compacted.messages, "t1") ==
                 "[tool result cleared: 9000 bytes]"

        assert tool_result_content(compacted.messages, "t2") == "[tool result cleared: 400 bytes]"
        assert_received {:cleared, %{results_cleared: 1, bytes_cleared: 400}, _metadata}
      after
        :telemetry.detach(handler_id)
      end
    end

    test "clears old tool results in a single-prompt tool loop before summarizing" do
      messages = [Message.user("task")] ++ bulky_tool_messages(6, 400)

      state =
        build_state(messages,
          max_tokens: 540,
          compaction: [reserve_tokens: 100, keep_recent_tokens: 10],
          provider: ProbeProvider,
          provider_config: %{summary_response: {:ok, summary_text("unused")}, test_pid: self()}
        )

      {:compacted, compacted} = Compactor.maybe_compact(state)

      refute_received {:summary_request, _, _, _}
      assert tool_result_content(compacted.messages, "t1") == "[tool result cleared: 400 bytes]"
      assert tool_result_content(compacted.messages, "t2") == "[tool result cleared: 400 bytes]"
      assert tool_result_content(compacted.messages, "t3") == "[tool result cleared: 400 bytes]"
      assert tool_result_content(compacted.messages, "t4") == String.duplicate("4", 400)
      assert tool_result_content(compacted.messages, "t5") == String.duplicate("5", 400)
      assert tool_result_content(compacted.messages, "t6") == String.duplicate("6", 400)
    end

    test "emits telemetry when tool results are cleared" do
      handler_id = "compaction-cleared-#{inspect(make_ref())}"

      :telemetry.attach(
        handler_id,
        [:alloy, :compaction, :cleared],
        &__MODULE__.forward_cleared_event/4,
        self()
      )

      messages =
        [Message.user("original")] ++
          bulky_tool_messages(4, 300) ++
          [Message.user("latest")]

      state =
        build_state(messages,
          max_tokens: 380,
          compaction: [reserve_tokens: 100, keep_recent_tokens: 10],
          provider: ProbeProvider,
          provider_config: %{summary_response: {:ok, summary_text("unused")}, test_pid: self()}
        )

      try do
        {:compacted, _compacted} = Compactor.maybe_compact(state)
        assert_received {:cleared, %{results_cleared: 1, bytes_cleared: 300}, %{turn: 1}}
      after
        :telemetry.detach(handler_id)
      end
    end

    test "falls through to summarization when clearing tool results is not enough" do
      messages =
        [Message.user("original")] ++
          bulky_tool_messages(4, 200) ++
          [Message.assistant(String.duplicate("analysis", 600)), Message.user("latest")]

      state =
        build_state(messages,
          max_tokens: 600,
          compaction: [reserve_tokens: 100, keep_recent_tokens: 10],
          provider: ProbeProvider,
          provider_config: %{
            summary_response: {:ok, summary_text("ClearThenSummary")},
            test_pid: self()
          }
        )

      {:compacted, compacted} = Compactor.maybe_compact(state)

      assert_received {:summary_request, _, _, _}
      assert Enum.any?(compacted.messages, &summary_message?/1)
    end

    test "clear_tool_results false skips clearing and goes directly to summarization" do
      messages =
        [Message.user("original")] ++
          bulky_tool_messages(4, 300) ++
          [Message.user("latest")]

      state =
        build_state(messages,
          max_tokens: 380,
          compaction: [
            reserve_tokens: 100,
            keep_recent_tokens: 10,
            clear_tool_results: false
          ],
          provider: ProbeProvider,
          provider_config: %{summary_response: {:ok, summary_text("NoClear")}, test_pid: self()}
        )

      {:compacted, compacted} = Compactor.maybe_compact(state)

      assert_received {:summary_request, _, _, _}
      assert Enum.any?(compacted.messages, &summary_message?/1)
    end

    # Clearing edits earlier history, which invalidates every later signed
    # thinking block; removing all of them is the documented valid change.
    test "tool-result clearing strips thinking from settled turns and keeps other blocks" do
      signed_thinking = String.duplicate("signed", 80)
      unsigned_thinking = String.duplicate("unsigned", 80)

      reasoning = %{
        type: "reasoning",
        raw: %{
          "id" => "rs_1",
          "type" => "reasoning",
          "encrypted_content" => "opaque"
        }
      }

      messages =
        [
          Message.user("original"),
          Message.assistant_blocks([
            %{type: "thinking", thinking: signed_thinking, signature: "sig-1"},
            %{type: "thinking", thinking: unsigned_thinking},
            reasoning
          ])
        ] ++ bulky_tool_messages(4, 300) ++ [Message.user("latest")]

      state =
        build_state(messages,
          max_tokens: 700,
          compaction: [reserve_tokens: 100, keep_recent_tokens: 10],
          provider: ProbeProvider,
          provider_config: %{summary_response: {:ok, summary_text("unused")}, test_pid: self()}
        )

      {:compacted, compacted} = Compactor.maybe_compact(state)

      assert tool_result_content(compacted.messages, "t1") == "[tool result cleared: 300 bytes]"
      assert Enum.at(compacted.messages, 1).content == [reasoning]
      refute Enum.any?(compacted.messages, &has_thinking?/1)
    end

    test "preserves recent messages intact based on the keep_recent_tokens budget" do
      messages = [
        Message.user("original"),
        Message.assistant(String.duplicate("a", 800)),
        Message.user(String.duplicate("b", 400)),
        Message.assistant("recent 1"),
        Message.user("recent 2"),
        Message.assistant("recent 3"),
        Message.user("recent 4"),
        Message.assistant("recent 5")
      ]

      state =
        build_state(messages,
          max_tokens: 260,
          compaction: [reserve_tokens: 25, keep_recent_tokens: 50],
          provider: ProbeProvider,
          provider_config: %{summary_response: {:ok, summary_text("Recent")}, test_pid: self()}
        )

      {:compacted, compacted} = Compactor.maybe_compact(state)

      assert Enum.take(compacted.messages, -5) == Enum.take(messages, -5)
    end

    test "updates the existing summary instead of duplicating it" do
      provider_pid =
        start_scripted_provider([
          TestProvider.text_response(summary_text("First")),
          TestProvider.text_response(summary_text("Updated"))
        ])

      initial_messages = [
        Message.user("original"),
        Message.assistant(String.duplicate("a", 900)),
        Message.user("recent")
      ]

      state =
        build_state(initial_messages,
          max_tokens: 180,
          compaction: [reserve_tokens: 20, keep_recent_tokens: 20],
          provider: TestProvider,
          provider_config: %{agent_pid: provider_pid}
        )

      {:compacted, first_compaction} = Compactor.maybe_compact(state)

      second_state = %{
        first_compaction
        | messages:
            first_compaction.messages ++
              [Message.assistant(String.duplicate("b", 900)), Message.user("new latest")]
      }

      {:compacted, second_compaction} = Compactor.maybe_compact(second_state)

      summary_messages = Enum.filter(second_compaction.messages, &summary_message?/1)

      assert length(summary_messages) == 1
      assert hd(summary_messages).content =~ "Updated goal"
      refute hd(summary_messages).content =~ "First goal"
    end

    test "never leaves a kept tool result without its assistant tool call" do
      big_result = String.duplicate("r", 900)

      messages = [
        Message.user("original"),
        Message.user("inspect the file"),
        Message.assistant_blocks([
          %{type: "tool_use", id: "t1", name: "read_file", input: %{path: "lib/foo.ex"}}
        ]),
        Message.tool_results([
          %{type: "tool_result", tool_use_id: "t1", content: big_result}
        ]),
        Message.assistant("analysis after tool"),
        Message.assistant("latest note")
      ]

      state =
        build_state(messages,
          max_tokens: 260,
          compaction: [reserve_tokens: 20, keep_recent_tokens: 5],
          provider: ProbeProvider,
          provider_config: %{summary_response: {:ok, summary_text("Tool")}, test_pid: self()}
        )

      {:compacted, compacted} = Compactor.maybe_compact(state)

      assert tool_pairs_intact?(Enum.drop(compacted.messages, 2))
      refute tool_result_message?(Enum.at(compacted.messages, 2))
    end

    test "can compact a large single turn by keeping an assistant suffix verbatim" do
      messages = [
        Message.user("original"),
        Message.user("one big turn"),
        Message.assistant(String.duplicate("a", 900)),
        Message.assistant(String.duplicate("b", 900)),
        Message.assistant("tail that should stay verbatim")
      ]

      state =
        build_state(messages,
          max_tokens: 300,
          compaction: [reserve_tokens: 20, keep_recent_tokens: 20],
          provider: ProbeProvider,
          provider_config: %{summary_response: {:ok, summary_text("Split")}, test_pid: self()}
        )

      {:compacted, compacted} = Compactor.maybe_compact(state)

      assert summary_message?(Enum.at(compacted.messages, 1))
      assert Enum.at(compacted.messages, 2) == Enum.at(messages, 3)
      assert Enum.at(compacted.messages, 3) == Enum.at(messages, 4)
    end

    test "falls back to truncation when summary generation fails" do
      long_text = String.duplicate("a", 500)

      messages = [
        Message.user("original"),
        Message.assistant(long_text),
        Message.assistant("recent"),
        Message.user("latest")
      ]

      state =
        build_state(messages,
          max_tokens: 120,
          compaction: [reserve_tokens: 20, keep_recent_tokens: 20],
          provider: ProbeProvider,
          provider_config: %{summary_response: {:error, :boom}, test_pid: self()}
        )

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          {:compacted, compacted} = Compactor.maybe_compact(state)
          compacted_msg = Enum.at(compacted.messages, 1)
          assert String.length(compacted_msg.content) <= 203
          refute Enum.any?(compacted.messages, &summary_message?/1)
        end)

      assert log =~ "summary compaction failed, falling back to truncation"
    end
  end

  describe "thinking blocks and tool rounds" do
    defp signed_thinking(label),
      do: %{type: "thinking", thinking: "", signature: "sig-#{label}"}

    test "a summary strips thinking from every settled turn it keeps" do
      messages = [
        Message.user("original request"),
        Message.assistant_blocks([
          signed_thinking("old"),
          %{type: "text", text: String.duplicate("a", 900)}
        ]),
        Message.user("follow-up"),
        Message.assistant_blocks([
          signed_thinking("kept"),
          %{type: "redacted_thinking", data: "opaque"},
          %{type: "text", text: "recent answer"}
        ]),
        Message.user("latest")
      ]

      state =
        build_state(messages,
          max_tokens: 250,
          compaction: [reserve_tokens: 25, keep_recent_tokens: 20],
          provider: ProbeProvider,
          provider_config: %{summary_response: {:ok, summary_text("Strip")}, test_pid: self()}
        )

      {:compacted, compacted} = Compactor.maybe_compact(state)

      assert Enum.any?(compacted.messages, &summary_message?/1)

      assert %Message{role: :assistant, content: [%{type: "text", text: "recent answer"}]} =
               Enum.find(compacted.messages, &(&1.role == :assistant))

      refute Enum.any?(compacted.messages, &has_thinking?/1)
    end

    # The turn in progress was produced after the history compaction just
    # rewrote, so its signed thinking is stale too (Claude 5.x prefix check).
    test "removes the thinking of the turn still in progress, keeping its tool round" do
      in_flight_call =
        Message.assistant_blocks([
          signed_thinking("in-flight"),
          %{type: "tool_use", id: "t9", name: "read_file", input: %{path: "lib/x.ex"}}
        ])

      in_flight_result =
        Message.tool_results([%{type: "tool_result", tool_use_id: "t9", content: "small"}])

      messages = [
        Message.user("original request"),
        Message.assistant_blocks([
          signed_thinking("old"),
          %{type: "text", text: String.duplicate("a", 900)}
        ]),
        Message.user("now read the file"),
        in_flight_call,
        in_flight_result
      ]

      state =
        build_state(messages,
          max_tokens: 250,
          compaction: [reserve_tokens: 25, keep_recent_tokens: 20],
          provider: ProbeProvider,
          provider_config: %{summary_response: {:ok, summary_text("InFlight")}, test_pid: self()}
        )

      {:compacted, compacted} = Compactor.maybe_compact(state)

      assert [%Message{content: [%{type: "tool_use", id: "t9"}]}, ^in_flight_result] =
               Enum.take(compacted.messages, -2)

      refute Enum.any?(compacted.messages, &has_thinking?/1)
    end

    # Manual thinking requires the turn in progress to start with thinking,
    # and the models that accept it do not check the history.
    test "keeps the in-progress turn's thinking under manual thinking" do
      in_flight_call =
        Message.assistant_blocks([
          signed_thinking("in-flight"),
          %{type: "tool_use", id: "t9", name: "read_file", input: %{path: "lib/x.ex"}}
        ])

      in_flight_result = Message.tool_results([Message.tool_result_block("t9", "small")])

      messages = [
        Message.user("original request"),
        Message.assistant_blocks([
          signed_thinking("old"),
          %{type: "text", text: String.duplicate("a", 900)}
        ]),
        Message.user("now read the file"),
        in_flight_call,
        in_flight_result
      ]

      state =
        build_state(messages,
          max_tokens: 250,
          compaction: [reserve_tokens: 25, keep_recent_tokens: 20],
          provider: ProbeProvider,
          provider_config: %{
            summary_response: {:ok, summary_text("Manual")},
            test_pid: self(),
            extra_body: %{thinking: %{type: "enabled", budget_tokens: 2_000}}
          }
        )

      {:compacted, compacted} = Compactor.maybe_compact(state)

      assert Enum.take(compacted.messages, -2) == [in_flight_call, in_flight_result]
      assert Enum.count(compacted.messages, &has_thinking?/1) == 1
    end

    test "truncation keeps the in-flight round whole and shrinks its oversized result" do
      big_result = String.duplicate("r", 40_000)

      in_flight_call =
        Message.assistant_blocks([
          signed_thinking("in-flight"),
          %{type: "tool_use", id: "t1", name: "read_file", input: %{path: "big.log"}}
        ])

      messages = [
        Message.user("read the log"),
        in_flight_call,
        Message.tool_results([%{type: "tool_result", tool_use_id: "t1", content: big_result}])
      ]

      state =
        build_state(messages,
          max_tokens: 2_000,
          compaction: [reserve_tokens: 200, keep_recent_tokens: 500],
          provider: ProbeProvider,
          provider_config: %{summary_response: {:error, :boom}, test_pid: self()}
        )

      ExUnit.CaptureLog.capture_log(fn ->
        {:compacted, compacted} = Compactor.maybe_compact(state)
        send(self(), {:compacted, compacted})
      end)

      assert_received {:compacted, compacted}

      assert [
               _user,
               %Message{content: [%{type: "tool_use", id: "t1"}]},
               %Message{content: [result]}
             ] =
               compacted.messages

      assert result.tool_use_id == "t1"
      assert byte_size(result.content) < 7_200
      assert result.content =~ ~r/\[tool result truncated: kept \d+ of 40000 bytes\]$/
      assert {:unchanged, _} = Compactor.maybe_compact(compacted)
    end
  end

  describe "call/2 as middleware" do
    test "leaves a history within budget alone and ignores other hooks" do
      state = build_state([Message.user("hi"), Message.assistant("hello")], max_tokens: 200_000)

      assert Compactor.call(:before_completion, state) == state
      assert Compactor.call(:after_tool_execution, state) == state
      assert Compactor.call(:session_start, state) == state
    end

    test "on overflow, a history with nothing to remove comes back unchanged" do
      state = build_state([Message.user("just one message")], max_tokens: 200_000)

      assert %State{messages: [%Message{content: "just one message"}]} =
               Compactor.call(:on_context_overflow, state)
    end
  end

  describe "summary request" do
    defp summary_state(provider_pid, opts \\ []) do
      messages = [
        Message.user("original request"),
        Message.assistant(String.duplicate("a", 900)),
        Message.user("latest")
      ]

      state =
        build_state(
          messages,
          Keyword.merge(
            [
              max_tokens: 250,
              compaction: [reserve_tokens: 25, keep_recent_tokens: 20],
              provider: TestProvider,
              provider_config: %{agent_pid: provider_pid},
              retry_backoff_ms: 1
            ],
            opts
          )
        )

      %{state | usage: %Alloy.Usage{input_tokens: 100, output_tokens: 50}}
    end

    test "adds the summary call's usage to the run's usage" do
      pid = start_scripted_provider([TestProvider.text_response(summary_text("Counted"))])

      {:compacted, compacted} = Compactor.maybe_compact(summary_state(pid))

      assert Enum.any?(compacted.messages, &summary_message?/1)
      assert compacted.usage.input_tokens == 110
      assert compacted.usage.output_tokens == 55
    end

    test "retries a transient provider error instead of falling back to truncation" do
      pid =
        start_scripted_provider([
          TestProvider.error_response("HTTP 429: rate limited"),
          TestProvider.error_response("HTTP 503: unavailable"),
          TestProvider.text_response(summary_text("Retried"))
        ])

      {:compacted, compacted} = Compactor.maybe_compact(summary_state(pid))

      assert Enum.any?(compacted.messages, &(summary_message?(&1) and &1.content =~ "Retried"))
    end

    test "bounds the summary request by the caller's deadline" do
      state =
        build_state(
          [
            Message.user("original request"),
            Message.assistant(String.duplicate("a", 900)),
            Message.user("latest")
          ],
          max_tokens: 250,
          compaction: [reserve_tokens: 25, keep_recent_tokens: 20],
          provider: ProbeProvider,
          provider_config: %{summary_response: {:ok, summary_text("Bounded")}, test_pid: self()}
        )

      deadline = System.monotonic_time(:millisecond) + 30_000
      {:compacted, _compacted} = Compactor.maybe_compact(state, deadline: deadline)

      assert_received {:summary_request, _messages, [], config}
      assert config.req_options[:receive_timeout] in 25_000..30_000
    end
  end

  describe "token estimate" do
    test "a short conversation fits the budget" do
      assert {:unchanged, _state} =
               Compactor.maybe_compact(small_budget_state(short_conversation()))
    end

    test "counts the system prompt" do
      state = small_budget_state(short_conversation(), system_prompt: String.duplicate("s", 800))

      assert {:compacted, _state} = Compactor.maybe_compact(state)
    end

    test "counts tool definitions" do
      tool_def = %{
        name: "lookup",
        description: String.duplicate("d", 800),
        input_schema: %{type: "object"}
      }

      state = small_budget_state(short_conversation(), tool_defs: [tool_def])

      assert {:compacted, _state} = Compactor.maybe_compact(state)
    end

    test "counts bytes, so CJK text is not undercounted" do
      # 300 characters but 900 bytes; String.length/4 saw only 75 tokens.
      cjk = String.duplicate("漢", 300)

      state =
        small_budget_state([Message.user("hi"), Message.assistant(cjk), Message.user("next")])

      assert {:compacted, _state} = Compactor.maybe_compact(state)
    end

    test "counts string-keyed, list-content and unknown blocks by their JSON size" do
      big = String.duplicate("x", 800)

      for block <- [
            %{"type" => "text", "text" => big},
            %{type: "tool_result", tool_use_id: "t1", content: [%{type: "text", text: big}]},
            %{type: "reasoning", raw: %{"encrypted_content" => big}}
          ] do
        messages = [Message.user("hi"), Message.assistant_blocks([block]), Message.user("next")]

        assert {:compacted, _state} = Compactor.maybe_compact(small_budget_state(messages)),
               "#{inspect(Map.keys(block))} was not counted"
      end
    end

    test "counts thinking signatures, which carry omitted thinking" do
      thinking = %{type: "thinking", thinking: "", signature: String.duplicate("g", 800)}

      messages = [
        Message.user("hi"),
        Message.assistant_blocks([thinking, %{type: "text", text: "ok"}]),
        Message.user("next")
      ]

      assert {:compacted, _state} = Compactor.maybe_compact(small_budget_state(messages))
    end

    test "force_compact summarizes even when clearing alone looks sufficient" do
      messages =
        [Message.user("original")] ++
          bulky_tool_messages(5, 400) ++
          [Message.assistant("analysis"), Message.user("latest")]

      state =
        build_state(messages,
          max_tokens: 540,
          compaction: [reserve_tokens: 100, keep_recent_tokens: 10],
          provider: ProbeProvider,
          provider_config: %{summary_response: {:ok, summary_text("Forced")}, test_pid: self()}
        )

      # The estimate says clearing is enough, but the provider has just
      # rejected the prompt as too long, so the estimate is wrong.
      assert {:compacted, cleared_only} = Compactor.maybe_compact(state)
      refute Enum.any?(cleared_only.messages, &summary_message?/1)
      refute_received {:summary_request, _, _, _}

      forced = Compactor.force_compact(state)

      assert_received {:summary_request, _, _, _}
      assert Enum.any?(forced.messages, &summary_message?/1)
    end
  end

  describe "on_compaction callback" do
    test "fires callback with messages about to be summarized" do
      test_pid = self()

      callback = fn middle_messages, state ->
        send(test_pid, {:compaction_fired, middle_messages, state})
        :ok
      end

      messages = [
        Message.user("original request"),
        Message.assistant(String.duplicate("x", 1200)),
        Message.user("middle question"),
        Message.assistant("middle answer"),
        Message.assistant("recent reply"),
        Message.user("latest")
      ]

      state =
        build_state(messages,
          max_tokens: 250,
          compaction: [reserve_tokens: 20, keep_recent_tokens: 20],
          provider: ProbeProvider,
          provider_config: %{summary_response: {:ok, summary_text("Callback")}, test_pid: self()},
          on_compaction: callback
        )

      {:compacted, _compacted} = Compactor.maybe_compact(state)

      assert_received {:compaction_fired, middle_messages, received_state}
      assert middle_messages != []
      assert %State{} = received_state
    end

    test "does not fire callback when within budget" do
      test_pid = self()

      callback = fn _middle, _state ->
        send(test_pid, :should_not_fire)
        :ok
      end

      messages = [Message.user("hi"), Message.assistant("hello")]

      state =
        build_state(messages,
          max_tokens: 200,
          compaction: [reserve_tokens: 20, keep_recent_tokens: 20],
          provider: ProbeProvider,
          provider_config: %{summary_response: {:ok, summary_text("unused")}, test_pid: self()},
          on_compaction: callback
        )

      {:unchanged, _result} = Compactor.maybe_compact(state)

      refute_received :should_not_fire
    end

    test "compaction still works when on_compaction is nil" do
      messages = [
        Message.user("original"),
        Message.assistant(String.duplicate("x", 1200)),
        Message.user("middle"),
        Message.assistant("recent"),
        Message.user("latest")
      ]

      state =
        build_state(messages,
          max_tokens: 250,
          compaction: [reserve_tokens: 20, keep_recent_tokens: 20],
          provider: ProbeProvider,
          provider_config: %{summary_response: {:ok, summary_text("Nil")}, test_pid: self()}
        )

      {:compacted, compacted} = Compactor.maybe_compact(state)
      assert %State{} = compacted
      assert Enum.any?(compacted.messages, &summary_message?/1)
    end

    test "compaction proceeds even when on_compaction crashes" do
      callback = fn _middle, _state ->
        raise "Boom! Callback crashed!"
      end

      messages = [
        Message.user("original"),
        Message.assistant(String.duplicate("x", 1200)),
        Message.user("middle"),
        Message.assistant("recent"),
        Message.user("latest")
      ]

      state =
        build_state(messages,
          max_tokens: 250,
          compaction: [reserve_tokens: 20, keep_recent_tokens: 20],
          provider: ProbeProvider,
          provider_config: %{summary_response: {:ok, summary_text("Crash")}, test_pid: self()},
          on_compaction: callback
        )

      {:compacted, compacted} = Compactor.maybe_compact(state)
      assert %State{} = compacted
      assert Enum.any?(compacted.messages, &summary_message?/1)
    end

    test "logs stacktrace when on_compaction raises" do
      callback = fn _middle, _state ->
        raise "Boom! Callback crashed!"
      end

      messages = [
        Message.user("original"),
        Message.assistant(String.duplicate("x", 1200)),
        Message.user("middle"),
        Message.assistant("recent"),
        Message.user("latest")
      ]

      state =
        build_state(messages,
          max_tokens: 250,
          compaction: [reserve_tokens: 20, keep_recent_tokens: 20],
          provider: ProbeProvider,
          provider_config: %{summary_response: {:ok, summary_text("Raise")}, test_pid: self()},
          on_compaction: callback
        )

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          {:compacted, _} = Compactor.maybe_compact(state)
        end)

      assert log =~ "on_compaction callback crashed"
      assert log =~ "Stacktrace"
    end

    test "does not leak state.config secrets when on_compaction raises FunctionClauseError" do
      callback = fn :never_matches, _state -> :ok end

      messages = [
        Message.user("original"),
        Message.assistant(String.duplicate("x", 1200)),
        Message.user("middle"),
        Message.assistant("recent"),
        Message.user("latest")
      ]

      state =
        build_state(messages,
          max_tokens: 250,
          compaction: [reserve_tokens: 20, keep_recent_tokens: 20],
          provider: ProbeProvider,
          provider_config: %{
            api_key: "sk-secret-compactor-key",
            summary_response: {:ok, summary_text("Sanitized")},
            test_pid: self()
          },
          on_compaction: callback
        )

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          {:compacted, _} = Compactor.maybe_compact(state)
        end)

      assert log =~ "on_compaction callback crashed"
      refute log =~ "sk-secret-compactor-key"

      key_error_state = %{
        state
        | config: %{
            state.config
            | on_compaction: fn _middle, s -> s.config.provider_config.missing_field end
          }
      }

      key_log =
        ExUnit.CaptureLog.capture_log(fn ->
          {:compacted, _} = Compactor.maybe_compact(key_error_state)
        end)

      assert key_log =~ "on_compaction callback crashed (KeyError): key :missing_field not found"
      refute key_log =~ "sk-secret-compactor-key"

      silent_server =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      on_exit(fn -> send(silent_server, :stop) end)

      for {label, callback_fn} <- [
            {"throw", fn _middle, s -> throw({:abort, s}) end},
            {"exit", fn _middle, s -> exit({:failed, s}) end},
            {"call_timeout",
             fn middle, s -> GenServer.call(silent_server, {:archive, middle, s}, 10) end}
          ] do
        catch_state = %{state | config: %{state.config | on_compaction: callback_fn}}

        catch_log =
          ExUnit.CaptureLog.capture_log(fn ->
            {:compacted, _} = Compactor.maybe_compact(catch_state)
          end)

        assert catch_log =~ "on_compaction callback error", "expected warning for #{label}"
        refute catch_log =~ "sk-secret-compactor-key", "leaked api_key for #{label}"
      end
    end

    test "strips thinking and schema keys from keyword-list Gemini generation_config on summary requests" do
      messages = [
        Message.user("original"),
        Message.assistant(String.duplicate("x", 1200)),
        Message.user("middle"),
        Message.assistant("recent"),
        Message.user("latest")
      ]

      state =
        build_state(messages,
          max_tokens: 250,
          compaction: [reserve_tokens: 20, keep_recent_tokens: 20],
          provider: ProbeProvider,
          provider_config: %{
            generation_config: [
              temperature: 0.2,
              thinkingConfig: %{thinkingLevel: "HIGH"},
              responseJsonSchema: %{type: "object"},
              responseMimeType: "application/json"
            ],
            summary_response: {:ok, summary_text("Clean")},
            test_pid: self()
          }
        )

      {:compacted, _compacted} = Compactor.maybe_compact(state)
      assert_received {:summary_request, _msgs, _tools, summary_config}
      assert summary_config[:generation_config] == [temperature: 0.2]
    end

    test "strips caching and Gemini native tool keys on summary requests" do
      messages = [
        Message.user("original"),
        Message.assistant(String.duplicate("x", 1200)),
        Message.user("middle"),
        Message.assistant("recent"),
        Message.user("latest")
      ]

      state =
        build_state(messages,
          max_tokens: 250,
          compaction: [reserve_tokens: 20, keep_recent_tokens: 20],
          provider: ProbeProvider,
          provider_config: %{
            cache: "1h",
            prompt_cache_key: "tenant-1",
            prompt_cache_retention: "24h",
            cached_content: "cachedContents/abc",
            google_search: true,
            url_context: true,
            store: false,
            extra_body: %{"cachedContent" => "cachedContents/abc", "store" => false},
            summary_response: {:ok, summary_text("Clean")},
            test_pid: self()
          }
        )

      {:compacted, _compacted} = Compactor.maybe_compact(state)
      assert_received {:summary_request, _msgs, _tools, summary_config}

      for key <- [
            :cache,
            :prompt_cache_key,
            :prompt_cache_retention,
            :cached_content,
            :google_search,
            :url_context
          ] do
        refute Map.has_key?(summary_config, key)
      end

      assert summary_config[:store] == false
      assert summary_config[:extra_body] == %{"store" => false}
    end

    test "logs stacktrace when on_compaction throws" do
      callback = fn _middle, _state ->
        throw(:kaboom)
      end

      messages = [
        Message.user("original"),
        Message.assistant(String.duplicate("x", 1200)),
        Message.user("middle"),
        Message.assistant("recent"),
        Message.user("latest")
      ]

      state =
        build_state(messages,
          max_tokens: 250,
          compaction: [reserve_tokens: 20, keep_recent_tokens: 20],
          provider: ProbeProvider,
          provider_config: %{summary_response: {:ok, summary_text("Throw")}, test_pid: self()},
          on_compaction: callback
        )

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          {:compacted, _} = Compactor.maybe_compact(state)
        end)

      assert log =~ "on_compaction callback error"
      assert log =~ "Stacktrace"
    end
  end

  describe "Config parses on_compaction" do
    test "from_opts accepts on_compaction function" do
      callback = fn _msgs, _state -> :ok end

      config =
        Config.from_opts(
          provider: Alloy.Provider.Test,
          on_compaction: callback
        )

      assert config.on_compaction == callback
    end

    test "from_opts defaults on_compaction to nil" do
      config = Config.from_opts(provider: Alloy.Provider.Test)

      assert config.on_compaction == nil
    end
  end

  describe "compact_messages/2" do
    test "preserves first message" do
      messages = [
        Message.user("original request"),
        Message.assistant(String.duplicate("a", 1000)),
        Message.user("middle message"),
        Message.assistant("recent reply"),
        Message.user("latest")
      ]

      compacted = Compactor.compact_messages(messages, keep_recent: 2)

      assert hd(compacted).content == "original request"
    end

    test "preserves recent messages intact" do
      messages = [
        Message.user("original"),
        Message.assistant(String.duplicate("a", 1000)),
        Message.user("middle"),
        Message.assistant("recent reply"),
        Message.user("latest")
      ]

      compacted = Compactor.compact_messages(messages, keep_recent: 2)

      last_two = Enum.take(compacted, -2)
      assert Enum.at(last_two, 0).content == "recent reply"
      assert Enum.at(last_two, 1).content == "latest"
    end

    test "compacts tool_result blocks to [compacted]" do
      tool_content = String.duplicate("r", 500)

      messages = [
        Message.user("original"),
        Message.tool_results([
          %{type: "tool_result", tool_use_id: "t1", content: tool_content}
        ]),
        Message.assistant("ok"),
        Message.user("latest")
      ]

      compacted = Compactor.compact_messages(messages, keep_recent: 2)

      compacted_msg = Enum.at(compacted, 1)
      [block] = compacted_msg.content
      assert block.content == "[compacted]"
    end

    test "truncates old assistant text messages" do
      long_text = String.duplicate("a", 500)

      messages = [
        Message.user("original"),
        Message.assistant(long_text),
        Message.assistant("recent"),
        Message.user("latest")
      ]

      compacted = Compactor.compact_messages(messages, keep_recent: 2)

      compacted_msg = Enum.at(compacted, 1)
      assert String.length(compacted_msg.content) <= 203
    end

    test "drops signed thinking blocks instead of truncating them" do
      signed = String.duplicate("s", 500)
      unsigned = String.duplicate("u", 500)

      messages = [
        Message.user("original"),
        Message.assistant_blocks([
          %{type: "thinking", thinking: signed, signature: "signed-token"},
          %{type: "thinking", thinking: unsigned},
          %{type: "text", text: "after thinking"}
        ]),
        Message.assistant("recent"),
        Message.user("latest")
      ]

      compacted = Compactor.compact_messages(messages, keep_recent: 2)

      compacted_msg = Enum.at(compacted, 1)
      refute Enum.any?(compacted_msg.content, &match?(%{signature: "signed-token"}, &1))
      assert Enum.any?(compacted_msg.content, &match?(%{type: "thinking"}, &1))

      unsigned_block = Enum.find(compacted_msg.content, &match?(%{type: "thinking"}, &1))
      assert String.length(unsigned_block.thinking) <= 203
    end

    test "never starts the kept window with a tool result" do
      call =
        Message.assistant_blocks([
          %{type: "thinking", thinking: "", signature: "sig-1"},
          %{type: "tool_use", id: "t1", name: "read_file", input: %{path: "a.ex"}}
        ])

      result =
        Message.tool_results([
          %{type: "tool_result", tool_use_id: "t1", content: String.duplicate("r", 500)}
        ])

      messages = [
        Message.user("original"),
        Message.assistant(String.duplicate("a", 500)),
        call,
        result,
        Message.assistant("done"),
        Message.user("latest")
      ]

      compacted = Compactor.compact_messages(messages, keep_recent: 3)

      assert Enum.take(compacted, -4) == [
               call,
               result,
               Message.assistant("done"),
               Message.user("latest")
             ]
    end

    test "handles all messages within keep_recent window" do
      messages = [
        Message.user("hello"),
        Message.assistant("hi")
      ]

      compacted = Compactor.compact_messages(messages, keep_recent: 10)
      assert compacted == messages
    end

    test "drops empty content messages and shrinks dense single-round tool results on force_compact" do
      thinking_only =
        Message.assistant_blocks([%{type: "thinking", thinking: "secret", signature: "sig"}])

      messages = [Message.user("u1"), thinking_only, Message.assistant("ok"), Message.user("u2")]
      compacted = Compactor.compact_messages(messages, keep_recent: 2)
      refute Enum.any?(compacted, &(&1.content == []))

      big_result = String.duplicate("x", 10_000)

      dense_msgs = [
        Message.user("inspect"),
        Message.assistant_blocks([
          %{type: "thinking", thinking: "plan", signature: "sig"},
          %{type: "tool_use", id: "t1", name: "read", input: %{}}
        ]),
        Message.tool_results([Message.tool_result_block("t1", big_result)])
      ]

      config = %Config{
        provider: TestProvider,
        provider_config: %{},
        max_tokens: 200_000,
        compaction: %{
          reserve_tokens: 1_000,
          keep_recent_tokens: 20_000,
          fallback: :truncate,
          clear_tool_results: true,
          keep_recent_tool_results: 3
        }
      }

      forced = Compactor.force_compact(State.init(config, dense_msgs))

      [_, %Message{content: assistant_blocks}, %Message{content: [%{content: shrunk}]}] =
        forced.messages

      refute Enum.any?(assistant_blocks, &(&1[:type] == "thinking"))
      assert byte_size(shrunk) < byte_size(big_result)
      assert shrunk =~ "tool result truncated"
    end

    test "sanitizes primary and fallback summary configs and wire bodies while preserving privacy keys" do
      test_pid = self()

      config = %Config{
        provider: InspectSummaryConfigProvider,
        provider_config: %{
          "persist_session" => true,
          owner: test_pid,
          generation_config: %{
            responseSchema: %{type: "object"},
            responseMimeType: "application/json",
            temperature: 0.2
          },
          extra_body: %{
            "thinking" => %{"type" => "adaptive"},
            "text" => %{"format" => %{"type" => "json_schema"}},
            "generationConfig" => %{"responseSchema" => %{}, "topP" => 0.9},
            "store" => false
          }
        },
        middleware: [Compactor, CountAfterCompaction],
        context: %{owner: test_pid},
        max_tokens: 100,
        compaction: %{
          reserve_tokens: 10,
          keep_recent_tokens: 5,
          fallback: :truncate,
          clear_tool_results: false,
          keep_recent_tool_results: 3
        }
      }

      noop_state = State.init(config, [Message.user(String.duplicate("a", 1_000))])
      Compactor.call(:before_completion, noop_state)
      refute_received :after_compaction_fired

      long_msgs = [
        Message.user("start"),
        Message.assistant(String.duplicate("a", 500)),
        Message.user(String.duplicate("b", 500)),
        Message.assistant("recent")
      ]

      Compactor.call(:before_completion, State.init(config, long_msgs))
      assert_received {:summary_config, summary_config}

      assert summary_config.extra_body == %{
               "store" => false,
               "generationConfig" => %{"topP" => 0.9}
             }

      assert summary_config.generation_config == %{temperature: 0.2}
      refute Map.has_key?(summary_config, "persist_session")
      assert_received :after_compaction_fired

      fallback_config = %Config{
        provider: FailingPrimarySummaryProvider,
        provider_config: %{},
        fallback_providers: [
          {InspectSummaryConfigProvider,
           %{
             owner: test_pid,
             persist_session: true,
             provider_state: %{thread_id: "t1"},
             tool_config: %{functionCallingConfig: %{mode: "ANY"}},
             generation_config: %{responseSchema: %{type: "object"}, temperature: 0.1},
             extra_body: %{
               "tools" => [%{"type" => "function"}],
               "tool_choice" => "required",
               "text" => %{"format" => %{"type" => "json_schema"}},
               "store" => false
             }
           }}
        ],
        max_retries: 0,
        max_tokens: 100,
        compaction: %{
          reserve_tokens: 10,
          keep_recent_tokens: 5,
          fallback: :truncate,
          clear_tool_results: false,
          keep_recent_tool_results: 3
        }
      }

      {:compacted, _} = Compactor.maybe_compact(State.init(fallback_config, long_msgs))
      assert_received {:summary_config, fb_summary_config}
      refute Map.has_key?(fb_summary_config, :persist_session)
      refute Map.has_key?(fb_summary_config, :provider_state)
      refute Map.has_key?(fb_summary_config, :tool_config)
      assert fb_summary_config.generation_config == %{temperature: 0.1}
      assert fb_summary_config.extra_body == %{"store" => false}

      Req.Test.stub(:compactor_openai_wire, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:openai_wire_body, Jason.decode!(raw)})
        Req.Test.json(conn, %{"output_text" => "openai summary", "usage" => %{}})
      end)

      openai_cfg = %Config{
        provider: OpenAI,
        provider_config: %{
          api_key: "k",
          model: "gpt-5.4",
          store: false,
          tool_choice: %{type: "function", name: "submit"},
          web_search: true,
          x_search: true,
          built_in_tools: [%{type: "file_search"}],
          extra_body: %{"text" => %{"format" => %{"type" => "json_schema"}}},
          req_options: [plug: {Req.Test, :compactor_openai_wire}]
        },
        max_tokens: 100,
        compaction: %{
          reserve_tokens: 10,
          keep_recent_tokens: 5,
          fallback: :truncate,
          clear_tool_results: false,
          keep_recent_tool_results: 3
        }
      }

      {:compacted, _} = Compactor.maybe_compact(State.init(openai_cfg, long_msgs))
      assert_received {:openai_wire_body, openai_body}
      assert openai_body["store"] == false
      refute Map.has_key?(openai_body, "tool_choice")
      refute Map.has_key?(openai_body, "tools")
      refute Map.has_key?(openai_body, "text")

      Req.Test.stub(:compactor_anthropic_wire, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:anthropic_wire_body, Jason.decode!(raw)})

        Req.Test.json(conn, %{
          "type" => "message",
          "role" => "assistant",
          "content" => [%{"type" => "text", "text" => "anthropic summary"}],
          "stop_reason" => "end_turn",
          "usage" => %{"input_tokens" => 10, "output_tokens" => 5}
        })
      end)

      anthropic_cfg = %Config{
        provider: Anthropic,
        provider_config: %{
          api_key: "k",
          model: "claude-sonnet-5-5",
          code_execution: true,
          server_tools: [%{"type" => "web_search_20250305", "name" => "web_search"}],
          extra_body: %{"thinking" => %{"type" => "adaptive"}},
          req_options: [plug: {Req.Test, :compactor_anthropic_wire}]
        },
        max_tokens: 100,
        compaction: %{
          reserve_tokens: 10,
          keep_recent_tokens: 5,
          fallback: :truncate,
          clear_tool_results: false,
          keep_recent_tool_results: 3
        }
      }

      {:compacted, _} = Compactor.maybe_compact(State.init(anthropic_cfg, long_msgs))
      assert_received {:anthropic_wire_body, anthropic_body}
      refute Map.has_key?(anthropic_body, "tools")
      refute Map.has_key?(anthropic_body, "thinking")
    end

    test "multimodal tool_result lists (atom and wire-format string keys) reuse fixed media token budgets" do
      large_base64 = String.duplicate("A", 100_000)

      atom_msg =
        Message.tool_results([
          %{
            type: "tool_result",
            tool_use_id: "c1",
            content: [
              %{type: "text", text: "abcd"},
              %{type: "image", mime_type: "image/png", data: large_base64},
              %{type: "input_image", image_url: "data:image/png;base64," <> large_base64}
            ]
          }
        ])

      wire_msg =
        Message.tool_results([
          %{
            "type" => "tool_result",
            "tool_use_id" => "c2",
            "content" => [
              %{"type" => "text", "text" => "abcd"},
              %{
                "type" => "image",
                "source" => %{
                  "type" => "base64",
                  "media_type" => "image/png",
                  "data" => large_base64
                }
              },
              %{"type" => "input_image", "image_url" => "data:image/png;base64," <> large_base64}
            ]
          }
        ])

      # 1 ("abcd") + 1000 (image) + 1000 (input_image) = 2001
      assert Estimator.estimate_message_tokens(atom_msg) == 2_001
      assert Estimator.estimate_message_tokens(wire_msg) == 2_001
    end

    test "opts[:deadline] clamps to state.run_deadline instead of extending past it" do
      now = System.monotonic_time(:millisecond)
      run_deadline = now + 25_000
      looser_opt = now + 90_000
      tighter_opt = now + 10_000

      messages = [
        Message.user("original"),
        Message.assistant(String.duplicate("x", 1200)),
        Message.user("middle"),
        Message.assistant("recent"),
        Message.user("latest")
      ]

      base_state =
        build_state(messages,
          max_tokens: 250,
          compaction: [reserve_tokens: 20, keep_recent_tokens: 20],
          provider: ProbeProvider,
          provider_config: %{summary_response: {:ok, summary_text("Clamped")}, test_pid: self()}
        )

      state_with_run_deadline = %{base_state | run_deadline: run_deadline, deadline: run_deadline}

      assert {:compacted, _} =
               Compactor.maybe_compact(state_with_run_deadline, deadline: looser_opt)

      assert_received {:summary_request, _msgs, _tools, cfg_looser}
      assert cfg_looser[:alloy_request_deadline] == run_deadline

      assert {:compacted, _} =
               Compactor.maybe_compact(state_with_run_deadline, deadline: tighter_opt)

      assert_received {:summary_request, _msgs, _tools, cfg_tighter}
      assert cfg_tighter[:alloy_request_deadline] == tighter_opt
    end
  end

  @doc false
  def forward_cleared_event(_event, measurements, metadata, test_pid) when test_pid == self() do
    send(test_pid, {:cleared, measurements, metadata})
  end

  def forward_cleared_event(_event, _measurements, _metadata, _test_pid), do: :ok
end
