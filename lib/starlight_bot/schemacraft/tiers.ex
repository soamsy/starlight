defmodule StarlightBot.Schemacraft.Tiers do
  alias StarlightBot.TierList

  @uptie_2_3_bonus 2.5

  def load do
    tiers = TierList.tiers()
    ranks = tiers |> Enum.with_index() |> Map.new(fn {tier, index} -> {tier.id, {index, tier.name}} end)

    placed =
      for {tier_id, profile_ids} <- TierList.placements(),
          {rank, name} <- List.wrap(ranks[tier_id]),
          {profile_id, pos} <- Enum.with_index(profile_ids),
          into: %{},
          do: {profile_id, %{rank: rank, tier: name, pos: pos}}

    %{placed: placed, unplaced_rank: length(tiers)}
  end

  def rank(%{placed: placed, unplaced_rank: unplaced}, profile_id) do
    case placed[profile_id] do
      %{rank: rank} -> rank
      nil -> unplaced
    end
  end

  def sort_key(%{placed: placed, unplaced_rank: unplaced}, profile_id) do
    case placed[profile_id] do
      %{rank: rank, pos: pos} -> {rank, pos}
      nil -> {unplaced, 0}
    end
  end

  def uptie_key(tiers, profile_id, before) do
    {rank, pos} = sort_key(tiers, profile_id)
    {rank - uptie_bonus(before), pos}
  end

  defp uptie_bonus(2), do: @uptie_2_3_bonus
  defp uptie_bonus(_before), do: 0

  def name(%{placed: placed}, profile_id) do
    case placed[profile_id] do
      %{tier: tier} -> tier
      nil -> "?"
    end
  end
end
