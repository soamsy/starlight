defmodule StarlightBot.Schemacraft.MemoryTest do
  use ExUnit.Case, async: false

  alias StarlightBot.Automation.RunMemory
  alias StarlightBot.Ctx
  alias StarlightBot.Schemacraft.Memory

  setup do
    :ok = StarlightBot.TestDB.checkout()
    {:ok, pid} = RunMemory.start_link()
    ctx = Ctx.new(run_memory: pid)
    Memory.start(ctx, 3)
    {:ok, ctx: ctx}
  end

  defp entry(sinner, profile_id, uptie),
    do: %{sinner: sinner, profile_id: profile_id, name: sinner, uptie: uptie}

  defp team_of(ctx, sinners) do
    Memory.set_sinners(
      ctx,
      Enum.map(sinners, fn {sinner, id, uptie} -> entry(sinner, id, uptie) end)
    )
  end

  defp uptie_of(ctx, sinner), do: Enum.find(Memory.get(ctx).sinners, &(&1.sinner == sinner)).uptie

  test "start seeds the run counters", %{ctx: ctx} do
    mem = Memory.get(ctx)

    assert {mem.runs_total, mem.runs_done, mem.floor, mem.universal_uses, mem.exchange_uses} ==
             {3, 0, 1, 0, 0}
  end

  test "finish_run keeps totals and trace id, resets the rest", %{ctx: ctx} do
    before = Memory.get(ctx)
    team_of(ctx, [{"faust", 1, 1}])
    Memory.put(ctx, :battles, 7)
    Memory.finish_run(ctx)
    mem = Memory.get(ctx)

    assert mem.runs_done == 1
    assert mem.runs_total == 3
    assert mem.trace_id == before.trace_id
    assert mem.sinners == []
    assert mem.battles == 0
    assert mem.floor == 1
  end

  describe "clear_slivers" do
    test "zeroes only that sinner's slivers", %{ctx: ctx} do
      Memory.add_slivers(ctx, "faust", 2)
      Memory.add_slivers(ctx, "ryoshu", 1)
      Memory.clear_slivers(ctx, "faust")
      assert Memory.get(ctx).slivers == %{"faust" => 0, "ryoshu" => 1}
    end
  end

  describe "add_slivers" do
    test "accumulates without upties when the identity is not on the team", %{ctx: ctx} do
      Memory.add_slivers(ctx, "faust", 5)
      assert Memory.get(ctx).slivers == %{"faust" => 5}
    end

    test "spends slivers when the cost is reached", %{ctx: ctx} do
      team_of(ctx, [{"faust", 1, 1}])
      Memory.add_slivers(ctx, "faust", 1)
      assert uptie_of(ctx, "faust") == 1
      Memory.add_slivers(ctx, "faust", 1)
      assert uptie_of(ctx, "faust") == 2
      assert Memory.get(ctx).slivers["faust"] == 0
    end

    test "cascades through several upties", %{ctx: ctx} do
      team_of(ctx, [{"faust", 1, 1}])
      Memory.add_slivers(ctx, "faust", 5)
      assert uptie_of(ctx, "faust") == 3
      assert Memory.get(ctx).slivers["faust"] == 0
    end

    test "stops at uptie 4 and keeps the surplus", %{ctx: ctx} do
      team_of(ctx, [{"faust", 1, 3}])
      Memory.add_slivers(ctx, "faust", 5)
      assert uptie_of(ctx, "faust") == 4
      assert Memory.get(ctx).slivers["faust"] == 2
    end

    test "does nothing for an unknown uptie", %{ctx: ctx} do
      team_of(ctx, [{"faust", 1, nil}])
      Memory.add_slivers(ctx, "faust", 9)
      assert uptie_of(ctx, "faust") == nil
      assert Memory.get(ctx).slivers["faust"] == 9
    end
  end

  test "universal slivers add up", %{ctx: ctx} do
    Memory.add_universal_slivers(ctx, 2)
    Memory.add_universal_slivers(ctx, 1)
    assert Memory.get(ctx).universal_slivers == 3
  end

  describe "bump_floor" do
    test "advances once, resets the map state and locks", %{ctx: ctx} do
      Memory.update(ctx, fn state -> %{state | rolls_used: 2, roll: 4, pending_cell: {1, 1}} end)
      Memory.bump_floor(ctx)
      mem = Memory.get(ctx)

      assert {mem.floor, mem.rolls_used, mem.roll, mem.pending_cell, mem.floor_bump_locked?} ==
               {2, 0, nil, nil, true}

      Memory.bump_floor(ctx)
      assert Memory.current_floor(ctx) == 2
    end

    test "unlock allows the next bump", %{ctx: ctx} do
      Memory.bump_floor(ctx)
      Memory.unlock_floor_bump(ctx)
      Memory.bump_floor(ctx)
      assert Memory.current_floor(ctx) == 3
    end

    test "caps at floor 5", %{ctx: ctx} do
      Memory.put(ctx, :floor, 5)
      Memory.bump_floor(ctx)
      assert Memory.current_floor(ctx) == 5
    end
  end

  describe "sync_team" do
    test "keeps the known uptie over a scanned default", %{ctx: ctx} do
      team_of(ctx, [{"faust", 1, 2}])
      Memory.sync_team(ctx, [entry("faust", 1, 1), entry("ishmael", 2, 1)])
      assert uptie_of(ctx, "faust") == 2
      assert uptie_of(ctx, "ishmael") == 1
    end

    test "takes the scanned uptie when the profile changed", %{ctx: ctx} do
      team_of(ctx, [{"faust", 1, 2}])
      Memory.sync_team(ctx, [entry("faust", 9, 3)])
      assert uptie_of(ctx, "faust") == 3
    end

    test "decorates entries with tier names", %{ctx: ctx} do
      Memory.sync_team(ctx, [entry("faust", 1, 1)])
      assert [%{tier: tier}] = Memory.get(ctx).sinners
      assert is_binary(tier)
    end
  end

  test "set_sinners raises the floor to fit the roster size", %{ctx: ctx} do
    sinners = for n <- 1..8, do: entry("sinner#{n}", n, 1)
    Memory.set_sinners(ctx, sinners)
    assert Memory.current_floor(ctx) == 3
  end

  describe "take_identity" do
    test "replacing another sinner queues a drop", %{ctx: ctx} do
      team_of(ctx, [{"faust", 1, 1}, {"ishmael", 2, 1}])
      Memory.take_identity(ctx, entry("outis", 3, 1), entry("faust", 1, 1))
      mem = Memory.get(ctx)
      assert Enum.sort(Enum.map(mem.sinners, & &1.sinner)) == ["ishmael", "outis"]
      assert [%{sinner: "faust"}] = mem.pending_drops
    end

    test "same sinner swaps in place without a drop", %{ctx: ctx} do
      team_of(ctx, [{"faust", 1, 1}])
      Memory.take_identity(ctx, entry("faust", 5, 3), entry("faust", 1, 1))
      mem = Memory.get(ctx)
      assert [%{sinner: "faust", profile_id: 5}] = mem.sinners
      assert mem.pending_drops == []
    end

    test "a joining identity spends the sinner's banked slivers on upties", %{ctx: ctx} do
      Memory.add_slivers(ctx, "outis", 2)
      Memory.take_identity(ctx, entry("outis", 3, 1), nil)
      assert uptie_of(ctx, "outis") == 2
      assert Memory.get(ctx).slivers["outis"] == 0

      Memory.add_slivers(ctx, "ishmael", 3)
      Memory.take_identity(ctx, entry("ishmael", 4, 2), nil)
      assert uptie_of(ctx, "ishmael") == 3
      assert Memory.get(ctx).slivers["ishmael"] == 0
    end

    test "a joining identity cascades and keeps a surplus", %{ctx: ctx} do
      Memory.add_slivers(ctx, "outis", 6)
      Memory.take_identity(ctx, entry("outis", 3, 1), nil)
      assert uptie_of(ctx, "outis") == 3
      assert Memory.get(ctx).slivers["outis"] == 1
    end

    test "too few slivers leave a joining identity alone", %{ctx: ctx} do
      Memory.add_slivers(ctx, "outis", 1)
      Memory.take_identity(ctx, entry("outis", 3, 1), nil)
      assert uptie_of(ctx, "outis") == 1
      assert Memory.get(ctx).slivers["outis"] == 1
    end

    test "an open slot adds without a drop and clear_drops empties the queue", %{ctx: ctx} do
      team_of(ctx, [{"faust", 1, 1}])
      Memory.take_identity(ctx, entry("outis", 3, 1), nil)
      assert length(Memory.get(ctx).sinners) == 2
      assert Memory.get(ctx).pending_drops == []

      Memory.take_identity(ctx, entry("ishmael", 4, 1), entry("faust", 1, 1))
      assert length(Memory.get(ctx).pending_drops) == 1
      Memory.clear_drops(ctx)
      assert Memory.get(ctx).pending_drops == []
    end
  end

  describe "uptie updates" do
    test "set_uptie only touches the named sinner", %{ctx: ctx} do
      team_of(ctx, [{"faust", 1, 1}, {"ishmael", 2, 1}])
      Memory.set_uptie(ctx, "faust", 3)
      assert {uptie_of(ctx, "faust"), uptie_of(ctx, "ishmael")} == {3, 1}
    end

    test "bump_uptie treats unknown as 1 and caps at 4", %{ctx: ctx} do
      team_of(ctx, [{"faust", 1, nil}, {"ishmael", 2, 4}])
      Memory.bump_uptie(ctx, "faust")
      Memory.bump_uptie(ctx, "ishmael")
      assert {uptie_of(ctx, "faust"), uptie_of(ctx, "ishmael")} == {2, 4}
    end
  end

  test "entry_from_result derives uptie from the match kind" do
    profile = %{sinner: "faust", id: 7, name_en: "Faust EN", name: "Faust"}

    assert Memory.entry_from_result(%{profile: profile, kind: :uptie}) == %{
             sinner: "faust",
             profile_id: 7,
             name: "Faust EN",
             uptie: 3
           }

    assert Memory.entry_from_result(%{profile: %{profile | name_en: nil}, kind: :base}) == %{
             sinner: "faust",
             profile_id: 7,
             name: "Faust",
             uptie: 1
           }
  end

  describe "overflow reconciliation" do
    defp result(sinner, id, kind), do: %{profile: %{sinner: sinner, id: id, name: sinner, name_en: sinner}, kind: kind, score: 0.95}

    test "anonymous entries become known and keep their tracked uptie", %{ctx: ctx} do
      team_of(ctx, [{"ishmael", nil, 2}, {"faust", 1, 1}])
      Memory.reconcile_team(ctx, [result("ishmael", 7, :base), result("faust", 1, :base), result("rodion", 9, :uptie)])
      sinners = Map.new(Memory.get(ctx).sinners, &{&1.sinner, {&1.profile_id, &1.uptie}})
      assert sinners == %{"ishmael" => {7, 2}, "faust" => {1, 1}, "rodion" => {9, 3}}
    end

    test "clamp_floor pins exact caps and finish_overflow removes the dropped sinner", %{ctx: ctx} do
      Memory.put(ctx, :floor, 3)
      Memory.clamp_floor(ctx, 7)
      assert Memory.current_floor(ctx) == 2

      team_of(ctx, [{"faust", 1, 1}])
      Memory.take_identity(ctx, entry("rodion", 9, 1), entry("ishmael", 7, 1))
      assert Memory.get(ctx).pending_take.sinner == "rodion"
      Memory.finish_overflow(ctx, ["faust"], ["faust", "ishmael", "rodion"])
      mem = Memory.get(ctx)
      assert Enum.sort(Enum.map(mem.sinners, & &1.sinner)) == ["ishmael", "rodion"]
      assert {mem.pending_drops, mem.pending_take} == {[], nil}
    end
  end
end
