defmodule StarlightBot.Vision.HdProfileScanTest do
  use ExUnit.Case, async: false

  alias StarlightBot.{Data, Hooks}
  alias StarlightBot.Vision.HdProfileScan

  @hook "hd_scan_test_hd"
  @template_size 60

  setup do
    :ok = StarlightBot.TestDB.checkout()
    Enum.each(StarlightBot.TestDB.repos(), &Ecto.Adapters.SQL.Sandbox.mode(&1, {:shared, self()}))
    original = Application.get_env(:starlight_bot, :data_paths)
    Application.put_env(:starlight_bot, :data_paths, %{original | mode: :user})
    Data.reset_cache()
    File.mkdir_p!(Data.user_hooks_dir())

    template = structured_template()
    png = Evision.imencode(".png", template)
    {:ok, @hook} = Hooks.save_hook(%{name: @hook, image: png, match_method: "gray", confidence: 0.9})

    await_registered()

    on_exit(fn ->
      File.rm(Hooks.image_path(@hook, :user))
      :ets.delete(:hook_registry, String.to_atom(@hook))
      Enum.each(StarlightBot.TestDB.repos(), &Ecto.Adapters.SQL.Sandbox.mode(&1, :manual))
      Application.put_env(:starlight_bot, :data_paths, original)
      Data.reset_cache()
    end)

    {:ok, template: template}
  end

  defp structured_template do
    canvas = Evision.Mat.from_binary(:binary.copy(<<0>>, @template_size * @template_size * 3), {:u, 8}, @template_size, @template_size, 3)

    canvas
    |> Evision.rectangle({6, 6}, {34, 22}, {255, 255, 255}, thickness: -1)
    |> Evision.rectangle({30, 30}, {54, 56}, {120, 200, 40}, thickness: -1)
    |> Evision.circle({16, 42}, 10, {40, 90, 220}, thickness: -1)
    |> Evision.line({0, 0}, {59, 59}, {255, 255, 0}, thickness: 3)
  end

  defp await_registered(attempts \\ 50) do
    case StarlightBot.Vision.HookRegistry.find(String.to_atom(@hook)) do
      {:ok, _hook} -> :ok
      _ when attempts > 0 -> Process.sleep(20) && await_registered(attempts - 1)
      _ -> flunk("hook never registered")
    end
  end

  defp frame_with(template, x, y), do: frame_with_size(template, x, y, @template_size)

  defp frame_with_size(template, x, y, size) do
    right = 1920 - x - size
    bottom = 1080 - y - size
    Evision.copyMakeBorder(template, y, bottom, x, right, 0, value: {0, 0, 0})
  end

  defp profile, do: %{name: "p", name_en: nil, sinner: "yi_sang", hd_locator_hook: @hook, hd_base_locator_hook: nil}

  test "finds the template inside the region and reports absolute coordinates", %{template: template} do
    mat = frame_with(template, 700, 400)

    assert [%{hook: @hook, kind: :uptie, score: score, rect: {700, 400, @template_size, @template_size}}] =
             HdProfileScan.scan(mat, {600, 300, 300, 300}, [profile()])

    assert score > 0.99
  end

  test "scores low when the template lies outside the region", %{template: template} do
    mat = frame_with(template, 700, 400)

    assert [%{score: score}] = HdProfileScan.scan(mat, {100, 100, 300, 300}, [profile()])
    assert score < 0.9
  end

  test "skips hooks larger than the region", %{template: template} do
    mat = frame_with(template, 700, 400)
    assert [] = HdProfileScan.scan(mat, {600, 300, 20, 20}, [profile()])
  end

  test "run reports started, scored and done for every entry", %{template: template} do
    mat = frame_with(template, 700, 400)
    parent = self()
    entries = HdProfileScan.entries([profile()])

    HdProfileScan.run(mat, {600, 300, 300, 300}, entries, &send(parent, &1))

    assert_received {:started, %{hook: @hook}}
    assert_received {:scored, %{hook: @hook}, %{score: score}}
    assert score > 0.99
    assert_received {:done, batch_ms}
    assert is_integer(batch_ms)
  end

  test "scale resizes templates so a stretched screen still matches", %{template: template} do
    stretched = Evision.resize(template, {90, 90}, interpolation: 2)
    mat = frame_with_size(stretched, 700, 400, 90)
    entries = HdProfileScan.entries([profile()])
    parent = self()

    HdProfileScan.run(mat, {600, 300, 300, 300}, entries, &send(parent, &1), scale: 150)

    assert_received {:scored, _, %{score: score, rect: {700, 400, 90, 90}}}
    assert score > 0.9
  end

  test "run_batched delivers every event in order, ending with done", %{template: template} do
    mat = frame_with(template, 700, 400)
    entries = HdProfileScan.entries([profile()])
    parent = self()

    HdProfileScan.run_batched(mat, {600, 300, 300, 300}, entries, &send(parent, {:batch, &1}))

    events = collect_batches([])
    assert [{:started, %{hook: @hook}}, {:scored, %{hook: @hook}, %{score: score}}, {:done, _ms}] = events
    assert score > 0.99
  end

  defp collect_batches(acc) do
    receive do
      {:batch, events} -> collect_batches(acc ++ events)
    after
      50 -> acc
    end
  end

  test "visible filters by hook confidence or an override threshold" do
    results = [%{score: 0.95, confidence: 0.9}, %{score: 0.7, confidence: 0.9}]
    assert [%{score: 0.95}] = HdProfileScan.visible(results, nil)
    assert length(HdProfileScan.visible(results, 0.5)) == 2
  end
end
