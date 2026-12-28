defmodule StarlightBot.Vision.HdProfileScan do
  alias StarlightBot.Vision.{Frame, HookRegistry}

  @frame_w 1920
  @frame_h 1080
  @color_bgr2gray 6
  @tm_ccoeff_normed 5
  @inter_nearest 0
  @inter_cubic 2
  @inter_area 3
  @coarse_factor 3
  @min_coarse_template 12
  @refine_pad @coarse_factor + 2

  def clamp({x, y, w, h}) do
    x = x |> max(0) |> min(@frame_w - 1)
    y = y |> max(0) |> min(@frame_h - 1)
    {x, y, min(w, @frame_w - x), min(h, @frame_h - y)}
  end

  def entries(profiles) do
    profiles
    |> Enum.flat_map(fn profile ->
      [{:uptie, profile.hd_locator_hook}, {:base, profile.hd_base_locator_hook}]
      |> Enum.filter(fn {_kind, hook} -> is_binary(hook) and hook != "" end)
      |> Enum.map(fn {kind, hook} -> %{profile: profile, kind: kind, hook: hook} end)
    end)
    |> Enum.uniq_by(& &1.hook)
  end

  def scan(mat, region, profiles, opts \\ []) do
    entries = entries(profiles)
    results = :ets.new(:hd_scan_results, [:public])

    try do
      run(mat, region, entries, fn
        {:scored, _entry, nil} -> :ok
        {:scored, entry, result} -> :ets.insert(results, {entry.hook, result})
        _ -> :ok
      end, opts)

      results |> :ets.tab2list() |> Enum.map(&elem(&1, 1)) |> Enum.sort_by(& &1.score, :desc)
    after
      :ets.delete(results)
    end
  end

  def run(mat, region, entries, notify, opts \\ []) do
    scale = Keyword.get(opts, :scale, 100)
    mask_rows = Keyword.get(opts, :mask_rows, {0, 0})
    {rx, ry, rw, rh} = region = clamp(region)
    gray = mat |> Frame.crop(region) |> Evision.cvtColor(@color_bgr2gray)
    coarse = Evision.resize(gray, {max(1, round(rw / @coarse_factor)), max(1, round(rh / @coarse_factor))}, interpolation: @inter_area)
    mats = %{full: gray, coarse: coarse}
    started_at = System.monotonic_time(:millisecond)

    entries
    |> Task.async_stream(
      fn entry ->
        notify.({:started, entry})
        notify.({:scored, entry, score(entry, mats, {rx, ry}, {rw, rh}, scale, mask_rows)})
      end,
      max_concurrency: System.schedulers_online(),
      timeout: :infinity
    )
    |> Stream.run()

    notify.({:done, System.monotonic_time(:millisecond) - started_at})
  end

  def run_batched(mat, region, entries, notify, opts \\ []) do
    collector = self()
    interval = Keyword.get(opts, :interval_ms, 100)
    spawn_link(fn -> run(mat, region, entries, &send(collector, {:event, &1}), opts) end)
    collect(notify, interval, [], System.monotonic_time(:millisecond))
  end

  defp collect(notify, interval, pending, last_flush) do
    receive do
      {:event, {:done, _batch_ms} = event} ->
        notify.(Enum.reverse([event | pending]))

      {:event, event} ->
        now = System.monotonic_time(:millisecond)

        if now - last_flush >= interval do
          notify.(Enum.reverse([event | pending]))
          collect(notify, interval, [], now)
        else
          collect(notify, interval, [event | pending], last_flush)
        end
    after
      interval ->
        if pending != [], do: notify.(Enum.reverse(pending))
        collect(notify, interval, [], System.monotonic_time(:millisecond))
    end
  end

  def visible(results, nil), do: Enum.filter(results, &(&1.score >= &1.confidence))
  def visible(results, threshold), do: Enum.filter(results, &(&1.score >= threshold))

  defp score(%{hook: hook_name} = entry, mats, {ox, oy}, {rw, rh}, scale, mask_rows) do
    with atom when is_atom(atom) <- String.to_existing_atom(hook_name),
         {:ok, %{method: :gray, gray_mat: base} = hook} when not is_nil(base) <- HookRegistry.find(atom),
         full = resize(base, scale, nil),
         {th, tw} = size(full),
         true <- tw <= rw and th <= rh,
         {top_rows, keep_rows} = row_bounds(th, mask_rows),
         whole? = keep_rows == th,
         tmpl = crop_rows(full, top_rows, keep_rows, whole?),
         mask = crop_rows(hook.mask_mat && resize(hook.mask_mat, scale, @inter_nearest), top_rows, keep_rows, whole?),
         {score, {x, y}} when is_number(score) <- best_match(mats, tmpl, mask) do
      Map.merge(entry, %{score: score, confidence: hook.confidence, rect: {x + ox, y + oy - top_rows, tw, th}})
    else
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp row_bounds(th, {top, bottom}) do
    top_rows = round(th * top / 100)
    {top_rows, max(1, th - top_rows - round(th * bottom / 100))}
  end

  defp crop_rows(mat, _top_rows, _keep_rows, true), do: mat
  defp crop_rows(nil, _top_rows, _keep_rows, _whole?), do: nil

  defp crop_rows(mat, top_rows, keep_rows, false) do
    {_h, w} = size(mat)
    Evision.Mat.roi(mat, {0, top_rows, w, keep_rows})
  end

  defp resize(mat, 100, _interpolation), do: mat

  defp resize(mat, scale, interpolation) do
    {h, w} = size(mat)
    target = {max(1, round(w * scale / 100)), max(1, round(h * scale / 100))}
    Evision.resize(mat, target, interpolation: interpolation || if(scale > 100, do: @inter_cubic, else: @inter_area))
  end

  defp best_match(%{full: gray}, tmpl, mask) when not is_nil(mask), do: best_full(gray, tmpl, mask)

  defp best_match(%{full: gray, coarse: coarse}, tmpl, nil) do
    {th, tw} = size(tmpl)
    small = Evision.resize(tmpl, {max(1, round(tw / @coarse_factor)), max(1, round(th / @coarse_factor))}, interpolation: @inter_area)
    {sh, sw} = size(small)
    {ch, cw} = size(coarse)

    if min(sw, sh) < @min_coarse_template or sw > cw or sh > ch do
      best_full(gray, tmpl, nil)
    else
      {_coarse_score, {cx, cy}} = best_full(coarse, small, nil)
      refine(gray, tmpl, {cx * @coarse_factor, cy * @coarse_factor})
    end
  end

  defp refine(gray, tmpl, {x, y}) do
    {gh, gw} = size(gray)
    {th, tw} = size(tmpl)
    x0 = max(0, x - @refine_pad)
    y0 = max(0, y - @refine_pad)
    w = min(gw - x0, tw + 2 * @refine_pad)
    h = min(gh - y0, th + 2 * @refine_pad)

    if w < tw or h < th do
      best_full(gray, tmpl, nil)
    else
      window = Evision.getRectSubPix(gray, {w, h}, {x0 + (w - 1) / 2, y0 + (h - 1) / 2})
      {score, {lx, ly}} = best_full(window, tmpl, nil)
      {score, {x0 + lx, y0 + ly}}
    end
  end

  defp best_full(gray, tmpl, nil), do: gray |> Evision.matchTemplate(tmpl, @tm_ccoeff_normed) |> max_loc()
  defp best_full(gray, tmpl, mask), do: gray |> Evision.matchTemplate(tmpl, @tm_ccoeff_normed, mask: mask) |> max_loc()

  defp max_loc(result) do
    {_min, max, _min_loc, max_loc} = Evision.minMaxLoc(result)
    {max, max_loc}
  end

  defp size(mat) do
    shape = Evision.Mat.shape(mat)
    {elem(shape, 0), elem(shape, 1)}
  end
end
