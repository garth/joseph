defmodule Joseph.Workspaces.Git.HostsGeneratedTest do
  # Addresses made up from pieces that read one way at a glance and might
  # read another to git, ssh or curl. Each one `Hosts.address/1` accepts
  # goes to the real git twice, as the repository wrote it and as the
  # server writes it out again, with stand-ins for the network that write
  # down where git would connect. Both must reach the host that was read.
  #
  # The suite runs a few thousand. `JOSEPH_TEST_ADDRESSES=50000` runs more,
  # and `JOSEPH_TEST_SEED` picks the sequence.
  use ExUnit.Case, async: true

  alias Joseph.Workspaces.Git.Hosts

  @moduletag :tmp_dir
  @moduletag timeout: :infinity

  @schemes ~w(ssh:// git+ssh:// ssh+git:// git:// http:// https:// SSH:// ssh:/ ssh:/// git:/// file://)
  @users [
    "",
    "",
    "git@",
    "u@",
    "a.b_c-d@",
    "a@b@",
    "evil.example@",
    "u:p@",
    "u%40evil.example@",
    "-oProxyCommand=x@",
    "@",
    "evil.example:22@",
    "[evil.example]@",
    "u@[evil.example]@",
    "github.com%2f@",
    "u\\@"
  ]
  @hosts [
    "github.com",
    "github.com",
    "GitHub.COM",
    "evil.example",
    "github.com.evil.example",
    "github_work",
    "[github.com]",
    "[evil.example]",
    "[::1]",
    "127.0.0.1",
    "github%2ecom",
    "github.com%2fevil.example",
    "-oevil",
    "github.com\\evil.example",
    "a..b",
    "github.com.",
    "github.com@evil.example",
    "%5Bevil.example%5D"
  ]
  @ports [
    "",
    "",
    ":22",
    ":",
    ":2222",
    ":0",
    ":65535",
    ":65536",
    ":99999",
    ":abc",
    ":22@evil.example"
  ]
  @atoms [
    "o",
    "r.git",
    "~u",
    "-x",
    "evil.example",
    "github.com",
    "..",
    "@",
    "[",
    "]",
    "@[evil.example]",
    "@[evil.example]:2222",
    "%40",
    "%5B",
    "%5D",
    "%2f",
    "%25",
    "%40%5Bevil.example%5D",
    ":",
    "?",
    "#",
    "\\",
    "+",
    "~",
    ";",
    "'",
    "$",
    "!",
    "=",
    ",",
    "é",
    "a_b-c.d"
  ]

  setup %{tmp_dir: tmp} do
    ssh = Path.join(tmp, "ssh")
    proxy = Path.join(tmp, "proxy")

    # Each writes its arguments, one to a line, to the file in $RECORD.
    File.write!(ssh, """
    #!/bin/sh
    { echo ssh; for a in "$@"; do printf '%s\\n' "$a"; done; } > "$RECORD"
    exit 1
    """)

    File.write!(proxy, """
    #!/bin/sh
    printf 'proxy\\n%s\\n' "$1" > "$RECORD"
    exit 1
    """)

    File.chmod!(ssh, 0o755)
    File.chmod!(proxy, 0o755)
    {"", 0} = System.cmd("git", ["init", "--quiet", Path.join(tmp, "r")])
    %{tmp: tmp, ssh: ssh, proxy: proxy}
  end

  test "every address that is accepted reaches the host that was read", context do
    count = String.to_integer(System.get_env("JOSEPH_TEST_ADDRESSES", "3000"))
    seed = String.to_integer(System.get_env("JOSEPH_TEST_SEED", "255"))
    :rand.seed(:exsss, {seed, seed, seed})

    urls = Enum.map(1..count, fn _ -> generate() end)

    results =
      urls
      |> Task.async_stream(&compare(context, &1),
        max_concurrency: 4,
        timeout: :infinity,
        ordered: false
      )
      |> Enum.map(fn {:ok, result} -> result end)

    accepted = Enum.count(results, &(&1 != :refused))
    wrong = Enum.filter(results, &match?({:wrong, _}, &1))

    IO.puts(
      "\n#{count} addresses generated (seed #{seed}), #{accepted} accepted, " <>
        "#{length(wrong)} reached another host"
    )

    assert wrong == []
    # The pieces must keep making addresses that are accepted, or the
    # test proves nothing.
    assert accepted * 10 >= count
  end

  test "the shapes from the fourth review are refused" do
    for url <- [
          "ssh://git@github.com/o/r@[evil.example]/x.git",
          "ssh://github.com/a%40%5Bevil.example%5D/c",
          "ssh://git@github.com/a@[evil.example]:2222/c",
          "[github.com]:o@[evil.example]:r.git",
          "git+ssh://git@github.com/o/r@[evil.example]/x.git",
          "git://github.com/a@[evil.example]/c"
        ],
        do: assert(Hosts.address(url) == :unknown, url)
  end

  test "the server writes the address out again from what it read" do
    assert Hosts.check("git+ssh://git@GitHub.com:22/o/r.git") ==
             {:ok, "ssh://git@github.com:22/o/r.git"}

    assert Hosts.check("git@github.com:o/r.git") == {:ok, "git@github.com:o/r.git"}
    assert Hosts.check("/srv/r.git") == {:ok, "/srv/r.git"}
  end

  defp generate do
    case :rand.uniform(10) do
      n when n <= 4 -> pick(@schemes) <> pick(@users) <> pick(@hosts) <> pick(@ports) <> path()
      n when n <= 7 -> pick(@users) <> pick(@hosts) <> ":" <> Enum.random(["", "/"]) <> path()
      _ -> mutate(Enum.random(["ssh://git@github.com:22/o/r.git", "git@github.com:o/r.git"]))
    end
  end

  # A good address with a piece put in, or a character taken out.
  defp mutate(url) do
    at = :rand.uniform(byte_size(url) + 1) - 1
    {before, rest} = String.split_at(url, at)

    case :rand.uniform(3) do
      1 -> before <> String.slice(rest, 1..-1//1)
      _ -> before <> pick(@atoms ++ @users ++ @ports) <> rest
    end
  end

  defp path do
    1..:rand.uniform(4)
    |> Enum.map(fn _ ->
      1..:rand.uniform(2)
      |> Enum.map(fn _ -> if :rand.uniform(3) == 1, do: pick(@atoms), else: "o" end)
      |> Enum.join()
    end)
    |> Enum.join("/")
    |> then(&if(:rand.uniform(2) == 1, do: "/" <> &1, else: &1))
  end

  defp pick(list), do: Enum.random(list)

  defp compare(context, url) do
    case Hosts.address(url) do
      {:remote, address, host} ->
        reached = {connects_to(context, address), connects_to(context, url)}

        if reached == {host, host},
          do: :same,
          else: {:wrong, {url, address, host, reached}}

      _local_or_unknown ->
        :refused
    end
  end

  # Where git connects for `url`: the host, lower-cased, or nil when it
  # connected nowhere.
  defp connects_to(context, url) do
    record = Path.join(context.tmp, "record-#{System.unique_integer([:positive])}")
    {http, stop} = http_proxy(record)

    try do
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
          "http.proxy=http://127.0.0.1:#{http}",
          "ls-remote",
          "--",
          url
        ],
        env: [
          {"RECORD", record},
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
    after
      stop.()
    end

    case File.read(record) do
      {:ok, text} ->
        File.rm(record)
        text |> String.split("\n") |> host_in()

      {:error, :enoent} ->
        nil
    end
  end

  # What ssh itself makes of the arguments git gave it.
  defp host_in(["ssh" | args]) do
    args = Enum.drop(args, -1)

    case System.cmd("ssh", ["-F", "/dev/null", "-G" | args], stderr_to_stdout: true) do
      {output, 0} ->
        Enum.find_value(String.split(output, "\n"), fn
          "hostname " <> host -> String.downcase(host)
          _ -> nil
        end)

      _ ->
        :ssh_refused
    end
  end

  defp host_in(["proxy", host | _]), do: String.downcase(host)

  defp host_in(["http", line | _]) do
    [_, authority] = Regex.run(~r{\A(?:CONNECT |GET http://)([^ /]+)}, line)
    [_, host] = Regex.run(~r/\A\[?(.*?)\]?(?::\d+)?\z/, authority)
    String.downcase(host)
  end

  # An HTTP proxy that writes down the first line of the first request.
  defp http_proxy(record) do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, packet: :line])

    {:ok, port} = :inet.port(listen)

    pid =
      spawn(fn ->
        with {:ok, socket} <- :gen_tcp.accept(listen),
             {:ok, line} <- :gen_tcp.recv(socket, 0, 5_000) do
          File.write!(record, "http\n" <> String.trim_trailing(line) <> "\n")
          :gen_tcp.close(socket)
        end
      end)

    :ok = :gen_tcp.controlling_process(listen, pid)

    stop = fn ->
      Process.exit(pid, :kill)
      :gen_tcp.close(listen)
    end

    {port, stop}
  end
end
