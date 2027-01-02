defmodule StarlightBot.Schemacraft.Graph do
  @pitch 250
  @battle_kinds [:encounter, :elite]
  @sweep_rolls %{1 => :all, 2 => :all, 3 => 5, 4 => 4, 5 => 4}
  @dead_refusals 2
  @stuck_limit 3
  @outbound_skips 1

  def new, do: %{nodes: %{}, dante: {0, 0}, blocked: MapSet.new(), dead: MapSet.new(), refusals: %{}, streak: nil, wipes: 0, sealed: MapSet.new(), panned: MapSet.new()}

  def next_floor(graph, entered_from) do
    {ox, oy} = entered_from || graph.dante
    known = [graph.dante | Map.keys(graph.nodes) ++ MapSet.to_list(graph.sealed)]
    %{new() | sealed: MapSet.new(known, fn {x, y} -> {x - ox, y - oy} end)}
  end

  def pitch, do: @pitch

  def center({x, y, w, h}), do: {x + w / 2, y + h / 2}

  def cell_for(center, dante_center, dante_cell) do
    {cx, cy} = center
    {dx, dy} = dante_center
    {gx, gy} = dante_cell
    {gx + round((cx - dx) / @pitch), gy + round((cy - dy) / @pitch)}
  end

  def screen_point(cell, dante_center, dante_cell) do
    {cx, cy} = cell
    {gx, gy} = dante_cell
    {dx, dy} = dante_center
    {dx + (cx - gx) * @pitch, dy + (cy - gy) * @pitch}
  end

  def distance({ax, ay}, {bx, by}), do: abs(ax - bx) + abs(ay - by)

  def path_distance(_graph, same, same), do: 0

  def path_distance(graph, from, to) do
    passable = graph.nodes |> Map.keys() |> MapSet.new() |> MapSet.put(graph.dante)
    walk(passable, [from], MapSet.new([from]), to, 1)
  end

  defp walk(_passable, [], _seen, _to, _steps), do: nil

  defp walk(passable, frontier, seen, to, steps) do
    next =
      frontier
      |> Enum.flat_map(fn {x, y} -> [{x + 1, y}, {x - 1, y}, {x, y + 1}, {x, y - 1}] end)
      |> Enum.filter(&(MapSet.member?(passable, &1) and not MapSet.member?(seen, &1)))
      |> Enum.uniq()

    if to in next, do: steps, else: walk(passable, next, MapSet.union(seen, MapSet.new(next)), to, steps + 1)
  end

  defp dist(graph, from, to), do: path_distance(graph, from, to) || distance(from, to)

  def observe(graph, detections) do
    detections = Enum.reject(detections, fn {cell, _kind} -> MapSet.member?(graph.sealed, cell) end)

    seen =
      Enum.reduce(detections, %{}, fn {cell, kind}, acc ->
        Map.update(acc, cell, kind, fn existing -> if existing == :clear or kind == :clear, do: :clear, else: kind end)
      end)

    conflicts = Enum.filter(seen, fn {cell, kind} -> contradicts?(graph.nodes[cell], kind) end)

    if conflicts == [] do
      nodes = Enum.reduce(seen, graph.nodes, fn {cell, kind}, acc -> Map.put(acc, cell, kind) end)
      {%{graph | nodes: nodes}, :merged}
    else
      nodes = Map.new(seen)
      {%{graph | nodes: nodes, blocked: MapSet.new(), panned: MapSet.new(), wipes: graph.wipes + 1}, {:wiped, conflicts}}
    end
  end

  defp contradicts?(nil, _kind), do: false
  defp contradicts?(:clear, _kind), do: false
  defp contradicts?(_known, :clear), do: false
  defp contradicts?(known, kind), do: known != kind

  def panned?(graph, direction), do: MapSet.member?(graph.panned, {graph.dante, direction})

  def mark_panned(graph, direction), do: %{graph | panned: MapSet.put(graph.panned, {graph.dante, direction})}

  def visit(graph, cell), do: %{graph | nodes: Map.put(graph.nodes, cell, :clear), dante: cell}

  def block(graph, cell) do
    count = Map.get(graph.refusals, cell, 0) + 1
    graph = %{graph | blocked: MapSet.put(graph.blocked, cell), refusals: Map.put(graph.refusals, cell, count), streak: nil}
    if count >= @dead_refusals, do: kill(graph, cell), else: graph
  end

  def kill(graph, cell), do: %{graph | dead: MapSet.put(graph.dead, cell)}

  def guard(graph, floor, rolls_used, roll) do
    target = current_target(graph, floor, rolls_used)
    {choice, _mode, _reason} = pick(graph, floor, rolls_used, roll)
    if target == choice or MapSet.member?(graph.blocked, target), do: {graph, nil}, else: pursue(graph, target)
  end

  defp pursue(graph, target) do
    size = map_size(graph.nodes)
    distance = target && dist(graph, graph.dante, target)

    streak =
      case graph.streak do
        {^target, best, count, ^size} when not is_nil(target) and distance >= best -> {target, best, count + 1, size}
        _ when not is_nil(target) -> {target, distance, 1, size}
        _ -> nil
      end

    case streak do
      {target, _best, count, _size} when count >= @stuck_limit -> {%{kill(graph, target) | streak: nil}, target}
      _ -> {%{graph | streak: streak}, nil}
    end
  end

  defp current_target(graph, floor, rolls_used) do
    {target, _reason, _leg} = target(mode(floor, rolls_used), kind_cells(graph, @battle_kinds), kind_cells(graph, :respite), kind_cells(graph, :boss), graph)
    target
  end

  def unblock_all(graph), do: %{graph | blocked: MapSet.new()}

  def kind_cells(graph, kinds) do
    kinds = List.wrap(kinds)
    for {cell, kind} <- graph.nodes, kind in kinds, not MapSet.member?(graph.dead, cell), do: cell
  end

  def mode(floor, rolls_used) do
    case Map.get(@sweep_rolls, floor, 1) do
      :all -> :sweep
      limit when rolls_used < limit -> :sweep
      _ -> :hustle
    end
  end

  def pick(graph, floor, rolls_used, roll) do
    mode = mode(floor, rolls_used)
    reachable = reachable(graph, roll)
    battles = kind_cells(graph, @battle_kinds)
    respite = kind_cells(graph, :respite)
    boss = kind_cells(graph, :boss)

    {target, reason, leg} = target(mode, battles, respite, boss, graph)

    choice =
      case {target, leg} do
        {nil, _leg} -> land_on_battle(reachable, graph, fn _cell -> true end) || explore(reachable, graph)
        {cell, {:inbound, exit}} -> land_on_battle(reachable, graph, &(dist(graph, &1, exit) <= dist(graph, graph.dante, exit))) || approach(reachable, cell, graph, mode, 0)
        {cell, :outbound} -> approach(reachable, cell, graph, mode, @outbound_skips)
        {cell, _leg} -> approach(reachable, cell, graph, mode, 0)
      end

    respite_in_reach = nearest(graph, graph.dante, for({cell, :respite} <- reachable, do: cell))

    cond do
      choice == nil -> {nil, mode, reason}
      respite_in_reach != nil and Map.get(reachable, choice) == :boss -> {respite_in_reach, mode, "respite is in reach, taking it before the boss"}
      true -> {choice, mode, reason_for(reason, target, choice)}
    end
  end

  def explain(graph, floor, rolls_used, roll) do
    mode = mode(floor, rolls_used)
    reachable = reachable(graph, roll)
    battles = kind_cells(graph, @battle_kinds)
    respite = kind_cells(graph, :respite)
    boss = kind_cells(graph, :boss)
    {target, reason, leg} = target(mode, battles, respite, boss, graph)
    {choice, _mode, decision} = pick(graph, floor, rolls_used, roll)

    options =
      reachable
      |> Enum.map(fn {cell, kind} ->
        %{
          cell: cell,
          kind: kind,
          hop: dist(graph, graph.dante, cell),
          from_origin: distance({0, 0}, cell),
          skips: if(kind in @battle_kinds, do: Enum.filter(battles, &skips_battle?(graph, graph.dante, cell, [&1])), else: [])
        }
      end)
      |> Enum.sort_by(&{&1.hop, &1.cell})

    %{
      floor: floor,
      mode: mode,
      rolls_used: rolls_used,
      roll: roll,
      dante: graph.dante,
      nodes: Enum.sort(for {cell, kind} <- graph.nodes, do: {cell, kind}),
      blocked: Enum.sort(MapSet.to_list(graph.blocked)),
      dead: Enum.sort(MapSet.to_list(graph.dead)),
      unvisited_battles: Enum.sort(battles),
      exits: %{respite: Enum.sort(respite), boss: Enum.sort(boss)},
      target: target,
      leg: leg_name(leg),
      target_reason: reason,
      options: options,
      choice: choice,
      decision: decision
    }
  end

  defp leg_name({:inbound, _exit}), do: :inbound
  defp leg_name(leg), do: leg

  defp reason_for(reason, nil, _cell), do: "#{reason}, consuming battles on the way or hopping to expose fog"
  defp reason_for(reason, target, target), do: "#{reason}, target is in reach"
  defp reason_for(reason, target, _cell), do: "#{reason}, moving toward #{inspect(target)}"

  defp reachable(graph, roll) do
    graph.nodes
    |> Enum.filter(fn {cell, _kind} ->
      d = dist(graph, graph.dante, cell)
      d >= 1 and (roll == nil or d <= roll) and not MapSet.member?(graph.blocked, cell) and not MapSet.member?(graph.dead, cell)
    end)
    |> Map.new()
  end

  defp target(mode, battles, respite, boss, graph) do
    case {exit_cell(respite, boss, graph), mode} do
      {nil, _mode} -> {nil, "exit not found yet", :explore}
      {exit, :hustle} -> {exit, exit_reason(exit, boss), :direct}
      {exit, :sweep} when battles == [] -> {exit, exit_reason(exit, boss), :direct}
      {exit, :sweep} -> sweep_target(graph, battles, exit)
    end
  end

  defp exit_cell([], [], _graph), do: nil
  defp exit_cell(respite, boss, graph), do: Enum.min_by(boss ++ respite, &{if(&1 in boss, do: 0, else: 1), dist(graph, graph.dante, &1), &1})

  defp exit_reason(exit, boss), do: if(exit in boss, do: "heading to boss", else: "heading to respite")

  defp sweep_target(graph, battles, exit) do
    here = dist(graph, graph.dante, exit)
    {ahead, level_or_behind} = Enum.split_with(battles, &(dist(graph, &1, exit) > here))

    cond do
      ahead != [] -> {far_end(graph, ahead, exit), "sweeping, hopping to the far end away from the exit", :outbound}
      true -> {nearest(graph, graph.dante, level_or_behind), "sweeping, hopping back toward the exit over unvisited battles", {:inbound, exit}}
    end
  end

  defp land_on_battle(reachable, graph, allowed?) do
    unvisited = kind_cells(graph, @battle_kinds)

    reachable
    |> Enum.filter(fn {cell, kind} ->
      kind in @battle_kinds and allowed?.(cell) and not skips_battle?(graph, graph.dante, cell, unvisited)
    end)
    |> Enum.max_by(fn {cell, _kind} -> {dist(graph, graph.dante, cell), -distance({0, 0}, cell)} end, fn -> nil end)
    |> case do
      nil -> nil
      {cell, _kind} -> cell
    end
  end

  defp skips_battle?(graph, from, to, battles), do: skipped_battles(graph, from, to, battles) != []

  defp skipped_battles(graph, from, to, battles) do
    Enum.filter(battles, fn battle ->
      battle != to and dist(graph, from, battle) + dist(graph, battle, to) == dist(graph, from, to)
    end)
  end

  defp far_end(graph, battles, exit), do: Enum.max_by(battles, &{dist(graph, &1, exit), -dist(graph, graph.dante, &1)})

  defp nearest(graph, from, cells), do: Enum.min_by(cells, &dist(graph, from, &1), fn -> nil end)

  defp approach(reachable, target, graph, mode, allowance) do
    reachable
    |> avoiding_temptations(target, graph)
    |> without_skips(graph, mode, allowance)
    |> Enum.min_by(
      fn {cell, kind} -> {dist(graph, cell, target), kind_penalty(kind), dist(graph, graph.dante, cell)} end,
      fn -> nil end
    )
    |> case do
      nil -> nil
      {cell, _kind} -> cell
    end
  end

  defp avoiding_temptations(reachable, target, graph) do
    here = dist(graph, graph.dante, target)
    others = Map.reject(reachable, fn {_cell, kind} -> kind == :temptation end)

    if Enum.any?(others, fn {cell, _kind} -> dist(graph, cell, target) < here end), do: others, else: reachable
  end

  defp without_skips(reachable, graph, :sweep, allowance) do
    unvisited = kind_cells(graph, @battle_kinds)

    case Enum.reject(reachable, fn {cell, _kind} -> length(skipped_battles(graph, graph.dante, cell, unvisited)) > allowance end) do
      [] -> Map.to_list(reachable)
      inching -> inching
    end
  end

  defp without_skips(reachable, _graph, _mode, _allowance), do: Map.to_list(reachable)

  defp explore(reachable, graph) do
    reachable
    |> candidates()
    |> Enum.max_by(fn {cell, kind} -> {-kind_penalty(kind), dist(graph, graph.dante, cell), distance({0, 0}, cell)} end, fn -> nil end)
    |> case do
      nil -> nil
      {cell, _kind} -> cell
    end
  end

  defp candidates(reachable) do
    fresh = Enum.reject(reachable, fn {_cell, kind} -> kind == :clear end)
    if fresh == [], do: Map.to_list(reachable), else: fresh
  end

  defp kind_penalty(:encounter), do: 0
  defp kind_penalty(:elite), do: 0
  defp kind_penalty(:respite), do: 0
  defp kind_penalty(:boss), do: 0
  defp kind_penalty(:event), do: 2
  defp kind_penalty(:temptation), do: 4
  defp kind_penalty(:clear), do: 3
  defp kind_penalty(_kind), do: 1
end
