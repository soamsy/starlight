defmodule StarlightBot.Schemacraft.Team do
  alias StarlightBot.Navigation.DSL
  alias StarlightBot.Schemacraft.{IO, Memory, Tiers}
  alias StarlightBot.SinnerProfiles

  @scan_region {250, 200, 1450, 600}
  @slot_radius 200
  @max_rounds 4
  @to_battle_wait_ms 8_000
  @roster_scans 3
  @roster_scan_gap_ms 300
  @near_miss_score 0.6
  @settle_ms 700

  def handle(ctx) do
    Memory.stage(ctx, "team select")
    mem = Memory.get(ctx)
    IO.sleep(@settle_ms)
    on_team = on_team_count(IO.frame())

    reason =
      cond do
        length(mem.sinners) < 4 -> "only #{length(mem.sinners)} sinner(s) in memory"
        on_team != length(mem.sinners) -> "screen shows #{on_team} sinner(s) on the team, memory has #{length(mem.sinners)}"
        mem.next_battle == :boss -> "boss fight next"
        true -> nil
      end

    with :ok <- if(reason, do: rebuild(ctx, reason), else: :ok) do
      to_battle(ctx, 1)
    end
  end

  defp to_battle(_ctx, round) when round > @max_rounds, do: {:error, :to_battle_never_worked}

  defp to_battle(ctx, round) do
    Memory.event(ctx, :info, "team select: heading to battle (attempt #{round}/#{@max_rounds})")
    IO.click(ctx, :sc_team_select_to_battle)

    if IO.wait_gone(:sc_team_select, @to_battle_wait_ms) do
      :ok
    else
      IO.move(ctx, :sc_team_select_clear_selection)

      if IO.wait(:sc_team_select_to_battle_ready, 1_200) do
        Memory.event(ctx, :info, "to_battle looks ready, retrying the click")
        to_battle(ctx, round + 1)
      else
        with :ok <- rebuild(ctx, "to_battle never became ready") do
          to_battle(ctx, round + 1)
        end
      end
    end
  end

  def rebuild(ctx, reason) do
    Memory.event(ctx, :info, "rebuilding the lineup (#{reason})")
    clear_selection(ctx)

    case scan_roster(ctx) do
      [] ->
        {:error, :no_sinners_found_in_roster_scan}

      sinners ->
        Memory.sync_team(ctx, sinners)
        kept = Memory.get(ctx).sinners
        Enum.each(kept, &Memory.event(ctx, :info, "  roster: #{&1.name} (#{&1.sinner}) uptie #{&1.uptie}"))
        select_in_tier_order(ctx, kept)
    end
  end

  defp clear_selection(ctx) do
    IO.click(ctx, :sc_team_select_clear_selection)

    with {:error, _} <- IO.act(ctx, DSL.confirm_enter(:sc_team_select_clear_selection_confirm, timeout: 3_000)) do
      Memory.event(ctx, :info, "clear confirm did not complete, trying once more")
      IO.click(ctx, :sc_team_select_clear_selection)

      with {:error, reason} <- IO.act(ctx, DSL.confirm_enter(:sc_team_select_clear_selection_confirm, timeout: 3_000)) do
        Memory.event(ctx, :info, "clear confirm never completed (#{inspect(reason)}), continuing anyway")
      end
    end

    IO.move(ctx, :sc_team_select_clear_selection)
    IO.sleep(400)
  end

  def scan_roster(ctx) do
    {results, frames} =
      Enum.reduce(1..@roster_scans, {[], []}, fn n, {acc, frames} ->
        if n > 1, do: IO.sleep(@roster_scan_gap_ms)
        frame = IO.frame()
        {acc ++ IO.scan_profiles(frame, @scan_region, scale: 100, min_confidence: 0.0), [frame | frames]}
      end)

    slots =
      for sinner <- SinnerProfiles.sinners(),
          region = IO.region(slot_hook(sinner)) do
        {sinner, in_slot(results, sinner, IO.center(region))}
      end

    entries =
      for {sinner, candidates} <- slots,
          entry = roster_entry(ctx, sinner, candidates, Enum.any?(frames, &(not unrecruited?(&1, sinner)))),
          do: entry

    anonymous = for %{profile_id: nil, name: name} <- entries, do: name

    if anonymous != [] do
      Memory.event(ctx, :info, "  roster: #{length(anonymous)} slot(s) occupied but unidentified: #{Enum.join(anonymous, ", ")}")
    end

    entries
  end

  defp roster_entry(ctx, sinner, candidates, occupied?) do
    case candidates do
      [best | _] when best.score >= best.confidence ->
        Memory.entry_from_result(best)

      [best | _] when occupied? ->
        if best.score >= @near_miss_score do
          Memory.event(ctx, :info, "  roster near miss: #{sinner} best #{Float.round(best.score, 3)}, needs #{best.confidence}")
        end

        anonymous_entry(sinner)

      _ when occupied? ->
        anonymous_entry(sinner)

      _ ->
        nil
    end
  end

  defp anonymous_entry(sinner) do
    %{sinner: sinner, profile_id: nil, name: "#{SinnerProfiles.label(sinner)} (unidentified)", uptie: 1}
  end

  defp on_team_count(frame) do
    Enum.count(SinnerProfiles.sinners(), fn sinner -> IO.region(slot_hook(sinner)) != nil and not unrecruited?(frame, sinner) end)
  end

  defp unrecruited?(frame, sinner), do: IO.visible_in?(frame, :"sinner_unrecruited_#{String.replace(sinner, "_", "")}")

  defp in_slot(results, sinner, {sx, sy}) do
    results
    |> Enum.filter(fn r ->
      {rx, ry} = IO.center(r.rect)
      r.profile.sinner == sinner and :math.sqrt(:math.pow(rx - sx, 2) + :math.pow(ry - sy, 2)) <= @slot_radius
    end)
    |> Enum.sort_by(&(-&1.score))
  end

  defp select_in_tier_order(ctx, sinners) do
    tiers = Tiers.load()
    ordered = Enum.sort_by(sinners, &Tiers.sort_key(tiers, &1.profile_id))
    Memory.event(ctx, :info, "selecting in tier order: #{Enum.map_join(ordered, ", ", & &1.name)}")

    Enum.reduce_while(ordered, :ok, fn sinner, :ok ->
      case IO.click(ctx, slot_hook(sinner.sinner)) do
        :ok ->
          IO.sleep(250)
          {:cont, :ok}

        error ->
          {:halt, error}
      end
    end)
  end

  defp slot_hook(sinner), do: :"sc_sinner_selected_#{String.replace(sinner, "_", "")}"
end
