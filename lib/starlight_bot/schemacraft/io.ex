defmodule StarlightBot.Schemacraft.IO do
  alias StarlightBot.Automation.Engine
  alias StarlightBot.Ctx
  alias StarlightBot.Input.Mouse
  alias StarlightBot.Navigation.{DSL, Runner}
  alias StarlightBot.Schemacraft.Screens
  alias StarlightBot.SinnerProfiles
  alias StarlightBot.Vision.{Capture, HdProfileScan, HookRegistry, Matcher}

  @pause_poll_ms 300
  @screen_poll_ms 250
  @confirm_clicks 3
  @ready_wait_ms 1_500
  @gone_wait_ms 6_000
  @find_tries 3
  @find_settle_ms 1_200
  @drag_release_hold_ms 500
  @drag_duration_ms 400

  def frame do
    case Capture.grab_frame() do
      {:ok, frame} -> frame
      {:error, _} -> nil
    end
  end

  def visible?(hook), do: Engine.check(hook)

  def visible_in?(nil, _hook), do: false
  def visible_in?(frame, hook), do: Runner.hook_matches?(frame, hook)

  def hook_exists?(hook), do: match?({:ok, _}, HookRegistry.find(hook))

  def rects(nil, _hook), do: []
  def rects(frame, hook), do: if(hook_exists?(hook), do: Matcher.find_all(frame, hook), else: [])

  def rects_batch(nil, hooks), do: Map.new(hooks, &{&1, []})
  def rects_batch(frame, hooks), do: Map.merge(Map.new(hooks, &{&1, []}), Matcher.find_all_batch(frame, hooks))

  def rect(nil, _hook), do: nil

  def rect(frame, hook) do
    case hook_exists?(hook) && Matcher.find(frame, hook) do
      {:ok, rect} -> rect
      _ -> nil
    end
  end

  def region(hook) do
    case HookRegistry.find(hook) do
      {:ok, %{region: {_, _, _, _} = region}} -> region
      _ -> nil
    end
  end

  def center({x, y, w, h}), do: {x + w / 2, y + h / 2}

  def inside?({px, py}, {x, y, w, h}), do: px >= x and px <= x + w and py >= y and py <= y + h

  def wait(hook, ms), do: Engine.check_within(hook, ms)

  def wait_gone(hook, ms), do: Engine.check_within({:not, hook}, ms)

  def wait_screen_change(screens, from, ms),
    do: poll_screen_change(screens, from, System.monotonic_time(:millisecond) + ms)

  defp poll_screen_change(screens, from, deadline) do
    case Runner.check_screens(screens) do
      {:ok, screen} when screen != from ->
        {:ok, screen}

      _ ->
        if System.monotonic_time(:millisecond) >= deadline do
          :timeout
        else
          Process.sleep(@screen_poll_ms)
          poll_screen_change(screens, from, deadline)
        end
    end
  end

  def leave_screen(ctx, from, ms, label, timeout_error \\ nil) do
    case wait_screen_change(Screens.__nav_screens__(), from, ms) do
      {:ok, screen} ->
        Ctx.log(ctx, :info, "#{label}: now on #{screen}", tag: :decision)

      :timeout when timeout_error == nil ->
        Ctx.log(ctx, :info, "#{label}: still on #{from} after #{div(ms, 1000)}s", tag: :decision)

      :timeout ->
        {:error, timeout_error}
    end
  end

  def find_settled(fun) do
    sleep(@find_settle_ms)
    find_retrying(fun, @find_tries)
  end

  defp find_retrying(fun, tries) do
    {_frame, found} = result = fun.()

    if found == [] and tries > 1 do
      sleep(@find_settle_ms)
      find_retrying(fun, tries - 1)
    else
      result
    end
  end

  def sleep(ms), do: Process.sleep(ms)

  def click(ctx, hook, opts \\ []) do
    hold_while_paused(ctx)

    case Engine.act([DSL.click(hook, opts)], ctx) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  def premove(ctx, hook, opts) do
    hold_while_paused(ctx)

    case Engine.act([DSL.premove(hook, opts)], ctx) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  def move_point(ctx, point) do
    hold_while_paused(ctx)

    with {:ok, {sx, sy}} <- Runner.to_screen_point(point) do
      Mouse.move_to(sx, sy)
      :ok
    end
  end

  def drag_points(ctx, from, to) do
    hold_while_paused(ctx)

    with {:ok, start} <- Runner.to_screen_point(from),
         {:ok, stop} <- Runner.to_screen_point(to) do
      Mouse.drag(start, stop, duration_ms: @drag_duration_ms, release_settle_ms: @drag_release_hold_ms, release_jitter_px: 0)
      :ok
    end
  end

  def move(ctx, hook) do
    hold_while_paused(ctx)

    case Engine.act([DSL.move_to(hook)], ctx) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  def click_rect(ctx, {x, y, w, h}), do: click_point(ctx, {x + w * (0.3 + :rand.uniform() * 0.4), y + h * (0.3 + :rand.uniform() * 0.4)})

  def click_point(ctx, point) do
    hold_while_paused(ctx)

    with {:ok, {sx, sy}} <- Runner.to_screen_point(point) do
      Mouse.click(sx, sy)
      :ok
    end
  end

  def act(ctx, steps) do
    hold_while_paused(ctx)

    case Engine.act(steps, ctx) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  def holding_click(fun) do
    Mouse.mouse_down()

    try do
      fun.()
    after
      Mouse.mouse_up()
    end
  end

  def hold_while_paused(ctx) do
    if Ctx.pause_requested?(ctx) do
      Ctx.log(ctx, :info, "paused, waiting for resume")
      Mouse.halt_wander()
      Ctx.pause(ctx)
      wait_for_resume(ctx)
    end

    :ok
  end

  defp wait_for_resume(ctx) do
    if Ctx.pause_requested?(ctx) do
      Process.sleep(@pause_poll_ms)
      wait_for_resume(ctx)
    else
      Ctx.log(ctx, :ok, "resumed")
    end
  end

  def pause_for_user(%Ctx{pause_flag: nil}, _reason), do: :ok

  def pause_for_user(ctx, reason) do
    Ctx.log(ctx, :error, "PAUSED ON FAILURE: #{reason}")
    :atomics.put(ctx.pause_flag, 1, 1)
    hold_while_paused(ctx)
  end

  def click_until_gone(ctx, hook, opts \\ []) do
    tries = Keyword.get(opts, :tries, 8)
    every = Keyword.get(opts, :every, 700)
    do_click_until_gone(ctx, hook, tries, every)
  end

  defp do_click_until_gone(_ctx, hook, 0, _every), do: {:error, {:still_there, hook}}

  defp do_click_until_gone(ctx, hook, tries, every) do
    if visible?(hook) do
      click(ctx, hook)
      if wait_gone(hook, every), do: :ok, else: do_click_until_gone(ctx, hook, tries - 1, every)
    else
      :ok
    end
  end

  def confirm_loop(ctx, label, spec, picks) do
    with {:ok, _used} <- confirm_pick(ctx, label, spec, picks), do: :ok
  end

  def confirm_pick(ctx, label, spec, picks) do
    safe = Keyword.get(spec, :safe_area)
    ready = Keyword.fetch!(spec, :ready)
    confirm = Keyword.fetch!(spec, :confirm)
    do_confirm_loop(ctx, label, safe, ready, confirm, picks, 1, Keyword.get(spec, :settle))
  end

  defp do_confirm_loop(ctx, label, safe, ready, confirm, picks, round, settle) do
    if settle, do: settle.()
    if safe, do: move(ctx, safe)

    cond do
      wait(ready, @ready_wait_ms) ->
        Ctx.log(ctx, :info, "#{label}: confirm ready (round #{round}), confirming")
        with :ok <- press_confirm(ctx, label, ready, confirm, @confirm_clicks), do: {:ok, round - 1}

      picks == [] ->
        {:error, {:confirm_never_ready, label}}

      true ->
        [pick | rest] = picks
        Ctx.log(ctx, :info, "#{label}: confirm not ready (round #{round}), selecting another option (#{length(rest)} fallback(s) left)")
        pick.()
        do_confirm_loop(ctx, label, safe, ready, confirm, rest, round + 1, settle)
    end
  end

  defp press_confirm(_ctx, label, _ready, _confirm, 0), do: {:error, {:confirm_did_not_register, label}}

  defp press_confirm(ctx, label, ready, confirm, clicks_left) do
    click(ctx, confirm)

    if wait_gone(ready, @gone_wait_ms) do
      :ok
    else
      Ctx.log(ctx, :info, "#{label}: confirm still showing ready, clicking again")
      press_confirm(ctx, label, ready, confirm, clicks_left - 1)
    end
  end

  def scan_profiles(nil, _region, _opts), do: []

  def scan_profiles(frame, region, opts) do
    scale = Keyword.get(opts, :scale, 100)
    mask = {Keyword.get(opts, :mask_top, 0), Keyword.get(opts, :mask_bottom, 0)}
    min = Keyword.get(opts, :min_confidence)

    frame.mat
    |> HdProfileScan.scan(region, SinnerProfiles.list(), scale: scale, mask_rows: mask)
    |> Enum.filter(fn result -> result.score >= (min || result.confidence) end)
  end
end
