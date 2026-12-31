defmodule JosephWeb.Router do
  use JosephWeb, :router

  import JosephWeb.Auth,
    only: [
      fetch_device: 2,
      require_device: 2,
      redirect_if_logged_in: 2,
      secure_cookie: 2,
      renew_cookie: 2
    ]

  import Phoenix.LiveDashboard.Router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {JosephWeb.Layouts, :root}
    plug :protect_from_forgery
    # No page may use the camera but the login page, which says so itself
    # (JosephWeb.LoginController) for its QR scanner.
    plug :put_secure_browser_headers, %{"permissions-policy" => "camera=()"}
    plug :fetch_device
    plug :secure_cookie
    plug :renew_cookie
  end

  # The document viewer fetches JSON from the app's own pages, and a page
  # that reads aloud posts JSON for its speech. It has what
  # :browser gives a response (the session, the login check, the browser
  # headers and the forgery check for anything but a read), with JSON as
  # well as HTML accepted, so a fetch may say it wants JSON.
  pipeline :browser_json do
    plug :accepts, ["json", "html"]
    plug :fetch_session
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug :fetch_device
  end

  # A widget's picture, which a browser asks for with image types in
  # Accept. It has what :browser gives a response but the HTML-only
  # `accepts`, which would answer such a request 406.
  pipeline :browser_media do
    plug :fetch_session
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug :fetch_device
  end

  pipeline :api do
    plug :accepts, ["json"]
  end

  # The Android app's own websocket (JosephWeb.AppSocket). It goes through
  # no pipeline: a browser is refused, and the app proves who it is with
  # its key once the websocket is open, so there is no session to fetch
  # and no forgery token to check.
  scope "/app", JosephWeb do
    get "/socket", AppSocketController, :connect
  end

  # The page of a login link has the token in its address. The endpoint
  # sets the headers that keep it from being stored or sent on
  # (JosephWeb.Endpoint), which `put_secure_browser_headers` leaves alone.
  scope "/login/link", JosephWeb do
    pipe_through [:browser, :redirect_if_logged_in]

    get "/:token", LoginController, :link
    post "/", LoginController, :redeem
  end

  # Logging in.
  scope "/", JosephWeb do
    pipe_through [:browser, :redirect_if_logged_in]

    get "/login", LoginController, :new
    post "/login", LoginController, :create
    post "/login/code", LoginController, :code
  end

  # Everything else needs a logged-in device.
  scope "/", JosephWeb do
    pipe_through [:browser, :require_device]

    delete "/logout", LoginController, :delete
    # Asked for by a page that stays open (assets/js/keep_login.js).
    # :browser is what renews the cookie. A POST, since it is use of the
    # device that the user does not see, and only a page of the app's own
    # may ask for it.
    post "/login/renew", LoginController, :renew
    get "/files/:session_id/*path", FilesController, :show
    get "/uploads/:id/:name", UploadsController, :show
    # Pages that became overlays: each old address opens its overlay over
    # the dashboard. A conversation is still read at /history/<number>.
    get "/usage", RetiredPageController, :usage
    get "/history", RetiredPageController, :history
    get "/settings", RetiredPageController, :settings
    get "/schedules", RetiredPageController, :schedules
    get "/memory", RetiredPageController, :memory
    # Links that open a workspace in the editor (Joseph.Editor). The
    # editor itself is under /vscode, served by JosephWeb.EditorProxy in
    # the endpoint.
    get "/code/repo/:name", EditorController, :repo
    get "/code/:id", EditorController, :workspace

    live_session :device,
      on_mount: [
        {JosephWeb.Auth, :require_device},
        JosephWeb.StalePage,
        JosephWeb.UsageComponent,
        JosephWeb.DictationHook,
        JosephWeb.WidgetsComponent,
        JosephWeb.WorkspacesComponent,
        JosephWeb.HistoryComponent,
        JosephWeb.MemoryComponent,
        JosephWeb.SettingsComponent,
        JosephWeb.SchedulesComponent,
        JosephWeb.NextScheduleComponent,
        JosephWeb.ServerStatusComponent
      ] do
      live "/", DashboardLive
      live "/sessions/:id", SessionLive
      live "/history/:number", HistoryLive
    end
  end

  scope "/", JosephWeb do
    pipe_through [:browser_media, :require_device]

    get "/widgets/:id/images/:name", WidgetImageController, :show
    get "/workspace-icons/:kind/*name", WorkspaceIconController, :show
  end

  scope "/", JosephWeb do
    pipe_through [:browser_json, :require_device]

    get "/documents/:session_id/*path", DocumentController, :show
    # Its parameters are the words of the conversation, so no log has them.
    post "/speech", SpeechController, :create, log: false
  end

  # LiveDashboard, in every environment, for a look into the running
  # server. It sits behind the device login twice over: the plug for the
  # first request and the `on_mount` for the LiveView socket. Nothing on it
  # runs code: killing a process is off (`allow_destructive_actions`), the
  # request logger page is off, and no environment variables are shown.
  # The OS Data page reads :os_mon, and Ecto Stats runs the fixed, read-only
  # queries of ecto_sqlite3_extras on Joseph.Repo: sizes of tables and
  # indexes, PRAGMA values and an integrity check. Nothing typed on the
  # page reaches the SQL.
  scope "/" do
    pipe_through [:browser, :require_device]

    live_dashboard "/dashboard/live",
      metrics: JosephWeb.Telemetry,
      ecto_repos: [Joseph.Repo],
      on_mount: [{JosephWeb.Auth, :device_only}],
      live_session_name: :live_dashboard,
      home_app: {"Joseph", :joseph},
      request_logger: false,
      allow_destructive_actions: false
  end
end
