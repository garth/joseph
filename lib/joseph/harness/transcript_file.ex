defmodule Joseph.Harness.TranscriptFile do
  @moduledoc """
  Opens and reads the transcript an agent keeps in a file of its own, one
  JSON object to a line, for the adapters of Claude Code, Codex and
  Copilot.

  An agent in the sandbox writes its transcript in a home of its own,
  where it can put anything in the file's place between one look and the
  next. So the transcript of such a session is opened once, through
  `Joseph.VerifiedFile`, below that home, and everything is read from the
  open file. A link, a FIFO, a device, or a file with another name is
  refused and never followed or waited on. The read is bounded too: a
  transcript of more than 256 MiB is `{:error, :too_large}`, and a line
  longer than 64 MiB is skipped. The transcript of an agent that is not in
  the sandbox is in the user's own folder and is opened by its path, with
  no limit.
  """

  alias Joseph.Sessions.Session
  alias Joseph.VerifiedFile

  # The most of a sandboxed agent's transcript that is read, and the
  # longest line of it that is kept in memory.
  @scan_limit 256 * 1024 * 1024
  @line_limit 64 * 1024 * 1024
  @chunk 64 * 1024
  @before_open {__MODULE__, :before_open}

  @doc """
  Opens the transcript of `session` at `path`, gives the open file to `fun`
  and closes it: what `fun` returns, or `{:error, :missing}` when the file
  cannot be opened. For a session in the sandbox `path` only says which
  file below its home to ask for.
  """
  def with_open(%Session{} = session, path, fun) do
    case open(session, path) do
      {:ok, file} ->
        try do
          fun.(file)
        after
          VerifiedFile.close(file)
        end

      _error ->
        {:error, :missing}
    end
  end

  # A test puts something in the transcript's place just before it is
  # opened, with a function under `@before_open` in the reading process's
  # dictionary (`Joseph.VerifiedFile`'s `:before_open`).
  defp open(%Session{sandbox: true, id: id}, path) do
    home = Joseph.Sandbox.home(id)
    segments = path |> Path.relative_to(home) |> Path.split()

    with {:ok, file} <-
           VerifiedFile.open(home, segments, before_open: Process.get(@before_open)),
         do: {:ok, Map.merge(file, %{scan: @scan_limit, line: @line_limit})}
  end

  defp open(%Session{}, path) do
    with {:ok, fd} <- :file.open(path, [:read, :binary, :raw]) do
      case :file.read_file_info(fd) do
        {:ok, info} ->
          size = File.Stat.from_record(info).size
          {:ok, %{fd: fd, size: size, scan: :infinity, line: :infinity}}

        error ->
          :file.close(fd)
          error
      end
    end
  end

  @doc """
  Every line of the open `file`, without its line end, through
  `fun.(line, acc)`: `{:ok, acc}`, or `{:error, reason}`. A line over the
  limit is given as `:too_long`, and no more of it than the limit is ever
  held.
  """
  # A number is always less than an atom, so `:infinity` is no limit.
  def reduce(%{size: size, scan: scan}, _acc, _fun) when size > scan, do: {:error, :too_large}
  def reduce(file, acc, fun), do: reduce(file, {acc, fun}, [], 0, 0)

  defp reduce(%{scan: scan}, _state, _held, _length, read) when read > scan,
    do: {:error, :too_large}

  defp reduce(%{fd: fd} = file, state, held, length, read) do
    case :file.read(fd, @chunk) do
      {:ok, bytes} ->
        {state, held, length} = split(bytes, state, held, length, file.line)
        reduce(file, state, held, length, read + byte_size(bytes))

      :eof ->
        {acc, _fun} = finish(state, held)
        {:ok, acc}

      {:error, _reason} ->
        {:error, :missing}
    end
  end

  # `held` is the start of a line whose end has not been read, newest
  # part first, and `length` its bytes; `:skip` is a line that is too
  # long, of which nothing is held.
  defp split(bytes, state, held, length, limit) do
    case :binary.split(bytes, "\n") do
      [rest] ->
        case hold(rest, held, length, limit) do
          :skip -> {state, :skip, 0}
          held -> {state, held, length + byte_size(rest)}
        end

      [ending, rest] ->
        split(rest, finish(state, hold(ending, held, length, limit)), [], 0, limit)
    end
  end

  defp hold(_part, :skip, _length, _limit), do: :skip
  defp hold(part, _held, length, limit) when length + byte_size(part) > limit, do: :skip
  defp hold(part, held, _length, _limit), do: [part | held]

  defp finish(state, []), do: state
  defp finish({acc, fun}, :skip), do: {fun.(:too_long, acc), fun}

  defp finish({acc, fun}, held),
    do: {fun.(held |> Enum.reverse() |> IO.iodata_to_binary(), acc), fun}

  @doc "The last `bytes` bytes of the open `file`, or the whole of a shorter one."
  def tail(file, bytes) when is_integer(bytes) and bytes > 0 do
    case VerifiedFile.pread(file, max(file.size - bytes, 0), bytes) do
      {:ok, text} when is_binary(text) -> {:ok, text}
      :eof -> {:ok, ""}
      _ -> {:error, :missing}
    end
  end
end
