defmodule Alloy.Tool.RegistryTest do
  use ExUnit.Case, async: true

  alias Alloy.Tool.Registry

  defmodule BasicTool do
    @behaviour Alloy.Tool
    @impl Alloy.Tool
    def name, do: "basic"
    @impl Alloy.Tool
    def description, do: "A basic tool"
    @impl Alloy.Tool
    def input_schema, do: %{type: "object", properties: %{}}
    @impl Alloy.Tool
    def execute(_input, _ctx), do: {:ok, "ok"}
  end

  defmodule AnnotatedTool do
    @behaviour Alloy.Tool
    @impl Alloy.Tool
    def name, do: "annotated"
    @impl Alloy.Tool
    def description, do: "A tool with metadata"
    @impl Alloy.Tool
    def input_schema, do: %{type: "object", properties: %{x: %{type: "string"}}}
    @impl Alloy.Tool
    def execute(_input, _ctx), do: {:ok, "ok"}

    @impl Alloy.Tool
    def allowed_callers, do: [:human, :code_execution]

    @impl Alloy.Tool
    def result_type, do: :structured
  end

  defmodule HumanOnlyTool do
    @behaviour Alloy.Tool
    @impl Alloy.Tool
    def name, do: "human_only"
    @impl Alloy.Tool
    def description, do: "Human-only tool"
    @impl Alloy.Tool
    def input_schema, do: %{type: "object", properties: %{}}
    @impl Alloy.Tool
    def execute(_input, _ctx), do: {:ok, "ok"}

    @impl Alloy.Tool
    def allowed_callers, do: [:human]
  end

  defmodule StrictTool do
    @behaviour Alloy.Tool
    @impl Alloy.Tool
    def name, do: "strict_tool"
    @impl Alloy.Tool
    def description, do: "A strict tool"
    @impl Alloy.Tool
    def input_schema,
      do: %{
        type: "object",
        properties: %{query: %{type: "string"}},
        required: ["query"],
        additionalProperties: false
      }

    @impl Alloy.Tool
    def execute(_input, _ctx), do: {:ok, "ok"}
    @impl Alloy.Tool
    def strict?, do: true
  end

  defmodule InvalidStrictTool do
    @behaviour Alloy.Tool
    @impl Alloy.Tool
    def name, do: "invalid_strict"
    @impl Alloy.Tool
    def description, do: "A strict tool with a loose schema"
    @impl Alloy.Tool
    def input_schema, do: %{type: "object", properties: %{query: %{type: "string"}}}
    @impl Alloy.Tool
    def execute(_input, _ctx), do: {:ok, "ok"}
    @impl Alloy.Tool
    def strict?, do: true
  end

  defmodule AdvancedTool do
    @behaviour Alloy.Tool
    @impl Alloy.Tool
    def name, do: "advanced"
    @impl Alloy.Tool
    def description, do: "An advanced tool"
    @impl Alloy.Tool
    def input_schema, do: %{type: "object", properties: %{query: %{type: "string"}}}
    @impl Alloy.Tool
    def execute(_input, _ctx), do: {:ok, "ok"}
    @impl Alloy.Tool
    def input_examples, do: [%{query: "release notes"}]
    @impl Alloy.Tool
    def defer_loading?, do: true
  end

  defmodule NativeTool do
    @behaviour Alloy.Tool

    @impl Alloy.Tool
    def name, do: "str_replace_based_edit_tool"
    @impl Alloy.Tool
    def description, do: "Edit files"
    @impl Alloy.Tool
    def input_schema, do: %{type: "object"}
    @impl Alloy.Tool
    def execute(_input, _ctx), do: {:ok, "ok"}
    @impl Alloy.Tool
    def native_types, do: %{anthropic: "text_editor_20250728"}
  end

  describe "build/1" do
    test "rejects two tools with the same name" do
      duplicate =
        Alloy.Tool.inline(
          name: "basic",
          description: "Another basic tool",
          input_schema: %{type: "object"},
          execute: fn _input, _ctx -> {:ok, "ok"} end
        )

      assert_raise ArgumentError, ~r/tool names must be unique.*"basic"/, fn ->
        Registry.build([BasicTool, duplicate])
      end
    end

    test "a module tool's optional callbacks are validated like an inline tool's" do
      defmodule BadNativeTool do
        @behaviour Alloy.Tool
        def name, do: "bad"
        def description, do: "Bad"
        def input_schema, do: %{type: "object"}
        def execute(_input, _ctx), do: {:ok, "ok"}
        def native_types, do: [anthropic: "memory_20250818"]
      end

      assert_raise ArgumentError, ~r/:native_types must be a map/, fn ->
        Registry.build([BadNativeTool])
      end
    end

    test "native_types/0 reaches the definition; tools without it omit the key" do
      {[native, basic], _fns} = Registry.build([NativeTool, BasicTool])

      assert native.native_types == %{anthropic: "text_editor_20250728"}
      refute Map.has_key?(basic, :native_types)
    end

    test "basic tool produces definitions without metadata" do
      {defs, fns} = Registry.build([BasicTool])

      assert [def_map] = defs
      assert def_map.name == "basic"
      assert def_map.description == "A basic tool"
      assert def_map.input_schema == %{type: "object", properties: %{}}
      refute Map.has_key?(def_map, :allowed_callers)
      refute Map.has_key?(def_map, :result_type)

      assert fns == %{"basic" => BasicTool}
    end

    test "annotated tool includes allowed_callers and result_type in definition" do
      {defs, fns} = Registry.build([AnnotatedTool])

      assert [def_map] = defs
      assert def_map.name == "annotated"
      assert def_map.allowed_callers == [:human, :code_execution]
      assert def_map.result_type == :structured

      assert fns == %{"annotated" => AnnotatedTool}
    end

    test "tool with only allowed_callers includes it but not result_type" do
      {defs, _fns} = Registry.build([HumanOnlyTool])

      assert [def_map] = defs
      assert def_map.allowed_callers == [:human]
      refute Map.has_key?(def_map, :result_type)
    end

    test "multiple tools — metadata only on those that implement optional callbacks" do
      {defs, fns} = Registry.build([BasicTool, AnnotatedTool, HumanOnlyTool])

      assert length(defs) == 3
      assert map_size(fns) == 3

      basic_def = Enum.find(defs, &(&1.name == "basic"))
      refute Map.has_key?(basic_def, :allowed_callers)

      annotated_def = Enum.find(defs, &(&1.name == "annotated"))
      assert annotated_def.allowed_callers == [:human, :code_execution]
      assert annotated_def.result_type == :structured

      human_def = Enum.find(defs, &(&1.name == "human_only"))
      assert human_def.allowed_callers == [:human]
      refute Map.has_key?(human_def, :result_type)
    end

    test "empty tool list returns empty results" do
      assert Registry.build([]) == {[], %{}}
    end

    test "strict tools include strict metadata" do
      {defs, _fns} = Registry.build([StrictTool])

      assert [%{name: "strict_tool", strict: true}] = defs
    end

    test "strict tools must set additionalProperties false" do
      error =
        assert_raise ArgumentError, fn ->
          Registry.build([InvalidStrictTool])
        end

      message = Exception.message(error)

      assert message =~
               ~s(strict tool "invalid_strict" input_schema must include additionalProperties: false)

      assert message =~
               "OpenAI strict mode also requires every property to be listed in required."
    end

    test "a module tool and the equivalent inline tool build the same definition" do
      inline =
        Alloy.Tool.inline(
          name: "advanced",
          description: "An advanced tool",
          input_schema: %{type: "object", properties: %{query: %{type: "string"}}},
          execute: fn _input, _ctx -> {:ok, "ok"} end,
          input_examples: [%{query: "release notes"}],
          defer_loading: true
        )

      assert {[module_def], %{"advanced" => AdvancedTool}} = Registry.build([AdvancedTool])
      assert {[^module_def], %{"advanced" => ^inline}} = Registry.build([inline])
    end

    test "advanced tool metadata is included only when present" do
      {defs, _fns} = Registry.build([AdvancedTool, BasicTool])

      advanced_def = Enum.find(defs, &(&1.name == "advanced"))
      assert advanced_def.input_examples == [%{query: "release notes"}]
      assert advanced_def.defer_loading == true

      basic_def = Enum.find(defs, &(&1.name == "basic"))
      refute Map.has_key?(basic_def, :input_examples)
      refute Map.has_key?(basic_def, :defer_loading)
    end
  end
end
