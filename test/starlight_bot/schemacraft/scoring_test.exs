defmodule StarlightBot.Schemacraft.ScoringTest do
  use ExUnit.Case, async: true
  alias StarlightBot.Schemacraft.Scoring

  @tiers %{placed: %{1 => %{rank: 0, tier: "S", pos: 0}, 2 => %{rank: 1, tier: "A", pos: 0}, 3 => %{rank: 3, tier: "C", pos: 0}, 4 => %{rank: 6, tier: "F", pos: 0}}, unplaced_rank: 10}

  defp card(index, profile_id, sinner, uptie), do: %{index: index, profile_id: profile_id, sinner: sinner, name: sinner, uptie: uptie, universal?: false}
  defp member(profile_id, sinner, uptie), do: %{profile_id: profile_id, sinner: sinner, name: sinner, uptie: uptie}

  test "tier and uptie point tables" do
    assert Enum.map(1..6, &Scoring.tier_points/1) == [0, 3, 7, 12, 19, 27]
    assert Enum.map(-3..3, &Scoring.uptie_points/1) == [-5, -5, -2, 0, 6, 12, 18]
  end

  test "floor and count relationships" do
    assert Scoring.cap(3) == 9
    assert Scoring.min_floor_for_count(8) == 3
    assert Scoring.min_floor_for_count(10) == 4
  end

  test "identity counts pin the floor" do
    assert Enum.map([5, 7, 9], &Scoring.floor_for_count(&1, 4)) == [1, 2, 3]
    assert Scoring.floor_for_count(7, 1) == 2
    assert Scoring.floor_for_count(12, 5) == 5
    assert Scoring.floor_for_count(12, 2) == 4
    assert Scoring.floor_for_count(6, 1) == 1
    assert Scoring.floor_for_count(8, 2) == 2
  end

  test "best_replacement ignores open slots and weakest_first orders by tier then uptie" do
    team = [member(2, "a", 1), member(4, "b", 3), member(3, "c", 1)]
    assert {_value, %{sinner: "b"}} = Scoring.best_replacement(@tiers, card(0, 1, "z", 1), team)
    assert Enum.map(Scoring.weakest_first(@tiers, team), & &1.sinner) == ["b", "c", "a"]
  end

  test "replacement requires two tiers of improvement" do
    assert Scoring.replace_value(@tiers, card(0, 2, "a", 1), member(1, "a", 1)) == nil
    assert Scoring.replace_value(@tiers, card(0, 1, "a", 1), member(3, "a", 1)) == 7
    assert Scoring.replace_value(@tiers, card(0, 2, "a", 1), member(3, "a", 4)) == nil
  end

  test "equal values go to the card further left in its tier" do
    tiers = %{placed: %{5 => %{rank: 6, tier: "F", pos: 4}, 6 => %{rank: 6, tier: "F", pos: 1}}, unplaced_rank: 10}
    cards = [card(0, 5, "heathcliff", 1), card(1, 6, "outis", 1)]
    [pick] = Scoring.choose_cards(tiers, cards, [], 1, 1)
    assert pick.card.sinner == "outis"
  end

  test "a universal sliver card is evaluated for taking like any other card" do
    card = %{card(0, 1, "faust", 3) | universal?: true}
    [pick] = Scoring.choose_cards(@tiers, [card], [], 1, 1)
    assert pick.action == :take
  end

  test "a universal sliver card that loses to slivers is slivered for universal points" do
    team = [member(1, "faust", 2)]
    card = %{card(0, 4, "faust", 3) | universal?: true}
    [pick] = Scoring.choose_cards(@tiers, [card], team, 1, 1)
    assert {pick.action, pick.value} == {:sliver, 3}
  end

  test "when every universal card is slivered, the highest uptie wins" do
    team = Enum.map(1..5, fn n -> member(1, "mate#{n}", 3) end)

    cards =
      for {uptie, index} <- Enum.with_index([1, 2, 3]),
          do: %{card(index, 4, "mate#{index + 1}", uptie) | universal?: true}

    [pick] = Scoring.choose_cards(@tiers, cards, team, 1, 1)
    assert {pick.action, pick.card.uptie, pick.value} == {:sliver, 3, 3}
  end

  test "an open slot is taken over slivers" do
    [pick] = Scoring.choose_cards(@tiers, [card(0, 4, "faust", 1)], [], 1, 1)
    assert pick.action == :take
  end

  test "a full team prefers slivers over a weak replacement" do
    team = [member(1, "faust", 2)]
    [pick] = Scoring.choose_cards(@tiers, [card(0, 4, "faust", 3)], team, 1, 1)
    assert pick.action == :sliver
  end

  test "once the first pick fills the last slot, the forced second pick is the best sliver, teammates first" do
    team = Enum.map(1..4, fn n -> member(4, "mate#{n}", 1) end)
    cards = [card(0, 3, "outsider", 1), card(1, 4, "mate1", 1), card(2, 4, "other", 1)]
    [first, second] = Scoring.choose_cards(@tiers, cards, team, 1, 2)
    assert {first.card.sinner, first.action} == {"outsider", :take}
    assert {second.card.sinner, second.action} == {"mate1", :sliver}
  end

  test "slivers go to the higher tier teammate, whatever identity is on the card" do
    team = [member(4, "low", 1), member(1, "high", 1)]
    cards = [card(0, 4, "low", 1), card(1, 4, "high", 1)]
    [pick] = Scoring.choose_cards(@tiers, cards, team, 1, 1)
    assert {pick.card.sinner, pick.action} == {"high", :sliver}
  end

  test "pack identities are worth more the higher the pack cost" do
    assert Enum.map([nil, 1, 2, 3, 4, 5, 6], &Scoring.pack_identity_points/1) == [5, 5, 5, 6, 8, 20, 20]
  end

  test "pack choice scores identities by pack cost, then higher cost, then rightmost" do
    cheap_three = %{identity: 3, cost: 1, x: 100}
    mid_two = %{identity: 2, cost: 3, x: 200}
    dear_two = %{identity: 2, cost: 4, x: 300}
    assert Scoring.pack_value(cheap_three) == 15
    assert Scoring.pack_value(mid_two) == 12
    assert Scoring.pack_value(dear_two) == 16
    assert Scoring.pick_pack([cheap_three, mid_two, dear_two]).x == 300
    assert Scoring.pick_pack([%{identity: 1, cost: 5, x: 1}, %{identity: 3, cost: 1, x: 2}]).x == 1
    assert Scoring.pick_pack([%{identity: 1, cost: 2, x: 1}, %{identity: 1, cost: 2, x: 9}]).x == 9
    assert Scoring.pick_pack([%{identity: 1, cost: 1, x: 9}, %{identity: 1, cost: 2, x: 1}]).x == 1
    assert Scoring.pick_pack([%{identity: 1, cost: 6, x: 1}, %{identity: 1, cost: 5, x: 9}]).x == 1
  end
end
