defmodule StarlightBot.EnkephalinSchedule.Server do
  use GenServer
  alias StarlightBot.{AppSettings, DailyProgress, EnkephalinSchedule, GameWindow, LogStore, Scheduler}
  alias StarlightBot.Automation.Engine
  alias StarlightBot.Navigation.Navigator

  @tick_ms 30_000
  @attempt_backoff_ms 10 * 60_000
  @ready_poll_ms 5_000
  @charge_start_confirm_ms 5_000
  @charge_poll_ms 50
  @forced_window_s 2 * 3600
  @focus_delay_ms 2_000

  defstruct next_attempt_at: nil, task: nil, close_after: false

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def charge_now, do: GenServer.cast(__MODULE__, :charge_now)

  @impl true
  def init(_opts) do
    send(self(), :tick)
    {:ok, %__MODULE__{}}
  end

  @impl true
  def handle_cast(:charge_now, state), do: {:noreply, charge_now_run(state)}

  @impl true
  def handle_info(:tick, state) do
    Process.send_after(self(), :tick, @tick_ms)
    revoke_if_closed()
    {:noreply, state |> maybe_charge() |> maybe_close()}
  end

  def handle_info({ref, result}, %{task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    EnkephalinSchedule.set_charging(false)
    log_result(result)
    close_after = match?({:started, _}, result) and EnkephalinSchedule.owned?()
    log_close_plan(result, close_after)
    {:noreply, %{state | task: nil, close_after: close_after}}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{task: %Task{ref: ref}} = state) do
    EnkephalinSchedule.set_charging(false)
    LogStore.append(:error, "enkephalin scheduler: crashed: #{inspect(reason)}")
    {:noreply, %{state | task: nil, close_after: false}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp maybe_charge(%{task: %Task{}} = state), do: state

  defp maybe_charge(state) do
    now = Scheduler.local_now()
    settings = EnkephalinSchedule.get_settings()

    with true <- settings.enabled,
         true <- EnkephalinSchedule.due?(now, settings),
         nil <- Scheduler.blocked(),
         false <- backing_off?(state),
         true <- runners_idle?(),
         {:ok, end_at} <- window_end(now, settings),
         true <- window_ready?(settings) do
      LogStore.append(:info, "enkephalin scheduler: starting a charge")
      EnkephalinSchedule.set_charging(true)
      task = Task.Supervisor.async_nolink(StarlightBot.TaskSupervisor, fn -> charge(settings, end_at) end)
      %{state | task: task, next_attempt_at: System.monotonic_time(:millisecond) + @attempt_backoff_ms}
    else
      _ -> state
    end
  end

  defp charge_now_run(%{task: %Task{}} = state), do: state

  defp charge_now_run(state) do
    settings = EnkephalinSchedule.get_settings()

    cond do
      not runners_idle?() ->
        LogStore.append(:info, "enkephalin scheduler: charge now ignored, a run is already in progress")
        state

      not window_ready?(settings) ->
        LogStore.append(:error, "enkephalin scheduler: charge now ignored, Limbus isn't open and launching is off")
        state

      true ->
        LogStore.append(:info, "enkephalin scheduler: starting a charge now")
        end_at = NaiveDateTime.add(Scheduler.local_now(), @forced_window_s)
        EnkephalinSchedule.set_charging(true)

        task =
          Task.Supervisor.async_nolink(StarlightBot.TaskSupervisor, fn ->
            Process.sleep(@focus_delay_ms)
            charge(settings, end_at)
          end)

        %{state | task: task}
    end
  end

  defp window_end(now, settings) do
    case EnkephalinSchedule.window_end(now, settings) do
      nil -> :error
      end_at -> {:ok, end_at}
    end
  end

  defp window_ready?(settings), do: match?({:ok, _}, GameWindow.rect()) or settings.launch_mode != "none"

  defp charge(settings, end_at) do
    with {:ok, rect, launched?} <- ensure_window(settings, end_at),
         :ok <- claim_launch(launched?),
         :ok <- ensure_aspect(rect),
         :ok <- await_game_ready(end_at),
         :ok <- start_charge() do
      {:started, launched?}
    end
  end

  defp claim_launch(true), do: EnkephalinSchedule.own_launch()
  defp claim_launch(false), do: :ok

  defp revoke_if_closed do
    if EnkephalinSchedule.owned?() and match?({:error, _}, GameWindow.rect()), do: EnkephalinSchedule.revoke(:closed)
  end

  defp ensure_window(settings, end_at) do
    case GameWindow.rect() do
      {:ok, rect} ->
        {:ok, rect, false}

      {:error, _} ->
        LogStore.append(:info, "enkephalin scheduler: Limbus isn't open, launching it (#{launch_label(settings)})")
        timeout_ms = min(settings.launch_timeout_s * 1000, max(ms_until(end_at), 0))

        with :ok <- GameWindow.launch(settings),
             {:ok, rect} <- GameWindow.await_window(timeout_ms) do
          {:ok, rect, true}
        else
          {:error, reason} -> {:error, "launching Limbus failed: #{inspect(reason)}"}
        end
    end
  end

  defp ensure_aspect(rect) do
    if GameWindow.aspect_ok?(rect) do
      :ok
    else
      case GameWindow.fix_aspect() do
        {:ok, _} -> :ok
        {:error, reason} -> {:error, "couldn't fix the aspect ratio: #{inspect(reason)}"}
      end
    end
  end

  defp await_game_ready(end_at) do
    case Engine.localize() do
      {:ok, _screen} ->
        :ok

      :unknown ->
        if ms_until(end_at) > @ready_poll_ms do
          Process.sleep(@ready_poll_ms)
          await_game_ready(end_at)
        else
          {:error, "the game never reached a recognized screen before the window ended"}
        end
    end
  end

  defp start_charge do
    Navigator.charge_enkephalin(AppSettings.enkephalin_convert_count())
    await_charge_started(@charge_start_confirm_ms)
  end

  defp await_charge_started(remaining_ms) when remaining_ms <= 0 do
    {:error, "the navigator didn't start the charge, check the runner log"}
  end

  defp await_charge_started(remaining_ms) do
    case Navigator.status() do
      %{run_kind: kind} when kind != nil ->
        :ok

      _ ->
        Process.sleep(@charge_poll_ms)
        await_charge_started(remaining_ms - @charge_poll_ms)
    end
  end

  defp log_result({:started, _launched?}), do: :ok
  defp log_result({:error, text}), do: LogStore.append(:error, "enkephalin scheduler: #{text}")

  defp maybe_close(%{close_after: true, task: nil} = state) do
    if runners_idle?() do
      state = %{state | close_after: false}

      if close_wanted?(state) do
        close_game()
      else
        LogStore.append(:info, "enkephalin scheduler: not closing Limbus, #{skip_reason()}")
      end

      if clean_charge?(), do: EnkephalinSchedule.release()
      state
    else
      state
    end
  end

  defp maybe_close(state), do: state

  defp log_close_plan({:started, launched?}, close_after) do
    LogStore.append(
      :info,
      "enkephalin scheduler: charge started, launched=#{launched?} ownership=#{inspect(EnkephalinSchedule.ownership())} will check closing=#{close_after}"
    )
  end

  defp log_close_plan(_result, _close_after), do: :ok

  defp skip_reason do
    charge_settings = EnkephalinSchedule.get_settings()
    scheduler_settings = Scheduler.get_settings()
    remaining = DailyProgress.remaining(scheduler_settings)

    "owned=#{EnkephalinSchedule.owned?()} ownership=#{inspect(EnkephalinSchedule.ownership())} " <>
      "close_setting=#{charge_settings.close_game_after_charge} last_run=#{inspect(Navigator.status().last_run)} " <>
      "scheduler_enabled=#{scheduler_settings.enabled} remaining=#{inspect(remaining)}"
  end

  defp clean_charge?, do: match?(%{kind: :enkephalin, ok?: true}, Navigator.status().last_run)

  defp close_wanted?(_state) do
    EnkephalinSchedule.owned?() and close_conditions_met?()
  end

  defp close_conditions_met? do
    settings = Scheduler.get_settings()
    due? = match?({:due, _date, _end_at}, Scheduler.due(Scheduler.local_now(), settings))
    EnkephalinSchedule.close_after_charge?(EnkephalinSchedule.get_settings(), %{settings | enabled: settings.enabled and due?}, DailyProgress.remaining(settings), Navigator.status().last_run)
  end

  defp close_game do
    case GameWindow.close() do
      :ok ->
        EnkephalinSchedule.release()
        LogStore.append(:ok, "enkephalin scheduler: charged without interruption, closed Limbus")
      {:error, reason} -> LogStore.append(:error, "enkephalin scheduler: charged, but closing Limbus failed: #{inspect(reason)}")
    end
  end

  defp backing_off?(%{next_attempt_at: nil}), do: false
  defp backing_off?(%{next_attempt_at: at}), do: System.monotonic_time(:millisecond) < at

  defp runners_idle?, do: navigator_idle?() and scheduler_idle?()

  defp navigator_idle? do
    case Navigator.status() do
      %{phase: :idle, run_kind: nil} -> true
      _ -> false
    end
  end

  defp scheduler_idle? do
    case GenServer.whereis(Scheduler.Server) do
      nil -> true
      _pid -> Scheduler.Server.status().activity == nil
    end
  end

  defp ms_until(end_at), do: NaiveDateTime.diff(end_at, Scheduler.local_now(), :millisecond)

  defp launch_label(%{launch_mode: "steam", steam_app_id: id}), do: "steam app #{id}"
  defp launch_label(%{launch_mode: "exe", exe_path: path}), do: path
end
