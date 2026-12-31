defmodule StarlightBot.Schemacraft.Runner do
  alias StarlightBot.Automation.Engine
  alias StarlightBot.Automation.RunMemory
  alias StarlightBot.Ctx
  alias StarlightBot.Navigation.{Catalog, DSL}
  alias StarlightBot.Navigation.Runner, as: NavRunner
  alias StarlightBot.Schemacraft.{Board, IO, Memory, Rewards, Screens, Team, Trace}

  @locate_timeout_ms 10_000
  @locate_poll_ms 300
  @relocalize_attempts 4
  @nudge_settle_ms 1_500
  @stuck_limit 40
  @retry_leave_ms 4_000
  @failure_recheck_ms 8_000
  @failure_retries 5
  @failure_recheck_poll_ms 500
  @battle_poll_ms 2_000
  @auto_ego_off_clicks 3
  @auto_ego_off_wait_ms 3_000
  @auto_ego_hover_offset_px 100
  @auto_ego_hover_settle_ms 300
  @battle_wander_ms 5_000..10_000
  @exit_door_wait_ms 30_000
  @exit_home_wait_ms 15_000
  @battle_outcome_poll_ms 250
  @battle_animation_grace_ms 60_000
  @battle_limit_ms 15 * 60_000

  def run(run_count, ctx) do
    if RunMemory.get(ctx, :sc, nil) == nil, do: Memory.start(ctx, run_count), else: RunMemory.put(ctx, :context, :schemacraft)
    Memory.event(ctx, :info, "schemacraft runner started on floor #{Memory.current_floor(ctx)}")
    __MODULE__.loop(ctx, %{last: nil, repeats: 0, failures: 0})
  end

  def loop(ctx, state) do
    IO.hold_while_paused(ctx)

    case __MODULE__.tick(ctx, state) do
      {:done, result} -> result
      {:continue, state} -> __MODULE__.loop(ctx, state)
    end
  end

  def tick(ctx, state) do
    case locate_with_recovery(ctx, @relocalize_attempts) do
      {:ok, screen} ->
        state = track(state, screen)
        Memory.put(ctx, :screen, screen)
        dispatch(ctx, screen, state)

      :unknown ->
        outside_schemacraft(ctx, state)
    end
  end

  defp locate_with_recovery(ctx, attempts_left) do
    case NavRunner.check_screens(Screens.__nav_screens__()) do
      {:ok, _} = ok -> ok
      _ -> if outside_known?(), do: :unknown, else: locate_waiting(ctx, attempts_left)
    end
  end

  defp locate_waiting(ctx, attempts_left) do
    case locate(Screens.__nav_screens__(), System.monotonic_time(:millisecond) + @locate_timeout_ms) do
      {:ok, _} = ok ->
        ok

      :unknown ->
        if outside_known?() or attempts_left <= 1 do
          :unknown
        else
          Memory.event(ctx, :info, "relocalizing: no schemacraft screen recognized, nudging (#{attempts_left - 1} attempt(s) left)")
          nudge(ctx)
          locate_waiting(ctx, attempts_left - 1)
        end
    end
  end

  defp nudge(ctx) do
    _ = IO.click(ctx, :safe_corner)
    IO.sleep(@nudge_settle_ms)
    _ = IO.act(ctx, [DSL.key(:esc)])
    IO.sleep(@nudge_settle_ms)
  end

  defp outside_known?, do: match?({:ok, _}, NavRunner.check_screens(outside_screens()))

  defp outside_screens do
    schemacraft = MapSet.new(Screens.__nav_screens__(), & &1.name)
    Enum.reject(Catalog.all_screens(), &MapSet.member?(schemacraft, &1.name))
  end

  defp outside_schemacraft(ctx, state) do
    case NavRunner.check_screens(outside_screens()) do
      {:ok, :home_drive} ->
        Memory.event(ctx, :info, "on the drive screen, opening schemacraft")
        IO.click(ctx, :home_drive_schemacraft)
        IO.wait(:sc_door, 10_000)
        {:continue, %{state | repeats: state.repeats + 1}}

      {:ok, screen} ->
        Memory.event(ctx, :info, "outside schemacraft on #{screen}, heading to the drive screen")

        case Engine.goto(screen, :home_drive, ctx) do
          {:ok, _} ->
            {:continue, %{state | repeats: state.repeats + 1}}

          error ->
            IO.pause_for_user(ctx, "could not reach the drive screen from #{screen}: #{inspect(error)}")
            {:continue, %{state | repeats: 0}}
        end

      other ->
        IO.pause_for_user(ctx, "screen not recognized (catalog says #{inspect(other)}). Add it to Schemacraft.Screens with a handler in Schemacraft.Runner, then resume")
        {:continue, %{state | repeats: 0}}
    end
  end

  defp dispatch(ctx, screen, %{repeats: repeats} = state) when repeats > @stuck_limit do
    IO.pause_for_user(ctx, "stuck on #{screen} for #{repeats} consecutive visits")
    {:continue, %{state | repeats: 0}}
  end

  defp dispatch(ctx, screen, state) do
    case safely(ctx, screen) do
      :ok ->
        {:continue, %{state | failures: 0}}

      :done ->
        Memory.event(ctx, :ok, "schemacraft run finished")
        {:done, {:ok, :schemacraft_finished}}

      {:error, reason} ->
        Memory.event(ctx, :error, "#{screen} failed: #{inspect(reason)}")

        if screen_changed?(ctx, screen, @failure_recheck_ms) do
          Memory.event(ctx, :info, "#{screen} is no longer showing, relocalizing instead of pausing")
          {:continue, %{state | repeats: 0, failures: 0}}
        else
          retry_or_pause(ctx, screen, reason, state)
        end
    end
  end

  defp retry_or_pause(ctx, screen, _reason, %{failures: failures} = state) when failures < @failure_retries do
    Memory.event(ctx, :info, "#{screen} still showing after the failure, retrying the handler (#{failures + 1}/#{@failure_retries})")
    {:continue, %{state | repeats: 0, failures: failures + 1}}
  end

  defp retry_or_pause(ctx, screen, reason, state) do
    IO.pause_for_user(ctx, "#{screen} failed with #{inspect(reason)}")
    {:continue, %{state | repeats: 0, failures: 0}}
  end

  defp screen_changed?(ctx, screen, window_ms) do
    deadline = System.monotonic_time(:millisecond) + window_ms
    recheck_screen(ctx, screen, deadline)
  end

  defp recheck_screen(ctx, screen, deadline) do
    case NavRunner.check_screens(Screens.__nav_screens__()) do
      {:ok, ^screen} ->
        if System.monotonic_time(:millisecond) >= deadline do
          false
        else
          Process.sleep(@failure_recheck_poll_ms)
          recheck_screen(ctx, screen, deadline)
        end

      _ ->
        true
    end
  end

  defp track(%{last: screen} = state, screen), do: %{state | repeats: state.repeats + 1}
  defp track(state, screen), do: %{state | last: screen, repeats: 1}

  defp safely(ctx, screen) do
    __MODULE__.handle(screen, ctx)
  rescue
    exception ->
      Ctx.log(ctx, :error, "#{screen} handler crashed: #{Exception.format(:error, exception, __STACKTRACE__)}")
      {:error, {:exception, Exception.message(exception)}}
  catch
    :exit, reason ->
      Ctx.log(ctx, :error, "#{screen} handler exited: #{inspect(reason)}")
      {:error, {:exit, reason}}
  end

  defp locate(screens, deadline) do
    case NavRunner.check_screens(screens) do
      {:ok, _} = ok ->
        ok

      :unknown ->
        if System.monotonic_time(:millisecond) >= deadline do
          :unknown
        else
          Process.sleep(@locate_poll_ms)
          locate(screens, deadline)
        end
    end
  end

  def handle(:sc_door, ctx) do
    Memory.stage(ctx, "entering schemacraft")

    with :ok <- IO.click(ctx, :sc_door) do
      if IO.wait(:sc_starting_team, 45_000), do: :ok, else: {:error, :starting_team_never_appeared}
    end
  end

  def handle(:sc_starting_team, ctx) do
    Memory.stage(ctx, "starting team")

    with :ok <- ensure_team(ctx),
         :ok <- IO.click(ctx, :sc_starting_team_commence_craft) do
      Memory.event(ctx, :info, "commencing craft")
      if IO.wait_gone(:sc_starting_team, 30_000), do: :ok, else: {:error, :commence_craft_did_not_leave_starting_team}
    end
  end

  def handle(:sc_graph, ctx), do: Board.graph_turn(ctx)

  def handle(:sc_graph_pause_and_exit, ctx) do
    Memory.event(ctx, :info, "pause and exit menu is open, closing it with esc")

    with :ok <- IO.act(ctx, [DSL.key(:esc)]) do
      IO.wait_gone(:sc_graph_pause_and_exit, 5_000)
      :ok
    end
  end
  def handle(:sc_graph_team_loadout, ctx) do
    Memory.event(ctx, :info, "team loadout is open, closing it with esc")

    with :ok <- IO.act(ctx, [DSL.key(:esc)]) do
      IO.leave_screen(ctx, :sc_graph_team_loadout, 5_000, "team loadout", :team_loadout_never_closed)
      :ok
    end
  end

  def handle(:sc_team_select, ctx), do: Team.handle(ctx)
  def handle(:sc_battle, ctx), do: battle(ctx)

  def handle(:sc_battle_report, ctx) do
    Memory.stage(ctx, "battle report")

    if IO.visible?(:sc_battle_report_retry) and retry_battle(ctx) do
      :ok
    else
      with :ok <- IO.click_until_gone(ctx, :sc_battle_report_confirm, tries: 6, every: 1_500) do
        IO.wait_gone(:sc_battle_report, 10_000)
        :ok
      end
    end
  end

  def handle(:sc_reward_pack_choice, ctx), do: Rewards.pack_choice(ctx)
  def handle(:sc_reward_idego, ctx), do: Rewards.idego(ctx)
  def handle(:sc_reward_idego_team_overflow, ctx), do: Rewards.team_overflow(ctx)
  def handle(:sc_schema_clear_rewards_sinner_packs, ctx), do: Rewards.schema_clear_sinner_packs(ctx)
  def handle(:sc_schema_clear_rewards, ctx), do: Rewards.schema_clear(ctx)
  def handle(:sc_schema_clear_rewards_uptie, ctx), do: Rewards.schema_clear_uptie(ctx)
  def handle(:sc_reward_elite, ctx), do: Rewards.elite_reward(ctx)
  def handle(:sc_reward_elite_slivers, ctx), do: Rewards.elite_slivers(ctx)
  def handle(:sc_respite, ctx), do: Board.respite(ctx)
  def handle(:sc_respite_exchanger, ctx), do: Board.exchanger(ctx)
  def handle(:sc_respite_unclaimed_rewards, ctx), do: Board.respite_unclaimed_rewards(ctx)
  def handle(:sc_respite_uptie_selection, ctx), do: Board.respite_uptie(ctx)
  def handle(:sc_respite_universal_slivers, ctx), do: Board.respite_uptie(ctx, "universal sliver uptie", :sc_respite_universal_slivers)
  def handle(:sc_event, ctx), do: Board.event(ctx)
  def handle(:sc_temptation, ctx), do: Board.temptation(ctx)
  def handle(:sc_temptation_unclaimed_rewards, ctx), do: Board.temptation_unclaimed_rewards(ctx)

  def handle(screen, ctx) when screen in [:sc_reward_idego_replace_ego, :sc_reward_idego_replace_identity] do
    Memory.event(ctx, :info, "#{screen}: treating as a refinement and clicking it")

    with :ok <- IO.click(ctx, screen) do
      IO.wait_gone(screen, 8_000)
      :ok
    end
  end

  def handle(:sc_final_battle_results, ctx) do
    Memory.stage(ctx, "run complete")
    mem = Memory.get(ctx)
    done = mem.runs_done
    total = mem.runs_total
    Memory.event(ctx, :ok, "final battle results reached (run #{done + 1} of #{total})")

    with :ok <- IO.click(ctx, :sc_final_battle_results),
         true <- IO.wait(:sc_door, @exit_door_wait_ms) || {:error, :door_never_appeared_after_results} do
      if done + 1 < total do
        Memory.finish_run(ctx)
        Memory.event(ctx, :info, "run #{done + 1} of #{total} complete, entering the next one")
        :ok
      else
        exit_to_home(ctx)
      end
    end
  end

  def handle(screen, _ctx), do: {:error, {:no_handler_for_screen, screen}}

  defp exit_to_home(ctx) do
    with :ok <- IO.act(ctx, [DSL.key(:esc)]) do
      if wait_home_drive(System.monotonic_time(:millisecond) + @exit_home_wait_ms) do
        :done
      else
        {:error, :home_drive_never_appeared}
      end
    end
  end

  defp wait_home_drive(deadline) do
    cond do
      outside_known?() -> true
      System.monotonic_time(:millisecond) >= deadline -> false
      true -> IO.sleep(500) && wait_home_drive(deadline)
    end
  end

  defp battle(ctx) do
    Memory.stage(ctx, "in battle, waiting")
    Memory.unlock_floor_bump(ctx)
    Memory.update(ctx, fn state -> %{state | next_battle: :normal} end)
    Memory.event(ctx, :info, "battle started (floor #{Memory.current_floor(ctx)}), waiting for it to finish")
    IO.premove(ctx, :battle_safe_click_spot, wander_ms: Enum.random(@battle_wander_ms))
    started = System.monotonic_time(:millisecond)
    wait_battle(ctx, started)
  end

  defp wait_battle(ctx, started, off_clicks \\ @auto_ego_off_clicks) do
    IO.hold_while_paused(ctx)
    elapsed = System.monotonic_time(:millisecond) - started

    cond do
      elapsed > @battle_limit_ms ->
        {:error, :battle_over_15_minutes}

      IO.visible?(:sc_battle) ->
        off_clicks = turn_auto_ego_off(ctx, off_clicks)
        Process.sleep(@battle_poll_ms)
        wait_battle(ctx, started, off_clicks)

      true ->
        deadline = System.monotonic_time(:millisecond) + @battle_animation_grace_ms

        case IO.holding_click(fn -> await_battle_outcome(deadline) end) do
          :resumed ->
            wait_battle(ctx, started, off_clicks)

          {:over, screen} ->
            finish_battle(ctx, elapsed, "now on #{screen}")

          :timeout ->
            finish_battle(ctx, elapsed, "battle screen gone for #{div(@battle_animation_grace_ms, 1000)}s, handing back to relocalization")
        end
    end
  end

  defp turn_auto_ego_off(ctx, off_clicks) do
    if off_clicks > 0 and Memory.get(ctx).auto_ego in [:unneeded, :verify_off] and IO.visible?(:sc_battle_ego_auto_on) do
      move_off_auto_ego(ctx)
      IO.sleep(@auto_ego_hover_settle_ms)

      if IO.visible?(:sc_battle_ego_auto_on) do
        Memory.event(ctx, :info, "battle: auto ego is on and should be off, clicking it")
        IO.click(ctx, :sc_battle_ego_auto_on)
        move_off_auto_ego(ctx)

        if IO.wait_gone(:sc_battle_ego_auto_on, @auto_ego_off_wait_ms) do
          Memory.event(ctx, :info, "battle: auto ego is off")
          Memory.put(ctx, :auto_ego, :unneeded)
        end

        off_clicks - 1
      else
        off_clicks
      end
    else
      off_clicks
    end
  end

  defp move_off_auto_ego(ctx) do
    case IO.region(:sc_battle_ego_auto_on) do
      {x, y, _w, h} -> IO.move_point(ctx, {x - @auto_ego_hover_offset_px, y + h / 2})
      nil -> :ok
    end
  end

  defp await_battle_outcome(deadline) do
    case NavRunner.check_screens(Screens.__nav_screens__()) do
      {:ok, :sc_battle} ->
        :resumed

      {:ok, screen} ->
        {:over, screen}

      _ ->
        if System.monotonic_time(:millisecond) >= deadline do
          :timeout
        else
          Process.sleep(@battle_outcome_poll_ms)
          await_battle_outcome(deadline)
        end
    end
  end

  defp finish_battle(ctx, elapsed, note) do
    Memory.update(ctx, fn state -> %{state | battles: state.battles + 1} end)
    Memory.event(ctx, :ok, "battle over after #{div(elapsed, 1000)}s (#{note})")
    Trace.note(ctx, "battle", %{seconds: div(elapsed, 1000), note: note})
    :ok
  end

  defp retry_battle(ctx) do
    Memory.event(ctx, :info, "battle lost, clicking retry")
    Trace.note(ctx, "battle_lost", %{})
    _ = IO.click(ctx, :sc_battle_report_retry)
    Memory.demand_auto_ego(ctx)

    if IO.wait_gone(:sc_battle_report, @retry_leave_ms) do
      Memory.event(ctx, :info, "retrying the battle")
      true
    else
      Memory.event(ctx, :info, "retry did not leave the report screen, confirming instead")
      false
    end
  end

  @team_tries 20
  @settle_ms 500

  defp ensure_team(ctx), do: ensure_team(ctx, @team_tries)

  defp ensure_team(_ctx, 0), do: {:error, :team_never_became_ready}

  defp ensure_team(ctx, tries) do
    ego_button? = IO.visible?(:sc_starting_team_reshuffle_ego)
    no_ego? = IO.visible?(:sc_starting_team_no_ego_chosen)

    cond do
      ego_button? and not no_ego? ->
        Process.sleep(@settle_ms)
        if team_ready?(), do: :ok, else: ensure_team(ctx, tries - 1)

      ego_button? ->
        with :ok <- IO.click(ctx, :sc_starting_team_reshuffle_ego) do
          IO.wait_gone(:sc_starting_team_no_ego_chosen, 1_500)
          ensure_team(ctx, tries - 1)
        end

      true ->
        with :ok <- IO.click(ctx, :sc_starting_team_reshuffle_team) do
          if IO.wait(:sc_starting_team_reshuffle_ego, 1_500), do: Process.sleep(@settle_ms)
          ensure_team(ctx, tries - 1)
        end
    end
  end

  defp team_ready? do
    IO.visible?(:sc_starting_team_reshuffle_ego) and not IO.visible?(:sc_starting_team_no_ego_chosen)
  end

end
