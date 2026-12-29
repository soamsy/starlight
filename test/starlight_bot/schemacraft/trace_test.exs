defmodule StarlightBot.Schemacraft.TraceTest do
  use ExUnit.Case, async: true

  alias StarlightBot.Schemacraft.Trace

  test "render draws dante, node kinds, reachable cells and the choice" do
    explanation = %{
      dante: {0, 0},
      nodes: [{{1, 0}, :encounter}, {{0, 1}, :respite}],
      options: [%{cell: {1, 0}}],
      choice: {1, 0}
    }

    assert Trace.render(explanation) == ["@  B*", "R    "]
  end
end
