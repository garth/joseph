defmodule Joseph.Workspaces.Git.HostsTest do
  use ExUnit.Case, async: true

  alias Joseph.Workspaces.Git.Hosts

  # Addresses that read one way at a glance and might read another to
  # git, ssh or curl. Each goes to the real git, with stand-ins for the
  # network that write down where git would connect, and the host read
  # here must be that one, or the address refused.
  @table [
    "ssh://github.com/o/r",
    "ssh://u@github.com:22/o/r",
    "ssh://github.com:/o/r",
    "ssh://u@[::1]:22/o/r",
    "ssh://u:p@github.com/o/r",
    "ssh://u:p@github.com:22/o/r",
    "ssh://a@b@github.com/o/r",
    "ssh://evil.example:22@github.com/o/r",
    "ssh://evil.example:22@github.com:22/o/r",
    "ssh://evil.example%2f@github.com/o/r",
    "ssh://u%40evil.example@github.com/o/r",
    "ssh://github.com%2eevil.example/o/r",
    "ssh://github.com:99999/o/r",
    "ssh://[github.com]/o/r",
    "git+ssh://evil.example%2f@github.com/o/r",
    "ssh+git://github.com/o/r",
    "SSH://github.com/o/r",
    "Ssh+git://github.com/o/r",
    "git://github.com/o/r",
    "git://github.com:9418/o/r",
    "git://[::1]:9418/o/r",
    "git://u@github.com/o/r",
    "git://evil.example:9418@github.com/o/r",
    "git://github.com:abc/o/r",
    "git://github.com:65536/o/r",
    "git://github.com%2fx/o/r",
    "Git://github.com/o/r",
    "https://github.com/o/r",
    "https://GitHub.COM/o/r",
    "https://github.com./o/r",
    "https://u:p%40x@github.com/o/r",
    "https://evil.example%2f@github.com/o/r",
    "https://evil.example:443@github.com/o/r",
    "https://github.com:443@evil.example/o/r",
    "https://github.com:0443/o/r",
    "https://github.com:99999/o/r",
    "http://github.com%2eevil.example/o/r",
    "http://a@b@github.com/o/r",
    "https://github.com#@evil.example/o/r",
    "https://github.com?@evil.example/o/r",
    "HTTPS://github.com/o/r",
    "github.com:o/r",
    "u@github.com:o/r",
    "a@evil.example@github.com:o/r",
    "[github.com]:o/r",
    "u@[github.com]:o/r",
    "evil.example%2f@github.com:o/r",
    "ssh://git@github.com/o/r@[evil.example]/x.git",
    "ssh://github.com/a%40%5Bevil.example%5D/c",
    "ssh://git@github.com/a@[evil.example]:2222/c",
    "[github.com]:o@[evil.example]:r.git"
  ]

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    log = Path.join(tmp, "log")
    ssh = Path.join(tmp, "ssh")
    proxy = Path.join(tmp, "proxy")

    File.write!(ssh, """
    #!/bin/sh
    printf 'ssh' >> '#{log}'
    for a in "$@"; do printf '\\t%s' "$a" >> '#{log}'; done
    echo >> '#{log}'
    exit 1
    """)

    File.write!(
      proxy,
      "#!/bin/sh\nprintf 'proxy\\t%s\\t%s\\n' \"$1\" \"$2\" >> '#{log}'\nexit 1\n"
    )

    File.chmod!(ssh, 0o755)
    File.chmod!(proxy, 0o755)
    {"", 0} = System.cmd("git", ["init", "--quiet", Path.join(tmp, "r")])

    %{tmp: tmp, log: log, ssh: ssh, proxy: proxy, http: http_proxy(log)}
  end

  test "an address names the host git connects to, or is refused", context do
    wrong =
      Enum.flat_map(@table, fn url ->
        connected = connects_to(context, url)

        case Hosts.host(url) do
          :unknown ->
            []

          {:host, host} when connected != nil ->
            if String.downcase(host) == connected, do: [], else: [{url, host, connected}]

          read ->
            [{url, read, connected}]
        end
      end)

    assert wrong == []
  end

  test "an escaped character or a scheme in capitals is refused outside an HTTP user" do
    for url <- [
          "ssh://evil.example%2f@github.com/o/r",
          "ssh://github%2ecom/o/r",
          "git://github.com%3a9418/o/r",
          "SSH://github.com/o/r",
          "FILE:///srv/r.git",
          "git://u@github.com/o/r",
          "ssh://u:p@github.com:22/o/r",
          "ssh://github.com:65536/o/r"
        ],
        do: assert(Hosts.host(url) == :unknown, url)

    assert Hosts.host("https://u%40x:p%2f@github.com/o/r") == {:host, "github.com"}
    assert Hosts.host("ssh://u@github.com:22/o/r") == {:host, "github.com"}
    assert Hosts.host("file:///srv/r.git") == :local
  end

  # Where git connects for `url`, as the stand-ins saw it: the host,
  # lower-cased, or nil when it connected nowhere.
  defp connects_to(context, url) do
    File.rm(context.log)

    System.cmd(
      "timeout",
      [
        "10",
        "git",
        "-C",
        Path.join(context.tmp, "r"),
        "-c",
        "ssh.variant=ssh",
        "-c",
        "protocol.allow=always",
        "-c",
        "http.proxy=http://127.0.0.1:#{context.http}",
        "ls-remote",
        url
      ],
      env: [
        {"GIT_SSH_COMMAND", context.ssh},
        {"GIT_SSH", nil},
        {"GIT_PROXY_COMMAND", context.proxy},
        {"GIT_CONFIG_GLOBAL", "/dev/null"},
        {"GIT_CONFIG_NOSYSTEM", "1"},
        {"GIT_TERMINAL_PROMPT", "0"},
        {"GIT_ASKPASS", nil},
        {"SSH_ASKPASS", nil},
        {"NO_PROXY", nil},
        {"no_proxy", nil},
        {"HTTPS_PROXY", nil},
        {"https_proxy", nil},
        {"http_proxy", nil},
        {"ALL_PROXY", nil},
        {"all_proxy", nil}
      ],
      stderr_to_stdout: true
    )

    case File.read(context.log) do
      {:ok, line} -> line |> String.trim_trailing() |> host_in()
      {:error, :enoent} -> nil
    end
  end

  # ssh's destination is the argument before the command, and ssh takes
  # the host after its last `@`.
  defp host_in("ssh\t" <> args) do
    args = String.split(args, "\t")
    destination = Enum.at(args, -2)
    destination |> String.split("@") |> List.last() |> String.downcase()
  end

  defp host_in("proxy\t" <> args), do: args |> String.split("\t") |> hd() |> String.downcase()

  defp host_in("http\t" <> line) do
    [_, authority] = Regex.run(~r{\A(?:CONNECT |GET http://)([^ /]+)}, line)
    [_, host] = Regex.run(~r/\A\[?(.*?)\]?(?::\d+)?\z/, authority)
    String.downcase(host)
  end

  # An HTTP proxy that writes down the first line of each request.
  defp http_proxy(log) do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, packet: :line])

    {:ok, port} = :inet.port(listen)

    pid =
      spawn_link(fn ->
        accept = fn accept ->
          case :gen_tcp.accept(listen) do
            {:ok, socket} ->
              case :gen_tcp.recv(socket, 0, 5_000) do
                {:ok, line} -> File.write!(log, "http\t" <> String.trim_trailing(line), [:append])
                _ -> :ok
              end

              :gen_tcp.close(socket)
              accept.(accept)

            {:error, _} ->
              :ok
          end
        end

        accept.(accept)
      end)

    :ok = :gen_tcp.controlling_process(listen, pid)
    on_exit(fn -> Process.exit(pid, :kill) end)
    port
  end

  test "a plain address holds no sign-in and has one reading" do
    for url <- [
          "https://example.com/a/b.git",
          "https://example.com:8080/a/b",
          "ssh://git@example.com:22/a/b.git",
          "git@example.com:a/b.git",
          "/srv/git/b.git"
        ],
        do: assert(Hosts.plain(url) == url, url)

    for url <- [
          "http://example.com/a/b.git",
          "git://example.com/a/b.git",
          "https://user@example.com/a/b.git",
          "https://user:token@example.com/a/b.git",
          "https://example.com/a/b.git?token=x",
          "https://example.com/a/b.git#x",
          "https://example.com/a%2fb.git",
          "https://example.com:/a/b.git",
          "https://example.com",
          "ssh://git:pw@example.com:22/a/b.git",
          "file:///srv/git/b.git",
          "file://user:token@example.com/a/b.git",
          "/srv/git/b.git?token=x",
          "../b.git",
          "ext::sh -c 'x'",
          "helper::https://user:token@example.com/a",
          "made-up://user:token@example.com/a",
          "",
          nil
        ],
        do: assert(Hosts.plain(url) == nil, inspect(url))
  end

  # Checked against git itself: a repository that is really there.
  test "the folder of an address on this machine is the one git reads" do
    base = Path.join(System.tmp_dir!(), "joseph-test/hosts-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(base) end)
    there = Path.join(base, "a b/r.git")
    File.mkdir_p!(there)
    {_, 0} = System.cmd("git", ["init", "--quiet", "--bare", there])
    escaped = String.replace(there, "a b", "a%20b")

    for url <- [there, "a b/r.git" | Enum.map([there, escaped, "host" <> there], &"file://#{&1}")] do
      assert Path.expand(Hosts.folder(url, base)) == there, url
      assert {_, 0} = System.cmd("git", ["ls-remote", url], cd: base, stderr_to_stdout: true)
    end
  end
end
