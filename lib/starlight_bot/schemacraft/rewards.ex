defmodule StarlightBot.Schemacraft.Rewards do
  alias StarlightBot.Schemacraft.{Board, IO, Memory, Scoring, Screens, Tiers, Trace}
  alias StarlightBot.SinnerProfiles

  @card_click_dy 150
  @sliver_card_dy 70
  @sliver_card_height 190
  @pack_settle_ms 700
  @idego_settle_ms 700
  @sliver_settle_ms 700
  @uptie_settle_ms 700
  @uptie_find_tries 3
  @marker_dx 170
  @drop_min_confidence 0.7
  @sliver_find_tries 3
  @idego_find_tries 3
  @idego_leave_ms 20_000
  @label_dx 130
  @idego_scan_ms 2_000
  @idego_scan_fallback {2, 316, 1918, 295}

  def pack_choice(ctx) do
    Memory.stage(ctx, "choosing a reward pack")
    IO.sleep(@pack_settle_ms)

    packs =
      for n <- 0..2, rect = IO.region(:"sc_reward_pack_choice_#{n}") do
        %{n: n, rect: rect, x: elem(IO.center(rect), 0), identity: 0, ego: 0, cost: nil}
      end

    if packs == [], do: {:error, :pack_regions_missing}, else: choose_pack(ctx, IO.frame(), packs)
  end

  defp choose_pack(ctx, frame, packs) do
    labels =
      Enum.map(IO.rects(frame, :sc_reward_pack_choice_label_identity), &{:identity, &1}) ++
        Enum.map(IO.rects(frame, :sc_reward_pack_choice_label_ego), &{:ego, &1})

    numbers = for n <- 1..3, rect <- IO.rects(frame, :"sc_reward_pack_choice_available_#{n}"), do: {n, rect}
    costs = for n <- 1..6, rect <- IO.rects(frame, :"sc_reward_pack_choice_cost_#{n}"), do: {n, rect}

    packs = packs |> assign_counts(labels, numbers) |> assign_costs(costs)
    choice = Scoring.pick_pack(packs)

    Enum.each(packs, fn pack ->
      Memory.event(ctx, :info, "pack #{pack.n}: #{pack.identity} identities, #{pack.ego} ego, cost #{inspect(pack.cost)}, #{Scoring.pack_value(pack)} points#{if pack == choice, do: "  <- chosen", else: ""}")
    end)

    Memory.put(ctx, :pack, %{identity: choice.identity, ego: choice.ego})
    select_pack(ctx, choice)
  end

  defp select_pack(ctx, choice) do
    IO.click_rect(ctx, choice.rect)
    fallbacks = List.duplicate(fn -> IO.click_rect(ctx, choice.rect) end, 5)

    spec = [safe_area: :sc_reward_pack_choice_confirm_safe_area, ready: :sc_reward_pack_choice_confirm_ready, confirm: :sc_reward_pack_choice_confirm]

    with :ok <- IO.confirm_loop(ctx, "pack choice", spec, fallbacks) do
      IO.wait_gone(:sc_reward_pack_choice, 10_000)
      :ok
    end
  end

  def assign_counts(packs, labels, numbers) do
    Enum.reduce(numbers, packs, fn {number, rect}, acc ->
      {gx, gy} = IO.center(rect)

      label =
        labels
        |> Enum.filter(fn {_kind, l} -> elem(IO.center(l), 1) < gy and abs(elem(IO.center(l), 0) - gx) <= 100 end)
        |> Enum.min_by(fn {_kind, l} -> gy - elem(IO.center(l), 1) end, fn -> nil end)

      case label do
        nil ->
          acc

        {kind, l} ->
          pack = pack_under(acc, elem(IO.center(l), 0))
          Enum.map(acc, fn p -> if p.n == pack.n, do: Map.update!(p, kind, &max(&1, number)), else: p end)
      end
    end)
  end

  def assign_costs(packs, costs) do
    Enum.reduce(costs, packs, fn {cost, rect}, acc ->
      pack = pack_under(acc, elem(IO.center(rect), 0))
      Enum.map(acc, fn p -> if p.n == pack.n, do: %{p | cost: cost}, else: p end)
    end)
  end

  defp pack_under(packs, cx) do
    Enum.find(packs, fn %{rect: {x, _y, w, _h}} -> cx >= x and cx <= x + w end) ||
      Enum.min_by(packs, fn pack -> abs(pack.x - cx) end)
  end

  def idego(ctx) do
    Memory.stage(ctx, "choosing identities and egos")
    tiers = Tiers.load()
    IO.sleep(@idego_settle_ms)
    {frame, id_labels, ego_labels, ego_cards} = find_idego_cards(ctx, @idego_find_tries)

    cond do
      id_labels != [] or ego_cards != [] ->
        pick_idego(ctx, tiers, frame, id_labels, ego_labels, ego_cards)

      IO.visible?(:sc_reward_idego) ->
        {:error, :no_idego_cards_found}

      true ->
        Memory.event(ctx, :info, "idego screen is already gone, nothing to pick")
        :ok
    end
  end

  defp pick_idego(ctx, tiers, frame, id_labels, ego_labels, ego_cards) do
    marks = for n <- 1..4, rect <- IO.rects(frame, :"sc_reward_idego_uptie_#{n}"), do: {n, rect}

    cards = id_labels |> identity_cards(marks) |> raise_universal_uptie(ctx)
    mem = Memory.get(ctx)
    pack = mem.pack || %{identity: nil, ego: nil}
    need = %{identity: max(pack.identity || 0, minimum_identity_picks(length(cards))), ego: max(pack.ego || 0, minimum_ego_picks(length(ego_cards)))}
    need_ids = need.identity
    need_ego = need.ego

    Memory.event(ctx, :info, "idego: #{length(cards)} identity card(s), #{length(ego_cards)} ego card(s), need #{need.identity} id / #{need.ego} ego (pack said #{inspect(pack.identity)} / #{inspect(pack.ego)})")
    Enum.each(cards, &Memory.event(ctx, :info, "  card #{&1.index}: #{describe_card(&1, tiers)}"))

    picks = Scoring.choose_cards(tiers, cards, mem.sinners, mem.floor, need_ids)
    Enum.each(picks, &apply_pick(ctx, &1, tiers))

    picked_ego = Enum.take(ego_cards, need_ego)
    Enum.each(picked_ego, &click_ego(ctx, &1, ego_labels))

    picked_ids = MapSet.new(picks, & &1.card.index)
    id_fallbacks = for card <- cards, not MapSet.member?(picked_ids, card.index), do: fn -> IO.click_point(ctx, card.click) end
    ego_fallbacks = for card <- ego_cards -- picked_ego, do: fn -> click_ego(ctx, card, ego_labels) end

    spec = [safe_area: :sc_reward_idego_safe_area, ready: :sc_reward_idego_confirm_ready, confirm: :sc_reward_idego_confirm]

    fallbacks = fallback_order(id_fallbacks, ego_fallbacks, need)

    with :ok <- IO.confirm_loop(ctx, "idego", spec, fallbacks) do
      Memory.put(ctx, :pack, nil)

      case IO.wait_screen_change(Screens.__nav_screens__(), :sc_reward_idego, @idego_leave_ms) do
        {:ok, screen} -> Memory.event(ctx, :info, "idego: confirmed, now on #{screen}")
        :timeout -> Memory.event(ctx, :info, "still on the idego screen #{div(@idego_leave_ms, 1000)}s after confirming")
      end

      :ok
    end
  end

  defp minimum_identity_picks(visible) when visible >= 7, do: 3
  defp minimum_identity_picks(visible) when visible >= 5, do: 2
  defp minimum_identity_picks(visible) when visible >= 1, do: 1
  defp minimum_identity_picks(_visible), do: 0

  defp minimum_ego_picks(visible) when visible >= 7, do: 3
  defp minimum_ego_picks(visible) when visible >= 4, do: 2
  defp minimum_ego_picks(visible) when visible >= 1, do: 1
  defp minimum_ego_picks(_visible), do: 0

  defp find_idego_cards(ctx, tries_left) do
    frame = IO.frame()
    id_labels =
      (Enum.map(IO.rects(frame, :sc_reward_idego_sliver_identity), &{&1, false}) ++ Enum.map(IO.rects(frame, :sc_reward_idego_sliver_universal), &{&1, true}))
      |> Enum.sort_by(fn {label, _universal?} -> elem(label, 0) end)

    ego_labels = IO.rects(frame, :sc_reward_idego_sliver_ego)
    ego_cards = frame |> IO.rects(:sc_reward_idego_tspinning) |> Enum.sort_by(&elem(&1, 0))

    if id_labels == [] and ego_cards == [] and tries_left > 1 do
      Memory.event(ctx, :info, "no identity or ego cards visible yet, retrying (#{tries_left - 1} left)")
      IO.sleep(@idego_settle_ms)
      find_idego_cards(ctx, tries_left - 1)
    else
      {frame, id_labels, ego_labels, ego_cards}
    end
  end

  defp fallback_order(id_fallbacks, ego_fallbacks, _need), do: ego_fallbacks ++ id_fallbacks

  defp universal_note(%{universal?: true}), do: " [universal slivers only]"
  defp universal_note(_card), do: ""

  defp describe_card(card, tiers) do
    case card.profile_id do
      nil -> "anonymous#{universal_note(card)}, uptie #{inspect(card.uptie)}"
      id -> "#{card.name} (#{card.sinner}) tier #{Tiers.name(tiers, id)} uptie #{inspect(card.uptie)}#{universal_note(card)} score #{Float.round(card.score * 100, 1)}%"
    end
  end

  defp apply_pick(ctx, %{card: card, action: :take, replaced: replaced, value: value}, _tiers) do
    Memory.event(ctx, :ok, "idego: taking #{card.name} (+#{value} points#{replaced_note(replaced)})")
    IO.click_point(ctx, card.click)
    Memory.take_identity(ctx, Scoring.entry(card), replaced)
  end

  defp apply_pick(ctx, %{card: card, action: :sliver, value: value}, _tiers) do
    Memory.event(ctx, :ok, "idego: slivers from card #{card.index} (#{card.name || "anonymous"}, +#{value} points)")
    IO.click_point(ctx, card.click)
    IO.click_rect(ctx, card.label)
    cond do
      card.universal? -> Memory.add_universal_slivers(ctx, card.uptie || 1)
      card.sinner -> Memory.add_slivers(ctx, card.sinner, card.uptie || 1)
      true -> :ok
    end
  end

  defp replaced_note(nil), do: ", into an open slot"
  defp replaced_note(replaced), do: ", replacing #{replaced.name}"

  defp click_ego(ctx, card, ego_labels) do
    IO.click_rect(ctx, card)
    {cx, cy} = IO.center(card)
    above = Enum.find(ego_labels, fn l -> {lx, ly} = IO.center(l); ly < cy and abs(lx - cx) <= @label_dx end)
    if above, do: IO.click_rect(ctx, above)
    :ok
  end

  defp raise_universal_uptie(cards, ctx) do
    Enum.map(cards, fn
      %{universal?: true, sinner: sinner} = card when sinner != nil ->
        member = Enum.find(Memory.get(ctx).sinners, &(&1.sinner == sinner))
        owned = if member, do: max(member.uptie || 1, 3), else: nil

        if member && (member.uptie || 1) < 3 do
          Memory.set_uptie(ctx, sinner, 3)
          Memory.event(ctx, :info, "idego: universal sliver card for #{sinner}, so their identity must be uptie 3 or higher, raising memory to 3")
        end

        %{card | uptie: owned || max(card.uptie || 1, 3)}

      %{universal?: true} = card ->
        %{card | uptie: max(card.uptie || 1, 3)}

      card ->
        card
    end)
  end

  defp identity_cards(id_labels, marks) do
    region = IO.region(:sc_reward_idego_scan_area) || @idego_scan_fallback
    results = scan_for(region, System.monotonic_time(:millisecond) + @idego_scan_ms, [])

    id_labels
    |> Enum.with_index()
    |> Enum.map(fn {{label, universal?}, index} ->
      {lx, ly} = IO.center(label)
      mark = marks |> Enum.filter(fn {_n, rect} -> {mx, _} = IO.center(rect); abs(mx - lx) <= @label_dx end) |> Enum.map(&elem(&1, 0)) |> Enum.max(fn -> nil end)

      best =
        results
        |> Enum.filter(fn r -> {rx, ry} = IO.center(r.rect); ry > ly and abs(rx - lx) <= @label_dx end)
        |> Enum.max_by(& &1.score, fn -> nil end)

      %{
        index: index,
        label: label,
        click: {lx, ly + @card_click_dy},
        profile_id: best && best.profile.id,
        sinner: best && best.profile.sinner,
        name: best && (best.profile.name_en || best.profile.name),
        score: best && best.score,
        uptie: card_uptie(mark, best),
        universal?: universal?
      }
    end)
  end

  defp card_uptie(nil, best), do: uptie_from_kind(best)
  defp card_uptie(mark, nil), do: mark
  defp card_uptie(mark, %{kind: :base}), do: if(mark in 1..2, do: mark, else: 1)
  defp card_uptie(mark, %{kind: :uptie}), do: if(mark in 3..4, do: mark, else: 3)

  defp uptie_from_kind(nil), do: nil
  defp uptie_from_kind(%{kind: :uptie}), do: 3
  defp uptie_from_kind(%{kind: :base}), do: 1

  defp scan_for(region, deadline, acc) do
    found = IO.scan_profiles(IO.frame(), region, scale: 132, min_confidence: 0.91)
    acc = acc ++ found

    if System.monotonic_time(:millisecond) >= deadline, do: acc, else: scan_for(region, deadline, acc)
  end

  def team_overflow(ctx) do
    Memory.stage(ctx, "team overflow, choosing who to remove")
    mem = Memory.get(ctx)
    tiers = Tiers.load()
    region = IO.region(:sc_reward_idego_team_overflow_scan_area)
    all = IO.scan_profiles(IO.frame(), region, scale: 86, mask_top: 5, mask_bottom: 5, min_confidence: 0.0)
    drops = MapSet.new(mem.pending_drops, & &1.sinner)
    results = Enum.filter(all, &(&1.score >= 0.88)) ++ weak_drops(ctx, all, mem.pending_drops)

    ordered =
      results
      |> Enum.sort_by(&(-&1.score))
      |> Enum.uniq_by(& &1.profile.sinner)
      |> Enum.sort_by(fn r -> {if(MapSet.member?(drops, r.profile.sinner), do: 0, else: 1), -Tiers.rank(tiers, r.profile.id)} end)

    Memory.event(ctx, :info, "overflow: #{length(ordered)} card(s) found, planned drops #{inspect(MapSet.to_list(drops))}")
    Enum.each(ordered, &Memory.event(ctx, :info, "  #{&1.profile.name_en || &1.profile.name} (#{&1.profile.sinner}) tier #{Tiers.name(tiers, &1.profile.id)}"))
    remove_round(ctx, ordered, max(MapSet.size(drops), 1), 0)
  end

  defp weak_drops(ctx, all, pending) do
    Enum.flat_map(pending, fn drop ->
      candidates = Enum.filter(all, &(&1.profile.sinner == drop.sinner))
      exact = Enum.filter(candidates, &(&1.profile.id == drop.profile_id))
      best = Enum.max_by(if(exact == [], do: candidates, else: exact), & &1.score, fn -> nil end)

      cond do
        best == nil ->
          Memory.event(ctx, :info, "overflow: no match at all for planned drop #{drop.sinner}")
          []

        best.score >= @drop_min_confidence and best.score < 0.88 ->
          Memory.event(ctx, :info, "overflow: planned drop #{drop.sinner} only matched at #{Float.round(best.score, 3)}, using it anyway")
          [best]

        best.score < @drop_min_confidence ->
          Memory.event(ctx, :info, "overflow: planned drop #{drop.sinner} best match is #{Float.round(best.score, 3)}, too weak")
          []

        true ->
          []
      end
    end)
  end

  defp remove_round(_ctx, _ordered, count, _selected) when count > 3, do: {:error, :team_overflow_never_cleared}
  defp remove_round(_ctx, ordered, count, _selected) when length(ordered) < count, do: {:error, :not_enough_overflow_candidates}

  defp remove_round(ctx, ordered, count, selected) do
    ordered |> Enum.slice(selected, count - selected) |> Enum.each(fn r -> IO.click_rect(ctx, r.rect); IO.sleep(300) end)
    Memory.event(ctx, :info, "overflow: #{count} selected, confirming")
    IO.click(ctx, :sc_reward_idego_team_overflow_confirm)

    if IO.wait_gone(:sc_reward_idego_team_overflow, 2_000) do
      Memory.clear_drops(ctx)
      :ok
    else
      Memory.event(ctx, :info, "overflow screen still up, selecting one more")
      remove_round(ctx, ordered, count + 1, count)
    end
  end

  def schema_clear(ctx) do
    Memory.stage(ctx, "schema clear rewards")
    before = Memory.current_floor(ctx)
    Trace.note(ctx, "floor_cleared", %{rolls_used: Memory.get(ctx).rolls_used})
    Memory.bump_floor(ctx)
    after_floor = Memory.current_floor(ctx)
    if after_floor != before, do: Memory.event(ctx, :ok, "schema floor cleared, now on floor #{after_floor}")

    spec = [safe_area: :sc_schema_clear_rewards_extras, ready: :sc_schema_clear_rewards_confirm_ready, confirm: :sc_schema_clear_rewards_confirm]
    fallbacks = [fn -> IO.click(ctx, :sc_schema_clear_rewards_straight_to_pack) end, fn -> IO.click(ctx, :sc_schema_clear_rewards_extras) end]

    with :ok <- IO.click(ctx, :sc_schema_clear_rewards_extras),
         :ok <- IO.confirm_loop(ctx, "schema clear rewards", spec, fallbacks) do
      case IO.wait_screen_change(Screens.__nav_screens__(), :sc_schema_clear_rewards, 10_000) do
        {:ok, screen} -> Memory.event(ctx, :info, "schema clear rewards: confirmed, now on #{screen}")
        :timeout -> Memory.event(ctx, :info, "still on schema clear rewards 10s after confirming")
      end

      :ok
    end
  end

  def schema_clear_sinner_packs(ctx) do
    Memory.stage(ctx, "schema clear sinner packs")
    tiers = Tiers.load()

    team = Memory.get(ctx).sinners
    on_team = MapSet.new(team, & &1.sinner)

    absent = for sinner <- SinnerProfiles.sinners(), not MapSet.member?(on_team, sinner), do: %{sinner: sinner, name: "not on the team", tier: nil}
    present = Enum.sort_by(team, &Tiers.sort_key(tiers, &1.profile_id), :desc)

    ranked =
      Enum.flat_map(absent ++ present, fn sinner ->
        case IO.region(:"sc_respite_uptie_#{String.replace(sinner.sinner, "_", "")}") do
          nil -> []
          region -> [{sinner, region}]
        end
      end)

    case ranked do
      [] ->
        {:error, :no_sinner_for_sinner_packs}

      [{first, first_region} | rest] ->
        Memory.event(ctx, :info, "sinner packs: choosing #{first.sinner} (#{first.name}, tier #{first.tier || "?"}), the lowest ranked")
        spec = [ready: :sc_schema_clear_rewards_confirm_ready, confirm: :sc_schema_clear_rewards_confirm]

        fallbacks =
          for {sinner, region} <- rest do
            fn ->
              Memory.event(ctx, :info, "sinner packs: trying #{sinner.sinner} instead")
              IO.click_rect(ctx, region)
            end
          end

        with :ok <- IO.click_rect(ctx, first_region),
             :ok <- IO.confirm_loop(ctx, "sinner packs", spec, fallbacks) do
          case IO.wait_screen_change(Screens.__nav_screens__(), :sc_schema_clear_rewards_sinner_packs, 20_000) do
            {:ok, screen} -> Memory.event(ctx, :info, "sinner packs: confirmed, now on #{screen}")
            :timeout -> Memory.event(ctx, :info, "still on sinner packs 20s after confirming")
          end

          :ok
        end
    end
  end

  def schema_clear_uptie(ctx) do
    Memory.stage(ctx, "schema clear uptie")
    tiers = Tiers.load()
    region = IO.region(:sc_schema_clear_rewards_uptie_scan_area) || @idego_scan_fallback
    IO.sleep(@uptie_settle_ms)
    {frame, cards} = find_uptie_cards(region, @uptie_find_tries)

    case cards do
      [] ->
        {:error, :no_identities_found_for_uptie}

      cards ->
        Memory.sync_team(ctx, Enum.map(cards, &Board.team_entry/1))
        Memory.event(ctx, :info, "schema clear uptie: #{length(cards)} identit(ies) offered")

        candidates = uptie_markers(ctx, frame, cards)
        ranked = Enum.sort_by(candidates, fn c -> {Tiers.sort_key(tiers, c.result.profile.id), -c.result.score} end)
        spec = [safe_area: :sc_schema_clear_rewards_uptie_safe_area, ready: :sc_schema_clear_rewards_uptie_confirm_ready, confirm: :sc_schema_clear_rewards_uptie_confirm]
        Board.uptie_pick(ctx, ranked, tiers, "schema clear uptie", spec, {:sc_schema_clear_rewards_uptie, 10_000})
    end
  end

  defp find_uptie_cards(region, tries) do
    frame = IO.frame()

    cards =
      frame
      |> IO.scan_profiles(region, scale: 121, mask_top: 10)
      |> Enum.group_by(& &1.profile.sinner)
      |> Enum.map(fn {sinner, results} -> %{sinner: sinner, result: Enum.max_by(results, & &1.score)} end)

    if cards == [] and tries > 1 do
      IO.sleep(@uptie_settle_ms)
      find_uptie_cards(region, tries - 1)
    else
      {frame, cards}
    end
  end

  defp uptie_markers(ctx, frame, cards) do
    marks = for before <- 1..3, rect <- IO.rects(frame, :"sc_schema_clear_rewards_uptie_#{before}_#{before + 1}"), do: {before, rect}

    ready =
      for {before, rect} <- marks,
          card = card_above_marker(cards, rect) do
        Memory.set_uptie(ctx, card.sinner, before)
        Memory.event(ctx, :info, "  #{card.sinner} can uptie from #{before} to #{before + 1}")
        Map.put(card, :before, before)
      end

    if ready == [] do
      Memory.event(ctx, :info, "no uptie markers matched, falling back to every identity")
      Enum.map(cards, &Map.put(&1, :before, nil))
    else
      Enum.uniq_by(ready, & &1.sinner)
    end
  end

  defp card_above_marker(cards, marker) do
    {mx, my} = IO.center(marker)

    cards
    |> Enum.filter(fn card -> {cx, cy} = IO.center(card.result.rect); cy < my and abs(cx - mx) <= @marker_dx end)
    |> Enum.min_by(fn card -> {cx, _cy} = IO.center(card.result.rect); abs(cx - mx) end, fn -> nil end)
  end

  def elite_reward(ctx) do
    Memory.stage(ctx, "elite reward")
    IO.click(ctx, :sc_reward_elite)
    fallbacks = List.duplicate(fn -> IO.click(ctx, :sc_reward_elite) end, 4)
    spec = [safe_area: :sc_reward_elite_safe_area, ready: :sc_reward_elite_confirm_ready, confirm: :sc_reward_elite_confirm]

    with :ok <- IO.confirm_loop(ctx, "elite reward", spec, fallbacks) do
      IO.wait_gone(:sc_reward_elite, 10_000)
      :ok
    end
  end

  def elite_slivers(ctx) do
    Memory.stage(ctx, "elite slivers")
    tiers = Tiers.load()
    region = IO.region(:sc_reward_elite_slivers_scan_area) || @idego_scan_fallback
    IO.sleep(@sliver_settle_ms)
    {frame, labels} = find_sliver_labels(@sliver_find_tries)
    results = IO.scan_profiles(frame, region, scale: 114, mask_bottom: 18, min_confidence: 0.91)

    ranked =
      labels
      |> Enum.map(fn {label, universal?} -> label |> sliver_card(results) |> Map.put(:universal?, universal?) end)
      |> Enum.sort_by(fn card -> {if(card.result, do: 0, else: 1), card.result && Tiers.sort_key(tiers, card.result.profile.id)} end)

    case ranked do
      [] ->
        {:error, :no_sliver_labels_found}

      [best | rest] ->
        Memory.event(ctx, :info, "elite slivers: #{length(ranked)} card(s), #{Enum.count(ranked, & &1.result)} identified, best #{sliver_card_name(best)}")
        IO.click_point(ctx, best.click)
        fallbacks = Enum.map(rest, fn card -> fn -> IO.click_point(ctx, card.click) end end)
        spec = [safe_area: :sc_reward_elite_slivers_safe_area, ready: :sc_reward_elite_slivers_confirm_ready, confirm: :sc_reward_elite_slivers_confirm]

        with :ok <- IO.confirm_loop(ctx, "elite slivers", spec, fallbacks) do
          record_elite_slivers(ctx, best)
          IO.wait_gone(:sc_reward_elite_slivers, 10_000)
          :ok
        end
    end
  end

  defp find_sliver_labels(tries) do
    frame = IO.frame()
    labels = Enum.map(IO.rects(frame, :sc_reward_elite_slivers_label) ++ IO.rects(frame, :sc_reward_elite_slivers_label_small), &{&1, false})
    universal = Enum.map(IO.rects(frame, :sc_reward_elite_slivers_label_universal), &{&1, true})

    cond do
      labels != [] -> {frame, labels}
      tries > 1 -> IO.sleep(@sliver_settle_ms) && find_sliver_labels(tries - 1)
      true -> {frame, universal}
    end
  end

  defp record_elite_slivers(ctx, %{universal?: true, result: result}) do
    if result do
      sinner = result.profile.sinner
      member = Enum.find(Memory.get(ctx).sinners, &(&1.sinner == sinner))

      if member && (member.uptie || 1) < 3 do
        Memory.set_uptie(ctx, sinner, 3)
        Memory.event(ctx, :info, "elite slivers: universal card for #{sinner}, so their identity must be uptie 3 or higher, raising memory to 3")
      end
    end

    Memory.add_universal_slivers(ctx, 1)
  end

  defp record_elite_slivers(_ctx, %{result: nil}), do: :ok

  defp record_elite_slivers(ctx, %{result: result}), do: Memory.add_slivers(ctx, result.profile.sinner, 1)

  defp sliver_card(label, results) do
    {lx, ly} = IO.center(label)

    result =
      results
      |> Enum.filter(fn r -> {rx, ry} = IO.center(r.rect); abs(rx - lx) <= @label_dx and ry < ly and ly - ry <= @sliver_card_height end)
      |> Enum.max_by(& &1.score, fn -> nil end)

    click = if result, do: IO.center(result.rect), else: {lx, ly - @sliver_card_dy}
    %{label: label, result: result, click: click}
  end

  defp sliver_card_name(%{result: nil}), do: "an unidentified card"
  defp sliver_card_name(%{result: result}), do: result.profile.name_en || result.profile.name
end
