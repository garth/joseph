defmodule Joseph.CLI do
  @moduledoc """
  The `joseph` command. Agents and their hooks run `joseph mcp`,
  `joseph signal <event>` and `joseph permission` (`joseph permission
  gate` and `joseph permission sent` before and after a call to a tool of
  the policy's connectors, `joseph permission copilot` for GitHub Copilot's
  notifications). A person runs `joseph login` to get a login link for a browser.

  Each talks to the running server over its Unix socket and needs nothing
  else from the application: no database, no configuration and no started
  processes. The agents' commands speak as the session named by
  `JOSEPH_MCP_TOKEN`; `joseph login` sends no token. In development
  `bin/joseph` reaches it through Mix; a release reaches it with `eval`
  (see `main/0`).

  The packaged `joseph` (`nix/package.nix`) takes only these four commands
  itself. Any other, such as `start`, `eval` or `remote`, it passes to the
  release's own script, which is installed beside it as `joseph-release`.
  """

  alias Joseph.Harness.{Permission, Signal}
  alias Joseph.MCP.Bridge

  @usage "usage: joseph mcp | joseph signal <event> | joseph permission [gate|sent|copilot] | joseph login [address] | joseph phone adb-address | joseph phone adb-connect"

  @doc """
  Runs the command named by the `JOSEPH_CLI_COMMAND` environment variable,
  with `JOSEPH_CLI_ARG` as its argument, and halts with its exit status.
  The packaged `joseph` script sets both and calls this through the
  release's `eval`.
  """
  def main do
    args =
      Enum.reject(
        [System.get_env("JOSEPH_CLI_COMMAND"), System.get_env("JOSEPH_CLI_ARG")],
        &(&1 in [nil, ""])
      )

    System.halt(run(args))
  end

  @doc "Runs a command and returns its exit status."
  def run(["mcp"]) do
    report("mcp", Bridge.run())
  end

  def run(["signal", event]) do
    data =
      case read_json() do
        {:ok, data} -> data
        _ -> nil
      end

    report("signal", Signal.send_signal(event, data))
  end

  # Without a decision nothing is printed and the status is 1, which
  # leaves the prompt to the harness.
  def run(["permission"]) do
    with {:ok, input} <- read_json(),
         {:ok, decision} <- Permission.request(input) do
      IO.puts(Jason.encode!(Permission.hook_output(decision)))
      0
    else
      other -> report("permission", {:error, other})
    end
  end

  # Claude Code's `PreToolUse` hook for the tools of the policy's
  # connectors. Only the server's allow is printed, with status 0. Anything
  # else is a refusal: the person's, or one made here because the server
  # could not be reached, went away while the request waited, or gave no
  # decision. A refusal is the reason on standard error and status 2,
  # which Claude Code takes as one whatever else is on standard output.
  # It runs a call whose hook ended with status 0 and no decision it
  # could read.
  def run(["permission", "gate"]) do
    {input, decision} =
      with {:ok, input} <- read_json(),
           {:ok, decision} <- Permission.request(input) do
        {input, decision}
      else
        _ -> {%{}, nil}
      end

    case Permission.gate_output(input, decision) do
      {:allow, output} ->
        IO.puts(Jason.encode!(output))
        0

      {:refuse, reason} ->
        IO.puts(:stderr, reason)
        2
    end
  end

  # Claude Code's hook for a call to a connector's tool that has been made.
  # Nothing is printed: the agent has no part in what the server makes of it.
  def run(["permission", "sent"]) do
    with {:ok, input} <- read_json(),
         {:ok, _} <- Permission.sent(input) do
      0
    else
      other -> report("permission", {:error, other})
    end
  end

  # GitHub Copilot's `notification` hook. A notification that Copilot waits
  # at a permission prompt becomes a permission request, and the server
  # answers the prompt on the screen once someone decides; nothing is
  # printed, as Copilot reads nothing back from this hook. Any other
  # notification, or one that could not become a request, is passed on as
  # the signal `notification`.
  def run(["permission", "copilot"]) do
    case read_json() do
      {:ok, %{"notification_type" => "permission_prompt"} = data} ->
        case Permission.request(Permission.copilot_request(data)) do
          {:ok, _decision} -> 0
          # Expired or refused by the server: the turn has moved on.
          {:error, "No decision" <> _} -> 0
          _other -> report("signal", Signal.send_signal("notification", data))
        end

      {:ok, data} ->
        report("signal", Signal.send_signal("notification", data))

      other ->
        report("permission", {:error, other})
    end
  end

  # A login link for a browser, as a QR code and as text. The optional
  # argument is the address the browser uses for the web app.
  def run(["login" | rest]) when length(rest) <= 1 do
    case Signal.request("joseph/login", %{base: List.first(rest)}, token: "", wait: 2_000) do
      {:ok, %{"url" => url} = link} ->
        IO.puts("")
        Enum.each(Joseph.Auth.QR.lines(url), &IO.puts("  " <> &1))
        IO.puts("\nScan the code with a phone, or open this address in a browser:\n")
        IO.puts("  " <> url)

        IO.puts(
          "\nOr type this code on the login page, which is how to log in the installed app:\n"
        )

        IO.puts("  " <> to_string(link["code"]))
        IO.puts("\nThe link and the code are one login. It works once, for five minutes.\n")
        0

      {:error, reason} ->
        report("login", {:error, reason})
    end
  end

  # Where adb is reached on the phone, as the Android app last reported
  # it (`Joseph.Phone.Adb`): `adb-address` prints `<address>:<port>` and
  # nothing else, for a script, and `adb-connect` runs `adb connect` with
  # it. The server asks the app afresh when it is connected, which can
  # take a few seconds.
  def run(["phone", action]) when action in ["adb-address", "adb-connect"] do
    case Signal.request("joseph/phone_adb", %{}, token: "", wait: 10_000) do
      {:ok, %{"target" => target} = info} ->
        adb(action, target, info)

      {:ok, %{"error" => "no_phone"}} ->
        IO.puts(:stderr, "No phone is connected to Joseph. Connect it in the app's settings.")
        1

      {:ok, %{"error" => "no_adb"} = info} ->
        IO.puts(:stderr, no_adb(info))
        1

      {:error, reason} ->
        report("phone", {:error, reason})
    end
  end

  def run(_args) do
    IO.puts(:stderr, @usage)
    2
  end

  @doc """
  What `joseph phone adb-address` and `adb-connect` do once the server
  has said where adb is: `target` is `<address>:<port>` and `info` the
  rest of its answer. Returns the exit status.
  """
  def adb("adb-address", target, info) do
    unless info["fresh"], do: IO.puts(:stderr, stale(info))
    IO.puts(target)
    0
  end

  def adb("adb-connect", target, info) do
    unless info["fresh"], do: IO.puts(:stderr, stale(info))
    # The program named where the command runs, then the one the server
    # is set to (its answer's `adb`), then the one on the PATH.
    adb = System.get_env("JOSEPH_ADB") || info["adb"] || "adb"

    limit = Application.get_env(:joseph, :adb_timeout, 20_000)

    case Joseph.Command.run(adb, ["connect", target], timeout: limit, stderr_to_stdout: true) do
      {output, status} ->
        IO.write(output)
        # adb says "failed to connect" and still exits 0.
        if status == 0 and output =~ ~r/\b(already )?connected to\b/, do: 0, else: 1

      :timeout ->
        IO.puts(:stderr, "adb did not answer in time.")
        1
    end
  rescue
    error in ErlangError ->
      IO.puts(:stderr, "adb could not be run: #{inspect(error.original)}")
      1
  end

  # What is said when the address is the phone's last word and not what
  # it says now.
  defp stale(info) do
    state = if info["connected"], do: "did not answer", else: "is not connected to Joseph"
    "The phone #{state}. This is what it reported #{reported(info["at"])}."
  end

  defp no_adb(%{"at" => nil}), do: "The phone has not said where adb is yet."

  defp no_adb(info) do
    "The phone found no adb listening (#{reported(info["at"])}). " <>
      "Switch Wireless debugging on, on a Wi-Fi it is allowed on."
  end

  defp reported(at) do
    with at when is_binary(at) <- at,
         {:ok, time, _} <- DateTime.from_iso8601(at) do
      "at #{Calendar.strftime(time, "%H:%M:%S")} UTC on #{Calendar.strftime(time, "%-d %B %Y")}"
    else
      _ -> "at a time it did not give"
    end
  end

  defp read_json do
    with input when is_binary(input) <- IO.read(:stdio, :eof),
         {:ok, %{} = data} <- Jason.decode(input) do
      {:ok, data}
    else
      other -> {:error, other}
    end
  end

  defp report(_command, :ok), do: 0

  defp report(command, {:error, reason}) do
    IO.puts(:stderr, "joseph #{command}: #{inspect(reason)}")
    1
  end
end
