defmodule Alloy.Provider.Gemini.Request do
  @moduledoc false
  # Request body construction, multimodal content encoding, and option conflict
  # validation for Alloy.Provider.Gemini.

  alias Alloy.Internal.Sanitize
  alias Alloy.{Message, OutputSchema, Provider}
  alias Alloy.Provider.{Error, HTTP}

  @placeholder_thought_signature "skip_thought_signature_validator"

  @spec build_body([Message.t()], [Provider.tool_def()], map()) ::
          {:ok, map()} | {:error, Error.t()}
  def build_body(messages, tool_defs, config) do
    cached_content = non_empty_string(Map.get(config, :cached_content))
    output_schema = Map.get(config, :output_schema)

    with {:ok, raw_generation_config} <- normalize_generation_config(config),
         {:ok, reasoning} <- Provider.normalize_reasoning(Map.get(config, :reasoning)),
         :ok <- validate_cached_content_config(cached_content, config) do
      extra_body = HTTP.stringify_extra_body(Map.get(config, :extra_body, %{}))
      extra_gen_cfg = Map.get(extra_body, "generationConfig")

      # No default maxOutputTokens: the budget includes thinking, so a fixed
      # default truncates thinking models; each model's own limit is larger.
      generation_config =
        raw_generation_config
        |> HTTP.maybe_put_new("maxOutputTokens", Map.get(config, :max_tokens))
        |> maybe_put_reasoning(reasoning, extra_gen_cfg)
        |> maybe_put_output_schema(output_schema)

      body =
        %{"contents" => build_contents(messages)}
        |> HTTP.maybe_put("cachedContent", cached_content)
        |> maybe_put_system_instruction(cached_content, Map.get(config, :system_prompt))
        |> HTTP.maybe_put_unless_empty_map("generationConfig", generation_config)
        |> maybe_put_tools(cached_content, tool_defs, config)
        |> maybe_put_safety_settings(Map.get(config, :safety_settings))
        |> HTTP.merge_extra_body(extra_body, "generationConfig")

      with :ok <- validate_cached_content_conflicts(body),
           :ok <- validate_tool_config_conflicts(body) do
        validate_output_schema_conflicts(body, raw_generation_config, output_schema)
      end
    end
  end

  defp non_empty_string(value) when is_binary(value) and value != "", do: value
  defp non_empty_string(_other), do: nil

  defp maybe_put_system_instruction(body, nil, prompt) when is_binary(prompt) and prompt != "" do
    Map.put(body, "systemInstruction", %{"parts" => [%{"text" => prompt}]})
  end

  defp maybe_put_system_instruction(body, _cached_content, _prompt), do: body

  # When :cached_content is set, Gemini requires tools and toolConfig to live
  # inside the cached resource; omit client functionDeclarations from the wire
  # body while Alloy still dispatches returned calls locally.
  defp maybe_put_tools(body, nil, tool_defs, config) do
    {tools, has_native_tools?} = build_tools(tool_defs, config)
    tool_config = build_tool_config(config, tool_defs != [] and has_native_tools?)

    body
    |> HTTP.maybe_put_unless_empty_list("tools", tools)
    |> HTTP.maybe_put_unless_empty_map("toolConfig", tool_config)
  end

  defp maybe_put_tools(body, _cached_content, _tool_defs, _config), do: body

  defp maybe_put_safety_settings(body, nil), do: body

  defp maybe_put_safety_settings(body, settings) do
    Map.put(body, "safetySettings", Provider.stringify_keys(settings))
  end

  defp validate_cached_content_config(nil, _config), do: :ok

  defp validate_cached_content_config(_cached_content, config) do
    has_conflict? =
      not is_nil(Map.get(config, :tool_config)) or
        truthy_tool?(Map.get(config, :google_search)) or
        truthy_tool?(Map.get(config, :url_context)) or
        truthy_tool?(Map.get(config, :code_execution))

    if has_conflict? do
      {:error,
       %Error{
         kind: :invalid_request,
         message:
           "Gemini :cached_content cannot be combined with :tool_config, :google_search, " <>
             ":url_context, or :code_execution; include them in the cached content resource instead"
       }}
    else
      :ok
    end
  end

  defp truthy_tool?(true), do: true
  defp truthy_tool?(cfg) when is_map(cfg) and not is_struct(cfg), do: true
  defp truthy_tool?(_other), do: false

  defp build_tools(tool_defs, config) do
    fn_tools =
      case tool_defs do
        [] -> []
        defs -> [%{"functionDeclarations" => Enum.map(defs, &format_tool_def/1)}]
      end

    native_tools =
      []
      |> maybe_append_native_tool("googleSearch", Map.get(config, :google_search))
      |> maybe_append_native_tool("urlContext", Map.get(config, :url_context))
      |> maybe_append_native_tool("codeExecution", Map.get(config, :code_execution))

    {fn_tools ++ native_tools, native_tools != []}
  end

  defp build_tool_config(config, combine_server_and_custom?) do
    base =
      case Map.get(config, :tool_config) do
        nil -> %{}
        tool_config -> Provider.stringify_keys(tool_config)
      end

    already_configured? =
      Map.has_key?(base, "includeServerSideToolInvocations") or
        Map.has_key?(base, "include_server_side_tool_invocations")

    if combine_server_and_custom? and not already_configured? do
      Map.put(base, "includeServerSideToolInvocations", true)
    else
      base
    end
  end

  # Gemini rejects generateContent requests that pass cachedContent together
  # with systemInstruction, tools, or toolConfig (they belong in the cache).
  defp validate_cached_content_conflicts(%{"cachedContent" => _} = body) do
    if Enum.any?(["systemInstruction", "tools", "toolConfig"], &Map.has_key?(body, &1)) do
      {:error,
       %Error{
         kind: :invalid_request,
         message:
           "Gemini :cached_content cannot be combined with :system_prompt, tools, " <>
             "or :tool_config; include them in the cached content resource instead"
       }}
    else
      :ok
    end
  end

  defp validate_cached_content_conflicts(_body), do: :ok

  # Google excludes functionCallingConfig.mode "AUTO" when server-side and
  # custom tools are combined via includeServerSideToolInvocations: true.
  defp validate_tool_config_conflicts(%{"toolConfig" => tool_config})
       when is_map(tool_config) do
    include_server? =
      Map.get(tool_config, "includeServerSideToolInvocations") == true or
        Map.get(tool_config, "include_server_side_tool_invocations") == true

    fc_config =
      Map.get(tool_config, "functionCallingConfig") ||
        Map.get(tool_config, "function_calling_config")

    if include_server? and is_map(fc_config) and Map.get(fc_config, "mode") == "AUTO" do
      {:error,
       %Error{
         kind: :invalid_request,
         message:
           "Gemini tool combination (includeServerSideToolInvocations: true) is incompatible " <>
             "with functionCallingConfig mode \"AUTO\"; use \"VALIDATED\" or omit mode instead"
       }}
    else
      :ok
    end
  end

  defp validate_tool_config_conflicts(_body), do: :ok

  defp maybe_put_output_schema(generation_config, nil), do: generation_config

  defp maybe_put_output_schema(generation_config, %OutputSchema{schema: schema}) do
    generation_config
    |> HTTP.maybe_put_new("responseMimeType", "application/json")
    |> Map.put("responseJsonSchema", schema)
  end

  defp validate_output_schema_conflicts(body, _raw_generation_config, nil), do: {:ok, body}

  defp validate_output_schema_conflicts(body, raw_generation_config, _spec) do
    if Map.has_key?(raw_generation_config, "responseJsonSchema") do
      {:error,
       %Error{
         kind: :invalid_request,
         message:
           "cannot combine :output_schema with generation_config[\"responseJsonSchema\"] " <>
             "on Gemini (use :output_schema alone, or override via :extra_body)"
       }}
    else
      validate_gemini_generation_config(body, Map.get(body, "generationConfig", %{}))
    end
  end

  defp validate_gemini_generation_config(body, generation_config)
       when is_map(generation_config) and not is_struct(generation_config) do
    mime = Map.get(generation_config, "responseMimeType")

    cond do
      Map.has_key?(generation_config, "responseSchema") or
          Map.has_key?(generation_config, "response_schema") ->
        {:error,
         %Error{
           kind: :invalid_request,
           message:
             "cannot combine :output_schema with legacy " <>
               "generationConfig[\"responseSchema\"] on Gemini"
         }}

      Map.has_key?(generation_config, "response_json_schema") or
          Map.has_key?(generation_config, "response_mime_type") ->
        {:error,
         %Error{
           kind: :invalid_request,
           message:
             "cannot combine :output_schema with snake_case generationConfig keys " <>
               "(use camelCase responseMimeType/responseJsonSchema or omit them) on Gemini"
         }}

      mime not in [nil, "application/json"] ->
        {:error,
         %Error{
           kind: :invalid_request,
           message:
             "cannot combine :output_schema with non-JSON " <>
               "generationConfig[\"responseMimeType\"] " <>
               "(#{Sanitize.inspect_bounded(mime)}) on Gemini"
         }}

      true ->
        {:ok, body}
    end
  end

  defp validate_gemini_generation_config(_body, other) do
    {:error,
     %Error{
       kind: :invalid_request,
       message:
         "Invalid extra_body[\"generationConfig\"] on Gemini: expected a map, " <>
           "got #{Sanitize.inspect_bounded(other)}"
     }}
  end

  defp maybe_append_native_tool(tools, key, true), do: tools ++ [%{key => %{}}]

  defp maybe_append_native_tool(tools, key, cfg) when is_map(cfg) and not is_struct(cfg),
    do: tools ++ [%{key => Provider.stringify_keys(cfg)}]

  defp maybe_append_native_tool(tools, _key, _other), do: tools

  defp maybe_put_reasoning(generation_config, nil, _extra_gen_cfg), do: generation_config

  defp maybe_put_reasoning(generation_config, reasoning, extra_gen_cfg) do
    if has_thinking_config?(generation_config) or has_thinking_config?(extra_gen_cfg) do
      generation_config
    else
      Map.put(generation_config, "thinkingConfig", gemini_thinking_config(reasoning))
    end
  end

  defp has_thinking_config?(map) when is_map(map) and not is_struct(map) do
    normalized = Provider.stringify_keys(map)
    Map.has_key?(normalized, "thinkingConfig") or Map.has_key?(normalized, "thinking_config")
  end

  defp has_thinking_config?(_other), do: false

  defp gemini_thinking_config(%{effort: :off}), do: %{"thinkingBudget" => 0}

  defp gemini_thinking_config(%{effort: effort, display: display}) do
    level =
      case effort do
        :low -> "LOW"
        :medium -> "MEDIUM"
        :high -> "HIGH"
        :xhigh -> "HIGH"
      end

    base = %{"thinkingLevel" => level}

    case display do
      :summarized -> Map.put(base, "includeThoughts", true)
      :omitted -> Map.put(base, "includeThoughts", false)
      nil -> base
    end
  end

  defp normalize_generation_config(config) do
    case Map.get(config, :generation_config) do
      nil ->
        {:ok, %{}}

      map when is_map(map) and not is_struct(map) ->
        {:ok, Provider.stringify_keys(map)}

      list when is_list(list) ->
        if Keyword.keyword?(list),
          do: {:ok, list |> Map.new() |> Provider.stringify_keys()},
          else: invalid_generation_config(list)

      other ->
        invalid_generation_config(other)
    end
  end

  defp invalid_generation_config(value) do
    {:error,
     %Error{
       kind: :invalid_request,
       message:
         "Invalid :generation_config for Gemini: expected a map or keyword list, " <>
           "got #{Sanitize.inspect_bounded(value)}"
     }}
  end

  defp build_contents(messages) do
    tool_names = index_tool_names(messages)
    Enum.map(messages, &format_message(&1, tool_names))
  end

  defp index_tool_names(messages) do
    Enum.reduce(messages, %{}, fn
      %Message{role: :assistant, content: blocks}, acc when is_list(blocks) ->
        blocks
        |> Enum.reverse()
        |> Enum.reduce(acc, fn
          %{type: "tool_use", id: id, name: name}, inner when name not in [nil, false] ->
            Map.put(inner, id, name)

          _block, inner ->
            inner
        end)

      _other, acc ->
        acc
    end)
  end

  defp format_message(%Message{role: role, content: content}, _tool_names)
       when is_binary(content) do
    %{"role" => format_role(role), "parts" => [%{"text" => content}]}
  end

  defp format_message(%Message{role: role, content: blocks}, tool_names) when is_list(blocks) do
    parts =
      blocks
      |> Enum.map(fn
        %{type: "tool_result", tool_use_id: id, content: content} = block ->
          format_tool_result_block(id, content, block, tool_names)

        block ->
          format_content_block(block)
      end)
      |> Enum.reject(&is_nil/1)

    %{"role" => format_role(role), "parts" => sign_first_function_call(role, parts)}
  end

  # Gemini 3 rejects a step whose first function call has no thought
  # signature. A call another provider made (or one built by hand) has
  # none, so it gets the placeholder Google documents for history it did
  # not produce. Later calls in a parallel step never carry one.
  # https://docs.cloud.google.com/vertex-ai/generative-ai/docs/thought-signatures
  defp sign_first_function_call(:assistant, parts) do
    case Enum.find_index(parts, &Map.has_key?(&1, "functionCall")) do
      nil ->
        parts

      index ->
        List.update_at(
          parts,
          index,
          &Map.put_new(&1, "thoughtSignature", @placeholder_thought_signature)
        )
    end
  end

  defp sign_first_function_call(:user, parts), do: parts

  defp format_role(:assistant), do: "model"
  defp format_role(:user), do: "user"

  defp format_tool_result_block(id, content, block, tool_names) do
    %{
      "functionResponse" => %{
        "id" => id,
        "name" => Map.get(tool_names, id) || "unknown_tool",
        "response" =>
          normalize_function_response_payload(content, Map.get(block, :is_error, false))
      }
    }
  end

  defp format_content_block(%{type: "thinking", thinking: thinking} = block) do
    %{"text" => thinking, "thought" => true}
    |> HTTP.maybe_put_unless_empty_map("thoughtSignature", block[:signature])
  end

  defp format_content_block(%{type: "text", text: text} = block) do
    %{"text" => text}
    |> HTTP.maybe_put_unless_empty_map("thoughtSignature", block[:signature])
  end

  defp format_content_block(%{type: "tool_use", id: id, name: name, input: input} = block) do
    %{
      "functionCall" => %{
        "id" => id,
        "name" => name,
        "args" => Provider.stringify_keys(input)
      }
    }
    |> HTTP.maybe_put_unless_empty_map("thoughtSignature", block[:signature])
  end

  defp format_content_block(%{type: type, mime_type: mime_type, data: data})
       when type in ["image", "audio", "video"] do
    %{"inlineData" => %{"mimeType" => mime_type, "data" => data}}
  end

  defp format_content_block(%{type: "image", url: url} = block) when is_binary(url) do
    if HTTP.uri_with_scheme?(url, ["http", "https", "gs"]) do
      %{"fileData" => %{"fileUri" => url} |> HTTP.maybe_put("mimeType", block[:mime_type])}
    else
      %{"text" => "[Unsupported image URL scheme for Gemini provider]"}
    end
  end

  defp format_content_block(%{type: "document", mime_type: mime_type, data: data})
       when is_binary(mime_type) and is_binary(data) do
    %{"inlineData" => %{"mimeType" => mime_type, "data" => data}}
  end

  defp format_content_block(%{type: "document", mime_type: mime_type, uri: uri}) do
    %{"fileData" => %{"mimeType" => mime_type, "fileUri" => uri}}
  end

  defp format_content_block(%{type: "document", mime_type: mime_type, file_id: file_id})
       when is_binary(mime_type) and is_binary(file_id) do
    %{"fileData" => %{"mimeType" => mime_type, "fileUri" => file_id}}
  end

  # Server-side tool / code-execution parts replayed verbatim with signatures.
  defp format_content_block(%{type: "gemini_part", raw: raw}) when is_map(raw), do: raw

  # Opaque OpenAI Responses items in a transcript that switched provider;
  # they mean nothing to Gemini, so they are dropped rather than turned
  # into placeholder text the model would read.
  defp format_content_block(%{type: type}) when type in ["reasoning", "output_item"], do: nil

  defp format_content_block(block) when is_map(block) do
    type = Map.get(block, :type) || Map.get(block, "type")
    %{"text" => "[Unsupported content block for Gemini provider: #{inspect(type)}]"}
  end

  # Keep the tool's text intact, including JSON-looking text. Gemini recognizes
  # output/error envelopes; decoding arbitrary tool text changes its framing.
  defp normalize_function_response_payload(content, false), do: %{"output" => content}
  defp normalize_function_response_payload(content, true), do: %{"error" => content}

  defp format_tool_def(%{name: name, description: desc, input_schema: schema}) do
    %{
      "name" => name,
      "description" => desc,
      # JSON Schema keywords such as additionalProperties are not accepted by
      # Gemini's older OpenAPI-shaped parameters field.
      "parametersJsonSchema" => Provider.stringify_keys(schema)
    }
  end
end
