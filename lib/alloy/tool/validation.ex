defmodule Alloy.Tool.Validation do
  @moduledoc false

  alias Alloy.Internal.Sanitize
  alias Alloy.Tool.Registry
  alias Alloy.Tool.Validation.RefCheck
  alias ExJsonSchema.Schema
  alias ExJsonSchema.Schema.Root
  alias ExJsonSchema.Validator

  require Logger

  # Optional dependency: consumers using required-key validation need not install it.
  @compile {:no_warn_undefined, [Schema, Root, Validator]}

  @invalid_schema_errors [
    ExJsonSchema.Schema.InvalidReferenceError,
    ExJsonSchema.Schema.InvalidSchemaError
  ]
  @max_output_validation_errors 10
  @max_output_validation_bytes 1_000

  @spec prepare(map(), :required | :schema, map()) :: {map(), map()}
  def prepare(_tools, :required, _cache), do: {%{}, %{}}

  def prepare(tools, :schema, cache) do
    unless Code.ensure_loaded?(Schema) do
      raise ArgumentError,
            "tool_validation: :schema requires the optional :ex_json_schema dependency"
    end

    # Retain only the current tool set, keyed by exact schema contents. Comparing
    # before JSON normalization preserves duplicate-key rejection on cache misses.
    cache =
      Map.new(tools, fn {name, tool} ->
        source = tool |> Registry.to_inline() |> Map.fetch!(:input_schema)
        {name, prepare_tool_entry(name, source, cache)}
      end)

    {Map.new(cache, fn {name, {_source, resolved}} -> {name, resolved} end), cache}
  end

  defp prepare_tool_entry(name, source, cache) do
    case Map.get(cache, name) do
      {^source, resolved} ->
        {source, resolved}

      _ ->
        schema = json(source)
        RefCheck.local_refs!(schema, :tool)
        resolved = resolve_schema!(schema, name)
        resolved = RefCheck.normalize_literal_property_schemas!(resolved, :tool)
        {source, resolved}
    end
  end

  @doc false
  # Preflights an `:output_schema` at config/prepare time: always rejects
  # external `$ref`s (even without `:ex_json_schema`), and resolves Draft 4/6/7
  # schemas eagerly when `:ex_json_schema` is loaded (returning `:fallback` for
  # newer dialects such as Draft 2020-12 or when `:ex_json_schema` is absent).
  @spec prepare_output_schema!(map(), String.t()) :: {:ok, term()} | :fallback
  def prepare_output_schema!(schema, name) when is_map(schema) do
    validate_schema_dialect!(schema, name)
    RefCheck.local_refs!(schema, :output)

    if Code.ensure_loaded?(Schema) do
      resolve_output_schema!(schema, name)
    else
      :fallback
    end
  end

  defp resolve_output_schema!(schema, name) do
    resolved =
      schema
      |> Schema.resolve()
      |> RefCheck.normalize_literal_property_schemas!(:output)

    {:ok, resolved}
  rescue
    error ->
      handle_output_schema_error(error, schema, name, __STACKTRACE__)
  end

  defp handle_output_schema_error(error, schema, name, stacktrace) do
    cond do
      error.__struct__ == ExJsonSchema.Schema.UnsupportedSchemaVersionError ->
        Logger.warning(
          "output_schema #{inspect(name)} uses unsupported $schema dialect " <>
            "#{inspect(Map.get(schema, "$schema"))} for :ex_json_schema; " <>
            "falling back to top-level JSON type and required checks only"
        )

        :fallback

      error.__struct__ in @invalid_schema_errors ->
        reraise ArgumentError,
                "Invalid output_schema #{inspect(name)}: #{Exception.message(error)}",
                stacktrace

      true ->
        reraise error, stacktrace
    end
  end

  defp validate_schema_dialect!(schema, name) do
    case Map.fetch(schema, "$schema") do
      :error ->
        :ok

      {:ok, dialect} ->
        unless is_binary(dialect) and String.trim(dialect) != "" do
          raise ArgumentError,
                ~s(Invalid output_schema #{inspect(name)}: "$schema" must be a non-empty string, ) <>
                  "got: #{Sanitize.inspect_bounded(dialect)}"
        end

        :ok
    end
  end

  @doc false
  # Returns true when a cached resolution term matches the current runtime
  # environment and struct shape (preventing forged caches or missing optional
  # dependency crashes).
  @spec valid_resolved_output?(term()) :: boolean()
  def valid_resolved_output?(:fallback), do: true

  def valid_resolved_output?({:ok, root}) do
    Code.ensure_loaded?(Validator) and is_map(root) and Map.get(root, :__struct__) == Root
  end

  def valid_resolved_output?(_other), do: false

  @doc false
  # Validates decoded structured output against an already-resolved schema.
  @spec validate_resolved_output(term(), term()) ::
          :ok | {:error, String.t()} | {:error, :invalid_schema, String.t()}
  def validate_resolved_output(resolved, decoded) do
    case Validator.validate(resolved, decoded) do
      :ok ->
        :ok

      {:error, errors} ->
        {:error,
         "Structured output failed schema validation: #{format_validation_errors(errors)}"}
    end
  rescue
    error ->
      case rescue_schema_error(error, :output) do
        {:ok, message} -> {:error, :invalid_schema, message}
        :reraise -> reraise error, __STACKTRACE__
      end
  end

  defp format_validation_errors(errors) do
    total = length(errors)

    summary =
      errors
      |> Enum.take(@max_output_validation_errors)
      |> Enum.map_join("; ", fn {error, path} -> "#{path}: #{error}" end)

    summary =
      if total > @max_output_validation_errors do
        "#{summary} (+#{total - @max_output_validation_errors} more)"
      else
        summary
      end

    Sanitize.cap_bytes(summary, @max_output_validation_bytes)
  end

  @spec check(map(), String.t(), map()) :: :ok | {:error, String.t(), nil}
  def check(input, name, schemas) do
    case Map.fetch(schemas, name) do
      :error -> :ok
      {:ok, schema} -> validate(schema, json(input), name)
    end
  rescue
    error in Jason.EncodeError ->
      {:error, "Invalid input for #{name}: #{Exception.message(error)}", nil}

    error ->
      case rescue_schema_error(error, {:tool, name}) do
        {:ok, message} -> {:error, message, nil}
        :reraise -> reraise error, __STACKTRACE__
      end
  end

  defp rescue_schema_error(%{__struct__: mod} = error, target)
       when mod in @invalid_schema_errors,
       do: {:ok, format_schema_error(target, Exception.message(error))}

  defp rescue_schema_error(%{__struct__: ExJsonSchema.Schema.MissingJsonDecoderError}, :output),
    do: {:ok, missing_json_decoder_message()}

  defp rescue_schema_error(
         %{__struct__: ExJsonSchema.Schema.MissingJsonDecoderError},
         {:tool, _name} = target
       ),
       do: {:ok, format_schema_error(target, missing_json_decoder_message())}

  defp rescue_schema_error(_error, _target), do: :reraise

  defp format_schema_error(:output, message), do: "Invalid output_schema: #{message}"
  defp format_schema_error({:tool, name}, message), do: "Invalid schema for #{name}: #{message}"

  defp missing_json_decoder_message do
    "Schema uses contentMediaType \"application/json\", which requires " <>
      "`config :ex_json_schema, decode_json: &Jason.decode/1`"
  end

  defp validate(schema, input, name) do
    case Validator.validate(schema, input) do
      :ok ->
        :ok

      {:error, errors} ->
        {:error, "Invalid input for #{name}: #{format_validation_errors(errors)}", nil}
    end
  end

  defp json(value), do: value |> Jason.encode!(maps: :strict) |> Jason.decode!()

  defp resolve_schema!(schema, name) do
    Schema.resolve(schema)
  rescue
    error ->
      if error.__struct__ == ExJsonSchema.Schema.UnsupportedSchemaVersionError do
        dialect = Map.get(schema, "$schema")

        reraise ArgumentError,
                "tool #{inspect(name)} uses an unsupported JSON Schema $schema dialect " <>
                  "#{inspect(dialect)} (tool_validation: :schema supports drafts 4, 6, and 7)",
                __STACKTRACE__
      else
        reraise error, __STACKTRACE__
      end
  end
end
