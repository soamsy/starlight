defmodule StarlightBot.Navigation.DSL do
  @confirm_enter_rounds 5
  @confirm_steady_ms 130
  @confirm_steady_timeout_ms 1_500
  @confirm_gone_hold_ms 250
  @confirm_gone_window_ms 1_200

  defmacro __using__(_) do
    quote do
      import StarlightBot.Navigation.DSL
      Module.register_attribute(__MODULE__, :nav_screens, accumulate: true)
      Module.register_attribute(__MODULE__, :nav_transitions, accumulate: true)
      Module.register_attribute(__MODULE__, :nav_actions, accumulate: true)
      Module.register_attribute(__MODULE__, :current_screen_name, [])
      Module.register_attribute(__MODULE__, :current_transition_to, [])
      @before_compile StarlightBot.Navigation.DSL
    end
  end

  defmacro screen(name, opts, do: body) do
    identity = Keyword.fetch!(opts, :identity)
    refines = Keyword.get(opts, :refines)
    catch_all = Keyword.get(opts, :catch_all, false)
    settle = Keyword.get(opts, :settle, true)

    quote do
      @current_screen_name unquote(name)
      @nav_screens {unquote(name), unquote(identity), unquote(refines), unquote(catch_all), unquote(settle)}
      unquote(body)
    end
  end

  defmacro screen(name, do: body) do
    raise ArgumentError,
          "screen #{inspect(name)} requires `identity: hook_atom` option"
    _ = body
  end

  defmacro screen(name, opts) when is_list(opts) do
    identity = Keyword.fetch!(opts, :identity)
    refines = Keyword.get(opts, :refines)
    catch_all = Keyword.get(opts, :catch_all, false)
    settle = Keyword.get(opts, :settle, true)

    quote do
      @current_screen_name unquote(name)
      @nav_screens {unquote(name), unquote(identity), unquote(refines), unquote(catch_all), unquote(settle)}
    end
  end

  defmacro transition(opts, do: body) do
    to = Keyword.fetch!(opts, :to)
    name = Keyword.get(opts, :name, to)
    fun_name = :"__nav_transition_steps_#{:erlang.unique_integer([:positive, :monotonic])}__"

    quote do
      @current_transition_to unquote(to)
      defp unquote(fun_name)(), do: unquote(body)
      @nav_transitions {@current_screen_name, unquote(to), unquote(name), unquote(fun_name)}
    end
  end

  defmacro transition(opts) when is_list(opts) do
    {body, rest} = Keyword.pop(opts, :do)
    to = Keyword.fetch!(rest, :to)
    name = Keyword.get(rest, :name, to)
    fun_name = :"__nav_transition_steps_#{:erlang.unique_integer([:positive, :monotonic])}__"

    quote do
      @current_transition_to unquote(to)
      defp unquote(fun_name)(), do: unquote(body)
      @nav_transitions {@current_screen_name, unquote(to), unquote(name), unquote(fun_name)}
    end
  end

  defmacro action(name, do: body) do
    fun_name = :"__nav_action_steps_#{:erlang.unique_integer([:positive, :monotonic])}__"

    quote do
      defp unquote(fun_name)(), do: unquote(body)
      @nav_actions {@current_screen_name, unquote(name), unquote(fun_name)}
    end
  end

  @default_scroll_clicks 3

  def click(hook) when is_atom(hook), do: {:click, hook}

  def click(hook, []) when is_atom(hook), do: {:click, hook}
  def click(hook, opts) when is_atom(hook) and is_list(opts), do: {:click, hook, opts}

  def move_to(hook) when is_atom(hook), do: {:move_to, hook}

  def premove(hook) when is_atom(hook), do: {:premove, hook}
  def premove(hook, []) when is_atom(hook), do: {:premove, hook}
  def premove(hook, opts) when is_atom(hook) and is_list(opts), do: {:premove, hook, opts}

  def drag(hook, dx, dy, duration_ms \\ nil)
      when is_atom(hook) and is_number(dx) and is_number(dy) do
    {:drag, hook, dx, dy, duration_ms}
  end

  def scroll_down(clicks \\ @default_scroll_clicks) when is_number(clicks) do
    {:scroll, 0, clicks}
  end

  def scroll_up(clicks \\ @default_scroll_clicks) when is_number(clicks) do
    {:scroll, 0, -clicks}
  end

  def key(key) when is_atom(key), do: {:key, key}

  def type(text) when is_binary(text), do: {:type, text}

  def await(hook, opts \\ []) when is_atom(hook) or is_tuple(hook) do
    timeout = Keyword.get(opts, :timeout, 5_000)

    case Keyword.get(opts, :premove, true) do
      true -> {:await, hook, timeout}
      false -> {:await, hook, timeout, premove: false}
    end
  end

  def await_any(hooks, opts \\ []) when is_list(hooks) do
    {:await_any, hooks, Keyword.get(opts, :timeout, 5_000)}
  end

  def branch(clauses, opts \\ []) when is_list(clauses) do
    {default, checks} = Keyword.pop(clauses, :default, [])

    case Keyword.validate!(opts, [:wait])[:wait] do
      nil -> {:branch, checks, default}
      wait_ms when is_integer(wait_ms) and wait_ms > 0 -> {:branch, checks, default, wait_ms}
    end
  end

  def sleep(ms) when is_integer(ms), do: {:sleep, ms}

  def sleep_up_to(max_ms) when is_integer(max_ms) and max_ms >= 0, do: {:sleep_up_to, max_ms}

  def call(mod, fun, args \\ []) when is_atom(mod) and is_atom(fun) and is_list(args), do: {:call, {mod, fun, args}}

  def invoke(mod, fun, args \\ []) when is_atom(mod) and is_atom(fun) and is_list(args), do: {:invoke, {mod, fun, args}}

  def log(kind, text) when kind in [:ok, :info, :error] and is_binary(text), do: {:log, kind, text}

  def fail(reason), do: {:fail, reason}

  @spec hold(atom() | tuple(), integer(), keyword()) ::
          {:hold, atom() | tuple(), integer(), any(), any()}
  def hold(hook, hold_ms, opts \\ []) when (is_atom(hook) or is_tuple(hook)) and is_integer(hold_ms) do
    {:hold, hook, hold_ms, Keyword.get(opts, :within, 5_000), Keyword.get(opts, :else, [])}
  end

  def attempt(steps, opts) when is_list(steps) do
    case Keyword.fetch!(opts, :else) do
      fallback when is_list(fallback) -> {:attempt, steps, fallback}
      mfa -> {:attempt, steps, continuation(mfa)}
    end
  end

  def ensure(steps, cleanup) when is_list(steps) and is_list(cleanup), do: {:ensure, steps, cleanup}

  def mouse_down(button \\ :left), do: {:mouse_button, button, true}

  def mouse_up(button \\ :left), do: {:mouse_button, button, false}

  def result(value), do: {:__done__, value}

  def checkpoint, do: {:checkpoint}

  def capture(steps, opts) when is_list(steps), do: {:capture, steps, continuation(Keyword.fetch!(opts, :then))}

  def goto(from, to, opts \\ []) when is_atom(from) and is_atom(to),
    do: {:goto, from, to, continuation(Keyword.validate!(opts, [:then])[:then])}

  def locate_screen(opts \\ []) do
    opts = Keyword.validate!(opts, [:then, timeout: 31_500])
    {:locate_screen, opts[:timeout], continuation(opts[:then])}
  end

  defp continuation(nil), do: nil
  defp continuation({mod, fun, args} = mfa) when is_atom(mod) and is_atom(fun) and is_list(args), do: mfa

  def leave_screen(screen_name, opts \\ []) when is_atom(screen_name),
    do: {:leave_screen, screen_name, Keyword.get(opts, :timeout, 5_000)}

  def not_hook(hook), do: {:not, hook}

  def all_of(hooks) when is_list(hooks), do: {:all, hooks}

  def any_of(hooks) when is_list(hooks), do: {:any, hooks}

  def await_then_gone(hook, opts \\ [])
      when is_atom(hook) or is_tuple(hook) do
    appear_timeout = Keyword.get(opts, :appear_timeout, 5_000)
    gone_timeout = Keyword.get(opts, :gone_timeout, 30_000)

    [
      await(hook, timeout: appear_timeout),
      await(not_hook(hook), timeout: gone_timeout)
    ]
  end

  def loading(opts \\ []) do
    opts = Keyword.merge([appear_timeout: 10_000, gone_timeout: 20_000], opts)
    loading_hooks = any_of([:loading_stage_1, :loading_stage_2])
    gone = [await(not_hook(loading_hooks), timeout: opts[:gone_timeout])]

    [
      branch([{loading_hooks, gone}], wait: opts[:appear_timeout]),
      branch([{loading_hooks, gone}], wait: 600),
      sleep(400)
    ]
  end

  def retry_until(hook, steps, opts \\ [])
      when (is_atom(hook) or is_tuple(hook)) and is_list(steps) do
    timeout_ms = Keyword.get(opts, :timeout, 3_000)
    every_ms = Keyword.get(opts, :every, 400)
    tries = Keyword.get(opts, :tries)

    case {steps, Keyword.get(opts, :retry_if)} do
      {[_ | _], retry_if} when not is_nil(retry_if) ->
        {:retry_until, hook, steps, timeout_ms, every_ms, tries, retry_if}

      _ ->
        {:retry_until, hook, steps, timeout_ms, every_ms, tries}
    end
  end

  def retry_until_gone(hook, steps, opts \\ [])
      when (is_atom(hook) or is_tuple(hook)) and is_list(steps) do
    retry_until(not_hook(hook), steps, opts)
  end

  def wait_until(hook, opts \\ [])
      when is_atom(hook) or is_tuple(hook) do
    retry_until(hook, [], opts)
  end

  def reclick_until_gone(hook, opts \\ [])
      when is_atom(hook) or is_tuple(hook) do
    retry_until(not_hook(hook), [click(hook, missing: :ok)], opts)
  end

  @spec confirm(atom()) :: [
          {:sleep, integer()}
          | {:await, atom() | tuple(), any()}
          | {:await, atom() | tuple(), any(), [{any(), any()}, ...]}
          | {:retry_until, atom() | tuple(), maybe_improper_list(), any(), any(), any()}
          | {:retry_until, atom() | tuple(), nonempty_maybe_improper_list(), any(), any(), any(),
             any()},
          ...
        ]
  def confirm(hook, opts \\ []) when is_atom(hook) do
    steady_ms = Keyword.get(opts, :steady, @confirm_steady_ms)
    [await(hook, opts), hold(hook, steady_ms, within: @confirm_steady_timeout_ms), reclick_until_gone(hook, opts)]
  end

  def confirm_enter(hook, opts \\ []) when is_atom(hook) or is_tuple(hook) do
    steady_ms = Keyword.get(opts, :steady, @confirm_steady_ms)
    rounds = Keyword.get(opts, :rounds, @confirm_enter_rounds)
    gone_window_ms = Keyword.get(opts, :gone_window, @confirm_gone_window_ms)
    gone_hold_ms = Keyword.get(opts, :gone_hold, @confirm_gone_hold_ms)
    [await(hook, opts), hold(hook, steady_ms, within: @confirm_steady_timeout_ms) | enter_until_gone(hook, rounds, rounds, gone_hold_ms, gone_window_ms)]
  end

  defp enter_until_gone(hook, 0, total, _gone_hold_ms, _gone_window_ms) do
    [
      log(:error, "confirm_enter #{inspect(hook)}: still there after #{total} enter presses"),
      fail({:retry_exhausted, hook})
    ]
  end

  defp enter_until_gone(hook, rounds, total, gone_hold_ms, gone_window_ms) do
    still_there = [log(:info, "confirm_enter #{inspect(hook)}: still there, pressing enter again") | enter_until_gone(hook, rounds - 1, total, gone_hold_ms, gone_window_ms)]
    [key(:enter), hold(not_hook(hook), gone_hold_ms, within: gone_window_ms, else: still_there)]
  end

  defmacro retry_until_arrived(steps, opts \\ []) do
    quote do
      case StarlightBot.Navigation.Catalog.find_screen(@current_transition_to) do
        %StarlightBot.Navigation.Screen{identity_hook: hook} when not is_nil(hook) ->
          origin_identity =
            case StarlightBot.Navigation.Catalog.find_screen(@current_screen_name) do
              %StarlightBot.Navigation.Screen{identity_hook: origin} -> origin
              nil -> nil
            end

          StarlightBot.Navigation.DSL.retry_until(
            hook,
            unquote(steps),
            Keyword.put_new(unquote(opts), :retry_if, origin_identity)
          )

        _ ->
          raise ArgumentError,
                "retry_until_arrived: transition target #{inspect(@current_transition_to)} " <>
                  "has no identity hook to retry against"
      end
    end
  end

  defmacro reclick_until_arrived(hook, opts \\ []) do
    quote do
      StarlightBot.Navigation.DSL.retry_until_arrived(
        [StarlightBot.Navigation.DSL.click(unquote(hook))],
        unquote(opts)
      )
    end
  end

  defmacro repress_until_arrived(key, opts \\ []) do
    quote do
      StarlightBot.Navigation.DSL.retry_until_arrived(
        [StarlightBot.Navigation.DSL.key(unquote(key))],
        unquote(opts)
      )
    end
  end

  defmacro wait_until_arrived(opts \\ []) do
    quote do
      StarlightBot.Navigation.DSL.retry_until_arrived([], unquote(opts))
    end
  end

  defmacro __before_compile__(env) do
    raw_screens = Module.get_attribute(env.module, :nav_screens) |> Enum.reverse()
    raw_transitions = Module.get_attribute(env.module, :nav_transitions) |> Enum.reverse()
    raw_actions = Module.get_attribute(env.module, :nav_actions) |> Enum.reverse()

    screen_list =
      Macro.escape(
        Enum.map(raw_screens, fn {name, identity, refines, catch_all, settle} ->
          %StarlightBot.Navigation.Screen{
            name: name,
            identity_hook: identity,
            refines: refines,
            catch_all: catch_all,
            settle: settle
          }
        end)
      )

    raw_transitions
    |> Enum.group_by(fn {from, _to, name, _fun} -> {from, name} end)
    |> Enum.each(fn {{from, name}, group} ->
      if length(group) > 1 do
        raise CompileError,
          file: env.file,
          description:
            "screen #{inspect(from)} has #{length(group)} transitions named #{inspect(name)} — " <>
              "add `name:` to disambiguate multiple paths to the same screen"
      end
    end)

    transition_list =
      Enum.map(raw_transitions, fn {from, to, name, fun_name} ->
        quote do
          %StarlightBot.Navigation.Transition{
            from: unquote(from),
            to: unquote(to),
            name: unquote(name),
            steps: unquote(fun_name)()
          }
        end
      end)

    action_list =
      Enum.map(raw_actions, fn {screen, name, fun_name} ->
        quote do
          %StarlightBot.Navigation.Action{
            screen: unquote(screen),
            name: unquote(name),
            steps: unquote(fun_name)()
          }
        end
      end)

    quote do
      def __nav_screens__, do: unquote(screen_list)
      def __nav_transitions__, do: unquote(transition_list)
      def __nav_actions__, do: unquote(action_list)
    end
  end
end
