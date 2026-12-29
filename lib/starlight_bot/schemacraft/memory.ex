defmodule StarlightBot.Schemacraft.Memory do
  alias StarlightBot.Automation.RunMemory
  alias StarlightBot.Ctx
  alias StarlightBot.Schemacraft.{Graph, Scoring, Tiers}

  @key :sc

  def initial(runs_total \\ 1) do
    %{
      runs_total: runs_total,
      runs_done: 0,
      trace_id: Calendar.strftime(DateTime.utc_now(), "%Y-%m-%d_%H-%M-%S"),
      floor: 1,
      sinners: [],
      slivers: %{},
      universal_slivers: 0,
      universal_uses: 0,
      exchange_uses: 0,
      graph: Graph.new(),
      rolls_used: 0,
      roll: nil,
      pending_cell: nil,
      next_battle: :normal,
      floor_bump_locked?: false,
      pack: nil,
      pending_drops: [],
      battles: 0,
      stage: "starting"
    }
  end

  def start(ctx, runs_total \\ 1) do
    RunMemory.put(ctx, :context, :schemacraft)
    RunMemory.put(ctx, @key, initial(runs_total))
    :ok
  end

  def finish_run(ctx) do
    update(ctx, fn state ->
      %{initial(state.runs_total) | runs_done: state.runs_done + 1, trace_id: state.trace_id, stage: "starting next run"}
    end)
  end

  def get(ctx), do: RunMemory.get(ctx, @key, initial())

  def update(ctx, fun), do: RunMemory.update(ctx, @key, initial(), fun)

  def put(ctx, key, value), do: update(ctx, &Map.put(&1, key, value))

  def stage(ctx, text), do: put(ctx, :stage, text)

  def event(ctx, kind, text) do
    Ctx.log(ctx, kind, text, tag: :decision)
  end

  def current_floor(ctx), do: get(ctx).floor

  def graph(ctx), do: get(ctx).graph

  def put_graph(ctx, graph), do: put(ctx, :graph, graph)

  def entry_from_result(%{profile: profile, kind: kind}) do
    %{sinner: profile.sinner, profile_id: profile.id, name: profile.name_en || profile.name, uptie: if(kind == :uptie, do: 3, else: 1)}
  end

  def set_sinners(ctx, sinners) do
    floor = max(current_floor(ctx), Scoring.min_floor_for_count(length(sinners)))
    sinners = decorate(sinners)
    update(ctx, fn state -> %{state | sinners: sinners, floor: floor} end)
  end

  def sync_team(ctx, scanned) do
    known = get(ctx).sinners

    entries =
      Enum.map(scanned, fn entry ->
        case Enum.find(known, &(&1.sinner == entry.sinner and &1.profile_id == entry.profile_id)) do
          nil -> entry
          existing -> %{entry | uptie: existing.uptie || entry.uptie}
        end
      end)

    set_sinners(ctx, entries)
  end

  def set_uptie(ctx, sinner, uptie) do
    update(ctx, fn state ->
      sinners = Enum.map(state.sinners, fn s -> if s.sinner == sinner, do: %{s | uptie: uptie}, else: s end)
      %{state | sinners: sinners}
    end)
  end

  def take_identity(ctx, entry, replaced) do
    [entry] = decorate([entry])

    update(ctx, fn state ->
      without = Enum.reject(state.sinners, &(&1.sinner == entry.sinner or (replaced && &1.sinner == replaced.sinner)))
      drops = if replaced && replaced.sinner != entry.sinner, do: [replaced | state.pending_drops], else: state.pending_drops
      %{state | sinners: without ++ [entry], pending_drops: drops}
    end)
  end

  defp decorate(entries) do
    tiers = Tiers.load()
    Enum.map(entries, &Map.put(&1, :tier, Tiers.name(tiers, &1.profile_id)))
  end

  def clear_drops(ctx), do: put(ctx, :pending_drops, [])

  @sliver_uptie_cost %{1 => 2, 2 => 3, 3 => 3}

  def add_slivers(ctx, sinner, count) do
    state = get(ctx)
    {slivers, sinners, ups} = auto_uptie(Map.update(state.slivers, sinner, count, &(&1 + count)), state.sinners, sinner, [])
    update(ctx, fn state -> %{state | slivers: slivers, sinners: sinners} end)

    Enum.each(ups, fn {from, cost} ->
      event(ctx, :ok, "#{sinner} has enough slivers, uptie #{from} to #{from + 1} (spent #{cost})")
    end)
  end

  def add_universal_slivers(ctx, count) do
    update(ctx, fn state -> %{state | universal_slivers: state.universal_slivers + count} end)
  end

  defp auto_uptie(slivers, sinners, sinner, ups) do
    with %{uptie: uptie} when is_integer(uptie) <- Enum.find(sinners, &(&1.sinner == sinner)),
         cost when is_integer(cost) <- @sliver_uptie_cost[uptie],
         owned when owned >= cost <- Map.get(slivers, sinner, 0) do
      slivers = Map.put(slivers, sinner, owned - cost)
      sinners = Enum.map(sinners, fn s -> if s.sinner == sinner, do: %{s | uptie: uptie + 1}, else: s end)
      auto_uptie(slivers, sinners, sinner, ups ++ [{uptie, cost}])
    else
      _ -> {slivers, sinners, ups}
    end
  end

  def bump_uptie(ctx, sinner) do
    update(ctx, fn state ->
      sinners = Enum.map(state.sinners, fn s -> if s.sinner == sinner, do: %{s | uptie: min((s.uptie || 1) + 1, 4)}, else: s end)
      %{state | sinners: sinners}
    end)
  end

  def bump_floor(ctx) do
    update(ctx, fn state ->
      if state.floor_bump_locked? do
        state
      else
        %{state | floor: min(state.floor + 1, 5), floor_bump_locked?: true, graph: Graph.new(), rolls_used: 0, roll: nil, pending_cell: nil}
      end
    end)
  end

  def unlock_floor_bump(ctx) do
    if get(ctx).floor_bump_locked?, do: put(ctx, :floor_bump_locked?, false), else: :ok
  end
end
