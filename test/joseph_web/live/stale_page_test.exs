defmodule JosephWeb.StalePageTest do
  # A page loaded before an update reconnects with its old app.js, which
  # has none of the update's hooks, so it is loaded again in full.
  # Not async: it puts a cache manifest into the endpoint's config.
  use JosephWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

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

  defp loaded(conn, js, css) do
    put_connect_params(conn, %{
      "_track_static" => [
        "https://joseph.example/assets/css/#{css}",
        "https://joseph.example/assets/js/#{js}?vsn=d"
      ]
    })
  end

  test "a page with an older app.js is sent to its own address again", %{conn: conn} do
    conn =
      loaded(
        conn,
        "app-5226415e750b77c0ae4c08d0bd8fec46.js",
        "app-1f0c3d5e2b6a4978c0d1e2f3a4b5c6d7.css"
      )

    assert {:error, {:redirect, %{to: "/?settings=1"}}} = live(conn, ~p"/?settings=1")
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
