defmodule StarlightBot.Automation.Shop.Actions.Heal do
  alias StarlightBot.Automation.{Engine, RunMemory}
  alias StarlightBot.Automation.Shop.Ops
  alias StarlightBot.{Ctx, GiftPlans, Teams}
  alias StarlightBot.Input.Mouse

  @menu_check_ms 1_000
  @heal_settle_poll_ms 200
  @heal_settle_timeout_ms 3_000
  @heal_settle_score_tolerance 0.01
  @first_check_poll_ms 100
  @first_check_settle_ms 500

  def run(%{"kind" => kind, "sinner" => nil}, _definition, state, _ctx) when kind in ["heal", "revive"],
    do: {:failed, "no sinner selected", state}

  def run(%{"kind" => "revive", "sinner" => sinner} = step, _definition, state, ctx) do
    state = close_menu(state, ctx)

    with :ok <- check_budget(ctx),
         true <- step["known_dead"] == true or Ops.sinner_dead?(sinner),
         {:ok, state} <- open_menu(state, ctx),
         :ok <- Ops.revive(sinner, ctx) do
      spend(ctx)
      {:done, "revived #{sinner}", state}
    else
      false ->
        {:skipped, "#{sinner} isn't dead", state}

      {:error, :held_for_upties} ->
        {:skipped, "cost is held for upties", state}

      :no_hook ->
        {:failed, "no shop_dead hook for #{sinner}", state}

      {:error, :heal_disabled} ->
        Ops.recover_to_shop(ctx)
        {:skipped, "heal is disabled", %{state | heal_menu_open: false}}

      {:error, {:option_disabled, hook}} ->
        {:skipped, "#{hook} is on, bailing", state}

      {:error, reason} ->
        {:failed, inspect(reason), state}
    end
  end

  def run(step, _definition, state, ctx) do
    target = if step["kind"] == "heal", do: step["sinner"], else: :all

    with :ok <- check_budget(ctx),
         false <- target != :all and settled_full?(target, state),
         {:ok, state} <- open_menu(state, ctx),
         {:ok, healed} <- Ops.heal(target, ctx) do
      spend(ctx)
      {:done, heal_message(target, healed), %{state | last_heal: healed}}
    else
      true ->
        {:skipped, "#{target} already has full HP and SP", state}

      {:error, :held_for_upties} ->
        {:skipped, "cost is held for upties", state}

      {:error, :heal_disabled} ->
        Ops.recover_to_shop(ctx)
        {:skipped, "heal is disabled", %{state | heal_menu_open: false}}

      {:error, {:option_disabled, hook}} ->
        {:skipped, "#{hook} is on, bailing", state}

      {:error, reason} -> {:failed, inspect(reason), state}
    end
  end

  def run_entries([], state, _ctx), do: {[], false, state}

  def run_entries(entries, state, ctx) do
    {lines, acted?, state} = Enum.reduce(entries, {[], false, state}, &run_entry(&1, &2, ctx))
    {lines, acted?, close_menu(state, ctx)}
  end

  defp run_entry(%{subject: %{"action" => "heal_all"}, repeat: "until_full"}, acc, ctx), do: heal_all_until_healed(acc, ctx)
  defp run_entry(%{subject: %{"action" => "heal_all"}, repeat: repeat}, acc, ctx), do: heal_up_to(%{"kind" => "heal_all"}, "all", GiftPlans.heal_all_times(repeat), acc, ctx)

  defp run_entry(%{subject: %{"action" => "revive"}, sinners: sinners, heal_after: heal_after}, {lines, acted?, state}, ctx) do
    state = close_menu(state, ctx)
    statuses = Ops.sinner_statuses(sinners)
    dead = Enum.filter(sinners, &statuses[&1].dead)

    Enum.reduce(dead, {lines, acted?, state}, fn sinner, acc ->
      revived = heal_up_to(%{"kind" => "revive", "sinner" => sinner, "known_dead" => true}, "revive:#{sinner}", 1, acc, ctx)
      if heal_after and healed_count(elem(revived, 2), "revive:#{sinner}") > 0, do: heal_up_to(%{"kind" => "heal", "sinner" => sinner}, "heal:#{sinner}", 1, revived, ctx), else: revived
    end)
  end

  defp run_entry(%{subject: %{"action" => "heal"}, sinners: sinners, repeat: repeat}, acc, ctx) do
    limit = if repeat == "until_full", do: 2, else: 1
    Enum.reduce(sinners, acc, fn sinner, acc -> heal_up_to(%{"kind" => "heal", "sinner" => sinner}, "heal:#{sinner}", limit, acc, ctx) end)
  end

  defp heal_up_to(step, key, limit, {lines, acted?, state} = acc, ctx) do
    if healed_count(state, key) >= limit do
      acc
    else
      case run(step, nil, state, ctx) do
        {:done, detail, state} ->
          state = Map.put(state, :healed, Map.update(Map.get(state, :healed, %{}), key, 1, &(&1 + 1)))
          heal_up_to(step, key, limit, {lines ++ [detail], true, state}, ctx)

        {:failed, detail, state} ->
          {lines ++ ["heal: #{detail}"], acted?, state}

        {:skipped, _detail, state} ->
          {lines, acted?, state}
      end
    end
  end

  defp heal_all_until_healed({_lines, _acted?, state} = acc, ctx) do
    done = healed_count(state, "all")

    if done >= GiftPlans.heal_all_max() or everyone_healed?(state) do
      acc
    else
      {_lines, _acted?, next_state} = next = heal_up_to(%{"kind" => "heal_all"}, "all", done + 1, acc, ctx)
      if healed_count(next_state, "all") > done, do: heal_all_until_healed(next, ctx), else: next
    end
  end

  defp healed_count(state, key), do: Map.get(Map.get(state, :healed, %{}), key, 0)

  defp everyone_healed?(state), do: Enum.all?(Teams.all_sinners(), &(Ops.sinner_dead?(&1) == true or settled_full?(&1, state)))

  def statuses(sinners, fullness_sinners), do: poll_statuses(sinners, fullness_sinners, now() + @first_check_settle_ms)

  defp poll_statuses(sinners, fullness_sinners, deadline) do
    statuses = Ops.sinner_statuses(sinners)
    settled? = Enum.all?(fullness_sinners, &(statuses[&1].dead or statuses[&1].full))

    if settled? or now() >= deadline do
      statuses
    else
      Mouse.dwell(@first_check_poll_ms)
      poll_statuses(sinners, fullness_sinners, deadline)
    end
  end

  defp settled_full?(sinner, %{last_heal: healed}) when healed == sinner or healed == :all do
    Process.sleep(400)
    await_settled(sinner, Ops.sinner_full_reading(sinner), now() + @heal_settle_timeout_ms)
  end

  defp settled_full?(sinner, _state), do: poll_full(sinner, now() + @first_check_settle_ms)

  defp poll_full(sinner, deadline) do
    cond do
      full?(sinner) -> true
      now() >= deadline -> false
      true ->
        Mouse.dwell(@first_check_poll_ms)
        poll_full(sinner, deadline)
    end
  end

  defp await_settled(sinner, previous, deadline) do
    Mouse.dwell(@heal_settle_poll_ms)
    current = Ops.sinner_full_reading(sinner)

    if steady?(previous, current) or now() >= deadline,
      do: reading_full?(current),
      else: await_settled(sinner, current, deadline)
  end

  defp steady?(previous, current) when is_list(previous) and is_list(current) do
    previous
    |> Enum.zip(current)
    |> Enum.all?(fn {{a, matched}, {b, matched}} -> abs(a - b) <= @heal_settle_score_tolerance; _ -> false end)
  end

  defp steady?(previous, current), do: previous == current

  defp reading_full?(reading) when is_list(reading), do: Enum.all?(reading, fn {_score, matched} -> matched end)
  defp reading_full?(_reading), do: false

  defp full?(sinner), do: Ops.sinner_full?(sinner, :sp) == true and Ops.sinner_full?(sinner, :hp) == true

  defp now, do: System.monotonic_time(:millisecond)

  defp heal_message(:all, :all), do: "healed every sinner"
  defp heal_message(target, target), do: "healed #{target}"
  defp heal_message(target, healed), do: "#{target} was already full, healed #{healed} instead"

  def preview(%{"kind" => "revive", "sinner" => sinner}, _definition, state, _ctx) when is_binary(sinner) do
    case Ops.sinner_dead?(sinner) do
      true -> {:would_run, "#{sinner} is dead, would revive", state}
      false -> {:would_run, "#{sinner} isn't dead", state}
      :no_hook -> {:failed, "no shop_dead hook for #{sinner}", state}
    end
  end

  def preview(_step, _definition, state, _ctx), do: {:failed, "no sinner selected", state}

  defp close_menu(%{heal_menu_open: true} = state, ctx) do
    Ops.close_heal_menu(ctx)
    Ops.detect_and_update_cost(ctx)
    %{state | heal_menu_open: false}
  end

  defp close_menu(state, _ctx), do: state

  defp open_menu(%{heal_menu_open: true} = state, ctx) do
    if Engine.check_within(:shop_heal_menu, @menu_check_ms) do
      {:ok, state}
    else
      Ctx.log(ctx, :info, "shop heal: heal menu closed on its own, reopening it")
      open_menu(%{state | heal_menu_open: false}, ctx)
    end
  end

  defp open_menu(state, ctx) do
    with :ok <- Ops.open_heal_menu(ctx), do: {:ok, %{state | heal_menu_open: true}}
  end

  defp check_budget(ctx) do
    if RunMemory.held_cost(ctx) > 0 and RunMemory.cost(ctx) < GiftPlans.heal_cost(), do: {:error, :held_for_upties}, else: :ok
  end

  defp spend(ctx), do: RunMemory.spend_cost(ctx, GiftPlans.heal_cost())
end
