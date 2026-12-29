defmodule StarlightBotWeb.Live.HdScanLive do
  use StarlightBotWeb, :live_view

  alias StarlightBot.{Data, SinnerProfiles}
  alias StarlightBot.Vision.{Capture, HdProfileScan}

  @tmp_jpeg "/tmp/_starlight_hd_scan.jpg"
  @table_limit 40
  @colors %{uptie: "#4ade80", base: "#60a5fa"}

  @impl true
  def mount(params, _session, socket) do
    if Data.authoring?() do
      entries = HdProfileScan.entries(SinnerProfiles.list())

      {:ok,
       socket
       |> assign(:status, :idle)
       |> assign(:mat, nil)
       |> assign(:region, nil)
       |> assign(:entries, entries)
       |> assign(:scored, %{})
       |> assign(:threshold, nil)
       |> assign(:scale, parse_scale(Map.get(params, "scale", 100)))
       |> assign(:mask_top, parse_mask(Map.get(params, "mask_top", 0)))
       |> assign(:mask_bottom, parse_mask(Map.get(params, "mask_bottom", 0)))
       |> assign(:only_matches, false)
       |> assign(:sort_by_score, false)
       |> assign(:scan, nil)
       |> assign(:elapsed_ms, nil)
    |> assign(:batch_ms, nil)
       |> assign(:progress, {0, length(entries)})
       |> assign(:results, [])
       |> stream_configure(:hooks, dom_id: &"hd-#{&1.hook}")
       |> reset_rows()}
    else
      {:ok, push_navigate(socket, to: ~p"/")}
    end
  end

  @impl true
  def terminate(_reason, socket), do: cancel_scan(socket)

  @impl true
  def handle_event("take_screenshot", _, socket) do
    with {:ok, frame} <- Capture.grab_frame(),
         {:ok, jpeg} <- encode_jpeg(frame.mat) do
      socket = cancel_scan(socket)

      {:noreply,
       socket
       |> assign(:status, :done)
       |> assign(:mat, frame.mat)
       |> assign(:region, nil)
       |> assign(:elapsed_ms, nil)
    |> assign(:batch_ms, nil)
       |> assign(:scored, %{})
       |> assign(:progress, {0, length(socket.assigns.entries)})
       |> assign(:results, [])
       |> reset_rows()
       |> push_event("load_hd_scan_frame", %{data: Base.encode64(jpeg)})}
    else
      {:error, :no_window} ->
        {:noreply, put_flash(socket, :error, "Game window not found. Start Limbus Company first.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Screenshot failed: #{inspect(reason)}")}
    end
  end

  def handle_event("use_default_region", _, %{assigns: %{mat: mat}} = socket) when not is_nil(mat) do
    {x, y, w, h} = SinnerProfiles.hd_scan_region()
    {:noreply, socket |> push_event("set_hd_scan_region", %{x: x, y: y, w: w, h: h}) |> start_scan({x, y, w, h})}
  end

  def handle_event("use_default_region", _, socket), do: {:noreply, socket}

  def handle_event("region_selected", %{"x" => x, "y" => y, "w" => w, "h" => h}, %{assigns: %{mat: mat}} = socket)
      when not is_nil(mat) do
    {:noreply, start_scan(socket, {x, y, w, h})}
  end

  def handle_event("region_selected", _, socket), do: {:noreply, socket}

  def handle_event("set_threshold", %{"threshold" => value}, socket) do
    {:noreply, socket |> assign(:threshold, parse_threshold(value)) |> refilter()}
  end

  def handle_event("set_scale", %{"scale" => value}, socket) do
    socket = assign(socket, :scale, parse_scale(value))

    case socket.assigns do
      %{region: region, mat: mat} when not is_nil(region) and not is_nil(mat) -> {:noreply, start_scan(socket, region)}
      _ -> {:noreply, socket}
    end
  end

  def handle_event("set_mask", %{"mask_top" => top, "mask_bottom" => bottom}, socket) do
    {top, bottom} = clamp_mask(parse_mask(top), parse_mask(bottom))
    socket = socket |> assign(:mask_top, top) |> assign(:mask_bottom, bottom)

    case socket.assigns do
      %{region: region, mat: mat} when not is_nil(region) and not is_nil(mat) -> {:noreply, start_scan(socket, region)}
      _ -> {:noreply, socket}
    end
  end

  def handle_event("toggle_only_matches", _, socket) do
    {:noreply, socket |> assign(:only_matches, !socket.assigns.only_matches) |> reset_rows()}
  end

  def handle_event("toggle_sort_by_score", _, socket) do
    {:noreply, socket |> assign(:sort_by_score, !socket.assigns.sort_by_score) |> reset_rows()}
  end

  @impl true
  def handle_info({:hd_scan, ref, events}, %{assigns: %{scan: %{ref: ref}}} = socket), do: {:noreply, handle_scan_batch(events, socket)}
  def handle_info({:hd_scan, _stale_ref, _event}, socket), do: {:noreply, socket}
  def handle_info(_msg, socket), do: {:noreply, socket}

  defp handle_scan_batch(events, socket) do
    scored = for {:scored, entry, _result} <- events, into: MapSet.new(), do: entry.hook

    events =
      Enum.reject(events, fn
        {:started, entry} -> MapSet.member?(scored, entry.hook)
        _ -> false
      end)

    previous = socket.assigns.results
    socket = events |> Enum.reduce(socket, &handle_scan_event/2) |> assign_results() |> resort_rows()
    if socket.assigns.results == previous, do: socket, else: push_overlays(socket)
  end

  defp handle_scan_event({:started, entry}, socket), do: insert_row(socket, entry, :running, nil)

  defp handle_scan_event({:scored, entry, nil}, socket) do
    socket |> bump_progress() |> insert_row(entry, :skipped, nil)
  end

  defp handle_scan_event({:scored, entry, result}, socket) do
    status = row_status(result, socket.assigns.threshold)

    socket
    |> bump_progress()
    |> assign(:scored, Map.put(socket.assigns.scored, entry.hook, result))
    |> insert_row(entry, status, result.score)
  end

  defp handle_scan_event({:done, batch_ms}, %{assigns: %{scan: %{started_at: started_at}}} = socket) do
    elapsed_ms = System.monotonic_time(:millisecond) - started_at
    socket |> assign(:scan, nil) |> assign(:elapsed_ms, elapsed_ms) |> assign(:batch_ms, batch_ms)
  end

  defp start_scan(socket, region) do
    socket = cancel_scan(socket)
    region = HdProfileScan.clamp(region)
    ref = make_ref()
    parent = self()
    mat = socket.assigns.mat
    entries = socket.assigns.entries
    scale = socket.assigns.scale
    mask_rows = {socket.assigns.mask_top, socket.assigns.mask_bottom}

    {:ok, pid} =
      Task.start(fn ->
        HdProfileScan.run_batched(mat, region, entries, &send(parent, {:hd_scan, ref, &1}), scale: scale, mask_rows: mask_rows)
      end)

    socket
    |> assign(:scan, %{ref: ref, pid: pid, started_at: System.monotonic_time(:millisecond)})
    |> assign(:elapsed_ms, nil)
    |> assign(:batch_ms, nil)
    |> assign(:region, region)
    |> assign(:scored, %{})
    |> assign(:progress, {0, length(entries)})
    |> assign(:results, [])
    |> reset_rows()
    |> push_overlays()
  end

  defp cancel_scan(%{assigns: %{scan: %{pid: pid}}} = socket) do
    Process.exit(pid, :kill)
    assign(socket, :scan, nil)
  end

  defp cancel_scan(socket), do: socket

  defp bump_progress(socket) do
    {done, total} = socket.assigns.progress
    assign(socket, :progress, {done + 1, total})
  end

  defp refilter(socket) do
    socket |> assign_results() |> reset_rows() |> push_overlays()
  end

  defp assign_results(socket) do
    results = socket.assigns.scored |> Map.values() |> HdProfileScan.visible(socket.assigns.threshold) |> Enum.sort_by(& &1.score, :desc)
    assign(socket, :results, results)
  end

  defp push_overlays(socket) do
    push_event(socket, "show_hd_scan_overlays", %{overlays: Enum.map(socket.assigns.results, &overlay/1)})
  end

  defp reset_rows(socket) do
    %{entries: entries, scored: scored, threshold: threshold} = socket.assigns

    rows =
      for entry <- entries,
          row = row_for(entry, Map.get(scored, entry.hook), threshold),
          row_visible?(row, socket.assigns.only_matches),
          do: row

    rows = if socket.assigns.sort_by_score, do: Enum.sort_by(rows, &(&1.score || -1), :desc), else: rows

    stream(socket, :hooks, rows, reset: true)
  end

  defp resort_rows(%{assigns: %{sort_by_score: true}} = socket), do: reset_rows(socket)
  defp resort_rows(socket), do: socket

  defp row_for(entry, nil, _threshold), do: Map.merge(entry, %{status: :pending, score: nil})
  defp row_for(entry, result, threshold), do: Map.merge(entry, %{status: row_status(result, threshold), score: result.score})

  defp row_status(%{score: score, confidence: confidence}, nil), do: if(score >= confidence, do: :match, else: :no_match)
  defp row_status(%{score: score}, threshold), do: if(score >= threshold, do: :match, else: :no_match)

  defp insert_row(%{assigns: %{sort_by_score: true}} = socket, _entry, _status, _score), do: socket

  defp insert_row(socket, entry, status, score) do
    row = Map.merge(entry, %{status: status, score: score})
    if row_visible?(row, socket.assigns.only_matches), do: stream_insert(socket, :hooks, row), else: socket
  end

  defp row_visible?(_row, false), do: true
  defp row_visible?(row, true), do: row.status == :match

  defp overlay(%{rect: {x, y, w, h}} = r) do
    %{x: x, y: y, w: w, h: h, color: @colors[r.kind], text: "#{display_name(r.profile)} #{pct(r.score)}", text_x: x, text_y: y - 6}
  end

  def display_name(profile), do: profile.name_en || profile.name

  def threshold_value(nil), do: nil
  def threshold_value(threshold), do: Float.round(threshold * 100, 1)

  def pct(score), do: "#{Float.round(score * 100, 1)}%"

  def table_rows(results), do: Enum.take(results, @table_limit)

  def table_limit, do: @table_limit

  def region_label({x, y, w, h}), do: "#{x}, #{y}  #{w}×#{h}"

  def elapsed_label(ms) when ms < 1000, do: "#{ms} ms"
  def elapsed_label(ms), do: "#{Float.round(ms / 1000, 2)} s"

  def scanning?(%{scan: scan}), do: scan != nil

  defp parse_scale(value) do
    case Float.parse(to_string(value)) do
      {n, _} when n >= 10 and n <= 400 -> n
      _ -> 100
    end
  end

  defp parse_mask(value) do
    case Float.parse(to_string(value)) do
      {n, _} when n >= 0 and n <= 90 -> n
      _ -> 0
    end
  end

  defp clamp_mask(top, bottom) when top + bottom <= 90, do: {top, bottom}
  defp clamp_mask(top, _bottom), do: {top, 90 - top}

  defp parse_threshold(value) do
    case Float.parse(to_string(value)) do
      {n, _} when n >= 0 and n <= 100 -> n / 100
      _ -> nil
    end
  end

  defp encode_jpeg(mat) do
    Evision.imwrite(@tmp_jpeg, mat)
    File.read(@tmp_jpeg)
  rescue
    e -> {:error, Exception.message(e)}
  end
end
