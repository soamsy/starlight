defmodule StarlightBot.Schemacraft.Board do
  alias StarlightBot.Navigation.DSL
  alias StarlightBot.SinnerProfiles
  alias StarlightBot.Schemacraft.{Graph, IO, Memory, Tiers, Trace, Uptie}

  @node_hooks [
    {:sc_graph_node_clear, :clear},
    {:sc_graph_node_encounter, :encounter},
    {:sc_graph_node_encounter_elite, :elite},
    {:sc_graph_node_event, :event},
    {:sc_graph_node_temptation, :temptation},
    {:sc_graph_node_boss_event, :event},
    {:sc_graph_node_respite, :respite},
    {:sc_graph_node_boss, :boss},
    {:sc_graph_node_boss_final, :boss}
  ]
  @floor_hooks for n <- 1..5, do: {n, :"sc_graph_floor_#{n}"}
  @roll_hooks for n <- 1..6, do: {n, :"sc_graph_roll_#{n}"}
  @roll_tries 8
  @dante_tries 8
  @universal_use_limit 12
  @exchange_limit 5
  @exchanger_settle_ms 3_000
  @event_scroll_limit 8
  @event_scroll_clicks 3
  @event_scroll_settle_ms 500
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

    {graph, stuck} = Graph.guard(graph, mem.floor, mem.rolls_used)
    if stuck, do: Memory.event(ctx, :error, "kept heading for #{inspect(stuck)} without getting anywhere, writing it off")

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

      :blocked ->
        Memory.event(ctx, :info, "cell #{inspect(cell)} showed the unreachable popup, recovering")
        Trace.note(ctx, "enter", %{cell: cell, kind: kind, result: :blocked})
        Memory.update(ctx, fn state -> %{state | graph: Graph.block(state.graph, cell)} end)
        recover_from_unreachable(ctx)

      {:error, _} = error ->
        error
    end
  end

  defp recover_from_unreachable(ctx) do
    with :ok <- IO.act(ctx, [DSL.key(:esc)]) do
      IO.wait_gone(:sc_graph_unreachable, 3_000)
      IO.sleep(500)

      with :ok <- IO.click(ctx, :sc_graph_team_loadout), do: close_loadout(ctx)
    end
  end

  defp close_loadout(ctx) do
    if IO.wait_gone(:sc_graph_dante, 3_000) and IO.visible?(:sc_exit_available) do
      with :ok <- IO.act(ctx, [DSL.key(:esc)]) do
        IO.wait(:sc_graph_dante, 5_000)
        :ok
      end
    else
      Memory.event(ctx, :info, "team loadout did not open after the click, carrying on")
      :ok
    end
  end

  defp click_and_confirm(_ctx, _point, 0), do: :unreachable

  defp click_and_confirm(ctx, point, tries) do
    with :ok <- IO.click_point(ctx, point) do
      cond do
        not IO.wait({:any, [:sc_graph_enter_confirm, :sc_graph_unreachable]}, @enter_wait_ms) -> click_and_confirm(ctx, point, tries - 1)
        IO.visible?(:sc_graph_unreachable) -> :blocked
        true -> IO.click(ctx, :sc_graph_enter_confirm)
      end
    end
  end

  def respite(ctx) do
    Memory.stage(ctx, "respite")
    mem = Memory.get(ctx)
    uses = mem.universal_uses
    exchanges = mem.exchange_uses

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
      IO.leave_screen(ctx, :sc_respite, 10_000, "respite", :exchanger_never_appeared)
    end
  end

  def exchanger(ctx) do
    Memory.stage(ctx, "ego sliver exchanger")
    Memory.event(ctx, :info, "exchanger: converting the maximum")

    with :ok <- IO.click(ctx, :sc_respite_exchanger_max_conversions),
         :ok <- IO.click(ctx, :sc_respite_exchanger_confirm) do
      IO.sleep(500)

      with :ok <- IO.leave_screen(ctx, :sc_respite_exchanger, 10_000, "exchanger", :exchanger_never_closed) do
        IO.wait_gone(:sc_respite_exchange_ego_slivers_available, @exchanger_settle_ms)
        :ok
      end
    end
  end

  defp use_universal_sliver(ctx, uses) do
    Memory.put(ctx, :universal_uses, uses + 1)
    Memory.event(ctx, :info, "universal sliver available, opening the allocation screen (use #{uses + 1})")

    with :ok <- IO.click(ctx, :sc_respite_use_universal_sliver) do
      IO.leave_screen(ctx, :sc_respite, 10_000, "respite", :universal_sliver_screen_never_appeared)
    end
  end

  defp respite_action(ctx, mem) do
    {option, label} = if mem.floor <= 3, do: {:sc_respite_uptie, "uptie"}, else: {:sc_respite_bonus_roll, "free dice roll"}
    Memory.event(ctx, :info, "respite on floor #{mem.floor}: choosing #{label}")

    with :ok <- IO.click(ctx, option),
         :ok <- IO.click(ctx, :sc_respite_confirm) do
      IO.leave_screen(ctx, :sc_respite, 10_000, "respite")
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
    anonymous? = leave_hook == :sc_respite_universal_slivers

    if scan_region == nil do
      {:error, :sc_respite_uptie_scan_area_missing}
    else
      {frame, equipped} = IO.find_settled(fn -> find_equipped(scan_region, anonymous?) end)

      Memory.sync_team(ctx, Enum.map(equipped, &Memory.entry_from_result(&1.result)))
      Memory.event(ctx, :info, "#{label}: #{length(equipped)} equipped identit(ies) on the team")

      candidates = uptie_candidates(ctx, frame, equipped)
      ranked = Enum.sort_by(candidates, &rank_key(&1, tiers))
      spec = [safe_area: :sc_respite_uptie_safe_area, ready: :sc_respite_uptie_confirm_ready, confirm: :sc_respite_uptie_confirm]
      Uptie.pick(ctx, ranked, tiers, label, spec, {leave_hook, 12_000}, consumes_slivers: leave_hook == :sc_respite_universal_slivers)
    end
  end

  defp rank_key(%{result: %{profile: %{id: nil}}} = candidate, _tiers), do: {1, {0, 0}, -(candidate.before || 0)}
  defp rank_key(candidate, tiers), do: {0, Tiers.sort_key(tiers, candidate.result.profile.id), -candidate.result.score}

  defp find_equipped(scan_region, anonymous?) do
    frame = IO.frame()
    unequipped = IO.rects(frame, :sc_respite_uptie_selection_unequipped)
    results = IO.scan_profiles(frame, scan_region, min_confidence: 0.83, scale: 114, mask_bottom: 20)
    {frame, equipped_sinners(results, unequipped, anonymous?)}
  end

  defp equipped_sinners(results, unequipped, anonymous?) do
    for sinner <- @respite_sinners,
        region = IO.region(:"sc_respite_uptie_#{String.replace(sinner, "_", "")}"),
        region != nil,
        not Enum.any?(unequipped, &IO.inside?(IO.center(&1), region)),
        best = best_in_region(results, sinner, region) || (anonymous? && anonymous_result(sinner, region)) do
      %{sinner: sinner, region: region, result: best}
    end
  end

  defp anonymous_result(sinner, region) do
    profile = %{id: nil, sinner: sinner, name: nil, name_en: "#{SinnerProfiles.label(sinner)} (unidentified)"}
    %{profile: profile, kind: :base, rect: region, score: 0.0}
  end

  defp best_in_region(results, sinner, region) do
    results
    |> Enum.filter(&(&1.profile.sinner == sinner and IO.inside?(IO.center(&1.rect), region)))
    |> Enum.max_by(& &1.score, fn -> nil end)
  end

  defp uptie_candidates(ctx, frame, equipped) do
    marks = for before <- 1..3, rect <- IO.rects(frame, :"sc_respite_uptie_#{before}_#{before + 1}"), do: {before, rect}

    pairs =
      for entry <- equipped, {before, rect} <- marks, IO.inside?(IO.center(rect), entry.region), do: {entry, before}

    Uptie.candidates(ctx, pairs, equipped, "equipped identity")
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

  def temptation(ctx) do
    Memory.stage(ctx, "temptation node")
    pick_default = fn -> IO.click(ctx, :sc_temptation_default_option) end
    _ = pick_default.()
    spec = [ready: :sc_temptation_confirm_ready, confirm: :sc_temptation_confirm]

    with :ok <- IO.confirm_loop(ctx, "temptation", spec, List.duplicate(pick_default, 3)) do
      IO.leave_screen(ctx, :sc_temptation, 8_000, "temptation")
    end
  end

  def temptation_unclaimed_rewards(ctx) do
    Memory.stage(ctx, "temptation unclaimed rewards")
    Memory.event(ctx, :info, "unclaimed rewards prompt, moving on")

    with :ok <- IO.click(ctx, :sc_temptation_unclaimed_rewards) do
      IO.wait_gone(:sc_temptation_unclaimed_rewards, 5_000)
      :ok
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
