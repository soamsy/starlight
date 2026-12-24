defmodule Mix.Tasks.EgoGifts.ImportDifficulty do
  @shortdoc "Set ego_gifts.hard_only / extreme_only from dante-planner.com"

  use Mix.Task

  @impl Mix.Task
  def run(_args) do
    Mix.Task.run("app.start")
    StarlightBot.Data.require_authoring!()

    flags = fetch_flags()

    {matched, unmatched} =
      StarlightBot.BaseRepo.transaction(fn ->
        Enum.reduce(flags, {0, []}, fn {original_id, hard, extreme}, {matched, unmatched} ->
          %{num_rows: n} =
            Ecto.Adapters.SQL.query!(
              StarlightBot.BaseRepo,
              "UPDATE ego_gifts SET hard_only = ?, extreme_only = ? WHERE original_id = ?",
              [hard, extreme, original_id]
            )

          if n > 0, do: {matched + n, unmatched}, else: {matched, [original_id | unmatched]}
        end)
      end)
      |> elem(1)

    hard = Enum.count(flags, fn {_, h, _} -> h == 1 end)
    extreme = Enum.count(flags, fn {_, _, e} -> e == 1 end)

    Mix.shell().info(
      "dante-planner lists #{length(flags)} gifts (#{hard} hard only, #{extreme} extreme only); " <>
        "updated #{matched} row(s), #{length(unmatched)} dante-planner id(s) not in our db"
    )
  end

  defp fetch_flags do
    StarlightBot.DantePlanner.entry_js()
    |> StarlightBot.DantePlanner.spec("EGO_GIFT_LIST")
    |> Enum.map(fn {id, spec} ->
      {String.to_integer(id), flag(spec["hardOnly"]), flag(spec["extremeOnly"])}
    end)
  end

  defp flag(true), do: 1
  defp flag(_), do: 0
end
