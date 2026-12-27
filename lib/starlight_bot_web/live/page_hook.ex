defmodule StarlightBotWeb.Live.PageHook do
  import Phoenix.Component, only: [assign: 3, assign_new: 3]
  import Phoenix.LiveView, only: [attach_hook: 4, connected?: 1, put_flash: 3]
  alias StarlightBot.{AppSettings, DbSafety, EnkephalinSchedule, GameWindow, LauncherDeps, LogStore, PlanCounts, Scheduler}
  import StarlightBot.Navigation.DSL, only: [click: 1]
  alias StarlightBot.Automation.{EnkephalinCharger, Engine}
  alias StarlightBot.Scheduler.Overview
  alias StarlightBot.Navigation.Navigator
  alias StarlightBot.Vision.Capture
  alias StarlightBotWeb.Components.{TeamNav, WindowGate}

  @gated_pages [:runner]

  @latest_log_flush_ms 250
  @self_subscribed_views [
    StarlightBotWeb.Live.RunnerLive,
    StarlightBotWeb.Live.BattleInspectorLive,
    StarlightBotWeb.Live.ShopRunnerLive,
    StarlightBotWeb.Live.RewardsLive
  ]

  @scheduler_clock_ms 30_000
  @enkephalin_form_keys ~w(enabled window_start window_end interval_hours close_game_after_charge)

  @pages %{
    StarlightBotWeb.Live.HookEditorLive => :hooks,
    StarlightBotWeb.Live.BattleInspectorLive => :battle,
    StarlightBotWeb.Live.BattleHistoryLive => :battle,
    StarlightBotWeb.Live.DungeonInspectorLive => :dungeon,
    StarlightBotWeb.Live.GiftInspectorLive => :gift_inspector,
    StarlightBotWeb.Live.ThemePackInspectorLive => :theme_packs,
    StarlightBotWeb.Live.EventInspectorLive => :events,
    StarlightBotWeb.Live.TeamEditorLive => :teams,
    StarlightBotWeb.Live.RewardsLive => :rewards,
    StarlightBotWeb.Live.RunnerLive => :runner,
    StarlightBotWeb.Live.ShopRunnerLive => :shop_runner,
    StarlightBotWeb.Live.LogLive => :log,
    StarlightBotWeb.Live.LinuxChecksLive => :linux_checks,
    StarlightBotWeb.Live.DataLive => :data,
    StarlightBotWeb.Live.ScreensLive => :screens,
    StarlightBotWeb.Live.HdScanLive => :hd_scan,
    StarlightBotWeb.Live.TierListLive => :tier_list
  }

  def on_mount(:default, _params, _session, %{parent_pid: parent} = socket) when is_pid(parent), do: {:cont, socket}

  def on_mount(:default, _params, _session, socket) do
    socket =
      socket
      |> assign(:page, Map.get(@pages, socket.view))
      |> assign(:tab, nil)
      |> assign(:game_window_rect, nil)
      |> assign(:game_window_busy, nil)
      |> assign(:db_problems, DbSafety.problems())
      |> assign(:input_error, StarlightBot.Input.Mouse.init_error())
      |> assign(:run_live, false)
      |> assign(:run_paused, false)
      |> assign(:run_phase, :idle)
      |> assign(:run_kind, nil)
      |> assign(:run_timer_key, nil)
      |> assign(:run_timer_ms, 0)
      |> assign(:team_nav, TeamNav.init())
      |> assign(:game_launch_label, nil)
      |> assign(:game_launcher_label, nil)
      |> assign(:game_update_pending, false)
      |> assign(:game_launcher_missing, [])
      |> assign(:latest_log, latest_log())
      |> assign(:settings_open, false)
      |> assign(:scheduler_view, "progress")
      |> assign(:enkephalin_convert_count, AppSettings.enkephalin_convert_count())
      |> assign(:cursor_speed, AppSettings.cursor_speed())
      |> assign(:hesitation_mult, AppSettings.hesitation_mult())
      |> assign_scheduler(Scheduler.get_settings())
      |> assign_enkephalin_schedule(EnkephalinSchedule.get_settings())

    socket = attach_hook(socket, :team_nav_params, :handle_params, &TeamNav.handle_params/3)

    socket =
      if connected?(socket) do
        Scheduler.subscribe()
        PlanCounts.subscribe()
        EnkephalinSchedule.subscribe()
        if socket.view != StarlightBotWeb.Live.LogLive, do: LogStore.subscribe()
        Process.send_after(self(), :scheduler_clock, @scheduler_clock_ms)

        socket
        |> attach_hook(:settings, :handle_event, &handle_settings_event/3)
        |> attach_hook(:scheduler, :handle_info, &handle_scheduler_message/2)
        |> attach_hook(:latest_log, :handle_info, &handle_log_entry/2)
        |> attach_hook(:team_nav_events, :handle_event, &TeamNav.handle_event/3)
        |> attach_hook(:team_nav_info, :handle_info, &TeamNav.handle_info/2)
      else
        socket
      end

    if connected?(socket) and GenServer.whereis(Capture) do
      Capture.subscribe()
      if socket.view not in @self_subscribed_views, do: Navigator.subscribe()

      socket =
        socket
        |> assign(:game_window_rect, Capture.window_rect())
        |> assign(:run_live, Scheduler.busy?())
        |> assign(:run_paused, run_paused?())
        |> assign_run_state()
        |> assign_launch()
        |> attach_hook(:game_window_rect, :handle_info, &handle_window_rect/2)
        |> attach_hook(:game_window_actions, :handle_event, &handle_window_event/3)

      {:cont, socket}
    else
      {:cont, socket}
    end
  end

  defp handle_settings_event("settings_open", params, socket) do
    socket = if params["tab"] == "enkephalin", do: assign(socket, :scheduler_view, "enkephalin"), else: socket
    {:halt, socket |> assign(:settings_open, true)}
  end

  defp handle_settings_event("db_repair", %{"db" => db, "action" => action}, socket) when action in ["restore", "fresh"] do
    problem = Enum.find(DbSafety.problems(), &(&1.name == db))

    result =
      cond do
        is_nil(problem) -> {:error, :unknown}
        action == "fresh" and not problem.can_fresh? -> {:error, :unknown}
        true -> DbSafety.request_repair(db, String.to_existing_atom(action))
      end

    socket =
      case result do
        :ok -> put_flash(socket, :info, "Restart the app to finish repairing #{problem.label |> String.downcase()}")
        {:error, :no_backup} -> put_flash(socket, :error, "There is no backup to restore")
        {:error, _reason} -> put_flash(socket, :error, "Could not schedule the repair")
      end

    {:halt, assign(socket, :db_problems, DbSafety.problems())}
  end

  defp handle_settings_event("cursor_speed_set", %{"cursor_speed" => value}, socket) do
    {:ok, speed} = AppSettings.put_cursor_speed(value)
    {:halt, assign(socket, :cursor_speed, speed)}
  end

  defp handle_settings_event("hesitation_mult_set", %{"hesitation_mult" => value}, socket) do
    {:ok, mult} = AppSettings.put_hesitation_mult(value)
    {:halt, assign(socket, :hesitation_mult, mult)}
  end

  defp handle_settings_event("scheduler_view", %{"view" => view}, socket) when view in ["runners", "enkephalin", "progress"],
    do: {:halt, assign(socket, :scheduler_view, view)}

  defp handle_settings_event("scheduler_toggle", _params, socket) do
    case Scheduler.set_enabled(not socket.assigns.scheduler_settings.enabled) do
      {:ok, settings} -> {:halt, assign_scheduler(socket, settings)}
      {:error, message} -> {:halt, put_flash(socket, :error, "Scheduler not changed: #{message}")}
    end
  end

  defp handle_settings_event("enkephalin_save", %{"enkephalin_convert_count" => count}, socket) do
    case AppSettings.put_enkephalin_convert_count(count) do
      {:ok, count} ->
        EnkephalinSchedule.broadcast({:enkephalin_schedule, EnkephalinSchedule.get_settings()})
        {:halt, assign(socket, :enkephalin_convert_count, count)}

      :error -> {:halt, put_flash(socket, :error, "Conversions must be a number from 0 to #{EnkephalinCharger.max_convert_count()}")}
    end
  end

  defp handle_settings_event("enkephalin_schedule_save", params, socket), do: save_enkephalin_schedule(socket, params)

  defp handle_settings_event("settings_close", _params, socket), do: {:halt, socket |> assign(:settings_open, false) |> assign_launch()}

  defp handle_settings_event("scheduler_hold", %{"for" => option}, socket) when option in ~w(1 2 4 8 day clear) do
    Scheduler.hold(option)
    {:halt, assign_scheduler(socket, Scheduler.get_settings())}
  end

  defp handle_settings_event("enkephalin_toggle", _params, socket) do
    case EnkephalinSchedule.set_enabled(not socket.assigns.enkephalin_schedule.enabled) do
      {:ok, settings} -> {:halt, socket |> assign(:enkephalin_form, enkephalin_form_values(settings)) |> assign_enkephalin_schedule(settings)}
      {:error, message} -> {:halt, put_flash(socket, :error, "Enkephalin scheduler not changed: #{message}")}
    end
  end

  defp handle_settings_event("enkephalin_charge_now", _params, socket) do
    EnkephalinSchedule.Server.charge_now()
    {:halt, socket}
  end

  defp handle_settings_event("scheduler_start_now", _params, socket) do
    Scheduler.Server.start_now()
    {:halt, socket}
  end

  defp handle_settings_event(_event, _params, socket), do: {:cont, socket}

  defp handle_scheduler_message({:scheduler_settings, settings}, socket), do: {:halt, assign_scheduler(socket, settings)}

  defp handle_scheduler_message({:scheduler_state, %{settings: settings}}, socket), do: {:halt, assign_scheduler(socket, settings)}

  defp handle_scheduler_message(:daily_progress, socket), do: {:halt, assign_scheduler(socket, socket.assigns.scheduler_settings)}

  defp handle_scheduler_message({:enkephalin_schedule, settings}, socket), do: {:halt, assign_enkephalin_schedule(socket, settings)}

  defp handle_scheduler_message(:scheduler_clock, socket) do
    Process.send_after(self(), :scheduler_clock, @scheduler_clock_ms)

    {:halt,
     socket
     |> assign_scheduler(socket.assigns.scheduler_settings)
     |> assign_enkephalin_schedule(socket.assigns.enkephalin_schedule)
     |> assign(:game_update_pending, update_pending?(Scheduler.get_settings()))}
  end

  defp handle_scheduler_message(_msg, socket), do: {:cont, socket}

  defp assign_run_state(socket) do
    case GenServer.whereis(Navigator) && Navigator.status() do
      %{phase: phase, run_kind: run_kind} = status -> socket |> assign(:run_phase, phase) |> assign(:run_kind, run_kind) |> assign_run_timer(status)
      _ -> socket
    end
  end

  defp assign_run_timer(socket, %{run_clock: %{elapsed_ms: ms, running?: running?}, run_started_at: %DateTime{} = started_at}) do
    key = {DateTime.to_unix(started_at), running?}

    if socket.assigns.run_timer_key == key do
      socket
    else
      socket |> assign(:run_timer_key, key) |> assign(:run_timer_ms, ms)
    end
  end

  defp assign_run_timer(socket, _state), do: socket |> assign(:run_timer_key, nil) |> assign(:run_timer_ms, 0)

  defp run_paused? do
    GenServer.whereis(Navigator) != nil and Navigator.status().phase == :paused
  end

  defp latest_log, do: Enum.find(LogStore.recent(50), &(&1.kind != :step))

  defp handle_log_entry({:log_entry, entry}, %{view: StarlightBotWeb.Live.LogLive} = socket), do: {:cont, assign(socket, :latest_log, entry)}
  defp handle_log_entry({:log_entry, %{kind: :step}}, socket), do: {:halt, socket}
  defp handle_log_entry({:log_entry, entry}, socket) do
    socket = assign(socket, :pending_log, entry)

    if socket.assigns[:log_flush_scheduled?] do
      {:halt, socket}
    else
      Process.send_after(self(), :flush_latest_log, @latest_log_flush_ms)
      {:halt, assign(socket, :log_flush_scheduled?, true)}
    end
  end

  defp handle_log_entry(:flush_latest_log, socket) do
    {:halt, socket |> assign(:latest_log, socket.assigns.pending_log) |> assign(:log_flush_scheduled?, false)}
  end

  defp handle_log_entry(_msg, socket), do: {:cont, socket}

  defp assign_scheduler(socket, settings) do
    socket
    |> assign(:scheduler_settings, settings)
    |> assign_overview()
  end

  defp assign_overview(socket), do: assign(socket, :scheduler_overview, Overview.build())

  defp save_enkephalin_schedule(socket, params) do
    form = Map.merge(socket.assigns.enkephalin_form, Map.take(params, @enkephalin_form_keys))

    attrs = %{
      enabled: form["enabled"] == "true",
      window_start: String.slice(form["window_start"], 0, 5),
      window_end: String.slice(form["window_end"], 0, 5),
      interval_minutes: parse_int(form["interval_hours"], &(&1 * 60)),
      close_game_after_charge: form["close_game_after_charge"] == "true"
    }

    socket = assign(socket, :enkephalin_form, form)

    case EnkephalinSchedule.save_settings(attrs) do
      {:ok, settings} -> {:halt, socket |> assign_enkephalin_schedule(settings) |> assign(:enkephalin_schedule_error, nil)}
      {:error, message} -> {:halt, assign(socket, :enkephalin_schedule_error, message)}
    end
  end

  defp enkephalin_form_values(settings) do
    %{
      "enabled" => to_string(settings.enabled),
      "window_start" => settings.window_start,
      "window_end" => settings.window_end,
      "interval_hours" => to_string(div(settings.interval_minutes, 60)),
      "close_game_after_charge" => to_string(settings.close_game_after_charge)
    }
  end

  defp parse_int(value, fun) do
    case Integer.parse(to_string(value)) do
      {n, ""} -> fun.(n)
      _ -> nil
    end
  end

  defp assign_enkephalin_schedule(socket, settings) do
    socket
    |> assign(:enkephalin_schedule, settings)
    |> assign_overview()
    |> assign_new(:enkephalin_schedule_error, fn -> nil end)
    |> assign_new(:enkephalin_form, fn -> enkephalin_form_values(settings) end)
  end

  defp handle_window_rect({:window_rect, rect}, socket),
    do: {:halt, assign(socket, :game_window_rect, rect)}

  defp handle_window_rect({:nav_state, state}, socket),
    do: {:cont, socket |> assign(:run_live, EnkephalinSchedule.charging?() or state.phase != :idle or state.run_kind != nil) |> assign(:run_paused, state.phase == :paused) |> assign(:run_phase, state.phase) |> assign(:run_kind, state.run_kind) |> assign_run_timer(state)}

  defp handle_window_rect({:game_window_result, kind, msg}, socket),
    do: {:halt, socket |> assign(:game_window_busy, nil) |> put_flash(kind, msg)}

  defp handle_window_rect(_msg, socket), do: {:cont, socket}

  defp handle_window_event(event, _params, %{assigns: %{game_window_busy: busy}} = socket)
       when busy != nil and event in ["game_window_resize", "game_window_launch", "game_window_close", "run"],
       do: {:halt, socket}

  defp handle_window_event("run_cancel", _params, socket) do
    Navigator.cancel()
    {:halt, socket}
  end

  defp handle_window_event("game_window_resize", _params, socket) do
    run_window_action(socket, "resizing to 1920x1080", fn ->
      case GameWindow.fix_aspect() do
        {:ok, %{before: {_, _, bw, bh}}} ->
          {:info, "Resized Limbus from #{bw}x#{bh} to 1920x1080"}

        {:error, :resize_in_progress} ->
          {:error, "A resize is already running"}

        {:error, {:resize_ignored, %{after: {_, _, aw, ah}, buses: buses}}} ->
          {:error, "#{GameWindow.resize_via_label(buses)} ran the resize but the window stayed #{aw}x#{ah}"}

        {:error, reason} ->
          {:error, "Resize failed: #{inspect(reason)}"}
      end
    end)
  end

  defp handle_window_event("game_window_poke", _params, socket) do
    Task.Supervisor.start_child(StarlightBot.TaskSupervisor, fn ->
      Engine.act([click(:safe_corner)])
    end)

    {:halt, socket}
  end

  defp handle_window_event("game_window_launch", _params, %{assigns: %{game_update_pending: true}} = socket),
    do: {:halt, put_flash(socket, :error, "A Limbus update is pending, let Steam finish it first")}

  defp handle_window_event("game_window_launch", _params, socket) do
    run_window_action(socket, "launching", launch_action(Scheduler.get_settings()))
  end

  defp handle_window_event("game_window_close", _params, %{assigns: %{run_live: true}} = socket),
    do: {:halt, put_flash(socket, :error, "A run is live, stop it before closing Limbus")}

  defp handle_window_event("game_window_close", _params, socket) do
    run_window_action(socket, "closing", fn ->
      case GameWindow.close() do
        :ok -> {:info, "Asked Limbus to close"}
        {:error, :not_running} -> {:error, "Limbus is not running"}
      end
    end)
  end

  defp handle_window_event("run", _params, %{assigns: %{page: page}} = socket) when page in @gated_pages do
    case WindowGate.gate(socket.assigns) do
      :ready -> {:cont, socket}
      :update -> {:halt, put_flash(socket, :error, "A Limbus update is pending, let Steam finish it first")}
      _ -> {:halt, socket}
    end
  end

  defp handle_window_event(_event, _params, socket), do: {:cont, socket}

  defp launch_action(settings) do
    fn ->
      with :ok <- GameWindow.launch(settings),
           {:ok, {_, _, w, h} = rect} <- GameWindow.await_settled_window(settings.launch_timeout_s * 1000) do
        cond do
          not GameWindow.aspect_ok?(rect) ->
            {:info, "Limbus opened at #{w}x#{h}, resize it to 16:9 to start the run"}

          true ->
            {:info, "Limbus window appeared (#{w}x#{h})"}
        end
      else
        {:error, :already_running} -> {:error, "Limbus is already running, close it before launching a new copy"}
        {:error, reason} -> {:error, "Launching Limbus failed: #{StarlightBot.SteamLaunch.describe(reason)}"}
      end
    end
  end

  defp run_window_action(socket, label, fun) do
    lv = self()
    Task.Supervisor.start_child(StarlightBot.TaskSupervisor, fn ->
      {kind, msg} = fun.()
      send(lv, {:game_window_result, kind, msg})
    end)

    {:halt, assign(socket, :game_window_busy, label)}
  end

  defp assign_launch(socket) do
    settings = Scheduler.get_settings()
    launcher = AppSettings.launcher()

    socket
    |> assign(:game_launch_label, launch_label(settings))
    |> assign(:game_launcher_label, LauncherDeps.label(launcher))
    |> assign(:game_launcher_missing, LauncherDeps.missing(launcher, settings.launch_mode))
    |> assign(:game_update_pending, update_pending?(settings))
  end

  defp update_pending?(%{launch_mode: "steam", steam_app_id: id}), do: StarlightBot.SteamLaunch.update_pending?(id)
  defp update_pending?(_settings), do: false

  defp launch_label(%{launch_mode: "steam", steam_app_id: id}), do: "Steam app #{id}"
  defp launch_label(%{launch_mode: "exe", exe_path: path}), do: path
  defp launch_label(_settings), do: nil
end
