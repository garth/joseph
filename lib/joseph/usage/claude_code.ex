defmodule Joseph.Usage.ClaudeCode do
  @moduledoc """
  The Claude subscription's five-hour and weekly windows, from Claude
  Code's status line input (`status_line`). Claude Code passes
  `rate_limits` to a status line command, which is documented. Every
  agent gets the command `status_line_command/2`, which keeps only the
  top-level `rate_limits` of its input with `jq`, saves it as
  `status-line.json` (mode 0600) in the session's runtime folder and
  prints nothing. It writes the file when the figures change and touches
  it when they do not, so the file's time is when Claude Code last gave
  them, which is how fresh they are. When `jq` fails it removes the file
  and leaves `status-line.error`, which `read_status_lines/1` reports.

  A read gives `{:ok, reading}` for `Joseph.Usage.record/1`, `:none` when
  there is nothing yet, or `{:error, kind}`. A reading with any part that
  cannot be read is refused whole. Each model's own limit comes from
  `Joseph.Usage.ClaudeApi`.
  """

  @harness "claude-code"
  @status_file "status-line.json"
  @error_file "status-line.error"

  @windows [{"five_hour", "5-hour", 300}, {"seven_day", "Weekly", 10_080}]

  def status_file, do: @status_file
  def error_file, do: @error_file

  @doc "The `jq` for the command: `config :joseph, :usage, jq:`, or the one on the `PATH`."
  def jq do
    case :joseph |> Application.get_env(:usage, []) |> Keyword.fetch(:jq) do
      {:ok, path} -> path
      :error -> System.find_executable("jq")
    end
  end

  @filter ~S'if (.rate_limits | type) == "object" and (.rate_limits | length) > 0 then {rate_limits} else empty end'

  @doc """
  The command for Claude Code's `statusLine` setting, or nil without `jq`.
  It writes `{"rate_limits":...}` to `dir` under another name first, then
  renames it, so a reader never sees half a file. A file whose figures
  are unchanged is made 0600 too and touched. It prints nothing, so no
  status line shows.
  """
  def status_line_command(dir, jq \\ jq())
  def status_line_command(_dir, nil), do: nil

  def status_line_command(dir, jq) do
    file = quote_arg(Path.join(dir, @status_file))
    error = quote_arg(Path.join(dir, @error_file))

    "umask 077; f=#{file}; e=#{error}; " <>
      "r=$(#{quote_arg(jq)} -c #{quote_arg(@filter)} 2>/dev/null) || " <>
      "{ rm -f \"$f\"; echo jq > \"$e\"; exit 0; }; " <>
      "[ -n \"$r\" ] || exit 0; " <>
      "rm -f \"$e\"; " <>
      "if [ \"$r\" = \"$(cat \"$f\" 2>/dev/null)\" ]; then chmod 600 \"$f\"; touch \"$f\"; exit 0; fi; " <>
      "t=\"$f.$$\"; printf '%s\\n' \"$r\" > \"$t\" && chmod 600 \"$t\" && mv -f \"$t\" \"$f\""
  end

  defp quote_arg(text), do: "'" <> String.replace(text, "'", "'\\''") <> "'"

  ## The status line

  @doc """
  The reading in the newest status line file under `runtime`, with the
  file's time. An error when a command has failed since that file was
  written, or when the file cannot be read.
  """
  def read_status_lines(runtime) do
    files = newest(runtime, @status_file)
    errors = newest(runtime, @error_file)

    cond do
      errors != [] and (files == [] or elem(hd(errors), 0) >= elem(hd(files), 0)) ->
        {:error, :status_command_failed}

      files == [] ->
        :none

      true ->
        {mtime, path} = hd(files)
        # A file an older command left open to others is closed now.
        _ = File.chmod(path, 0o600)

        with {:ok, text} <- File.read(path),
             {:ok, input} <- decode(text) do
          status_line(input, DateTime.from_unix!(mtime))
        else
          {:error, :not_json} -> {:error, :not_json}
          {:error, _gone} -> :none
        end
    end
  end

  defp newest(runtime, name) do
    runtime
    |> Path.join("*/" <> name)
    |> Path.wildcard()
    |> Enum.flat_map(fn path ->
      case File.stat(path, time: :posix) do
        {:ok, %File.Stat{mtime: mtime}} -> [{mtime, path}]
        _gone -> []
      end
    end)
    |> Enum.sort(:desc)
  end

  @doc """
  The reading in what a status line command saved, taken at
  `observed_at`. A window that is null is not running. An error when a
  window is there but cannot be read, or when none is known.
  """
  def status_line(%{"rate_limits" => %{} = limits}, observed_at) when map_size(limits) > 0 do
    windows =
      Enum.flat_map(@windows, fn {name, label, minutes} ->
        case limits[name] do
          nil -> []
          window -> [window(window, name, label, minutes)]
        end
      end)

    if windows != [] and Enum.all?(windows, &is_map/1),
      do: {:ok, reading("status_line", observed_at, windows)},
      else: {:error, :unexpected_shape}
  end

  def status_line(_input, _observed_at), do: {:error, :unexpected_shape}

  defp window(%{"used_percentage" => used} = window, name, label, minutes)
       when is_number(used) and used >= 0 do
    case unix(window["resets_at"]) do
      {:ok, resets_at} ->
        %{
          window: name,
          label: label,
          model: nil,
          minutes: minutes,
          percent: used / 1,
          resets_at: resets_at
        }

      :error ->
        :error
    end
  end

  defp window(_window, _name, _label, _minutes), do: :error

  defp unix(nil), do: {:ok, nil}

  defp unix(seconds) when is_number(seconds) and seconds > 0 do
    case DateTime.from_unix(round(seconds)) do
      {:ok, at} -> {:ok, at}
      _ -> :error
    end
  end

  defp unix(_other), do: :error

  defp decode(text) do
    case Jason.decode(text) do
      {:ok, value} -> {:ok, value}
      {:error, _} -> {:error, :not_json}
    end
  end

  defp reading(source, observed_at, windows),
    do: %{harness: @harness, source: source, observed_at: observed_at, windows: windows}
end
