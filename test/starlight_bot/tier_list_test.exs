defmodule StarlightBot.TierListTest do
  use ExUnit.Case, async: false

  alias StarlightBot.TierList

  setup do
    :ok = StarlightBot.TestDB.checkout()
  end

  test "seeds tiers and moves profiles between tiers with ordering" do
    [s, a | _] = TierList.tiers()
    TierList.move_profiles([1, 2, 3], s.id, nil)
    assert TierList.placements()[s.id] == [1, 2, 3]

    TierList.move_profiles([3, 1], a.id, nil)
    assert TierList.placements()[s.id] == [2]
    assert TierList.placements()[a.id] == [3, 1]

    TierList.move_profiles([2], a.id, 1)
    assert TierList.placements()[a.id] == [3, 2, 1]

    TierList.move_profiles([3], nil, nil)
    assert TierList.placements()[a.id] == [2, 1]
  end

  test "reorders, adds and deletes tiers" do
    [s, a | _] = TierList.tiers()
    TierList.move_tier(a.id, :up)
    assert Enum.take(TierList.tiers(), 2) |> Enum.map(& &1.id) == [a.id, s.id]

    TierList.add_tier("E")
    assert List.last(TierList.tiers()).name == "E"

    TierList.move_profiles([5], s.id, nil)
    TierList.delete_tier(s.id)
    assert TierList.placements() == %{}
  end
end
