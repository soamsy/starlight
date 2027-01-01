defmodule StarlightBot.Schemacraft.Scoring do
  alias StarlightBot.Schemacraft.Tiers

  @caps %{1 => 5, 2 => 7, 3 => 9, 4 => 12, 5 => 12}
  @sliver_points 2
  @universal_sliver_points 1
  @sliver_tier_bonus 0.15
  @uptie_tier_falloff 0.15
  @uptie_min_factor 0.25
  @uptie_downplay_below 0.5

  def cap(floor), do: Map.get(@caps, floor, 12)

  def min_floor_for_count(count) when count <= 5, do: 1
  def min_floor_for_count(count) when count <= 7, do: 2
  def min_floor_for_count(count) when count <= 9, do: 3
  def min_floor_for_count(_count), do: 4

  def floor_for_count(5, _current), do: 1
  def floor_for_count(7, _current), do: 2
  def floor_for_count(9, _current), do: 3
  def floor_for_count(count, current), do: max(current, min_floor_for_count(count - 1))

  def tier_points(diff) when diff <= 1, do: 0
  def tier_points(diff), do: round(0.75 * diff * diff)

  def uptie_points(diff) when diff >= 0, do: 6 * diff
  def uptie_points(diff), do: trunc(2.5 * max(diff, -2))

  def sliver_points(uptie, universal? \\ false)
  def sliver_points(uptie, false), do: @sliver_points * max(uptie || 1, 1)
  def sliver_points(uptie, true), do: @universal_sliver_points * max(uptie || 1, 1)

  def replace_value(tiers, new, current) do
    tier_diff = Tiers.rank(tiers, current.profile_id) - Tiers.rank(tiers, new.profile_id)
    uptie_diff = (new.uptie || 1) - (current.uptie || 1)

    cond do
      tier_diff < 2 -> nil
      tier_diff == 2 and uptie_diff <= -3 -> nil
      true -> tier_points(tier_diff) + uptie_points(uptie_diff)
    end
  end

  def open_slot_value(tiers, new, team) do
    new_rank = Tiers.rank(tiers, new.profile_id)
    blank_rank = max(worst_rank(tiers, team), new_rank) + 1
    factor = uptie_factor(tiers, new_rank, team)
    computed = tier_points(blank_rank - new_rank) + round(uptie_points((new.uptie || 1) - 1) * factor) + 1
    if factor < @uptie_downplay_below, do: computed, else: max(computed, sliver_points(new.uptie))
  end

  defp uptie_factor(_tiers, _new_rank, []), do: 1.0

  defp uptie_factor(tiers, new_rank, team) do
    ranks = Enum.map(team, &Tiers.rank(tiers, &1.profile_id))
    gap = new_rank - Enum.sum(ranks) / length(ranks)
    (1 - @uptie_tier_falloff * gap) |> max(@uptie_min_factor) |> min(1.0)
  end

  defp worst_rank(tiers, team) do
    team |> Enum.map(&Tiers.rank(tiers, &1.profile_id)) |> Enum.max(fn -> 0 end)
  end

  def best_take(tiers, new, team, floor) do
    same = Enum.find(team, &(&1.sinner == new.sinner))

    cond do
      same != nil -> take_option(replace_value(tiers, new, same), same)
      length(team) < cap(floor) -> {open_slot_value(tiers, new, team), nil}
      true -> best_replacement(tiers, new, team)
    end
  end

  def best_replacement(tiers, new, team) do
    team |> Enum.map(&take_option(replace_value(tiers, new, &1), &1)) |> Enum.reject(&is_nil/1) |> Enum.max_by(&elem(&1, 0), fn -> nil end)
  end

  def weakest_first(tiers, team), do: Enum.sort_by(team, &{-Tiers.rank(tiers, &1.profile_id), &1.uptie || 1})

  defp take_option(nil, _current), do: nil
  defp take_option(value, current), do: {value, current}

  def choose_cards(tiers, cards, team, floor, need) do
    cards
    |> Enum.with_index()
    |> pick_next(tiers, team, floor, max(need, 1), [])
    |> Enum.reverse()
  end

  defp pick_next(_remaining, _tiers, _team, _floor, 0, picks), do: picks
  defp pick_next([], _tiers, _team, _floor, _left, picks), do: picks

  defp pick_next(remaining, tiers, team, floor, left, picks) do
    {{card, index}, pick} =
      remaining
      |> Enum.map(fn {card, _index} = entry -> {entry, evaluate(tiers, card, team, floor)} end)
      |> Enum.max_by(fn {{card, index}, pick} -> {pick.value, -elem(Tiers.sort_key(tiers, card.profile_id), 1), -index} end)

    next_team = if pick.action == :take, do: apply_take(team, card, pick.replaced), else: team
    pick_next(List.delete(remaining, {card, index}), tiers, next_team, floor, left - 1, [%{pick | card: card} | picks])
  end

  defp evaluate(tiers, card, team, floor) do
    case decide(tiers, card, team, floor, sliver_value(tiers, card, team)) do
      {:take, value, replaced} -> %{card: card, action: :take, value: value, replaced: replaced}
      {:sliver, value} -> %{card: card, action: :sliver, value: value, replaced: nil}
    end
  end

  defp take_value(_tiers, %{profile_id: nil}, _team, _floor), do: nil
  defp take_value(tiers, card, team, floor), do: best_take(tiers, card, team, floor)

  defp decide(tiers, card, team, floor, sliver) do
    case take_value(tiers, card, team, floor) do
      {value, replaced} when value > sliver -> {:take, value, replaced}
      {value, replaced} when value == sliver -> tie(value, replaced, team, floor)
      _ -> {:sliver, sliver}
    end
  end

  defp tie(value, replaced, team, floor) do
    if replaced != nil or length(team) < cap(floor), do: {:take, value, replaced}, else: {:sliver, value}
  end

  defp sliver_value(_tiers, %{universal?: true, uptie: uptie}, _team), do: sliver_points(uptie, true)
  defp sliver_value(_tiers, %{profile_id: nil, uptie: uptie}, _team), do: sliver_points(uptie) - 0.5

  defp sliver_value(tiers, %{sinner: sinner, uptie: uptie}, team) do
    case Enum.find(team, &(&1.sinner == sinner)) do
      nil -> sliver_points(uptie)
      member -> sliver_points(uptie) + @sliver_tier_bonus * (tiers.unplaced_rank - Tiers.rank(tiers, member.profile_id))
    end
  end

  defp apply_take(team, card, nil), do: team ++ [entry(card)]

  defp apply_take(team, card, replaced) do
    Enum.map(team, fn member -> if member.sinner == replaced.sinner, do: entry(card), else: member end)
  end

  def entry(card), do: %{sinner: card.sinner, profile_id: card.profile_id, name: card.name, uptie: card.uptie || 1}

  @pack_identity_points [{5, 20}, {4, 8}, {3, 6}, {1, 5}]

  def pack_identity_points(nil), do: pack_identity_points(1)

  def pack_identity_points(cost) do
    Enum.find_value(@pack_identity_points, 0, fn {min_cost, points} -> if cost >= min_cost, do: points end)
  end

  def pack_value(pack), do: pack.identity * pack_identity_points(pack.cost)

  def pick_pack(packs) do
    Enum.max_by(packs, fn pack -> {pack_value(pack), pack.cost || 0, pack.x} end)
  end
end
