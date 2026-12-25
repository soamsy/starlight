defmodule Mix.Tasks.ThemePacks.ImportDante do
  @shortdoc "Add theme packs and pack gift links from dante-planner"
  @moduledoc """
  Add-only. Links each existing theme pack to its dante-planner id by name, inserts a
  `thm_d<dante id>` row (name, poster, appearing floors and gift links; every other detail
  stays blank) for each dante-planner pack we don't have yet, fills in the appearing floors
  of linked packs that have none, and adds missing `theme_pack_gifts` links
  from dante-planner's gift data. Links we have that dante-planner doesn't list are reported
  and left alone. `mix theme_packs.import` later fills in a blank pack's details when gll-fun
  lists the same pack.

      mix theme_packs.import_dante
  """

  use Mix.Task

  alias StarlightBot.DantePlanner
  alias StarlightBot.BaseRepo, as: Repo

  @theme_images_dir Path.expand("../../../../priv/static/images/theme_packs", __DIR__)

  @impl Mix.Task
  def run(_args) do
    Mix.Task.run("app.start")
    StarlightBot.Data.require_authoring!()

    File.mkdir_p!(@theme_images_dir)

    entry = DantePlanner.entry_js()
    packs = DantePlanner.english_names(entry, "THEME_PACK_LIST", "themePack.json")
    gift_specs = DantePlanner.spec(entry, "EGO_GIFT_LIST")
    pack_specs = DantePlanner.spec(entry, "THEME_PACK_LIST")

    {linked, inserted} = link_and_insert(packs, pack_specs)
    floors_filled = backfill_floors(pack_specs)
    links = sync_gift_links(gift_specs, packs)

    Mix.shell().info(
      "Linked #{linked} existing pack(s) to dante-planner, added #{length(inserted)} new pack(s), filled floors on #{floors_filled} pack(s), " <>
        "added #{links.added} gift link(s), #{length(links.stale)} link(s) we have that dante-planner doesn't list, " <>
        "skipped #{length(links.unknown)} gift(s) with no row of ours"
    )

    for name <- inserted, do: Mix.shell().info("  new pack: #{name}")
    for {pack, gift} <- links.stale, do: Mix.shell().info("  not in dante-planner: #{pack} -> #{gift}")
    for gift <- links.unknown, do: Mix.shell().info("  no ego gift with original_id #{gift}")
  end

  defp link_and_insert(packs, pack_specs) do
    %{rows: rows} = Ecto.Adapters.SQL.query!(Repo, "SELECT id, name_en, dante_id FROM theme_packs", [])
    taken = rows |> Enum.map(&Enum.at(&1, 2)) |> Enum.reject(&is_nil/1) |> MapSet.new()
    unlinked = for [id, name, nil] <- rows, into: %{}, do: {normalize(name), id}

    {_unlinked, linked, new_ids} =
      packs
      |> Enum.sort_by(fn {dante_id, _} -> String.to_integer(dante_id) end)
      |> Enum.reduce({unlinked, 0, []}, fn {dante_id, %{"name" => name}}, {unlinked, linked, new_ids} ->
        key = normalize(name)

        cond do
          MapSet.member?(taken, dante_id) ->
            {unlinked, linked, new_ids}

          id = Map.get(unlinked, key) ->
            Ecto.Adapters.SQL.query!(Repo, "UPDATE theme_packs SET dante_id = ? WHERE id = ?", [dante_id, id])
            {Map.delete(unlinked, key), linked + 1, new_ids}

          true ->
            {unlinked, linked, [{dante_id, name} | new_ids]}
        end
      end)

    inserted = new_ids |> Enum.reverse() |> Enum.map(fn {dante_id, name} -> insert_pack(dante_id, name, pack_specs[dante_id]) end)
    {linked, inserted}
  end

  defp insert_pack(dante_id, name, pack_spec) do
    id = "thm_d#{dante_id}"
    {normal_floors, hard_floors} = floors(pack_spec)
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    image_path = download_poster(id, dante_id)

    Ecto.Adapters.SQL.query!(
      Repo,
      """
      INSERT INTO theme_packs (id, name_en, dante_id, image_path, normal_floors, hard_floors, inserted_at, updated_at)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(id) DO NOTHING
      """,
      [id, name, dante_id, image_path, normal_floors, hard_floors, now, now]
    )

    name
  end

  defp backfill_floors(pack_specs) do
    %{rows: rows} =
      Ecto.Adapters.SQL.query!(
        Repo,
        "SELECT id, dante_id FROM theme_packs WHERE dante_id IS NOT NULL AND normal_floors IS NULL AND hard_floors IS NULL",
        []
      )

    Enum.count(rows, fn [id, dante_id] ->
      case pack_specs[dante_id] do
        nil ->
          false

        pack_spec ->
          {normal_floors, hard_floors} = floors(pack_spec)

          Ecto.Adapters.SQL.query!(
            Repo,
            "UPDATE theme_packs SET normal_floors = ?, hard_floors = ?, updated_at = ? WHERE id = ?",
            [normal_floors, hard_floors, DateTime.utc_now() |> DateTime.truncate(:second), id]
          )

          true
      end
    end)
  end

  defp floors(pack_spec) do
    conditions = Map.new(pack_spec["exceptionConditions"] || [], &{&1["dungeonIdx"], &1})

    selectable = fn idx ->
      for floor <- get_in(conditions, [idx, "selectableFloors"]) || [], do: floor + 1
    end

    normal = selectable.(0)

    hard =
      selectable.(1) ++
        if(Map.has_key?(conditions, 2), do: Enum.to_list(6..10), else: []) ++
        if Map.has_key?(conditions, 3), do: Enum.to_list(11..15), else: []

    {Jason.encode!(Enum.sort(normal)), Jason.encode!(Enum.sort(hard))}
  end

  defp download_poster(id, dante_id) do
    dest = Path.join(@theme_images_dir, "#{id}.webp")
    url = "/images/theme_packs/#{id}.webp"

    if File.exists?(dest) do
      url
    else
      case DantePlanner.download_asset("themePackImage", dante_id) do
        {:ok, bytes} ->
          File.write!(dest, bytes)
          StarlightBot.ImageThumbs.generate(url)
          url

        {:error, reason} ->
          Mix.shell().error("Poster for #{id}: #{inspect(reason)}")
          nil
      end
    end
  end

  defp sync_gift_links(gift_specs, packs) do
    pack_ids = pack_ids_by_dante_id()
    gift_ids = canonical_gift_ids()

    desired =
      for {dante_gift, spec} <- gift_specs,
          dante_pack <- spec["themePack"] || [],
          Map.has_key?(packs, dante_pack),
          do: {dante_pack, dante_gift}

    resolved =
      for {dante_pack, dante_gift} <- desired, reduce: %{pairs: [], unknown: []} do
        acc ->
          pack_id = Map.get(pack_ids, dante_pack)
          gift_id = Map.get(gift_ids, String.to_integer(dante_gift))

          cond do
            is_nil(pack_id) -> acc
            is_nil(gift_id) -> %{acc | unknown: [dante_gift | acc.unknown]}
            true -> %{acc | pairs: [{pack_id, gift_id} | acc.pairs]}
          end
      end

    wanted = MapSet.new(resolved.pairs)
    existing = existing_links(pack_ids)

    added =
      Enum.count(wanted, fn {pack_id, gift_id} ->
        %{num_rows: n} =
          Ecto.Adapters.SQL.query!(
            Repo,
            "INSERT OR IGNORE INTO theme_pack_gifts (theme_pack_id, gift_id) VALUES (?, ?)",
            [pack_id, gift_id]
          )

        n > 0
      end)

    stale = existing |> Enum.reject(&MapSet.member?(wanted, &1)) |> Enum.sort()
    %{added: added, stale: stale, unknown: resolved.unknown |> Enum.uniq() |> Enum.sort()}
  end

  defp pack_ids_by_dante_id do
    %{rows: rows} = Ecto.Adapters.SQL.query!(Repo, "SELECT dante_id, id FROM theme_packs WHERE dante_id IS NOT NULL", [])
    Map.new(rows, fn [dante_id, id] -> {dante_id, id} end)
  end

  defp canonical_gift_ids do
    %{rows: rows} =
      Ecto.Adapters.SQL.query!(
        Repo,
        "SELECT original_id, id, obtain_method FROM ego_gifts WHERE original_id IS NOT NULL ORDER BY CAST(SUBSTR(id, 6) AS INTEGER)",
        []
      )

    Enum.reduce(rows, %{}, fn [original_id, id, obtain], acc ->
      cond do
        not Map.has_key?(acc, original_id) -> Map.put(acc, original_id, {id, obtain})
        elem(acc[original_id], 1) == "No longer available" and obtain != "No longer available" -> Map.put(acc, original_id, {id, obtain})
        true -> acc
      end
    end)
    |> Map.new(fn {original_id, {id, _}} -> {original_id, id} end)
  end

  defp existing_links(pack_ids) do
    linked_packs = Map.values(pack_ids)
    placeholders = Enum.map_join(linked_packs, ", ", fn _ -> "?" end)

    %{rows: rows} =
      Ecto.Adapters.SQL.query!(
        Repo,
        "SELECT theme_pack_id, gift_id FROM theme_pack_gifts WHERE theme_pack_id IN (#{placeholders})",
        linked_packs
      )

    Enum.map(rows, fn [pack_id, gift_id] -> {pack_id, gift_id} end)
  end

  defp normalize(name), do: name |> String.downcase() |> String.replace(~r/[^a-z0-9]/, "")
end
