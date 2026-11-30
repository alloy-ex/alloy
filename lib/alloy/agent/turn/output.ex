defmodule Alloy.Agent.Turn.Output do
  @moduledoc false
  # Provider request config assembly, refusal detection, and structured output
  # decoding for Alloy.Agent.Turn.

  alias Alloy.Agent.State
  alias Alloy.{Message, OutputSchema}

  @spec build_provider_config(State.t()) :: map()
  def build_provider_config(%State{config: config, provider_state: provider_state}) do
    config.provider_config
    |> Map.put(:system_prompt, config.system_prompt)
    |> Map.put(:provider_state, provider_state)
    |> maybe_enable_code_execution(config.provider, config.code_execution)
    |> maybe_put_output_schema(config.output_schema)
    |> maybe_put_reasoning(config.reasoning)
  end

  @spec maybe_record_refusal_output_error(State.t(), String.t()) :: State.t()
  def maybe_record_refusal_output_error(%State{config: %{output_schema: nil}} = state, _reason),
    do: state

  def maybe_record_refusal_output_error(state, reason) do
    State.merge_run_metadata(state, %{
      output_error: %{kind: :refusal, message: reason, decoded: nil}
    })
  end

  @spec refusal_response?([Message.t()]) :: boolean()
  def refusal_response?(new_msgs) do
    new_msgs |> last_assistant_message() |> refusal_message?()
  end

  @spec structured_output_refusal?(State.t(), [Message.t()]) :: boolean()
  def structured_output_refusal?(%State{config: %{output_schema: nil}}, _new_msgs), do: false
  def structured_output_refusal?(%State{run_metadata: %{final_tool: _}}, _new_msgs), do: false
  def structured_output_refusal?(_state, new_msgs), do: refusal_response?(new_msgs)

  @spec decode_structured_output(State.t(), [Message.t()]) ::
          {:ok, State.t()} | {:error, State.t(), String.t()}
  def decode_structured_output(%State{config: %{output_schema: nil}} = state, _new_msgs),
    do: {:ok, state}

  def decode_structured_output(%State{run_metadata: %{final_tool: _}} = state, _new_msgs),
    do: {:ok, state}

  def decode_structured_output(%State{config: %{output_schema: spec}} = state, new_msgs) do
    text = new_msgs |> last_assistant_message() |> raw_assistant_text()
    handle_decoded_output(state, OutputSchema.decode_and_validate(text, spec))
  end

  defp maybe_put_reasoning(provider_config, nil), do: provider_config

  defp maybe_put_reasoning(provider_config, reasoning) do
    Map.put_new(provider_config, :reasoning, reasoning)
  end

  # Top-level :code_execution enables Anthropic-compatible server code execution
  # while excluding Gemini (whose :code_execution opt is configured explicitly in
  # provider config to avoid silently changing Gemini runs).
  defp maybe_enable_code_execution(provider_config, Alloy.Provider.Gemini, _flag),
    do: provider_config

  defp maybe_enable_code_execution(provider_config, _provider, true),
    do: Map.put(provider_config, :code_execution, true)

  defp maybe_enable_code_execution(provider_config, _provider, false), do: provider_config

  defp maybe_put_output_schema(provider_config, nil),
    do: Map.delete(provider_config, :output_schema)

  defp maybe_put_output_schema(provider_config, %OutputSchema{} = spec),
    do: Map.put(provider_config, :output_schema, spec)

  defp maybe_put_output_schema(provider_config, raw),
    do: Map.put(provider_config, :output_schema, OutputSchema.normalize!(raw))

  defp handle_decoded_output(state, {:error, %{kind: :invalid_schema, message: message} = error}) do
    {:error, State.merge_run_metadata(state, %{output_error: error}), message}
  end

  defp handle_decoded_output(%State{stop_reason: :max_tokens} = state, result) do
    {detail, decoded} =
      case result do
        {:ok, value} -> {"", value}
        {:error, %{message: reason, decoded: value}} -> {" (#{reason})", value}
      end

    message = "Structured output was truncated at :max_tokens#{detail}"
    error = %{kind: :truncated, message: message, decoded: decoded}
    {:error, State.merge_run_metadata(state, %{output_error: error}), message}
  end

  defp handle_decoded_output(state, {:ok, decoded}) do
    {:ok, State.merge_run_metadata(state, %{output: decoded})}
  end

  defp handle_decoded_output(state, {:error, %{message: message} = error}) do
    {:error, State.merge_run_metadata(state, %{output_error: error}), message}
  end

  defp last_assistant_message(messages) do
    case List.last(messages) do
      %Message{role: :assistant} = msg -> msg
      _ -> nil
    end
  end

  defp refusal_message?(%Message{content: blocks}) when is_list(blocks) do
    Enum.any?(blocks, &match?(%{refusal: true}, &1))
  end

  defp refusal_message?(_other), do: false

  # Join text blocks with "" (not "\n" like Message.text/1) so JSON strings
  # split across multiple text blocks (e.g. Gemini thought-signature chunks)
  # do not gain an illegal raw newline inside a JSON string literal. Returns
  # nil when the final assistant message has no text content so decode reports
  # :missing_text instead of "unexpected end of input".
  defp raw_assistant_text(nil), do: nil
  defp raw_assistant_text(%Message{content: ""}), do: nil
  defp raw_assistant_text(%Message{content: content}) when is_binary(content), do: content

  defp raw_assistant_text(%Message{content: blocks}) when is_list(blocks) do
    joined =
      Enum.map_join(blocks, "", fn
        %{type: "text", text: text} when is_binary(text) -> text
        _other -> ""
      end)

    if joined == "", do: nil, else: joined
  end
end
