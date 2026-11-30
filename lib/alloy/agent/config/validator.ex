defmodule Alloy.Agent.Config.Validator do
  @moduledoc false
  # Option, provider, middleware, and compaction validation helpers for
  # Alloy.Agent.Config.

  alias Alloy.Context.Compactor
  alias Alloy.Internal.Sanitize

  @options [
    :tool_concurrency,
    :tool_validation,
    :stop_after_tool,
    :output_schema,
    :reasoning,
    :cancel_token,
    :steering,
    :follow_up,
    :provider,
    :tools,
    :system_prompt,
    :max_turns,
    :max_tokens,
    :max_retries,
    :retry_backoff_ms,
    :timeout_ms,
    :tool_timeout,
    :middleware,
    :compaction,
    :working_directory,
    :context,
    :on_compaction,
    :fallback_providers,
    :code_execution,
    :model_metadata_overrides,
    :model_catalog,
    :until_tool
  ]

  @runtime_options [:pubsub, :subscribe, :max_pending, :on_shutdown]

  @compaction_keys [
    :reserve_tokens,
    :keep_recent_tokens,
    :fallback,
    :clear_tool_results,
    :keep_recent_tool_results,
    :summary_system_prompt,
    :summary_prompt
  ]
  @compaction_keys_by_name Map.new(@compaction_keys, &{Atom.to_string(&1), &1})

  # A misspelt or removed option used to be ignored silently, which hides
  # mistakes such as a budget or tool list that never applies.
  @spec validate_option_names!(keyword()) :: :ok
  def validate_option_names!(opts) do
    case opts |> Keyword.drop(@options) |> Keyword.keys() |> Enum.uniq() do
      [] -> :ok
      unknown -> raise ArgumentError, unknown_options_message(unknown)
    end
  end

  @spec parse_provider(term()) :: {module(), map()}
  def parse_provider(entry) do
    {mod, cfg} = parse_provider_entry(entry, "provider", [])
    {mod, prepare_provider_config!(cfg, mod)}
  end

  @spec validate_fallback_providers!(term()) :: [{module(), map()}]
  def validate_fallback_providers!(value) do
    require_opt_shape!(is_list(value), value, "fallback_providers must be a list")
    |> Enum.map(&parse_fallback_provider/1)
  end

  @spec validate_middleware!(term()) :: [module()]
  def validate_middleware!(value) do
    require_opt_shape!(
      is_list(value) and Enum.all?(value, &valid_module_atom?/1),
      value,
      "middleware must be a list of module atoms"
    )
  end

  # Default compaction budgets the inputs prepared by caller middleware.
  # Explicitly listing the compactor preserves the caller's chosen order.
  @spec resolve_middleware([module()], term()) :: [module()]
  def resolve_middleware(middleware, false) do
    if Compactor in middleware do
      raise ArgumentError,
            "compaction: false conflicts with Alloy.Context.Compactor in :middleware; " <>
              "remove one of them"
    end

    middleware
  end

  def resolve_middleware(middleware, _compaction) do
    if Compactor in middleware, do: middleware, else: middleware ++ [Compactor]
  end

  @spec normalize_model_metadata_overrides(term()) :: map()
  def normalize_model_metadata_overrides(overrides) when is_map(overrides), do: overrides

  def normalize_model_metadata_overrides(overrides) when is_list(overrides),
    do: Map.new(overrides)

  def normalize_model_metadata_overrides(_), do: %{}

  @spec resolve_compaction(term(), pos_integer()) :: {map(), map()}
  def resolve_compaction(raw_compaction, max_tokens) do
    compaction = normalize_compaction(raw_compaction)

    explicit = %{
      reserve_tokens: Map.has_key?(compaction, :reserve_tokens),
      keep_recent_tokens: Map.has_key?(compaction, :keep_recent_tokens)
    }

    fallback = Map.get(compaction, :fallback, :truncate)
    clear_tool_results = Map.get(compaction, :clear_tool_results, true)

    summary_system_prompt =
      Map.get(compaction, :summary_system_prompt, Compactor.default_summary_system_prompt())

    summary_prompt = Map.get(compaction, :summary_prompt, Compactor.default_summary_prompt())

    resolved = %{
      reserve_tokens:
        if(explicit.reserve_tokens,
          do: validate_pos_integer!(compaction.reserve_tokens, :reserve_tokens),
          else: default_reserve_tokens(max_tokens)
        ),
      keep_recent_tokens:
        if(explicit.keep_recent_tokens,
          do: validate_pos_integer!(compaction.keep_recent_tokens, :keep_recent_tokens),
          else: default_keep_recent_tokens(max_tokens)
        ),
      fallback:
        require_opt!(fallback == :truncate, fallback, "compaction fallback must be :truncate"),
      clear_tool_results:
        require_opt!(
          is_boolean(clear_tool_results),
          clear_tool_results,
          "clear_tool_results must be a boolean"
        ),
      keep_recent_tool_results:
        compaction
        |> Map.get(:keep_recent_tool_results, 3)
        |> validate_non_neg_integer!(:keep_recent_tool_results),
      summary_system_prompt:
        require_opt!(
          is_binary(summary_system_prompt),
          summary_system_prompt,
          "summary_system_prompt must be a string"
        ),
      summary_prompt:
        require_opt!(is_binary(summary_prompt), summary_prompt, "summary_prompt must be a string")
    }

    {resolved, explicit}
  end

  @spec update_compaction_for_budget(map(), map(), pos_integer()) :: map()
  def update_compaction_for_budget(compaction, explicit, max_tokens) do
    Map.merge(compaction, %{
      reserve_tokens:
        resolve_compaction_field(
          compaction.reserve_tokens,
          explicit.reserve_tokens,
          default_reserve_tokens(max_tokens)
        ),
      keep_recent_tokens:
        resolve_compaction_field(
          compaction.keep_recent_tokens,
          explicit.keep_recent_tokens,
          default_keep_recent_tokens(max_tokens)
        ),
      summary_system_prompt:
        Map.get(compaction, :summary_system_prompt, Compactor.default_summary_system_prompt()),
      summary_prompt: Map.get(compaction, :summary_prompt, Compactor.default_summary_prompt())
    })
  end

  @spec require_opt!(boolean(), term(), String.t()) :: term()
  def require_opt!(true, value, _msg), do: value

  def require_opt!(false, value, msg),
    do: raise(ArgumentError, "#{msg}, got: #{Sanitize.inspect_bounded(value)}")

  @spec require_opt_shape!(boolean(), term(), String.t()) :: term()
  def require_opt_shape!(true, value, _msg), do: value

  def require_opt_shape!(false, value, msg),
    do: raise(ArgumentError, "#{msg}, got: #{Sanitize.shape_summary(value)}")

  @spec validate_timeout_ms!(term()) :: pos_integer() | :infinity
  def validate_timeout_ms!(:infinity), do: :infinity

  def validate_timeout_ms!(value) do
    require_opt!(
      is_integer(value) and value > 0,
      value,
      "timeout_ms must be a positive integer or :infinity"
    )
  end

  @spec validate_pos_integer!(term(), atom()) :: pos_integer()
  def validate_pos_integer!(value, field),
    do:
      require_opt!(is_integer(value) and value > 0, value, "#{field} must be a positive integer")

  @spec validate_non_neg_integer!(term(), atom()) :: non_neg_integer()
  def validate_non_neg_integer!(value, field) do
    require_opt!(
      is_integer(value) and value >= 0,
      value,
      "#{field} must be a non-negative integer"
    )
  end

  @spec validate_non_empty_string!(term(), atom()) :: String.t()
  def validate_non_empty_string!(value, field) do
    require_opt!(
      is_binary(value) and byte_size(value) > 0,
      value,
      "#{field} must be a nonempty string"
    )
  end

  @spec validate_optional_non_empty_string!(term(), String.t()) :: String.t() | nil
  def validate_optional_non_empty_string!(nil, _msg), do: nil

  def validate_optional_non_empty_string!(value, msg),
    do: require_opt!(is_binary(value) and byte_size(value) > 0, value, msg)

  @spec validate_tool_concurrency!(term()) :: pos_integer() | nil
  def validate_tool_concurrency!(nil), do: nil

  def validate_tool_concurrency!(value) do
    require_opt!(
      is_integer(value) and value > 0,
      value,
      "tool_concurrency must be a positive integer"
    )
  end

  defp valid_module_atom?(mod), do: is_atom(mod) and not is_nil(mod) and not is_boolean(mod)

  defp unknown_options_message(unknown) do
    case Enum.filter(unknown, &(&1 in @runtime_options)) do
      [] ->
        "unknown options #{inspect(unknown)}. Valid options: #{inspect(@options)} " <>
          "(Alloy.run/2 and Alloy.stream/3 also take :messages and :on_event)."

      runtime ->
        "#{inspect(runtime)} belong to the agent server, which moved to the " <>
          "alloy_agent package; pass them to AlloyAgent.start_link/1. " <>
          "All unknown options: #{inspect(unknown)}"
    end
  end

  defp parse_fallback_provider(entry) do
    {mod, cfg} = parse_provider_entry(entry, "fallback provider", %{})
    {mod, prepare_provider_config!(cfg, mod)}
  end

  defp prepare_provider_config!(provider_config, provider_mod) do
    provider_config
    |> normalize_provider_config()
    |> reject_misplaced_options!()
    |> validate_provider_auth!(provider_mod)
    |> validate_provider_reasoning!()
  end

  defp parse_provider_entry({mod, cfg}, _label, _default)
       when is_atom(mod) and not is_nil(mod) and not is_boolean(mod) and
              (is_list(cfg) or is_map(cfg)),
       do: {mod, cfg}

  defp parse_provider_entry(mod, _label, default)
       when is_atom(mod) and not is_nil(mod) and not is_boolean(mod),
       do: {mod, default}

  defp parse_provider_entry(other, label, _default) do
    raise ArgumentError,
          "#{label} must be a module or {module, config} tuple, " <>
            "got: #{format_invalid_provider(other)}"
  end

  defp format_invalid_provider({mod, _config}), do: "{#{Sanitize.shape_summary(mod)}, ...}"
  defp format_invalid_provider(other), do: Sanitize.shape_summary(other)

  defp normalize_provider_config(config) when is_map(config), do: config
  defp normalize_provider_config(config) when is_list(config), do: Map.new(config)

  defp reject_misplaced_options!(provider_config) do
    if Map.has_key?(provider_config, :output_schema) or
         Map.has_key?(provider_config, "output_schema") do
      raise ArgumentError,
            "pass :output_schema as a top-level Alloy.run/2 option, not inside provider config"
    end

    provider_config
  end

  defp validate_provider_auth!(provider_config, provider) do
    case Map.get(provider_config, :api_key) do
      fun when is_function(fun, 0) ->
        require_origin_key!(
          provider_config,
          provider,
          "uses a function :api_key and must also set a non-empty string " <>
            ":origin_key for account isolation"
        )

      fun when is_function(fun) ->
        raise ArgumentError,
              "provider #{inspect(provider)} :api_key callback must be a 0-arity function"

      _other ->
        validate_bearer_or_optional_origin_key!(provider_config, provider)
    end
  end

  defp validate_bearer_or_optional_origin_key!(provider_config, provider) do
    if Map.get(provider_config, :auth_scheme) == :bearer do
      require_origin_key!(
        provider_config,
        provider,
        "uses auth_scheme: :bearer and must also set a non-empty string " <>
          ":origin_key so rotating bearer tokens preserve account provenance"
      )
    else
      validate_optional_origin_key!(provider_config, provider)
    end
  end

  defp validate_optional_origin_key!(provider_config, provider) do
    case Map.fetch(provider_config, :origin_key) do
      :error ->
        provider_config

      {:ok, nil} ->
        provider_config

      {:ok, key} when is_binary(key) and byte_size(key) > 0 ->
        provider_config

      {:ok, _invalid} ->
        raise ArgumentError,
              "provider #{inspect(provider)} :origin_key must be a non-empty string when set"
    end
  end

  defp validate_provider_reasoning!(provider_config) do
    case Map.fetch(provider_config, :reasoning) do
      :error ->
        provider_config

      {:ok, value} ->
        Map.put(provider_config, :reasoning, Alloy.Provider.normalize_reasoning!(value))
    end
  end

  defp require_origin_key!(provider_config, provider, detail) do
    origin_key = Map.get(provider_config, :origin_key)

    unless is_binary(origin_key) and byte_size(origin_key) > 0 do
      raise ArgumentError, "provider #{inspect(provider)} #{detail}"
    end

    provider_config
  end

  defp normalize_compaction(nil), do: %{}
  defp normalize_compaction(false), do: %{}

  defp normalize_compaction(compaction) when is_map(compaction),
    do: normalize_compaction_map(compaction)

  defp normalize_compaction(compaction) when is_list(compaction),
    do: normalize_compaction_map(Map.new(compaction))

  defp normalize_compaction(other) do
    raise ArgumentError,
          "compaction must be a keyword list or map, got: #{Sanitize.inspect_bounded(other)}"
  end

  defp normalize_compaction_map(map) do
    Map.new(map, fn {key, value} -> {compaction_key!(key), value} end)
  end

  # String keys are matched against the whitelist instead of converted, so
  # untrusted config cannot create atoms.
  defp compaction_key!(key) when key in @compaction_keys, do: key

  defp compaction_key!(key) do
    case Map.fetch(@compaction_keys_by_name, key) do
      {:ok, known} ->
        known

      :error ->
        raise ArgumentError, "unsupported compaction option: #{Sanitize.inspect_bounded(key)}"
    end
  end

  defp resolve_compaction_field(current_value, true, _default_value), do: current_value
  defp resolve_compaction_field(_current_value, false, default_value), do: default_value

  defp default_reserve_tokens(max_tokens), do: min(16_384, max(1, div(max_tokens, 10)))
  defp default_keep_recent_tokens(max_tokens), do: min(20_000, max(1, div(max_tokens, 8)))
end
