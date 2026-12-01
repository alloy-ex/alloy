defmodule Alloy.ReasoningAndEventsTest do
  use ExUnit.Case, async: true

  alias Alloy.Agent.{Config, State}
  alias Alloy.Context.Compactor
  alias Alloy.Message
  alias Alloy.Provider
  alias Alloy.Provider.{Anthropic, Error, Gemini, OpenAI, OpenAICompat, XAI}
  alias Alloy.Provider.Test, as: TestProvider
  alias Alloy.Test.EchoTool
  alias Alloy.Tool.Inline
  alias Alloy.Usage

  defmodule UpdateReasoningMiddleware do
    @behaviour Alloy.Middleware

    @impl Alloy.Middleware
    def call(:before_completion, %{turn: 0} = state) do
      State.prepare(state, reasoning: :low)
    end

    def call(_hook, state), do: state
  end

  defmodule HaltTurn2Middleware do
    @behaviour Alloy.Middleware

    @impl Alloy.Middleware
    def call(:before_completion, %{turn: 1}), do: {:halt, "stop before turn 2"}
    def call(_hook, state), do: state
  end

  defmodule RaiseAfterToolCallMiddleware do
    @behaviour Alloy.Middleware

    @impl Alloy.Middleware
    def call(:after_tool_call, %{config: %{context: %{current_tool_call: %{name: "fast_fail"}}}}) do
      raise "after_tool_boom"
    end

    def call(_hook, state), do: state
  end

  defmodule RaiseBeforeCompletionMiddleware do
    @behaviour Alloy.Middleware

    @impl Alloy.Middleware
    def call(:before_completion, _state), do: raise("turn_exploded")
    def call(_hook, state), do: state
  end

  defmodule RaiseAfterCompletionMiddleware do
    @behaviour Alloy.Middleware

    @impl Alloy.Middleware
    def call(:after_completion, _state), do: raise("after_completion_boom")
    def call(_hook, state), do: state
  end

  defmodule RaiseOnErrorMiddleware do
    @behaviour Alloy.Middleware

    @impl Alloy.Middleware
    def call(:on_error, _state), do: raise("on_error_boom")
    def call(_hook, state), do: state
  end

  defmodule ShrinkOverflowMiddleware do
    @behaviour Alloy.Middleware

    @impl Alloy.Middleware
    def call(:on_context_overflow, state) do
      %{state | messages: [Alloy.Message.user("shrunk")]}
    end

    def call(_hook, state), do: state
  end

  defmodule CaptureReasoningProvider do
    @behaviour Alloy.Provider

    @impl Alloy.Provider
    def complete(_messages, _tools, config) do
      send(config.test_pid, {:captured_reasoning, config.label, Map.get(config, :reasoning)})

      if Map.get(config, :fail?, false) do
        {:error, %Error{kind: :auth, message: "primary failed"}}
      else
        {:ok,
         %{
           stop_reason: :end_turn,
           messages: [Message.assistant("ok")],
           usage: %{input_tokens: 1, output_tokens: 1}
         }}
      end
    end
  end

  describe "Provider.normalize_reasoning/1, Config, and State.prepare/2" do
    test "normalizes valid reasoning atoms and maps and rejects invalid shapes" do
      assert {:ok, nil} = Provider.normalize_reasoning(nil)

      for effort <- [:off, :low, :medium, :high, :xhigh] do
        assert {:ok, %{effort: ^effort, display: nil}} = Provider.normalize_reasoning(effort)
      end

      assert {:ok, %{effort: :high, display: :summarized}} =
               Provider.normalize_reasoning(%{effort: :high, display: :summarized})

      assert {:ok, %{effort: :medium, display: :omitted}} =
               Provider.normalize_reasoning(%{effort: :medium, display: :omitted})

      # :off ignores/clears display hint
      assert {:ok, %{effort: :off, display: nil}} =
               Provider.normalize_reasoning(%{effort: :off, display: :summarized})

      for bad <- [
            :max,
            "high",
            %{},
            %{effort: :invalid},
            %{effort: :high, display: :raw},
            %{effort: :high, extra: true}
          ] do
        assert {:error, %Error{kind: :invalid_request}} = Provider.normalize_reasoning(bad)
        assert_raise ArgumentError, fn -> Provider.normalize_reasoning!(bad) end
      end
    end

    test "Config validates top-level, primary, and fallback :reasoning and State.prepare/2 updates it" do
      cfg =
        Config.from_opts(
          provider: {TestProvider, reasoning: :high},
          reasoning: :medium,
          fallback_providers: [{TestProvider, reasoning: :low}]
        )

      assert cfg.reasoning == %{effort: :medium, display: nil}
      assert cfg.provider_config.reasoning == %{effort: :high, display: nil}

      assert [{TestProvider, %{reasoning: %{effort: :low, display: nil}}}] =
               cfg.fallback_providers

      assert_raise ArgumentError, ~r/Invalid :reasoning/, fn ->
        Config.from_opts(provider: TestProvider, reasoning: :turbo)
      end

      assert_raise ArgumentError, ~r/Invalid :reasoning/, fn ->
        Config.from_opts(
          provider: TestProvider,
          fallback_providers: [{TestProvider, reasoning: :turbo}]
        )
      end

      state = State.init(cfg, [Message.user("hi")])
      updated = State.prepare(state, reasoning: %{effort: :xhigh, display: :summarized})
      assert updated.config.reasoning == %{effort: :xhigh, display: :summarized}
      # Previous provider-level :reasoning was cleared so the prepared value takes effect.
      refute Map.has_key?(updated.config.provider_config, :reasoning)

      # When both provider (with its own :reasoning) and top-level :reasoning are passed to
      # State.prepare/2 in the same call, the new provider's explicit :reasoning is preserved.
      both =
        State.prepare(state,
          provider: {TestProvider, reasoning: :low},
          reasoning: :high
        )

      assert both.config.reasoning == %{effort: :high, display: nil}
      assert both.config.provider_config.reasoning == %{effort: :low, display: nil}
    end

    test "forwards top-level :reasoning to fallbacks while allowing fallback overrides and middleware updates" do
      parent = self()

      assert {:ok, %{text: "ok"}} =
               Alloy.run("Hi",
                 provider:
                   {CaptureReasoningProvider, test_pid: parent, label: :primary, fail?: true},
                 reasoning: :high,
                 fallback_providers: [
                   {CaptureReasoningProvider, test_pid: parent, label: :fb_inherit, fail?: true},
                   {CaptureReasoningProvider,
                    test_pid: parent, label: :fb_override, reasoning: :off}
                 ],
                 max_retries: 0
               )

      assert_received {:captured_reasoning, :primary, %{effort: :high, display: nil}}
      assert_received {:captured_reasoning, :fb_inherit, %{effort: :high, display: nil}}
      assert_received {:captured_reasoning, :fb_override, %{effort: :off, display: nil}}

      # Middleware State.prepare(reasoning: :low) overrides initial provider-level :reasoning.
      assert {:ok, %{text: "ok"}} =
               Alloy.run("Hi",
                 provider:
                   {CaptureReasoningProvider, test_pid: parent, label: :mw, reasoning: :xhigh},
                 middleware: [UpdateReasoningMiddleware],
                 max_retries: 0
               )

      assert_received {:captured_reasoning, :mw, %{effort: :low, display: nil}}
    end
  end

  describe "portable :reasoning across all 5 providers" do
    test "Anthropic translates effort/display, coexists with :output_schema, omits on :off, and respects extra_body" do
      parent = self()

      plug = fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(parent, {:ant_body, Jason.decode!(body)})

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Jason.encode!(%{
            "id" => "msg_1",
            "type" => "message",
            "role" => "assistant",
            "content" => [%{"type" => "text", "text" => ~s({"ok":true})}],
            "stop_reason" => "end_turn",
            "usage" => %{"input_tokens" => 5, "output_tokens" => 5}
          })
        )
      end

      base = %{api_key: "sk-ant", model: "claude-sonnet-5-5", req_options: [plug: plug]}

      schema =
        Alloy.OutputSchema.normalize!(%{type: "object", properties: %{ok: %{type: "boolean"}}})

      # :xhigh + :summarized + :output_schema coexist cleanly
      assert {:ok, _} =
               Anthropic.complete(
                 [Message.user("hi")],
                 [],
                 Map.merge(base, %{
                   reasoning: %{effort: :xhigh, display: :summarized},
                   output_schema: schema
                 })
               )

      assert_received {:ant_body, body1}
      assert body1["thinking"] == %{"type" => "adaptive", "display" => "summarized"}
      assert body1["output_config"]["effort"] == "max"
      assert body1["output_config"]["format"]["type"] == "json_schema"

      # :off explicitly disables thinking on Anthropic, while nil omits thinking
      assert {:ok, _} =
               Anthropic.complete([Message.user("hi")], [], Map.put(base, :reasoning, :off))

      assert_received {:ant_body, body2}
      assert body2["thinking"] == %{"type" => "disabled"}
      refute Map.has_key?(body2, "output_config")

      assert {:ok, _} =
               Anthropic.complete([Message.user("hi")], [], Map.put(base, :reasoning, nil))

      assert_received {:ant_body, body_nil}
      refute Map.has_key?(body_nil, "thinking")
      refute Map.has_key?(body_nil, "output_config")

      # extra_body overrides thinking and output_config.effort
      assert {:ok, _} =
               Anthropic.complete(
                 [Message.user("hi")],
                 [],
                 Map.merge(base, %{
                   reasoning: :high,
                   extra_body: %{
                     "thinking" => %{"type" => "enabled", "budget_tokens" => 4096},
                     "output_config" => %{"effort" => "low"}
                   }
                 })
               )

      assert_received {:ant_body, body3}
      assert body3["thinking"] == %{"type" => "enabled", "budget_tokens" => 4096}
      assert body3["output_config"]["effort"] == "low"

      # Thinking-only extra_body suppresses portable :reasoning completely (no leaked output_config.effort)
      assert {:ok, _} =
               Anthropic.complete(
                 [Message.user("hi")],
                 [],
                 Map.merge(base, %{
                   reasoning: :high,
                   extra_body: %{"thinking" => %{"type" => "enabled", "budget_tokens" => 2048}}
                 })
               )

      assert_received {:ant_body, body_thinking_only}
      assert body_thinking_only["thinking"] == %{"type" => "enabled", "budget_tokens" => 2048}
      refute Map.has_key?(body_thinking_only, "output_config")

      # Invalid :reasoning fails before auth callback runs
      key_calls = :atomics.new(1, signed: false)

      assert {:error, %Error{kind: :invalid_request}} =
               Anthropic.complete(
                 [Message.user("hi")],
                 [],
                 Map.merge(base, %{
                   api_key: fn ->
                     :atomics.add_get(key_calls, 1, 1)
                     {:ok, "never"}
                   end,
                   reasoning: :bad
                 })
               )

      assert :atomics.get(key_calls, 1) == 0
    end

    test "OpenAI / xAI translates effort/summary and respects extra_body" do
      parent = self()

      plug = fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(parent, {:oai_body, Jason.decode!(body)})

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Jason.encode!(%{
            "id" => "resp_1",
            "status" => "completed",
            "output" => [
              %{
                "type" => "message",
                "role" => "assistant",
                "content" => [%{"type" => "output_text", "text" => "ok"}]
              }
            ],
            "usage" => %{"input_tokens" => 1, "output_tokens" => 1}
          })
        )
      end

      base = %{api_key: "sk-oai", model: "gpt-5.4", req_options: [plug: plug]}

      assert {:ok, _} =
               OpenAI.complete(
                 [Message.user("hi")],
                 [],
                 Map.put(base, :reasoning, %{effort: :xhigh, display: :summarized})
               )

      assert_received {:oai_body, body1}
      assert body1["reasoning"] == %{"effort" => "xhigh", "summary" => "auto"}

      assert {:ok, _} = XAI.complete([Message.user("hi")], [], Map.put(base, :reasoning, :off))
      assert_received {:oai_body, body2}
      assert body2["reasoning"] == %{"effort" => "none"}

      assert {:ok, _} =
               OpenAI.complete(
                 [Message.user("hi")],
                 [],
                 Map.merge(base, %{
                   reasoning: :high,
                   extra_body: %{"reasoning" => %{"effort" => "low", "summary" => "detailed"}}
                 })
               )

      assert_received {:oai_body, body3}
      assert body3["reasoning"] == %{"effort" => "low", "summary" => "detailed"}

      # Invalid :reasoning fails before auth callback
      key_calls = :atomics.new(1, signed: false)

      assert {:error, %Error{kind: :invalid_request}} =
               OpenAI.complete(
                 [Message.user("hi")],
                 [],
                 Map.merge(base, %{
                   api_key: fn ->
                     :atomics.add_get(key_calls, 1, 1)
                     {:ok, "never"}
                   end,
                   reasoning: :bad
                 })
               )

      assert :atomics.get(key_calls, 1) == 0
    end

    test "Gemini translates thinkingConfig and respects explicit generation_config" do
      parent = self()

      plug = fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(parent, {:gem_body, Jason.decode!(body)})

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Jason.encode!(%{
            "candidates" => [
              %{
                "content" => %{"role" => "model", "parts" => [%{"text" => "ok"}]},
                "finishReason" => "STOP"
              }
            ],
            "usageMetadata" => %{"promptTokenCount" => 1, "candidatesTokenCount" => 1}
          })
        )
      end

      base = %{api_key: "gk-1", model: "gemini-3-flash", req_options: [plug: plug]}

      assert {:ok, _} =
               Gemini.complete(
                 [Message.user("hi")],
                 [],
                 Map.put(base, :reasoning, %{effort: :high, display: :summarized})
               )

      assert_received {:gem_body, body1}

      assert body1["generationConfig"]["thinkingConfig"] == %{
               "thinkingLevel" => "HIGH",
               "includeThoughts" => true
             }

      assert {:ok, _} =
               Gemini.complete(
                 [Message.user("hi")],
                 [],
                 Map.put(base, :reasoning, %{effort: :low, display: :omitted})
               )

      assert_received {:gem_body, body2}

      assert body2["generationConfig"]["thinkingConfig"] == %{
               "thinkingLevel" => "LOW",
               "includeThoughts" => false
             }

      assert {:ok, _} = Gemini.complete([Message.user("hi")], [], Map.put(base, :reasoning, :off))
      assert_received {:gem_body, body3}
      assert body3["generationConfig"]["thinkingConfig"] == %{"thinkingBudget" => 0}

      # Explicit generation_config.thinkingConfig takes precedence
      assert {:ok, _} =
               Gemini.complete(
                 [Message.user("hi")],
                 [],
                 Map.merge(base, %{
                   reasoning: :high,
                   generation_config: %{thinkingConfig: %{thinkingBudget: 2048}}
                 })
               )

      assert_received {:gem_body, body4}
      assert body4["generationConfig"]["thinkingConfig"] == %{"thinkingBudget" => 2048}
    end

    test "OpenAICompat sets reasoning_effort" do
      parent = self()

      plug = fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(parent, {:compat_body, Jason.decode!(body)})

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Jason.encode!(%{
            "choices" => [
              %{
                "message" => %{"role" => "assistant", "content" => "ok"},
                "finish_reason" => "stop"
              }
            ]
          })
        )
      end

      compat_base = %{
        api_url: "http://localhost:11434",
        model: "qwen",
        req_options: [plug: plug]
      }

      assert {:ok, _} =
               OpenAICompat.complete(
                 [Message.user("hi")],
                 [],
                 Map.put(compat_base, :reasoning, :xhigh)
               )

      assert_received {:compat_body, cb1}
      assert cb1["reasoning_effort"] == "xhigh"

      assert {:ok, _} =
               OpenAICompat.complete(
                 [Message.user("hi")],
                 [],
                 Map.merge(compat_base, %{
                   reasoning: :high,
                   extra_body: %{"reasoning_effort" => "low"}
                 })
               )

      assert_received {:compat_body, cb2}
      assert cb2["reasoning_effort"] == "low"
    end

    test "Compactor strips top-level and provider-level :reasoning on summary calls" do
      parent = self()

      cfg =
        Config.from_opts(
          provider:
            {CaptureReasoningProvider, test_pid: parent, label: :summary, reasoning: :xhigh},
          reasoning: :high,
          max_tokens: 1_000,
          compaction: [reserve_tokens: 200, keep_recent_tokens: 50]
        )

      long = String.duplicate("word ", 1_200)

      state =
        State.init(cfg, [
          Message.user("Initial question"),
          Message.assistant(long),
          Message.user("Follow up"),
          Message.assistant("Recent reply")
        ])

      _compacted = Compactor.call(:before_completion, state)
      assert_received {:captured_reasoning, :summary, nil}
    end
  end

  describe "uniform streaming events (:thinking_delta and :tool_call_delta)" do
    test "Anthropic emits :tool_call_delta for client tool_use and skips server_tool_use" do
      parent = self()

      sse =
        [
          sse_event("message_start", %{
            "message" => %{"usage" => %{"input_tokens" => 5, "output_tokens" => 0}}
          }),
          sse_event("content_block_start", %{
            "index" => 0,
            "content_block" => %{
              "type" => "server_tool_use",
              "id" => "srv_1",
              "name" => "web_search",
              "input" => %{}
            }
          }),
          sse_event("content_block_delta", %{
            "index" => 0,
            "delta" => %{"type" => "input_json_delta", "partial_json" => ~s({"q":"x"})}
          }),
          sse_event("content_block_stop", %{"index" => 0}),
          sse_event("content_block_start", %{
            "index" => 1,
            "content_block" => %{
              "type" => "tool_use",
              "id" => "toolu_1",
              "name" => "read",
              "input" => %{}
            }
          }),
          sse_event("content_block_delta", %{
            "index" => 1,
            "delta" => %{"type" => "input_json_delta", "partial_json" => ~s({"path":)}
          }),
          sse_event("content_block_delta", %{
            "index" => 1,
            "delta" => %{"type" => "input_json_delta", "partial_json" => ~s("a.ex"})}
          }),
          sse_event("content_block_stop", %{"index" => 1}),
          sse_event("message_delta", %{
            "delta" => %{"stop_reason" => "tool_use"},
            "usage" => %{"output_tokens" => 10}
          }),
          sse_event("message_stop", %{})
        ]
        |> Enum.join()

      plug = sse_plug(sse)

      assert {:ok, %{stop_reason: :tool_use}} =
               Anthropic.stream(
                 [Message.user("read a.ex")],
                 [],
                 %{
                   api_key: "sk-ant",
                   model: "claude-sonnet-5-5",
                   on_event: &send(parent, {:ev, &1}),
                   req_options: [plug: plug]
                 },
                 fn _ -> :ok end
               )

      assert_received {:ev,
                       {:tool_call_delta,
                        %{id: "toolu_1", index: 1, name: "read", arguments_delta: ""}}}

      assert_received {:ev,
                       {:tool_call_delta,
                        %{id: "toolu_1", index: 1, name: "read", arguments_delta: ~s({"path":)}}}

      assert_received {:ev,
                       {:tool_call_delta,
                        %{id: "toolu_1", index: 1, name: "read", arguments_delta: ~s("a.ex"})}}}

      refute_received {:ev, {:tool_call_delta, %{id: "srv_1"}}}
    end

    test "OpenAI emits :thinking_delta and :tool_call_delta during Responses streaming" do
      parent = self()

      sse =
        [
          sse_event("response.reasoning_summary_text.delta", %{
            "type" => "response.reasoning_summary_text.delta",
            "delta" => "Thinking "
          }),
          sse_event("response.reasoning_text.delta", %{
            "type" => "response.reasoning_text.delta",
            "delta" => "deeply."
          }),
          sse_event("response.output_item.added", %{
            "type" => "response.output_item.added",
            "output_index" => 1,
            "item" => %{
              "id" => "fc_1",
              "call_id" => "call_1",
              "type" => "function_call",
              "name" => "echo",
              "arguments" => ""
            }
          }),
          sse_event("response.function_call_arguments.delta", %{
            "type" => "response.function_call_arguments.delta",
            "item_id" => "fc_1",
            "output_index" => 1,
            "delta" => ~s({"text":"hi"})
          }),
          sse_event("response.completed", %{
            "type" => "response.completed",
            "response" => %{
              "id" => "resp_1",
              "status" => "completed",
              "output" => [
                %{
                  "id" => "fc_1",
                  "call_id" => "call_1",
                  "type" => "function_call",
                  "name" => "echo",
                  "arguments" => ~s({"text":"hi"})
                }
              ],
              "usage" => %{"input_tokens" => 5, "output_tokens" => 5}
            }
          })
        ]
        |> Enum.join()

      plug = sse_plug(sse)

      assert {:ok, %{stop_reason: :tool_use}} =
               OpenAI.stream(
                 [Message.user("hi")],
                 [],
                 %{
                   api_key: "sk-oai",
                   model: "gpt-5.4",
                   on_event: &send(parent, {:ev, &1}),
                   req_options: [plug: plug]
                 },
                 fn _ -> :ok end
               )

      assert_received {:ev, {:thinking_delta, "Thinking "}}
      assert_received {:ev, {:thinking_delta, "deeply."}}

      assert_received {:ev,
                       {:tool_call_delta,
                        %{id: "call_1", index: 1, name: "echo", arguments_delta: ""}}}

      assert_received {:ev,
                       {:tool_call_delta,
                        %{
                          id: "call_1",
                          index: 1,
                          name: "echo",
                          arguments_delta: ~s({"text":"hi"})
                        }}}
    end

    test "Gemini emits :thinking_delta and :tool_call_delta during SSE streaming" do
      parent = self()

      sse =
        "data: " <>
          Jason.encode!(%{
            "candidates" => [
              %{
                "content" => %{
                  "role" => "model",
                  "parts" => [
                    %{"text" => "Plan step 1", "thought" => true},
                    %{
                      "functionCall" => %{
                        "id" => "gcall_1",
                        "name" => "echo",
                        "args" => %{"text" => "yo"}
                      }
                    }
                  ]
                },
                "finishReason" => "STOP"
              }
            ],
            "usageMetadata" => %{"promptTokenCount" => 3, "candidatesTokenCount" => 4}
          }) <> "\n\n"

      assert {:ok, %{stop_reason: :tool_use}} =
               Gemini.stream(
                 [Message.user("hi")],
                 [],
                 %{
                   api_key: "gk-1",
                   model: "gemini-3-flash",
                   on_event: &send(parent, {:ev, &1}),
                   req_options: [plug: sse_plug(sse)]
                 },
                 fn _ -> :ok end
               )

      assert_received {:ev, {:thinking_delta, "Plan step 1"}}

      assert_received {:ev,
                       {:tool_call_delta,
                        %{
                          id: "gcall_1",
                          index: 0,
                          name: "echo",
                          arguments_delta: ~s({"text":"yo"})
                        }}}
    end

    test "OpenAICompat emits :thinking_delta and :tool_call_delta and suppresses events on malformed chunks" do
      parent = self()

      sse =
        "data: " <>
          Jason.encode!(%{
            "choices" => [
              %{
                "delta" => %{
                  "reasoning_content" => "Step A",
                  "content" => [%{"type" => "thinking", "thinking" => "Step B"}],
                  "tool_calls" => [
                    %{
                      "index" => 0,
                      "id" => "call_c1",
                      "type" => "function",
                      "function" => %{"name" => "echo", "arguments" => ~s({"text":)}
                    }
                  ]
                }
              }
            ]
          }) <>
          "\n\ndata: " <>
          Jason.encode!(%{
            "choices" => [
              %{
                "delta" => %{
                  "tool_calls" => [
                    %{"index" => 0, "function" => %{"arguments" => ~s("ok"})}}
                  ]
                },
                "finish_reason" => "tool_calls"
              }
            ]
          }) <> "\n\ndata: [DONE]\n\n"

      assert {:ok, %{stop_reason: :tool_use}} =
               OpenAICompat.stream(
                 [Message.user("hi")],
                 [],
                 %{
                   api_url: "http://localhost:11434",
                   model: "deepseek-r1",
                   on_event: &send(parent, {:ev, &1}),
                   req_options: [plug: sse_plug(sse)]
                 },
                 fn _ -> :ok end
               )

      assert_received {:ev, {:thinking_delta, "Step A"}}
      assert_received {:ev, {:thinking_delta, "Step B"}}

      assert_received {:ev,
                       {:tool_call_delta,
                        %{id: "call_c1", index: 0, name: "echo", arguments_delta: ~s({"text":)}}}

      assert_received {:ev,
                       {:tool_call_delta,
                        %{id: "call_c1", index: 0, name: "echo", arguments_delta: ~s("ok"})}}}

      # Malformed tool_calls sibling on the same chunk must NOT leak :thinking_delta
      bad_sse =
        "data: " <>
          Jason.encode!(%{
            "choices" => [
              %{
                "delta" => %{
                  "reasoning_content" => "should-not-emit",
                  "tool_calls" => "not-a-list"
                }
              }
            ]
          }) <> "\n\ndata: [DONE]\n\n"

      assert {:error, %Error{kind: :protocol_error}} =
               OpenAICompat.stream(
                 [Message.user("hi")],
                 [],
                 %{
                   api_url: "http://localhost:11434",
                   model: "deepseek-r1",
                   on_event: &send(parent, {:bad_ev, &1}),
                   req_options: [plug: sse_plug(bad_sse)]
                 },
                 fn _ -> :ok end
               )

      refute_received {:bad_ev, _}
    end
  end

  describe "turn lifecycle (:turn_start / :turn_end) and :tool_update streaming" do
    test "emits :turn_start and :turn_end with per-turn usage diff and nil stop_reason on halted turn" do
      parent = self()

      {:ok, pid} =
        TestProvider.start_link([
          {:ok,
           %{
             stop_reason: :tool_use,
             messages: [
               Message.assistant_blocks([
                 %{type: "tool_use", id: "t1", name: "echo", input: %{"text" => "hello"}}
               ])
             ],
             usage: %{input_tokens: 10, output_tokens: 4}
           }},
          {:ok,
           %{
             stop_reason: :end_turn,
             messages: [Message.assistant("Done")],
             usage: %{input_tokens: 20, output_tokens: 6}
           }}
        ])

      assert {:ok, result} =
               Alloy.run("Run echo",
                 provider: {TestProvider, agent_pid: pid},
                 tools: [Alloy.Test.EchoTool],
                 on_event: &send(parent, {:ev, &1})
               )

      assert result.status == :completed

      events = collect_events()
      turn_events = Enum.filter(events, &(&1.event in [:turn_start, :turn_end]))

      assert [
               %{event: :turn_start, turn: 1, payload: %{turn: 1}},
               %{
                 event: :turn_end,
                 turn: 1,
                 payload: %{
                   turn: 1,
                   status: :running,
                   stop_reason: :tool_use,
                   usage: %Usage{input_tokens: 10, output_tokens: 4}
                 }
               },
               %{event: :turn_start, turn: 2, payload: %{turn: 2}},
               %{
                 event: :turn_end,
                 turn: 2,
                 payload: %{
                   turn: 2,
                   status: :completed,
                   stop_reason: :end_turn,
                   usage: %Usage{input_tokens: 20, output_tokens: 6}
                 }
               }
             ] = turn_events

      # When turn 2 halts in :before_completion middleware, stop_reason is nil (never turn 1's :tool_use)
      {:ok, pid2} =
        TestProvider.start_link([
          TestProvider.tool_use_response([%{id: "t1", name: "echo", input: %{"text" => "hi"}}])
        ])

      assert {:error, halted} =
               Alloy.run("Run echo",
                 provider: {TestProvider, agent_pid: pid2},
                 tools: [Alloy.Test.EchoTool],
                 middleware: [HaltTurn2Middleware],
                 on_event: &send(parent, {:ev, &1})
               )

      assert halted.status == :halted
      halted_events = collect_events()
      t2_end = Enum.find(halted_events, &(&1.event == :turn_end and &1.turn == 2))
      assert t2_end.payload.status == :halted
      assert t2_end.payload.stop_reason == nil
      assert t2_end.payload.usage == %Usage{}
    end

    test "marshals :tool_update strictly on the caller process between :tool_start and :tool_end" do
      caller = self()

      streaming_tool = %Inline{
        name: "streamer",
        description: "Emits incremental progress",
        input_schema: %{type: "object", properties: %{}},
        execute: fn _input, context ->
          context.on_tool_update.("part-1")
          Process.sleep(15)
          context.on_tool_update.("part-2")
          {:ok, "done"}
        end
      }

      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.tool_use_response([%{id: "call_s1", name: "streamer", input: %{}}]),
          TestProvider.text_response("finished")
        ])

      assert {:ok, _} =
               Alloy.run("stream it",
                 provider: {TestProvider, agent_pid: pid},
                 tools: [streaming_tool],
                 on_event: fn ev -> send(caller, {:ev, {self(), ev}}) end
               )

      delivered = collect_pid_events()
      assert Enum.all?(delivered, fn {pid, _ev} -> pid == caller end)

      tool_events =
        delivered
        |> Enum.map(fn {_pid, ev} -> ev end)
        |> Enum.filter(&(&1.event in [:tool_start, :tool_update, :tool_end]))

      assert [
               %{event: :tool_start, seq: s0, payload: %{id: "call_s1", name: "streamer"}},
               %{
                 event: :tool_update,
                 seq: s1,
                 payload: %{id: "call_s1", name: "streamer", chunk: "part-1", start_event_seq: s0}
               },
               %{
                 event: :tool_update,
                 seq: s2,
                 payload: %{id: "call_s1", name: "streamer", chunk: "part-2", start_event_seq: s0}
               },
               %{
                 event: :tool_end,
                 seq: s3,
                 payload: %{id: "call_s1", name: "streamer", start_event_seq: s0}
               }
             ] = tool_events

      assert s0 < s1 and s1 < s2 and s2 < s3
    end

    test "Executor enforces tool_timeout independently of slow :on_event callbacks and keeps mailbox clean on timeout/abort" do
      parent = self()

      # 1. Slow on_event (200ms) must NOT delay tool_timeout (40ms) killing the tool before
      #    an observable side effect at 100ms.
      side_effect_flag = :atomics.new(1, signed: false)

      slow_side_effect_tool = %Inline{
        name: "side_effect",
        description: "Streams then performs a side effect",
        input_schema: %{type: "object", properties: %{}},
        execute: fn _input, context ->
          if fun = Map.get(context, :on_tool_update), do: fun.("tick")
          Process.sleep(100)
          :atomics.put(side_effect_flag, 1, 1)
          {:ok, "too late"}
        end
      }

      {:ok, pid1} =
        TestProvider.start_link([
          TestProvider.tool_use_response([%{id: "c_slow", name: "side_effect", input: %{}}]),
          TestProvider.text_response("after timeout")
        ])

      assert {:ok, _} =
               Alloy.run("go",
                 provider: {TestProvider, agent_pid: pid1},
                 tools: [slow_side_effect_tool],
                 tool_timeout: 40,
                 on_event: fn
                   %{event: :tool_update} = ev ->
                     send(parent, {:slow_cb_ev, ev})
                     Process.sleep(200)

                   ev ->
                     send(parent, {:slow_cb_ev, ev})
                 end
               )

      assert :atomics.get(side_effect_flag, 1) == 0
      # Flush expected test notifications, then verify zero leaked runtime/timer/monitor messages.
      drain_tagged(:slow_cb_ev)
      refute_receive _, 80

      # 2. Spawning a child that emits late updates after tool_timeout must not leak into mailbox
      #    and must never emit :tool_update after :tool_end.
      late_update_tool = %Inline{
        name: "late_child",
        description: "Spawns child that keeps sending updates",
        input_schema: %{type: "object", properties: %{}},
        execute: fn _input, context ->
          fun = Map.get(context, :on_tool_update)

          spawn(fn ->
            Enum.each(1..5, fn i ->
              if fun, do: fun.("late-#{i}")
              Process.sleep(20)
            end)
          end)

          Process.sleep(500)
          {:ok, "never"}
        end
      }

      {:ok, pid2} =
        TestProvider.start_link([
          TestProvider.tool_use_response([%{id: "c_late", name: "late_child", input: %{}}]),
          TestProvider.text_response("done")
        ])

      assert {:ok, _} =
               Alloy.run("go",
                 provider: {TestProvider, agent_pid: pid2},
                 tools: [late_update_tool],
                 tool_timeout: 35,
                 on_event: &send(parent, {:late_ev, &1})
               )

      late_events = drain_tagged(:late_ev)
      end_idx = Enum.find_index(late_events, &(&1.event == :tool_end))
      assert is_integer(end_idx)
      refute Enum.any?(Enum.drop(late_events, end_idx + 1), &(&1.event == :tool_update))
      refute_receive _, 120

      # 3. Throwing from :tool_update or raising in :after_tool_call cleans up running siblings
      #    and leaves zero monitor/timer/update messages in the caller mailbox.
      sibling_alive = :atomics.new(1, signed: false)

      throw_tool = %Inline{
        name: "throw_trigger",
        description: "Emits update",
        input_schema: %{type: "object", properties: %{}},
        execute: fn _input, context ->
          if fun = Map.get(context, :on_tool_update), do: fun.("boom")
          Process.sleep(200)
          {:ok, "ok"}
        end
      }

      sibling_tool = %Inline{
        name: "sibling",
        description: "Sleeps",
        input_schema: %{type: "object", properties: %{}},
        execute: fn _input, _context ->
          Process.sleep(150)
          :atomics.put(sibling_alive, 1, 1)
          {:ok, "ok"}
        end
      }

      {:ok, pid3} =
        TestProvider.start_link([
          TestProvider.tool_use_response([
            %{id: "t_throw", name: "throw_trigger", input: %{}},
            %{id: "t_sib", name: "sibling", input: %{}}
          ])
        ])

      assert catch_throw(
               Alloy.run("go",
                 provider: {TestProvider, agent_pid: pid3},
                 tools: [throw_tool, sibling_tool],
                 tool_timeout: 200,
                 on_event: fn
                   %{event: :tool_update} -> throw(:abort_ui)
                   _ -> :ok
                 end
               )
             ) == :abort_ui

      refute_receive _, 250
      assert :atomics.get(sibling_alive, 1) == 0

      # Raising in :after_tool_call while sibling runs leaves mailbox clean too.
      fast_fail = %Inline{
        name: "fast_fail",
        description: "Fast",
        input_schema: %{type: "object", properties: %{}},
        execute: fn _input, _ctx -> {:ok, "fast"} end
      }

      {:ok, pid4} =
        TestProvider.start_link([
          TestProvider.tool_use_response([
            %{id: "t_ff", name: "fast_fail", input: %{}},
            %{id: "t_sib2", name: "sibling", input: %{}}
          ])
        ])

      assert_raise RuntimeError, "after_tool_boom", fn ->
        Alloy.run("go",
          provider: {TestProvider, agent_pid: pid4},
          tools: [fast_fail, sibling_tool],
          middleware: [RaiseAfterToolCallMiddleware],
          tool_timeout: 200
        )
      end

      refute_receive _, 250
      assert :atomics.get(sibling_alive, 1) == 0
    end

    test "parallel batch with tool_concurrency < batch size keeps :tool_update inside each call's window" do
      caller = self()

      worker_tool = %Inline{
        name: "work",
        description: "Work",
        input_schema: %{type: "object", properties: %{n: %{type: "integer"}}},
        execute: fn %{"n" => n}, context ->
          if fun = Map.get(context, :on_tool_update), do: fun.("u-#{n}")
          Process.sleep(10)
          {:ok, "ok-#{n}"}
        end
      }

      calls = for n <- 1..4, do: %{id: "c_#{n}", name: "work", input: %{"n" => n}}

      {:ok, pid} =
        TestProvider.start_link([
          TestProvider.tool_use_response(calls),
          TestProvider.text_response("all done")
        ])

      assert {:ok, %{status: :completed}} =
               Alloy.run("run 4",
                 provider: {TestProvider, agent_pid: pid},
                 tools: [worker_tool],
                 tool_concurrency: 2,
                 on_event: &send(caller, {:ev, &1})
               )

      events = collect_events()

      for n <- 1..4 do
        id = "c_#{n}"
        start_ev = Enum.find(events, &(&1.event == :tool_start and &1.payload.id == id))
        update_ev = Enum.find(events, &(&1.event == :tool_update and &1.payload.id == id))
        end_ev = Enum.find(events, &(&1.event == :tool_end and &1.payload.id == id))

        assert start_ev.seq < update_ev.seq
        assert update_ev.seq < end_ev.seq
        assert update_ev.payload.start_event_seq == start_ev.seq
        assert end_ev.payload.start_event_seq == start_ev.seq
      end
    end

    test "Executor gates :on_tool_update on subscriber and closes alias against surviving child spammers" do
      parent = self()

      no_sub_tool = %Inline{
        name: "check_ctx",
        description: "Checks on_tool_update presence",
        input_schema: %{type: "object", properties: %{}},
        execute: fn _input, context ->
          send(parent, {:has_update_cb, Map.has_key?(context, :on_tool_update)})
          {:ok, "ok"}
        end
      }

      {:ok, pid0} =
        TestProvider.start_link([
          TestProvider.tool_use_response([%{id: "c0", name: "check_ctx", input: %{}}]),
          TestProvider.text_response("done")
        ])

      assert {:ok, %{status: :completed}} =
               Alloy.run("go", provider: {TestProvider, agent_pid: pid0}, tools: [no_sub_tool])

      assert_received {:has_update_cb, false}

      stop_spammer = :atomics.new(1, signed: false)

      spammer_tool = %Inline{
        name: "spammer",
        description: "Spawns persistent updater",
        input_schema: %{type: "object", properties: %{}},
        execute: fn _input, context ->
          fun = Map.fetch!(context, :on_tool_update)

          child =
            spawn(fn ->
              Stream.repeatedly(fn -> :tick end)
              |> Enum.reduce_while(:ok, fn :tick, :ok ->
                if :atomics.get(stop_spammer, 1) == 1 do
                  {:halt, :ok}
                else
                  fun.("spam")
                  Process.sleep(5)
                  {:cont, :ok}
                end
              end)
            end)

          send(parent, {:spammer_child, child})
          Process.sleep(15)
          {:ok, "done"}
        end
      }

      {:ok, pid1} =
        TestProvider.start_link([
          TestProvider.tool_use_response([%{id: "c_spam", name: "spammer", input: %{}}]),
          TestProvider.text_response("finished")
        ])

      started_at = System.monotonic_time(:millisecond)

      assert {:ok, %{status: :completed, text: "finished"}} =
               Alloy.run("go",
                 provider: {TestProvider, agent_pid: pid1},
                 tools: [spammer_tool],
                 timeout_ms: 500,
                 on_event: fn
                   %{event: :tool_update} = ev ->
                     send(parent, {:spam_ev, ev})
                     Process.sleep(10)

                   ev ->
                     send(parent, {:spam_ev, ev})
                 end
               )

      elapsed = System.monotonic_time(:millisecond) - started_at
      :atomics.put(stop_spammer, 1, 1)
      assert_receive {:spammer_child, child_pid}, 1_000
      assert elapsed < 400

      spam_events = drain_tagged(:spam_ev)
      end_idx = Enum.find_index(spam_events, &(&1.event == :tool_end))
      assert is_integer(end_idx)
      refute Enum.any?(Enum.drop(spam_events, end_idx + 1), &(&1.event == :tool_update))
      refute_receive _, 80
      Process.exit(child_pid, :kill)
    end

    test "Executor prioritizes terminal timeout over a burst of queued :tool_update chunks" do
      parent = self()

      burst_tool = %Inline{
        name: "burst",
        description: "Emits 150 updates then hangs",
        input_schema: %{type: "object", properties: %{}},
        execute: fn _input, context ->
          fun = Map.fetch!(context, :on_tool_update)
          Enum.each(1..150, fn i -> fun.("u-#{i}") end)
          Process.sleep(5_000)
          {:ok, "never"}
        end
      }

      {:ok, burst_pid} =
        TestProvider.start_link([
          TestProvider.tool_use_response([%{id: "c_burst", name: "burst", input: %{}}]),
          TestProvider.text_response("done")
        ])

      burst_started = System.monotonic_time(:millisecond)

      assert {:ok, _} =
               Alloy.run("go",
                 provider: {TestProvider, agent_pid: burst_pid},
                 tools: [burst_tool],
                 tool_timeout: 40,
                 timeout_ms: 500,
                 on_event: fn
                   %{event: :tool_update} = ev ->
                     send(parent, {:burst_ev, ev})
                     Process.sleep(10)

                   ev ->
                     send(parent, {:burst_ev, ev})
                 end
               )

      assert System.monotonic_time(:millisecond) - burst_started < 350
      assert length(Enum.filter(drain_tagged(:burst_ev), &(&1.event == :tool_update))) < 50
    end

    test "OwnedWorker enforces pre-expired deadline before running worker function" do
      parent = self()
      expired_deadline = System.monotonic_time(:millisecond) - 1

      owner =
        Alloy.OwnedWorker.start(expired_deadline, fn ->
          send(parent, :expired_worker_ran)
          :unexpected
        end)

      assert Task.await(owner, 1_000) == :timeout
      refute_received :expired_worker_ran
    end

    test "State.prepare(reasoning: ...) preserves provider_state and provider_response_metadata" do
      state =
        State.init(Config.from_opts(provider: {Anthropic, api_key: "sk-ant", reasoning: :high}))

      state = %{
        state
        | provider_state: %{container_id: "cntr_123"},
          provider_response_metadata: %{model_version: "claude-sonnet-4-6"}
      }

      updated = State.prepare(state, reasoning: :off)
      assert updated.config.reasoning == %{effort: :off, display: nil}
      assert updated.provider_state == %{container_id: "cntr_123"}
      assert updated.provider_response_metadata == %{model_version: "claude-sonnet-4-6"}
    end

    test "max_turns: 1 emits final :turn_end with :max_turns status" do
      parent = self()

      {:ok, max_pid} =
        TestProvider.start_link([
          TestProvider.tool_use_response([%{id: "t1", name: "echo", input: %{"text" => "hi"}}])
        ])

      assert {:ok, %{status: :max_turns}} =
               Alloy.run("loop",
                 provider: {TestProvider, agent_pid: max_pid},
                 tools: [EchoTool],
                 max_turns: 1,
                 on_event: &send(parent, {:max_ev, &1})
               )

      assert [%{event: :turn_end, payload: %{status: :max_turns}}] =
               Enum.filter(drain_tagged(:max_ev), &(&1.event == :turn_end))
    end

    test "exceptions and throws during a turn emit paired :turn_end and preserve accounted usage" do
      parent = self()

      # Pre-response exception
      {:ok, err_pid} = TestProvider.start_link([TestProvider.text_response("never")])

      assert_raise RuntimeError, "turn_exploded", fn ->
        Alloy.run("boom",
          provider: {TestProvider, agent_pid: err_pid},
          middleware: [RaiseBeforeCompletionMiddleware],
          on_event: &send(parent, {:boom_ev, &1})
        )
      end

      boom_events = drain_tagged(:boom_ev)
      assert Enum.any?(boom_events, &(&1.event == :turn_start and &1.turn == 1))
      assert Enum.any?(boom_events, &(&1.event == :turn_end and &1.payload.status == :error))

      # Post-response (:after_completion) and refusal (:on_error) exceptions keep stop_reason & usage
      for {response, middleware, expected_msg, expected_sr} <- [
            {%{
               stop_reason: :end_turn,
               messages: [Message.assistant("done")],
               usage: %{input_tokens: 7, output_tokens: 3}
             }, RaiseAfterCompletionMiddleware, "after_completion_boom", :end_turn},
            {%{stop_reason: :refusal, messages: [], usage: %{input_tokens: 7, output_tokens: 3}},
             RaiseOnErrorMiddleware, "on_error_boom", :refusal}
          ] do
        {:ok, pid} = TestProvider.start_link([{:ok, response}])

        assert_raise RuntimeError, expected_msg, fn ->
          Alloy.run("go",
            provider: {TestProvider, agent_pid: pid},
            middleware: [middleware],
            on_event: &send(parent, {:post_err_ev, &1})
          )
        end

        assert [
                 %{
                   event: :turn_end,
                   payload: %{
                     turn: 1,
                     status: :error,
                     stop_reason: ^expected_sr,
                     usage: %Usage{input_tokens: 7, output_tokens: 3}
                   }
                 }
               ] = Enum.filter(drain_tagged(:post_err_ev), &(&1.event == :turn_end))
      end

      # Throwing from :turn_start still attempts paired :turn_end (:error) before propagating
      {:ok, ts_pid} = TestProvider.start_link([TestProvider.text_response("never")])

      assert catch_throw(
               Alloy.run("go",
                 provider: {TestProvider, agent_pid: ts_pid},
                 on_event: fn
                   %{event: :turn_start} = ev ->
                     send(parent, {:ts_throw_ev, ev})
                     throw(:abort_on_start)

                   ev ->
                     send(parent, {:ts_throw_ev, ev})
                 end
               )
             ) == :abort_on_start

      ts_events = drain_tagged(:ts_throw_ev)
      assert Enum.any?(ts_events, &(&1.event == :turn_start and &1.turn == 1))
      assert Enum.any?(ts_events, &(&1.event == :turn_end and &1.payload.status == :error))
    end

    test "deadline expiry during slow :turn_stop telemetry or :turn_end callback agrees with Result.status" do
      parent = self()

      # Slow [:alloy, :turn, :stop] telemetry flips both continuing and max_turns: 1 turns to :error
      for extra_opts <- [[], [max_turns: 1]] do
        tel_id = "slice2-slow-turn-stop-#{inspect(make_ref())}"

        :ok =
          :telemetry.attach(
            tel_id,
            [:alloy, :turn, :stop],
            fn _ev, _meas, meta, _cfg ->
              if self() == parent and meta.turn == 1, do: Process.sleep(160)
            end,
            nil
          )

        try do
          {:ok, pid} =
            TestProvider.start_link([
              TestProvider.tool_use_response([
                %{id: "t1", name: "echo", input: %{"text" => "hi"}}
              ]),
              TestProvider.text_response("should not run")
            ])

          assert {:error, %Alloy.Result{status: :error, turns: 1}} =
                   Alloy.run(
                     "go",
                     [
                       provider: {TestProvider, agent_pid: pid},
                       tools: [EchoTool],
                       timeout_ms: 120,
                       on_event: &send(parent, {:slow_tel_ev, &1})
                     ] ++ extra_opts
                   )
        after
          :telemetry.detach(tel_id)
        end

        evs = drain_tagged(:slow_tel_ev)
        assert [%{turn: 1}] = Enum.filter(evs, &(&1.event == :turn_start))

        assert [%{turn: 1, payload: %{status: :error}}] =
                 Enum.filter(evs, &(&1.event == :turn_end))
      end

      # Slow :turn_end callback on continuing turn fails turn 2; on max_turns: 1 preserves :max_turns
      {:ok, cb_pid} =
        TestProvider.start_link([
          TestProvider.tool_use_response([%{id: "t_cb", name: "echo", input: %{"text" => "hi"}}]),
          TestProvider.text_response("should not run")
        ])

      assert {:error, %Alloy.Result{status: :error, turns: 1}} =
               Alloy.run("go",
                 provider: {TestProvider, agent_pid: cb_pid},
                 tools: [EchoTool],
                 timeout_ms: 120,
                 on_event: fn ev ->
                   send(parent, {:slow_cb_ev, ev})
                   if ev.event == :turn_end and ev.turn == 1, do: Process.sleep(160)
                 end
               )

      assert [%{turn: 1, payload: %{status: :running}}, %{turn: 2, payload: %{status: :error}}] =
               Enum.filter(drain_tagged(:slow_cb_ev), &(&1.event == :turn_end))

      {:ok, mt_cb_pid} =
        TestProvider.start_link([
          TestProvider.tool_use_response([%{id: "t_mt", name: "echo", input: %{"text" => "hi"}}])
        ])

      assert {:ok, %Alloy.Result{status: :max_turns, turns: 1}} =
               Alloy.run("go",
                 provider: {TestProvider, agent_pid: mt_cb_pid},
                 tools: [EchoTool],
                 max_turns: 1,
                 timeout_ms: 120,
                 on_event: fn ev ->
                   send(parent, {:mt_cb_ev, ev})
                   if ev.event == :turn_end and ev.turn == 1, do: Process.sleep(160)
                 end
               )

      mt_evs = drain_tagged(:mt_cb_ev)
      assert [%{turn: 1}] = Enum.filter(mt_evs, &(&1.event == :turn_start))

      assert [%{turn: 1, payload: %{status: :max_turns}}] =
               Enum.filter(mt_evs, &(&1.event == :turn_end))
    end
  end

  describe "OpenAI and xAI Responses streaming edge cases" do
    test "unsubscribed stream retries after tool_call_delta and emits [:alloy, :event] :text_delta telemetry" do
      parent = self()

      {attempts, flaky_plug} =
        retry_once_plug(
          oai_added_sse(0, oai_fn_item(%{"arguments" => ""})) <> oai_failed_sse(),
          oai_text_delta_sse("recovered") <> oai_text_completed_sse("recovered")
        )

      assert {:ok, %{text: "recovered"}} =
               Alloy.stream("hi", fn _ -> :ok end,
                 provider:
                   {OpenAI, api_key: "sk-oai", model: "gpt-5.4", req_options: [plug: flaky_plug]},
                 max_retries: 1,
                 retry_backoff_ms: 0
               )

      assert :atomics.get(attempts, 1) == 2

      # Both unsubscribed and provider-level :on_event runs still fire [:alloy, :event] :text_delta
      for provider_extra <- [[], [on_event: fn _ev -> :ok end]] do
        tel_id = "slice2-text-delta-#{inspect(make_ref())}"

        :telemetry.attach(
          tel_id,
          [:alloy, :event],
          fn _ev, _m, meta, _ ->
            if self() == parent and meta.event == :text_delta, do: send(parent, {:tel_td, meta})
          end,
          nil
        )

        try do
          plug = sse_plug(oai_text_delta_sse("hello") <> oai_text_completed_sse("hello"))

          assert {:ok, %{text: "hello"}} =
                   Alloy.stream("hi", fn _ -> :ok end,
                     provider:
                       {OpenAI,
                        [api_key: "sk-oai", model: "gpt-5.4", req_options: [plug: plug]] ++
                          provider_extra}
                   )

          assert [%{event: :text_delta, turn: 1}] = drain_tagged(:tel_td)
        after
          :telemetry.detach(tel_id)
        end
      end
    end

    test "overflow recovery does not retry after tool_call_delta is emitted to top-level or provider-level :on_event" do
      parent = self()

      overflow_sse =
        oai_added_sse(
          0,
          oai_fn_item(%{"id" => "fc_ov", "call_id" => "call_ov", "arguments" => ~s({"x":1})})
        ) <>
          oai_failed_sse(
            "context_length_exceeded",
            "Your input exceeds the context window of this model."
          )

      for mode <- [:top_level, :provider_level] do
        {reqs, plug} = retry_once_plug(overflow_sse, oai_completed_sse([]))

        {provider_opts, run_opts} =
          case mode do
            :top_level ->
              {[api_key: "sk-oai", model: "gpt-5.4", req_options: [plug: plug]],
               [on_event: &send(parent, {:ov_ev, &1})]}

            :provider_level ->
              {[
                 api_key: "sk-oai",
                 model: "gpt-5.4",
                 on_event: &send(parent, {:ov_ev, &1}),
                 req_options: [plug: plug]
               ], []}
          end

        assert {:error, %Alloy.Result{status: :error}} =
                 Alloy.stream(
                   "hi",
                   fn _ -> :ok end,
                   [
                     provider: {OpenAI, provider_opts},
                     max_retries: 0,
                     middleware: [ShrinkOverflowMiddleware]
                   ] ++ run_opts
                 )

        assert :atomics.get(reqs, 1) == 1

        ids =
          drain_tagged(:ov_ev)
          |> Enum.flat_map(fn
            %{event: :tool_call_delta, payload: %{id: id}} -> [id]
            {:tool_call_delta, %{id: id}} -> [id]
            _ -> []
          end)
          |> Enum.uniq()

        assert ids == ["call_ov"]
      end
    end

    test "malformed interim tool headers or invalid output_item.added args suppress deltas and preserve retries" do
      parent = self()

      # 1. Invalid header (negative index / non-string id & name), empty name with delta, or invalid added args
      malformed_first_streams = [
        oai_added_sse(-2, %{"id" => %{}, "type" => "function_call", "name" => []}) <>
          oai_failed_sse(),
        oai_added_sse(0, oai_fn_item(%{"id" => "fc_bad", "call_id" => "call_bad", "name" => ""})) <>
          oai_args_delta_sse(0, "fc_bad", ~s({"text":"hi"})) <> oai_failed_sse(),
        oai_added_sse(0, oai_fn_item(%{"arguments" => nil})) <> oai_failed_sse(),
        oai_added_sse(0, oai_fn_item(%{"arguments" => []})) <> oai_failed_sse(),
        oai_added_sse(0, oai_fn_item(%{"arguments" => 42})) <> oai_failed_sse()
      ]

      for first_sse <- malformed_first_streams do
        {attempts, plug} = retry_once_plug(first_sse, oai_text_completed_sse("clean"))

        assert {:ok, %{text: "clean"}} =
                 Alloy.stream("hi", fn _ -> :ok end,
                   provider:
                     {OpenAI, api_key: "sk-oai", model: "gpt-5.4", req_options: [plug: plug]},
                   max_retries: 1,
                   retry_backoff_ms: 0,
                   on_event: &send(parent, {:mal_ev, &1})
                 )

        assert :atomics.get(attempts, 1) == 2
        evs = drain_tagged(:mal_ev)
        refute Enum.any?(evs, &(&1.event == :tool_call_delta))
        assert Enum.any?(evs, &(&1.event == :turn_end and &1.payload.status == :completed))
      end

      # 2. Malformed interim header followed by valid response.completed succeeds cleanly
      quirky_plug =
        sse_plug(
          oai_added_sse(-1, %{"id" => %{}, "type" => "function_call", "name" => ""}) <>
            oai_args_delta_sse(-1, nil, "{}") <> oai_text_completed_sse("still valid")
        )

      for extra <- [[on_event: &send(parent, {:quirky_ev, &1})], []] do
        assert {:ok, %{text: "still valid"}} =
                 Alloy.stream(
                   "hi",
                   fn _ -> :ok end,
                   [
                     provider:
                       {OpenAI,
                        api_key: "sk-oai", model: "gpt-5.4", req_options: [plug: quirky_plug]}
                   ] ++
                     extra
                 )
      end

      refute Enum.any?(drain_tagged(:quirky_ev), &(&1.event == :tool_call_delta))
    end

    test "malformed whole-item output_item.done arguments suppress deltas and preserve retry and fallback" do
      parent = self()

      for bad_args <- ["{bad", nil, [], 42] do
        bad_item = oai_fn_item(%{"arguments" => bad_args})
        bad_sse = oai_done_sse(0, bad_item) <> oai_completed_sse([bad_item])
        {attempts, plug} = retry_once_plug(bad_sse, oai_text_completed_sse("recovered term"))

        assert {:ok, %{text: "recovered term"}} =
                 Alloy.stream("hi", fn _ -> :ok end,
                   provider:
                     {OpenAI, api_key: "sk-oai", model: "gpt-5.4", req_options: [plug: plug]},
                   max_retries: 1,
                   retry_backoff_ms: 0,
                   on_event: &send(parent, {:mal_term_ev, &1})
                 )

        assert :atomics.get(attempts, 1) == 2
        refute Enum.any?(drain_tagged(:mal_term_ev), &(&1.event == :tool_call_delta))
      end

      # Also verify fallback eligibility with max_retries: 0
      nil_item = oai_fn_item(%{"arguments" => nil})
      fb_plug = sse_plug(oai_done_sse(0, nil_item) <> oai_completed_sse([nil_item]))
      {:ok, fb_pid} = TestProvider.start_link([TestProvider.text_response("from fallback")])

      assert {:ok, %{text: "from fallback"}} =
               Alloy.stream("hi", fn _ -> :ok end,
                 provider:
                   {OpenAI, api_key: "sk-oai", model: "gpt-5.4", req_options: [plug: fb_plug]},
                 fallback_providers: [{TestProvider, agent_pid: fb_pid}],
                 max_retries: 0,
                 on_event: &send(parent, {:fb_bad_ev, &1})
               )

      refute Enum.any?(drain_tagged(:fb_bad_ev), &(&1.event == :tool_call_delta))
    end

    test "headerless and deferred-call_id streams correlate on final call_id and retry if failed before resolution" do
      parent = self()

      # Headerless delta followed by response.completed resolves call_id (never item_id)
      hl_item =
        oai_fn_item(%{"id" => "fc_1", "call_id" => "call_1", "arguments" => ~s({"text":"hello"})})

      hl_plug =
        sse_plug(
          oai_args_delta_sse(0, "fc_1", ~s({"text":"hello"})) <> oai_completed_sse([hl_item])
        )

      assert {:ok, %{messages: [msg]}} = oai_stream(hl_plug, parent, :hl_ev)

      assert [%{type: "tool_use", id: "call_1", name: "echo", input: %{"text" => "hello"}}] =
               msg.content

      hl_deltas = tool_deltas(:hl_ev)
      assert Enum.all?(hl_deltas, &(&1.id == "call_1" and &1.name == "echo"))
      assert Enum.any?(hl_deltas, &(&1.arguments_delta == ~s({"text":"hello"})))

      # output_item.added without call_id skips interim deltas and catches up on response.completed
      late_added = %{"id" => "fc_1", "type" => "function_call", "name" => "echo"}

      late_done =
        oai_fn_item(%{"id" => "fc_1", "call_id" => "call_1", "arguments" => ~s({"x":1})})

      late_plug =
        sse_plug(
          oai_added_sse(0, late_added) <>
            oai_args_delta_sse(0, nil, ~s({"x":)) <>
            oai_args_delta_sse(nil, "fc_1", "1}") <> oai_completed_sse([late_done])
        )

      assert {:ok, %{messages: [late_msg]}} = oai_stream(late_plug, parent, :late_ev)

      assert [%{type: "tool_use", id: "call_1", name: "echo", input: %{"x" => 1}}] =
               late_msg.content

      late_deltas = tool_deltas(:late_ev)
      assert Enum.all?(late_deltas, &(&1.id == "call_1" and &1.name == "echo"))
      assert Enum.map_join(late_deltas, & &1.arguments_delta) == ~s({"x":1})

      # Failure before call_id resolution does not flip chunks_emitted? and still retries
      {attempts, fail_plug} =
        retry_once_plug(
          oai_added_sse(0, late_added) <>
            oai_args_delta_sse(nil, "fc_1", ~s({"x":1})) <> oai_failed_sse(),
          oai_text_completed_sse("recovered late")
        )

      assert {:ok, %{text: "recovered late"}} =
               Alloy.stream("hi", fn _ -> :ok end,
                 provider:
                   {OpenAI, api_key: "sk-oai", model: "gpt-5.4", req_options: [plug: fail_plug]},
                 max_retries: 1,
                 retry_backoff_ms: 0,
                 on_event: &send(parent, {:late_fail_ev, &1})
               )

      assert :atomics.get(attempts, 1) == 2
      refute Enum.any?(drain_tagged(:late_fail_ev), &(&1.event == :tool_call_delta))
    end

    test "whole-item xAI calls, index-only deltas, map args, added prefixes, omitted item.id, and conflicting indices" do
      parent = self()

      # 1. Whole-item xAI function_call (zero argument delta events)
      xai_item =
        oai_fn_item(%{
          "id" => "fc_xai",
          "call_id" => "call_xai",
          "arguments" => ~s({"text":"whole"})
        })

      xai_plug = sse_plug(oai_done_sse(0, xai_item) <> oai_completed_sse([xai_item]))

      assert {:ok, %{messages: [xai_msg]}} =
               XAI.stream(
                 [Message.user("hi")],
                 [],
                 %{
                   api_key: "sk-xai",
                   model: "grok-3",
                   req_options: [plug: xai_plug],
                   on_event: &send(parent, {:xai_ev, &1})
                 },
                 fn _ -> :ok end
               )

      assert [%{type: "tool_use", id: "call_xai", name: "echo", input: %{"text" => "whole"}}] =
               xai_msg.content

      xai_deltas = tool_deltas(:xai_ev)
      assert Enum.all?(xai_deltas, &(&1.id == "call_xai" and &1.name == "echo"))
      assert Enum.map_join(xai_deltas, & &1.arguments_delta) == ~s({"text":"whole"})

      # 2. Index-only delta, map-typed args (with/without .done), added prefix (immediate/deferred call_id,
      #    with/without delta), and omitted item.id on .done all concatenate cleanly to {"x":1}
      item_x1 = oai_fn_item(%{"id" => "fc_1", "call_id" => "call_1", "arguments" => ~s({"x":1})})
      map_item = oai_fn_item(%{"id" => "fc_1", "call_id" => "call_1", "arguments" => %{"x" => 1}})

      dedup_streams = [
        # index-only delta after header
        oai_added_sse(0, Map.delete(item_x1, "arguments")) <>
          oai_args_delta_sse(0, nil, ~s({"x":1})) <>
          oai_done_sse(0, item_x1) <> oai_completed_sse([item_x1]),
        # map-typed args with and without output_item.done
        oai_done_sse(0, map_item) <> oai_completed_sse([map_item]),
        oai_completed_sse([map_item]),
        # added prefix + delta (immediate and deferred call_id)
        oai_added_sse(0, Map.put(item_x1, "arguments", ~s({"x":))) <>
          oai_args_delta_sse(0, "fc_1", "1}") <>
          oai_done_sse(0, item_x1) <> oai_completed_sse([item_x1]),
        oai_added_sse(0, item_x1 |> Map.put("arguments", ~s({"x":)) |> Map.delete("call_id")) <>
          oai_args_delta_sse(0, "fc_1", "1}") <>
          oai_done_sse(0, item_x1) <> oai_completed_sse([item_x1]),
        # added prefix directly to .done/.completed (immediate and deferred call_id)
        oai_added_sse(0, Map.put(item_x1, "arguments", ~s({"x":))) <>
          oai_done_sse(0, item_x1) <> oai_completed_sse([item_x1]),
        oai_added_sse(0, item_x1 |> Map.put("arguments", ~s({"x":)) |> Map.delete("call_id")) <>
          oai_done_sse(0, item_x1) <> oai_completed_sse([item_x1]),
        # omitted optional item.id on output_item.done re-supplied on response.completed
        oai_added_sse(0, Map.put(item_x1, "arguments", "")) <>
          oai_done_sse(0, Map.delete(item_x1, "id")) <> oai_completed_sse([item_x1])
      ]

      for sse <- dedup_streams do
        assert {:ok, %{messages: [msg]}} = oai_stream(sse_plug(sse), parent, :dedup_ev)
        assert [%{type: "tool_use", id: "call_1", name: "echo", input: %{"x" => 1}}] = msg.content
        deltas = tool_deltas(:dedup_ev)
        assert Enum.all?(deltas, &(&1.id == "call_1" and &1.name == "echo"))
        assert Enum.map_join(deltas, & &1.arguments_delta) == ~s({"x":1})
      end

      # 3. Contradictory item_id / output_index delta across two calls is suppressed
      c0 = oai_fn_item(%{"id" => "fc_0", "call_id" => "call_0", "arguments" => ~s({"ok":0})})
      c1 = oai_fn_item(%{"id" => "fc_1", "call_id" => "call_1", "arguments" => ~s({"ok":1})})

      conflict_plug =
        sse_plug(
          oai_added_sse(0, Map.put(c0, "arguments", "")) <>
            oai_added_sse(1, Map.put(c1, "arguments", "")) <>
            oai_args_delta_sse(1, "fc_0", ~s({"wrong":true})) <>
            oai_args_delta_sse(0, "fc_0", ~s({"ok":0})) <>
            oai_args_delta_sse(1, "fc_1", ~s({"ok":1})) <> oai_completed_sse([c0, c1])
        )

      assert {:ok, _} = oai_stream(conflict_plug, parent, :conflict_ev)
      deltas = tool_deltas(:conflict_ev)
      refute Enum.any?(deltas, &(&1.arguments_delta =~ "wrong"))
      assert deltas |> Enum.filter(&(&1.id == "call_0")) |> Enum.all?(&(&1.index == 0))
      assert deltas |> Enum.filter(&(&1.id == "call_1")) |> Enum.all?(&(&1.index == 1))
    end
  end

  describe "Anthropic, Gemini, and OpenAICompat streaming guards" do
    test "Anthropic empty tool_use id and negative index suppress deltas and preserve retries" do
      parent = self()

      ant_ok_sse =
        sse_event("message_start", %{
          "type" => "message_start",
          "message" => %{"id" => "m2", "role" => "assistant", "usage" => %{"input_tokens" => 1}}
        }) <>
          sse_event("content_block_start", %{
            "type" => "content_block_start",
            "index" => 0,
            "content_block" => %{"type" => "text", "text" => ""}
          }) <>
          sse_event("content_block_delta", %{
            "type" => "content_block_delta",
            "index" => 0,
            "delta" => %{"type" => "text_delta", "text" => "recovered"}
          }) <>
          sse_event("content_block_stop", %{"type" => "content_block_stop", "index" => 0}) <>
          sse_event("message_delta", %{
            "type" => "message_delta",
            "delta" => %{"stop_reason" => "end_turn"},
            "usage" => %{"output_tokens" => 1}
          }) <>
          sse_event("message_stop", %{"type" => "message_stop"})

      for {index, id} <- [{0, ""}, {-1, "toolu_neg"}] do
        bad_sse =
          sse_event("message_start", %{
            "type" => "message_start",
            "message" => %{"id" => "m1", "role" => "assistant", "usage" => %{"input_tokens" => 1}}
          }) <>
            sse_event("content_block_start", %{
              "type" => "content_block_start",
              "index" => index,
              "content_block" => %{
                "type" => "tool_use",
                "id" => id,
                "name" => "echo",
                "input" => %{}
              }
            }) <>
            sse_event("content_block_delta", %{
              "type" => "content_block_delta",
              "index" => index,
              "delta" => %{"type" => "input_json_delta", "partial_json" => ~s({"text":"x"})}
            }) <>
            sse_event("error", %{
              "type" => "error",
              "error" => %{"type" => "overloaded_error", "message" => "busy"}
            })

        {attempts, plug} = retry_once_plug(bad_sse, ant_ok_sse)

        assert {:ok, %{text: "recovered"}} =
                 Alloy.stream("hi", fn _ -> :ok end,
                   provider:
                     {Anthropic,
                      api_key: "sk-ant", model: "claude-sonnet-4-6", req_options: [plug: plug]},
                   max_retries: 1,
                   retry_backoff_ms: 0,
                   on_event: &send(parent, {:ant_ev, &1})
                 )

        assert :atomics.get(attempts, 1) == 2
        refute Enum.any?(drain_tagged(:ant_ev), &(&1.event == :tool_call_delta))
      end
    end

    test "Gemini string-key and atom-key thinking_config in extra_body prevent duplicate thinkingConfig" do
      parent = self()

      gem_capture = fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        send(parent, {:gem_body, Jason.decode!(raw)})

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Jason.encode!(%{
            "candidates" => [
              %{"content" => %{"parts" => [%{"text" => "ok"}]}, "finishReason" => "STOP"}
            ],
            "usageMetadata" => %{"promptTokenCount" => 1, "candidatesTokenCount" => 1}
          })
        )
      end

      for {extra_body, expected_budget} <- [
            {%{"generationConfig" => %{"thinking_config" => %{"thinkingBudget" => 512}}}, 512},
            {%{generationConfig: %{thinking_config: %{thinkingBudget: 256}}}, 256}
          ] do
        assert {:ok, _} =
                 Gemini.complete(
                   [Message.user("hi")],
                   [],
                   %{
                     api_key: "sk-gem",
                     model: "gemini-2.5-flash",
                     reasoning: :high,
                     extra_body: extra_body,
                     req_options: [plug: gem_capture]
                   }
                 )

        assert_received {:gem_body, %{"generationConfig" => gen_cfg}}
        refute Map.has_key?(gen_cfg, "thinkingConfig")
        assert gen_cfg["thinking_config"] == %{"thinkingBudget" => expected_budget}
      end
    end

    test "Gemini UNEXPECTED_TOOL_CALL and MISSING_THOUGHT_SIGNATURE suppress deltas and preserve retry and fallback" do
      parent = self()

      gem_err_sse = fn reason ->
        sse_data(%{
          "candidates" => [
            %{
              "content" => %{
                "role" => "model",
                "parts" => [%{"functionCall" => %{"name" => "echo", "args" => %{"x" => 1}}}]
              },
              "finishReason" => reason
            }
          ],
          "usageMetadata" => %{"promptTokenCount" => 1, "candidatesTokenCount" => 1}
        })
      end

      gem_ok_sse =
        sse_data(%{
          "candidates" => [
            %{
              "content" => %{"role" => "model", "parts" => [%{"text" => "gemini ok"}]},
              "finishReason" => "STOP"
            }
          ],
          "usageMetadata" => %{"promptTokenCount" => 1, "candidatesTokenCount" => 1}
        })

      {attempts, retry_plug} = retry_once_plug(gem_err_sse.("UNEXPECTED_TOOL_CALL"), gem_ok_sse)

      assert {:ok, %{text: "gemini ok"}} =
               Alloy.stream("hi", fn _ -> :ok end,
                 provider:
                   {Gemini,
                    api_key: "sk-gem", model: "gemini-3.8-flash", req_options: [plug: retry_plug]},
                 max_retries: 1,
                 retry_backoff_ms: 0,
                 on_event: &send(parent, {:gem_ev, &1})
               )

      assert :atomics.get(attempts, 1) == 2
      refute Enum.any?(drain_tagged(:gem_ev), &(&1.event == :tool_call_delta))

      for reason <- ["UNEXPECTED_TOOL_CALL", "MISSING_THOUGHT_SIGNATURE"] do
        {:ok, fb_pid} = TestProvider.start_link([TestProvider.text_response("gem fallback")])

        assert {:ok, %{text: "gem fallback"}} =
                 Alloy.stream("hi", fn _ -> :ok end,
                   provider:
                     {Gemini,
                      api_key: "sk-gem",
                      model: "gemini-3.8-flash",
                      req_options: [plug: sse_plug(gem_err_sse.(reason))]},
                   fallback_providers: [{TestProvider, agent_pid: fb_pid}],
                   max_retries: 0,
                   on_event: &send(parent, {:gem_fb_ev, &1})
                 )

        refute Enum.any?(drain_tagged(:gem_fb_ev), &(&1.event == :tool_call_delta))
      end
    end

    test "OpenAICompat malformed id and negative index suppress deltas and preserve retries" do
      parent = self()

      ok_sse =
        sse_data(%{
          "choices" => [
            %{"index" => 0, "delta" => %{"content" => "recovered"}, "finish_reason" => nil}
          ]
        }) <>
          sse_data(%{
            "choices" => [%{"index" => 0, "delta" => %{}, "finish_reason" => "stop"}],
            "usage" => %{"prompt_tokens" => 1, "completion_tokens" => 1}
          }) <>
          "data: [DONE]\n\n"

      for bad_tc <- [
            %{"index" => 0, "id" => %{}, "function" => %{"name" => "echo", "arguments" => ""}},
            %{
              "index" => -1,
              "id" => "call_neg",
              "function" => %{"name" => "echo", "arguments" => "{}"}
            }
          ] do
        bad_sse =
          sse_data(%{"choices" => [%{"index" => 0, "delta" => %{"tool_calls" => [bad_tc]}}]}) <>
            sse_data(%{"error" => %{"type" => "server_error", "message" => "transient"}})

        {attempts, plug} = retry_once_plug(bad_sse, ok_sse)

        assert {:ok, %{text: "recovered"}} =
                 Alloy.stream("hi", fn _ -> :ok end,
                   provider:
                     {OpenAICompat,
                      api_url: "https://compat.example/v1",
                      api_key: "sk-compat",
                      model: "qwen3",
                      req_options: [plug: plug]},
                   max_retries: 1,
                   retry_backoff_ms: 0,
                   on_event: &send(parent, {:compat_ev, &1})
                 )

        assert :atomics.get(attempts, 1) == 2
        refute Enum.any?(drain_tagged(:compat_ev), &(&1.event == :tool_call_delta))
      end
    end

    test "OpenAICompat preserves pre-header argument prefixes and rejects conflicting id or name on an existing index" do
      parent = self()

      tc_chunk = fn tc ->
        sse_data(%{"choices" => [%{"index" => 0, "delta" => %{"tool_calls" => [tc]}}]})
      end

      finish_sse =
        sse_data(%{"choices" => [%{"index" => 0, "finish_reason" => "tool_calls"}]}) <>
          "data: [DONE]\n\n"

      # 1. Pre-header argument prefix combines cleanly once id + name arrive
      prefix_sse =
        tc_chunk.(%{"index" => 0, "function" => %{"arguments" => ~s({"x":)}}) <>
          tc_chunk.(%{
            "index" => 0,
            "id" => "call_pref",
            "function" => %{"name" => "echo", "arguments" => "1}"}
          }) <>
          finish_sse

      assert {:ok, %{messages: [pref_msg]}} =
               compat_stream(sse_plug(prefix_sse), parent, :pref_ev)

      assert [%{type: "tool_use", id: "call_pref", name: "echo", input: %{"x" => 1}}] =
               pref_msg.content

      pref_deltas = tool_deltas(:pref_ev)
      assert Enum.all?(pref_deltas, &(&1.id == "call_pref" and &1.name == "echo"))
      assert Enum.map_join(pref_deltas, & &1.arguments_delta) == ~s({"x":1})

      # 2. Conflicting id or function name on an existing index fails with :protocol_error
      first_tc = %{
        "index" => 0,
        "id" => "call_a",
        "function" => %{"name" => "read", "arguments" => ~s({"x":)}
      }

      for conflicting <- [
            %{"index" => 0, "id" => "call_b", "function" => %{"arguments" => "1}"}},
            %{"index" => 0, "function" => %{"name" => "delete", "arguments" => "1}"}},
            %{
              "index" => 0,
              "id" => "call_b",
              "function" => %{"name" => "delete", "arguments" => "1}"}
            }
          ] do
        sse = tc_chunk.(first_tc) <> tc_chunk.(conflicting) <> finish_sse

        assert {:error, %Error{kind: :protocol_error}} =
                 compat_stream(sse_plug(sse), parent, :occ_ev)

        assert Enum.all?(tool_deltas(:occ_ev), &(&1.id == "call_a" and &1.name == "read"))
      end

      # 3. Repeated identical or null/empty metadata continues to succeed
      repeat_sse =
        tc_chunk.(first_tc) <>
          tc_chunk.(%{
            "index" => 0,
            "id" => "call_a",
            "function" => %{"name" => "read", "arguments" => "1"}
          }) <>
          tc_chunk.(%{
            "index" => 0,
            "id" => nil,
            "function" => %{"name" => "", "arguments" => "}"}
          }) <>
          finish_sse

      assert {:ok, %{messages: [rep_msg]}} = compat_stream(sse_plug(repeat_sse), parent, :ocr_ev)

      assert [%{type: "tool_use", id: "call_a", name: "read", input: %{"x" => 1}}] =
               rep_msg.content

      ocr_deltas = tool_deltas(:ocr_ev)
      assert Enum.all?(ocr_deltas, &(&1.id == "call_a" and &1.name == "read"))
      assert Jason.decode!(Enum.map_join(ocr_deltas, & &1.arguments_delta)) == %{"x" => 1}
    end
  end

  defp oai_fn_item(overrides) do
    Map.merge(
      %{"type" => "function_call", "id" => "fc_1", "call_id" => "call_1", "name" => "echo"},
      overrides
    )
  end

  defp oai_added_sse(index, item) do
    sse_event("response.output_item.added", %{
      "type" => "response.output_item.added",
      "output_index" => index,
      "item" => item
    })
  end

  defp oai_done_sse(index, item) do
    sse_event("response.output_item.done", %{
      "type" => "response.output_item.done",
      "output_index" => index,
      "item" => item
    })
  end

  defp oai_args_delta_sse(index, item_id, delta) do
    payload = %{"type" => "response.function_call_arguments.delta", "delta" => delta}
    payload = if is_nil(index), do: payload, else: Map.put(payload, "output_index", index)
    payload = if is_nil(item_id), do: payload, else: Map.put(payload, "item_id", item_id)
    sse_event("response.function_call_arguments.delta", payload)
  end

  defp oai_text_delta_sse(delta) do
    sse_event("response.output_text.delta", %{
      "type" => "response.output_text.delta",
      "delta" => delta
    })
  end

  defp oai_completed_sse(output) do
    sse_event("response.completed", %{
      "type" => "response.completed",
      "response" => %{
        "id" => "resp_test",
        "status" => "completed",
        "output" => output,
        "usage" => %{"input_tokens" => 1, "output_tokens" => 1}
      }
    })
  end

  defp oai_text_completed_sse(text) do
    oai_completed_sse([
      %{
        "type" => "message",
        "role" => "assistant",
        "content" => [%{"type" => "output_text", "text" => text}]
      }
    ])
  end

  defp oai_failed_sse(code \\ "server_error", message \\ "transient") do
    sse_event("response.failed", %{
      "type" => "response.failed",
      "response" => %{
        "status" => "failed",
        "error" => %{"code" => code, "message" => message}
      }
    })
  end

  defp retry_once_plug(first_sse, second_sse) do
    attempts = :atomics.new(1, signed: false)

    plug = fn conn ->
      sse = if :atomics.add_get(attempts, 1, 1) == 1, do: first_sse, else: second_sse

      conn
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_resp(200, sse)
    end

    {attempts, plug}
  end

  defp oai_stream(plug, parent, tag) do
    OpenAI.stream(
      [Message.user("hi")],
      [],
      %{
        api_key: "sk-oai",
        model: "gpt-5.4",
        req_options: [plug: plug],
        on_event: &send(parent, {tag, &1})
      },
      fn _ -> :ok end
    )
  end

  defp compat_stream(plug, parent, tag) do
    OpenAICompat.stream(
      [Message.user("hi")],
      [],
      %{
        api_url: "https://compat.example/v1",
        api_key: "sk-compat",
        model: "compat-model",
        req_options: [plug: plug],
        on_event: &send(parent, {tag, &1})
      },
      fn _ -> :ok end
    )
  end

  defp tool_deltas(tag) do
    drain_tagged(tag)
    |> Enum.filter(&match?({:tool_call_delta, _}, &1))
    |> Enum.map(fn {:tool_call_delta, p} -> p end)
  end

  defp drain_tagged(tag, acc \\ []) do
    receive do
      {^tag, val} -> drain_tagged(tag, [val | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp sse_plug(sse) do
    fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_resp(200, sse)
    end
  end

  defp sse_event(event, payload), do: "event: #{event}\ndata: #{Jason.encode!(payload)}\n\n"
  defp sse_data(payload), do: "data: #{Jason.encode!(payload)}\n\n"

  defp collect_events(acc \\ []) do
    receive do
      {:ev, ev} -> collect_events([ev | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp collect_pid_events(acc \\ []) do
    receive do
      {:ev, {pid, ev}} -> collect_pid_events([{pid, ev} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
