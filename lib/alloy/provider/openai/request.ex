defmodule Alloy.Provider.OpenAI.Request do
  @moduledoc false
  # Request body construction and Responses API input/tool encoding for
  # Alloy.Provider.OpenAI (and Alloy.Provider.XAI).

  alias Alloy.{Message, OutputSchema, Provider}
  alias Alloy.Provider.{Error, HTTP}

  @spec build_body([Message.t()], [Provider.tool_def()], map()) ::
          {:ok, map()} | {:error, Error.t()}
  def build_body(messages, tool_defs, config) do
    with {:ok, reasoning} <- Provider.normalize_reasoning(Map.get(config, :reasoning)) do
      input_items = build_input_items(messages, config)
      tools = Enum.map(tool_defs, &format_tool_def/1) ++ built_in_tools(config)

      body =
        %{"model" => config.model, "input" => input_items}
        |> HTTP.maybe_put_unless_empty_list("max_output_tokens", Map.get(config, :max_tokens))
        |> HTTP.maybe_put_unless_empty_list(
          "previous_response_id",
          Map.get(config, :previous_response_id)
        )
        |> HTTP.maybe_put_unless_empty_list("store", Map.get(config, :store))
        |> HTTP.maybe_put_unless_empty_list("include", Map.get(config, :include))
        |> maybe_put_reasoning_include(config)
        |> HTTP.maybe_put_unless_empty_list("tool_choice", Map.get(config, :tool_choice))
        |> HTTP.maybe_put_unless_empty_list(
          "parallel_tool_calls",
          Map.get(config, :parallel_tool_calls)
        )
        |> maybe_put_non_empty_string("prompt_cache_key", Map.get(config, :prompt_cache_key))
        |> maybe_put_non_empty_string(
          "prompt_cache_retention",
          Map.get(config, :prompt_cache_retention)
        )
        |> HTTP.maybe_put_unless_empty_list("tools", tools)
        |> maybe_put_output_schema(config)
        |> maybe_put_reasoning(reasoning)

      # Merge extra_body LAST so caller can override any field (#18), preserving
      # sibling keys inside "text" (e.g. verbosity alongside format).
      {:ok,
       HTTP.merge_extra_body(
         body,
         HTTP.stringify_extra_body(Map.get(config, :extra_body, %{})),
         "text"
       )}
    end
  end

  defp maybe_put_reasoning(body, nil), do: body

  defp maybe_put_reasoning(body, %{effort: effort, display: display}) do
    reasoning =
      %{"effort" => Provider.openai_reasoning_effort(effort)}
      |> then(fn map ->
        if effort != :off and display == :summarized,
          do: Map.put(map, "summary", "auto"),
          else: map
      end)

    Map.put(body, "reasoning", reasoning)
  end

  defp maybe_put_non_empty_string(body, key, value) when is_binary(value) and value != "",
    do: Map.put(body, key, value)

  defp maybe_put_non_empty_string(body, _key, _other), do: body

  defp maybe_put_output_schema(body, config) do
    case Map.get(config, :output_schema) do
      nil ->
        body

      %OutputSchema{name: name, schema: schema, strict: strict} ->
        Map.put(body, "text", %{
          "format" => %{
            "type" => "json_schema",
            "name" => name,
            "schema" => schema,
            "strict" => strict
          }
        })
    end
  end

  defp maybe_put_reasoning_include(body, config) do
    if stateless_reasoning_echo?(config), do: put_reasoning_include(body), else: body
  end

  defp put_reasoning_include(body) do
    includes = body |> Map.get("include", []) |> List.wrap()
    Map.put(body, "include", Enum.uniq(includes ++ ["reasoning.encrypted_content"]))
  end

  defp built_in_tools(config) do
    []
    |> maybe_append_built_in_tool("web_search", Map.get(config, :web_search))
    |> maybe_append_built_in_tool("x_search", Map.get(config, :x_search))
    |> Kernel.++(normalize_built_in_tools(Map.get(config, :built_in_tools, [])))
  end

  defp maybe_append_built_in_tool(tools, _type, nil), do: tools
  defp maybe_append_built_in_tool(tools, _type, false), do: tools
  defp maybe_append_built_in_tool(tools, type, true), do: tools ++ [%{"type" => type}]

  defp maybe_append_built_in_tool(tools, type, config) when is_map(config) do
    tools ++ [Map.put(Provider.stringify_keys(config), "type", type)]
  end

  defp normalize_built_in_tools(tools) when is_list(tools) do
    Enum.map(tools, &normalize_built_in_tool/1)
  end

  defp normalize_built_in_tools(_), do: []

  defp normalize_built_in_tool(tool)
       when is_map(tool) and (is_map_key(tool, "type") or is_map_key(tool, :type)) do
    Provider.stringify_keys(tool)
  end

  defp build_input_items(messages, config) do
    system_items =
      case Map.get(config, :system_prompt) do
        nil -> []
        prompt -> [%{"role" => "system", "content" => prompt}]
      end

    stateless? = stateless_reasoning_echo?(config)
    system_items ++ Enum.flat_map(messages, &format_input_item(&1, stateless?))
  end

  defp stateless_reasoning_echo?(config) do
    Map.get(config, :store) != true and is_nil(Map.get(config, :previous_response_id))
  end

  defp format_input_item(%Message{role: :user, content: content}, _stateless?)
       when is_binary(content) do
    [%{"role" => "user", "content" => content}]
  end

  defp format_input_item(%Message{role: :assistant, content: content}, _stateless?)
       when is_binary(content) do
    [%{"role" => "assistant", "content" => content}]
  end

  defp format_input_item(%Message{role: :assistant, content: blocks}, stateless?)
       when is_list(blocks) do
    Enum.flat_map(blocks, &format_assistant_block(&1, stateless?))
  end

  defp format_input_item(%Message{role: :user, content: blocks}, _stateless?)
       when is_list(blocks) do
    if Enum.any?(blocks, &(&1[:type] == "tool_result")) do
      format_tool_result_items(blocks)
    else
      format_user_part_items(blocks)
    end
  end

  defp format_tool_result_items(blocks) do
    blocks
    |> Enum.map(fn
      %{type: "tool_result", tool_use_id: tool_call_id, content: content} ->
        %{"type" => "function_call_output", "call_id" => tool_call_id, "output" => content}

      _other ->
        nil
    end)
    |> Enum.reject(&is_nil/1)
  end

  defp format_user_part_items(blocks) do
    case blocks |> Enum.map(&format_user_content_block/1) |> Enum.reject(&is_nil/1) do
      [] -> []
      parts -> [%{"role" => "user", "content" => parts}]
    end
  end

  defp format_user_content_block(%{type: "text", text: text}) do
    %{"type" => "input_text", "text" => text}
  end

  defp format_user_content_block(%{type: "image", mime_type: mime_type, data: data}) do
    %{"type" => "input_image", "image_url" => "data:#{mime_type};base64,#{data}"}
  end

  defp format_user_content_block(%{type: "image", url: url}) when is_binary(url) do
    if HTTP.public_http_url?(url) do
      %{"type" => "input_image", "image_url" => url}
    else
      unsupported_media_notice("image")
    end
  end

  defp format_user_content_block(%{type: type, mime_type: mime_type})
       when type in ["audio", "video"] do
    unsupported_media_notice(mime_type)
  end

  defp format_user_content_block(%{type: "document", mime_type: mime_type, data: data} = block)
       when is_binary(mime_type) and is_binary(data) do
    %{
      "type" => "input_file",
      "filename" => block[:filename] || block[:title] || default_document_filename(mime_type),
      "file_data" => "data:#{mime_type};base64,#{data}"
    }
  end

  defp format_user_content_block(%{type: "document", file_id: file_id})
       when is_binary(file_id) do
    %{"type" => "input_file", "file_id" => file_id}
  end

  defp format_user_content_block(%{type: "document", uri: uri} = block) when is_binary(uri) do
    if HTTP.public_http_url?(uri) do
      %{"type" => "input_file", "file_url" => uri}
    else
      unsupported_media_notice(Map.get(block, :mime_type, "document"))
    end
  end

  defp format_user_content_block(%{type: "document", mime_type: mime_type}) do
    unsupported_media_notice(mime_type)
  end

  defp format_user_content_block(_block), do: nil

  defp default_document_filename("application/pdf"), do: "document.pdf"
  defp default_document_filename("text/plain"), do: "document.txt"
  defp default_document_filename("text/markdown"), do: "document.md"
  defp default_document_filename("text/csv"), do: "document.csv"
  defp default_document_filename(_mime_type), do: "document"

  defp format_assistant_block(%{type: "text", text: text} = block, _stateless?)
       when is_binary(text) and text != "" do
    [
      HTTP.maybe_put_unless_empty_list(
        %{"role" => "assistant", "content" => text},
        "phase",
        block[:phase]
      )
    ]
  end

  defp format_assistant_block(%{type: "tool_use"} = block, _stateless?) do
    [format_assistant_function_call_item(block)]
  end

  defp format_assistant_block(%{type: type, raw: raw}, true)
       when type in ["reasoning", "output_item"] and is_map(raw) do
    [raw]
  end

  defp format_assistant_block(_block, _stateless?), do: []

  defp unsupported_media_notice(mime_type) do
    %{
      "type" => "input_text",
      "text" => "[Unsupported media type for OpenAI provider: #{mime_type}]"
    }
  end

  defp format_tool_def(%{name: name, description: desc, input_schema: schema} = def_map) do
    tool = %{
      "type" => "function",
      "name" => name,
      "description" => desc,
      "parameters" => Provider.stringify_keys(schema)
    }

    if Map.get(def_map, :strict) == true, do: Map.put(tool, "strict", true), else: tool
  end

  defp format_assistant_function_call_item(%{id: id, name: name, input: input}) do
    %{
      "type" => "function_call",
      "call_id" => id,
      "name" => name,
      "arguments" => Jason.encode!(input)
    }
  end
end
