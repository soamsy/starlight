defmodule StarlightBotWeb.Live.ScreensLive do
  use StarlightBotWeb, :live_view
  alias StarlightBot.Data
  alias StarlightBot.Navigation.{Catalog, StopScreens}

  @impl true
  def mount(_params, _session, socket) do
    if Data.authoring?() do
      {:ok, socket |> assign(:available, available()) |> assign(:previews, previews()) |> assign(:badges, badges()) |> assign(:stops, StopScreens.list() |> Enum.sort())}
    else
      {:ok, push_navigate(socket, to: ~p"/")}
    end
  end

  @impl true
  def handle_event("add", %{"screen" => name}, socket) do
    case Enum.find(socket.assigns.available, &(Atom.to_string(&1) == name)) do
      nil -> {:noreply, socket}
      screen -> {:noreply, update_stops(socket, [screen | StopScreens.list()])}
    end
  end

  def handle_event("remove", %{"screen" => name}, socket) do
    {:noreply, update_stops(socket, Enum.reject(StopScreens.list(), &(Atom.to_string(&1) == name)))}
  end

  def handle_event("clear", _params, socket), do: {:noreply, update_stops(socket, [])}

  defp update_stops(socket, screens) do
    StopScreens.set(screens)
    assign(socket, :stops, StopScreens.list() |> Enum.sort())
  end

  defp previews do
    Catalog.all_screens()
    |> Enum.flat_map(fn screen ->
      case first_hook(screen.identity_hook) do
        nil -> []
        hook -> [{screen.name, hook}]
      end
    end)
    |> Map.new()
  end

  defp badges do
    for %{identity_hook: nil} = screen <- Catalog.all_screens(), into: %{} do
      {screen.name, if(screen.catch_all, do: "any", else: "no hook")}
    end
  end

  defp first_hook(hook) when is_atom(hook), do: hook
  defp first_hook({:not, _}), do: nil
  defp first_hook({kind, specs}) when kind in [:all, :any], do: Enum.find_value(specs, &first_hook/1)

  defp available, do: Catalog.all_screens() |> Enum.map(& &1.name) |> Enum.uniq() |> Enum.sort()
end
