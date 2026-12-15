defmodule JosephWeb.Health do
  @moduledoc """
  The health check: `GET /health` (or `HEAD`) answers 200 with `{"status":"ok"}` when
  the app is up and its database answers a query, and 503 with
  `{"status":"unavailable"}` when the database does not.

  It is for a monitor or a script after a deploy, so it needs no login and
  says nothing about the user, the sessions or the configuration. It sits
  in the endpoint ahead of the request log, the session and the router: a
  monitor that calls it every few seconds writes no log lines and gets no
  cookie.

  The `:repo` option is the Ecto repository to ask, `Joseph.Repo` unless
  given.
  """

  @behaviour Plug

  import Plug.Conn

  # How long the database gets to answer.
  @timeout 2_000

  @impl true
  def init(opts), do: Keyword.get(opts, :repo, Joseph.Repo)

  @impl true
  def call(%Plug.Conn{path_info: ["health"], method: method} = conn, repo)
      when method in ["GET", "HEAD"] do
    {status, word} = if database?(repo), do: {200, "ok"}, else: {503, "unavailable"}

    conn
    |> put_resp_content_type("application/json")
    |> put_resp_header("cache-control", "no-store")
    |> send_resp(status, ~s({"status":"#{word}"}))
    |> halt()
  end

  def call(conn, _repo), do: conn

  # Whether the database answers. Anything that goes wrong on the way,
  # such as a repository that is not running, counts as no answer.
  defp database?(repo) do
    match?({:ok, _result}, repo.query("SELECT 1", [], log: false, timeout: @timeout))
  rescue
    _error -> false
  catch
    _kind, _reason -> false
  end
end
