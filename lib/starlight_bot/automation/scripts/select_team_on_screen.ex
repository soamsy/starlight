defmodule StarlightBot.Automation.Scripts.SelectTeamOnScreen do
  use StarlightBot.Navigation.DSL
  alias StarlightBot.Automation.{Engine, RunMemory}
  alias StarlightBot.Ctx
  alias StarlightBot.{BattlePlans, Plans, Teams}
  alias StarlightBot.Vision.{Capture, HookRegistry, Matcher}
  alias StarlightBot.BattlePlans.Resolver
  alias StarlightBot.Input.Mouse

  @max_sweep_scrolls 14
  @scroll_clicks 8
  @hefty_scroll_clicks @scroll_clicks * 2
  @scroll_settle_ms 200
  @order_settle_ms 200
  @sinner_state_timeout_ms 500
  @team_settle_ms 250
  @max_removable_extras 2
  @list_ready_timeout_ms 2_000
  @select_attempts 3
  @selected_timeout_ms 600
  @scroll_down_available :team_selector_scroll_down_available
  @scroll_up_available %{
    team_selector: :team_selector_short_scroll_up_available,
    team_selector_tall: :team_selector_tall_scroll_up_available
  }

  def run(team_id, venue, floor, ctx \\ Ctx.new()) when is_integer(team_id) do
    with {:ok, team} <- fetch_team(team_id, ctx),
         {:ok, checks} <- check_selectors(ctx) do
      apply_team(team, lineup_sinners(team, venue, floor, ctx), checks, ctx)
    end
  end

  def prepare_team(team, hook, ctx) do
    with {:ok, _} <- Engine.act([click(hook, trailing_ms: @team_settle_ms)], ctx),
         {:ok, checks} <- check_selectors(ctx) do
      maybe_select_order(checks.clear_selection or checks.sinner_count_0, first_lineup_sinners(team, ctx), ctx)
    end
  end

  defp first_lineup_sinners(team, ctx) do
    data =
      case Plans.for_team(Teams.get_team(team.id), :battle_plans) do
        %{data: data} -> data
        _ -> nil
      end

    case data |> BattlePlans.lineups() |> List.first() do
      %{"name" => name, "sinners" => sinners} ->
        Ctx.log(ctx, :info, "first lineup: #{name}")
        sinners

      nil ->
        Ctx.log(ctx, :error, "battle plan has no lineups")
        []
    end
  end

  defp lineup_sinners(team, venue, floor, ctx) do
    data =
      case Plans.for_team(Teams.get_team(team.id), :battle_plans) do
        %{data: data} -> data
        _ -> nil
      end

    case Resolver.lineup_for(data, venue, floor) do
      %{"name" => name, "sinners" => sinners} ->
        Ctx.log(ctx, :info, "lineup for #{BattlePlans.venue_label(venue)} F#{floor}: #{name}")
        sinners

      nil ->
        Ctx.log(ctx, :error, "battle plan has no lineup for #{BattlePlans.venue_label(venue)} F#{floor}")
        []
    end
  end

  defp fetch_team(team_id, ctx) do
    case Teams.get_team(team_id) do
      nil ->
        Ctx.log(ctx, :error, "team #{team_id} not found")
        {:error, :team_not_found}

      team ->
        {:ok, team}
    end
  end

  defp check_selectors(ctx) do
    checks = Engine.check_all([:team_selector, :team_selector_tall, :team_selector_gone, :clear_selection, :sinner_count_0])

    if checks.team_selector or checks.team_selector_tall or checks.team_selector_gone do
      {:ok, checks}
    else
      Ctx.log(ctx, :error, "no team selector on screen — wrong screen")
      {:error, :wrong_screen}
    end
  end

  defp apply_team(team, sinners, checks, ctx) do
    can_choose_team = checks.team_selector or checks.team_selector_tall
    can_choose_order = checks.clear_selection or checks.sinner_count_0 or checks.team_selector_gone

    with {:ok, team_action} <- maybe_select_team(can_choose_team, team, ctx),
         :ok <- prepare_order_scan(can_choose_order, team_action, ctx),
         :ok <- maybe_select_order(can_choose_order, sinners, ctx) do
      {:ok, %{team: can_choose_team, order: can_choose_order}}
    end
  end

  defp prepare_order_scan(false, _team_action, _ctx), do: :ok

  defp prepare_order_scan(true, team_action, ctx) do
    steps = if team_action == :acted, do: [sleep(@team_settle_ms)], else: [move_to(:clear_selection)]

    case Engine.act(steps, ctx) do
      {:ok, _} -> :ok
      {:error, _} = err -> err
    end
  end

  defp maybe_select_team(false, _team, ctx) do
    Ctx.log(ctx, :info, "team selector not present — skipping team choice")
    {:ok, :idle}
  end

  defp maybe_select_team(true, team, ctx) do
    case run_hook(team, ctx) do
      nil ->
        Ctx.log(ctx, :error, "team has no hook configured")
        {:error, :team_missing_hook}

      hook ->
        select_team_hook(hook, ctx)
    end
  end

  defp select_team_hook(hook, ctx) do
    case select_hook(String.to_existing_atom(hook), ctx) do
      {:ok, :unchanged} -> {:ok, :idle}
      {:ok, _} -> {:ok, :acted}
      {:error, _} = err -> err
    end
  rescue
    ArgumentError ->
      Ctx.log(ctx, :error, "unrecognized team hook #{inspect(hook)}")
      {:error, :unknown_team_hook}
  end

  defp run_hook(%{id: id}, ctx) do
    case RunMemory.team(ctx) do
      %{id: ^id, hook: hook} -> hook
      _ -> nil
    end
  end

  defp maybe_select_order(false, _order, ctx) do
    Ctx.log(ctx, :info, "order selection not available on this screen — skipping")
    :ok
  end

  defp maybe_select_order(true, [], ctx) do
    Ctx.log(ctx, :info, "lineup has no sinners — skipping")
    :ok
  end

  defp maybe_select_order(true, order, ctx) do
    formation = formation(order)

    result =
      case order_mismatches(formation) do
        [] ->
          fix_first_sinner(formation, ctx)

        mismatches ->
          log_mismatches(mismatches, ctx)
          reselect(formation, ctx)
      end

    with :ok <- result do
      RunMemory.put_formation(ctx, BattlePlans.formation(order))
      :ok
    end
  end

  defp log_mismatches(mismatches, ctx) do
    Ctx.log(ctx, :info, "sinner order needs clearing + reselecting:")
    Enum.each(mismatches, &Ctx.log(ctx, :info, "  #{describe_mismatch(&1)}"))
  end

  defp describe_mismatch({:front, sinner}), do: "#{sinner}: expected in front line, not detected as selected"
  defp describe_mismatch({:backup, sinner}), do: "#{sinner}: expected in backup, not detected as backup"
  defp describe_mismatch({:extra, sinner, kind}), do: "#{sinner}: expected unplaced, detected in #{if kind == :selected, do: "front line", else: "backup"}"

  defp removable_extras?(mismatches) do
    length(mismatches) <= @max_removable_extras and Enum.all?(mismatches, &match?({:extra, _, _}, &1))
  end

  defp first_sinner_survives?(extras, %{front: front, backup: backup}) do
    sinners = front ++ backup
    found = current_first(sinners ++ Enum.map(extras, &elem(&1, 1)))
    found in [nil, List.first(sinners), List.last(sinners)]
  end

  defp remove_extras(extras, formation, ctx) do
    Ctx.log(ctx, :info, "team is a subset of the current one: removing #{Enum.map_join(extras, ", ", &elem(&1, 1))}")

    steps =
      Enum.flat_map(extras, fn {:extra, sinner, kind} -> click_sinner(sinner, kind, :none) end) ++
        [move_to(:clear_selection), sleep(@order_settle_ms)]

    with {:ok, _} <- Engine.act(steps, ctx) do
      case order_mismatches(formation) do
        [] ->
          Ctx.log(ctx, :ok, "removed extra sinners")
          fix_first_sinner(formation, ctx)

        mismatches ->
          log_mismatches(mismatches, ctx)
          reselect(formation, ctx)
      end
    end
  end

  defp reselect(formation, ctx) do
    case Engine.act(order_steps(formation, ctx), ctx) do
      {:ok, _} -> :ok
      {:error, _} = err -> err
    end
  end

  defp fix_first_sinner(%{front: front, backup: backup} = formation, ctx) do
    sinners = front ++ backup
    wanted = List.first(sinners)
    last = List.last(sinners)

    case current_first(sinners) do
      nil ->
        Ctx.log(ctx, :ok, "sinner order already set (first sinner not detected)")
        :ok

      ^wanted ->
        Ctx.log(ctx, :ok, "sinner order already set")
        :ok

      ^last = found ->
        Ctx.log(ctx, :info, "#{found} is first but should be last: re-clicking to move it to the back")
        move_first_to_last(found, formation, ctx)

      found ->
        Ctx.log(ctx, :info, "#{found} is first, expected #{wanted}: clearing + reselecting")
        reselect(formation, ctx)
    end
  end

  defp move_first_to_last(sinner, formation, ctx) do
    steps =
      click_sinner(sinner, :selected, :none) ++
        [sleep(@order_settle_ms)] ++
        click_sinner(sinner, :selected, placement(sinner, formation)) ++
        [move_to(:clear_selection), sleep(@order_settle_ms)]

    with {:ok, _} <- Engine.act(steps, ctx) do
      case order_mismatches(formation) do
        [] ->
          Ctx.log(ctx, :ok, "moved #{sinner} to the back")
          :ok

        mismatches ->
          if removable_extras?(mismatches) and first_sinner_survives?(mismatches, formation) do
            remove_extras(mismatches, formation, ctx)
          else
            log_mismatches(mismatches, ctx)
            reselect(formation, ctx)
          end
      end
    end
  end

  defp current_first(sinners) do
    with {:ok, frame} <- Capture.grab_frame(),
         {:ok, [_ | _] = matches} <- Matcher.find_all_with_scores(frame, :sinner_order_first) do
      {{x, y, w, h}, _score} = Enum.max_by(matches, &elem(&1, 1))
      closest_sinner(sinners, {x + w / 2, y + h / 2})
    else
      _ -> nil
    end
  end

  defp closest_sinner(sinners, {mx, my}) do
    sinners
    |> Enum.flat_map(fn sinner ->
      case HookRegistry.find(sinner_hook(sinner, :selected)) do
        {:ok, %{click_region: {x, y, w, h}}} -> [{sinner, {x + w / 2, y + h / 2}}]
        {:ok, %{region: {x, y, w, h}}} -> [{sinner, {x + w / 2, y + h / 2}}]
        _ -> []
      end
    end)
    |> Enum.min_by(fn {_sinner, {sx, sy}} -> (sx - mx) ** 2 + (sy - my) ** 2 end, fn -> nil end)
    |> case do
      {sinner, _} -> sinner
      nil -> nil
    end
  end

  defp order_mismatches(%{front: front, backup: backup}) do
    placed = MapSet.new(front ++ backup)
    unplaced = Enum.reject(Teams.all_sinners(), &(&1 in placed))

    checks =
      Engine.check_all(
        Enum.map(front, &sinner_hook(&1, :selected)) ++
          Enum.map(backup, &sinner_hook(&1, :backup)) ++
          Enum.map(unplaced, &sinner_hook(&1, :selected)) ++
          Enum.map(unplaced, &sinner_hook(&1, :backup))
      )

    front_mismatches =
      front
      |> Enum.reject(&checks[sinner_hook(&1, :selected)])
      |> Enum.map(&{:front, &1})

    backup_mismatches =
      backup
      |> Enum.reject(&checks[sinner_hook(&1, :backup)])
      |> Enum.map(&{:backup, &1})

    unplaced_mismatches =
      unplaced
      |> Enum.filter(&(checks[sinner_hook(&1, :selected)] or checks[sinner_hook(&1, :backup)]))
      |> Enum.map(fn sinner ->
        {:extra, sinner, if(checks[sinner_hook(sinner, :selected)], do: :selected, else: :backup)}
      end)

    front_mismatches ++ backup_mismatches ++ unplaced_mismatches
  end

  defp order_steps(%{front: front, backup: backup}, ctx) do
    clear_steps(ctx) ++
      Enum.flat_map(front, &click_sinner(&1, :selected, :selected)) ++
      Enum.flat_map(backup, &click_sinner(&1, :backup, :backup))
  end

  defp click_sinner(sinner, hook_kind, expected) do
    [
      click(sinner_hook(sinner, hook_kind)),
      call(__MODULE__, :await_sinner_state, [sinner, expected])
    ]
  end

  defp placement(sinner, %{front: front}), do: if(sinner in front, do: :selected, else: :backup)

  def await_sinner_state(sinner, expected, frame, ctx) do
    deadline = System.monotonic_time(:millisecond) + @sinner_state_timeout_ms

    if poll_sinner_state(sinner, expected, deadline) do
      {:ok, frame}
    else
      Ctx.log(ctx, :info, "#{sinner} did not reach #{expected} within #{@sinner_state_timeout_ms}ms")
      {:ok, frame}
    end
  end

  defp poll_sinner_state(sinner, expected, deadline) do
    selected = sinner_hook(sinner, :selected)
    backup = sinner_hook(sinner, :backup)
    checks = Engine.check_all([selected, backup])

    cond do
      sinner_state_matches?(expected, checks[selected], checks[backup]) -> true
      System.monotonic_time(:millisecond) >= deadline -> false
      true ->
        Process.sleep(50)
        poll_sinner_state(sinner, expected, deadline)
    end
  end

  defp sinner_state_matches?(:selected, selected, _backup), do: selected
  defp sinner_state_matches?(:backup, _selected, backup), do: backup
  defp sinner_state_matches?(:none, selected, backup), do: not selected and not backup

  defp formation(order), do: order |> alive_order() |> BattlePlans.formation()

  defp alive_order(order) do
    dead = Engine.check_all(Enum.map(order, &sinner_hook(&1, :dead)))
    Enum.reject(order, &dead[sinner_hook(&1, :dead)])
  end

  defp clear_steps(ctx) do
    if Engine.check(:sinner_count_0) do
      Ctx.log(ctx, :info, "sinner_count_0 already set — skipping clear_selection")
      []
    else
      confirm = any_of([:clear_selection_confirm, :clear_selection_confirm_2])
      clear_click = click(:clear_selection, settle_ms: 100)

      [clear_click, attempt([await(confirm)], else: [clear_click])] ++
        confirm_enter(confirm, steady: 400) ++ [sleep(500)]
    end
  end

  defp sinner_hook(sinner, kind), do: :"sinner_#{kind}_#{String.replace(sinner, "_", "")}"

  defp select_hook(hook, ctx) when is_atom(hook) do
    selected_hook = :"#{hook}_selected"

    if Engine.check(selected_hook) do
      Ctx.log(ctx, :ok, "#{selected_hook} already selected — nothing to do")
      {:ok, :unchanged}
    else
      {selector, top_team} = selector_pair()
      Ctx.log(ctx, :info, "looking for #{hook} in team selector (#{selector})")

      with true <- find_team(hook, selector, ctx),
           :ok <- click_until_selected(hook, selected_hook, ctx) do
        Ctx.log(ctx, :ok, "selected #{hook}")
        {:ok, hook}
      else
        false ->
          Ctx.log(ctx, :error, "#{hook} not found after sweeping the whole list — falling back to top team")
          select_top_team(ctx, top_team)

        {:error, reason} ->
          Ctx.log(ctx, :error, "#{hook} click failed: #{inspect(reason)} — falling back to top team")
          select_top_team(ctx, top_team)
      end
    end
  end

  defp click_until_selected(hook, selected_hook, ctx, attempt \\ 1) do
    with {:ok, _} <- Engine.act([click(hook)], ctx) do
      if Engine.check_within(selected_hook, @selected_timeout_ms) do
        :ok
      else
        Ctx.log(ctx, :info, "#{selected_hook} not detected after click #{attempt}/#{@select_attempts}")

        if attempt < @select_attempts, do: click_until_selected(hook, selected_hook, ctx, attempt + 1), else: :ok
      end
    end
  end

  defp selector_pair do
    if Engine.check(:team_selector_tall) do
      {:team_selector_tall, :team_selector_tall_top_team}
    else
      {:team_selector, :team_selector_top_team}
    end
  end

  defp find_team(hook, selector, ctx) do
    Engine.check_within(any_of([hook, @scroll_down_available, scroll_available_hook(selector, :up)]), @list_ready_timeout_ms)

    Engine.check(hook) or
      (Engine.check(@scroll_down_available) and scroll_and_check(hook, selector, :down, @hefty_scroll_clicks, ctx)) or
      sweep(hook, selector, :up, ctx) or
      sweep(hook, selector, :down, ctx)
  end

  defp sweep(hook, selector, direction, ctx, scrolls \\ 0) do
    cond do
      scrolls >= @max_sweep_scrolls ->
        Ctx.log(ctx, :info, "team selector: #{scrolls} scrolls #{direction} without reaching the end")
        false

      not Engine.check(scroll_available_hook(selector, direction)) ->
        Ctx.log(ctx, :info, "team selector: reached the #{if direction == :up, do: "top", else: "bottom"} after #{scrolls} scroll(s)")
        false

      scroll_and_check(hook, selector, direction, @scroll_clicks, ctx) ->
        true

      true ->
        sweep(hook, selector, direction, ctx, scrolls + 1)
    end
  end

  defp scroll_available_hook(_selector, :down), do: @scroll_down_available
  defp scroll_available_hook(selector, :up), do: Map.fetch!(@scroll_up_available, selector)

  defp scroll_and_check(hook, selector, direction, clicks, ctx) do
    scroll = if direction == :up, do: scroll_up(clicks), else: scroll_down(clicks)
    Engine.act([move_to(selector), scroll, sleep(@scroll_settle_ms)], ctx)
    Engine.check(hook)
  end

  defp select_top_team(ctx, top_team) do
    Mouse.dwell(@scroll_settle_ms)

    case Engine.act([click(top_team)], ctx) do
      {:ok, _} ->
        Ctx.log(ctx, :ok, "selected top team")
        {:ok, top_team}

      {:error, reason} = err ->
        Ctx.log(ctx, :error, "fallback top-team click failed: #{inspect(reason)}")
        err
    end
  end
end
