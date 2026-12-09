defmodule Joseph.CLI do
  @moduledoc """
  The `joseph` command. Agents and their hooks run `joseph mcp`,
  `joseph signal <event>` and `joseph permission`. A person runs
  `joseph login` to get a login link for a browser.

  Each talks to the running server over its Unix socket, as the session
  named by `JOSEPH_MCP_TOKEN`, and needs nothing else from the
  application: no database, no configuration and no started processes. In
  development `bin/joseph` reaches it through Mix; a release reaches it
  with `eval` (see `main/0`).
  """

  alias Joseph.Harness.{Permission, Signal}
  alias Joseph.MCP.Bridge

  @usage "usage: joseph mcp | joseph signal <event> | joseph permission | joseph login [address]"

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

  def run(_args) do
    IO.puts(:stderr, @usage)
    2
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
