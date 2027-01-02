defmodule StarlightBot.Automation.RunMemory do
  alias StarlightBot.Ctx
  alias StarlightBot.PackPlans.Resolver
  alias StarlightBot.{BattlePlans, GiftPlans, Plans, Teams}

  @extreme_retry_floors 11..15
  @extreme_max_retries 2

  def start_link, do: Agent.start_link(fn -> %{} end)

  def stop(%Ctx{run_memory: nil}), do: :ok
  def stop(%Ctx{run_memory: pid}), do: Agent.stop(pid)

  def get(%Ctx{run_memory: nil}, _key, default), do: default
  def get(%Ctx{run_memory: pid}, key, default), do: Agent.get(pid, &Map.get(&1, key, default))

  def update(%Ctx{run_memory: nil}, _key, default, fun), do: fun.(default)

  def update(%Ctx{run_memory: pid} = ctx, key, default, fun) do
    {new_val, snapshot} =
      Agent.get_and_update(pid, fn state ->
        updated_val = fun.(Map.get(state, key, default))
        new_state = Map.put(state, key, updated_val)
        {{updated_val, new_state}, new_state}
      end)

    Ctx.run_memory_changed(ctx, snapshot)
    new_val
  end

  def put(ctx, key, value), do: update(ctx, key, value, fn _ -> value end)

  def merge(%Ctx{run_memory: nil}, _values), do: :ok

  def merge(%Ctx{run_memory: pid} = ctx, values) do
    snapshot = Agent.get_and_update(pid, fn state -> state |> Map.merge(values) |> then(&{&1, &1}) end)
    Ctx.run_memory_changed(ctx, snapshot)
    :ok
  end

  def ego_gifts(ctx), do: Enum.reduce(booked_upties(ctx), owned_gifts(ctx), &apply_booked_uptie/2)

  def booked_upties(ctx), do: get(ctx, :booked_upties, [])

  def book_uptie(ctx, booking), do: update(ctx, :booked_upties, [], &merge_booking(&1, booking))

  def release_uptie(ctx, gift_id), do: update(ctx, :booked_upties, [], &Enum.reject(&1, fn booking -> booking.id == gift_id end))

  def clear_booked_upties(ctx), do: put(ctx, :booked_upties, [])

  def held_cost(ctx) do
    owned = owned_gifts(ctx)
    ctx |> booked_upties() |> Enum.filter(&Map.has_key?(owned, &1.id)) |> Enum.map(& &1.price) |> Enum.sum()
  end

  defp owned_gifts(ctx), do: get(ctx, :ego_gifts, %{})

  defp apply_booked_uptie(%{id: id, to: to}, gifts) do
    case gifts do
      %{^id => gift} -> %{gifts | id => %{gift | uptie: max(gift.uptie, to)}}
      _ -> gifts
    end
  end

  defp merge_booking(bookings, %{id: id} = booking) do
    case Enum.find_index(bookings, &(&1.id == id)) do
      nil -> bookings ++ [booking]
      index -> List.update_at(bookings, index, &%{&1 | to: booking.to, price: &1.price + booking.price})
    end
  end

  def add_ego_gift(ctx, gift_id, gift_name) do
    before = owned_gifts(ctx)

    gifts_after =
      update(ctx, :ego_gifts, %{}, fn gifts ->
        Map.update(gifts, gift_id, %{name: gift_name, uptie: 0, count: 1}, &%{&1 | name: gift_name})
      end)

    unless Map.has_key?(before, gift_id), do: log_inventory(ctx, "+ #{gift_name} (#{gift_id})", gifts_after)
    gifts_after
  end

  def ego_gift_count(ctx, gift_id) do
    case owned_gifts(ctx)[gift_id] do
      nil -> 0
      gift -> gift.count
    end
  end

  def observe_ego_gift_count(ctx, gift_id, gift_name, count) do
    add_ego_gift(ctx, gift_id, gift_name)
    if count > ego_gift_count(ctx, gift_id), do: set_ego_gift_count(ctx, gift_id, count), else: owned_gifts(ctx)
  end

  def set_ego_gift_count(ctx, gift_id, count) do
    old_count = ego_gift_count(ctx, gift_id)
    gifts_after = update(ctx, :ego_gifts, %{}, &Map.update!(&1, gift_id, fn gift -> %{gift | count: count} end))

    if count != old_count,
      do: log_inventory(ctx, "#{gifts_after[gift_id].name || gift_id} count #{old_count} -> #{count}", gifts_after)

    gifts_after
  end

  def set_ego_gift_uptie(ctx, gift_id, uptie) do
    old_uptie = get_in(owned_gifts(ctx), [gift_id, :uptie])

    gifts_after =
      update(ctx, :ego_gifts, %{}, fn gifts ->
        Map.update(gifts, gift_id, %{name: nil, uptie: uptie, count: 1}, &%{&1 | uptie: max(&1.uptie, uptie)})
      end)

    new_uptie = gifts_after[gift_id].uptie

    if new_uptie != old_uptie,
      do: log_inventory(ctx, "#{gifts_after[gift_id].name || gift_id} uptie #{old_uptie || "unknown"} -> #{new_uptie}", gifts_after)

    gifts_after
  end

  def remove_ego_gift(ctx, gift_id) do
    removed = owned_gifts(ctx)[gift_id]

    gifts_after =
      update(ctx, :ego_gifts, %{}, fn gifts ->
        case gifts[gift_id] do
          %{count: count} = gift when count > 1 -> Map.put(gifts, gift_id, %{gift | count: count - 1})
          _ -> Map.delete(gifts, gift_id)
        end
      end)

    if removed, do: log_inventory(ctx, "- #{removed.name || gift_id} (#{gift_id})", gifts_after)
    gifts_after
  end

  def skill_replaces(ctx), do: get(ctx, :skill_replaces, %{})

  def add_skill_replace(ctx, sinner, option) do
    update(ctx, :skill_replaces, %{}, fn replaces ->
      Map.update(replaces, sinner, %{option => 1}, &Map.update(&1, option, 1, fn count -> count + 1 end))
    end)
  end

  def team_replaces(ctx), do: get(ctx, :team_replaces, %{})

  def put_team_replace(ctx, sinner, profile_id), do: update(ctx, :team_replaces, %{}, &Map.put(&1, sinner, profile_id))

  def unfusable_gifts(ctx), do: get(ctx, :unfusable_gifts, MapSet.new())

  def add_unfusable_gifts(ctx, gift_ids), do: update(ctx, :unfusable_gifts, MapSet.new(), &MapSet.union(&1, MapSet.new(gift_ids)))

  defp log_inventory(ctx, change, gifts), do: Ctx.log(ctx, :info, "inventory: #{change}, now #{map_size(gifts)} gift(s)")

  def team(ctx), do: get(ctx, :team, nil)

  def put_team(ctx, team), do: put(ctx, :team, team)

  def floor(ctx), do: get(ctx, :floor, 1)

  def put_floor(ctx, floor) do
    put_bosses_only(ctx, false)
    put(ctx, :floor, floor)
  end

  def floor_pending?(ctx), do: get(ctx, :floor_pending, false)

  def put_floor_pending(ctx, pending), do: put(ctx, :floor_pending, pending)

  def bosses_only?(ctx), do: get(ctx, :bosses_only, false)

  def put_bosses_only(ctx, bosses_only), do: put(ctx, :bosses_only, bosses_only)

  def venue(ctx), do: get(ctx, :venue, "md_battle")

  def put_venue(ctx, venue), do: put(ctx, :venue, venue)

  def formation(ctx), do: get(ctx, :formation, nil)

  def put_formation(ctx, formation), do: put(ctx, :formation, formation)

  def raise_floor(ctx, read) do
    put_floor_pending(ctx, false)
    current = get(ctx, :floor, 1)

    if read < current do
      Ctx.log(ctx, :info, "floor read as #{read} but already on #{current}, keeping #{current}")
      current
    else
      if read > current, do: put_bosses_only(ctx, false)
      update(ctx, :floor, read, &max(&1, read))
    end
  end

  def dungeon_map(ctx), do: get(ctx, :dungeon_map, nil)

  def put_dungeon_map(ctx, map), do: put(ctx, :dungeon_map, map)

  def visited_packs(ctx), do: get(ctx, :visited_packs, [])

  def add_visited_pack(ctx, pack_id) do
    update(ctx, :visited_packs, [], fn visited -> if pack_id in visited, do: visited, else: visited ++ [pack_id] end)
  end

  def add_picked_pack(ctx, pack_name) do
    key = {get(ctx, :run_progress, %{})[:current], get(ctx, :floor, 1)}
    update(ctx, :picked_packs, %{}, &Map.put(&1, key, pack_name))
  end

  def current_pack(ctx) do
    key = {get(ctx, :run_progress, %{})[:current], get(ctx, :floor, 1)}
    ctx |> get(:picked_packs, %{}) |> Map.get(key)
  end

  def cost(ctx) do
    case get(ctx, :cost, nil) do
      nil -> nil
      cost -> cost - held_cost(ctx)
    end
  end

  def put_cost(ctx, cost), do: put(ctx, :cost, cost)

  def spend_cost(ctx, amount) do
    case get(ctx, :cost, nil) do
      nil -> :ok
      cost -> put_cost(ctx, cost - amount)
    end
  end

  def shop_plan(ctx), do: get(ctx, :shop_plan, nil)

  def put_shop_plan(ctx, plan), do: put(ctx, :shop_plan, plan)

  def shop_progress(ctx), do: get(ctx, :shop_progress, nil)

  def put_shop_progress(ctx, progress), do: put(ctx, :shop_progress, progress)

  def clear_shop_progress(ctx) do
    if shop_progress(ctx), do: put(ctx, :shop_progress, nil), else: :ok
  end

  def shop_stages(ctx) do
    case gift_plan(ctx) do
      %{"sections" => [_ | _] = sections} ->
        total = Enum.count(sections, &(&1["pursue_optional"] != true))
        {done_count(shop_plan(ctx)), total}

      _ ->
        nil
    end
  end

  defp done_count(%{steps: steps}), do: steps |> Enum.filter(&(&1.outcome in [:done, :skipped])) |> Enum.uniq_by(& &1.id) |> length()
  defp done_count(_trace), do: 0

  def gift_plan(ctx) do
    with %{id: team_id} <- team(ctx),
         %{} = full <- Teams.get_team(team_id),
         %{data: data} when is_map(data) <- Plans.for_team(full, :gift_plans) do
      GiftPlans.for_run(data, run_kind(team(ctx)))
    else
      _ -> nil
    end
  end

  def context(ctx), do: get(ctx, :context, nil)

  def put_context(ctx, context), do: put(ctx, :context, context)

  def battle_plan(ctx) do
    with %{id: team_id} <- team(ctx),
         %{} = full <- Teams.get_team(team_id),
         %{data: data} when is_map(data) <- Plans.for_team(full, :battle_plans) do
      data
    else
      _ -> nil
    end
  end

  def battle_track(ctx, kind) do
    case context(ctx) do
      :luxcavation -> "lux_" <> kind
      _ -> mode(ctx) <> "_" <> kind
    end
  end

  def battle_turn(ctx), do: get(ctx, :battle_turn, 1)

  def put_battle_turn(ctx, turn), do: put(ctx, :battle_turn, turn)

  def battle_retries(ctx), do: get(ctx, :battle_retries, 0)

  def put_battle_retries(ctx, retries), do: put(ctx, :battle_retries, retries)

  def reset_battle_retries(ctx) do
    if battle_retries(ctx) != 0, do: put_battle_retries(ctx, 0)
    clear_retry_pending(ctx)
  end

  def settle_battle_retries(ctx) do
    if get(ctx, :retry_pending, false), do: :ok, else: reset_battle_retries(ctx)
  end

  def clear_retry_pending(ctx) do
    if get(ctx, :retry_pending, false), do: put(ctx, :retry_pending, false)
    :ok
  end

  def target_check_started_at(ctx), do: get(ctx, :target_check_started_at, nil)

  def arm_target_check(ctx), do: put(ctx, :target_check_started_at, System.monotonic_time(:millisecond))

  def disarm_target_check(ctx) do
    if target_check_started_at(ctx) != nil, do: put(ctx, :target_check_started_at, nil)
    :ok
  end

  def has_ego_gift_named?(ctx, name), do: Enum.any?(ego_gifts(ctx), fn {_id, gift} -> gift.name == name end)

  def give_up(ctx), do: get(ctx, :give_up, nil)

  def give_up?(ctx), do: give_up(ctx) != nil

  def put_give_up(ctx, reason), do: put(ctx, :give_up, reason)

  def restart_pending?(ctx), do: get(ctx, :restart_pending, false)

  def put_restart_pending(ctx, pending), do: put(ctx, :restart_pending, pending)

  def claim_battle_retry(ctx) do
    retries = battle_retries(ctx)
    max_retries = max_battle_retries(ctx)

    cond do
      give_up?(ctx) ->
        :give_up

      retries < max_retries ->
        put_battle_retries(ctx, retries + 1)
        put(ctx, :retry_pending, true)
        put_battle_turn(ctx, 1)
        {:retry, retries + 1, max_retries}

      true ->
        put_give_up(ctx, :too_many_retries)
        :give_up
    end
  end

  defp max_battle_retries(ctx) do
    planned = get(ctx, :battle_max_retries, nil) || BattlePlans.max_retries(nil)

    if context(ctx) != :luxcavation and get(ctx, :floor, 1) in @extreme_retry_floors,
      do: min(planned, @extreme_max_retries),
      else: planned
  end

  def mode(ctx), do: get(ctx, :mode, nil) || mode_for(team(ctx), get(ctx, :floor, 1))

  def put_mode(ctx, mode), do: put(ctx, :mode, mode)

  def mode_for(%{id: _} = team, floor), do: Resolver.mode_for_floor(Map.get(pack_plan_data(team), "mode_schedule", []), floor)
  def mode_for(_team, _floor), do: "normal"

  def full_hard?(team), do: team |> pack_plan_data() |> Resolver.full_hard?()

  def extreme?(team), do: team |> pack_plan_data() |> Resolver.extreme?()

  def run_kind(team), do: team |> pack_plan_data() |> Resolver.run_kind()

  defp pack_plan_data(%{id: team_id} = team) do
    with %{} = full <- Teams.get_team(team_id),
         %{data: %{"mode_schedule" => schedule} = data} when is_list(schedule) <- Plans.for_team(full, :pack_plans) do
      Resolver.with_mode_override(data, Map.get(team, :mode_override))
    else
      _ -> %{}
    end
  end
end
