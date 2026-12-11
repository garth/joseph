defmodule JosephWeb.Router do
  use JosephWeb, :router

  import JosephWeb.Auth, only: [fetch_device: 2, require_device: 2, redirect_if_logged_in: 2]

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {JosephWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug :fetch_device
  end

  pipeline :api do
    plug :accepts, ["json"]
  end

  # Logging in.
  scope "/", JosephWeb do
    pipe_through [:browser, :redirect_if_logged_in]

    get "/login", LoginController, :new
    post "/login", LoginController, :create
    get "/login/link/:token", LoginController, :link
    post "/login/link", LoginController, :redeem
    post "/login/code", LoginController, :code
  end

  # Everything else needs a logged-in device.
  scope "/", JosephWeb do
    pipe_through [:browser, :require_device]

    delete "/logout", LoginController, :delete
    get "/files/:session_id/*path", FilesController, :show
    get "/uploads/:id/:name", UploadsController, :show

    live_session :device,
      on_mount: [
        {JosephWeb.Auth, :require_device},
        JosephWeb.DictationHook,
        JosephWeb.NextScheduleComponent
      ] do
      live "/", DashboardLive
      live "/sessions/:id", SessionLive
      live "/settings", SettingsLive
      live "/schedules", SchedulesLive
      live "/memory", MemoryLive
    end
  end

  # Enable LiveDashboard in development
  if Application.compile_env(:joseph, :dev_routes) do
    # If you want to use the LiveDashboard in production, you should put
    # it behind authentication and allow only admins to access it.
    # If your application does not have an admins-only section yet,
    # you can use Plug.BasicAuth to set up some basic authentication
    # as long as you are also using SSL (which you should anyway).
    import Phoenix.LiveDashboard.Router

    scope "/dev" do
      pipe_through :browser

      live_dashboard "/dashboard", metrics: JosephWeb.Telemetry
    end
  end
end
