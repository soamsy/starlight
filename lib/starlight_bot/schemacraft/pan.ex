defmodule StarlightBot.Schemacraft.Pan do
  @step 320
  @anchor_dx 125
  @anchor_dy 125
  @anchor_box 20
  @x_jitter 4
  @tolerance 40
  @click_y_min 111
  @click_y_max 869
  @window_y_max 1075
  @ranks %{up: 1, none: 0, down: -1}

  def step, do: @step

  def states, do: [:none, :up, :down]

  def offset(state), do: Map.fetch!(@ranks, state) * @step

  def displacement({x, y}, {hx, hy}), do: {x - hx, y - hy}

  def classify(dante_center, home) do
    {_dx, dy} = displacement(dante_center, home)

    cond do
      dy > @tolerance -> :up
      dy < -@tolerance -> :down
      true -> :none
    end
  end

  def direction(state, state), do: nil
  def direction(from, to), do: if(@ranks[to] > @ranks[from], do: :up, else: :down)

  def moved_the_wrong_way?(direction, moved_y) do
    expected = if direction == :up, do: 1, else: -1
    moved_y * expected < -@tolerance
  end

  def did_not_move?(moved_y), do: abs(moved_y) <= @tolerance

  def anchor({dx, dy}, rand \\ &:rand.uniform/0) do
    anchor_y = if dy - @anchor_dy < @click_y_min, do: dy + @anchor_dy, else: dy - @anchor_dy
    {dx + @anchor_dx + spread(@anchor_box, rand), anchor_y + spread(@anchor_box, rand)}
  end

  def drag(dante_center, direction, sign, rand \\ &:rand.uniform/0) do
    {start_x, start_y} = anchor(dante_center, rand)
    travel = sign * if(direction == :up, do: @step, else: -@step)
    stop_x = start_x + spread(2 * @x_jitter, rand)
    stop_y = (start_y + travel) |> max(5) |> min(@window_y_max)
    {{start_x, start_y}, {stop_x, stop_y}}
  end

  def clickable?({_x, y}), do: y >= @click_y_min and y <= @click_y_max

  def view_for({_x, y}, state, dy) do
    @ranks
    |> Map.keys()
    |> Enum.filter(fn candidate ->
      target_offset = if candidate == state, do: dy, else: offset(candidate)
      clickable?({0, y - dy + target_offset})
    end)
    |> Enum.min_by(&{abs(@ranks[&1] - @ranks[state]), if(&1 == :none, do: 0, else: 1)}, fn -> nil end)
  end

  defp spread(width, rand), do: (rand.() - 0.5) * width
end
