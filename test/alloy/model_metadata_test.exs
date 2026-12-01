defmodule Alloy.ModelMetadataTest do
  use ExUnit.Case, async: true

  alias Alloy.ModelMetadata

  describe "context_window/1" do
    test "returns nil for all models (minimal default catalog)" do
      assert ModelMetadata.context_window("claude-sonnet-5-5") == nil
      assert ModelMetadata.context_window("gpt-5.4") == nil
      assert ModelMetadata.context_window("unknown-model") == nil
    end
  end

  describe "context_window/2 and override_window/2" do
    test "returns nil when no override matches" do
      assert ModelMetadata.context_window("gpt-5.5", %{"acme" => 1}) == nil
      assert ModelMetadata.override_window("gpt-5", %{}) == nil
    end

    test "supports exact-match overrides" do
      overrides = %{"acme-reasoner" => 512_000}

      assert ModelMetadata.context_window("acme-reasoner", overrides) == 512_000
      assert ModelMetadata.context_window("acme-reasoner-2026-03-05", overrides) == nil
    end

    test "supports custom suffix patterns" do
      overrides = %{
        "acme-reasoner" => %{limit: 640_000, suffix_patterns: ["", ~r/^-\d{4}\.\d{2}$/]}
      }

      assert ModelMetadata.context_window("acme-reasoner", overrides) == 640_000
      assert ModelMetadata.context_window("acme-reasoner-2026.03", overrides) == 640_000
      assert ModelMetadata.context_window("acme-reasoner-mini", overrides) == nil
    end

    test "accepts keyword-list overrides and nested keyword-list entries" do
      overrides = [
        {"acme-reasoner", [limit: 640_000, suffix_patterns: ["", ~r/^-\d{4}\.\d{2}$/]]},
        {"acme-small", 32_000}
      ]

      assert ModelMetadata.override_window("acme-reasoner-2026.03", overrides) == 640_000
      assert ModelMetadata.override_window("acme-small", overrides) == 32_000
    end

    test "ignores malformed or non-collection override entries" do
      overrides = [
        {"acme-zero", 0},
        {"acme-float", 1.5},
        {:acme_atom, 1_000},
        {"acme-no-limit", %{suffix_patterns: [""]}},
        {"gpt-5.5", -1}
      ]

      assert ModelMetadata.override_window("acme-zero", overrides) == nil
      assert ModelMetadata.override_window("acme-float", overrides) == nil
      assert ModelMetadata.override_window("acme-no-limit", overrides) == nil
      assert ModelMetadata.override_window("gpt-5.5", overrides) == nil
      assert ModelMetadata.override_window("gpt-5", nil) == nil
      assert ModelMetadata.context_window("gpt-5", nil) == nil
    end
  end

  test "default_context_window/0 is 200k" do
    assert ModelMetadata.default_context_window() == 200_000
  end
end
