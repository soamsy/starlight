defmodule StarlightBotWeb.Live.TierListLive do
  use StarlightBotWeb, :live_view

  alias StarlightBot.{Data, SinnerProfiles, TierList}

  @impl true
  def mount(_params, _session, socket) do
    profiles = Enum.filter(SinnerProfiles.list(), &(&1.source == :base))

    {:ok,
     socket
     |> assign(:page_title, "Schemacraft Tier List")
     |> assign(:editable, Data.authoring?())
     |> assign(:profiles, Map.new(profiles, &{&1.id, &1}))
     |> assign(:profile_order, Enum.map(profiles, & &1.id))
     |> assign(:selected, MapSet.new())
     |> assign(:anchor, nil)
     |> assign(:search, "")
     |> load()}
  end

  @impl true
  def handle_event(event, _params, %{assigns: %{editable: false}} = socket)
      when event in ~w(toggle clear_selection move add_tier rename_tier move_tier delete_tier),
      do: {:noreply, socket}

  def handle_event("toggle", %{"id" => id} = params, socket) do
    id = String.to_integer(id)
    %{selected: selected, anchor: anchor} = socket.assigns
    additive = params["ctrlKey"] == true or params["metaKey"] == true

    {selected, anchor} =
      cond do
        params["shiftKey"] == true and anchor != nil ->
          order = display_order(socket.assigns)
          from = Enum.find_index(order, &(&1 == anchor))
          to = Enum.find_index(order, &(&1 == id))
          range = order |> Enum.slice(min(from, to)..max(from, to)) |> MapSet.new()
          {MapSet.union(selected, range), anchor}

        additive ->
          {if(MapSet.member?(selected, id), do: MapSet.delete(selected, id), else: MapSet.put(selected, id)), id}

        selected == MapSet.new([id]) ->
          {MapSet.new(), nil}

        true ->
          {MapSet.new([id]), id}
      end

    {:noreply, socket |> assign(:selected, selected) |> assign(:anchor, anchor)}
  end

  def handle_event("search", %{"q" => q}, socket) do
    socket = assign(socket, :search, q)
    visible = socket.assigns |> display_order() |> MapSet.new()
    selected = MapSet.intersection(socket.assigns.selected, visible)
    anchor = if MapSet.member?(selected, socket.assigns.anchor), do: socket.assigns.anchor
    {:noreply, socket |> assign(:selected, selected) |> assign(:anchor, anchor)}
  end

  def handle_event("clear_selection", _, socket), do: {:noreply, socket |> assign(:selected, MapSet.new()) |> assign(:anchor, nil)}

  def handle_event("move", %{"ids" => ids, "tier" => tier, "before" => before}, socket) do
    ids = Enum.map(ids, &String.to_integer/1)
    tier_id = if tier == "unranked", do: nil, else: String.to_integer(tier)
    before_id = if before in [nil, ""], do: nil, else: String.to_integer(before)
    TierList.move_profiles(ids, tier_id, before_id)
    {:noreply, socket |> assign(:selected, MapSet.new()) |> assign(:anchor, nil) |> load()}
  end

  def handle_event("add_tier", _, socket) do
    TierList.add_tier("New tier")
    {:noreply, load(socket)}
  end

  def handle_event("rename_tier", %{"id" => id, "value" => value}, socket) do
    case String.trim(value) do
      "" -> :ok
      name -> TierList.rename_tier(String.to_integer(id), name)
    end

    {:noreply, load(socket)}
  end

  def handle_event("move_tier", %{"id" => id, "dir" => dir}, socket) when dir in ["up", "down"] do
    TierList.move_tier(String.to_integer(id), String.to_existing_atom(dir))
    {:noreply, load(socket)}
  end

  def handle_event("delete_tier", %{"id" => id}, socket) do
    TierList.delete_tier(String.to_integer(id))
    {:noreply, load(socket)}
  end

  defp load(socket) do
    placements = TierList.placements()
    placed = placements |> Map.values() |> List.flatten() |> MapSet.new()

    socket
    |> assign(:tiers, TierList.tiers())
    |> assign(:placements, placements)
    |> assign(:unranked, Enum.reject(socket.assigns.profile_order, &MapSet.member?(placed, &1)))
  end

  defp display_order(%{tiers: tiers, placements: placements, unranked: unranked} = assigns) do
    Enum.flat_map(tiers, &ids_in(assigns, placements, &1.id)) ++ visible(assigns, unranked)
  end

  defp ids_in(assigns, placements, tier_id), do: visible(assigns, Map.get(placements, tier_id, []))

  defp visible(%{search: search, profiles: profiles}, ids) do
    terms = search |> String.downcase() |> String.split()
    Enum.filter(ids, &matches?(profiles[&1], terms))
  end

  defp matches?(_profile, []), do: true

  defp matches?(profile, terms) do
    haystack =
      [profile.name, profile.name_en, profile.sinner && String.replace(profile.sinner, "_", " ")]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(" ")
      |> String.downcase()

    Enum.all?(terms, &String.contains?(haystack, &1))
  end

  defp image_src(%{hd_locator_hook: hook}) when is_binary(hook) and hook != "", do: ~p"/hooks/#{hook}/thumb.png"
  defp image_src(%{sinner: sinner}) when is_binary(sinner), do: SinnerProfiles.icon(sinner)
  defp image_src(_), do: nil

  defp selected_names(profiles, selected) do
    selected |> Enum.map(&profiles[&1].name) |> Enum.sort()
  end

  attr :profile, :map, required: true
  attr :selected, :boolean, required: true
  attr :editable, :boolean, required: true

  defp profile_tile(assigns) do
    ~H"""
    <button type="button" draggable={to_string(@editable)} data-profile={@profile.id}
            title={@profile.name}
            class={["size-14 shrink-0 overflow-hidden rounded border-2 bg-base-300 p-0", if(@editable, do: "cursor-grab", else: "cursor-default"),
                    if(@selected, do: "border-primary ring-2 ring-primary", else: "border-transparent")]}>
      <img :if={image_src(@profile)} src={image_src(@profile)} draggable="false" loading="lazy" class="size-full object-cover pointer-events-none" />
    </button>
    """
  end

  attr :zone, :string, required: true
  attr :ids, :list, required: true
  attr :profiles, :map, required: true
  attr :selected, :any, required: true
  attr :editable, :boolean, required: true

  defp tile_zone(assigns) do
    ~H"""
    <div data-tier-drop={@zone} class="flex min-h-16 flex-1 flex-wrap content-start gap-1 p-1">
      <.profile_tile :for={id <- @ids} profile={@profiles[id]} selected={MapSet.member?(@selected, id)} editable={@editable} />
    </div>
    """
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="flex h-full flex-col gap-3 overflow-hidden">
      <div class="flex shrink-0 flex-wrap items-center gap-3">
        <div class="text-2xl font-bold tracking-wide">Schemacraft Tier List</div>
        <button :if={@editable} phx-click="add_tier" class="btn btn-sm btn-primary">
          <.icon name="lucide-plus" class="size-4" /> Add tier
        </button>
        <form phx-change="search" phx-submit="search" class="relative">
          <.icon name="lucide-search" class="absolute left-2 top-1/2 size-4 -translate-y-1/2 text-base-content/50" />
          <input type="search" name="q" value={@search} phx-debounce="150" autocomplete="off" placeholder="Filter by sinner or name"
                 class="input input-sm input-bordered w-64 pl-8" />
        </form>
        <button :if={MapSet.size(@selected) > 0} phx-click="clear_selection" class="btn btn-sm btn-ghost">
          <.icon name="lucide-x" class="size-4" /> Clear selection
        </button>
      </div>

      <div class="min-h-6 shrink-0 text-sm text-base-content/70">
        <span :if={not @editable}>Read only. Tier edits are only available in authoring mode.</span>
        <span :if={@editable and MapSet.size(@selected) == 0}>Click to select. Ctrl-click toggles, shift-click adds a range. Drag any selected profile to move the whole selection.</span>
        <span :if={MapSet.size(@selected) > 0}>
          <span class="font-semibold">{MapSet.size(@selected)} selected:</span>
          {Enum.join(selected_names(@profiles, @selected), ", ")}
        </span>
      </div>

      <div id="tier-list" phx-hook={@editable && "TierList"} class="flex min-h-0 flex-1 flex-col gap-2 overflow-y-auto">
        <div :for={{tier, index} <- Enum.with_index(@tiers)} class="flex rounded border border-base-300 bg-base-200">
          <div class="flex w-40 shrink-0 flex-col justify-between gap-1 rounded-l bg-base-300 p-2">
            <input type="text" value={tier.name} readonly={not @editable} phx-blur="rename_tier" phx-value-id={tier.id}
                   phx-keydown="rename_tier" phx-key="Enter"
                   class="input input-sm input-bordered w-full font-bold" />
            <div :if={@editable} class="flex gap-1">
              <button phx-click="move_tier" phx-value-id={tier.id} phx-value-dir="up" disabled={index == 0} class="btn btn-xs btn-ghost btn-square">
                <.icon name="lucide-arrow-up" class="size-4" />
              </button>
              <button phx-click="move_tier" phx-value-id={tier.id} phx-value-dir="down" disabled={index == length(@tiers) - 1} class="btn btn-xs btn-ghost btn-square">
                <.icon name="lucide-arrow-down" class="size-4" />
              </button>
              <button phx-click="delete_tier" phx-value-id={tier.id} data-confirm={"Delete tier #{tier.name}? Its profiles go back to unranked."} class="btn btn-xs btn-ghost btn-square text-error">
                <.icon name="lucide-trash-2" class="size-4" />
              </button>
            </div>
          </div>
          <.tile_zone zone={to_string(tier.id)} ids={ids_in(assigns, @placements, tier.id)} profiles={@profiles} selected={@selected} editable={@editable} />
        </div>

        <div class="flex rounded border border-dashed border-base-300">
          <div class="flex w-40 shrink-0 items-center rounded-l bg-base-300/50 p-2 text-sm font-semibold">
            Unranked ({length(@unranked)})
          </div>
          <.tile_zone zone="unranked" ids={visible(assigns, @unranked)} profiles={@profiles} selected={@selected} editable={@editable} />
        </div>
      </div>
    </div>
    """
  end
end
