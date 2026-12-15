defmodule JosephWeb.OriginsTest do
  # Reads the runtime configuration with the environment changed, so not
  # beside other tests.
  use JosephWeb.ConnCase

  import ExUnit.CaptureLog

  alias JosephWeb.Origins

  defp own, do: JosephWeb.Endpoint.struct_url()

  # What a socket's transport answers a browser at `origin`, when the
  # endpoint is configured as a release is.
  defp socket(origin) do
    conn = build_conn(:get, "/live/websocket")
    conn = if origin, do: put_req_header(conn, "origin", origin), else: conn

    Phoenix.Socket.Transport.check_origin(
      conn,
      Phoenix.LiveView.Socket,
      JosephWeb.Endpoint,
      check_origin: {Origins, :allowed?, []}
    )
  end

  test "an origin is the app's own only with its scheme, host and port" do
    %URI{scheme: scheme, host: host, port: port} = own()
    assert scheme == "http"

    assert Origins.allowed?("#{scheme}://#{host}:#{port}")
    assert Origins.allowed?("#{scheme}://#{String.upcase(host)}:#{port}")
    assert Origins.allowed?(URI.parse("#{scheme}://#{host}:#{port}"))

    for origin <- [
          "#{scheme}://#{host}:#{port + 1}",
          "#{scheme}://#{host}",
          "https://#{host}:#{port}",
          "#{scheme}://#{host}:#{port}/",
          "#{scheme}://#{host}:#{port}/path",
          "#{scheme}://user@#{host}:#{port}",
          "#{scheme}://#{host}:#{port}?x=1",
          "#{scheme}://evil.example:#{port}",
          "#{scheme}://#{host}.evil.example:#{port}",
          "//#{host}:#{port}",
          "ftp://#{host}:#{port}",
          "null",
          ""
        ] do
      refute Origins.allowed?(origin), origin
      refute Origins.allowed?(URI.parse(origin)), origin
    end

    refute Origins.allowed?(nil)
  end

  # The endpoint once took `//host` for its sockets: the host on any
  # scheme and any port, so a page served from another port of the same
  # machine could open them.
  test "the app's sockets take the app's own origin and no other port or scheme of its host" do
    %URI{scheme: scheme, host: host, port: port} = own()

    refute socket("#{scheme}://#{host}:#{port}").halted

    log =
      capture_log(fn ->
        for origin <- [
              "#{scheme}://#{host}:#{port + 1}",
              "#{scheme}://#{host}",
              "https://#{host}:#{port}",
              "https://#{host}",
              "#{scheme}://evil.example:#{port}"
            ] do
          refused = socket(origin)
          assert refused.halted, origin
          assert refused.status == 403, origin
        end
      end)

    assert log =~ "Could not check origin"

    # A client that is no browser sends no origin, as before.
    refute socket(nil).halted
  end

  test "a further origin is listed with its scheme and port, or takes the app's" do
    %URI{scheme: scheme, port: port} = own()
    before = Application.get_env(:joseph, :origins)

    on_exit(fn ->
      if before,
        do: Application.put_env(:joseph, :origins, before),
        else: Application.delete_env(:joseph, :origins)
    end)

    Application.put_env(:joseph, :origins, [
      "//10.0.0.5",
      "https://joseph.example",
      "http://localhost:4000"
    ])

    assert Origins.allowed?("#{scheme}://10.0.0.5:#{port}")
    refute Origins.allowed?("#{scheme}://10.0.0.5:#{port + 1}")
    assert Origins.allowed?("https://joseph.example")
    refute Origins.allowed?("http://joseph.example")
    refute Origins.allowed?("https://joseph.example:8443")
    assert Origins.allowed?("http://localhost:4000")
    refute socket("https://joseph.example").halted
    capture_log(fn -> assert socket("https://joseph.example:8443").halted end)
  end

  describe "a release's configuration" do
    @env ~w(DATABASE_PATH SECRET_KEY_BASE JOSEPH_CLI_COMMAND PHX_HOST PORT JOSEPH_URL JOSEPH_ORIGINS)

    setup do
      before = Map.new(@env, &{&1, System.get_env(&1)})

      on_exit(fn ->
        for {name, value} <- before do
          if value, do: System.put_env(name, value), else: System.delete_env(name)
        end
      end)

      System.put_env("DATABASE_PATH", "/nowhere/joseph.db")
      System.put_env("SECRET_KEY_BASE", String.duplicate("k", 64))

      for name <- ~w(JOSEPH_CLI_COMMAND PHX_HOST PORT JOSEPH_URL JOSEPH_ORIGINS),
          do: System.delete_env(name)

      :ok
    end

    defp release, do: Config.Reader.read!("config/runtime.exs", env: :prod)[:joseph]

    test "holds the sockets to the exact rule, and lists what the environment names" do
      System.put_env("PHX_HOST", "joseph.example")
      System.put_env("JOSEPH_URL", "https://joseph.example")
      System.put_env("JOSEPH_ORIGINS", "http://localhost:4000,//10.0.0.5")

      config = release()

      assert config[JosephWeb.Endpoint][:check_origin] == {Origins, :allowed?, []}

      assert config[JosephWeb.Endpoint][:url] == [
               host: "joseph.example",
               port: 443,
               scheme: "https"
             ]

      assert config[:origins] == ["//joseph.example", "http://localhost:4000", "//10.0.0.5"]
    end
  end

  describe "for_page/1" do
    test "lists the origins as a browser writes them, only when the sockets check them" do
      %URI{scheme: scheme, host: host, port: port} = own()
      before = Application.get_env(:joseph, :origins)

      on_exit(fn ->
        if before,
          do: Application.put_env(:joseph, :origins, before),
          else: Application.delete_env(:joseph, :origins)
      end)

      Application.put_env(:joseph, :origins, [
        "https://joseph.example",
        "//[::1]",
        "https://x.example:8443"
      ])

      assert Origins.for_page({Origins, :allowed?, []}) ==
               "#{scheme}://#{host}:#{port} https://joseph.example #{scheme}://[::1]:#{port} " <>
                 "https://x.example:8443"

      assert Origins.for_page(false) == nil
      assert Origins.for_page(true) == nil
    end

    test "the page carries them only when the sockets check them" do
      html = build_conn() |> get(~p"/login") |> html_response(200)
      refute html =~ ~s(name="joseph-origins")

      before = Application.get_env(:joseph, JosephWeb.Endpoint)
      now = Keyword.put(before, :check_origin, {Origins, :allowed?, []})
      Application.put_env(:joseph, JosephWeb.Endpoint, now)
      :ok = JosephWeb.Endpoint.config_change([{JosephWeb.Endpoint, now}], [])

      on_exit(fn ->
        Application.put_env(:joseph, JosephWeb.Endpoint, before)
        :ok = JosephWeb.Endpoint.config_change([{JosephWeb.Endpoint, before}], [])
      end)

      html = build_conn() |> get(~p"/login") |> html_response(200)

      [content] =
        html
        |> LazyHTML.from_document()
        |> LazyHTML.query(~s(meta[name="joseph-origins"]))
        |> LazyHTML.attribute("content")

      assert content == Origins.for_page()
      assert content =~ JosephWeb.Endpoint.url()
    end
  end
end
