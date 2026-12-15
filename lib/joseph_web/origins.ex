defmodule JosephWeb.Origins do
  @moduledoc """
  The origins the web app may be used from, and the one rule that says
  whether a browser's `Origin` is among them: the same scheme, host and
  port, with nothing after them.

  The endpoint's sockets (LiveView's and `JosephWeb.UserSocket`) ask
  `allowed?/1` through `check_origin` in a release (`config/runtime.exs`),
  and the editor's proxy (`JosephWeb.EditorProxy`) asks it for a websocket
  and for every request that changes something, in every environment. The
  two once differed: the endpoint matched the host alone, on any scheme
  and any port, so a page served from another port of the same machine
  could open the app's sockets.

  The origins are the address browsers use for the app (`JOSEPH_URL`, or
  the host and port the endpoint is configured with) and each further one
  listed under `config :joseph, :origins` (`PHX_HOST`, `JOSEPH_ORIGINS`).
  One listed without a scheme, such as `//10.0.0.5`, takes the scheme of
  the app's address, and without a port, its port. A pattern
  (`//*.example.com`) names no one origin and is left out.
  """

  @doc """
  Whether `origin` is one of `list/0`. It is an `Origin` header as the
  browser sent it, or that header parsed, which is what a socket's
  `check_origin` passes.
  """
  def allowed?(origin) when is_binary(origin) do
    case URI.new(origin) do
      {:ok, uri} -> allowed?(uri)
      {:error, _part} -> false
    end
  end

  def allowed?(%URI{
        scheme: scheme,
        host: host,
        port: port,
        path: path,
        userinfo: nil,
        query: nil,
        fragment: nil
      })
      when scheme in ["http", "https"] and is_binary(host) and host != "" and path in [nil, ""],
      do: {scheme, String.downcase(host), port} in list()

  def allowed?(_origin), do: false

  @doc """
  The origins as a browser writes `location.origin`, separated by spaces,
  for the page to compare with its own (`assets/js/origin_check.js`): a
  page opened at any other address loads and then cannot connect, and it
  says so. `nil` when the endpoint's sockets are not held to `allowed?/1`
  (`check_origin` is not this module's), as in development, where they
  take any origin.
  """
  def for_page(check_origin \\ JosephWeb.Endpoint.config(:check_origin)) do
    if check_origin == {__MODULE__, :allowed?, []} do
      list() |> Enum.map(&written/1) |> Enum.join(" ")
    end
  end

  defp written({scheme, host, port}) do
    host = if String.contains?(host, ":"), do: "[#{host}]", else: host

    if port == URI.default_port(scheme),
      do: "#{scheme}://#{host}",
      else: "#{scheme}://#{host}:#{port}"
  end

  @doc """
  The origins, each as `{scheme, host, port}`. `listed` is what is
  configured unless given: `config :joseph, :origins`, or failing that the
  endpoint's own `check_origin` when it is a list. An endpoint with
  `check_origin: false`, as in development, adds nothing: the editor is
  never open to every origin.
  """
  def list(listed \\ configured()) do
    public = JosephWeb.Endpoint.struct_url()

    listed =
      if is_list(listed), do: Enum.flat_map(listed, &listed_origin(&1, public)), else: []

    Enum.uniq([{public.scheme, String.downcase(public.host), public.port} | listed])
  end

  defp configured do
    case Application.get_env(:joseph, :origins) do
      listed when is_list(listed) -> listed
      _ -> JosephWeb.Endpoint.config(:check_origin)
    end
  end

  defp listed_origin(entry, public) when is_binary(entry) do
    case URI.new(entry) do
      {:ok, %URI{host: host} = uri} when is_binary(host) and host != "" ->
        scheme = uri.scheme || public.scheme

        port =
          cond do
            uri.port -> uri.port
            uri.scheme -> URI.default_port(uri.scheme)
            true -> public.port
          end

        if scheme in ["http", "https"] and is_integer(port) and not String.contains?(host, "*"),
          do: [{scheme, String.downcase(host), port}],
          else: []

      _ ->
        []
    end
  end

  defp listed_origin(_entry, _public), do: []
end
