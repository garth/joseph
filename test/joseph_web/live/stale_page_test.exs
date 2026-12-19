defmodule JosephWeb.StalePageTest do
  # A page loaded before an update reconnects with its old app.js, which
  # has none of the update's hooks, so it is loaded again in full.
  # Not async: it puts a cache manifest into the endpoint's config.
  use JosephWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias JosephWeb.StalePage

  @latest %{
    "js/app.js" => "js/app-407b1d40dc5976499618173451765206.js",
    "css/app.css" => "css/app-1f0c3d5e2b6a4978c0d1e2f3a4b5c6d7.css"
  }

  setup do
    before = JosephWeb.Endpoint.config(:cache_static_manifest_latest)
    Phoenix.Config.put(JosephWeb.Endpoint, :cache_static_manifest_latest, @latest)

    on_exit(fn ->
      Phoenix.Config.put(JosephWeb.Endpoint, :cache_static_manifest_latest, before)
    end)
  end

  defp loaded(conn, js, css, params \\ %{}) do
    put_connect_params(
      conn,
      Map.put(params, "_track_static", [
        "https://joseph.example/assets/css/#{css}",
        "https://joseph.example/assets/js/#{js}?vsn=d"
      ])
    )
  end

  defp old(conn, params \\ %{}) do
    loaded(
      conn,
      "app-5226415e750b77c0ae4c08d0bd8fec46.js",
      "app-1f0c3d5e2b6a4978c0d1e2f3a4b5c6d7.css",
      params
    )
  end

  defp version, do: StalePage.version(%{endpoint: JosephWeb.Endpoint})

  test "a page with an older app.js is sent to its own address again, marked", %{conn: conn} do
    to = "/?settings=1&_reloaded=#{version()}"
    assert {:error, {:redirect, %{to: ^to}}} = live(old(conn), ~p"/?settings=1")
  end

  test "a page that was reloaded for this version and is still old is left alone",
       %{conn: conn} do
    # A proxy or a cache that still serves the old app.js would otherwise
    # reload it for ever. app.js hands the mark back as a connect param.
    assert {:ok, _view, _html} = live(old(conn, %{"reloaded" => version()}), ~p"/")
  end

  test "an older script that left the mark in the address is not reloaded again",
       %{conn: conn} do
    assert {:ok, _view, _html} = live(old(conn), "/?_reloaded=#{version()}")
  end

  test "a mark from an earlier version does not stop the reload", %{conn: conn} do
    to = "/?_reloaded=#{version()}"
    assert {:error, {:redirect, %{to: ^to}}} = live(old(conn, %{"reloaded" => "older"}), "/")

    assert {:error, {:redirect, %{to: ^to}}} =
             live(old(conn), "/?_reloaded=older")
  end

  test "the address keeps its query and its fragment" do
    assert StalePage.destination("https://joseph.example/history#history-end-mark", "v1") ==
             "/history?_reloaded=v1#history-end-mark"

    assert StalePage.destination("https://joseph.example/?a=1&b=2&_reloaded=v0#x", "v1") ==
             "/?a=1&b=2&_reloaded=v1#x"

    assert StalePage.destination("https://joseph.example/?a=1&_reloaded=v1", "v1") == nil
    assert StalePage.destination("https://joseph.example", "v1") == "/?_reloaded=v1"
  end

  test "a page with the server's own files stays as it is", %{conn: conn} do
    conn =
      loaded(
        conn,
        "app-407b1d40dc5976499618173451765206.js",
        "app-1f0c3d5e2b6a4978c0d1e2f3a4b5c6d7.css"
      )

    assert {:ok, _view, _html} = live(conn, ~p"/")
  end
end
