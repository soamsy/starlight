defmodule StarlightBot.Schemacraft.PanTest do
  use ExUnit.Case, async: true
  alias StarlightBot.Schemacraft.{Graph, Pan}

  @home {961.0, 548.0}

  test "classify reads the pan state from where dante sits" do
    assert Pan.classify({961.0, 548.0}, @home) == :none
    assert Pan.classify({965.0, 520.0}, @home) == :none
    assert Pan.classify({961.0, 868.0}, @home) == :up
    assert Pan.classify({961.0, 228.0}, @home) == :down
  end

  test "direction goes toward the target state one step at a time" do
    assert Pan.direction(:none, :none) == nil
    assert Pan.direction(:none, :up) == :up
    assert Pan.direction(:up, :none) == :down
    assert Pan.direction(:up, :down) == :down
    assert Pan.direction(:down, :up) == :up
  end

  test "drag starts diagonally up and right of dante and travels 320px" do
    {{sx, sy}, {ex, ey}} = Pan.drag({961.0, 548.0}, :up, 1, fn -> 0.5 end)
    assert {sx, sy} == {1086.0, 423.0}
    assert {ex, ey} == {1086.0, 743.0}

    {{_sx, sy}, {_ex, ey}} = Pan.drag({961.0, 548.0}, :down, 1, fn -> 0.5 end)
    assert ey - sy == -320
  end

  test "a drag ends on the anchor of where dante lands" do
    {_start, {ex, ey}} = Pan.drag({961.0, 548.0}, :up, 1, fn -> 0.5 end)
    assert {ex, ey} == Pan.anchor({961.0, 868.0}, fn -> 0.5 end)
  end

  test "drag jitter stays inside the 20px box and 4px of x travel" do
    for _ <- 1..200 do
      {{sx, sy}, {ex, _ey}} = Pan.drag({961.0, 548.0}, :up, 1)
      assert sx >= 1076 and sx <= 1096
      assert sy >= 413 and sy <= 433
      assert abs(ex - sx) <= 4
    end
  end

  test "drag mirrors below dante when the anchor would sit off the map" do
    {{_sx, sy}, _} = Pan.drag({961.0, 228.0}, :down, 1, fn -> 0.5 end)
    assert sy == 353.0
  end

  test "a flipped sign reverses the travel" do
    {{_sx, sy}, {_ex, ey}} = Pan.drag({961.0, 548.0}, :up, -1, fn -> 0.5 end)
    assert ey - sy == -320
  end

  test "wrong way and no movement are told apart" do
    assert Pan.moved_the_wrong_way?(:up, -300)
    refute Pan.moved_the_wrong_way?(:up, 300)
    assert Pan.moved_the_wrong_way?(:down, 300)
    assert Pan.did_not_move?(10)
    refute Pan.did_not_move?(300)
  end

  test "view_for keeps the current view when the point is on screen" do
    assert Pan.view_for({961.0, 298.0}, :none, 0) == :none
  end

  test "view_for picks the panned view for a node above the screen" do
    assert Pan.view_for({961.0, 48.0}, :none, 0) == :up
    assert Pan.view_for({961.0, 1050.0}, :none, 0) == :down
  end

  test "view_for works from a panned view back to none or across" do
    assert Pan.view_for({961.0, 868.0 - 750.0}, :up, 320) == :up
    assert Pan.view_for({961.0, 868.0 + 250.0}, :up, 320) == :none
    assert Pan.view_for({961.0, 868.0 + 500.0}, :up, 320) == :down
  end

  test "view_for uses the real offset of a clamped pan" do
    assert Pan.view_for({961.0, 800.0}, :up, 150) == :up
  end

  test "graph remembers which pans were done from a cell" do
    graph = Graph.new()
    refute Graph.panned?(graph, :up)
    graph = Graph.mark_panned(graph, :up)
    assert Graph.panned?(graph, :up)
    refute Graph.panned?(graph, :down)
    refute Graph.panned?(Graph.visit(graph, {1, 0}), :up)
  end

  test "a wipe forgets the pans" do
    {graph, :merged} = Graph.observe(Graph.new(), [{{2, 0}, :boss}])
    graph = Graph.mark_panned(graph, :up)
    {graph, {:wiped, _}} = Graph.observe(graph, [{{2, 0}, :respite}])
    refute Graph.panned?(graph, :up)
  end
end
