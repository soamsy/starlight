defmodule StarlightBot.Schemacraft.Board do
  alias StarlightBot.Navigation.DSL
  alias StarlightBot.Schemacraft.{Graph, IO, Memory, Screens, Tiers, Trace}

  @node_hooks [
    {:sc_graph_node_clear, :clear},
    {:sc_graph_node_encounter, :encounter},
    {:sc_graph_node_encounter_elite, :elite},
    {:sc_graph_node_event, :event},
    {:sc_graph_node_boss_event, :event},
    {:sc_graph_node_respite, :respite},
    {:sc_graph_node_boss, :boss}
  ]
  @floor_hooks for n <- 1..5, do: {n, :"sc_graph_floor_#{n}"}
  @roll_hooks for n <- 1..6, do: {n, :"sc_graph_roll_#{n}"}
  @roll_tries 8
  @dante_tries 8
  @uptie_settle_ms 700
  @universal_use_limit 12
  @exchange_limit 5
  @event_scroll_limit 8
  @event_scroll_clicks 3
  @event_scroll_settle_ms 500
  @uptie_find_tries 3
  @enter_wait_ms 2_500
  @respite_sinners ~w(yi_sang faust don_quixote ryoshu meursault hong_lu heathcliff ishmael rodion sinclair outis gregor)

  def graph_turn(ctx) do
    Memory.stage(ctx, "on the schema map")
    sync_floor(ctx)
    arrive(ctx)

    with :ok <- roll_if_needed(ctx),
         {:ok, frame, dante_rect, matches} <- await_dante(ctx) do
      survey_and_move(ctx, frame, dante_rect, matches)
    end
  end

  defp sync_floor(ctx) do
    frame = IO.frame()
    seen = for {n, hook} <- @floor_hooks, IO.visible_in?(frame, hook), do: n
    current = Memory.current_floor(ctx)

    case Enum.max(seen, fn -> nil end) do
      n when is_integer(n) and n > current ->
        Memory.event(ctx, :info, "map shows floor #{n}, memory said #{current}, updating")
        Memory.update(ctx, fn state -> %{state | floor: n, graph: Graph.new(), rolls_used: 0} end)

      n when is_integer(n) and n < current ->
        Memory.event(ctx, :info, "map shows floor #{n} but memory is on #{current}, keeping #{current}")

      _ ->
        :ok
    end
  end

  defp arrive(ctx) do
    mem = Memory.get(ctx)

    case mem.pending_cell do
      nil ->
        :ok

      cell ->
        Memory.update(ctx, fn state -> %{state | graph: Graph.visit(state.graph, cell), pending_cell: nil} end)
        Memory.event(ctx, :info, "arrived at cell #{inspect(cell)}, now centered on Dante")
    end
  end

  defp roll_if_needed(ctx) do
    if IO.visible?(:sc_graph_no_rolls_yet) do
      Memory.event(ctx, :info, "rolling the dice")

      with :ok <- IO.click_until_gone(ctx, :sc_graph_no_rolls_yet, tries: @roll_tries, every: 700) do
        IO.sleep(400)
        IO.move(ctx, :sc_graph_safe_hover_area)
        Memory.update(ctx, fn state -> %{state | rolls_used: state.rolls_used + 1, graph: Graph.unblock_all(state.graph)} end)
        IO.sleep(600)
        :ok
      end
    else
      :ok
    end
  end

  defp await_dante(ctx, tries \\ @dante_tries) do
    frame = IO.frame()
    matches = IO.rects_batch(frame, [:sc_graph_dante | Enum.map(@node_hooks, &elem(&1, 0))])

    case matches[:sc_graph_dante] do
      [rect | _] ->
        {:ok, frame, rect, matches}

      _ when tries > 0 ->
        IO.sleep(500)
        await_dante(ctx, tries - 1)

      _ ->
        {:error, :dante_not_found_on_map}
    end
  end

  defp survey_and_move(ctx, frame, dante_rect, matches) do
    mem = Memory.get(ctx)
    dante_center = Graph.center(dante_rect)
    roll = read_roll(frame)

    found =
      for {hook, kind} <- @node_hooks, rect <- Map.get(matches, hook, []) do
        center = Graph.center(rect)
        {Graph.cell_for(center, dante_center, mem.graph.dante), kind, rect}
      end
      |> Enum.reject(fn {cell, _kind, _rect} -> cell == mem.graph.dante end)

    detections = Enum.map(found, fn {cell, kind, _rect} -> {cell, kind} end)
    {graph, outcome} = Graph.observe(mem.graph, detections)

    case outcome do
      :merged -> :ok
      {:wiped, conflicts} -> Memory.event(ctx, :error, "map memory contradicted what is on screen (#{inspect(conflicts)}), wiped and rebuilt from this view")
    end

    Memory.update(ctx, fn state -> %{state | graph: graph, roll: roll} end)
    log_survey(ctx, graph, roll, mem)

    {cell, mode, reason} = Graph.pick(graph, mem.floor, mem.rolls_used, roll)
    Memory.event(ctx, :info, "map decision (floor #{mem.floor}, roll #{inspect(roll)}, #{mode}): #{reason}")
    Trace.step(ctx, Graph.explain(graph, mem.floor, mem.rolls_used, roll))

    case cell do
      nil -> {:error, {:no_reachable_node, graph.dante, roll}}
      cell -> enter_node(ctx, cell, Map.get(graph.nodes, cell), found, dante_center, graph)
    end
  end

  defp log_survey(ctx, graph, roll, mem) do
    counts = graph.nodes |> Map.values() |> Enum.frequencies()
    Memory.event(ctx, :info, "map: dante at #{inspect(graph.dante)}, roll #{inspect(roll)}, rolls used #{mem.rolls_used}, nodes #{inspect(counts)}")
  end

  defp read_roll(frame) do
    Enum.find_value(@roll_hooks, fn {n, hook} -> if IO.visible_in?(frame, hook), do: n end)
  end

  defp enter_node(ctx, cell, kind, found, dante_center, graph) do
    point =
      case Enum.find(found, fn {c, _k, _r} -> c == cell end) do
        {_, _, rect} -> Graph.center(rect)
        nil -> Graph.screen_point(cell, dante_center, graph.dante)
      end

    Memory.event(ctx, :info, "clicking #{kind} node at cell #{inspect(cell)}")

    case click_and_confirm(ctx, point, 2) do
      :ok ->
        Trace.note(ctx, "enter", %{cell: cell, kind: kind, result: :entered})
        Memory.update(ctx, fn state -> %{state | pending_cell: cell, next_battle: if(kind == :boss, do: :boss, else: :normal)} end)
        IO.sleep(2_500)
        :ok

      :unreachable ->
        Memory.event(ctx, :info, "cell #{inspect(cell)} did not offer an enter prompt, treating it as unreachable this roll")
        Trace.note(ctx, "enter", %{cell: cell, kind: kind, result: :unreachable})
        Memory.update(ctx, fn state -> %{state | graph: Graph.block(state.graph, cell)} end)
        :ok

      {:error, _} = error ->
        error
    end
  end

  defp click_and_confirm(_ctx, _point, 0), do: :unreachable

  defp click_and_confirm(ctx, point, tries) do
    with :ok <- IO.click_point(ctx, point) do
      if IO.wait(:sc_graph_enter_confirm, @enter_wait_ms) do
        IO.click(ctx, :sc_graph_enter_confirm)
      else
        click_and_confirm(ctx, point, tries - 1)
      end
    end
  end

  def respite(ctx) do
    Memory.stage(ctx, "respite")
    mem = Memory.get(ctx)
    uses = Map.get(mem, :universal_uses, 0)

    exchanges = Map.get(mem, :exchange_uses, 0)

    cond do
      IO.visible?(:sc_respite_exchange_ego_slivers_available) and exchanges < @exchange_limit ->
        open_exchanger(ctx, exchanges)

      IO.visible?(:sc_respite_use_universal_sliver_available) and uses < @universal_use_limit ->
        use_universal_sliver(ctx, uses)

      true ->
        if uses >= @universal_use_limit, do: Memory.event(ctx, :info, "universal sliver spending hit the limit of #{@universal_use_limit} at this respite, moving on")
        if exchanges >= @exchange_limit, do: Memory.event(ctx, :info, "ego sliver exchange hit the limit of #{@exchange_limit} at this respite, moving on")
        Memory.put(ctx, :universal_uses, 0)
        Memory.put(ctx, :exchange_uses, 0)
        respite_action(ctx, mem)
    end
  end

  defp open_exchanger(ctx, exchanges) do
    Memory.put(ctx, :exchange_uses, exchanges + 1)
    Memory.event(ctx, :info, "ego slivers available to exchange, opening the exchanger (use #{exchanges + 1})")

    with :ok <- IO.click(ctx, :sc_respite_exchange_ego_slivers) do
      case IO.wait_screen_change(Screens.__nav_screens__(), :sc_respite, 10_000) do
        {:ok, screen} -> Memory.event(ctx, :info, "respite: now on #{screen}")
        :timeout -> {:error, :exchanger_never_appeared}
      end
    end
  end

  def exchanger(ctx) do
    Memory.stage(ctx, "ego sliver exchanger")
    Memory.event(ctx, :info, "exchanger: converting the maximum")

    with :ok <- IO.click(ctx, :sc_respite_exchanger_max_conversions),
         :ok <- IO.click(ctx, :sc_respite_exchanger_confirm) do
      IO.sleep(500)

      case IO.wait_screen_change(Screens.__nav_screens__(), :sc_respite_exchanger, 10_000) do
        {:ok, screen} -> Memory.event(ctx, :info, "exchanger: confirmed, now on #{screen}")
        :timeout -> {:error, :exchanger_never_closed}
      end
    end
  end

  defp use_universal_sliver(ctx, uses) do
    Memory.put(ctx, :universal_uses, uses + 1)
    Memory.event(ctx, :info, "universal sliver available, opening the allocation screen (use #{uses + 1})")

    with :ok <- IO.click(ctx, :sc_respite_use_universal_sliver) do
      case IO.wait_screen_change(Screens.__nav_screens__(), :sc_respite, 10_000) do
        {:ok, screen} -> Memory.event(ctx, :info, "respite: now on #{screen}")
        :timeout -> {:error, :universal_sliver_screen_never_appeared}
      end
    end
  end

  defp respite_action(ctx, mem) do
    {option, label} = if mem.floor <= 3, do: {:sc_respite_uptie, "uptie"}, else: {:sc_respite_bonus_roll, "free dice roll"}
    Memory.event(ctx, :info, "respite on floor #{mem.floor}: choosing #{label}")

    with :ok <- IO.click(ctx, option),
         :ok <- IO.click(ctx, :sc_respite_confirm) do
      case IO.wait_screen_change(Screens.__nav_screens__(), :sc_respite, 10_000) do
        {:ok, screen} -> Memory.event(ctx, :info, "respite: now on #{screen}")
        :timeout -> Memory.event(ctx, :info, "still on the respite screen after confirming")
      end

      :ok
    end
  end

  def respite_unclaimed_rewards(ctx) do
    Memory.stage(ctx, "respite unclaimed rewards")
    Memory.event(ctx, :info, "unclaimed rewards prompt, moving on")

    with :ok <- IO.click(ctx, :sc_respite_unclaimed_rewards) do
      IO.wait_gone(:sc_respite_unclaimed_rewards, 5_000)
      :ok
    end
  end

  def respite_uptie(ctx, label \\ "respite uptie", leave_hook \\ :sc_respite_uptie_selection) do
    Memory.stage(ctx, label)
    tiers = Tiers.load()
    scan_region = IO.region(:sc_respite_uptie_scan_area)

    if scan_region == nil do
      {:error, :sc_respite_uptie_scan_area_missing}
    else
      IO.sleep(@uptie_settle_ms)
      {frame, equipped} = find_equipped(scan_region, @uptie_find_tries)

      Memory.sync_team(ctx, Enum.map(equipped, &team_entry/1))
      Memory.event(ctx, :info, "#{label}: #{length(equipped)} equipped identit(ies) on the team")

      candidates = uptie_candidates(ctx, frame, equipped)
      ranked = Enum.sort_by(candidates, fn c -> {Tiers.sort_key(tiers, c.result.profile.id), -c.result.score} end)
      spec = [safe_area: :sc_respite_uptie_safe_area, ready: :sc_respite_uptie_confirm_ready, confirm: :sc_respite_uptie_confirm]
      uptie_pick(ctx, ranked, tiers, label, spec, {leave_hook, 12_000})
    end
  end

  defp find_equipped(scan_region, tries) do
    frame = IO.frame()
    unequipped = IO.rects(frame, :sc_respite_uptie_selection_unequipped)
    results = IO.scan_profiles(frame, scan_region, min_confidence: 0.85, scale: 113, mask_bottom: 20)

    case equipped_sinners(results, unequipped) do
      [] when tries > 1 ->
        IO.sleep(@uptie_settle_ms)
        find_equipped(scan_region, tries - 1)

      equipped ->
        {frame, equipped}
    end
  end

  defp equipped_sinners(results, unequipped) do
    for sinner <- @respite_sinners,
        region = IO.region(:"sc_respite_uptie_#{String.replace(sinner, "_", "")}"),
        region != nil,
        not Enum.any?(unequipped, &IO.inside?(IO.center(&1), region)),
        best = best_in_region(results, sinner, region) do
      %{sinner: sinner, region: region, result: best}
    end
  end

  defp best_in_region(results, sinner, region) do
    results
    |> Enum.filter(&(&1.profile.sinner == sinner and IO.inside?(IO.center(&1.rect), region)))
    |> Enum.max_by(& &1.score, fn -> nil end)
  end

  def team_entry(%{sinner: sinner, result: result}) do
    %{
      sinner: sinner,
      profile_id: result.profile.id,
      name: result.profile.name_en || result.profile.name,
      uptie: if(result.kind == :uptie, do: 3, else: 1)
    }
  end

  defp uptie_candidates(ctx, frame, equipped) do
    marks = for before <- 1..3, rect <- IO.rects(frame, :"sc_respite_uptie_#{before}_#{before + 1}"), do: {before, rect}

    ready =
      for entry <- equipped,
          {before, rect} <- marks,
          IO.inside?(IO.center(rect), entry.region) do
        Memory.set_uptie(ctx, entry.sinner, before)
        Memory.event(ctx, :info, "  #{entry.sinner} can uptie from #{before} to #{before + 1}")
        Map.put(entry, :before, before)
      end

    if ready == [] do
      Memory.event(ctx, :info, "no uptie markers matched, falling back to every equipped identity")
      Enum.map(equipped, &Map.put(&1, :before, nil))
    else
      ready
    end
  end

  def uptie_pick(_ctx, [], _tiers, _label, _spec, _leave), do: {:error, :no_equipped_identity_found_for_uptie}

  def uptie_pick(ctx, [best | rest], tiers, label, spec, {leave_hook, leave_ms}) do
    Memory.event(ctx, :info, "#{label}: #{length(rest) + 1} candidate(s), best #{best.result.profile.name_en || best.result.profile.name} (#{Tiers.name(tiers, best.result.profile.id)})")
    Process.put(:sc_uptie_choice, best)
    IO.click_rect(ctx, best.result.rect)

    fallbacks =
      Enum.map(rest, fn candidate ->
        fn ->
          Process.put(:sc_uptie_choice, candidate)
          IO.click_rect(ctx, candidate.result.rect)
        end
      end)

    with :ok <- IO.confirm_loop(ctx, label, spec, fallbacks) do
      record_uptie(ctx, Process.get(:sc_uptie_choice), label)
      IO.wait_gone(leave_hook, leave_ms)
      :ok
    end
  end

  defp record_uptie(ctx, %{sinner: sinner, before: nil}, _label), do: Memory.bump_uptie(ctx, sinner)

  defp record_uptie(ctx, %{sinner: sinner, before: before}, label) do
    Memory.set_uptie(ctx, sinner, before + 1)
    Memory.event(ctx, :ok, "#{label}: #{sinner} is now uptie #{before + 1}")
  end

  def event(ctx) do
    Memory.stage(ctx, "event node")
    scroll_event_to_bottom(ctx, @event_scroll_limit)
    _ = IO.click(ctx, :sc_event_decline)

    if IO.wait(:sc_event_confirm, 2_500) do
      finish_event(ctx)
    else
      Memory.event(ctx, :info, "decline did not bring up the confirm, cycling the option regions")

      reached =
        Enum.find(0..4, fn n ->
          _ = IO.click(ctx, :"sc_event_#{n}")
          IO.wait(:sc_event_confirm, 1_500)
        end)

      if reached, do: finish_event(ctx), else: {:error, :event_confirm_never_appeared}
    end
  end

  defp scroll_event_to_bottom(ctx, tries_left) do
    cond do
      not IO.visible?(:sc_event_can_scroll_down) ->
        :ok

      tries_left == 0 ->
        Memory.event(ctx, :info, "event options still scrollable after #{@event_scroll_limit} scrolls, continuing")

      true ->
        if tries_left == @event_scroll_limit, do: Memory.event(ctx, :info, "event options can scroll down, scrolling to the bottom")
        _ = IO.move(ctx, :sc_event_0)
        _ = IO.act(ctx, [DSL.scroll_down(@event_scroll_clicks)])
        IO.sleep(@event_scroll_settle_ms)
        scroll_event_to_bottom(ctx, tries_left - 1)
    end
  end

  defp finish_event(ctx) do
    with :ok <- IO.click_until_gone(ctx, :sc_event_confirm, tries: 5, every: 1_500) do
      IO.wait_gone(:sc_event, 8_000)
      :ok
    end
  end
end
