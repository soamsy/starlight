defmodule StarlightBotWeb.Components.SchemacraftPanel do
  use StarlightBotWeb, :html

  alias StarlightBot.Schemacraft.{Scoring, Tiers}
  alias StarlightBot.SinnerProfiles
  alias StarlightBotWeb.Components.WindowGate

  attr :phase, :atom, required: true
  attr :pause_requested, :boolean, required: true
  attr :other_running?, :boolean, required: true
  attr :run_kind, :atom, default: nil
  attr :countdown, :integer, default: nil
  attr :gate, :atom, required: true
  attr :busy, :string, default: nil
  attr :sc_runs, :integer, default: 1

  def controls(assigns) do
    ~H"""
    <div class="flex flex-col gap-3">
      <span :if={@other_running?} class="text-xs text-warning">{StarlightBotWeb.Live.RunnerLive.other_running_notice(@run_kind)}</span>

      <form id="sc-runs-form" phx-change="sc_runs" class="flex items-center gap-2">
        <label for="sc-runs-input" class="text-xs text-base-content/60">Runs</label>
        <input id="sc-runs-input" type="number" name="sc_runs" min="1" max={StarlightBot.RunnerForms.max_sc_runs()} data-clamp value={@sc_runs} disabled={@phase != :idle} class="input input-sm input-bordered w-20 font-mono" />
      </form>

      <%= if @phase == :paused and not @other_running? do %>
        <button type="button" phx-click="resume" disabled={@countdown != nil or @gate == :resize} class="btn btn-warning btn-sm">Resume</button>
        <WindowGate.gate_button gate={@gate} busy={@busy} />
      <% else %>
        <WindowGate.gate_button :if={@gate != :ready} gate={@gate} busy={@busy} disabled={@phase != :idle or @countdown != nil or @other_running?} />
        <button
          :if={@gate == :ready}
          type="button"
          phx-click="run_schemacraft"
          disabled={@phase != :idle or @countdown != nil or @other_running?}
          class="btn btn-primary btn-sm">
          Start
        </button>
      <% end %>

      <button :if={@phase == :running and not @other_running?} type="button" phx-click="pause" disabled={@pause_requested} class="btn btn-warning btn-outline btn-sm">
        {if @pause_requested, do: "Pausing…", else: "Pause"}
      </button>

      <button :if={@phase != :idle and not @other_running?} type="button" phx-click="cancel" class="btn btn-ghost btn-sm btn-error">Cancel</button>

      <p class="text-xs text-base-content/50">
        Failures pause the run in place with its memory intact. Fix or add the screen, then Resume.
      </p>
    </div>
    """
  end

  attr :sc, :any, default: nil

  def memory(assigns) do
    assigns = assign(assigns, :cap, assigns.sc && Scoring.cap(assigns.sc.floor))

    ~H"""
    <div class="shrink-0 rounded-xl bg-base-200 p-3 flex flex-col gap-3 max-h-[28rem] overflow-y-auto">
      <div class="flex items-center justify-between gap-2">
        <span class="text-xs font-semibold text-base-content/50 uppercase tracking-wide">Schemacraft run memory</span>
        <span :if={@sc} class="text-xs text-base-content/60 truncate">{@sc.stage}</span>
      </div>

      <div :if={@sc == nil} class="text-xs text-base-content/40">No run in progress. Memory appears once a run starts.</div>

      <div :if={@sc} class="grid grid-cols-2 gap-3 xl:grid-cols-3">
        <div class="flex flex-col gap-1">
          <div class="flex flex-wrap gap-1">
            <span class="badge badge-accent font-mono">Run {@sc.runs_done + 1}/{@sc.runs_total}</span>
            <span class="badge badge-primary font-mono">Schema {@sc.floor}</span>
            <span class="badge badge-ghost font-mono">Roll {@sc.roll || "-"}</span>
            <span class="badge badge-ghost font-mono">Rolls used {@sc.rolls_used}</span>
            <span class="badge badge-ghost font-mono">Battles {@sc.battles}</span>
            <span class="badge badge-ghost font-mono">Team {length(@sc.sinners)}/{@cap}</span>
            <span :if={@sc.next_battle == :boss} class="badge badge-error font-mono">Boss next</span>
            <span :if={@sc.floor_bump_locked?} class="badge badge-ghost font-mono">Bump locked</span>
          </div>
          <div :if={@sc.pack} class="text-xs text-base-content/60">Pack: {@sc.pack.identity} identity, {@sc.pack.ego} ego</div>
          <div :if={@sc.slivers != %{}} class="text-xs text-base-content/60">
            Slivers: {Enum.map_join(@sc.slivers, ", ", fn {sinner, count} -> "#{SinnerProfiles.label(sinner)} #{count}" end)}
          </div>
        </div>

        <div class="flex flex-col gap-0.5 min-w-0">
          <span class="text-[11px] font-semibold text-base-content/50 uppercase">Team</span>
          <div :if={@sc.sinners == []} class="text-xs text-base-content/40">Unknown until the first team select scan</div>
          <div :for={s <- sorted_team(@sc.sinners)} class="flex items-center justify-between gap-2 text-xs">
            <span class="flex items-center gap-1.5 min-w-0"><img :if={portrait_src(s)} src={portrait_src(s)} class="size-7 rounded object-cover shrink-0" /><span class="truncate"><span class="font-semibold">{SinnerProfiles.label(s.sinner)}</span> <span class="text-base-content/60">{s.name}</span></span></span>
            <span class="flex items-center gap-1 shrink-0">
              <span :if={s[:tier]} class={["badge badge-sm font-mono", tier_class(s[:tier])]}>{s[:tier]}</span>
              <span class={["badge badge-sm font-mono", uptie_class(s.uptie)]}>UT{s.uptie}</span>
              <span :if={Map.get(@sc.slivers, s.sinner, 0) > 0} class="badge badge-sm border-0 bg-emerald-500 text-black font-mono">SL{Map.get(@sc.slivers, s.sinner)}</span>
            </span>
          </div>
        </div>

        <div class="flex flex-col gap-1 min-w-0">
          <span class="text-[11px] font-semibold text-base-content/50 uppercase">Map (dante {inspect(@sc.graph.dante)})</span>
          <.map_grid graph={@sc.graph} entering={@sc.pending_cell} />
        </div>
      </div>
    </div>
    """
  end

  attr :graph, :map, required: true
  attr :entering, :any, default: nil

  defp map_grid(assigns) do
    cells = Map.keys(assigns.graph.nodes) ++ [assigns.graph.dante] ++ List.wrap(assigns.entering)
    {xs, ys} = {Enum.map(cells, &elem(&1, 0)), Enum.map(cells, &elem(&1, 1))}
    {x0, x1, y0, y1} = {Enum.min(xs), Enum.max(xs), Enum.min(ys), Enum.max(ys)}
    assigns = assign(assigns, x0: x0, x1: x1, y0: y0, y1: y1, cols: x1 - x0 + 1)

    ~H"""
    <div class="grid gap-0.5 w-fit" style={"grid-template-columns: repeat(#{@cols}, 1.1rem)"}>
      <%= for y <- @y0..@y1, x <- @x0..@x1 do %>
        <% kind = Map.get(@graph.nodes, {x, y}) %>
        <div class={["tooltip tooltip-top hover:before:delay-1000 hover:after:delay-1000 size-[1.1rem] rounded-sm flex items-center justify-center", node_class(kind), {x, y} == @graph.dante && "ring-2 ring-primary", {x, y} == @entering && "outline outline-2 outline-dashed outline-primary"]} data-tip={node_label({x, y}, kind, @graph.dante, @entering)}>
          <.icon :if={{x, y} == @graph.dante} name="lucide-filled-circle" class="size-2 text-primary" />
        </div>
      <% end %>
    </div>
    """
  end

  defp node_label(cell, _kind, cell, _entering), do: "Dante #{inspect(cell)}"
  defp node_label(cell, kind, _dante, cell), do: "Entering #{kind_name(kind)} #{inspect(cell)}"
  defp node_label(cell, kind, _dante, _entering), do: "#{kind_name(kind)} #{inspect(cell)}"

  defp kind_name(nil), do: "Unseen"
  defp kind_name(:clear), do: "Visited"
  defp kind_name(:encounter), do: "Battle"
  defp kind_name(kind), do: kind |> Atom.to_string() |> String.capitalize()

  defp node_class(nil), do: "bg-base-300/40"
  defp node_class(:clear), do: "bg-base-content/20"
  defp node_class(:encounter), do: "bg-warning"
  defp node_class(:elite), do: "bg-orange-500"
  defp node_class(:boss), do: "bg-error"
  defp node_class(:respite), do: "bg-success"
  defp node_class(:event), do: "bg-secondary"
  defp node_class(:temptation), do: "bg-pink-500"
  defp node_class(_), do: "bg-base-300"

  defp portrait_src(%{uptie: uptie} = s) do
    portraits = portraits(s[:profile_id])
    {first, second} = if (uptie || 1) >= 3, do: {portraits.uptie, portraits.base}, else: {portraits.base, portraits.uptie}

    case Enum.find([first, second], &(is_binary(&1) and &1 != "")) do
      nil -> if s[:sinner], do: SinnerProfiles.icon(s.sinner)
      hook -> "/hooks/#{hook}/thumb.png"
    end
  end

  defp portraits(profile_id) do
    table =
      case :persistent_term.get({__MODULE__, :portraits}, nil) do
        nil ->
          built = Map.new(SinnerProfiles.list(), &{&1.id, %{uptie: &1.locator_hook, base: &1.base_locator_hook}})
          :persistent_term.put({__MODULE__, :portraits}, built)
          built

        cached ->
          cached
      end

    Map.get(table, profile_id, %{uptie: nil, base: nil})
  end

  defp sorted_team(sinners) do
    tiers = Tiers.load()
    Enum.sort_by(sinners, fn s -> {Tiers.sort_key(tiers, s[:profile_id]), -(s.uptie || 1)} end)
  end

  defp tier_class("S"), do: "border-0 bg-red-500 text-white"
  defp tier_class("A"), do: "border-0 bg-orange-500 text-white"
  defp tier_class("B"), do: "border-0 bg-amber-400 text-black"
  defp tier_class("C"), do: "border-0 bg-lime-400 text-black"
  defp tier_class("D"), do: "border-0 bg-green-500 text-white"
  defp tier_class("E"), do: "border-0 bg-teal-500 text-white"
  defp tier_class("F"), do: "border-0 bg-sky-500 text-white"
  defp tier_class("G"), do: "border-0 bg-blue-600 text-white"
  defp tier_class("H"), do: "border-0 bg-violet-500 text-white"
  defp tier_class("I"), do: "border-0 bg-zinc-500 text-white"
  defp tier_class(_tier), do: "border-0 bg-zinc-700 text-white"

  defp uptie_class(1), do: "border-0 bg-zinc-500 text-white"
  defp uptie_class(2), do: "border-0 bg-cyan-500 text-black"
  defp uptie_class(3), do: "border-0 bg-fuchsia-500 text-white"
  defp uptie_class(4), do: "border-0 bg-yellow-400 text-black"
  defp uptie_class(_uptie), do: "border-0 bg-zinc-700 text-white"
end
