defmodule StarlightBot.Navigation.StopScreens do
  @key {__MODULE__, :screens}

  def set(screens) when is_list(screens), do: :persistent_term.put(@key, MapSet.new(screens))

  def clear, do: :persistent_term.put(@key, MapSet.new())

  def list, do: @key |> :persistent_term.get(MapSet.new()) |> MapSet.to_list()

  def hit?(screen), do: MapSet.member?(:persistent_term.get(@key, MapSet.new()), screen)
end
