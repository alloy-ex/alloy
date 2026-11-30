defmodule Alloy.Message.Normalize do
  @moduledoc false
  # Cross-origin message normalization and origin-scoped file block attribution
  # for Alloy.Message. Pattern-matches `%{__struct__: Alloy.Message}` instead of
  # `%Alloy.Message{}` to avoid a compile-time dependency cycle with Alloy.Message.

  alias Alloy.Provider.HTTP

  # Blocks every provider can read. Anything else in another provider's
  # message is that provider's own (signed reasoning, raw items, server tool
  # records) and cannot be sent to a different one.
  @portable_blocks ["text", "tool_use", "image", "audio", "video", "document"]

  # Signatures bind a block to the model that produced it.
  @signature_keys [:signature, :thought_signature]

  # Anthropic accepts tool-use ids matching ^[a-zA-Z0-9_-]+$; OpenAI accepts
  # at most 64 characters. Kimi, for one, uses ids like "functions.read:0".
  @portable_tool_id ~r/\A[a-zA-Z0-9_-]{1,64}\z/

  @spec attribute_file_blocks([Alloy.Message.t()], String.t(), module() | nil) ::
          [Alloy.Message.t()]
  def attribute_file_blocks(messages, origin_id, provider)
      when is_list(messages) and is_binary(origin_id) and is_atom(provider) do
    if Enum.any?(messages, &needs_file_attribution?(&1, provider)) do
      Enum.map(messages, &attribute_message_file_blocks(&1, origin_id, provider))
    else
      messages
    end
  end

  @spec normalize_for([Alloy.Message.t()], String.t()) :: [Alloy.Message.t()]
  def normalize_for(messages, target) when is_list(messages) and is_binary(target) do
    {messages, _renamed_ids} = Enum.flat_map_reduce(messages, %{}, &normalize(&1, &2, target))
    messages
  end

  defp attribute_message_file_blocks(
         %{__struct__: Alloy.Message, role: :user, origin: nil, content: blocks} = msg,
         origin_id,
         provider
       )
       when is_list(blocks) do
    %{msg | content: Enum.map(blocks, &attribute_file_block(&1, origin_id, provider))}
  end

  defp attribute_message_file_blocks(other, _origin_id, _provider), do: other

  defp attribute_file_block(block, origin_id, provider) do
    if attributable_file_block?(block, provider) and is_nil(Map.get(block, :origin)) do
      Map.put(block, :origin, origin_id)
    else
      block
    end
  end

  defp needs_file_attribution?(
         %{__struct__: Alloy.Message, role: :user, origin: nil, content: blocks},
         provider
       )
       when is_list(blocks) do
    Enum.any?(blocks, fn block ->
      attributable_file_block?(block, provider) and is_nil(Map.get(block, :origin))
    end)
  end

  defp needs_file_attribution?(_msg, _provider), do: false

  defp attributable_file_block?(%{type: "document", file_id: _}, _provider), do: true

  # Gemini File API URIs are recognizable by host/path and should only be bound
  # when running on Gemini (or when no provider context is given), so an
  # Anthropic/OpenAI primary with a Gemini fallback does not stamp them with the
  # non-Gemini origin.
  defp attributable_file_block?(block, provider)
       when provider in [nil, Alloy.Provider.Gemini],
       do: origin_scoped_file_block?(block)

  defp attributable_file_block?(_block, _provider), do: false

  # A same-origin (or unattributed) assistant message starts a new round with
  # no foreign ID renames, so later tool results reusing the same raw ID keep
  # their original pairing. Explicit block-level foreign `file_id` attachments
  # are still stripped so account-scoped file references never cross origins.
  defp normalize(
         %{__struct__: Alloy.Message, role: :assistant, origin: from, content: blocks} = message,
         _ids,
         target
       )
       when from in [nil, target] and is_list(blocks) do
    case strip_foreign_assistant_file_blocks(blocks, target) do
      {[], true} -> {[], %{}}
      {kept, _dropped?} -> {[%{message | content: kept}], %{}}
    end
  end

  defp normalize(
         %{__struct__: Alloy.Message, role: :assistant, origin: from} = message,
         _ids,
         target
       )
       when from in [nil, target],
       do: {[message], %{}}

  defp normalize(
         %{__struct__: Alloy.Message, role: :assistant, content: text} = message,
         _ids,
         _target
       )
       when is_binary(text),
       do: {[message], %{}}

  defp normalize(
         %{__struct__: Alloy.Message, role: :assistant, content: blocks} = message,
         _ids,
         _target
       ) do
    case Enum.flat_map_reduce(blocks, %{}, &foreign_block/2) do
      {[], ids} -> {[], ids}
      {blocks, ids} -> {[%{message | content: blocks}], ids}
    end
  end

  defp normalize(
         %{__struct__: Alloy.Message, role: :user, content: blocks} = message,
         ids,
         target
       )
       when is_list(blocks) do
    has_tool_results? = Enum.any?(blocks, &(is_map(&1) and &1[:type] == "tool_result"))

    {blocks, next_ids} =
      if map_size(ids) > 0 and has_tool_results? do
        {Enum.map(blocks, &rename_result(&1, ids)), ids}
      else
        {blocks, %{}}
      end

    blocks = strip_foreign_user_file_blocks(blocks, message.origin, target)
    {[%{message | content: blocks}], next_ids}
  end

  defp normalize(%{__struct__: Alloy.Message, role: :user} = message, _ids, _target),
    do: {[message], %{}}

  defp normalize(message, ids, _target), do: {[message], ids}

  defp strip_foreign_assistant_file_blocks(blocks, target) do
    if Enum.any?(blocks, &foreign_assistant_file_block?(&1, target)) do
      {Enum.reject(blocks, &foreign_assistant_file_block?(&1, target)), true}
    else
      {blocks, false}
    end
  end

  defp foreign_assistant_file_block?(block, target) when is_map(block) do
    block_origin = Map.get(block, :origin)
    origin_scoped_file_block?(block) and is_binary(block_origin) and block_origin != target
  end

  defp foreign_assistant_file_block?(_block, _target), do: false

  defp strip_foreign_user_file_blocks(blocks, msg_origin, target) do
    if Enum.any?(blocks, &foreign_user_file_block?(&1, msg_origin, target)) do
      Enum.map(blocks, &replace_foreign_user_file_block(&1, msg_origin, target))
    else
      blocks
    end
  end

  defp replace_foreign_user_file_block(block, msg_origin, target) do
    if foreign_user_file_block?(block, msg_origin, target) do
      %{type: "text", text: "[Omitted provider-specific file attachment]"}
    else
      block
    end
  end

  defp foreign_user_file_block?(block, msg_origin, target) when is_map(block) do
    if origin_scoped_file_block?(block) do
      eff_origin = Map.get(block, :origin) || msg_origin
      eff_origin != nil and eff_origin != target
    else
      false
    end
  end

  defp foreign_user_file_block?(_block, _msg_origin, _target), do: false

  defp origin_scoped_file_block?(%{type: "document", file_id: _}), do: true

  defp origin_scoped_file_block?(%{type: "document", uri: uri}),
    do: HTTP.provider_file_uri?(uri)

  defp origin_scoped_file_block?(%{type: "image", url: url}),
    do: HTTP.provider_file_uri?(url)

  defp origin_scoped_file_block?(_block), do: false

  defp foreign_block(%{type: "thinking", thinking: thinking}, ids) when is_binary(thinking) do
    case String.trim(thinking) do
      "" -> {[], ids}
      _text -> {[%{type: "text", text: thinking}], ids}
    end
  end

  defp foreign_block(%{type: "tool_use", id: id} = block, ids) when is_binary(id) do
    case portable_tool_id(id) do
      ^id -> {[Map.drop(block, @signature_keys)], ids}
      new_id -> {[%{Map.drop(block, @signature_keys) | id: new_id}], Map.put(ids, id, new_id)}
    end
  end

  # Blank text survives only for its signature, which is being removed, and
  # Anthropic rejects an empty text block.
  defp foreign_block(%{type: "text", text: text} = block, ids) when is_binary(text) do
    case String.trim(text) do
      "" -> {[], ids}
      _text -> {[Map.drop(block, @signature_keys)], ids}
    end
  end

  # Files API IDs and account-scoped provider file URIs belong strictly to the
  # provider account that uploaded them.
  defp foreign_block(%{type: type} = block, ids) when type in @portable_blocks do
    if origin_scoped_file_block?(block) do
      {[], ids}
    else
      {[Map.drop(block, @signature_keys)], ids}
    end
  end

  defp foreign_block(_block, ids), do: {[], ids}

  defp rename_result(%{type: "tool_result", tool_use_id: id} = block, ids) do
    case ids do
      %{^id => new_id} -> %{block | tool_use_id: new_id}
      _ids -> block
    end
  end

  defp rename_result(block, _ids), do: block

  # A rewritten id ends in a hash of the original, so two ids that sanitize
  # alike ("a.b", "a:b") stay distinct, and the same history always yields
  # the same bytes (Anthropic rejects thinking whose earlier history changed).
  defp portable_tool_id(id) do
    if Regex.match?(@portable_tool_id, id) do
      id
    else
      hash = :sha256 |> :crypto.hash(id) |> Base.encode16(case: :lower) |> binary_slice(0, 8)
      prefix = id |> String.replace(~r/[^a-zA-Z0-9_-]/, "_") |> binary_slice(0, 55)
      prefix <> "_" <> hash
    end
  end
end
