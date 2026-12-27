defmodule StarlightBot.TierList do
  import Ecto.Query
  alias StarlightBot.BaseRepo

  def tiers do
    BaseRepo.all(from t in "tier_list_tiers", order_by: t.position, select: %{id: t.id, name: t.name})
  end

  def placements do
    from(e in "tier_list_entries", order_by: [e.tier_id, e.position], select: {e.tier_id, e.profile_id})
    |> BaseRepo.all()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  def add_tier(name) do
    next = (BaseRepo.one(from t in "tier_list_tiers", select: max(t.position)) || -1) + 1
    BaseRepo.insert_all("tier_list_tiers", [%{name: name, position: next}])
    :ok
  end

  def rename_tier(id, name) do
    BaseRepo.update_all(from(t in "tier_list_tiers", where: t.id == ^id), set: [name: name])
    :ok
  end

  def delete_tier(id) do
    BaseRepo.transaction(fn ->
      BaseRepo.delete_all(from e in "tier_list_entries", where: e.tier_id == ^id)
      BaseRepo.delete_all(from t in "tier_list_tiers", where: t.id == ^id)
      renumber_tiers(Enum.map(tiers(), & &1.id))
    end)

    :ok
  end

  def move_tier(id, direction) when direction in [:up, :down] do
    ids = Enum.map(tiers(), & &1.id)
    index = Enum.find_index(ids, &(&1 == id))
    target = if direction == :up, do: index - 1, else: index + 1

    if index && target >= 0 && target < length(ids) do
      ids
      |> List.delete_at(index)
      |> List.insert_at(target, id)
      |> renumber_tiers()
    end

    :ok
  end

  def move_profiles(profile_ids, tier_id, before_id) do
    BaseRepo.transaction(fn ->
      moved = MapSet.new(profile_ids)

      BaseRepo.delete_all(from e in "tier_list_entries", where: e.profile_id in ^profile_ids)

      if tier_id do
        remaining = Map.get(placements(), tier_id, []) |> Enum.reject(&MapSet.member?(moved, &1))
        index = Enum.find_index(remaining, &(&1 == before_id)) || length(remaining)
        {head, tail} = Enum.split(remaining, index)
        ordered = head ++ profile_ids ++ tail

        BaseRepo.delete_all(from e in "tier_list_entries", where: e.tier_id == ^tier_id)

        rows =
          ordered
          |> Enum.with_index()
          |> Enum.map(fn {profile_id, position} -> %{profile_id: profile_id, tier_id: tier_id, position: position} end)

        BaseRepo.insert_all("tier_list_entries", rows)
      end
    end)

    :ok
  end

  defp renumber_tiers(ids) do
    ids
    |> Enum.with_index()
    |> Enum.each(fn {id, position} ->
      BaseRepo.update_all(from(t in "tier_list_tiers", where: t.id == ^id), set: [position: position])
    end)
  end
end
