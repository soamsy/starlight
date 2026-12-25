defmodule StarlightBotWeb.Live.RunnerLiveTest do
  use ExUnit.Case, async: false

  import Phoenix.LiveViewTest, only: [render_component: 2]
  alias StarlightBot.RunnerForms
  alias StarlightBotWeb.Live.RunnerLive, as: Live

  @teams [%{id: 5, name: "Burn"}, %{id: 10, name: "Saikai"}]
  @burn %{id: 5, hook: nil, mode: "default", search: "default"}
  @saikai %{id: 10, hook: nil, mode: "default", search: "default"}
  @saikai_pierce %{id: 10, hook: "team_pierce", mode: "default", search: "default"}
  @burn_hooked %{@burn | hook: "team_burn"}
  @bleed %{id: 7, hook: nil, mode: "default", search: "default"}

  defp socket(picks) do
    %Phoenix.LiveView.Socket{
      assigns: %{__changed__: %{}, flash: %{}, teams: @teams, picks: picks, reserve: [], reorder_rev: 0, start_index: 0, run_count: "1", weekly_bonuses: "3", weekly_when: "hard", collect_enkephalin: false, collect_xp: false, enkephalin_convert_count: "0", pending_action: nil, countdown: nil, phase: :idle, other_running?: false, run_kind: nil, run_memory: %{}}
    }
  end

  setup do
    :ok = StarlightBot.TestDB.checkout()
  end

  defp event(socket, name, params) do
    {:noreply, socket} = Live.handle_event(name, params, socket)
    socket
  end

  test "parse_team_picks keeps known teams in order, repeats included, and falls back when none are valid" do
    assert RunnerForms.parse_team_picks(["10", "5", "10"], nil, nil, nil, @teams) == [@saikai, @burn, @saikai]
    assert RunnerForms.parse_team_picks(["10", "99", "x"], nil, nil, nil, @teams) == [@saikai]
    assert RunnerForms.parse_team_picks(["99"], nil, nil, nil, @teams, [@burn]) == [@burn]
    assert RunnerForms.parse_team_picks(nil, nil, nil, nil, @teams, [@burn]) == [@burn]
  end

  test "parse_team_picks keeps each row's hook and leaves blank ones unset" do
    assert RunnerForms.parse_team_picks(["10", "10"], ["team_pierce", "team_slash"], nil, nil, @teams) == [@saikai_pierce, %{@saikai | hook: "team_slash"}]
    assert RunnerForms.parse_team_picks(["10", "5"], ["team_burn", ""], nil, nil, @teams) == [%{@saikai | hook: "team_burn"}, @burn]
    assert RunnerForms.parse_team_picks(["5", "10"], ["team_burn"], nil, nil, @teams) == [@burn_hooked, @saikai]
  end

  test "parse_team_picks keeps each row's mode override and falls back to default for unknown values" do
    assert RunnerForms.parse_team_picks(["10", "10", "5"], nil, ["hard_3", "extreme", "bogus"], nil, @teams) ==
             [%{@saikai | mode: "hard_3"}, %{@saikai | mode: "extreme"}, @burn]
  end

  test "set_pick_option changes one entry's mode or search and ignores unknown values" do
    socket = socket([@burn, @burn]) |> event("set_pick_option", %{"list" => "cycle", "index" => "1", "key" => "mode", "option" => "hard_4"})
    socket = event(socket, "set_pick_option", %{"list" => "cycle", "index" => "0", "key" => "search", "option" => "none"})
    assert socket.assigns.picks == [%{@burn | search: "none"}, %{@burn | mode: "hard_4"}]

    socket = event(socket, "set_pick_option", %{"list" => "cycle", "index" => "1", "key" => "mode", "option" => "bogus"})
    assert Enum.at(socket.assigns.picks, 1).mode == "default"
  end

  test "+ team adds a copy of the last team to the bottom of the reserve, and the cycle never shrinks below one" do
    socket = socket([@burn, @saikai]) |> event("add_team", %{})
    assert socket.assigns.picks == [@burn, @saikai]
    assert socket.assigns.reserve == [@saikai]

    socket = socket |> event("add_team", %{}) |> event("remove_reserve_team", %{"index" => "0"})
    assert socket.assigns.reserve == [@saikai]

    socket = socket |> event("remove_cycle_team", %{"index" => "1"}) |> event("remove_cycle_team", %{"index" => "0"})
    assert socket.assigns.picks == [@burn]
  end

  test "restoring a saved form reads its team list and hooks" do
    socket = Live.restore_form(socket([@burn]), %{"team_ids" => ["10", "5"], "team_hooks" => ["team_pierce", "team_burn"], "run_count" => "4", "rewards" => "weekly"})
    assert socket.assigns.picks == [@saikai_pierce, @burn_hooked]
    assert socket.assigns.run_count == "4"
    assert {socket.assigns.weekly_bonuses, socket.assigns.weekly_when} == {"3", "always"}
    assert Live.restore_form(socket, nil) == socket
  end

  test "every form change is saved, and the saved form makes the same run" do
    event(socket([@burn]), "update_form", %{"team_ids" => ["10", "5"], "team_hooks" => ["team_pierce", "team_burn"], "start_index" => "1", "run_count" => "3", "collect_xp" => "true"})

    saved = RunnerForms.get("mirror_dungeon")
    assert %{"team_ids" => ["10", "5"], "team_hooks" => ["team_pierce", "team_burn"], "start_index" => "1", "run_count" => "3", "collect_xp" => "true", "rewards" => "claim", "weekly_bonuses" => "3", "weekly_when" => "hard"} = saved
    assert {:ok, {:run_mirror_dungeon, [@burn_hooked, @saikai_pierce], 3, %{collect_xp?: true}}} = RunnerForms.mirror_dungeon_action(saved, @teams)
  end

  test "running queues the whole cycle" do
    socket = event(socket([@burn]), "run", %{"team_ids" => ["10", "5"], "run_count" => "2"})
    assert {:run_mirror_dungeon, [@saikai, @burn], 2, %{rewards: :none, collect_enkephalin?: false}} = socket.assigns.pending_action
    assert Live.pending_action_label(socket.assigns.pending_action) == "mirror dungeon: 2 run(s) cycling 2 teams (dry run, refusing rewards)"
  end

  test "collecting enkephalin carries the shared lunacy conversion count into the run config" do
    {:ok, 2} = StarlightBot.AppSettings.put_enkephalin_convert_count(2)
    params = %{"team_ids" => ["5"], "run_count" => "2", "collect_enkephalin" => "true"}
    socket = event(socket([@burn]), "run", params)

    assert {:run_mirror_dungeon, [@burn], 2, %{collect_enkephalin?: true, enkephalin_convert_count: 2}} = socket.assigns.pending_action
    assert Live.pending_action_label(socket.assigns.pending_action) =~ "enkephalin before each run"
    assert :error = StarlightBot.AppSettings.put_enkephalin_convert_count(9)
  end

  test "the starred team starts the run and the cycle wraps around from it" do
    socket = event(socket([@burn]), "run", %{"team_ids" => ["5", "10", "7"], "start_index" => "1", "run_count" => "3"})
    assert {:run_mirror_dungeon, [@saikai, @burn], 3, _} = socket.assigns.pending_action

    teams = @teams ++ [%{id: 7, name: "Bleed"}]
    socket = %{socket([@burn]) | assigns: %{socket([@burn]).assigns | teams: teams}}
    socket = event(socket, "run", %{"team_ids" => ["5", "10", "7"], "start_index" => "2", "run_count" => "3"})
    assert {:run_mirror_dungeon, [@bleed, @burn, @saikai], 3, _} = socket.assigns.pending_action

    socket = event(socket, "run", %{"team_ids" => ["5", "10"], "start_index" => "9", "run_count" => "1"})
    assert {:run_mirror_dungeon, [@burn, @saikai], 1, _} = socket.assigns.pending_action
  end

  test "the star follows its team through drags and removals" do
    socket =
      socket([@burn, @saikai, @burn, @saikai])
      |> event("set_cycle_start", %{"index" => "2"})
      |> event("reorder_teams", %{"ids" => ["c2", "c0", "c1", "c3", "split"]})

    assert socket.assigns.picks == [@burn, @burn, @saikai, @saikai]
    assert socket.assigns.start_index == 0

    socket = socket |> event("reorder_teams", %{"ids" => ["c0", "c0", "c1", "c2", "split"]})
    assert socket.assigns.picks == [@burn, @burn, @saikai, @saikai]

    socket = socket |> event("set_cycle_start", %{"index" => "2"}) |> event("remove_cycle_team", %{"index" => "0"})
    assert socket.assigns.start_index == 1

    socket = socket |> event("remove_cycle_team", %{"index" => "2"}) |> event("remove_cycle_team", %{"index" => "1"})
    assert socket.assigns.picks == [@burn]
    assert socket.assigns.start_index == 0
  end

  test "dragging the split moves teams between the cycle and the reserve, keeps the star and never empties the cycle" do
    socket = socket([@burn, @saikai, @burn]) |> event("set_cycle_start", %{"index" => "2"})

    socket = event(socket, "reorder_teams", %{"ids" => ["c0", "c2", "split", "c1"]})
    assert socket.assigns.picks == [@burn, @burn]
    assert socket.assigns.reserve == [@saikai]
    assert socket.assigns.start_index == 1

    socket = event(socket, "reorder_teams", %{"ids" => ["c0", "c1", "r0", "split"]})
    assert socket.assigns.picks == [@burn, @burn, @saikai]
    assert socket.assigns.reserve == []

    socket = event(socket, "reorder_teams", %{"ids" => ["split", "c0", "c1", "c2"]})
    assert socket.assigns.picks == [@burn, @burn, @saikai]
  end

  test "a single run is one run of that row's team that leaves the cycle alone, dry runs refuse rewards" do
    base = socket([@burn])
    socket = %{base | assigns: %{base.assigns | reserve: [%{@saikai | mode: "extreme"}], run_count: "9"}}

    dry = event(socket, "single_run", %{"list" => "reserve", "index" => "0", "dry" => "true"})
    assert {:run_mirror_dungeon, [%{id: 10, mode: "extreme"}], 1, %{single?: true, rewards: :none}} = dry.assigns.pending_action

    rewards = event(socket, "single_run", %{"list" => "cycle", "index" => "0", "dry" => "false"})
    assert {:run_mirror_dungeon, [%{id: 5}], 1, %{single?: true, rewards: :claim}} = rewards.assigns.pending_action
  end

  test "the weekly bonus bars cycle off, first only, all" do
    socket = socket([@burn])
    assert socket.assigns.weekly_bonuses == "3"
    socket = event(socket, "cycle_weekly_bonuses", %{})
    assert socket.assigns.weekly_bonuses == "0"
    socket = event(socket, "cycle_weekly_bonuses", %{})
    assert socket.assigns.weekly_bonuses == "1"
    socket = event(socket, "cycle_weekly_bonuses", %{})
    assert socket.assigns.weekly_bonuses == "3"

    socket = event(socket, "toggle_weekly_when", %{})
    assert socket.assigns.weekly_when == "always"
  end

  test "saved weekly settings reach the run config and legacy reward values still map" do
    base = %{"team_ids" => ["5"], "run_count" => "1", "rewards" => "claim"}
    assert {:ok, {:run_mirror_dungeon, _, _, %{rewards: :claim, weekly_bonuses: 1, weekly_when: :always}}} =
             RunnerForms.mirror_dungeon_action(Map.merge(base, %{"weekly_bonuses" => "1", "weekly_when" => "always"}), [@burn])

    assert {:ok, {:run_mirror_dungeon, _, _, %{weekly_bonuses: 3, weekly_when: :hard_f1}}} = RunnerForms.mirror_dungeon_action(%{base | "rewards" => "auto"}, [@burn])
    assert {:ok, {:run_mirror_dungeon, _, _, %{weekly_bonuses: 0}}} = RunnerForms.mirror_dungeon_action(base, [@burn])
  end

  test "the cycle can't be edited while a run is active" do
    socket = socket([@burn, @saikai])
    running = %{socket | assigns: %{socket.assigns | phase: :paused}}

    running =
      running
      |> event("set_cycle_start", %{"index" => "1"})
      |> event("reorder_teams", %{"ids" => ["c1", "c0", "split"]})
      |> event("add_team", %{})
      |> event("remove_cycle_team", %{"index" => "0"})
      |> event("update_form", %{"team_ids" => ["10"], "start_index" => "1", "run_count" => "5"})

    assert running.assigns.picks == [@burn, @saikai]
    assert running.assigns.start_index == 0
    assert running.assigns.run_count == "5"
  end

  test "a running mirror dungeon cycle can be reordered and edited, except the star" do
    socket = socket([@burn, @saikai])
    running = %{socket | assigns: %{socket.assigns | phase: :running, run_kind: :mirror_dungeon}}

    running =
      running
      |> event("set_cycle_start", %{"index" => "1"})
      |> event("reorder_teams", %{"ids" => ["c1", "c0", "split"]})

    assert running.assigns.picks == [@saikai, @burn]
    assert running.assigns.start_index == 1

    running = event(running, "add_team", %{})
    assert running.assigns.reserve == [@burn]
  end

  test "a completed run moves the saved star to the next team, wrapping around" do
    event(socket([@burn]), "update_form", %{"team_ids" => ["5", "10", "5"], "start_index" => "1", "run_count" => "3"})

    RunnerForms.advance_mirror_dungeon_start()
    assert %{"start_index" => "2", "run_count" => "3"} = RunnerForms.get("mirror_dungeon")

    RunnerForms.advance_mirror_dungeon_start()
    assert %{"start_index" => "0"} = RunnerForms.get("mirror_dungeon")
  end

  test "restoring a saved form keeps the starter when it's still in range" do
    socket = Live.restore_form(socket([@burn]), %{"team_ids" => ["10", "5"], "start_index" => "1", "run_count" => "4"})
    assert socket.assigns.start_index == 1
    socket = event(socket, "update_form", %{"team_ids" => ["10"], "start_index" => "1", "run_count" => "4"})
    assert socket.assigns.start_index == 0
  end

  test "elapsed keeps ticking from the last snapshot only while running" do
    running = %{elapsed_ms: 61_000, running?: true, received_ms: 1_000}
    assert Live.elapsed_ms(running, 3_000) == 63_000
    assert Live.elapsed_ms(%{running | running?: false}, 3_000) == 61_000
    assert Live.elapsed_ms(nil, 3_000) == nil
  end

  test "format_elapsed shows hours only when needed" do
    assert Live.format_elapsed(65_000) == "01:05"
    assert Live.format_elapsed(3_725_999) == "1:02:05"
  end

  test "the run times sidebar lists each run's floors and the group subtotal" do
    splits = [%{run: 1, floor: 1, start_ms: 0, team: "WildSinking"}, %{run: 1, floor: 2, start_ms: 60_000, team: "WildSinking"}]
    runs = StarlightBot.Navigation.RunSplits.summary(splits, 75_000, [1])
    groups = StarlightBot.Navigation.RunArchive.groups([%{kind: :mirror_dungeon, started_at: DateTime.utc_now(), runs: runs}])
    html = %{groups: groups, live_last?: false} |> Live.run_times() |> Phoenix.HTML.Safe.to_iodata() |> IO.iodata_to_binary()

    assert html =~ "Run 1"
    assert html =~ "WildSinking"
    assert html =~ "failed"
    assert html =~ "Floor 2"
    assert html =~ "00:15"
    assert html =~ "01:15"
    assert html =~ "Mirror dungeon subtotal"
  end

  test "the run times sidebar shows a luxcavation run with exp and thread rows" do
    splits = [%{run: 1, floor: :exp, start_ms: 0}, %{run: 1, floor: :thread, start_ms: 40_000}]
    runs = StarlightBot.Navigation.RunSplits.summary(splits, 70_000)
    groups = StarlightBot.Navigation.RunArchive.groups([%{kind: :luxcavation, started_at: DateTime.utc_now(), runs: runs}])
    html = %{groups: groups, live_last?: false} |> Live.run_times() |> Phoenix.HTML.Safe.to_iodata() |> IO.iodata_to_binary()

    assert html =~ "Luxcavation"
    assert html =~ "EXP"
    assert html =~ "Thread"
    assert html =~ "00:30"
    assert html =~ "01:10"
  end

  @segments [
    %{screen: :battle, task: nil, step: "→ battle_playing", run: 1, floor: 1, start_ms: 0, end_ms: 30_000},
    %{screen: nil, task: nil, step: nil, run: 1, floor: 1, start_ms: 30_000, end_ms: 35_000},
    %{screen: :battle, task: nil, step: "→ battle_turn_or_over", run: 1, floor: 2, start_ms: 35_000, end_ms: 40_000}
  ]

  test "the screen times breakdown ranks screens with their share, visits, and steps" do
    html = render_component(&Live.screen_times/1, segments: @segments)

    assert html =~ "battle"
    assert html =~ "88%"
    assert html =~ "No screen (localizing / unrecognized)"
    assert html =~ "13%"
    assert html =~ "→ battle_playing"
    assert html =~ "(no step recorded)"
    assert html =~ "Floor 2"
  end

  test "the floor filter narrows the breakdown" do
    html = render_component(&Live.screen_times/1, segments: @segments, filter: %{run: nil, floor: 2})

    assert html =~ "→ battle_turn_or_over"
    refute html =~ "→ battle_playing"
    refute html =~ "No screen (localizing / unrecognized)"
  end

  test "the timeline shows each run as a bar of visits with their offsets" do
    html = render_component(&Live.screen_times/1, segments: @segments, view: "timeline")

    assert html =~ "Run 1"
    assert html =~ "3 visits"
    assert html =~ "width: 75.0%"
    assert html =~ "00:35"
  end

  test "an empty session says nothing is recorded" do
    assert render_component(&Live.screen_times/1, segments: []) =~ "No screen time recorded yet"
  end
end
