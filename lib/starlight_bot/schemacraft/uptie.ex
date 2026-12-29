defmodule StarlightBot.Schemacraft.Uptie do
  alias StarlightBot.Schemacraft.{IO, Memory, Tiers}

  def candidates(ctx, pairs, everyone, noun) do
    ready =
      for {entry, before} <- pairs do
        Memory.set_uptie(ctx, entry.sinner, before)
        Memory.event(ctx, :info, "  #{entry.sinner} can uptie from #{before} to #{before + 1}")
        Map.put(entry, :before, before)
      end

    if ready == [] do
      Memory.event(ctx, :info, "no uptie markers matched, falling back to every #{noun}")
      Enum.map(everyone, &Map.put(&1, :before, nil))
    else
      Enum.uniq_by(ready, & &1.sinner)
    end
  end

  def pick(_ctx, [], _tiers, _label, _spec, _leave),
    do: {:error, :no_equipped_identity_found_for_uptie}

  def pick(ctx, [best | rest] = ranked, tiers, label, spec, {leave_hook, leave_ms}) do
    Memory.event(
      ctx,
      :info,
      "#{label}: #{length(rest) + 1} candidate(s), best #{best.result.profile.name_en || best.result.profile.name} (#{Tiers.name(tiers, best.result.profile.id)})"
    )

    IO.click_rect(ctx, best.result.rect)

    fallbacks =
      Enum.map(rest, fn candidate -> fn -> IO.click_rect(ctx, candidate.result.rect) end end)

    with {:ok, used} <- IO.confirm_pick(ctx, label, spec, fallbacks) do
      record(ctx, Enum.at(ranked, used), label)
      IO.wait_gone(leave_hook, leave_ms)
      :ok
    end
  end

  defp record(ctx, %{sinner: sinner, before: nil}, _label), do: Memory.bump_uptie(ctx, sinner)

  defp record(ctx, %{sinner: sinner, before: before}, label) do
    Memory.set_uptie(ctx, sinner, before + 1)
    Memory.event(ctx, :ok, "#{label}: #{sinner} is now uptie #{before + 1}")
  end
end
