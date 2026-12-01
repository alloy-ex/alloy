defmodule Alloy.Agent.Config do
  @moduledoc """
  Configuration for an agent run.

  Built from the options passed to `Alloy.run/2`. Request inputs can be
  updated through `Alloy.Agent.State.prepare/2` in middleware.
  """

  alias Alloy.Agent.Config.Validator
  alias Alloy.Cancel
  alias Alloy.ModelMetadata
  alias Alloy.OutputSchema

  @type compaction :: %{
          optional(:summary_system_prompt) => String.t(),
          optional(:summary_prompt) => String.t(),
          reserve_tokens: pos_integer(),
          keep_recent_tokens: pos_integer(),
          fallback: :truncate,
          clear_tool_results: boolean(),
          keep_recent_tool_results: non_neg_integer()
        }

  @type t :: %__MODULE__{
          provider: module(),
          provider_config: map(),
          tools: [module() | Alloy.Tool.Inline.t()],
          system_prompt: String.t() | nil,
          max_turns: pos_integer(),
          max_tokens: pos_integer(),
          max_tokens_explicit?: boolean(),
          max_retries: non_neg_integer(),
          retry_backoff_ms: non_neg_integer(),
          timeout_ms: pos_integer() | :infinity,
          tool_timeout: pos_integer(),
          tool_concurrency: pos_integer() | nil,
          tool_validation: :required | :schema,
          stop_after_tool: String.t() | nil,
          output_schema: OutputSchema.t() | nil,
          reasoning: Alloy.Provider.normalized_reasoning() | nil,
          cancel_token: Cancel.t() | nil,
          steering: (Alloy.Agent.State.t() -> [Alloy.Message.t()]) | nil,
          follow_up: (Alloy.Agent.State.t() -> [Alloy.Message.t()]) | nil,
          middleware: [module()],
          compaction: compaction(),
          compaction_explicit: %{
            reserve_tokens: boolean(),
            keep_recent_tokens: boolean()
          },
          working_directory: String.t(),
          context: map(),
          on_compaction: (list(), Alloy.Agent.State.t() -> any()) | nil,
          fallback_providers: [{module(), map()}],
          code_execution: boolean(),
          model_metadata_overrides: map(),
          model_catalog: module(),
          until_tool: String.t() | nil
        }

  @derive {Inspect, except: [:provider_config, :fallback_providers, :context]}
  @enforce_keys [:provider, :provider_config]
  defstruct [
    :provider,
    :provider_config,
    tools: [],
    system_prompt: nil,
    max_turns: 25,
    max_tokens: 200_000,
    max_tokens_explicit?: false,
    max_retries: 3,
    retry_backoff_ms: 1_000,
    timeout_ms: 120_000,
    tool_timeout: 120_000,
    tool_concurrency: nil,
    tool_validation: :required,
    stop_after_tool: nil,
    output_schema: nil,
    reasoning: nil,
    cancel_token: nil,
    steering: nil,
    follow_up: nil,
    middleware: [],
    compaction: %{
      reserve_tokens: 16_384,
      keep_recent_tokens: 20_000,
      fallback: :truncate,
      clear_tool_results: true,
      # Summary prompts are filled in at runtime by `resolve_compaction/2`;
      # calling Compactor here would make Config compile-depend on it.
      keep_recent_tool_results: 3
    },
    compaction_explicit: %{reserve_tokens: false, keep_recent_tokens: false},
    working_directory: ".",
    context: %{},
    on_compaction: nil,
    fallback_providers: [],
    code_execution: false,
    model_metadata_overrides: %{},
    model_catalog: ModelMetadata,
    until_tool: nil
  ]

  @doc """
  Builds a config from `Alloy.run/2` options.
  """
  @spec from_opts(keyword()) :: t()
  def from_opts(opts) when is_list(opts) do
    Validator.validate_option_names!(opts)
    {provider_mod, provider_config} = Validator.parse_provider(opts[:provider])

    model_metadata_overrides =
      Validator.normalize_model_metadata_overrides(opts[:model_metadata_overrides])

    model_catalog =
      Alloy.ModelCatalog.validate!(Keyword.get(opts, :model_catalog, ModelMetadata))

    max_tokens_explicit? = Keyword.has_key?(opts, :max_tokens)

    max_tokens =
      resolve_max_tokens(
        opts,
        provider_config,
        model_metadata_overrides,
        model_catalog,
        max_tokens_explicit?
      )

    {compaction, compaction_explicit} =
      Validator.resolve_compaction(opts[:compaction], max_tokens)

    system_prompt = opts[:system_prompt]
    tool_validation = Keyword.get(opts, :tool_validation, :required)
    context = Keyword.get(opts, :context, %{})
    on_compaction = opts[:on_compaction]
    cancel_token = opts[:cancel_token]
    steering = opts[:steering]
    follow_up = opts[:follow_up]
    code_execution = Keyword.get(opts, :code_execution, false)

    %__MODULE__{
      provider: provider_mod,
      provider_config: provider_config,
      tools: Keyword.get(opts, :tools, []),
      system_prompt:
        Validator.require_opt_shape!(
          is_nil(system_prompt) or is_binary(system_prompt),
          system_prompt,
          "system_prompt must be a string or nil"
        ),
      max_turns: Validator.validate_pos_integer!(Keyword.get(opts, :max_turns, 25), :max_turns),
      max_tokens: max_tokens,
      max_tokens_explicit?: max_tokens_explicit?,
      max_retries:
        Validator.validate_non_neg_integer!(Keyword.get(opts, :max_retries, 3), :max_retries),
      retry_backoff_ms:
        Validator.validate_non_neg_integer!(
          Keyword.get(opts, :retry_backoff_ms, 1_000),
          :retry_backoff_ms
        ),
      timeout_ms: Validator.validate_timeout_ms!(Keyword.get(opts, :timeout_ms, 120_000)),
      tool_timeout:
        Validator.validate_pos_integer!(Keyword.get(opts, :tool_timeout, 120_000), :tool_timeout),
      tool_concurrency:
        Validator.validate_tool_concurrency!(Keyword.get(opts, :tool_concurrency)),
      tool_validation:
        Validator.require_opt!(
          tool_validation in [:required, :schema],
          tool_validation,
          "tool_validation must be :required or :schema"
        ),
      stop_after_tool:
        Validator.validate_optional_non_empty_string!(
          Keyword.get(opts, :stop_after_tool),
          "stop_after_tool must be a nonempty tool name"
        ),
      output_schema: OutputSchema.normalize!(Keyword.get(opts, :output_schema)),
      reasoning: Alloy.Provider.normalize_reasoning!(Keyword.get(opts, :reasoning)),
      cancel_token:
        Validator.require_opt_shape!(
          is_nil(cancel_token) or Cancel.valid?(cancel_token),
          cancel_token,
          "cancel_token must be an Alloy.Cancel struct or nil"
        ),
      steering:
        Validator.require_opt_shape!(
          is_nil(steering) or is_function(steering, 1),
          steering,
          "steering must be a 1-arity function or nil"
        ),
      follow_up:
        Validator.require_opt_shape!(
          is_nil(follow_up) or is_function(follow_up, 1),
          follow_up,
          "follow_up must be a 1-arity function or nil"
        ),
      middleware:
        Validator.resolve_middleware(
          Validator.validate_middleware!(Keyword.get(opts, :middleware, [])),
          opts[:compaction]
        ),
      compaction: compaction,
      compaction_explicit: compaction_explicit,
      working_directory:
        Validator.validate_non_empty_string!(
          Keyword.get(opts, :working_directory, "."),
          :working_directory
        ),
      context: Validator.require_opt_shape!(is_map(context), context, "context must be a map"),
      on_compaction:
        Validator.require_opt!(
          is_nil(on_compaction) or is_function(on_compaction, 2),
          on_compaction,
          "on_compaction must be a 2-arity function or nil"
        ),
      fallback_providers:
        opts
        |> Keyword.get(:fallback_providers, [])
        |> Validator.validate_fallback_providers!(),
      code_execution:
        Validator.require_opt!(
          is_boolean(code_execution),
          code_execution,
          "code_execution must be a boolean"
        ),
      model_metadata_overrides: model_metadata_overrides,
      model_catalog: model_catalog,
      until_tool:
        Validator.validate_optional_non_empty_string!(
          Keyword.get(opts, :until_tool),
          "until_tool must be a nonempty string or nil"
        )
    }
  end

  @doc """
  Returns an updated config with a new provider while preserving unrelated options.

  If `max_tokens` was not set explicitly, the budget is re-derived from the new
  provider model, current `model_metadata_overrides`, and `model_catalog`.
  """
  @spec with_provider(t(), module() | {module(), keyword() | map()}) :: t()
  def with_provider(%__MODULE__{} = config, provider) do
    {provider_mod, provider_config} = Validator.parse_provider(provider)

    max_tokens =
      if config.max_tokens_explicit? do
        config.max_tokens
      else
        default_max_tokens(
          model_name(provider_config),
          config.model_metadata_overrides,
          config.model_catalog
        )
      end

    compaction =
      Validator.update_compaction_for_budget(
        config.compaction,
        config.compaction_explicit,
        max_tokens
      )

    %{
      config
      | provider: provider_mod,
        provider_config: provider_config,
        max_tokens: max_tokens,
        compaction: compaction
    }
  end

  defp resolve_max_tokens(
         opts,
         provider_config,
         model_metadata_overrides,
         model_catalog,
         max_tokens_explicit?
       ) do
    if max_tokens_explicit? do
      opts |> Keyword.fetch!(:max_tokens) |> Validator.validate_pos_integer!(:max_tokens)
    else
      provider_config
      |> model_name()
      |> default_max_tokens(model_metadata_overrides, model_catalog)
    end
  end

  defp model_name(provider_config) when is_map(provider_config) do
    Map.get(provider_config, :model) || Map.get(provider_config, "model")
  end

  # Resolution order: :model_metadata_overrides beat any catalog; the
  # catalog (built-in or user-supplied via :model_catalog) is consulted
  # next; unknown models fall back to the catalog's default window.
  defp default_max_tokens(model_name, model_metadata_overrides, model_catalog)
       when is_binary(model_name) do
    ModelMetadata.override_window(model_name, model_metadata_overrides) ||
      model_catalog.context_window(model_name) ||
      Alloy.ModelCatalog.default_window(model_catalog)
  end

  defp default_max_tokens(_model_name, _model_metadata_overrides, model_catalog) do
    Alloy.ModelCatalog.default_window(model_catalog)
  end
end
