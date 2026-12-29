defmodule StarlightBotWeb.Router do
  use StarlightBotWeb, :router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {StarlightBotWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
  end

  scope "/", StarlightBotWeb do
    pipe_through :browser

    live_session :default, on_mount: StarlightBotWeb.Live.PageHook do
      live "/", Live.RunnerLive
      live "/hooks", Live.HookEditorLive
      live "/battle", Live.BattleInspectorLive
      live "/battle/history", Live.BattleHistoryLive
      live "/events", Live.EventInspectorLive
      live "/dungeon", Live.DungeonInspectorLive
      live "/gift-inspector", Live.GiftInspectorLive
      live "/theme-packs", Live.ThemePackInspectorLive
      live "/teams", Live.TeamEditorLive
      live "/luxcavation", Live.RunnerLive, :luxcavation
      live "/mirror-dungeon", Live.RunnerLive, :mirror_dungeon
      live "/schemacraft", Live.RunnerLive, :schemacraft
      live "/shop-runner", Live.ShopRunnerLive
      live "/rewards", Live.RewardsLive
      live "/log", Live.LogLive
      live "/data", Live.DataLive
      live "/screens", Live.ScreensLive
      live "/hd-scan", Live.HdScanLive
      live "/tier-list", Live.TierListLive
      live "/linux-checks", Live.LinuxChecksLive
      live "/windows-checks", Live.LinuxChecksLive, :windows
    end
  end

  scope "/", StarlightBotWeb do
    get "/hooks/names.json", HookNamesController, :index
    get "/hooks/:name/thumb.png", HookThumbController, :show
    get "/failures/:name", FailureShotController, :show
    get "/stream/frame.jpg", GameFrameController, :show
  end

  if Mix.env() == :dev do
    pipeline :dev_log do
      plug :accepts, ["json"]
    end

    scope "/dev", StarlightBotWeb do
      pipe_through :browser

      live_session :dev_perf do
        live "/perf", Live.PerfLive
      end
    end

    scope "/dev", StarlightBotWeb do
      pipe_through :dev_log
      post "/js-log", DevLogController, :log
      post "/perf", DevLogController, :perf
    end
  end
end
