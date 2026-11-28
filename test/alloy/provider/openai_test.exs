defmodule Alloy.Provider.OpenAITest do
  use ExUnit.Case, async: true

  import Alloy.StreamTestHelpers

  alias Alloy.Agent.State
  alias Alloy.Message
  alias Alloy.Provider.Error
  alias Alloy.Provider.OpenAI
  alias Alloy.Provider.OpenAI.JSONPrefix
  alias Alloy.Provider.OpenAI.Stream, as: ResponsesStream

  defmodule SwitchToOpenAIMiddleware do
    @behaviour Alloy.Middleware

    @impl true
    def call(:before_completion, %{turn: 1} = state) do
      State.prepare(state, provider: state.config.context.next_provider)
    end

    def call(_hook, state), do: state
  end

  describe "complete/3 with text response" do
    test "returns normalized end_turn response" do
      config =
        config_with_response(%{
          status: 200,
          body:
            Jason.encode!(
              response_payload(
                [assistant_text_item("Hello!")],
                %{"input_tokens" => 10, "output_tokens" => 5, "total_tokens" => 15}
              )
            )
        })

      messages = [Message.user("Hi")]

      assert {:ok, result} = OpenAI.complete(messages, [], config)
      assert result.stop_reason == :end_turn
      assert [%Message{role: :assistant}] = result.messages
      assert Message.text(hd(result.messages)) == "Hello!"
      assert result.usage.input_tokens == 10
      assert result.usage.output_tokens == 5
      assert result.provider_state == %{response_id: "resp_test"}
    end
  end

  describe "complete/3 with tool calls response" do
    test "returns normalized tool_use response" do
      config =
        config_with_response(%{
          status: 200,
          body:
            Jason.encode!(
              response_payload(
                [
                  function_call_item(
                    "call_abc123",
                    "read",
                    Jason.encode!(%{"file_path" => "mix.exs"})
                  )
                ],
                %{"input_tokens" => 20, "output_tokens" => 15, "total_tokens" => 35}
              )
            )
        })

      messages = [Message.user("Read mix.exs")]
      tool_defs = [%{name: "read", description: "Read a file", input_schema: %{}}]

      assert {:ok, result} = OpenAI.complete(messages, tool_defs, config)
      assert result.stop_reason == :tool_use
      assert [%Message{role: :assistant, content: blocks}] = result.messages

      tool_call = Enum.find(blocks, &(&1.type == "tool_use"))
      assert tool_call.name == "read"
      assert tool_call.id == "call_abc123"
      assert tool_call.input == %{"file_path" => "mix.exs"}
    end

    test "serializes tools with Anthropic-only native_types as ordinary JSON Schema function tools" do
      memory_tool =
        Alloy.Tool.inline(
          name: "memory",
          description: "Read or update memory entries",
          input_schema: %{
            type: "object",
            properties: %{command: %{type: "string"}},
            required: ["command"]
          },
          native_types: %{anthropic: "memory_20250818"},
          execute: fn _, _ -> {:ok, "ok"} end
        )

      {tool_defs, _fns} = Alloy.Tool.Registry.build([memory_tool])
      config = config_that_captures_request()

      assert {:ok, _} = OpenAI.complete([Message.user("Remember this")], tool_defs, config)
      assert_received {:request_body, body}

      assert [
               %{
                 "type" => "function",
                 "name" => "memory",
                 "description" => "Read or update memory entries",
                 "parameters" => %{
                   "type" => "object",
                   "properties" => %{"command" => %{"type" => "string"}},
                   "required" => ["command"]
                 }
               }
             ] = Jason.decode!(body)["tools"]
    end

    test "handles text + tool calls in same response" do
      config =
        config_with_response(%{
          status: 200,
          body:
            Jason.encode!(
              response_payload(
                [
                  assistant_text_item("Let me read that file."),
                  function_call_item(
                    "call_def456",
                    "read",
                    Jason.encode!(%{"file_path" => "mix.exs"})
                  )
                ],
                %{"input_tokens" => 20, "output_tokens" => 15, "total_tokens" => 35}
              )
            )
        })

      assert {:ok, result} = OpenAI.complete([Message.user("Read")], [], config)
      assert result.stop_reason == :tool_use
      assert [%Message{role: :assistant, content: blocks}] = result.messages

      text_block = Enum.find(blocks, &(&1.type == "text"))
      assert text_block.text == "Let me read that file."

      tool_block = Enum.find(blocks, &(&1.type == "tool_use"))
      assert tool_block.name == "read"
    end

    test "round-trips reasoning items before their function calls in stateless mode" do
      reasoning = reasoning_item("rs_1", "encrypted-state")

      config =
        config_with_response(%{
          status: 200,
          body:
            Jason.encode!(
              response_payload([
                reasoning,
                function_call_item(
                  "call_reasoned",
                  "read",
                  Jason.encode!(%{"file_path" => "mix.exs"})
                )
              ])
            )
        })

      assert {:ok, result} = OpenAI.complete([Message.user("Read")], [], config)
      assert [%Message{role: :assistant, content: blocks} = assistant_message] = result.messages
      assert [%{type: "reasoning", raw: ^reasoning}, %{type: "tool_use"}] = blocks
      assert Message.text(assistant_message) == ""

      capture_config = config_that_captures_request()

      messages = [
        Message.user("Read"),
        assistant_message,
        Message.tool_results([
          Message.tool_result_block("call_reasoned", "file contents")
        ])
      ]

      OpenAI.complete(messages, [], capture_config)

      assert_received {:request_body, body}
      input = Jason.decode!(body)["input"]
      reasoning_index = Enum.find_index(input, &(&1["type"] == "reasoning"))
      function_index = Enum.find_index(input, &(&1["type"] == "function_call"))

      assert Enum.at(input, reasoning_index) == reasoning
      assert reasoning_index < function_index
    end
  end

  describe "complete/3 replaying output items" do
    test "assistant message phase is kept and re-sent" do
      commentary = Map.put(assistant_text_item("Checking the file."), "phase", "commentary")

      config =
        config_with_response(%{
          status: 200,
          body:
            Jason.encode!(
              response_payload([commentary, function_call_item("call_1", "read", "{}")])
            )
        })

      assert {:ok, %{messages: [assistant]}} = OpenAI.complete([Message.user("Hi")], [], config)
      assert [%{type: "text", phase: "commentary"}, %{type: "tool_use"}] = assistant.content

      messages = [
        Message.user("Hi"),
        assistant,
        Message.tool_results([Message.tool_result_block("call_1", "contents")]),
        Message.assistant_blocks([%{type: "text", text: "No phase"}])
      ]

      OpenAI.complete(messages, [], config_that_captures_request())

      assert_received {:request_body, body}
      replayed = Enum.filter(Jason.decode!(body)["input"], &(&1["role"] == "assistant"))

      assert [
               %{"content" => "Checking the file.", "phase" => "commentary"},
               %{"content" => "No phase"} = plain
             ] = replayed

      refute Map.has_key?(plain, "phase")
    end

    test "unknown output items are kept and replayed in place when stateless" do
      search = %{
        "id" => "ws_1",
        "type" => "web_search_call",
        "status" => "completed",
        "action" => %{"type" => "search", "query" => "alloy elixir"}
      }

      reasoning = reasoning_item("rs_1", "encrypted-state")

      config =
        config_with_response(%{
          status: 200,
          body:
            Jason.encode!(response_payload([reasoning, search, assistant_text_item("Found it.")]))
        })

      assert {:ok, %{messages: [assistant]}} = OpenAI.complete([Message.user("Hi")], [], config)

      assert [%{type: "reasoning"}, %{type: "output_item", raw: ^search}, %{type: "text"}] =
               assistant.content

      assert Message.text(assistant) == "Found it."
      assert Message.tool_calls(assistant) == []

      OpenAI.complete([Message.user("Hi"), assistant], [], config_that_captures_request())
      assert_received {:request_body, body}

      assert [_user, ^reasoning, ^search, %{"role" => "assistant", "content" => "Found it."}] =
               Jason.decode!(body)["input"]

      stored = Map.put(config_that_captures_request(), :store, true)
      OpenAI.complete([Message.user("Hi"), assistant], [], stored)
      assert_received {:request_body, body}

      assert [_user, %{"role" => "assistant", "content" => "Found it."}] =
               Jason.decode!(body)["input"]
    end
  end

  describe "complete/3 request formatting" do
    test "formats user messages correctly" do
      config = config_that_captures_request()

      messages = [
        Message.user("Hello"),
        Message.assistant("Hi there"),
        Message.user("How are you?")
      ]

      OpenAI.complete(messages, [], config)

      assert_received {:request_body, body}
      decoded = Jason.decode!(body)

      user_msgs = Enum.filter(decoded["input"], &(&1["role"] == "user"))
      assert length(user_msgs) == 2
    end

    test "includes system prompt as system input item" do
      config =
        config_that_captures_request()
        |> Map.put(:system_prompt, "You are helpful.")

      OpenAI.complete([Message.user("Hi")], [], config)

      assert_received {:request_body, body}
      decoded = Jason.decode!(body)

      system_msg = hd(decoded["input"])
      assert system_msg["role"] == "system"
      assert system_msg["content"] == "You are helpful."
    end

    test "includes tool definitions in Responses format" do
      config = config_that_captures_request()

      tool_defs = [
        %{
          name: "read",
          description: "Read a file",
          input_schema: %{
            type: "object",
            properties: %{file_path: %{type: "string"}},
            required: ["file_path"]
          }
        }
      ]

      OpenAI.complete([Message.user("Hi")], tool_defs, config)

      assert_received {:request_body, body}
      decoded = Jason.decode!(body)

      assert [tool] = decoded["tools"]
      assert tool["type"] == "function"
      assert tool["name"] == "read"
      assert tool["description"] == "Read a file"
      assert tool["parameters"]["type"] == "object"
    end

    test "includes strict true on strict function tools" do
      config = config_that_captures_request()

      tool_defs = [
        %{
          name: "search",
          description: "Search",
          strict: true,
          input_schema: %{
            type: "object",
            properties: %{query: %{type: "string"}},
            required: ["query"],
            additionalProperties: false
          }
        }
      ]

      OpenAI.complete([Message.user("Hi")], tool_defs, config)

      assert_received {:request_body, body}
      decoded = Jason.decode!(body)

      assert [tool] = decoded["tools"]
      assert tool["strict"] == true
    end

    test "omits Anthropic advanced-tool-use fields" do
      config = config_that_captures_request()

      tool_defs = [
        %{
          name: "search",
          description: "Search",
          input_schema: %{type: "object", properties: %{query: %{type: "string"}}},
          input_examples: [%{query: "release notes"}],
          defer_loading: true
        }
      ]

      OpenAI.complete([Message.user("Hi")], tool_defs, config)

      assert_received {:request_body, body}
      decoded = Jason.decode!(body)

      assert [tool] = decoded["tools"]
      refute Map.has_key?(tool, "input_examples")
      refute Map.has_key?(tool, "defer_loading")
    end

    test "formats tool flow as function_call + function_call_output input items" do
      config = config_that_captures_request()

      messages = [
        Message.user("Read mix.exs"),
        Message.assistant_blocks([
          %{type: "tool_use", id: "call_abc", name: "read", input: %{"file_path" => "mix.exs"}}
        ]),
        Message.tool_results([
          Message.tool_result_block("call_abc", "file contents here")
        ])
      ]

      OpenAI.complete(messages, [], config)

      assert_received {:request_body, body}
      decoded = Jason.decode!(body)

      function_call = Enum.find(decoded["input"], &(&1["type"] == "function_call"))
      assert function_call["call_id"] == "call_abc"
      assert function_call["name"] == "read"

      function_output = Enum.find(decoded["input"], &(&1["type"] == "function_call_output"))
      assert function_output["call_id"] == "call_abc"
      assert function_output["output"] == "file contents here"
    end

    test "uses custom api_url for Responses-compatible providers such as xAI" do
      config =
        config_that_captures_request()
        |> Map.put(:api_url, "https://api.x.ai")

      OpenAI.complete([Message.user("Hi")], [], config)

      assert_received {:request_info, %{host: "api.x.ai", request_path: "/v1/responses"}}
    end

    test "includes native Responses API controls in the request body" do
      config =
        config_that_captures_request()
        |> Map.put(:previous_response_id, "resp_prev")
        |> Map.put(:store, true)
        |> Map.put(:include, ["inline_citations"])
        |> Map.put(:tool_choice, "required")
        |> Map.put(:parallel_tool_calls, false)

      OpenAI.complete([Message.user("Hi")], [], config)

      assert_received {:request_body, body}
      decoded = Jason.decode!(body)

      assert decoded["previous_response_id"] == "resp_prev"
      assert decoded["store"] == true
      assert decoded["include"] == ["inline_citations"]
      assert decoded["tool_choice"] == "required"
      assert decoded["parallel_tool_calls"] == false
    end

    test "sends max_output_tokens only when :max_tokens is set" do
      # Reasoning tokens count against max_output_tokens, so a default
      # would truncate reasoning models before they write any text.
      config = Map.delete(config_that_captures_request(), :max_tokens)
      OpenAI.complete([Message.user("Hi")], [], config)
      assert_received {:request_body, body}
      refute Map.has_key?(Jason.decode!(body), "max_output_tokens")

      OpenAI.complete([Message.user("Hi")], [], Map.put(config, :max_tokens, 2048))
      assert_received {:request_body, body}
      assert Jason.decode!(body)["max_output_tokens"] == 2048
    end

    test "stateless requests include encrypted reasoning content" do
      config = config_that_captures_request()

      OpenAI.complete([Message.user("Hi")], [], config)

      assert_received {:request_body, body}
      decoded = Jason.decode!(body)

      assert decoded["include"] == ["reasoning.encrypted_content"]
    end

    test "previous_response_id requests do not include encrypted reasoning content" do
      config =
        config_that_captures_request()
        |> Map.put(:previous_response_id, "resp_prev")

      OpenAI.complete([Message.user("Hi")], [], config)

      assert_received {:request_body, body}
      decoded = Jason.decode!(body)

      assert decoded["previous_response_id"] == "resp_prev"
      refute Map.has_key?(decoded, "include")
    end

    test "stateless reasoning include merges with caller include values" do
      config =
        config_that_captures_request()
        |> Map.put(:include, ["inline_citations"])

      OpenAI.complete([Message.user("Hi")], [], config)

      assert_received {:request_body, body}
      decoded = Jason.decode!(body)

      assert decoded["include"] == ["inline_citations", "reasoning.encrypted_content"]
    end

    test "store true does not add encrypted reasoning include or echo raw reasoning blocks" do
      reasoning = reasoning_item("rs_store", "encrypted-state")

      config =
        config_that_captures_request()
        |> Map.put(:store, true)

      messages = [
        Message.assistant_blocks([
          %{type: "reasoning", raw: reasoning},
          %{type: "tool_use", id: "call_1", name: "read", input: %{}}
        ])
      ]

      OpenAI.complete(messages, [], config)

      assert_received {:request_body, body}
      decoded = Jason.decode!(body)

      refute Map.has_key?(decoded, "include")
      refute Enum.any?(decoded["input"], &(&1["type"] == "reasoning"))
      assert Enum.any?(decoded["input"], &(&1["type"] == "function_call"))
    end

    test "provider_state response_id does not chain the request" do
      reasoning = reasoning_item("rs_prev", "encrypted-state")

      config =
        config_that_captures_request()
        |> Map.put(:provider_state, %{response_id: "resp_prev"})

      messages = [
        Message.user("Read"),
        Message.assistant_blocks([
          %{type: "reasoning", raw: reasoning},
          %{type: "tool_use", id: "call_1", name: "read", input: %{}}
        ]),
        Message.tool_results([Message.tool_result_block("call_1", "contents")])
      ]

      OpenAI.complete(messages, [], config)

      assert_received {:request_body, body}
      decoded = Jason.decode!(body)

      refute Map.has_key?(decoded, "previous_response_id")
      assert decoded["include"] == ["reasoning.encrypted_content"]
      assert reasoning in decoded["input"]
    end

    test "explicit previous_response_id is sent even when provider_state has another id" do
      config =
        config_that_captures_request()
        |> Map.put(:provider_state, %{response_id: "resp_prev"})
        |> Map.put(:previous_response_id, "resp_explicit")

      OpenAI.complete([Message.user("Hi")], [], config)

      assert_received {:request_body, body}
      decoded = Jason.decode!(body)

      assert decoded["previous_response_id"] == "resp_explicit"
    end

    test "includes provider-native built-in search tools" do
      config =
        config_that_captures_request()
        |> Map.put(:web_search, %{allowed_domains: ["docs.x.ai"]})
        |> Map.put(:x_search, %{max_search_results: 5})

      OpenAI.complete([Message.user("Hi")], [], config)

      assert_received {:request_body, body}
      decoded = Jason.decode!(body)

      assert [
               %{
                 "type" => "web_search",
                 "allowed_domains" => ["docs.x.ai"]
               },
               %{
                 "type" => "x_search",
                 "max_search_results" => 5
               }
             ] = decoded["tools"]
    end

    test "appends raw built_in_tools after custom function tools" do
      config =
        config_that_captures_request()
        |> Map.put(:built_in_tools, [%{type: "web_search_preview"}])

      tool_defs = [
        %{
          name: "read",
          description: "Read a file",
          input_schema: %{type: "object", properties: %{}}
        }
      ]

      OpenAI.complete([Message.user("Hi")], tool_defs, config)

      assert_received {:request_body, body}
      decoded = Jason.decode!(body)

      assert [
               %{"type" => "function", "name" => "read"},
               %{"type" => "web_search_preview"}
             ] = decoded["tools"]
    end
  end

  describe "complete/3 extra_body merge" do
    test "extra_body params appear in the request body" do
      config =
        config_that_captures_request()
        |> Map.put(:extra_body, %{
          "reasoning" => %{"effort" => "high"},
          "temperature" => 0.7
        })

      OpenAI.complete([Message.user("Hi")], [], config)

      assert_received {:request_body, body}
      decoded = Jason.decode!(body)

      assert decoded["reasoning"] == %{"effort" => "high"}
      assert decoded["temperature"] == 0.7
    end

    test "extra_body merges last and can override default fields" do
      config =
        config_that_captures_request()
        |> Map.put(:extra_body, %{"max_output_tokens" => 8192})

      OpenAI.complete([Message.user("Hi")], [], config)

      assert_received {:request_body, body}
      assert Jason.decode!(body)["max_output_tokens"] == 8192
    end

    test "atom keys in extra_body are stringified before the merge" do
      config =
        config_that_captures_request()
        |> Map.put(:extra_body, %{max_output_tokens: 8192})

      OpenAI.complete([Message.user("Hi")], [], config)

      assert_received {:request_body, body}
      assert Jason.decode!(body)["max_output_tokens"] == 8192
    end

    test "no extra_body leaves the request unchanged" do
      config = config_that_captures_request()

      OpenAI.complete([Message.user("Hi")], [], config)

      assert_received {:request_body, body}
      refute Map.has_key?(Jason.decode!(body), "temperature")
    end
  end

  describe "complete/3 multimodal formatting" do
    test "image block in user message formats to input_image data URL" do
      config = config_that_captures_request()

      messages = [
        %Alloy.Message{
          role: :user,
          content: [
            %{type: "text", text: "What is in this image?"},
            Message.image("image/jpeg", "base64img==")
          ]
        }
      ]

      OpenAI.complete(messages, [], config)

      assert_received {:request_body, body}
      decoded = Jason.decode!(body)

      user_msg = Enum.find(decoded["input"], &(&1["role"] == "user"))
      assert is_list(user_msg["content"])

      img_block = Enum.find(user_msg["content"], &(&1["type"] == "input_image"))
      assert img_block != nil
      assert img_block["image_url"] == "data:image/jpeg;base64,base64img=="
    end

    test "audio block falls back to input_text notice" do
      config = config_that_captures_request()

      messages = [
        %Alloy.Message{
          role: :user,
          content: [Message.audio("audio/mp3", "base64audio==")]
        }
      ]

      OpenAI.complete(messages, [], config)

      assert_received {:request_body, body}
      decoded = Jason.decode!(body)

      user_msg = Enum.find(decoded["input"], &(&1["role"] == "user"))
      [audio_block] = user_msg["content"]
      assert audio_block["type"] == "input_text"
      assert String.contains?(audio_block["text"], "Unsupported")
    end

    test "video block in user message formats to input_text notice instead of being dropped" do
      config = config_that_captures_request()

      messages = [
        %Alloy.Message{
          role: :user,
          content: [Message.video("video/mp4", "base64video==")]
        }
      ]

      OpenAI.complete(messages, [], config)

      assert_received {:request_body, body}
      decoded = Jason.decode!(body)

      user_msg = Enum.find(decoded["input"], &(&1["role"] == "user"))
      assert is_list(user_msg["content"])
      [block] = user_msg["content"]
      assert block["type"] == "input_text"
      assert String.contains?(block["text"], "Unsupported")
    end

    test "document block in user message formats to input_text notice instead of being dropped" do
      config = config_that_captures_request()

      messages = [
        %Alloy.Message{
          role: :user,
          content: [Message.document("application/pdf", "gs://bucket/file.pdf")]
        }
      ]

      OpenAI.complete(messages, [], config)

      assert_received {:request_body, body}
      decoded = Jason.decode!(body)

      user_msg = Enum.find(decoded["input"], &(&1["role"] == "user"))
      assert is_list(user_msg["content"])
      [block] = user_msg["content"]
      assert block["type"] == "input_text"
      assert String.contains?(block["text"], "Unsupported")
    end
  end

  describe "complete/3 with malformed tool call arguments" do
    test "returns error instead of crashing on invalid JSON arguments" do
      config =
        config_with_response(%{
          status: 200,
          body:
            Jason.encode!(
              response_payload([
                function_call_item("call_bad", "read", "{invalid json")
              ])
            )
        })

      assert {:error, %Alloy.Provider.Error{kind: :malformed_reply} = reason} =
               OpenAI.complete([Message.user("Hi")], [], config)

      assert Exception.message(reason) =~ "Invalid JSON"
    end
  end

  describe "complete/3 usage" do
    test "reports cache reads and writes apart from uncached input, like Anthropic" do
      usage = %{
        "input_tokens" => 100,
        "input_tokens_details" => %{"cached_tokens" => 60, "cache_write_tokens" => 10},
        "output_tokens" => 5
      }

      config =
        config_with_response(%{
          status: 200,
          body: Jason.encode!(response_payload([assistant_text_item("Hi")], usage))
        })

      assert {:ok, %{usage: result_usage}} = OpenAI.complete([Message.user("Hi")], [], config)

      assert result_usage == %{
               input_tokens: 30,
               output_tokens: 5,
               cache_read_input_tokens: 60,
               cache_creation_input_tokens: 10
             }
    end
  end

  describe "complete/3 with missing usage field" do
    test "returns zero counts when usage is absent from response" do
      config =
        config_with_response(%{
          status: 200,
          body: Jason.encode!(response_payload([assistant_text_item("Hello!")]))
        })

      assert {:ok, result} = OpenAI.complete([Message.user("Hi")], [], config)
      assert result.stop_reason == :end_turn
      assert result.usage.input_tokens == 0
      assert result.usage.output_tokens == 0
    end
  end

  describe "complete/3 edge-case preservation" do
    test "returns :unknown error for pre-decoded non-map HTTP 200 JSON bodies" do
      for raw_json <- ["[]", "123", "true", "null"] do
        plug = fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, raw_json)
        end

        config = %{
          api_key: "sk-test-key",
          model: "gpt-5.2",
          req_options: [plug: plug, retry: false, decode_body: true]
        }

        assert {:error, %Alloy.Provider.Error{kind: :unknown, message: message}} =
                 OpenAI.complete([Message.user("Hi")], [], config)

        assert message =~ "Unexpected OpenAI response payload"
      end
    end

    test "omits empty-list request options and stop_details" do
      config =
        config_that_captures_request()
        |> Map.merge(%{
          max_tokens: [],
          previous_response_id: [],
          store: [],
          parallel_tool_calls: []
        })

      assert {:ok, _} = OpenAI.complete([Message.user("Hi")], [], config)
      assert_received {:request_body, raw_body}
      decoded = Jason.decode!(raw_body)

      refute Map.has_key?(decoded, "max_output_tokens")
      refute Map.has_key?(decoded, "previous_response_id")
      refute Map.has_key?(decoded, "store")
      refute Map.has_key?(decoded, "parallel_tool_calls")

      resp_config =
        config_with_response(%{
          status: 200,
          body:
            Jason.encode!(%{
              "id" => "resp_inc",
              "status" => "incomplete",
              "incomplete_details" => [],
              "output" => [assistant_text_item("partial")],
              "usage" => %{"input_tokens" => 1, "output_tokens" => 1}
            })
        })

      assert {:ok, %{response_metadata: metadata}} =
               OpenAI.complete([Message.user("Hi")], [], resp_config)

      refute Map.has_key?(metadata, :stop_details)
    end

    test "retains map-valued arguments on truncated Responses function calls" do
      config =
        config_with_response(%{
          status: 200,
          body:
            Jason.encode!(%{
              "id" => "resp_trunc",
              "status" => "incomplete",
              "incomplete_details" => %{"reason" => "max_output_tokens"},
              "output" => [
                %{
                  "type" => "function_call",
                  "call_id" => "call_1",
                  "name" => "search",
                  "arguments" => %{"q" => "kept"}
                }
              ],
              "usage" => %{"input_tokens" => 1, "output_tokens" => 1}
            })
        })

      assert {:ok,
              %{
                stop_reason: :max_tokens,
                messages: [
                  %Message{
                    content: [%{type: "tool_use", id: "call_1", name: "search", input: input}]
                  }
                ]
              }} = OpenAI.complete([Message.user("Hi")], [], config)

      assert input == %{"q" => "kept"}
    end

    test "accepts pre-decoded struct-valued arguments in normal and truncated Responses calls" do
      defmodule StructArgsAdapter do
        def run(req) do
          [status] = Req.Request.get_header(req, "x-test-status")

          body = %{
            "id" => "resp_struct",
            "status" => status,
            "output" => [
              %{
                "type" => "function_call",
                "call_id" => "call_uri",
                "name" => "fetch",
                "arguments" => URI.parse("https://example.com")
              }
            ],
            "usage" => %{"input_tokens" => 1, "output_tokens" => 1}
          }

          {req, Req.Response.new(status: 200, body: body)}
        end
      end

      uri = URI.parse("https://example.com")

      for {status, expected_stop} <- [{"completed", :tool_use}, {"incomplete", :max_tokens}] do
        config = %{
          api_key: "sk-test-key",
          model: "gpt-5.2",
          extra_headers: [{"x-test-status", status}],
          req_options: [adapter: StructArgsAdapter, retry: false]
        }

        assert {:ok,
                %{
                  stop_reason: ^expected_stop,
                  messages: [
                    %Message{
                      content: [%{type: "tool_use", id: "call_uri", name: "fetch", input: ^uri}]
                    }
                  ]
                }} = OpenAI.complete([Message.user("Hi")], [], config)
      end
    end
  end

  describe "complete/3 response metadata" do
    test "captures citations and output text annotations" do
      config =
        config_with_response(%{
          status: 200,
          body:
            Jason.encode!(%{
              "id" => "resp_test",
              "object" => "response",
              "status" => "completed",
              "citations" => [
                %{
                  "type" => "url_citation",
                  "url" => "https://docs.x.ai/overview",
                  "title" => "Overview"
                }
              ],
              "output" => [
                %{
                  "id" => "msg_test",
                  "type" => "message",
                  "role" => "assistant",
                  "content" => [
                    %{
                      "type" => "output_text",
                      "text" => "xAI says hi [1]",
                      "annotations" => [
                        %{
                          "type" => "url_citation",
                          "url" => "https://docs.x.ai/overview",
                          "title" => "Overview",
                          "start_index" => 12,
                          "end_index" => 15
                        }
                      ]
                    }
                  ]
                }
              ],
              "usage" => %{"input_tokens" => 10, "output_tokens" => 5}
            })
        })

      assert {:ok, result} = OpenAI.complete([Message.user("Hi")], [], config)

      assert result.response_metadata == %{
               citations: [
                 %{
                   "type" => "url_citation",
                   "url" => "https://docs.x.ai/overview",
                   "title" => "Overview"
                 }
               ]
             }

      [%Message{content: [%{type: "text", text: "xAI says hi [1]", annotations: annotations}]}] =
        result.messages

      assert annotations == [
               %{
                 "type" => "url_citation",
                 "url" => "https://docs.x.ai/overview",
                 "title" => "Overview",
                 "start_index" => 12,
                 "end_index" => 15
               }
             ]
    end
  end

  describe "complete/3 response status" do
    test "a failed response is an error classified by its code" do
      body =
        [assistant_text_item("partial")]
        |> response_payload()
        |> Map.merge(%{
          "status" => "failed",
          "error" => %{"code" => "server_error", "message" => "The model failed."}
        })

      config = config_with_response(%{status: 200, body: Jason.encode!(body)})

      assert {:error, %Error{kind: :server_error, code: "server_error"} = error} =
               OpenAI.complete([Message.user("Hi")], [], config)

      assert Exception.message(error) == "The model failed."
    end

    test "max_output_tokens truncation maps to :max_tokens and keeps the output" do
      body =
        [
          assistant_text_item("Let me check."),
          function_call_item("call_1", "read", ~s({"file_path":"mix.exs"}))
        ]
        |> response_payload(%{"input_tokens" => 10, "output_tokens" => 64})
        |> incomplete("max_output_tokens")

      config = config_with_response(%{status: 200, body: Jason.encode!(body)})

      assert {:ok, result} = OpenAI.complete([Message.user("Hi")], [], config)
      assert result.stop_reason == :max_tokens
      assert result.provider_state == %{response_id: "resp_test"}
      assert [%{type: "text"}, %{type: "tool_use", id: "call_1"}] = hd(result.messages).content
    end

    test "content_filter maps to :refusal with the details" do
      body = [assistant_text_item("I can")] |> response_payload() |> incomplete("content_filter")
      config = config_with_response(%{status: 200, body: Jason.encode!(body)})

      assert {:ok, result} = OpenAI.complete([Message.user("Hi")], [], config)
      assert result.stop_reason == :refusal
      assert result.response_metadata.stop_details == %{"reason" => "content_filter"}
    end
  end

  describe "complete/3 error handling" do
    test "returns error on HTTP failure" do
      config = config_with_response(%{status: 500, body: "Internal Server Error"})

      assert {:error, _reason} = OpenAI.complete([Message.user("Hi")], [], config)
    end

    test "returns error on API error response" do
      config =
        config_with_response(%{
          status: 400,
          body:
            Jason.encode!(%{
              "error" => %{
                "type" => "invalid_request_error",
                "message" => "Invalid model specified"
              }
            })
        })

      assert {:error, %Error{kind: :invalid_request} = reason} =
               OpenAI.complete([Message.user("Hi")], [], config)

      assert Exception.message(reason) =~ "invalid_request_error"
    end

    test "returns error on rate limit" do
      config =
        config_with_response(%{
          status: 429,
          body:
            Jason.encode!(%{
              "error" => %{
                "type" => "rate_limit_error",
                "message" => "Rate limit exceeded"
              }
            })
        })

      assert {:error, %Error{kind: :rate_limited} = reason} =
               OpenAI.complete([Message.user("Hi")], [], config)

      assert Exception.message(reason) =~ "rate_limit"
    end
  end

  describe "in the agent loop" do
    test "a tool loop resends the history statelessly instead of chaining" do
      parent = self()

      plug = fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(body)
        send(parent, {:request, request})

        output =
          if Enum.any?(request["input"], &(&1["type"] == "function_call_output")) do
            [assistant_text_item("done")]
          else
            [
              reasoning_item("rs_1", "encrypted-state"),
              function_call_item("call_1", "echo", ~s({"text":"hi"}))
            ]
          end

        Plug.Conn.send_resp(conn, 200, Jason.encode!(response_payload(output)))
      end

      assert {:ok, result} =
               Alloy.run("Echo hi",
                 provider:
                   {OpenAI, api_key: "sk-test", model: "gpt-5.4", req_options: [plug: plug]},
                 tools: [Alloy.Test.EchoTool]
               )

      assert result.text == "done"
      assert result.metadata.provider_state == %{response_id: "resp_test"}

      assert_received {:request, _first}
      assert_received {:request, second}

      refute Map.has_key?(second, "previous_response_id")
      assert second["include"] == ["reasoning.encrypted_content"]
      assert [%{"role" => "user"}, %{"type" => "reasoning"} | _] = second["input"]
    end
  end

  # ── stream/4 ──────────────────────────────────────────────────────────

  describe "stream/4" do
    test "emits text chunks and returns correct response" do
      config =
        config_with_sse_stream([
          sse_response_output_text_delta("Hello"),
          sse_response_output_text_delta(" world"),
          sse_response_completed(
            [assistant_text_item("Hello world")],
            %{"input_tokens" => 10, "output_tokens" => 5}
          ),
          "data: [DONE]\n\n"
        ])

      test_pid = self()
      on_chunk = fn chunk -> send(test_pid, {:chunk, chunk}) end

      assert {:ok, result} = OpenAI.stream([Message.user("Hi")], [], config, on_chunk)
      assert result.stop_reason == :end_turn
      assert [%Message{role: :assistant}] = result.messages
      assert Message.text(hd(result.messages)) == "Hello world"
      assert result.usage.input_tokens == 10
      assert result.usage.output_tokens == 5

      assert_received {:chunk, "Hello"}
      assert_received {:chunk, " world"}
    end

    test "accumulates tool calls without emitting chunks" do
      config =
        config_with_sse_stream([
          sse_response_completed([
            function_call_item("call_1", "read", Jason.encode!(%{"file_path" => "mix.exs"}))
          ]),
          "data: [DONE]\n\n"
        ])

      chunks =
        collect_chunks(fn on_chunk ->
          OpenAI.stream([Message.user("Read mix.exs")], [], config, on_chunk)
        end)

      assert chunks == []
    end

    test "returns parsed error when stream response is non-200" do
      error_body =
        Jason.encode!(%{
          "error" => %{
            "type" => "invalid_request_error",
            "message" => "Unsupported parameter: 'max_output_tokens'"
          }
        })

      config = config_with_sse_error_stream(400, error_body)

      assert {:error, reason} =
               OpenAI.stream([Message.user("Hi")], [], config, fn _ -> :ok end)

      assert Exception.message(reason) =~ "invalid_request_error"
      assert Exception.message(reason) =~ "max_output_tokens"
    end

    test "response.failed is an error classified by its code" do
      failed =
        [] |> response_payload() |> Map.merge(%{"status" => "failed", "error" => server_error()})

      config =
        config_with_sse_stream([
          sse_response_output_text_delta("Hel"),
          sse_response_event("response.failed", %{
            "type" => "response.failed",
            "response" => failed
          })
        ])

      assert {:error, %Error{kind: :server_error} = error} =
               OpenAI.stream([Message.user("Hi")], [], config, fn _ -> :ok end)

      assert Exception.message(error) == "The model failed to generate a response."
    end

    test "an error event is an error classified by its code" do
      config =
        config_with_sse_stream([
          sse_response_output_text_delta("Hel"),
          sse_response_event("error", %{
            "type" => "error",
            "code" => "rate_limit_exceeded",
            "message" => "Slow down",
            "param" => nil,
            "sequence_number" => 2
          })
        ])

      assert {:error, %Error{kind: :rate_limited, code: "rate_limit_exceeded"}} =
               OpenAI.stream([Message.user("Hi")], [], config, fn _ -> :ok end)
    end

    test "an error event with nested details is read too" do
      config =
        config_with_sse_stream([
          sse_response_event("error", %{"type" => "error", "error" => server_error()})
        ])

      assert {:error, %Error{kind: :server_error}} =
               OpenAI.stream([Message.user("Hi")], [], config, fn _ -> :ok end)
    end

    test "response.incomplete keeps the output and maps the reason" do
      truncated =
        [
          assistant_text_item("Let me read it."),
          function_call_item("call_1", "read", ~s({"file_path":"mix.exs"}))
        ]
        |> response_payload(%{"input_tokens" => 10, "output_tokens" => 64})
        |> incomplete("max_output_tokens")

      config =
        config_with_sse_stream([
          sse_response_output_text_delta("Let me read it."),
          sse_response_event("response.incomplete", %{
            "type" => "response.incomplete",
            "response" => truncated
          })
        ])

      assert {:ok, result} = OpenAI.stream([Message.user("Hi")], [], config, fn _ -> :ok end)
      assert result.stop_reason == :max_tokens
      assert result.provider_state == %{response_id: "resp_test"}
      assert result.usage.output_tokens == 64
      assert Enum.any?(hd(result.messages).content, &(&1.type == "tool_use"))
    end

    test "a stream that ends before a terminal event is an error, not partial success" do
      config = config_with_sse_stream([sse_response_output_text_delta("Hel")])

      assert {:error, %Error{kind: :network} = error} =
               OpenAI.stream([Message.user("Hi")], [], config, fn _ -> :ok end)

      assert Exception.message(error) =~ "ended before"
    end

    test "returns raw body when stream error response is not JSON" do
      config = config_with_sse_error_stream(503, "Service Unavailable")

      assert {:error, reason} =
               OpenAI.stream([Message.user("Hi")], [], config, fn _ -> :ok end)

      assert %Error{kind: :server_error} = reason
      assert Exception.message(reason) == "HTTP 503: Service Unavailable"
    end

    test "request body includes stream: true" do
      config =
        config_with_sse_stream_capturing_request([
          sse_response_output_text_delta("ok"),
          sse_response_completed([assistant_text_item("ok")]),
          "data: [DONE]\n\n"
        ])

      OpenAI.stream([Message.user("Hi")], [], config, fn _ -> :ok end)

      assert_received {:request_body, body}
      decoded = Jason.decode!(body)
      assert decoded["stream"] == true
      assert is_list(decoded["input"])
    end

    test "rejects non-object tool arguments and non-map SSE payloads with :malformed_reply" do
      for bad_args <- ["null", "false", "[]"] do
        body = [function_call_item("call_1", "read", bad_args)] |> response_payload()
        config = config_with_response(%{status: 200, body: Jason.encode!(body)})

        assert {:error, %Error{kind: :malformed_reply}} =
                 OpenAI.complete([Message.user("Hi")], [], config)
      end

      for {bad_sse, expected_kind} <- [
            {"data: null\n\n", :protocol_error},
            {"data: 123\n\n", :protocol_error},
            {"data: {broken\n\n", :malformed_reply}
          ] do
        config =
          config_with_sse_stream([
            bad_sse,
            sse_response_completed([assistant_text_item("ok")]),
            "data: [DONE]\n\n"
          ])

        assert {:error, %Error{kind: ^expected_kind}} =
                 OpenAI.stream([Message.user("Hi")], [], config, fn _ -> :ok end)
      end

      # In-band API error after a malformed chunk takes precedence, and text deltas are suppressed.
      test_pid = self()

      config =
        config_with_sse_stream([
          "data: {broken\n\n",
          sse_response_output_text_delta("stale text"),
          sse_response_event("error", %{
            "type" => "error",
            "code" => "rate_limit_exceeded",
            "message" => "Slow down"
          })
        ])

      assert {:error, %Error{kind: :rate_limited, code: "rate_limit_exceeded"}} =
               OpenAI.stream([Message.user("Hi")], [], config, fn chunk ->
                 send(test_pid, {:chunk, chunk})
               end)

      refute_received {:chunk, _}
    end

    test "rejects function_call items missing non-empty id or name with :protocol_error" do
      for bad_item <- [
            %{"type" => "function_call", "name" => "read", "arguments" => "{}"},
            %{"type" => "function_call", "call_id" => "", "name" => "read", "arguments" => "{}"},
            %{"type" => "function_call", "call_id" => "call_1", "arguments" => "{}"},
            %{"type" => "function_call", "call_id" => "call_1", "name" => "", "arguments" => "{}"}
          ] do
        body = response_payload([bad_item])
        config = config_with_response(%{status: 200, body: Jason.encode!(body)})

        assert {:error, %Error{kind: :protocol_error}} =
                 OpenAI.complete([Message.user("Hi")], [], config)
      end
    end

    test "incomplete max_output_tokens truncations abandon cleanly without retrying, and content_filter drops partial calls" do
      test_pid = self()

      tool =
        Alloy.Tool.inline(
          name: "read",
          description: "read",
          input_schema: %{type: "object"},
          execute: fn _, _ ->
            send(test_pid, :openai_truncated_tool_ran)
            {:ok, "nope"}
          end
        )

      incomplete_body = %{
        "id" => "resp_trunc",
        "object" => "response",
        "status" => "incomplete",
        "incomplete_details" => %{"reason" => "max_output_tokens"},
        "output" => [
          %{"type" => "function_call", "arguments" => "{\"file_path\":\"cut_off"}
        ],
        "usage" => %{"input_tokens" => 10, "output_tokens" => 5}
      }

      Req.Test.stub(:openai_incomplete_truncated_tool, fn conn ->
        send(test_pid, :openai_incomplete_hit)
        Req.Test.json(conn, incomplete_body)
      end)

      assert {:error, result} =
               Alloy.run("read it",
                 provider:
                   {OpenAI,
                    api_key: "sk-test",
                    model: "gpt-5.4",
                    req_options: [plug: {Req.Test, :openai_incomplete_truncated_tool}]},
                 tools: [tool],
                 max_retries: 2,
                 retry_backoff_ms: 0
               )

      assert result.status == :error
      assert result.error =~ "max_tokens"
      assert_received :openai_incomplete_hit
      refute_received :openai_incomplete_hit
      refute_received :openai_truncated_tool_ran
      assert :ok == Alloy.Transcript.validate(result.messages)

      refusal_body = %{
        "id" => "resp_refusal",
        "object" => "response",
        "status" => "incomplete",
        "incomplete_details" => %{"reason" => "content_filter"},
        "output" => [
          %{"type" => "function_call", "arguments" => "{broken"}
        ],
        "usage" => %{"input_tokens" => 10, "output_tokens" => 0}
      }

      config = config_with_response(%{status: 200, body: Jason.encode!(refusal_body)})

      assert {:ok, %{stop_reason: :refusal, messages: [%Message{content: []}]}} =
               OpenAI.complete([Message.user("Hi")], [], config)
    end

    test "preserves explicitly empty map metadata and omits empty list metadata and request fields" do
      body = %{
        "id" => "resp_empty_meta",
        "object" => "response",
        "status" => "incomplete",
        "incomplete_details" => %{},
        "citations" => [],
        "server_side_tool_usage" => %{},
        "output" => [assistant_text_item("partial")],
        "usage" => %{"input_tokens" => 5, "output_tokens" => 2}
      }

      config = config_with_response(%{status: 200, body: Jason.encode!(body)})

      assert {:ok, %{response_metadata: metadata}} =
               OpenAI.complete([Message.user("Hi")], [], config)

      assert metadata == %{server_side_tool_usage: %{}, stop_details: %{}}

      # Confirm the symmetric case: empty map citations survives while empty list usage is omitted.
      symmetric_body =
        body
        |> Map.put("citations", %{})
        |> Map.put("server_side_tool_usage", [])

      symmetric_config = config_with_response(%{status: 200, body: Jason.encode!(symmetric_body)})

      assert {:ok, %{response_metadata: symmetric_metadata}} =
               OpenAI.complete([Message.user("Hi")], [], symmetric_config)

      assert symmetric_metadata == %{citations: %{}, stop_details: %{}}

      # Optional request fields and replayed assistant phase follow the same nil/[]-only rule.
      capture_config =
        config_that_captures_request()
        |> Map.put(:store, true)
        |> Map.put(:tool_choice, [])
        |> Map.put(:include, [])

      messages = [
        Message.user("Hi"),
        Message.assistant_blocks([%{type: "text", text: "previous answer", phase: []}]),
        Message.user("Follow-up")
      ]

      OpenAI.complete(messages, [], capture_config)
      assert_received {:request_body, req_body}
      decoded = Jason.decode!(req_body)
      assert decoded["store"] == true
      refute Map.has_key?(decoded, "tool_choice")
      refute Map.has_key?(decoded, "include")

      assert [
               %{"role" => "user", "content" => "Hi"},
               %{"role" => "assistant", "content" => "previous answer"} = assistant_input,
               %{"role" => "user", "content" => "Follow-up"}
             ] = decoded["input"]

      refute Map.has_key?(assistant_input, "phase")
    end

    test "formats image URLs, inline/URL/file_id documents, prompt_cache options, and dynamic api_key" do
      test_pid = self()

      plug = fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:request_body, body})
        send(test_pid, {:request_headers, conn.req_headers})

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(response_payload([assistant_text_item("ok")])))
      end

      config = %{
        api_key: fn -> {:ok, "dyn-oai-key"} end,
        model: "gpt-5.4",
        prompt_cache_key: "tenant-1",
        prompt_cache_retention: "24h",
        req_options: [plug: plug]
      }

      messages = [
        %Alloy.Message{
          role: :user,
          content: [
            Message.image_url("https://example.com/a.png"),
            Message.document_data("application/pdf", "JVBERi0=", filename: "plan.pdf"),
            Message.document("application/pdf", "https://example.com/remote.pdf"),
            Message.document_file("application/pdf", "file_oai_1")
          ]
        }
      ]

      assert {:ok, _} = OpenAI.complete(messages, [], config)
      assert_received {:request_body, body}
      assert_received {:request_headers, headers}

      assert {"authorization", "Bearer dyn-oai-key"} in headers
      decoded = Jason.decode!(body)
      assert decoded["prompt_cache_key"] == "tenant-1"
      assert decoded["prompt_cache_retention"] == "24h"

      [%{"role" => "user", "content" => [img, doc_data, doc_url, doc_file]}] = decoded["input"]
      assert img == %{"type" => "input_image", "image_url" => "https://example.com/a.png"}

      assert doc_data == %{
               "type" => "input_file",
               "filename" => "plan.pdf",
               "file_data" => "data:application/pdf;base64,JVBERi0="
             }

      assert doc_url == %{"type" => "input_file", "file_url" => "https://example.com/remote.pdf"}
      assert doc_file == %{"type" => "input_file", "file_id" => "file_oai_1"}

      # Non-HTTP image URL and Gemini File API URIs (document or image) fall back to
      # unsupported notices rather than sending unfetchable URLs to OpenAI.
      non_http_msg = [
        %Alloy.Message{
          role: :user,
          content: [
            Message.image_url("gs://b/a.png"),
            Message.document(
              "application/pdf",
              "https://generativelanguage.googleapis.com/v1beta/files/gem123"
            ),
            Message.image_url(
              "https://generativelanguage.googleapis.com/v1beta/files/gemimg1",
              mime_type: "image/png"
            )
          ]
        }
      ]

      assert {:ok, _} =
               OpenAI.complete(non_http_msg, [], %{config | prompt_cache_retention: "in_memory"})

      assert_received {:request_body, nh_body}

      decoded_nh = Jason.decode!(nh_body)
      assert decoded_nh["prompt_cache_retention"] == "in_memory"

      [
        %{
          "content" => [
            %{"type" => "input_text", "text" => nh_text},
            gem_uri_block,
            gem_img_block
          ]
        }
      ] = decoded_nh["input"]

      assert nh_text =~ "Unsupported"
      assert gem_uri_block["type"] == "input_text"
      assert gem_uri_block["text"] =~ "Unsupported"
      assert gem_img_block["type"] == "input_text"
      assert gem_img_block["text"] =~ "Unsupported"
      refute nh_body =~ "generativelanguage.googleapis.com"
    end

    test "dynamic api_key re-invokes on retry, skips retry on :auth error, and strips foreign user file_id on fallback" do
      test_pid = self()
      attempts = :atomics.new(1, signed: false)

      retry_plug = fn conn ->
        send(test_pid, {:attempt_headers, conn.req_headers})
        n = :atomics.add_get(attempts, 1, 1)

        if n == 1 do
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(500, Jason.encode!(%{"error" => %{"message" => "transient"}}))
        else
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(
            200,
            Jason.encode!(response_payload([assistant_text_item("ok")]))
          )
        end
      end

      key_calls = :atomics.new(1, signed: false)

      assert {:ok, %{text: "ok"}} =
               Alloy.run("Hi",
                 provider:
                   {OpenAI,
                    api_key: fn ->
                      n = :atomics.add_get(key_calls, 1, 1)
                      {:ok, "rot-key-#{n}"}
                    end,
                    origin_key: "oai-acct-1",
                    model: "gpt-5.4",
                    req_options: [plug: retry_plug]},
                 max_retries: 1,
                 retry_backoff_ms: 0
               )

      assert_received {:attempt_headers, h1}
      assert_received {:attempt_headers, h2}
      assert {"authorization", "Bearer rot-key-1"} in h1
      assert {"authorization", "Bearer rot-key-2"} in h2

      # Primary auth callback failure skips retries and falls back to OpenAI with
      # user-attached Anthropic file_id automatically stripped.
      primary_calls = :atomics.new(1, signed: false)

      fb_plug = fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:fallback_body, body})

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Jason.encode!(response_payload([assistant_text_item("from fallback")]))
        )
      end

      user_msg = %Alloy.Message{
        role: :user,
        content: [
          %{type: "text", text: "Summarize"},
          Message.document_file("application/pdf", "file_ant_only")
        ]
      }

      assert {:ok, %{text: "from fallback"}} =
               Alloy.run(nil,
                 messages: [user_msg],
                 provider:
                   {Alloy.Provider.Anthropic,
                    api_key: fn ->
                      :atomics.add_get(primary_calls, 1, 1)
                      {:error, :token_expired}
                    end,
                    origin_key: "ant-acct-1",
                    model: "claude-sonnet-5-5"},
                 fallback_providers: [
                   {OpenAI, api_key: "oai-fb-key", model: "gpt-5.4", req_options: [plug: fb_plug]}
                 ],
                 max_retries: 2,
                 retry_backoff_ms: 0
               )

      assert :atomics.get(primary_calls, 1) == 1
      assert_received {:fallback_body, fb_body}
      refute fb_body =~ "file_ant_only"
      assert fb_body =~ "Summarize"
    end

    test "stamps user file_id origin after turn 1 so State.prepare/2 provider switch strips it, and streams with dynamic api_key" do
      test_pid = self()

      # 1. OpenAI.stream/4 resolves dynamic :api_key.
      stream_plug = fn conn ->
        send(test_pid, {:oai_stream_headers, conn.req_headers})

        sse =
          "event: response.completed\ndata: " <>
            Jason.encode!(%{
              "type" => "response.completed",
              "response" => response_payload([assistant_text_item("streamed")])
            }) <> "\n\n"

        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream")
        |> Plug.Conn.send_resp(200, sse)
      end

      assert {:ok, %{messages: [msg]}} =
               OpenAI.stream(
                 [Message.user("Hi")],
                 [],
                 %{
                   api_key: fn -> {:ok, "dyn-oai-stream"} end,
                   model: "gpt-5.4",
                   req_options: [plug: stream_plug]
                 },
                 fn _ -> :ok end
               )

      assert Message.text(msg) == "streamed"
      assert_received {:oai_stream_headers, sh}
      assert {"authorization", "Bearer dyn-oai-stream"} in sh

      # 2. Turn 1 succeeds on Anthropic (tool call), middleware switches to OpenAI on turn 2:
      #    the user's unattributed file_id is stamped on turn 1 and stripped before turn 2 hits OpenAI.
      ant_plug = fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Jason.encode!(%{
            "id" => "msg_1",
            "type" => "message",
            "role" => "assistant",
            "content" => [
              %{"type" => "tool_use", "id" => "toolu_1", "name" => "echo", "input" => %{}}
            ],
            "stop_reason" => "tool_use",
            "usage" => %{"input_tokens" => 5, "output_tokens" => 5}
          })
        )
      end

      oai_turn2_plug = fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:oai_turn2_body, body})

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Jason.encode!(response_payload([assistant_text_item("switched cleanly")]))
        )
      end

      echo_tool =
        Alloy.Tool.inline(
          name: "echo",
          description: "Echo",
          input_schema: %{type: "object", properties: %{}},
          execute: fn _, _ -> {:ok, "done"} end
        )

      user_msg = %Alloy.Message{
        role: :user,
        content: [
          %{type: "text", text: "Read file"},
          Message.document_file("application/pdf", "file_ant_turn1")
        ]
      }

      assert {:ok, %{text: "switched cleanly"}} =
               Alloy.run(nil,
                 messages: [user_msg],
                 provider:
                   {Alloy.Provider.Anthropic,
                    api_key: "ant-k", model: "claude-sonnet-5-5", req_options: [plug: ant_plug]},
                 tools: [echo_tool],
                 middleware: [SwitchToOpenAIMiddleware],
                 context: %{
                   next_provider:
                     {OpenAI,
                      api_key: "oai-k", model: "gpt-5.4", req_options: [plug: oai_turn2_plug]}
                 }
               )

      assert_received {:oai_turn2_body, t2_body}
      refute t2_body =~ "file_ant_turn1"
      assert t2_body =~ "Read file"

      # 3. Failed run (including exhausted fallback chain) still persists file_id origin so
      #    resuming failed.messages on another provider strips the foreign file_id.
      failing_ant = fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(500, Jason.encode!(%{"error" => %{"message" => "boom"}}))
      end

      failing_fb = fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(503, Jason.encode!(%{"error" => %{"message" => "fb down"}}))
      end

      fail_msg = %Alloy.Message{
        role: :user,
        content: [Message.document_file("application/pdf", "file_failed_ant")]
      }

      assert {:error, failed_result} =
               Alloy.run(nil,
                 messages: [fail_msg],
                 provider:
                   {Alloy.Provider.Anthropic,
                    api_key: "ant-k", model: "claude-sonnet-5-5", req_options: [plug: failing_ant]},
                 fallback_providers: [
                   {OpenAI, api_key: "oai-k", model: "gpt-5.4", req_options: [plug: failing_fb]}
                 ],
                 max_retries: 0
               )

      resume_plug = fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:resumed_oai_body, body})

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Jason.encode!(response_payload([assistant_text_item("resumed")]))
        )
      end

      assert {:ok, %{text: "resumed"}} =
               Alloy.run(nil,
                 messages: failed_result.messages,
                 provider:
                   {OpenAI,
                    api_key: "oai-k",
                    model: "gpt-5.4",
                    prompt_cache_key: "",
                    prompt_cache_retention: "",
                    req_options: [plug: resume_plug]}
               )

      assert_received {:resumed_oai_body, resumed_body}
      refute resumed_body =~ "file_failed_ant"
      decoded_resumed = Jason.decode!(resumed_body)
      refute Map.has_key?(decoded_resumed, "prompt_cache_key")
      refute Map.has_key?(decoded_resumed, "prompt_cache_retention")
    end
  end

  describe "OpenAI.JSONPrefix" do
    test "reconciles objects, lists, literals, strings, escapes, and numbers" do
      cases = [
        {~s({"a": 1, "b":), %{"a" => 1, "b" => [true, false, nil]}},
        {~s({"z":), %{"a" => 1, "z" => 2}},
        {~s({"z": 2, "m": {"y": ), %{"a" => 1, "m" => %{"x" => 10, "y" => 20}, "z" => 2}},
        {~s({"ze), %{"alpha" => 1, "zeta" => 2}},
        {~s({"z":), %{"a" => 1, "z" => nil}},
        {~s({"a"), %{"a" => 1, "b" => 2}},
        {~s({"a":1,), %{"a" => 1, "b" => 2}},
        {~s({"a":1e2,"b":), %{"a" => 100, "b" => 2}},
        {~s({"key": "hel), %{"key" => "hello\n\t\"\\/"}},
        {~s({"ch": "\\), %{"ch" => "\b\f\r"}},
        {~S({"x":"\u00), %{"x" => "é"}},
        {~S({"x":"a\/), %{"x" => "a/b"}},
        {~S({"emoji":"\uD83D\uDE), %{"emoji" => "😀"}},
        {~S({"a":"\uD83D\uDE00), %{"a" => "😀!"}},
        {~S({"a":"\uD83D), %{"a" => "😀"}},
        {"{\"a\":\"\\uD83D\\", %{"a" => "😀"}},
        {~s({"u": "\\u00), %{"u" => "A"}},
        {~S({"a":"line1\n\t\r\b\f\"\\\/), %{"a" => "line1\n\t\r\b\f\"\\/end"}},
        {"{\"a\":\"hi\\", %{"a" => "hi\n"}},
        {"{\"a\":\"hi\\", %{"a" => "hi\"x"}},
        {"{\"a\":\"hi\\", %{"a" => "hi\\x"}},
        {"{\"a\":\"hi\\", %{"a" => "hi/x"}},
        {"{\"a\":\"hi\\", %{"a" => "hi\tx"}},
        {"{\"a\":\"hi\\", %{"a" => "hi\rx"}},
        {"{\"a\":\"hi\\", %{"a" => "hi\bx"}},
        {"{\"a\":\"hi\\", %{"a" => "hi\fx"}},
        {"{\"a\":\"hi\\", %{"a" => "hié"}},
        {~s({"items": [1, ), %{"items" => [1, 2, 3]}},
        {~s({"arr":[1,2), %{"arr" => [1, 2]}},
        {~s({"items": [), %{"items" => []}},
        {~s({"arr":[]), %{"arr" => [], "b" => 1}},
        {~s({"flag": tr), %{"flag" => true}},
        {~s({"a":true,"b":fa), %{"a" => true, "b" => false, "c" => nil}},
        {~s({"none": nu), %{"none" => nil}},
        {~s({"neg": -), %{"neg" => -42}},
        {~s({"zero": -), %{"zero" => 0}},
        {~s({"exp": 1e), %{"exp" => 100}},
        {~s({"x":1e+), %{"x" => 100}},
        {~s({"x":1e+0), %{"x" => 100}},
        {~s({"x":1e00), %{"x" => 100}},
        {~s({"x":1e-0), %{"x" => 0.01}},
        {~s({"x":0.1e), %{"x" => 1.0e308}},
        {~s({"x":1.2), %{"x" => 1200}},
        {~s({"x":1.2), %{"x" => 1.2e10}},
        {~s({"x":1.2), %{"x" => 12_345}},
        {~s({"x":1.), %{"x" => 1200}},
        {~s({"x":0), %{"x" => 123}},
        {~s({"x":0.00), %{"x" => 0.00001}},
        {~s({"x":0.00000), %{"x" => 1.0e-10}},
        {~s({"x":0.29), %{"x" => 0.3}},
        {~s({"x":-0.29), %{"x" => -0.3}},
        {~s({"x":0.29), %{"x" => 3.0}},
        {~s({"x":2), %{"x" => 3.0}},
        {~s({"x":9007199254740993.), %{"x" => 9_007_199_254_740_992.0}},
        {~s({"x":9007199254740993), %{"x" => 9_007_199_254_740_992.0}},
        {~s({"x":-9007199254740993.), %{"x" => -9_007_199_254_740_992.0}},
        {~s({"x":1e-), %{"x" => 0.0}},
        {~s({"x":1e), %{"x" => 0.0}},
        {~s({"x":1e-4), %{"x" => 0.0}},
        {~s({"x":1e-0), %{"x" => 0.0}},
        {~s({"x":-1.5e-), %{"x" => 0.0}},
        {~s({"x":1.), %{"x" => 0.0}},
        {~s({"x":1), %{"x" => 0.0}},
        {~s({"x":1.5E-), %{"x" => 0.015}},
        {~s({"x":0e+), %{"x" => 0}},
        {~s({"x":1.), %{"x" => 1}},
        {~s({"x":10), %{"x" => 100}},
        {~s({"small": 1e-0), %{"small" => 0.001}},
        {~s({"partial_k), %{"partial_key" => "v", "other" => 1}}
      ]

      for {prefix, expected} <- cases do
        assert {:ok, suffix, combined} = JSONPrefix.reconcile(prefix, expected)
        assert combined == prefix <> suffix
        assert Jason.decode!(combined) == expected
      end
    end

    test "reconciles every UTF-8 split point across diverse RFC 8259 JSON spellings" do
      spellings = [
        ~S({"z": 0.0000000001, "a": 1.2e3}),
        ~S({"n": 1.2345E+04, "neg": -0.015, "zero": -0.0}),
        ~S({"r": 0.29999999999999999, "nr": -0.29999999999999999, "t": 2.99999999999999999}),
        ~S({"big": 9007199254740993.0, "nbig": -9007199254740993.0, "up": 9007199254740993.5}),
        ~S({"uf": 1e-400, "ufz": 1e-0400, "nuf": -1.5e-400}),
        ~S({"s": "a\/\u00e9\n\t\uD83D\uDE00", "b": true, "c": null}),
        ~S({"arr": [0.00001, 1200, {"y": 1.5e-2, "x": false}]})
      ]

      for raw_json <- spellings do
        expected = Jason.decode!(raw_json)
        graphemes = String.graphemes(raw_json)

        for cut <- 1..(length(graphemes) - 1) do
          prefix = graphemes |> Enum.take(cut) |> Enum.join()
          assert {:ok, suffix, combined} = JSONPrefix.reconcile(prefix, expected)
          assert combined == prefix <> suffix
          assert Jason.decode!(combined) == expected
        end
      end
    end

    test "returns :conflict and :error for mismatched or invalid JSON prefixes" do
      conflicts = [
        {~s({"a": 2}), %{"a" => 1}},
        {~s({"a": 1, }), %{"a" => 1}},
        {~s([1, 2, ), [1, 2]},
        {~s([1]), []},
        {~s({"arr":[1]), %{"arr" => [1, 2]}},
        {~s({"arr":[1,]), %{"arr" => [1]}},
        {~s({"arr":[1,2,3]), %{"arr" => [1, 2]}},
        {~s({"x":1}), %{"x" => 1, "y" => 2}},
        {~s({"x":1,), %{"x" => 1}},
        {~s({"unknown":1), %{"x" => 1}},
        {~s({"x":1e), %{"x" => 42}},
        {~s({"x":1e+), %{"x" => 0.0}},
        {~s({"x":1), %{"x" => 0}},
        {~s({"x":1.), %{"x" => 0}},
        {~s({"x":-1e), %{"x" => 100}},
        {~s({"x":1e2 ), %{"x" => 42}},
        {~s({"x":0e9), %{"x" => 1}},
        {~s({"x":true ), %{"x" => false}},
        {~s({"b": tr), %{"b" => false}},
        {~s({"n": -), %{"n" => 5}},
        {~S({"s":"\x"}), %{"s" => "x"}},
        {~S({"x":"\q), %{"x" => "q"}},
        {~S({"x":"\uZZZZ), %{"x" => "a"}},
        {~S({"s":"\uDC00"}), %{"s" => "x"}},
        {~S({"x":"\uDC00), %{"x" => "a"}},
        {~S({"x":"\uD83D\u0041), %{"x" => "a"}},
        {~S({"x":"\u0041), %{"x" => "B"}},
        {"{\"x\":\"a\\", %{"x" => "a"}}
      ]

      for {prefix, expected} <- conflicts do
        assert :conflict = JSONPrefix.reconcile(prefix, expected)
      end

      assert :error = JSONPrefix.complete(%{"a" => 1}, ~s({"a": 1} trailing))
    end
  end

  describe "OpenAI.Stream direct unit coverage" do
    test "emits reasoning deltas and reconciles streamed function call deltas" do
      test_pid = self()

      chunks = [
        sse_response_event("response.reasoning_summary_text.delta", %{"delta" => "Thinking..."}),
        sse_response_event("response.output_item.added", %{
          "output_index" => 0,
          "item" => %{
            "type" => "function_call",
            "id" => "fc_1",
            "call_id" => "call_1",
            "name" => "read"
          }
        }),
        sse_response_event("response.function_call_arguments.delta", %{
          "item_id" => "fc_1",
          "output_index" => 0,
          "delta" => ~s({"path": )
        }),
        sse_response_completed([
          function_call_item("call_1", "read", ~s({"path":"mix.exs"}))
        ]),
        "data: [DONE]\n\n"
      ]

      Req.Test.stub(__MODULE__, sse_chunks_plug(chunks))

      config = %{
        api_key: "sk-test",
        model: "gpt-5.4",
        on_event: fn ev -> send(test_pid, {:ev, ev}) end,
        req_options: [plug: {Req.Test, __MODULE__}, retry: false]
      }

      assert {:ok, response} =
               ResponsesStream.stream(
                 "https://api.openai.com/v1/responses",
                 [{"authorization", "Bearer sk-test"}],
                 %{"model" => "gpt-5.4", "input" => []},
                 fn _ -> :ok end,
                 config
               )

      assert response.stop_reason == :tool_use
      assert_received {:ev, {:thinking_delta, "Thinking..."}}

      assert_received {:ev,
                       {:tool_call_delta, %{id: "call_1", name: "read", arguments_delta: ""}}}

      assert_received {:ev, {:tool_call_delta, %{id: "call_1", arguments_delta: ~s({"path": )}}}
      assert_received {:ev, {:tool_call_delta, %{id: "call_1", arguments_delta: ~s("mix.exs"})}}}
    end

    test "reconciles pretty-printed terminal arguments and rejects incompatible string/token whitespace" do
      test_pid = self()

      # Compact prefix against pretty-printed terminal arguments succeeds and preserves valid JSON
      pretty_chunks = [
        sse_response_event("response.output_item.added", %{
          "output_index" => 0,
          "item" => %{
            "type" => "function_call",
            "id" => "fc_1",
            "call_id" => "call_1",
            "name" => "read"
          }
        }),
        sse_response_event("response.function_call_arguments.delta", %{
          "item_id" => "fc_1",
          "output_index" => 0,
          "delta" => ~s({"path":)
        }),
        sse_response_completed([
          function_call_item("call_1", "read", ~s({\n  "path": "a\\"b"\n}))
        ]),
        "data: [DONE]\n\n"
      ]

      Req.Test.stub(__MODULE__, sse_chunks_plug(pretty_chunks))

      config = %{
        api_key: "sk-test",
        model: "gpt-5.4",
        on_event: fn ev -> send(test_pid, {:ev, ev}) end,
        req_options: [plug: {Req.Test, __MODULE__}, retry: false]
      }

      assert {:ok, response} =
               ResponsesStream.stream(
                 "https://api.openai.com/v1/responses",
                 [{"authorization", "Bearer sk-test"}],
                 %{"model" => "gpt-5.4", "input" => []},
                 fn _ -> :ok end,
                 config
               )

      assert response.stop_reason == :tool_use

      deltas =
        Stream.repeatedly(fn ->
          receive do
            {:ev, {:tool_call_delta, %{id: "call_1", arguments_delta: d}}} -> d
          after
            0 -> :done
          end
        end)
        |> Enum.take_while(&(&1 != :done))
        |> Enum.join()

      assert Jason.decode!(deltas) == %{"path" => ~s(a"b)}

      # Whitespace inside a string literal or splitting a numeric token must fail closed
      for {bad_prefix, terminal} <- [
            {~s({"path": "mix.exs ), ~s({"path":"mix.exs"})},
            {~s({"n": 1 ), ~s({"n":10})}
          ] do
        bad_chunks = [
          sse_response_event("response.output_item.added", %{
            "output_index" => 0,
            "item" => %{
              "type" => "function_call",
              "id" => "fc_bad",
              "call_id" => "call_bad",
              "name" => "read"
            }
          }),
          sse_response_event("response.function_call_arguments.delta", %{
            "item_id" => "fc_bad",
            "output_index" => 0,
            "delta" => bad_prefix
          }),
          sse_response_completed([function_call_item("call_bad", "read", terminal)]),
          "data: [DONE]\n\n"
        ]

        Req.Test.stub(__MODULE__, sse_chunks_plug(bad_chunks))

        assert {:error, %Alloy.Provider.Error{kind: :malformed_reply}} =
                 ResponsesStream.stream(
                   "https://api.openai.com/v1/responses",
                   [{"authorization", "Bearer sk-test"}],
                   %{"model" => "gpt-5.4", "input" => []},
                   fn _ -> :ok end,
                   config
                 )
      end
    end
  end

  # --- Test Helpers ---

  defp response_payload(output, usage \\ %{}) do
    base = %{
      "id" => "resp_test",
      "object" => "response",
      "status" => "completed",
      "output" => output
    }

    if usage == %{}, do: base, else: Map.put(base, "usage", usage)
  end

  defp server_error,
    do: %{"code" => "server_error", "message" => "The model failed to generate a response."}

  defp incomplete(response, reason) do
    Map.merge(response, %{"status" => "incomplete", "incomplete_details" => %{"reason" => reason}})
  end

  defp assistant_text_item(text) do
    %{
      "id" => "msg_test",
      "type" => "message",
      "role" => "assistant",
      "content" => [%{"type" => "output_text", "text" => text}]
    }
  end

  defp function_call_item(call_id, name, arguments) do
    %{
      "id" => "fc_test",
      "type" => "function_call",
      "call_id" => call_id,
      "name" => name,
      "arguments" => arguments
    }
  end

  defp reasoning_item(id, encrypted_content) do
    %{
      "id" => id,
      "type" => "reasoning",
      "summary" => [],
      "encrypted_content" => encrypted_content
    }
  end

  defp sse_response_output_text_delta(text) do
    sse_response_event("response.output_text.delta", %{
      "type" => "response.output_text.delta",
      "delta" => text
    })
  end

  defp sse_response_completed(output_items, usage \\ %{}) do
    sse_response_event("response.completed", %{
      "type" => "response.completed",
      "response" => response_payload(output_items, usage)
    })
  end

  defp sse_response_event(event, payload) do
    "event: #{event}\ndata: #{Jason.encode!(payload)}\n\n"
  end

  defp config_with_response(response) do
    %{
      api_key: "sk-test-key",
      model: "gpt-5.2",
      max_tokens: 4096,
      req_options: [
        plug: {Req.Test, __MODULE__},
        retry: false
      ]
    }
    |> tap(fn _ ->
      Req.Test.stub(__MODULE__, fn conn ->
        Plug.Conn.send_resp(conn, response.status, response.body)
      end)
    end)
  end

  defp config_that_captures_request do
    test_pid = self()

    %{
      api_key: "sk-test-key",
      model: "gpt-5.2",
      max_tokens: 4096,
      req_options: [
        plug: {Req.Test, __MODULE__},
        retry: false
      ]
    }
    |> tap(fn _ ->
      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:request_body, body})
        send(test_pid, {:request_info, %{host: conn.host, request_path: conn.request_path}})

        Plug.Conn.send_resp(
          conn,
          200,
          Jason.encode!(
            response_payload([assistant_text_item("ok")], %{
              "input_tokens" => 1,
              "output_tokens" => 1
            })
          )
        )
      end)
    end)
  end

  # --- SSE Streaming Helpers ---

  defp config_with_sse_stream(chunks) do
    %{
      api_key: "sk-test-key",
      model: "gpt-5.2",
      max_tokens: 4096,
      req_options: [plug: {Req.Test, __MODULE__}, retry: false]
    }
    |> tap(fn _ -> Req.Test.stub(__MODULE__, sse_chunks_plug(chunks)) end)
  end

  defp config_with_sse_error_stream(status, body) do
    %{
      api_key: "sk-test-key",
      model: "gpt-5.2",
      max_tokens: 4096,
      req_options: [plug: {Req.Test, __MODULE__}, retry: false]
    }
    |> tap(fn _ -> Req.Test.stub(__MODULE__, sse_error_plug(status, body)) end)
  end

  defp config_with_sse_stream_capturing_request(chunks) do
    %{
      api_key: "sk-test-key",
      model: "gpt-5.2",
      max_tokens: 4096,
      req_options: [plug: {Req.Test, __MODULE__}, retry: false]
    }
    |> tap(fn _ -> Req.Test.stub(__MODULE__, sse_chunks_capturing_plug(self(), chunks)) end)
  end
end
