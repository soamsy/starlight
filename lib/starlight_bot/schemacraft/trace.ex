defmodule StarlightBot.Schemacraft.Trace do
  alias StarlightBot.Data
  alias StarlightBot.Schemacraft.Memory

  @glyphs %{clear: ".", encounter: "B", elite: "E", respite: "R", boss: "!", event: "?"}

  def step(ctx, explanation) do
    record(ctx, "step", Map.put(explanation, :map, render(explanation)))
  end

  def note(ctx, type, fields \\ %{}), do: record(ctx, type, fields)

  def path(ctx) do
    mem = Memory.get(ctx)
    run = Map.get(mem, :runs_done, 0) + 1
    Path.join([Data.schemacraft_traces_dir(), Map.get(mem, :trace_id, "untraced"), "run#{run}_floor#{mem.floor}.jsonl"])
  end

  defp record(ctx, type, fields) do
    mem = Memory.get(ctx)
    path = path(ctx)

    line =
      fields
      |> Map.merge(%{type: type, at: DateTime.utc_now() |> DateTime.to_iso8601(), floor: mem.floor, battles: mem.battles, team: Enum.map(mem.sinners, &Map.take(&1, [:sinner, :name, :uptie, :tier]))})
      |> encode()
      |> Jason.encode!()

    with :ok <- File.mkdir_p(Path.dirname(path)) do
      File.write(path, line <> "\n", [:append])
    end

    :ok
  end

  defp encode(%MapSet{} = set), do: set |> MapSet.to_list() |> encode()
  defp encode(map) when is_map(map), do: Map.new(map, fn {key, value} -> {key, encode(value)} end)
  defp encode(list) when is_list(list), do: Enum.map(list, &encode/1)
  defp encode({_, _} = tuple), do: tuple |> Tuple.to_list() |> encode()
  defp encode({_, _, _} = tuple), do: tuple |> Tuple.to_list() |> encode()
  defp encode(value), do: value

  def render(%{nodes: nodes, dante: dante, options: options, choice: choice}) do
    cells = [dante | Enum.map(nodes, &elem(&1, 0))]
    {xs, ys} = {Enum.map(cells, &elem(&1, 0)), Enum.map(cells, &elem(&1, 1))}
    reach = MapSet.new(options, & &1.cell)
    kinds = Map.new(nodes)

    for y <- Enum.min(ys)..Enum.max(ys) do
      Enum.map_join(Enum.min(xs)..Enum.max(xs), " ", fn x ->
        cell = {x, y}

        glyph =
          cond do
            cell == dante -> "@"
            true -> Map.get(@glyphs, kinds[cell], " ")
          end

        mark =
          cond do
            cell == choice -> "*"
            MapSet.member?(reach, cell) -> "+"
            true -> " "
          end

        glyph <> mark
      end)
    end
  end
end
