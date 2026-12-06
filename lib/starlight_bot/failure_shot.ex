defmodule StarlightBot.FailureShot do
  alias StarlightBot.{AppSettings, Ctx, Data}
  alias StarlightBot.Vision.Capture

  @retention_days 7
  @max_label_length 80
  @cooldown_ms 2_000

  def record_async(label, %Ctx{} = ctx) do
    if claim_cooldown(), do: Task.start(fn -> record(label, ctx) end)
    :ok
  end

  defp claim_cooldown do
    last_shot = last_shot_ref()
    now = System.monotonic_time(:millisecond)
    previous = :atomics.get(last_shot, 1)
    now - previous >= @cooldown_ms and :atomics.compare_exchange(last_shot, 1, previous, now) == :ok
  end

  defp last_shot_ref do
    case :persistent_term.get({__MODULE__, :last_shot}, nil) do
      nil ->
        ref = :atomics.new(1, signed: true)
        :atomics.put(ref, 1, System.monotonic_time(:millisecond) - @cooldown_ms)
        :persistent_term.put({__MODULE__, :last_shot}, ref)
        ref

      ref ->
        ref
    end
  end

  def record(label, %Ctx{} = ctx, frame \\ nil) do
    if AppSettings.failure_screenshots?() do
      with {:ok, frame} <- frame_or_grab(frame),
           path = path(label),
           :ok <- File.mkdir_p(Path.dirname(path)),
           true <- Evision.imwrite(path, frame.mat) do
        Ctx.log(ctx, :info, "failure screenshot saved: #{path}")
      end
    end

    :ok
  rescue
    _ -> :ok
  end

  def prune do
    cutoff = System.os_time(:second) - @retention_days * 24 * 60 * 60

    Data.failure_shots_dir()
    |> Path.join("*.png")
    |> Path.wildcard()
    |> Enum.filter(&older_than?(&1, cutoff))
    |> Enum.each(&File.rm/1)
  end

  defp frame_or_grab(nil), do: Capture.grab_frame()
  defp frame_or_grab(frame), do: {:ok, frame}

  defp older_than?(path, cutoff) do
    case File.stat(path, time: :posix) do
      {:ok, %{mtime: mtime}} -> mtime < cutoff
      {:error, _} -> false
    end
  end

  defp path(label) do
    stamp = NaiveDateTime.local_now() |> Calendar.strftime("%Y-%m-%d_%H-%M-%S")

    name =
      label
      |> to_string()
      |> String.replace(~r/[^\w.-]+/, "_")
      |> String.trim("_")
      |> String.slice(0, @max_label_length)

    Path.join(Data.failure_shots_dir(), "#{stamp}_#{name}.png")
  end
end
