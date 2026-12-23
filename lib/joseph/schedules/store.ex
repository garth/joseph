defmodule Joseph.Schedules.Store do
  @moduledoc """
  Holds the schedules as they are in the vault's `schedules/` folder, and
  keeps up with the folder while the server runs.

  The folder is read again every `:poll_interval` milliseconds, and at
  once on `reload/1`. A file may arrive from an editor, from the server or
  from a sync tool on another machine, so the folder is read as a whole
  and each file compared with what was read before; nothing depends on
  being told about a change. The files are few and small, and reading
  them all is cheaper than being wrong about one.

  Every file named `<id>.md` is a schedule. Names that begin with a dot
  and files of other kinds are left alone, which covers the temporary
  files of an atomic write. A file that cannot be read as a schedule is
  listed among the problems, with the reasons, and is not a schedule
  until it is mended; the other files are not affected. A schedule whose
  file is removed is gone at the next reading.

  When a reading differs from the one before, `{:schedules_changed,
  changes}` is broadcast on the store's topic, where `changes` has the IDs
  under `:added`, `:changed` and `:removed`, and the current `:problems`.

  Options: `:name`; `:dir`, a folder to read in place of the vault's;
  `:poll_interval`, where `nil` leaves reading to `reload/1`; `:topic`;
  and `:open_timeout`, how long in milliseconds a file's open may take
  (`Joseph.VerifiedFile`'s one second unless given). A file whose open
  takes longer is one that cannot be read this time, which tests on a
  busy machine give more time.

  The same store holds the subscriptions (`Joseph.Subscriptions`), with
  `:folder` (the vault folder, default `:schedules`), `:parser` (a module
  with `parse/2`, default `Joseph.Schedules.Schedule`), `:event` (the
  message broadcast, default `:schedules_changed`) and `:label` (the word
  the log uses for a file, default `"Schedule"`). Only the schedules
  broadcast on `<topic>:runs`.
  """

  use GenServer

  require Logger

  alias Joseph.Schedules.Schedule
  alias Joseph.Vault
  alias Joseph.VerifiedFile

  @max_size 256 * 1024

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "The schedules, ordered by ID."
  def list(server \\ __MODULE__), do: GenServer.call(server, :list)

  @doc "The schedule `id`, or `nil`."
  def get(server \\ __MODULE__, id), do: GenServer.call(server, {:get, id})

  @doc "The files that are not schedules as they stand: a map of file name to problems."
  def problems(server \\ __MODULE__), do: GenServer.call(server, :problems)

  @doc "Reads the folder now. Returns what changed, as the broadcast gives it."
  def reload(server \\ __MODULE__), do: GenServer.call(server, :reload)

  @impl true
  def init(opts) do
    state = %{
      dir: opts[:dir],
      interval: opts[:poll_interval],
      topic: Keyword.get(opts, :topic, "schedules"),
      folder: Keyword.get(opts, :folder, :schedules),
      parser: Keyword.get(opts, :parser, Schedule),
      event: Keyword.get(opts, :event, :schedules_changed),
      label: Keyword.get(opts, :label, "Schedule"),
      read_opts: read_opts(opts[:open_timeout]),
      schedules: %{},
      problems: %{}
    }

    {_changes, state} = read(state)
    {:ok, wait(state)}
  end

  @impl true
  def handle_call(:list, _from, state) do
    {:reply, state.schedules |> Map.values() |> Enum.sort_by(& &1.id), state}
  end

  def handle_call({:get, id}, _from, state), do: {:reply, state.schedules[id], state}
  def handle_call(:problems, _from, state), do: {:reply, state.problems, state}

  def handle_call(:reload, _from, state) do
    {changes, state} = read(state)
    {:reply, changes, state}
  end

  @impl true
  def handle_info(:poll, state) do
    {_changes, state} = read(state)
    {:noreply, wait(state)}
  end

  defp read_opts(nil), do: [backup: true]

  defp read_opts(timeout) when is_integer(timeout) and timeout > 0,
    do: [backup: true, open_timeout: timeout, timeout: max(timeout, 5_000)]

  defp wait(%{interval: nil} = state), do: state

  defp wait(%{interval: interval} = state) do
    Process.send_after(self(), :poll, interval)
    state
  end

  defp read(state) do
    {schedules, problems, unreadable} =
      scan(state.dir || Vault.location(state.folder), state.parser, state.read_opts)

    schedules = keep_unreadable(schedules, state.schedules, unreadable)

    changes = %{
      added: ids(schedules) -- ids(state.schedules),
      removed: ids(state.schedules) -- ids(schedules),
      changed: changed(state.schedules, schedules),
      problems: problems
    }

    for {file, reasons} <- problems, state.problems[file] != reasons do
      Logger.warning("#{state.label} file #{file} is not in use: #{Enum.join(reasons, "; ")}")
    end

    if changes.added != [] or changes.removed != [] or changes.changed != [] or
         problems != state.problems do
      Phoenix.PubSub.broadcast(Joseph.PubSub, state.topic, {state.event, changes})
    end

    # The scheduler writes nothing for a schedule that is gone, so the
    # next firing it had is taken back here (`Joseph.Schedules.subscribe_runs/0`).
    if changes.removed != [] and state.event == :schedules_changed do
      Phoenix.PubSub.broadcast(Joseph.PubSub, state.topic <> ":runs", :schedule_runs_changed)
    end

    {changes, %{state | schedules: schedules, problems: problems}}
  end

  defp changed(before, now) do
    now
    |> Enum.filter(fn {id, schedule} ->
      is_map_key(before, id) and before[id].version != schedule.version
    end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.sort()
  end

  defp ids(schedules), do: schedules |> Map.keys() |> Enum.sort()

  # A file or folder that could not be read this time, as opposed to one
  # that was read and found wrong, keeps the version read before, if
  # there was one: a passing error, such as a sync tool holding the file
  # or a permission being changed, must not take a schedule or a
  # subscription away (nor what waits for it). It is listed among the
  # problems all the same.
  defp keep_unreadable(schedules, _before, []), do: schedules
  defp keep_unreadable(_schedules, before, :folder), do: before

  defp keep_unreadable(schedules, before, names) do
    Enum.reduce(names, schedules, fn name, schedules ->
      id = Path.rootname(name)

      case before do
        %{^id => schedule} -> Map.put_new(schedules, id, schedule)
        _ -> schedules
      end
    end)
  end

  # Reads every schedule file in `dir`: the schedules, the problems, and
  # the names of the files that could not be read (`:folder` when the
  # folder itself could not). A folder that does not exist yet holds no
  # schedules.
  defp scan(dir, parser, read_opts) do
    case File.ls(dir) do
      {:ok, names} ->
        names
        |> Enum.filter(&(Path.extname(&1) == ".md" and not String.starts_with?(&1, ".")))
        |> Enum.reduce({%{}, %{}, []}, fn name, {schedules, problems, unreadable} ->
          case read_file(dir, name, parser, read_opts) do
            {:ok, schedule} ->
              {Map.put(schedules, schedule.id, schedule), problems, unreadable}

            {:error, reasons} ->
              {schedules, Map.put(problems, name, reasons), unreadable}

            {:unreadable, reason} ->
              {schedules, Map.put(problems, name, [reason]), [name | unreadable]}

            :skip ->
              {schedules, problems, unreadable}
          end
        end)

      {:error, :enoent} ->
        {%{}, %{}, []}

      {:error, reason} ->
        {%{}, %{Path.basename(dir) => ["the folder cannot be read: #{format(reason)}"]}, :folder}
    end
  end

  # Read through `Joseph.VerifiedFile`, which opens the file without
  # following a link and refuses one with a second name (a hard link) or
  # one that is not a regular file, such as a FIFO that would block the
  # store, and reads at most #{div(@max_size, 1024)} KB of it, however
  # large it grows after it was looked at. A link is refused, as
  # everywhere in the vault: it could lead to any file the server's user
  # can read.
  defp read_file(dir, name, parser, read_opts) do
    path = Path.join(dir, name)

    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, size: size}} when size > @max_size ->
        too_large()

      {:ok, %File.Stat{type: :regular}} ->
        case VerifiedFile.read_whole(dir, [name], @max_size, read_opts) do
          {:ok, text} -> parse(parser, name, text)
          {:error, {:too_large, _size}} -> too_large()
          {:error, :not_found} -> refused(path)
          {:error, reason} -> {:unreadable, "the file cannot be read: #{format(reason)}"}
        end

      {:ok, %File.Stat{type: :symlink}} ->
        {:error, ["the file is a link, and links are not followed"]}

      {:error, :enoent} ->
        :skip

      {:error, reason} ->
        {:unreadable, "the file cannot be read: #{format(reason)}"}

      # A directory, a FIFO or another kind of file that is not a schedule.
      {:ok, _other} ->
        :skip
    end
  end

  defp too_large, do: {:error, ["the file is larger than #{div(@max_size, 1024)} KB"]}

  # `Joseph.VerifiedFile` refused the file or could not open it: why is
  # looked at again, for the message.
  defp refused(path) do
    case File.lstat(path) do
      {:error, :enoent} ->
        :skip

      {:ok, %File.Stat{type: :regular, links: links}} when links > 1 ->
        {:error, ["the file has another name (a hard link), and such files are not read"]}

      {:ok, %File.Stat{type: :regular}} ->
        {:unreadable, "the file cannot be opened"}

      {:ok, %File.Stat{type: :symlink}} ->
        {:error, ["the file is a link, and links are not followed"]}

      _other ->
        :skip
    end
  end

  # A parser that raises, on YAML it did not expect, makes a problem of
  # that file alone; the store goes on. Only the exception's kind is
  # given, since its message could quote the file.
  defp parse(parser, name, text) do
    if String.valid?(text),
      do: parser.parse(Path.rootname(name), text),
      else: {:error, ["the file is not UTF-8 text"]}
  rescue
    error -> {:error, ["the file could not be read (#{inspect(error.__struct__)})"]}
  end

  defp format(reason), do: reason |> :file.format_error() |> to_string()
end
