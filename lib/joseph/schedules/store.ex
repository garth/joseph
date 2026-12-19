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
  `:poll_interval`, where `nil` leaves reading to `reload/1`; and
  `:topic`.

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

  defp wait(%{interval: nil} = state), do: state

  defp wait(%{interval: interval} = state) do
    Process.send_after(self(), :poll, interval)
    state
  end

  defp read(state) do
    {schedules, problems} = scan(state.dir || Vault.location(state.folder), state.parser)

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

  # Reads every schedule file in `dir`. A folder that does not exist yet
  # holds no schedules.
  defp scan(dir, parser) do
    case File.ls(dir) do
      {:ok, names} ->
        names
        |> Enum.filter(&(Path.extname(&1) == ".md" and not String.starts_with?(&1, ".")))
        |> Enum.reduce({%{}, %{}}, fn name, {schedules, problems} ->
          case read_file(dir, name, parser) do
            {:ok, schedule} -> {Map.put(schedules, schedule.id, schedule), problems}
            {:error, reasons} -> {schedules, Map.put(problems, name, reasons)}
            :skip -> {schedules, problems}
          end
        end)

      {:error, :enoent} ->
        {%{}, %{}}

      {:error, reason} ->
        {%{}, %{Path.basename(dir) => ["the folder cannot be read: #{format(reason)}"]}}
    end
  end

  # A link is refused, as everywhere in the vault: it could lead to any
  # file the server's user can read.
  defp read_file(dir, name, parser) do
    path = Path.join(dir, name)

    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, size: size}} when size > @max_size ->
        {:error, ["the file is larger than #{div(@max_size, 1024)} KB"]}

      {:ok, %File.Stat{type: :regular}} ->
        case File.read(path) do
          {:ok, text} -> parse(parser, name, text)
          {:error, :enoent} -> :skip
          {:error, reason} -> {:error, ["the file cannot be read: #{format(reason)}"]}
        end

      {:ok, %File.Stat{type: :symlink}} ->
        {:error, ["the file is a link, and links are not followed"]}

      # A directory, or a file that went between the listing and now.
      _other ->
        :skip
    end
  end

  defp parse(parser, name, text) do
    if String.valid?(text),
      do: parser.parse(Path.rootname(name), text),
      else: {:error, ["the file is not UTF-8 text"]}
  end

  defp format(reason), do: reason |> :file.format_error() |> to_string()
end
