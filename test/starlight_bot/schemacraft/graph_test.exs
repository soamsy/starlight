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

  test "with battles on both sides of the exit, the far side is swept before the one beside the exit" do
    nodes = [{{0, 0}, :clear}, {{0, 1}, :clear}, {{0, 2}, :clear}, {{-1, 2}, :encounter}, {{-2, 2}, :respite}, {{2, 0}, :encounter}, {{2, 1}, :encounter}]
    {graph, _} = Graph.observe(Graph.new(), nodes)
    graph = Graph.visit(graph, {0, 2})
    assert {{0, 0}, :sweep, "sweeping, hopping to the far end" <> _} = Graph.pick(graph, 1, 0, 2)
  end

  test "a node that is close on the grid but far along the known path is out of reach" do
    nodes = [{{0, 0}, :clear}, {{1, 0}, :clear}, {{2, 0}, :clear}, {{0, 1}, :clear}, {{0, 2}, :clear}, {{-2, 2}, :respite}, {{2, 1}, :encounter}]
    {graph, _} = Graph.observe(Graph.new(), nodes)
    graph = Graph.visit(graph, {0, 2})
    assert Graph.distance({0, 2}, {2, 1}) == 3
    assert Graph.path_distance(graph, {0, 2}, {2, 1}) == 5
    assert {{1, 0}, :sweep, _} = Graph.pick(graph, 1, 0, 3)
  end

  test "with no known path to a node, grid distance is the fallback" do
    {graph, _} = Graph.observe(Graph.new(), [{{1, 1}, :encounter}])
    assert Graph.path_distance(graph, {0, 0}, {1, 1}) == nil
    assert {{1, 1}, :sweep, _} = Graph.pick(graph, 1, 0, 2)
    assert {nil, :sweep, _} = Graph.pick(graph, 1, 0, 1)
  end

  test "heading away from the exit, a hop may skip one battle but never two" do
    nodes = [{{0, 0}, :clear}] ++ for(x <- 1..5, do: {{x, 0}, :encounter}) ++ [{{-1, 0}, :respite}]
    {graph, _} = Graph.observe(Graph.new(), nodes)
    assert {{2, 0}, :sweep, "sweeping, hopping to the far end" <> _} = Graph.pick(graph, 1, 0, 5)
    assert {{1, 0}, :sweep, _} = Graph.pick(graph, 1, 0, 1)
    assert {{2, 0}, :sweep, _} = Graph.pick(graph, 1, 0, 2)
  end

  test "heading back toward the exit, no battle is skipped" do
    nodes = [{{0, 0}, :clear}] ++ for(x <- 1..4, do: {{x, 0}, :encounter}) ++ [{{-1, 0}, :respite}]
    {graph, _} = Graph.observe(Graph.new(), nodes)
    graph = Graph.visit(graph, {5, 0})
    assert {{4, 0}, :sweep, _} = Graph.pick(graph, 1, 0, 3)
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
    assert Graph.mode(5, 4) == :hustle
    assert {{2, 0}, :hustle, _} = Graph.pick(graph, 5, 4, 2)
  end

  test "a respite in reach is taken instead of the boss" do
    {graph, _} = Graph.observe(Graph.new(), [{{1, 0}, :respite}, {{2, 0}, :boss}])
    assert {{1, 0}, :hustle, "respite is in reach" <> _} = Graph.pick(graph, 5, 4, 2)
    assert {{1, 0}, :sweep, "respite is in reach" <> _} = Graph.pick(graph, 1, 0, 2)
    graph = Graph.kill(graph, {1, 0})
    assert {{2, 0}, _, _} = Graph.pick(graph, 5, 3, 2)
  end

  test "after a floor bump, every node known before it is sealed off and re-detections are ignored" do
    {graph, _} = Graph.observe(Graph.new(), [{{1, 0}, :encounter}, {{2, 0}, :respite}, {{3, 0}, :boss}])
    graph = Graph.visit(graph, {2, 0})
    next = Graph.next_floor(graph, {3, 0})
    assert next.dante == {0, 0}
    assert next.nodes == %{}
    assert MapSet.equal?(next.sealed, MapSet.new([{-2, 0}, {-1, 0}, {0, 0}]))
    {next, :merged} = Graph.observe(next, [{{-2, 0}, :encounter}, {{-1, 0}, :boss}, {{1, 0}, :encounter}, {{2, 0}, :encounter}])
    assert next.nodes == %{{1, 0} => :encounter, {2, 0} => :encounter}
    assert Graph.path_distance(next, {0, 0}, {-2, 0}) == nil
    assert {{1, 0}, _, _} = Graph.pick(next, 1, 0, 3)
  end

  test "sealed cells carry through a second bump" do
    {graph, _} = Graph.observe(Graph.new(), [{{1, 0}, :boss}])
    second = graph |> Graph.next_floor({1, 0}) |> Graph.visit({2, 0}) |> Graph.next_floor({2, 0})
    assert MapSet.equal?(second.sealed, MapSet.new([{-3, 0}, {-2, 0}, {0, 0}]))
  end

  test "exploring picks anything else before a temptation, but a temptation before a cleared node" do
    {graph, _} = Graph.observe(Graph.new(), [{{1, 0}, :temptation}, {{0, 1}, :encounter}, {{-1, 0}, :clear}])
    assert {{0, 1}, _, _} = Graph.pick(graph, 1, 0, 1)
    {graph, _} = Graph.observe(Graph.new(), [{{1, 0}, :temptation}, {{-1, 0}, :clear}])
    assert {{1, 0}, _, _} = Graph.pick(graph, 1, 0, 1)
  end

  test "heading for an exit avoids a temptation unless it is the only way closer" do
    {graph, _} = Graph.observe(Graph.new(), [{{1, 0}, :temptation}, {{0, 1}, :clear}, {{1, 1}, :clear}, {{2, 1}, :respite}])
    assert {{0, 1}, _, _} = Graph.pick(graph, 5, 3, 1)
    {graph, _} = Graph.observe(Graph.new(), [{{1, 0}, :temptation}, {{-1, 0}, :clear}, {{3, 0}, :respite}])
    assert {{1, 0}, _, _} = Graph.pick(graph, 5, 3, 1)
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

  test "a cell refused twice is dead for the floor and survives unblock_all" do
    {graph, _} = Graph.observe(Graph.new(), [{{-1, 0}, :respite}, {{1, 0}, :encounter}])
    graph = Graph.block(graph, {-1, 0})
    refute MapSet.member?(graph.dead, {-1, 0})
    graph = graph |> Graph.unblock_all() |> Graph.block({-1, 0}) |> Graph.unblock_all()
    assert MapSet.member?(graph.dead, {-1, 0})
    assert Graph.kind_cells(graph, :respite) == []
    assert {{1, 0}, :sweep, "exit not found yet" <> _} = Graph.pick(graph, 3, 0, 2)
  end

  test "with several exits the boss wins, then the nearest respite" do
    {graph, _} = Graph.observe(Graph.new(), [{{-1, 0}, :respite}, {{6, 0}, :respite}, {{1, 0}, :encounter}])
    assert %{target: {-1, 0}} = Graph.explain(graph, 3, 9, 2)
    graph = Graph.kill(graph, {-1, 0})
    assert %{target: {6, 0}} = Graph.explain(graph, 3, 9, 2)
    {graph, _} = Graph.observe(graph, [{{9, 0}, :boss}])
    assert %{target: {9, 0}} = Graph.explain(graph, 3, 9, 2)
  end

  test "sweeping away from a known exit hops over one battle to leave it for the way back" do
    nodes = [{{1, 0}, :encounter}, {{2, 0}, :elite}, {{-1, 0}, :respite}]
    {graph, _} = Graph.observe(Graph.new(), nodes)
    assert {{2, 0}, :sweep, _} = Graph.pick(graph, 1, 0, 2)
  end

  test "a target pursued three times with no progress is written off" do
    {graph, _} = Graph.observe(Graph.new(), [{{-1, 0}, :respite}, {{3, 0}, :clear}])
    {graph, nil} = Graph.guard(%{graph | dante: {3, 0}}, 3, 9, 0)
    {graph, nil} = Graph.guard(%{graph | dante: {2, 0}}, 3, 9, 0)
    {graph, nil} = Graph.guard(%{graph | dante: {3, 0}}, 3, 9, 0)
    {graph, {-1, 0}} = Graph.guard(%{graph | dante: {2, 0}}, 3, 9, 0)
    assert MapSet.member?(graph.dead, {-1, 0})
  end

  test "a refused cell is tried again even after turns that could not reach it" do
    {graph, _} = Graph.observe(Graph.new(), [{{0, -1}, :clear}, {{1, -2}, :clear}, {{1, -3}, :clear}, {{1, -1}, :encounter}])
    {graph, nil} = Graph.guard(%{graph | dante: {0, -1}}, 1, 1, 2)
    {graph, nil} = graph |> Graph.block({1, -1}) |> Graph.guard(1, 1, 2)
    graph = Graph.unblock_all(graph)
    {graph, nil} = Graph.guard(%{graph | dante: {1, -3}}, 1, 2, 1)
    {graph, nil} = Graph.guard(%{graph | dante: {1, -3}}, 1, 3, 1)
    {graph, nil} = Graph.guard(%{graph | dante: {1, -2}}, 1, 4, 3)
    assert {{1, -1}, :sweep, _} = Graph.pick(graph, 1, 4, 3)
    assert MapSet.member?(Graph.block(graph, {1, -1}).dead, {1, -1})
  end

  test "progress or a newly revealed node resets the stuck count" do
    {graph, _} = Graph.observe(Graph.new(), [{{-4, 0}, :respite}])
    {graph, nil} = Graph.guard(%{graph | dante: {3, 0}}, 3, 9, 0)
    {graph, nil} = Graph.guard(%{graph | dante: {2, 0}}, 3, 9, 0)
    {graph, nil} = Graph.guard(%{graph | dante: {1, 0}}, 3, 9, 0)
    {_graph, nil} = Graph.guard(%{graph | dante: {0, 0}}, 3, 9, 0)
  end
end
