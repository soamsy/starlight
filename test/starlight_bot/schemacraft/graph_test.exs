defmodule StarlightBot.Schemacraft.GraphTest do
  use ExUnit.Case, async: true
  alias StarlightBot.Schemacraft.Graph

  test "cell_for maps screen offsets onto the grid" do
    assert Graph.cell_for({961.0, 548.0}, {961.0, 548.0}, {0, 0}) == {0, 0}
    assert Graph.cell_for({1211.0, 548.0}, {961.0, 548.0}, {0, 0}) == {1, 0}
    assert Graph.cell_for({961.0, 48.0}, {961.0, 548.0}, {2, 3}) == {2, 1}
  end

  test "observe merges, and wipes on contradiction" do
    graph = Graph.new()
    {graph, :merged} = Graph.observe(graph, [{{1, 0}, :encounter}, {{2, 0}, :boss}])
    assert graph.nodes[{1, 0}] == :encounter
    {graph, :merged} = Graph.observe(graph, [{{1, 0}, :clear}])
    assert graph.nodes[{1, 0}] == :clear
    {graph, {:wiped, _}} = Graph.observe(graph, [{{2, 0}, :respite}])
    assert graph.nodes == %{{2, 0} => :respite}
    assert graph.wipes == 1
  end

  test "clear wins when a cell is detected twice" do
    {graph, :merged} = Graph.observe(Graph.new(), [{{1, 0}, :encounter}, {{1, 0}, :clear}])
    assert graph.nodes[{1, 0}] == :clear
  end

  test "with the boss known, sweep hops to the far end away from it first" do
    {graph, _} = Graph.observe(Graph.new(), [{{1, 0}, :encounter}, {{0, 2}, :encounter}, {{3, 0}, :boss}])
    assert {{0, 2}, :sweep, _} = Graph.pick(graph, 1, 0, 3)
  end

  test "heading back, a hop never jumps over an unvisited battle but may cross visited nodes" do
    nodes = [{{0, 0}, :clear}, {{0, 1}, :encounter}, {{0, 2}, :clear}, {{0, 3}, :encounter}, {{0, 4}, :clear}, {{4, 0}, :boss}]
    {graph, _} = Graph.observe(Graph.new(), nodes)
    graph = Graph.visit(graph, {0, 4})
    assert {{0, 3}, :sweep, _} = Graph.pick(graph, 1, 0, 3)
    graph = Graph.visit(graph, {0, 3})
    assert {{0, 1}, :sweep, _} = Graph.pick(graph, 1, 0, 3)
  end

  test "at a dead end with no exit known, every node on the way out is taken in order" do
    nodes = [{{0, 0}, :clear}, {{-1, 0}, :encounter}, {{-2, 0}, :encounter}, {{-2, -1}, :encounter}, {{-3, 0}, :clear}]
    {graph, _} = Graph.observe(Graph.new(), nodes)
    graph = Graph.visit(graph, {-3, 0})
    assert {{-2, 0}, :sweep, _} = Graph.pick(graph, 1, 0, 3)
  end

  test "with no exit known, sweep takes the largest hop that skips no battle" do
    {graph, _} = Graph.observe(Graph.new(), [{{2, 0}, :encounter}, {{0, 3}, :encounter}])
    assert {{0, 3}, :sweep, _} = Graph.pick(graph, 1, 0, 3)
  end

  test "with no exit known, a line of battles is consumed in order instead of leaped over" do
    {graph, _} = Graph.observe(Graph.new(), [{{1, 0}, :encounter}, {{2, 0}, :encounter}, {{3, 0}, :encounter}])
    assert {{1, 0}, :sweep, _} = Graph.pick(graph, 1, 0, 3)
  end

  test "sweep walks toward a battle that is out of reach" do
    {graph, _} = Graph.observe(Graph.new(), [{{1, 0}, :clear}, {{2, 0}, :clear}, {{3, 0}, :encounter}])
    assert {{2, 0}, :sweep, _} = Graph.pick(graph, 1, 0, 2)
  end

  test "late floors hustle to the respite before the boss" do
    {graph, _} = Graph.observe(Graph.new(), [{{1, 0}, :encounter}, {{2, 0}, :respite}, {{3, 0}, :boss}])
    assert Graph.mode(5, 3) == :hustle
    assert {{2, 0}, :hustle, _} = Graph.pick(graph, 5, 3, 2)
  end

  test "floor 3 sweeps for five rolls then hustles" do
    assert Graph.mode(3, 4) == :sweep
    assert Graph.mode(3, 5) == :hustle
  end

  test "blocked cells are skipped and nothing reachable returns nil" do
    {graph, _} = Graph.observe(Graph.new(), [{{1, 0}, :encounter}])
    graph = Graph.block(graph, {1, 0})
    assert {nil, _, _} = Graph.pick(graph, 1, 0, 1)
  end

  test "events are the last resort when exploring" do
    {graph, _} = Graph.observe(Graph.new(), [{{1, 0}, :event}, {{0, 1}, :clear}])
    {cell, _, _} = Graph.pick(graph, 1, 0, 1)
    assert cell == {1, 0}
  end
end
