defmodule StarlightBot.RunnerForms do
  import Ecto.Query
  alias StarlightBot.{AppSettings, LuxSchedule, Repo, Teams}
  alias StarlightBot.PackPlans.Resolver

  @topic "runner_forms"
  @runners ~w(mirror_dungeon luxcavation schemacraft)
  @rewards %{"none" => :none, "claim" => :claim, "weekly" => :claim, "auto" => :claim}
  @legacy_weekly %{"claim" => {"0", "always"}, "weekly" => {"3", "always"}, "auto" => {"3", "hard"}}

  @max_exp_waves 200
  @max_thread_waves 200
  @max_md_runs 20
  @max_sc_runs 20

  def max_exp_waves, do: @max_exp_waves
  def max_thread_waves, do: @max_thread_waves
  def max_md_runs, do: @max_md_runs
  def max_sc_runs, do: @max_sc_runs

  def cap_count(value, max) do
    case Integer.parse(to_string(value)) do
      {n, ""} when n > max -> to_string(max)
      _ -> value
    end
  end

  def subscribe, do: Phoenix.PubSub.subscribe(StarlightBot.PubSub, @topic)

  def get(runner) when runner in @runners do
    case Repo.one(from f in "runner_forms", where: f.runner == ^runner, select: f.params) do
      nil -> nil
      json -> Jason.decode!(json)
    end
  end

  def put(runner, params) when runner in @runners and is_map(params) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    Repo.insert_all("runner_forms", [%{runner: runner, params: Jason.encode!(params), updated_at: now}],
      on_conflict: {:replace, [:params, :updated_at]},
      conflict_target: :runner
    )

    Phoenix.PubSub.broadcast(StarlightBot.PubSub, @topic, {:runner_form, runner})
    :ok
  end

  def luxcavation_then_mirror_dungeon? do
    case get("luxcavation") do
      %{"then" => "mirror_dungeon"} -> true
      _ -> false
    end
  end

  def weekly_settings(params) do
    legacy = Map.get(@legacy_weekly, params["rewards"], {"3", "hard"})
    count = if params["weekly_bonuses"] in ~w(0 1 2 3), do: params["weekly_bonuses"], else: elem(legacy, 0)
    timing = if params["weekly_when"] in ~w(always hard), do: params["weekly_when"], else: elem(legacy, 1)
    {count, timing}
  end

  def schedulable_teams, do: Teams.list_teams()

  def lineup_picks do
    teams = Teams.list_teams()
    md = get("mirror_dungeon") || %{}

    cycle = parse_team_picks(md["team_ids"], md["team_hooks"], md["team_modes"], md["team_searches"], teams)
    reserve = parse_team_picks(md["reserve_ids"], md["reserve_hooks"], md["reserve_modes"], md["reserve_searches"], teams)

    (cycle ++ reserve)
    |> Enum.filter(&(&1.hook && Enum.any?(teams, fn team -> team.id == &1.id end)))
    |> Enum.uniq_by(&{&1.id, &1.hook})
  end

  def mirror_dungeon_action do
    with %{} = params <- get("mirror_dungeon"),
         {:ok, action} <- mirror_dungeon_action(params, schedulable_teams()) do
      action
    else
      _ -> nil
    end
  end

  def luxcavation_action do
    with %{} = params <- get("luxcavation"),
         {:ok, action} <- luxcavation_action(params) do
      action
    else
      _ -> nil
    end
  end

  def mirror_dungeon_action(params, teams) do
    picks = parse_team_picks(params["team_ids"], params["team_hooks"], params["team_modes"], params["team_searches"], teams)
    start = parse_start_index(params["start_index"], picks)
    picks = Enum.drop(picks, start) ++ Enum.take(picks, start)

    with [_ | _] <- picks,
         {run_count, ""} <- Integer.parse(to_string(params["run_count"])),
         true <- run_count >= 0,
         {:ok, rewards} <- Map.fetch(@rewards, Map.get(params, "rewards", "none")) do
      {weekly_bonuses, weekly_when} = weekly_settings(params)

      config = %{
        rewards: rewards,
        weekly_bonuses: String.to_integer(weekly_bonuses),
        weekly_when: if(weekly_when == "hard", do: :hard_f1, else: :always),
        collect_enkephalin?: Map.get(params, "collect_enkephalin") == "true",
        collect_xp?: Map.get(params, "collect_xp") == "true",
        enkephalin_convert_count: AppSettings.enkephalin_convert_count()
      }

      {:ok, {:run_mirror_dungeon, picks, min(run_count, @max_md_runs), config}}
    else
      _ -> :error
    end
  end

  def advance_mirror_dungeon_start do
    with %{"team_ids" => [_ | _] = ids} = params <- get("mirror_dungeon") do
      start = parse_start_index(params["start_index"], ids)
      put("mirror_dungeon", Map.put(params, "start_index", to_string(rem(start + 1, length(ids)))))
    end
  end

  def luxcavation_action(params, day \\ LuxSchedule.today()) do
    with {:ok, exp_picks} <- parse_slot_picks(params["exp_team_ids"], params["exp_team_hooks"], LuxSchedule.exp_slot_count()),
         {:ok, thread_picks} <- parse_slot_picks(params["thread_team_ids"], params["thread_team_hooks"], LuxSchedule.thread_slot_count()),
         {exp_waves, ""} <- Integer.parse(to_string(params["exp_waves"])),
         {thread_waves, ""} <- Integer.parse(to_string(params["thread_waves"])),
         true <- exp_waves >= 0 and thread_waves >= 0,
         exp_team = Enum.at(exp_picks, parse_pin(params["exp_pin"], LuxSchedule.exp_slot_count()) || LuxSchedule.exp_slot(day)),
         thread_team = Enum.at(thread_picks, parse_pin(params["thread_pin"], LuxSchedule.thread_slot_count()) || day),
         true <- exp_team != nil or exp_waves == 0,
         true <- thread_team != nil or thread_waves == 0 do
      {:ok,
       {:run_luxcavation, %{exp: exp_team, thread: thread_team}, min(exp_waves, @max_exp_waves), min(thread_waves, @max_thread_waves),
        Map.get(params, "collect_xp") == "true", Map.get(params, "collect_enkephalin") == "true", AppSettings.enkephalin_convert_count()}}
    else
      _ -> :error
    end
  end

  def parse_pin(value, count) do
    case Integer.parse(to_string(value)) do
      {n, ""} when n >= 0 and n < count -> n
      _ -> nil
    end
  end

  def parse_slot_picks(ids, hooks, count) do
    ids = List.wrap(ids)
    hooks = List.wrap(hooks) ++ List.duplicate(nil, count)

    if length(ids) == count do
      {:ok,
       ids
       |> Enum.zip(hooks)
       |> Enum.map(fn {value, hook} ->
         case Integer.parse(to_string(value)) do
           {id, ""} -> %{id: id, hook: blank_to_nil(hook)}
           _ -> nil
         end
       end)}
    else
      :error
    end
  end

  def parse_start_index(value, team_ids) do
    case Integer.parse(to_string(value)) do
      {n, ""} when n >= 0 and n < length(team_ids) -> n
      _ -> 0
    end
  end

  def parse_team_picks(ids, hooks, modes, searches, teams, fallback \\ []) do
    ids = List.wrap(ids)
    hooks = List.wrap(hooks) ++ List.duplicate(nil, length(ids))
    modes = List.wrap(modes) ++ List.duplicate(nil, length(ids))
    searches = List.wrap(searches) ++ List.duplicate(nil, length(ids))

    ids
    |> Enum.zip(Enum.zip([hooks, modes, searches]))
    |> Enum.flat_map(fn {value, {hook, mode, search}} ->
      with {id, ""} <- Integer.parse(to_string(value)),
           %{} <- Enum.find(teams, &(&1.id == id)) do
        [%{id: id, hook: blank_to_nil(hook), mode: Resolver.parse_mode_override(mode), search: Resolver.parse_search_override(search)}]
      else
        _ -> []
      end
    end)
    |> case do
      [] -> fallback
      picks -> picks
    end
  end

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value
end
