defmodule Mix.Tasks.SinnerProfiles.Import do
  @shortdoc "Import identities from dante-planner as sinner profiles with placeholder locator hooks"
  @moduledoc """
  Add-only: inserts a `sinner_profiles` row, with placeholder uptie and base locator hooks, for each
  dante-planner identity whose `game_id` isn't already present. Existing profiles and hooks
  are never modified, apart from filling in a missing `defense_affinity` (the sin of defense
  skill 1), and from correcting the `game_id` of an existing profile whose `game_id` points at a
  differently named dante-planner identity (or none) while its name matches another one. No identity
  images are downloaded.

      mix sinner_profiles.import
  """

  use Mix.Task
  import Ecto.Query

  alias StarlightBot.{DantePlanner, Hooks, SinnerProfiles}
  alias StarlightBot.BaseRepo, as: Repo

  @attribute_sins %{
    "CRIMSON" => "wrath",
    "SCARLET" => "lust",
    "AMBER" => "sloth",
    "SHAMROCK" => "gluttony",
    "AZURE" => "gloom",
    "INDIGO" => "pride",
    "VIOLET" => "envy"
  }

  @region {60, 972, 45, 40}
  @scan_region {40, 972, 1840, 40}
  @match_method "gray"
  @confidence 0.77

  @impl Mix.Task
  def run(_args) do
    Mix.Task.run("app.start")
    StarlightBot.Data.require_authoring!()

    entry = DantePlanner.entry_js()
    specs = DantePlanner.spec(entry, "IDENTITY_LIST")
    names = DantePlanner.english_names(entry, "IDENTITY_LIST", "identityNameList.json")
    detail_js = DantePlanner.detail_js(entry, "IDENTITY_DETAIL")

    identities =
      specs
      |> Enum.sort_by(fn {id, _} -> String.to_integer(id) end)
      |> Enum.map(fn {id, spec} -> parse_identity(id, spec, names[id], detail_js) end)
      |> Enum.reject(&is_nil/1)

    counts =
      Repo.checkout(fn ->
        rekeyed = rekey_mismatched(identities)

        Enum.reduce(identities, %{inserted: 0, skipped: 0, hooks: 0, rekeyed: rekeyed}, fn identity, acc ->
          import_identity(identity, acc)
        end)
      end)

    Mix.shell().info(
      "#{length(identities)} identities: #{counts.inserted} new profile(s), " <>
        "#{counts.skipped} already present and left untouched, #{counts.rekeyed} re-keyed, " <>
        "#{counts.hooks} placeholder hook(s) created"
    )
  end

  defp parse_identity(id, spec, name, detail_js) when is_binary(name) do
    game_id = String.to_integer(id)
    sinner = Enum.at(SinnerProfiles.sinners(), div(game_id, 100) - 101)

    if sinner do
      %{
        game_id: game_id,
        name_en: clean_name(name),
        sinner: sinner,
        released_on: parse_release_date(game_id, spec["updateDate"]),
        defense_affinity: fn -> defense_affinity(game_id, detail_js) end
      }
    else
      Mix.shell().error("#{game_id} #{inspect(name)}: no sinner for this id, skipping")
      nil
    end
  end

  defp parse_identity(id, _spec, nil, _detail_js) do
    Mix.shell().error("#{id}: no English name, skipping")
    nil
  end

  defp clean_name(name) do
    name
    |> String.replace(~r/::\s*\n\s*/, "::")
    |> String.replace(~r/\s*\n\s*/, " ")
    |> String.trim()
  end

  defp defense_affinity(game_id, detail_js) do
    with %{"skills" => %{"skillDef" => defenses}} <- DantePlanner.detail(detail_js, "identity", game_id),
         attribute when is_binary(attribute) <- defense_attribute(defenses),
         sin when is_binary(sin) <- @attribute_sins[attribute] do
      sin
    else
      _ ->
        Mix.shell().error("#{game_id}: no usable defense affinity")
        nil
    end
  end

  defp defense_attribute(defenses) do
    defenses
    |> Enum.filter(&(&1["skillTier"] == 1))
    |> Enum.flat_map(&(&1["skillData"] || []))
    |> Enum.map(& &1["attributeType"])
    |> Enum.find(&(&1 not in [nil, "NEUTRAL"]))
  end

  defp parse_release_date(game_id, raw) when is_integer(raw) do
    with year = div(raw, 10_000),
         month = div(rem(raw, 10_000), 100),
         day = rem(raw, 100),
         {:ok, date} <- Date.new(year, month, day) do
      Date.to_iso8601(date)
    else
      _ ->
        Mix.shell().error("#{game_id}: unparseable updateDate #{inspect(raw)}")
        nil
    end
  end

  defp parse_release_date(game_id, raw) do
    Mix.shell().error("#{game_id}: unparseable updateDate #{inspect(raw)}")
    nil
  end

  defp import_identity(identity, acc) do
    if Repo.exists?(from p in "sinner_profiles", where: p.game_id == ^identity.game_id) do
      backfill_defense_affinity(identity)
      %{acc | skipped: acc.skipped + 1}
    else
      insert_identity(identity, acc)
    end
  end

  defp rekey_mismatched(identities) do
    by_id = Map.new(identities, &{&1.game_id, &1})
    by_name = Enum.group_by(identities, &normalize(&1.name_en))

    profiles =
      Repo.all(
        from p in "sinner_profiles",
          where: not is_nil(p.game_id) and p.id < 1_000_000,
          select: %{id: p.id, game_id: p.game_id, name_en: p.name_en}
      )

    {mismatched, correct} = Enum.split_with(profiles, &mismatched?(&1, by_id))
    held = MapSet.new(correct, & &1.game_id)

    moves =
      for p <- mismatched,
          [target] <- [Map.get(by_name, normalize(p.name_en || ""), [])],
          not MapSet.member?(held, target.game_id),
          do: {p, target.game_id}

    for {p, target} <- moves, do: Mix.shell().info("#{p.name_en}: game_id #{p.game_id} -> #{target}")
    for {p, _} <- moves, do: Repo.update_all(from(x in "sinner_profiles", where: x.id == ^p.id), set: [game_id: nil])
    for {p, target} <- moves, do: Repo.update_all(from(x in "sinner_profiles", where: x.id == ^p.id), set: [game_id: target])
    length(moves)
  end

  defp mismatched?(profile, by_id) do
    case by_id[profile.game_id] do
      nil -> true
      identity -> normalize(identity.name_en) != normalize(profile.name_en || "")
    end
  end

  defp normalize(name), do: name |> String.downcase() |> String.replace(~r/[^a-z0-9]/, "")

  defp insert_identity(identity, acc) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    name = unique_profile_name(display_name(identity), identity.game_id)
    {hook, created?} = ensure_hook(identity, name, "")
    {base_hook, base_created?} = ensure_hook(identity, "#{name} (base)", "_base")

    {hd_hook, hd_created?} = SinnerProfiles.ensure_hd_hook(hook)
    {hd_base_hook, hd_base_created?} = SinnerProfiles.ensure_hd_hook(base_hook)

    Repo.insert_all("sinner_profiles", [
      %{
        name: name,
        sinner: identity.sinner,
        game_id: identity.game_id,
        name_en: identity.name_en,
        released_on: identity.released_on,
        defense_affinity: identity.defense_affinity.(),
        locator_hook: hook,
        base_locator_hook: base_hook,
        hd_locator_hook: hd_hook,
        hd_base_locator_hook: hd_base_hook,
        inserted_at: now,
        updated_at: now
      }
    ])

    %{acc | inserted: acc.inserted + 1, hooks: acc.hooks + Enum.count([created?, base_created?, hd_created?, hd_base_created?], & &1)}
  end

  defp backfill_defense_affinity(identity) do
    missing = from(p in "sinner_profiles", where: p.game_id == ^identity.game_id and is_nil(p.defense_affinity))

    with true <- Repo.exists?(missing),
         affinity when is_binary(affinity) <- identity.defense_affinity.() do
      Repo.update_all(missing, set: [defense_affinity: affinity])
    end
  end

  defp display_name(identity) do
    sinner = identity.sinner |> String.split("_") |> Enum.map_join(" ", &String.capitalize/1)
    "#{identity.name_en} #{sinner}"
  end

  defp unique_profile_name(name, game_id) do
    if Repo.exists?(from p in "sinner_profiles", where: p.name == ^name),
      do: "#{name} (#{game_id})",
      else: name
  end

  defp ensure_hook(identity, notes, suffix) do
    base = "locator_#{identity.sinner}_#{slugify(identity.name_en)}#{suffix}"

    taken? =
      Repo.exists?(from p in "sinner_profiles", where: p.locator_hook == ^base or p.base_locator_hook == ^base)

    name = if taken?, do: "#{base}_#{identity.game_id}", else: base

    if Hooks.get_hook(name) do
      {name, false}
    else
      {rx, ry, rw, rh} = @region
      {sx, sy, sw, sh} = @scan_region

      {:ok, ^name} =
        Hooks.save_hook(%{
          name: name,
          image: SinnerProfiles.placeholder_png(),
          region_x: rx,
          region_y: ry,
          region_w: rw,
          region_h: rh,
          scan_x: sx,
          scan_y: sy,
          scan_w: sw,
          scan_h: sh,
          match_method: @match_method,
          confidence: @confidence,
          notes: notes
        })

      {name, true}
    end
  end

  defp slugify(str) do
    str
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "_")
    |> String.trim("_")
  end
end
