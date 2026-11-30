defmodule Alloy.Provider.Gemini.Response do
  @moduledoc false
  # Response and candidate part decoding for Alloy.Provider.Gemini and
  # Alloy.Provider.Gemini.Stream.

  alias Alloy.Internal.Sanitize
  alias Alloy.{Message, Provider}
  alias Alloy.Provider.{Error, HTTP}

  # finishReason values, from ai.google.dev/api/generate-content#FinishReason.
  # Content filters and policy blocks: the output must not be used.
  @refusal_reasons ~w(SAFETY RECITATION LANGUAGE BLOCKLIST PROHIBITED_CONTENT SPII
                      IMAGE_SAFETY IMAGE_PROHIBITED_CONTENT IMAGE_RECITATION IMAGE_OTHER
                      ESCALATION PUP_LIMITED_DISABLED)
  # The model produced output that cannot be used; sampling again usually
  # succeeds, so these are retried like a server error.
  @generation_errors ~w(MALFORMED_FUNCTION_CALL MALFORMED_RESPONSE UNEXPECTED_TOOL_CALL
                        TOO_MANY_TOOL_CALLS NO_IMAGE)
  @error_finish_reasons @generation_errors ++ ["MISSING_THOUGHT_SIGNATURE"]

  @spec error_finish_reasons() :: [String.t()]
  def error_finish_reasons, do: @error_finish_reasons

  # Prioritize explicit in-band API errors before candidate parsing so a real
  # error payload is never masked by missing or malformed sibling candidates.
  @spec parse(map()) :: {:ok, Provider.completion_response()} | {:error, Error.t()}
  def parse(%{"error" => error}) when is_map(error) or is_binary(error),
    do: {:error, Error.from_body(%{"error" => error})}

  def parse(%{"candidates" => [candidate | _]} = resp) when is_map(candidate) do
    with {:ok, blocks} <- extract_candidate_blocks(candidate) do
      respond(blocks, candidate, resp)
    end
  end

  def parse(%{"candidates" => [_non_map | _]}) do
    {:error, %Error{kind: :protocol_error, message: "Malformed candidate in Gemini response"}}
  end

  def parse(%{"candidates" => candidates})
      when candidates != nil and not is_list(candidates) do
    {:error, %Error{kind: :protocol_error, message: "Malformed candidates in Gemini response"}}
  end

  def parse(%{"promptFeedback" => %{"blockReason" => _}} = resp),
    do: prompt_blocked(resp)

  def parse(other) do
    {:error,
     %Error{
       kind: :unknown,
       message: "Unexpected Gemini response payload: #{Sanitize.inspect_bounded(other)}"
     }}
  end

  @spec respond([Message.content_block()], map(), map()) ::
          {:ok, Provider.completion_response()} | {:error, Error.t()}
  def respond(_blocks, %{"finishReason" => reason} = candidate, _resp)
      when reason in @generation_errors,
      do: {:error, generation_error(:server_error, reason, candidate)}

  def respond(
        _blocks,
        %{"finishReason" => "MISSING_THOUGHT_SIGNATURE" = reason} = candidate,
        _resp
      ),
      do: {:error, generation_error(:invalid_request, reason, candidate)}

  def respond(blocks, candidate, resp) do
    {:ok,
     %{
       stop_reason: stop_reason(candidate["finishReason"], blocks),
       messages: [%Message{role: :assistant, content: blocks}],
       usage: parse_usage(resp["usageMetadata"] || %{}),
       response_metadata: build_response_metadata(resp, candidate)
     }}
  end

  # The API returns no candidates only when the prompt itself was blocked.
  @spec prompt_blocked(map()) :: {:ok, Provider.completion_response()}
  def prompt_blocked(%{"promptFeedback" => %{"blockReason" => _} = feedback} = resp) do
    stop_details = Map.take(feedback, ["blockReason", "safetyRatings"])

    {:ok,
     %{
       stop_reason: :refusal,
       messages: [],
       usage: parse_usage(resp["usageMetadata"] || %{}),
       response_metadata: Map.put(build_response_metadata(resp, %{}), :stop_details, stop_details)
     }}
  end

  @spec extract_candidate_blocks(map()) :: {:ok, [Message.content_block()]} | {:error, Error.t()}
  def extract_candidate_blocks(candidate) do
    case Map.fetch(candidate, "content") do
      :error ->
        {:ok, []}

      {:ok, nil} ->
        {:ok, []}

      {:ok, content} when is_map(content) ->
        extract_content_parts(content)

      {:ok, _invalid} ->
        {:error, %Error{kind: :protocol_error, message: "Malformed content in Gemini candidate"}}
    end
  end

  defp generation_error(kind, reason, candidate) do
    %Error{
      kind: kind,
      type: reason,
      message: candidate["finishMessage"] || "Gemini stopped without a usable response"
    }
  end

  defp extract_content_parts(content) do
    case Map.fetch(content, "parts") do
      :error ->
        {:ok, []}

      {:ok, nil} ->
        {:ok, []}

      {:ok, parts} when is_list(parts) ->
        HTTP.map_ok(parts, &parse_content_part/1)

      {:ok, _invalid} ->
        {:error,
         %Error{kind: :protocol_error, message: "Malformed parts in Gemini candidate content"}}
    end
  end

  defp parse_content_part(%{"text" => text, "thought" => true} = part) when is_binary(text) do
    {:ok,
     %{type: "thinking", thinking: text}
     |> HTTP.maybe_put_unless_empty_map(:signature, part["thoughtSignature"])}
  end

  defp parse_content_part(%{"text" => text} = part) when is_binary(text) do
    {:ok,
     %{type: "text", text: text}
     |> HTTP.maybe_put_unless_empty_map(:signature, part["thoughtSignature"])}
  end

  defp parse_content_part(%{"functionCall" => %{"name" => name} = call} = part)
       when is_binary(name) and name != "" do
    id =
      case call["id"] do
        id when is_binary(id) and id != "" -> id
        _ -> generated_tool_call_id(name)
      end

    case Map.get(call, "args") do
      nil ->
        {:ok,
         %{type: "tool_use", id: id, name: name, input: %{}}
         |> HTTP.maybe_put_unless_empty_map(:signature, part["thoughtSignature"])}

      args when is_map(args) ->
        {:ok,
         %{type: "tool_use", id: id, name: name, input: args}
         |> HTTP.maybe_put_unless_empty_map(:signature, part["thoughtSignature"])}

      _invalid ->
        {:error,
         %Error{kind: :protocol_error, message: "Malformed functionCall args in Gemini response"}}
    end
  end

  defp parse_content_part(%{"functionCall" => _invalid}) do
    {:error, %Error{kind: :protocol_error, message: "Malformed functionCall in Gemini response"}}
  end

  defp parse_content_part(%{"inlineData" => %{"mimeType" => mime_type, "data" => data}})
       when is_binary(mime_type) and is_binary(data) do
    block =
      case String.split(mime_type, "/", parts: 2) do
        ["image", _] -> %{type: "image", mime_type: mime_type, data: data}
        ["audio", _] -> %{type: "audio", mime_type: mime_type, data: data}
        ["video", _] -> %{type: "video", mime_type: mime_type, data: data}
        _ -> %{type: "binary", mime_type: mime_type, data: data}
      end

    {:ok, block}
  end

  defp parse_content_part(%{"fileData" => %{"mimeType" => mime_type, "fileUri" => uri}})
       when is_binary(mime_type) and is_binary(uri) do
    {:ok, %{type: "document", mime_type: mime_type, uri: uri}}
  end

  defp parse_content_part(part)
       when is_map(part) and
              (is_map_key(part, "executableCode") or is_map_key(part, "codeExecutionResult") or
                 is_map_key(part, "toolCall") or is_map_key(part, "toolResponse")) do
    {:ok, %{type: "gemini_part", raw: part}}
  end

  defp parse_content_part(part) when is_map(part) do
    {:ok, %{type: "unknown"} |> Map.merge(part)}
  end

  defp parse_content_part(_invalid) do
    {:error, %Error{kind: :protocol_error, message: "Malformed part in Gemini candidate content"}}
  end

  defp build_response_metadata(resp, candidate) do
    %{}
    |> HTTP.maybe_put_unless_empty_map(:finish_reason, candidate["finishReason"])
    |> HTTP.maybe_put_unless_empty_map(:finish_message, candidate["finishMessage"])
    |> HTTP.maybe_put_unless_empty_map(:prompt_feedback, resp["promptFeedback"])
    |> HTTP.maybe_put_unless_empty_map(
      :grounding_metadata,
      candidate["groundingMetadata"] || resp["groundingMetadata"]
    )
    |> HTTP.maybe_put_unless_empty_map(:stop_details, refusal_details(candidate))
  end

  # Like every provider, the API's own fields with its own (string) keys.
  defp refusal_details(%{"finishReason" => reason} = candidate) when reason in @refusal_reasons,
    do: Map.take(candidate, ["finishReason", "finishMessage", "safetyRatings"])

  defp refusal_details(_candidate), do: nil

  # A truncated tool call stays :max_tokens: the loop must not run it.
  defp stop_reason("MAX_TOKENS", _blocks), do: :max_tokens
  defp stop_reason(reason, _blocks) when reason in @refusal_reasons, do: :refusal

  defp stop_reason(_reason, blocks) do
    if Enum.any?(blocks, &match?(%{type: "tool_use"}, &1)), do: :tool_use, else: :end_turn
  end

  # Alloy follows Anthropic's usage semantics, where input_tokens excludes
  # cache reads, so input + cache reads + output is everything billed.
  # Gemini's promptTokenCount already includes cachedContentTokenCount, so
  # the cached part is moved out of input. toolUsePromptTokenCount (results
  # of built-in tools such as URL context or code execution, fed back to the
  # model) is reported apart from the prompt but billed as input. Thinking
  # tokens are billed as output, yet candidatesTokenCount leaves them out.
  defp parse_usage(usage) when is_map(usage) do
    cached = HTTP.non_neg_int(usage["cachedContentTokenCount"])

    %{
      input_tokens:
        max(HTTP.non_neg_int(usage["promptTokenCount"]) - cached, 0) +
          HTTP.non_neg_int(usage["toolUsePromptTokenCount"]),
      output_tokens:
        HTTP.non_neg_int(usage["candidatesTokenCount"]) +
          HTTP.non_neg_int(usage["thoughtsTokenCount"]),
      cache_creation_input_tokens: 0,
      cache_read_input_tokens: cached
    }
  end

  defp parse_usage(_usage), do: parse_usage(%{})

  defp generated_tool_call_id(name) do
    "gemini_call_#{name}_#{System.unique_integer([:positive])}"
  end
end
