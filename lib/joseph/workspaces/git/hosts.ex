defmodule Joseph.Workspaces.Git.Hosts do
  @moduledoc """
  The hosts that the server's git may talk to.

  The address of a remote comes from the repository's configuration,
  which a task can write. Before a fetch, `Joseph.Workspaces.Git.Call`
  checks it here: it has to be a path on this machine or name a host on
  the list. The list is a few public forges, and the operator adds a
  server's own hosts with `config :joseph, :git_hosts`
  (`JOSEPH_GIT_HOSTS`, which the NixOS module sets from
  `services.joseph.gitHosts`).

  An SSH or `git://` address, or one in the short form `host:path`, is
  read with a grammar small enough to have one reading:

      ssh://[user@]host[:port]/path    (also git+ssh:// and ssh+git://)
      git://host[:port]/path
      [user@]host:path

  The user, the host and each part of the path are made of letters,
  digits and `.`, `_`, `-` (and `~` and `+` in the path), and none of them
  starts with `-`. The port is a number from 1 to 65535. Anything else is
  refused: an escape with `%`, brackets, a second `@`, a password, a
  query. So is an IPv6 address, which needs brackets. `check/1` then gives
  back the address written out again from the parts it read, and that is
  what git is given, never the text the repository holds.

  For `http://` and `https://` the authority is read as curl reads it,
  and the address is passed on as it is. One that git would hand to a
  remote helper (`<transport>::<address>`, or a scheme it has no built-in
  transport for) is refused.
  """

  require Logger

  @forges ~w(github.com gitlab.com codeberg.org bitbucket.org)

  @name "[A-Za-z0-9_][A-Za-z0-9_.-]{0,63}"
  @label "[A-Za-z0-9_](?:[A-Za-z0-9_-]{0,61}[A-Za-z0-9_])?"
  @host "#{@label}(?:\\.#{@label})*"
  @segment "[A-Za-z0-9_.~+][A-Za-z0-9_.~+-]*"
  @path "#{@segment}(?:/#{@segment})*/?"

  @url ~r/\A(?<scheme>ssh|git\+ssh|ssh\+git|git):\/\/(?:(?<user>#{@name})@)?(?<host>#{@host})(?::(?<port>[1-9][0-9]{0,4}))?(?<path>\/#{@path})\z/
  @short ~r/\A(?:(?<user>#{@name})@)?(?<host>#{@host}):(?<path>\/?#{@path})\z/

  @web ~r/\Ahttps:\/\/#{@host}(?::[1-9][0-9]{0,4})?\/#{@path}\z/
  @folder ~r/\A\/#{@path}\z/

  @longest 1_024

  @doc "The hosts on the list: the forges and those the operator added."
  @spec list() :: [String.t()]
  def list do
    extra = Application.get_env(:joseph, :git_hosts, [])
    Enum.uniq(@forges ++ Enum.map(extra, &String.downcase/1))
  end

  @doc """
  `{:ok, url}` when git may fetch from `url`, with the address to give
  git, or `{:refused, reason}`. The reason is the server's own words, with
  nothing from the address in it.
  """
  @spec check(String.t()) :: {:ok, String.t()} | {:refused, String.t()}
  def check(url) do
    case address(url) do
      :local ->
        {:ok, url}

      {:remote, address, host} ->
        if host in list() do
          {:ok, address}
        else
          Logger.warning("The server's git did not fetch from #{host}, which is not on its list")
          {:refused, "the remote's host is not one the server fetches from (gitHosts)"}
        end

      :unknown ->
        {:refused, "the server does not fetch from a remote at this kind of address"}
    end
  end

  @doc """
  The host that `url` names: `{:host, host}`, lower-cased, `:local` for a
  path or a `file://` address, or `:unknown`.
  """
  @spec host(String.t()) :: {:host, String.t()} | :local | :unknown
  def host(url) do
    case address(url) do
      {:remote, _address, host} -> {:host, host}
      other -> other
    end
  end

  @doc """
  `url` when it is of one of the few forms that hold no sign-in and that
  every program reads in the same way, and `nil` for any other. It is what
  the server writes into a task's repository. The forms are the SSH ones
  above, with the user's name and never a password, `https://host[:port]/path`
  with nothing else in it, and the path of a folder on this machine, written
  in full. `http://` and `git://` are not among them, since nothing on the
  way proves which server answers.
  """
  @spec plain(String.t()) :: String.t() | nil
  def plain(url) when is_binary(url) do
    with {:remote, address, _host} <- address(url),
         true <- Enum.any?([@web, ~r{\Assh://}, @short], &(address =~ &1)) do
      address
    else
      :local -> if url =~ @folder, do: url
      _other -> nil
    end
  end

  def plain(_url), do: nil

  @doc """
  The folder that git reads at a `:local` address, relative ones from
  `from`. In a `file://` address git decodes the escapes, and leaves out
  what stands in the place of a host.
  """
  @spec folder(String.t(), String.t()) :: String.t()
  def folder("file://" <> rest, from) do
    path =
      Regex.replace(~r/%(?!00)([0-9A-Fa-f]{2})/, rest, fn _all, code ->
        <<String.to_integer(code, 16)>>
      end)

    [_host, path] = String.split(path <> "/", "/", parts: 2)
    Path.absname("/" <> path, from)
  end

  def folder(path, from), do: Path.absname(path, from)

  @doc """
  What `url` is: `{:remote, address, host}`, with the address written out
  again from the parts read and the host lower-cased, `:local`, or
  `:unknown` for an address this module does not read.
  """
  @spec address(String.t()) :: {:remote, String.t(), String.t()} | :local | :unknown
  def address(url) do
    cond do
      url == "" or byte_size(url) > @longest or url =~ ~r/[\x00-\x20\x7f]/ -> :unknown
      # A remote helper: `<transport>::<address>`.
      url =~ ~r/\A[A-Za-z0-9][A-Za-z0-9+.-]*::/ -> :unknown
      String.contains?(url, "://") -> with_scheme(url)
      scp_like?(url) -> short(url)
      true -> :local
    end
  end

  # Git matches a scheme exactly: `SSH://` goes to a remote helper named
  # `SSH`, so only the lower-case names are read here.
  defp with_scheme(url) do
    [scheme, rest] = String.split(url, "://", parts: 2)

    case scheme do
      "file" -> :local
      scheme when scheme in ~w(ssh git+ssh ssh+git git) -> ssh_or_git(url)
      scheme when scheme in ~w(http https) -> http(scheme, rest, url)
      _ -> :unknown
    end
  end

  defp ssh_or_git(url) do
    with %{"scheme" => scheme, "user" => user, "host" => host, "path" => path} = parts <-
           Regex.named_captures(@url, url),
         port = parts["port"],
         true <- port == "" or String.to_integer(port) < 65_536,
         # Git passes the authority of a `git://` address on whole.
         true <- scheme != "git" or user == "",
         host = String.downcase(host),
         true <- byte_size(host) <= 253 do
      scheme = if scheme == "git", do: "git", else: "ssh"
      user = if user == "", do: "", else: user <> "@"
      port = if port == "", do: "", else: ":" <> port
      {:remote, "#{scheme}://#{user}#{host}#{port}#{path}", host}
    else
      _ -> :unknown
    end
  end

  # Git's rule: an address with a colon before any slash is `host:path`
  # over SSH.
  defp scp_like?(url) do
    case :binary.match(url, ":") do
      :nomatch -> false
      {colon, _} -> not String.contains?(binary_part(url, 0, colon), "/")
    end
  end

  defp short(url) do
    with %{"user" => user, "host" => host, "path" => path} <- Regex.named_captures(@short, url),
         host = String.downcase(host),
         true <- byte_size(host) <= 253 do
      user = if user == "", do: "", else: user <> "@"
      {:remote, "#{user}#{host}:#{path}", host}
    else
      _ -> :unknown
    end
  end

  # `[user[:password]@]host[:port]`, with brackets round an IPv6 address,
  # read as curl reads it: curl decodes `%` escapes in the user and nowhere
  # else that matters here, and a port must be one it takes.
  defp http(_scheme, rest, url) do
    authority = rest |> String.split("/", parts: 2) |> hd()

    pattern =
      ~r/\A(?:[^@\/?#\\\\]*@)?(?<host>\[[0-9A-Fa-f:.]+\]|#{@host})(?::(?<port>\d*))?\z/

    with %{"host" => host} = parts <- Regex.named_captures(pattern, authority),
         true <- port?(Map.get(parts, "port", "")) do
      {:remote, url, host |> unbracket() |> String.downcase()}
    else
      _ -> :unknown
    end
  end

  defp port?(""), do: true
  defp port?(port), do: String.to_integer(port) < 65_536

  defp unbracket("[" <> rest), do: String.trim_trailing(rest, "]")
  defp unbracket(host), do: host
end
