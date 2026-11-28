defmodule Alloy.ModelMetadata do
  @moduledoc """
  Minimal default `Alloy.ModelCatalog` implementation.

  `context_window/1` returns `nil` for all models (and `Alloy.ModelCatalog.info/2`
  likewise returns `context_window: nil` with this catalog). `default_context_window/0`
  returns `200_000`, which `Alloy.Agent.Config` uses as the fallback budget when
  no explicit `:max_tokens`, `:model_metadata_overrides`, or custom
  `:model_catalog` supplies a context window.

  For vendor-specific context windows, output limits, capability flags, or
  pricing, implement `Alloy.ModelCatalog` (for example backed by
  [`llm_db`](https://hex.pm/packages/llm_db) — see
  `docs/recipes/llm-db-catalog.md`) and pass it via `:model_catalog`.
  """

  @behaviour Alloy.ModelCatalog

  @type override_entry ::
          pos_integer()
          | %{
              required(:limit) => pos_integer(),
              optional(:suffix_patterns) => [String.t() | Regex.t()]
            }

  @type overrides ::
          %{optional(String.t()) => override_entry()} | [{String.t(), override_entry()}]

  @default_limit 200_000

  @doc """
  Returns `nil` — the minimal built-in catalog does not embed a static table
  of vendor model IDs.

  Implement `Alloy.ModelCatalog` or pass `:model_metadata_overrides` /
  `:max_tokens` for per-model context windows.
  """
  @impl Alloy.ModelCatalog
  @spec context_window(String.t()) :: nil
  def context_window(model_name) when is_binary(model_name), do: nil

  @doc """
  Returns the context window for `model_name` from `overrides`, or `nil` when
  no override matches.

  `overrides` may provide exact-model or suffix-pattern overrides as either:

  - `%{"model-name" => 1_000_000}`
  - `%{"model-name" => %{limit: 1_000_000, suffix_patterns: ["", ~r/^-\d+$/]}}`
  """
  @spec context_window(String.t(), overrides()) :: pos_integer() | nil
  def context_window(model_name, overrides) when is_binary(model_name) do
    override_window(model_name, overrides)
  end

  @doc """
  Returns the context window for `model_name` from `overrides` alone.

  Used to apply `:model_metadata_overrides` ahead of any `Alloy.ModelCatalog`
  implementation. Returns `nil` when no override matches.
  """
  @spec override_window(String.t(), overrides()) :: pos_integer() | nil
  def override_window(model_name, overrides)
      when is_binary(model_name) and (is_map(overrides) or is_list(overrides)) do
    Enum.find_value(overrides, &override_limit(&1, model_name))
  end

  def override_window(model_name, _overrides) when is_binary(model_name), do: nil

  @doc """
  Returns the default fallback context window (`200_000` tokens) for unknown
  models.
  """
  @impl Alloy.ModelCatalog
  @spec default_context_window() :: pos_integer()
  def default_context_window, do: @default_limit

  defp override_limit({name, limit}, model_name) when is_integer(limit) do
    override_limit({name, %{limit: limit}}, model_name)
  end

  defp override_limit({name, override}, model_name) when is_binary(name) and is_list(override) do
    override_limit({name, Map.new(override)}, model_name)
  end

  defp override_limit({name, %{limit: limit} = override}, model_name)
       when is_binary(name) and is_integer(limit) and limit > 0 do
    if override_matches?(name, suffix_patterns(override), model_name), do: limit
  end

  defp override_limit(_entry, _model_name), do: nil

  defp suffix_patterns(%{suffix_patterns: patterns}) when is_list(patterns), do: patterns
  defp suffix_patterns(_override), do: [""]

  defp override_matches?(name, suffixes, model_name) do
    size = byte_size(name)

    case model_name do
      <<^name::binary-size(^size), suffix::binary>> ->
        Enum.any?(suffixes, &suffix_matches?(&1, suffix))

      _ ->
        false
    end
  end

  defp suffix_matches?(pattern, suffix) when is_binary(pattern), do: pattern == suffix
  defp suffix_matches?(%Regex{} = pattern, suffix), do: Regex.match?(pattern, suffix)
end
