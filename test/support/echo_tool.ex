defmodule Alloy.Test.EchoTool do
  @moduledoc false
  @behaviour Alloy.Tool

  @impl Alloy.Tool
  def name, do: "echo"

  @impl Alloy.Tool
  def description, do: "Echoes input back"

  @impl Alloy.Tool
  def input_schema do
    %{type: "object", properties: %{text: %{type: "string"}}, required: ["text"]}
  end

  @impl Alloy.Tool
  def execute(%{"text" => text}, _context), do: {:ok, "Echo: #{text}"}
  def execute(%{text: text}, _context), do: {:ok, "Echo: #{text}"}
end
