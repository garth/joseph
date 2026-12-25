defmodule Joseph.Workspaces.Git.Hosts do
  @moduledoc """
  The hosts that the server's git may talk to.

  The address of a remote comes from the repository's configuration,
  which a task can write. Before a fetch, `Joseph.Workspaces.Git.Call`
  checks it here: it has to be a path on this machine or name a host on
  the list. The list is a few public forges, and the operator adds a
  server's own hosts with `config :joseph, :git_hosts`
  (`JOSEPH_GIT_HOSTS`, which the NixOS module sets from
  `services.joseph.git.hosts`).

  An address is read the way git reads it. One that git would hand to a
  remote helper (`<transport>::<address>`, or a scheme it has no
  built-in transport for) is refused, and so is one this module cannot
  read with certainty, such as an authority with a backslash in it,
  where git and curl might not agree on the host.
  """

  @forges ~w(github.com gitlab.com codeberg.org bitbucket.org)

  @doc "The hosts on the list: the forges and those the operator added."
  @spec list() :: [String.t()]
  def list do
    extra = Application.get_env(:joseph, :git_hosts, [])
    Enum.uniq(@forges ++ Enum.map(extra, &String.downcase/1))
  end

  @doc """
  `:ok` when git may fetch from `url`, or `{:refused, reason}`.
  """
  @spec check(String.t()) :: :ok | {:refused, String.t()}
  def check(url) do
    case host(url) do
      :local ->
        :ok

      {:host, host} ->
        if String.downcase(host) in list(),
          do: :ok,
          else: {:refused, "the remote's host #{host} is not one the server fetches from"}

      :unknown ->
        {:refused, "the server does not fetch from a remote at this kind of address"}
    end
  end

  @doc """
  The host that `url` names: `{:host, host}`, `:local` for a path or a
  `file://` address, or `:unknown`.
  """
  @spec host(String.t()) :: {:host, String.t()} | :local | :unknown
  def host(url) do
    cond do
      url == "" or url =~ ~r/[\x00-\x20\x7f]/ -> :unknown
      # A remote helper: `<transport>::<address>`.
      url =~ ~r/\A[A-Za-z0-9][A-Za-z0-9+.-]*::/ -> :unknown
      String.contains?(url, "://") -> with_scheme(url)
      scp_like?(url) -> scp_like(url)
      true -> :local
    end
  end

  # Git matches a scheme exactly: `SSH://` goes to a remote helper named
  # `SSH`, so only the lower-case names are read here.
  defp with_scheme(url) do
    [scheme, rest] = String.split(url, "://", parts: 2)
    authority = rest |> String.split("/", parts: 2) |> hd()

    case scheme do
      "file" -> :local
      scheme when scheme in ~w(ssh git+ssh ssh+git) -> authority(authority, :ssh)
      "git" -> authority(authority, :git)
      scheme when scheme in ~w(http https) -> authority(authority, :http)
      _ -> :unknown
    end
  end

  # `[user[:password]@]host[:port]`, with brackets round an IPv6 address.
  #
  # The host has to be the one git connects to. Git decodes `%` escapes
  # in an `ssh://` or `git://` address before it finds the host, and curl
  # decodes them only in the user, so `%` is refused anywhere else. Git
  # looks for a port after the first colon and passes a `git://`
  # authority on whole, so a colon in an SSH user, a user in a `git://`
  # address and a port git would not take are refused too.
  defp authority(authority, kind) do
    user = if kind == :http, do: "[^@/?#\\\\]*", else: "[^@/?#\\\\:%]*"

    pattern =
      ~r/\A(?<user>(?:#{user}@)?)(?<host>\[[0-9A-Fa-f:.]+\]|[A-Za-z0-9][A-Za-z0-9.-]*)(?::(?<port>\d*))?\z/

    with false <- kind != :http and String.contains?(authority, "%"),
         %{"user" => user, "host" => host} = parts <- Regex.named_captures(pattern, authority),
         true <- kind != :git or user == "",
         true <- port?(Map.get(parts, "port", "")) do
      {:host, unbracket(host)}
    else
      _ -> :unknown
    end
  end

  defp port?(""), do: true
  defp port?(port), do: String.to_integer(port) < 65_536

  # Git's rule: an address with a colon before any slash is `host:path`
  # over SSH.
  defp scp_like?(url) do
    case :binary.match(url, ":") do
      :nomatch -> false
      {colon, _} -> not String.contains?(binary_part(url, 0, colon), "/")
    end
  end

  # `[user@]host:path`, or `[user@][host]:path`. SSH takes the user up to
  # the last `@`.
  defp scp_like(url) do
    host_part =
      if String.starts_with?(url, "[") or String.contains?(url, "@[") do
        url |> String.split("]", parts: 2) |> hd() |> Kernel.<>("]")
      else
        url |> String.split(":", parts: 2) |> hd()
      end

    host = host_part |> String.split("@") |> List.last()

    if host =~ ~r/\A(\[[0-9A-Za-z:.%-]+\]|[A-Za-z0-9][A-Za-z0-9.-]*)\z/,
      do: {:host, unbracket(host)},
      else: :unknown
  end

  defp unbracket("[" <> rest), do: String.trim_trailing(rest, "]")
  defp unbracket(host), do: host
end
