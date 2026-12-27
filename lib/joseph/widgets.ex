defmodule Joseph.Widgets do
  @moduledoc """
  Widgets: small cards that Joseph builds and keeps up to date, which the
  web app shows in an overlay (`JosephWeb.WidgetsComponent`). GitHub issue
  #104 has the design and `docs/widgets-plan.md` the phases.

  A widget is data, never code. Its spec (`Joseph.Widgets.Spec`) is JSON
  checked against a fixed table of node types, and the web app draws it
  with its own components. The spec and the data are kept apart, so a
  change to one never touches the other.

  Widgets live in the vault's `widgets/` folder, one folder each
  (`Joseph.Widgets.Widget` has the files), with an index, `WIDGETS.md`,
  that the server keeps, and a summary of which, as data, Joseph is given
  at launch (`index_for_prompt/0`). Every write goes through
  `Joseph.Vault` under the folder's lock, so it is atomic and one at a
  time, and the files one write changes are changed together
  (`Joseph.Vault.commit/2`), after every size is checked, so a write that
  fails part way leaves them all as they were. Every file is read through
  `Joseph.VerifiedFile`: never through a link or a second name, never
  more than its limit, and within a time limit. A deleted widget moves
  to `.deleted/<id>-<time>/`, from where `restore/2` brings back the
  latest. At most `max_deleted` copies are
  kept, and each delete removes the oldest beyond that. They do not count
  towards `max_total_bytes`, which is for the widgets in use.

  A series is `<id>/series/<name>.csv`, one point to a line. Points are
  added with `append_data/4`, replaced whole with `set_data/3`'s `:series`
  and taken away with `remove_data/4`; a point at a time the series already
  has replaces it. A date is the start of that day in the widget's `tz`,
  or the user's zone (`Joseph.Schedules.Zone.of_user/1`).

  Pictures for `image` nodes are `<id>/images/<name>`, described in
  `data.json`, and set with `set_data/3` and `append_data/4`'s `:images`
  (`Joseph.Widgets.Images`). Their count is checked from the names before
  any is read, and their bytes count towards the widget's size limits as
  they are read. `image_meta/2` and `image_bytes/3` give one to the web
  app.

  Anything else in a widget's folder counts towards its limits too. A
  write that is not a dry run first puts right what a crash part way
  through a write, or a copy that could not be removed, left there
  (`Joseph.Vault.sweep/3`), before it reads the widget, so such a
  leftover never stands in the way of the write. Each picture and each
  series file keeps the copy `data.json` describes, to the size and the
  SHA-256, wherever the crash left it, so the widget reads as all the
  old write or all the new one, and nothing is removed while that cannot
  be told. The pictures `data.json` does not describe and the series
  files of series the spec does not declare, or that `data.json` does
  not name, are removed with the write's own changes, so a write refused
  or failing part way loses none of them.

  A file that is there but cannot be read is never taken for an empty
  one: a `data.json` that cannot be read refuses every data write
  (`unreadable_data`), and a series file that cannot be read refuses
  every write that would replace it, take points out of it or drop it
  with a new spec without `drop_data` (`unreadable_series`).

  Reads are made within time limits, and those made while the folder's
  lock is held for one write share one budget, so that no write holds
  the lock for long; pictures are read before the lock is taken.

  The folder is read when asked; nothing polls it yet. A widget whose
  files fail the checks is listed with its problems and no spec.

  The user's arrangement (order, width, hidden) is `layout.json` in the
  same folder (`Joseph.Widgets.Layout`), changed with `arrange/2` from the
  overlay's Arrange mode or Joseph's `arrange_widgets` tool, and `list/0`
  gives the widgets in that order.

  Limits are under `config :joseph, :widgets` (`limits/0`), and a write
  over one is refused, never trimmed. So is a write holding anything that
  `Joseph.Secrets.secret?/2` finds a secret in, or cannot scan in full.

  Every write takes three options besides its own. `dry_run: true` makes
  every check the write would make, under the folder's lock, and writes
  nothing: it is how a task's request (`Joseph.Widgets.Requests`) is
  checked when it is made. `min_interval: true` refuses the write with
  `{:rate_limited, seconds}` when the widget was written, or a widget of
  that id deleted, less than `write_interval` seconds ago (one a second
  by default), which holds the writes that come from tasks to that rate.
  `identity:`, what `identity/1` gave for the widget, refuses the write
  with `{:widget_changed, id}` when the widget has been replaced,
  restored or given a new spec since, so that a request is applied to the
  widget it was made for or not at all.

  Each change is broadcast on the `widgets` topic as `{:widget_changed,
  id}`, and each change to the arrangement as `:widgets_arranged`. The server also keeps when a widget last changed and when the
  user last opened the overlay (`marks/0`), as preferences, so that the
  header's button can show changes not yet seen on every device; those go
  out as `{:widget_marks, marks}`.
  """

  import Ecto.Query, only: [from: 2]

  alias Joseph.Preferences.Preference
  alias Joseph.Repo
  alias Joseph.Vault
  alias Joseph.VerifiedFile
  alias Joseph.Widgets.{Images, Layout, Spec, Widget}

  require Logger

  @topic "widgets"
  @index "WIDGETS.md"
  @layout "layout.json"
  @max_layout_bytes 64 * 1024
  @deleted ".deleted"

  @defaults [
    max_widgets: 100,
    max_spec_bytes: 32 * 1024,
    max_data_bytes: 64 * 1024,
    max_notes_bytes: 8 * 1024,
    max_nodes: 60,
    max_depth: 6,
    max_series_bytes: 1024 * 1024,
    max_images: 10,
    max_image_bytes: 2 * 1024 * 1024,
    max_image_side: 4096,
    max_widget_bytes: 8 * 1024 * 1024,
    max_total_bytes: 200 * 1024 * 1024,
    max_request_bytes: 256 * 1024,
    max_requests_per_minute: 10,
    max_deleted: 20,
    write_interval: 1
  ]

  # Reads are made within a time budget (`within/2`): one file, opened
  # and read; all the files of one widget; and every read made while the
  # widgets' lock is held for one write, so that a write never holds the
  # lock long enough to keep another, such as Joseph's own inside
  # `Joseph.Sessions.while_open/2` (15 seconds), from its turn. Pictures
  # are read before the lock is taken, within `@images_timeout`, and a
  # write waits for its turn at the lock at most `@lock_wait`, so the
  # worst case of one of Joseph's writes is about 4 + 4 + 4 seconds and
  # what the commit takes, inside the 15.
  @read_timeout 2_000
  @widget_read_budget 3_000
  @locked_read_budget 4_000
  @lock_wait 4_000
  @deadline {__MODULE__, :read_deadline}
  @before_open {__MODULE__, :before_open}
  @image_changed "the image is missing or has changed"
  @late "the file could not be read in time"
  @unopened "the file cannot be opened"

  @doc "The limits in force: `config :joseph, :widgets` over the defaults."
  def limits, do: Keyword.merge(@defaults, Application.get_env(:joseph, :widgets) || [])

  defp limit(key), do: Keyword.fetch!(limits(), key)

  def topic, do: @topic

  @doc """
  Runs `fun` under the widgets' lock and returns what it returns. A change
  that takes away a feeder's right to write (its schedule changed, paused,
  deleted or run again) is made so: once it has returned, no write of a
  feeder that did not see it is still under way, and every later one
  checks it under the same lock (`Joseph.Widgets.Requests.feeder/1`).
  `fun` must never call a session's process.
  """
  def exclusive(fun) when is_function(fun, 0), do: locked(fun, :infinity)

  @doc """
  What binds a request to the widget it was made for: when the widget was
  made and its version, as `%{"created" => text, "version" => n}`. A
  widget deleted and made again, restored or given a new spec has another.
  Setting data keeps it.
  """
  def identity(%Widget{created: created, version: version}) do
    %{
      "created" => created && created |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
      "version" => version
    }
  end

  def subscribe, do: Phoenix.PubSub.subscribe(Joseph.PubSub, @topic)

  @doc "Where the widgets are."
  def dir, do: Vault.location(:widgets)

  # Reading ----------------------------------------------------------------

  @doc """
  Every widget, hidden ones included, in the user's order (`layout/0`):
  first those the layout names, in its order, then the rest in the order
  they were made. Each carries the user's `width` and `hidden`. A widget
  whose files cannot be read has `spec: nil` and its `problems`.
  """
  def list do
    widgets =
      Enum.map(heads_by_age(), fn head ->
        within(@widget_read_budget, fn -> load_files(head) end)
      end)

    Layout.place(layout(), widgets)
  end

  @doc """
  `widgets`, as `list/0` gave them, put in the user's order again after a
  change to the arrangement, without reading their files.
  """
  def arranged(widgets) when is_list(widgets) do
    widgets
    |> Enum.map(&%{&1 | width: nil, hidden: false})
    |> Enum.sort_by(&age/1)
    |> then(&Layout.place(layout(), &1))
  end

  # Every widget's `widget.md` alone, in the order they were made: enough
  # to know which there are, to order them and to index them, without
  # their data and series.
  defp heads_by_age do
    case File.ls(dir()) do
      {:ok, names} ->
        names
        |> Enum.filter(&Spec.id?/1)
        |> Enum.map(&read_head/1)
        |> Enum.reject(&is_nil/1)
        |> Enum.sort_by(&age/1)

      {:error, _reason} ->
        []
    end
  end

  defp age(widget), do: {widget.created && DateTime.to_unix(widget.created), widget.id}

  defp live_ids, do: Enum.map(heads_by_age(), & &1.id)

  @doc """
  The user's arrangement, from `layout.json` (`Joseph.Widgets.Layout`).
  With no file, or one that cannot be read, it is empty, and the widgets
  show in the order they were made.
  """
  def layout, do: elem(read_layout(), 1)

  # The layout, and `:late` instead of `:ok` when layout.json was there
  # but not read in time, so that the index is not written in an order
  # that is not the user's.
  defp read_layout do
    with {:ok, text} <- read_text([@layout], @max_layout_bytes),
         {:ok, layout} <- Layout.parse(text) do
      {:ok, layout}
    else
      {:error, :enoent} ->
        {:ok, %Layout{}}

      # The server's own words, from read_text/2 and Layout.parse/1.
      {:error, reason} ->
        Logger.warning("The widgets' layout.json is passed over: #{reason}")
        {if(reason == @late, do: :late, else: :ok), %Layout{}}
    end
  end

  @doc "The widget `id`: `{:ok, widget}` or `{:error, :not_found}`."
  def get(id) do
    case Spec.id?(id) && read(id) do
      %Widget{} = widget -> {:ok, widget}
      _ -> {:error, :not_found}
    end
  end

  # `series: false` leaves the series out, for a reader that needs only
  # the spec and the data. All of one widget's files are read within
  # `@widget_read_budget` (and within what is left of the lock's budget
  # when the lock is held), so a file that holds the reader up costs it no
  # more than that.
  defp read(id, opts \\ []) do
    within(@widget_read_budget, fn -> id |> read_head() |> load_files(opts) end)
  end

  # A widget's `widget.md` alone. One whose spec fails the checks has
  # `spec: nil`, its problems, `spec_problem` saying why and what its
  # front matter still says of it, without any string that holds a
  # secret (`Joseph.Widgets.Widget.put_head/2`). One that cannot be read
  # at all (a link, a second name, too big, not UTF-8) has
  # `spec_problem: :unreadable` and nothing more, and is never repaired:
  # what it holds is unknown.
  defp read_head(id) do
    with {:ok, folder} <- Vault.resolve(:widgets, id),
         {:ok, %File.Stat{type: :directory}} <- File.lstat(folder) do
      case read_text([id, "widget.md"], limit(:max_spec_bytes)) do
        {:ok, text} ->
          case Widget.read(id, text, limits()) do
            {:ok, widget} -> widget
            {:error, broken} -> broken
          end

        {:error, :enoent} ->
          nil

        {:error, reason} ->
          %Widget{
            id: id,
            spec_problem: :unreadable,
            problems: [%{path: "widget.md", message: reason}]
          }
      end
    else
      _ -> nil
    end
  end

  # The data, series and images of a widget whose spec has been read.
  defp load_files(widget, opts \\ [])

  defp load_files(%Widget{spec: %{}} = widget, opts) do
    loaded =
      widget
      |> read_data()
      |> then(&if(opts[:series] == false, do: &1, else: read_series(&1)))
      |> read_images()

    # A write may have replaced a picture after data.json was read, so a
    # picture that does not match is looked at once more, data.json with it.
    # The second look is kept unless it found something wrong that the
    # first did not: a read that ran out of time, or met a write of its
    # own, must not take away what the first one had.
    if opts[:again] != false and Enum.any?(loaded.problems, &(&1.message == @image_changed)) do
      again = load_files(widget, Keyword.put(opts, :again, false))
      if again.problems -- loaded.problems == [], do: again, else: loaded
    else
      loaded
    end
  end

  defp load_files(other, _opts), do: other

  # A data.json that is there but cannot be read (too big, not UTF-8, not
  # a JSON object, a link, a second name) is named and marked, so that no
  # write replaces the values it holds with only those the write gives.
  defp read_data(widget) do
    case read_text([widget.id, "data.json"], limit(:max_data_bytes)) do
      {:ok, text} ->
        Widget.put_data(widget, text)

      {:error, :enoent} ->
        widget

      {:error, reason} ->
        %{
          widget
          | data_problem: reason,
            problems: widget.problems ++ [%{path: "data.json", message: reason}]
        }
    end
  end

  # A series file that is there but cannot be read (a link, a second
  # name, too big, not UTF-8, not opened or read in time) is named and
  # marked, as data.json is, so that no write replaces the points it
  # holds with only those the write gives, or drops it unasked: it is
  # shown with no points, and `check_series/2` refuses a write that
  # changes it.
  #
  # Once data.json names the series files (`Joseph.Widgets.Widget`), a
  # file it does not name is not read: it is what a write cut off before
  # its data.json was in place began, so the series reads as data.json
  # has it, and the next write removes the file (`strays/1`).
  defp read_series(widget) do
    Enum.reduce(widget.spec["data"]["series"], widget, fn {name, _about}, widget ->
      read_series(widget, name, named_series?(widget.described_series, name))
    end)
  end

  defp read_series(widget, name, false) do
    widget = Widget.put_series(widget, name, "")

    case Vault.resolve(:widgets, series_path(widget.id, name)) do
      {:ok, path} when is_binary(path) ->
        if File.exists?(path),
          do: %{
            widget
            | problems:
                widget.problems ++
                  [
                    %{
                      path: "series/#{name}.csv",
                      message:
                        "data.json does not name this file, so it is not read: a write cut " <>
                          "off part way left it, and the next write removes it"
                    }
                  ]
          },
          else: widget

      _ ->
        widget
    end
  end

  defp read_series(widget, name, true) do
    case read_text([widget.id, "series", name <> ".csv"], limit(:max_series_bytes)) do
      {:ok, text} ->
        Widget.put_series(widget, name, text)

      {:error, :enoent} ->
        Widget.put_series(widget, name, "")

      {:error, reason} ->
        %{
          widget
          | series: Map.put(widget.series, name, []),
            series_problems: Map.put(widget.series_problems, name, reason),
            problems: widget.problems ++ [%{path: "series/#{name}.csv", message: reason}]
        }
    end
  end

  # Whether data.json names the series file: always, when it says nothing
  # of the files (an earlier release, or a record that cannot be read).
  defp named_series?(%{} = described, name), do: Map.has_key?(described, name)
  defp named_series?(_described, _name), do: true

  # An image data.json describes must be there, a regular file with one
  # name of the size described (a second name that is `Joseph.Vault`'s own
  # copy, kept for a moment while a write replaces the file, is allowed);
  # one that is not is left out and named. Its bytes are checked when it
  # is served (`image_bytes/3`).
  defp read_images(widget) do
    Enum.reduce(widget.images, widget, fn {name, meta}, widget ->
      bytes = meta["bytes"]

      with {:ok, path} <- Vault.resolve(:widgets, image_path(widget.id, name)),
           {:ok, %File.Stat{type: :regular, size: ^bytes} = stat} <- File.lstat(path),
           true <- VerifiedFile.one_name?(path, stat, backup: true) do
        widget
      else
        _ ->
          %{
            widget
            | images: Map.delete(widget.images, name),
              problems:
                widget.problems ++
                  [%{path: "images/#{name}", message: @image_changed}]
          }
      end
    end)
  end

  @doc """
  The description of the image `name` of the widget `id` in its
  `data.json`, for the web app: `{:ok, meta}` or `:error`. Only an image
  of a widget whose files pass the checks is described.
  """
  def image_meta(id, name) do
    with true <- Spec.id?(id) and Images.name?(name),
         %Widget{spec: %{}} = widget <- read(id, series: false),
         %{} = meta <- widget.images[name] do
      {:ok, meta}
    else
      _ -> :error
    end
  end

  @doc """
  The image `name` of the widget `id`, for the web app: `{:ok, bytes,
  meta}`, or `:error`. Only an image that `data.json` describes is given,
  read as `image_bytes/3` reads it.
  """
  def image(id, name, again \\ true) do
    with {:ok, meta} <- image_meta(id, name) do
      case image_bytes(id, name, meta) do
        {:ok, bytes} -> {:ok, bytes, meta}
        # A write may have replaced the picture after its description was
        # read, so the two are read once more, together.
        :error when again -> image(id, name, false)
        :error -> :error
      end
    end
  end

  @doc """
  The bytes of the image `name` of the widget `id` that `meta`, from
  `image_meta/2`, describes: `{:ok, bytes}` or `:error`. The file is opened
  by `Joseph.VerifiedFile`, so never through a link or a second name, and
  never more than the bytes described are read. What is read must be what
  `data.json` describes, to the SHA-256, and its type and size are told
  again from the bytes.
  """
  def image_bytes(id, name, %{} = meta) do
    max = min(meta["bytes"], limit(:max_image_bytes))

    with true <- Spec.id?(id) and Images.name?(name),
         {:ok, bytes} <- read_image([id, "images", name], max),
         true <- byte_size(bytes) == meta["bytes"],
         true <- Images.digest(bytes) == meta["sha256"],
         {:ok, checked} <- Images.check(name, bytes, limits()),
         true <- Map.take(checked, ~w(type width height)) == Map.take(meta, ~w(type width height)) do
      {:ok, bytes}
    else
      _ -> :error
    end
  end

  # A picture's bytes. Like `read_text/2`, it reads once more when a write
  # replaced the file as it was opened.
  defp read_image(segments, max, again \\ true) do
    case VerifiedFile.read_whole(dir(), segments, max,
           timeout: @read_timeout,
           backup: true,
           before_open: before_open()
         ) do
      {:error, :not_found} = refusal ->
        if again and refused(segments) == {:error, @unopened},
          do: read_image(segments, max, false),
          else: refusal

      result ->
        result
    end
  end

  # The text of the file at `segments` in the widgets folder, opened by
  # `Joseph.VerifiedFile` and never more than `max` bytes read, within
  # `@read_timeout` and what is left of the reader's budget (`within/2`).
  # A link, or a file with a second name, is refused, as everywhere in the
  # vault; a second name that is the vault's own copy, which
  # `Joseph.Vault.commit/2` keeps for a moment while it replaces a file,
  # is not a second name. Reads are made outside the widgets' lock too, so
  # one can come as a write replaces the file: the file opened is then no
  # longer the one at that place, and it is refused although the file
  # there is whole. Such a read is made once more.
  defp read_text(segments, max, again \\ true) do
    timeout = min(@read_timeout, time_left())

    result =
      if timeout <= 0,
        do: {:error, :timeout},
        else:
          VerifiedFile.read_whole(dir(), segments, max,
            timeout: timeout,
            backup: true,
            before_open: before_open()
          )

    case result do
      {:ok, text} ->
        if String.valid?(text), do: {:ok, text}, else: {:error, "the file is not UTF-8 text"}

      {:error, {:too_large, size}} when is_integer(size) ->
        {:error, "the file is #{size} bytes, over the limit of #{max}"}

      {:error, {:too_large, nil}} ->
        {:error, "the file is over the limit of #{max} bytes"}

      {:error, :not_found} ->
        case refused(segments) do
          {:error, @unopened} when again -> read_text(segments, max, false)
          refusal -> refusal
        end

      {:error, :timeout} ->
        {:error, @late}

      {:error, reason} when is_atom(reason) ->
        {:error, "the file cannot be read: #{:file.format_error(reason)}"}

      {:error, _reason} ->
        {:error, "the file cannot be read"}
    end
  end

  # Why a file was not opened, for the message: a folder on the way, or
  # the file itself, that is a link, a second name, or not a file.
  defp refused(segments) do
    {folders, [name]} = Enum.split(segments, -1)
    root = dir()
    on_the_way = Enum.scan(folders, root, &Path.join(&2, &1))

    if Enum.any?([root | on_the_way], &match?({:ok, %File.Stat{type: :symlink}}, File.lstat(&1))) do
      {:error, "the path passes through a link, and links are not followed"}
    else
      path = Path.join([root | folders] ++ [name])

      case File.lstat(path) do
        {:error, :enoent} ->
          {:error, :enoent}

        {:ok, %File.Stat{type: :symlink}} ->
          {:error, "the file is a link, and links are not followed"}

        {:ok, %File.Stat{type: :regular} = stat} ->
          if VerifiedFile.one_name?(path, stat, backup: true),
            do: {:error, @unopened},
            else: {:error, "the file has more than one name"}

        {:ok, _other} ->
          {:error, "it is not a file"}

        {:error, reason} ->
          {:error, "the file cannot be read: #{:file.format_error(reason)}"}
      end
    end
  end

  # Reading within a time budget -------------------------------------------

  # Runs `fun` with a deadline for the reads it makes `budget` from now,
  # or the one already set when that comes first.
  defp within(budget, fun) do
    previous = Process.get(@deadline)
    deadline = System.monotonic_time(:millisecond) + budget
    Process.put(@deadline, if(previous, do: min(previous, deadline), else: deadline))

    try do
      fun.()
    after
      if previous, do: Process.put(@deadline, previous), else: Process.delete(@deadline)
    end
  end

  defp time_left do
    case Process.get(@deadline) do
      nil -> @read_timeout
      deadline -> deadline - System.monotonic_time(:millisecond)
    end
  end

  # A test makes a read wait or fail where it chooses with a function
  # under `@before_open` in the reading process's dictionary, which is
  # given each path just before it is opened (`Joseph.VerifiedFile`'s
  # `:before_open`, run in the process that opens).
  defp before_open, do: Process.get(@before_open)

  # Writing ----------------------------------------------------------------

  @doc """
  Makes a widget. `opts`: `:notes`, `:by` (who asked, kept as
  `requested_by`), `:fed_by` (the schedule that feeds it) and `:now`. Returns `{:ok, widget}` or an error:
  `{:invalid_id, id}`, `{:exists, id}`, `{:invalid_spec, problems}`,
  `{:limit, text}` or `:secret`.
  """
  def create(id, spec, opts \\ []) do
    now = now(opts)
    opts = who(opts, :requested_by)

    with :ok <- check_id(id),
         {:ok, spec} <- check_spec(spec),
         :ok <- check_notes(opts[:notes]),
         :ok <- check_secret(spec, opts[:notes]) do
      locked(fn ->
        deleted_at = latest_deleted_at(id)

        cond do
          File.exists?(Path.join(dir(), id)) ->
            {:error, {:exists, id}}

          count() >= limit(:max_widgets) ->
            {:error, {:limit, "there are #{count()} widgets of #{limit(:max_widgets)} allowed"}}

          # A widget made in the second its namesake was deleted would have
          # the same `identity/1`, and a request for the old one could be
          # applied to it.
          deleted_at != nil and DateTime.compare(deleted_at, now) != :lt ->
            {:error, {:rate_limited, 1}}

          true ->
            widget = %Widget{
              id: id,
              spec: spec,
              notes: opts[:notes] || "",
              version: 1,
              created: now,
              modified: now,
              requested_by: opts[:by],
              fed_by: opts[:fed_by]
            }

            with :ok <- check_rate([deleted_at], opts),
                 {:ok, widget} <- check_spec_size(widget),
                 :ok <- check_data_size(widget),
                 :ok <- check_sizes(widget, [], 0) do
              if opts[:dry_run] do
                {:ok, widget}
              else
                with :ok <-
                       commit([
                         {id <> "/data.json", Widget.data_file(widget)},
                         {id <> "/widget.md", Widget.to_file(widget)}
                       ]) do
                  write_index()
                  changed(widget, opts)
                end
              end
            end
        end
      end)
    end
  end

  @doc """
  Replaces a widget's spec, and its notes when `:notes` is given. With
  `:version`, a whole number above 0, the widget must still be at that
  version, or the answer is `{:conflict, version}`; anything else given
  as the version is refused (`{:invalid_version, given}`), never taken as
  none. A spec that drops a value the widget holds, or changes its type,
  is refused (`{:drops_data, names}`) unless `drop_data: true`, which
  then removes those values. `:fed_by` replaces the schedule that feeds
  it, and `nil` clears it; left out, it stays.

  It also repairs a widget whose `widget.md` fails the checks: the new
  spec takes the place of the old, the version, notes and the rest of the
  front matter that can still be read are carried on, and what the data
  holds is checked against the new spec, so that a value it does not
  declare, or not with that type, or a series file it does not declare,
  is lost only with `drop_data: true`.
  """
  def update(id, spec, opts \\ []) do
    now = now(opts)
    opts = who(opts, :requested_by)

    with :ok <- check_version_given(opts[:version]),
         {:ok, spec} <- check_spec(spec),
         :ok <- check_notes(opts[:notes]),
         :ok <- check_secret(spec, opts[:notes]) do
      locked(fn ->
        sweep(id, opts)

        with {:ok, before} <- get(id),
             :ok <- check_repairable(before),
             :ok <- check_identity(before, opts),
             :ok <- check_rate(written_at(before), opts),
             :ok <- check_version(before, opts[:version]),
             {:ok, widget, values, gone, dropped?} <-
               keep_data(before, spec, opts[:drop_data] == true),
             :ok <- if(dropped?, do: check_data(widget), else: :ok) do
          # What a crash or a failed removal left, found from the widget as
          # it was: the series files its old spec does not declare and the
          # pictures data.json does not describe. A widget being repaired
          # has no old spec, so its series files are left to the new one,
          # which keeps those it declares and drops the rest (`gone`).
          strays = strays(before)

          widget = %{
            widget
            | spec: spec,
              notes: opts[:notes] || widget.notes,
              version: (widget.version || 0) + 1,
              created: widget.created || now,
              modified: now,
              requested_by: opts[:by] || widget.requested_by,
              fed_by: Keyword.get(opts, :fed_by, widget.fed_by),
              values: values,
              series: Map.drop(widget.series, gone)
          }

          gone_paths = Enum.map(gone, &series_path(id, &1))

          extra =
            extra(id, own_files(before) ++ own_files(widget) ++ gone_paths ++ strays)

          # Everything is checked before anything is written, and the
          # files are changed together (`commit/1`), the series the spec
          # drops and the strays removed with them, so a write refused or
          # failing part way loses nothing.
          with {:ok, widget} <- check_spec_size(widget),
               :ok <- check_data_size(widget),
               :ok <- check_sizes(widget, [], extra),
               :ok <- if(opts[:dry_run], do: :dry_run, else: :ok),
               :ok <-
                 commit(
                   Enum.map(Enum.uniq(gone_paths ++ strays), &{&1, :delete}) ++
                     if(dropped?, do: [{id <> "/data.json", Widget.data_file(widget)}], else: []) ++
                     [{id <> "/widget.md", Widget.to_file(widget)}]
                 ) do
            write_index()
            changed(widget, opts)
          else
            :dry_run -> {:ok, widget}
            error -> error
          end
        end
      end)
    end
  end

  @doc """
  Sets values: each one given replaces the one held, `nil` removes it, and
  the rest stay. Each series in `:series` (a map of name to points, as
  `Joseph.Widgets.Spec.validate_points/3` takes them) is replaced whole.
  `:error` is a short message shown on the card; any write without one
  clears it. `opts`: also `:by` and `:now`.

  `:images` sets pictures (`Joseph.Widgets.Images`): a map from an
  image's name to where its bytes come from, a files area's address as
  `Images.read_source/3` takes it, or `{:bytes, binary}`, or `nil`, which
  removes the image. `:image_scope` says which files areas an address may
  name: `:any` (the default, for Joseph) or `{:task, id}`. The other
  images stay.
  """
  def set_data(id, values, opts \\ []),
    do: write_points(id, values, opts[:series] || %{}, :replace, opts)

  @doc """
  Sets values as `set_data/3` does and adds points to series. A point at a
  time a series already has replaces it. Both take `:only_if`, a function
  given the widget as it stands under the folder's lock, which must return
  `:ok` for the write to go ahead.
  """
  def append_data(id, values, series, opts \\ []),
    do: write_points(id, values, series || %{}, :append, opts)

  defp write_points(id, values, series, mode, opts) do
    now = now(opts)
    opts = who(opts, :updated_by)
    error = opts[:error]

    with :ok <- check_error(error),
         :ok <- check_secret_values(values, error),
         {:ok, {wanted, problems}} <- image_plan(opts[:images]) do
      # The pictures are read before the lock is taken, so that reading
      # them never holds up another write; what they take is held to the
      # widget's room under the lock. What the read found is given only
      # after the checks that come first.
      pictures = read_pictures(id, wanted, problems, opts)

      locked(fn ->
        sweep(id, opts)

        with {:ok, before} <- get_good(id),
             :ok <- check_data(before),
             :ok <- check_identity(before, opts),
             :ok <- only_if(before, opts),
             :ok <- check_rate(written_at(before), opts),
             {:ok, values} <- check_values(values || %{}, before),
             {:ok, points} <- check_points(series, before),
             :ok <- check_series(before, Map.keys(points)),
             :ok <- check_image_count(before, wanted),
             {:ok, images} <- pictures do
          merged =
            before.values
            |> Map.merge(values)
            |> Map.reject(fn {_name, value} -> is_nil(value) end)

          changed_series =
            Map.new(points, fn {name, new} ->
              {name, if(mode == :append, do: Spec.tidy(before.series[name] ++ new), else: new)}
            end)

          names = Map.keys(changed_series)
          strays = strays(before)
          extra = extra(id, own_files(before) ++ strays)

          # Without the images named, which take the room the rest leaves.
          widget = %{
            before
            | values: merged,
              series: Map.merge(before.series, changed_series),
              images: Map.drop(before.images, Enum.map(wanted, &elem(&1, 0))),
              updated_at: now,
              updated_by: opts[:by],
              error: error
          }

          with :ok <- check_room(widget, images, extra) do
            widget = %{
              widget
              | images:
                  Map.merge(widget.images, Map.new(for {n, {meta, _}} <- images, do: {n, meta}))
            }

            widget = stamp_data_change(widget, before, now)

            with :ok <- check_sizes(widget, names, extra),
                 :ok <- check_data_size(widget),
                 :ok <- if(opts[:dry_run], do: :dry_run, else: :ok),
                 :ok <-
                   commit(
                     Enum.map(strays, &{&1, :delete}) ++
                       series_changes(widget, names) ++
                       Enum.map(images, fn
                         {name, nil} -> {image_path(id, name), :delete}
                         {name, {_meta, bytes}} -> {image_path(id, name), bytes}
                       end) ++ [{id <> "/data.json", Widget.data_file(widget)}]
                   ) do
              changed(widget, opts, visible?(widget, before))
            else
              :dry_run -> {:ok, widget}
              error -> error
            end
          end
        end
      end)
    end
  end

  @doc """
  Removes values, by name, and points: each item of `series` is a series'
  name, which empties it, or `%{"name" => name, "from" => time, "to" =>
  time}`, which takes away the points from `from` to `to`, both included
  and either left out for no bound. `opts`: `:by` and `:now`. A series
  whose file cannot be read can only be emptied whole, which keeps
  nothing of it whatever it held.
  """
  def remove_data(id, names, series, opts \\ []) do
    now = now(opts)
    opts = who(opts, :updated_by)

    with {:ok, names} <- removal_names(names) do
      locked(fn -> remove_locked(id, names, series, now, opts) end)
    end
  end

  defp removal_names(nil), do: {:ok, %{}}

  defp removal_names(names) when is_list(names) do
    if Enum.all?(names, &is_binary/1),
      do: {:ok, Map.new(names, &{&1, nil})},
      else: removal_names(:invalid)
  end

  defp removal_names(_names),
    do: {:error, {:invalid_data, [%{path: "/values", message: "expected a list of names"}]}}

  defp remove_locked(id, names, series, now, opts) do
    sweep(id, opts)

    with {:ok, widget} <- get_good(id),
         :ok <- check_data(widget),
         :ok <- check_identity(widget, opts),
         :ok <- check_rate(written_at(widget), opts),
         {:ok, values} <- check_values(names, widget),
         {:ok, cuts} <- check_cuts(series || [], widget),
         :ok <-
           check_series(widget, for({name, from, to} <- cuts, {from, to} != {nil, nil}, do: name)) do
      # Each cut takes its points from what the cuts before it left, so
      # two ranges of one series both go.
      changed_series =
        Enum.reduce(cuts, %{}, fn {name, from, to}, acc ->
          points = Map.get(acc, name, widget.series[name])
          Map.put(acc, name, Enum.reject(points, &inside?(&1, from, to)))
        end)

      strays = strays(widget)
      names = Map.keys(changed_series)
      extra = extra(id, own_files(widget) ++ strays ++ Enum.map(names, &series_path(id, &1)))

      before = widget

      widget = %{
        widget
        | values: Map.drop(widget.values, Map.keys(values)),
          series: Map.merge(widget.series, changed_series),
          updated_at: now,
          updated_by: opts[:by]
      }

      widget = stamp_data_change(widget, before, now)

      # Every size is checked before anything is written.
      with :ok <- check_sizes(widget, names, extra),
           :ok <- check_data_size(widget),
           :ok <- if(opts[:dry_run], do: :dry_run, else: :ok),
           :ok <-
             commit(
               Enum.map(strays, &{&1, :delete}) ++
                 series_changes(widget, names) ++
                 [{id <> "/data.json", Widget.data_file(widget)}]
             ) do
        changed(widget, opts, visible?(widget, before))
      else
        :dry_run -> {:ok, widget}
        error -> error
      end
    end
  end

  defp inside?({at, _v}, from, to) do
    (from == nil or DateTime.compare(at, from) != :lt) and
      (to == nil or DateTime.compare(at, to) != :gt)
  end

  defp check_cuts(list, widget) when is_list(list) do
    declared = widget.spec["data"]["series"]
    zone = zone(widget)

    {cuts, problems} =
      list
      |> Enum.with_index()
      |> Enum.reduce({[], []}, fn {item, i}, {cuts, problems} ->
        path = "/series/#{i}"

        case item do
          name when is_binary(name) and is_map_key(declared, name) ->
            {[{name, nil, nil} | cuts], problems}

          %{"name" => name} = cut when is_map_key(declared, name) ->
            extra = cut |> Map.keys() |> Enum.reject(&(&1 in ["name", "from", "to"]))
            from = bound(cut["from"], zone)
            to = bound(cut["to"], zone)

            cond do
              extra != [] ->
                message =
                  "a range takes name, from and to, and no " <>
                    Enum.map_join(extra, ", ", &to_string/1)

                {cuts, [%{path: path, message: message} | problems]}

              from == :error or to == :error ->
                {cuts, [%{path: path, message: "from and to are dates or instants"} | problems]}

              true ->
                {[{name, from, to} | cuts], problems}
            end

          _other ->
            {cuts,
             [
               %{
                 path: path,
                 message:
                   "expected the name of a declared series, or " <>
                     ~s({"name": name, "from": time, "to": time})
               }
               | problems
             ]}
        end
      end)

    if problems == [],
      do: {:ok, Enum.reverse(cuts)},
      else: {:error, {:invalid_data, Enum.reverse(problems)}}
  end

  defp check_cuts(_list, _widget),
    do: {:error, {:invalid_data, [%{path: "/series", message: "expected a list"}]}}

  # An end of a range: none, or a date or an instant.
  defp bound(nil, _zone), do: nil
  defp bound(text, zone) when is_binary(text), do: Spec.instant(text, zone) || :error
  defp bound(_other, _zone), do: :error

  # The images a write names, as `{images, problems}`: `[{name, source}]`
  # in order of name, with `nil` for one to remove, and the problems of
  # those whose name or source is not of the right form, which are left
  # out and reported with what reading the rest finds. Nothing is read
  # here, but a source that looks like a secret refuses the write, since
  # a request keeps its sources.
  defp image_plan(nil), do: {:ok, {[], []}}
  defp image_plan(images) when images == %{}, do: {:ok, {[], []}}

  defp image_plan(%{} = images) do
    limits = limits()

    {good, problems} =
      images
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.reduce({[], []}, fn {name, source}, {good, problems} ->
        case image_problem(name, source, limits) do
          nil -> {[{name, source} | good], problems}
          message -> {good, [%{path: "/images/#{name}", message: message} | problems]}
        end
      end)

    sources = for {_name, source} <- images, is_binary(source), do: source

    if check_secret(sources) == :ok,
      do: {:ok, {Enum.reverse(good), Enum.reverse(problems)}},
      else: {:error, :secret}
  end

  defp image_plan(_images),
    do:
      {:error,
       {:invalid_data,
        [%{path: "/images", message: "expected an object of image name to a file's address"}]}}

  defp image_problem(name, source, limits) do
    cond do
      not Images.name?(name) ->
        {:error, text} = Images.check(name, "", limits)
        text

      is_nil(source) or is_binary(source) or match?({:bytes, b} when is_binary(b), source) ->
        nil

      true ->
        "expected the address of a file in a files area, such as /files/<task id>/chart.png"
    end
  end

  # How many images the widget would hold, counted from the names alone,
  # before any is read, so that no number of names pointing at one file
  # gets them all read.
  defp check_image_count(widget, wanted) do
    {removed, set} = Enum.split_with(wanted, fn {_name, source} -> is_nil(source) end)

    names =
      widget.images
      |> Map.keys()
      |> MapSet.new()
      |> MapSet.difference(MapSet.new(removed, &elem(&1, 0)))
      |> MapSet.union(MapSet.new(set, &elem(&1, 0)))

    max = limit(:max_images)

    if MapSet.size(names) > max,
      do:
        {:error,
         {:limit,
          "#{widget.id} would hold #{MapSet.size(names)} images of #{max} allowed; " <>
            "remove one with null first"}},
      else: :ok
  end

  @images_timeout 4_000

  # Each image named, read and checked, as `{name, {meta, bytes}}`, or
  # `{name, nil}` for one to remove. They are read before the widgets'
  # lock is taken, so the widget's own room is not known yet: the bytes
  # are held to what any widget may hold (its own limit and every
  # widget's together), counted as they are read, so a read stops at the
  # first that cannot fit, and `check_room/3` holds them to the widget's
  # room under the lock. Every read is done within `@images_timeout` in
  # all, and no more names are read than a widget may hold. With
  # `:image_pins`, an image's bytes must have the SHA-256 pinned for its
  # name. Every other problem is reported, with its path.
  defp read_pictures(_id, [], [], _opts), do: {:ok, []}

  defp read_pictures(id, wanted, problems, opts) do
    limits = limits()
    scope = opts[:image_scope] || :any
    pins = opts[:image_pins] || %{}
    deadline = System.monotonic_time(:millisecond) + @images_timeout
    room = min(limit(:max_widget_bytes), limit(:max_total_bytes))
    count = Enum.count(wanted, fn {_name, source} -> source != nil end)

    if count > limit(:max_images) do
      {:error,
       {:limit,
        "#{id} would hold #{count} images of #{limit(:max_images)} allowed; " <>
          "remove one with null first"}}
    else
      wanted
      |> Enum.reduce_while({[], Enum.reverse(problems), room}, fn
        {name, nil}, {done, problems, room} ->
          {:cont, {[{name, nil} | done], problems, room}}

        {name, source}, {done, problems, room} ->
          left = deadline - System.monotonic_time(:millisecond)
          path = "/images/#{name}"

          result =
            cond do
              left <= 0 -> {:error, :late}
              room <= 0 -> {:error, :no_room}
              true -> image_source(source, scope, limits, max: room, timeout: left)
            end

          with {:ok, bytes} <- result,
               {:ok, meta} <- Images.check(name, bytes, limits),
               :ok <- pinned(meta, pins[name]) do
            {:cont, {[{name, {meta, bytes}} | done], problems, room - byte_size(bytes)}}
          else
            {:error, :no_room} ->
              {:halt, {:error, {:limit, no_room(id)}}}

            {:error, :late} ->
              {:halt, {:error, {:limit, "the pictures could not all be read in time"}}}

            {:error, text} ->
              {:cont, {done, [%{path: path, message: text} | problems], room}}
          end
      end)
      |> case do
        {:error, _} = error -> error
        {done, [], _room} -> {:ok, Enum.reverse(done)}
        {_done, problems, _room} -> {:error, {:invalid_data, Enum.sort_by(problems, & &1.path)}}
      end
    end
  end

  # The pictures read must fit the room the widget has left without them.
  defp check_room(widget, images, extra) do
    taken = Enum.sum(for {_name, {_meta, bytes}} <- images, do: byte_size(bytes))

    if taken > 0 and taken > room(widget, extra),
      do: {:error, {:limit, no_room(widget.id)}},
      else: :ok
  end

  defp image_source({:bytes, bytes}, _scope, _limits, opts) do
    if byte_size(bytes) > opts[:max], do: {:error, :no_room}, else: {:ok, bytes}
  end

  defp image_source(source, scope, limits, opts) do
    case Images.read_source(source, scope, limits, opts) do
      {:error, :no_room} -> {:error, :no_room}
      other -> other
    end
  end

  defp pinned(_meta, nil), do: :ok
  defp pinned(%{"sha256" => pin}, pin), do: :ok

  defp pinned(_meta, _pin),
    do:
      {:error,
       "the file has changed since the request was made; ask the task to send the request again"}

  # The bytes the images being read may take: what the widget's own limit
  # and the limit on every widget together leave after the rest of it.
  defp room(widget, extra) do
    rest = widget_bytes(widget) + extra

    min(
      limit(:max_widget_bytes) - rest,
      limit(:max_total_bytes) - live_bytes(widget.id) - rest
    )
  end

  defp no_room(id),
    do:
      "#{id} would be over its limit of #{bytes(limit(:max_widget_bytes))}, or the " <>
        "widgets over theirs of #{bytes(limit(:max_total_bytes))}, with these pictures; " <>
        "send fewer or smaller ones"

  defp image_path(id, name), do: "#{id}/images/#{name}"
  defp series_path(id, name), do: "#{id}/series/#{name}.csv"

  # The series files a write changes: an emptied series' file is removed.
  defp series_changes(widget, names) do
    for name <- names do
      case widget.series[name] do
        [] -> {series_path(widget.id, name), :delete}
        points -> {series_path(widget.id, name), Widget.series_file(points)}
      end
    end
  end

  # The files of a widget changed together (`Joseph.Vault.commit/2`).
  defp commit(changes) do
    case Vault.commit(:widgets, changes) do
      :ok -> :ok
      {:error, {:file, path, reason}} -> {:error, {:file, Path.relative_to(path, dir()), reason}}
      {:error, reason} -> {:error, reason}
    end
  end

  # What a crash part way through `Joseph.Vault.commit/2`, or a copy it
  # could not remove, leaves in a widget's folder (`Joseph.Vault.sweep/3`)
  # is put right before a write that is not a dry run reads the widget,
  # so such a leftover never stands in the way of the write.
  #
  # data.json goes first: the one in place is whole, since it is changed
  # in one rename, and it is the last change of a data write. Each series
  # file and each picture then keeps the copy data.json describes, to the
  # size and the SHA-256, wherever that copy is: a crash after a file's
  # rename but before data.json's leaves the old file kept beside the new
  # one, and it is the old one data.json still describes; a crash after
  # data.json's rename leaves the new one in place and data.json
  # describing it. A series file data.json says there is none of (a
  # series the write emptied, or one it began) goes with its copies, so
  # the series reads as data.json has it, all the old write or all the
  # new. Nothing is removed while that cannot be told: data.json cannot
  # be read, a description cannot be read, or a copy cannot be read in
  # time. A data.json from an earlier release, which says nothing of the
  # series files, leaves them to the vault's own rule.
  defp sweep(id, opts) do
    if Spec.id?(id) and opts[:dry_run] != true do
      Vault.sweep(:widgets, [id])
      {images, series} = described(id)

      Vault.sweep(:widgets, [id <> "/series"],
        choose: fn path, candidates -> choose_series(id, series, path, candidates) end
      )

      Vault.sweep(:widgets, [id <> "/images"],
        choose: fn path, candidates -> choose_picture(id, images, path, candidates) end
      )
    end

    :ok
  end

  # What data.json says of the pictures and of the series files, as
  # `{images, series}`. The pictures by name, as `{bytes, sha256}`, or
  # `:unknown` for one whose description cannot be read; none without a
  # data.json, and `:unknown` for them all when it cannot be read. The
  # series as `Joseph.Widgets.Widget.described_series/1` gives them,
  # `nil` (nothing said) without a data.json and `:unknown` when it
  # cannot be read.
  defp described(id) do
    with {:ok, text} <- read_text([id, "data.json"], limit(:max_data_bytes)),
         {:ok, %{} = data} <- Jason.decode(text) do
      {described_images(data["images"]), Widget.described_series(data["series"])}
    else
      {:error, :enoent} -> {%{}, nil}
      _unreadable -> {:unknown, :unknown}
    end
  end

  defp described_images(nil), do: %{}

  defp described_images(%{} = images) do
    Map.new(images, fn {name, meta} ->
      {name, if(Images.meta?(meta), do: {meta["bytes"], meta["sha256"]}, else: :unknown)}
    end)
  end

  defp described_images(_other), do: :unknown

  defp choose_picture(_id, :unknown, _path, _candidates), do: :leave

  defp choose_picture(id, described, path, candidates) do
    case Map.get(described, Path.basename(path)) do
      nil -> :default
      :unknown -> :leave
      {bytes, sha256} -> matching_copy(id, "images", candidates, bytes, sha256)
    end
  end

  defp choose_series(_id, nil, _path, _candidates), do: :default
  defp choose_series(_id, :unknown, _path, _candidates), do: :leave

  defp choose_series(id, described, path, candidates) do
    name = Path.basename(path)

    with true <- String.ends_with?(name, ".csv"),
         {:ok, entry} <- Map.fetch(described, Path.rootname(name, ".csv")) do
      case entry do
        {bytes, sha256} -> matching_copy(id, "series", candidates, bytes, sha256)
        :unknown -> :leave
      end
    else
      false -> :default
      :error -> :remove
    end
  end

  # The first copy that is the file described, read whole and checked to
  # the SHA-256. A copy that is another name of one already read (the hard
  # link `Joseph.Vault.commit/2` keeps) is taken as that one. With no
  # match, the default, unless a copy could not be read: it might be the
  # one, so then nothing is decided.
  defp matching_copy(id, sub, candidates, bytes, sha256) do
    candidates
    |> Enum.reduce_while({:default, %{}}, fn candidate, {decision, seen} ->
      inode =
        case File.lstat(candidate) do
          {:ok, %File.Stat{} = stat} -> {stat.major_device, stat.inode}
          _ -> make_ref()
        end

      result =
        Map.get_lazy(seen, inode, fn -> copy_matches?(id, sub, candidate, bytes, sha256) end)

      case result do
        true -> {:halt, {{:keep, candidate}, seen}}
        false -> {:cont, {decision, Map.put(seen, inode, false)}}
        :unknown -> {:cont, {:leave, Map.put(seen, inode, :unknown)}}
      end
    end)
    |> elem(0)
  end

  defp copy_matches?(id, sub, path, bytes, sha256) do
    timeout = min(@read_timeout, time_left())

    cond do
      not match?({:ok, %File.Stat{size: ^bytes}}, File.lstat(path)) ->
        false

      timeout <= 0 ->
        :unknown

      true ->
        case VerifiedFile.read_whole(dir(), [id, sub, Path.basename(path)], bytes,
               timeout: timeout,
               backup: true,
               before_open: before_open()
             ) do
          {:ok, read} -> byte_size(read) == bytes and Images.digest(read) == sha256
          {:error, {:too_large, _size}} -> false
          {:error, _reason} -> :unknown
        end
    end
  end

  # The files in a widget's folder that a crash or a failed removal left
  # and that no write accounts for, as paths in the widgets folder: the
  # series files of series its spec does not declare, or that data.json
  # does not name once it names them, and the pictures data.json does not
  # describe. A picture counts only when data.json was read whole, and a
  # series file only when the spec was: while either cannot be read, its
  # files all stay. A write removes them together with its own changes,
  # so a write refused or failing part way loses none.
  defp strays(%Widget{id: id} = widget) do
    series =
      case widget.spec do
        %{} = spec ->
          declared = spec["data"]["series"]

          for name <- files_in(id, "series"),
              series = Path.rootname(name, ".csv"),
              not (String.ends_with?(name, ".csv") and Map.has_key?(declared, series) and
                     named_series?(widget.described_series, series)),
              do: "#{id}/series/#{name}"

        nil ->
          []
      end

    images =
      case widget.described_images do
        names when is_list(names) ->
          for name <- files_in(id, "images"), name not in names, do: image_path(id, name)

        :unknown ->
          []
      end

    series ++ images
  end

  # The names of the regular files in a folder of a widget's, but the
  # vault's own leftovers, which `sweep/2` sees to.
  defp files_in(id, sub) do
    with {:ok, folder} <- Vault.resolve(:widgets, id <> "/" <> sub),
         {:ok, names} <- File.ls(folder) do
      for name <- names,
          not Vault.leftover?(name),
          match?({:ok, %File.Stat{type: :regular}}, File.lstat(Path.join(folder, name))),
          do: name
    else
      _ -> []
    end
  end

  # The files a widget holds, as paths in the widgets folder. A series
  # file that cannot be read is not counted as its points (none), so it
  # counts as what else the folder holds (`extra/2`).
  defp own_files(%Widget{id: id} = widget) do
    [id <> "/widget.md", id <> "/data.json"] ++
      Enum.map(Map.keys(widget.series) -- Map.keys(widget.series_problems), &series_path(id, &1)) ++
      Enum.map(Map.keys(widget.images), &image_path(id, &1))
  end

  # What a widget's folder holds besides the files a write accounts for
  # (`accounted`, paths in the widgets folder: the widget's own files and
  # those the write removes), which counts towards its limits: a file put
  # there by hand, or one that could not be swept.
  defp extra(id, accounted) do
    root = dir()

    counted =
      accounted
      |> Enum.uniq()
      |> Enum.map(fn relative ->
        case File.lstat(Path.join(root, relative)) do
          {:ok, %File.Stat{type: :regular, size: size}} -> size
          _ -> 0
        end
      end)
      |> Enum.sum()

    max(du(Path.join(root, id)) - counted, 0)
  end

  defp check_points(series, widget) do
    case Spec.validate_points(series, widget.spec["data"]["series"], zone(widget)) do
      {:ok, points} -> {:ok, points}
      {:error, problems} -> {:error, {:invalid_data, problems}}
    end
  end

  @doc "The time zone a widget counts its days in."
  def zone(%Widget{spec: spec}) do
    spec["tz"] || elem(Joseph.Schedules.Zone.of_user(), 0)
  end

  # Each series changed must fit its own limit, the widget its limit, and
  # every widget in use together theirs. The sizes are those the files
  # will have, with `extra`, what else the widget's folder holds.
  defp check_sizes(widget, names, extra) do
    series_max = limit(:max_series_bytes)

    too_big =
      Enum.find_value(names, fn name ->
        size = byte_size(Widget.series_file(widget.series[name]))

        if size > series_max,
          do:
            "series #{inspect(name)} of #{widget.id} would be #{bytes(size)} of #{bytes(series_max)}; " <>
              "remove old points or replace it with fewer"
      end)

    size = widget_bytes(widget) + extra
    total = live_bytes(widget.id) + size

    cond do
      too_big ->
        {:error, {:limit, too_big}}

      size > limit(:max_widget_bytes) ->
        {:error,
         {:limit, "#{widget.id} would be #{bytes(size)} of #{bytes(limit(:max_widget_bytes))}"}}

      total > limit(:max_total_bytes) ->
        {:error,
         {:limit, "the widgets would take #{bytes(total)} of #{bytes(limit(:max_total_bytes))}"}}

      true ->
        :ok
    end
  end

  # The bytes a widget's own files will take.
  defp widget_bytes(widget) do
    byte_size(Widget.to_file(widget)) + byte_size(Widget.data_file(widget)) +
      Enum.sum(
        Enum.map(widget.series, fn {_name, points} ->
          if points == [], do: 0, else: byte_size(Widget.series_file(points))
        end)
      ) + Enum.sum(Enum.map(widget.images, fn {_name, meta} -> meta["bytes"] end))
  end

  # The bytes the widgets in use take, but `except`: every file in the
  # folder but the deleted copies, which are held to `max_deleted`.
  defp live_bytes(except) do
    case File.ls(dir()) do
      {:ok, names} ->
        names
        |> Enum.reject(&(&1 in [@deleted, except]))
        |> Enum.map(&du(Path.join(dir(), &1)))
        |> Enum.sum()

      _ ->
        0
    end
  end

  defp check_total(id, size) do
    total = live_bytes(id) + size

    cond do
      size > limit(:max_widget_bytes) ->
        {:error, {:limit, "#{id} would be #{bytes(size)} of #{bytes(limit(:max_widget_bytes))}"}}

      total > limit(:max_total_bytes) ->
        {:error,
         {:limit, "the widgets would take #{bytes(total)} of #{bytes(limit(:max_total_bytes))}"}}

      true ->
        :ok
    end
  end

  # The bytes in the files under `path`, without following links.
  defp du(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, size: size}} ->
        size

      {:ok, %File.Stat{type: :directory}} ->
        case File.ls(path) do
          {:ok, names} -> names |> Enum.map(&du(Path.join(path, &1))) |> Enum.sum()
          _ -> 0
        end

      _ ->
        0
    end
  end

  defp bytes(n) when n < 1024, do: "#{n} bytes"
  defp bytes(n) when n < 1024 * 1024, do: "#{Float.round(n / 1024, 1)} KB"
  defp bytes(n), do: "#{Float.round(n / 1024 / 1024, 1)} MB"

  @doc """
  Moves a widget to `.deleted/<id>-<time>/`. Returns `{:ok, where}`, the
  folder's path in the widgets folder.
  """
  def delete(id, opts \\ []) do
    stamp = now(opts) |> Calendar.strftime("%Y%m%dT%H%M%SZ")

    locked(fn ->
      with :ok <- check_id(id),
           {:ok, from} <- Vault.resolve(:widgets, id),
           {:ok, %File.Stat{type: :directory}} <- File.lstat(from),
           :ok <- check_before_delete(id, opts),
           where = unique(Path.join(@deleted, "#{id}-#{stamp}")),
           {:ok, to} <- Vault.resolve(:widgets, where),
           :ok <- File.mkdir_p(Path.dirname(to)),
           :ok <- File.rename(from, to) do
        show_again(id)
        prune_deleted()
        write_index()
        broadcast({:widget_changed, id})
        {:ok, where}
      else
        {:error, {:invalid_id, _}} = error ->
          error

        {:error, {kind, _}} = error when kind in [:rate_limited, :widget_changed] ->
          error

        {:error, reason} when is_atom(reason) and reason not in [:enoent, :invalid_path] ->
          {:error, {:file, id, reason}}

        _ ->
          {:error, :not_found}
      end
    end)
  end

  # `:identity` and `:min_interval` need the widget as it stands; a plain
  # delete moves the folder whatever is in it.
  defp check_before_delete(id, opts) do
    if opts[:identity] || opts[:min_interval] do
      case get(id) do
        {:ok, widget} ->
          with :ok <- check_identity(widget, opts),
               do: check_rate(written_at(widget), opts)

        {:error, :not_found} ->
          {:error, :enoent}
      end
    else
      :ok
    end
  end

  # The oldest deleted copies beyond `max_deleted` go.
  defp prune_deleted do
    deleted_names()
    |> Enum.sort_by(fn {_id, name} -> deleted_order(name) end, :desc)
    |> Enum.drop(limit(:max_deleted))
    |> Enum.each(fn {_id, name} ->
      with {:ok, path} <- Vault.resolve(:widgets, Path.join(@deleted, name)),
           do: File.rm_rf(path)
    end)
  end

  defp unique(where) do
    if File.exists?(Path.join(dir(), where)),
      do: unique(where <> "-" <> Integer.to_string(System.unique_integer([:positive]))),
      else: where
  end

  @doc """
  Brings back the latest deleted copy of `id`, as a new version. Refused
  with `{:exists, id}` while a widget of that id exists.
  """
  def restore(id, opts \\ []) do
    now = now(opts)

    with :ok <- check_id(id) do
      locked(fn ->
        cond do
          File.exists?(Path.join(dir(), id)) ->
            {:error, {:exists, id}}

          count() >= limit(:max_widgets) ->
            {:error, {:limit, "there are #{count()} widgets of #{limit(:max_widgets)} allowed"}}

          where = latest_deleted(id) ->
            with {:ok, from} <- Vault.resolve(:widgets, where),
                 {:ok, to} <- Vault.resolve(:widgets, id),
                 :ok <- check_total(id, du(from)),
                 :ok <- File.rename(from, to) do
              sweep(id, opts)

              case get_good(id) do
                {:ok, widget} ->
                  widget = %{widget | version: widget.version + 1, modified: now}

                  with {:ok, widget} <- check_spec_size(widget),
                       :ok <- commit([{id <> "/widget.md", Widget.to_file(widget)}]) do
                    write_index()
                    changed(widget, opts)
                  end

                # A copy whose files no longer pass is back all the same,
                # and shows with its problems.
                {:error, _} ->
                  write_index()
                  broadcast({:widget_changed, id})
                  get(id)
              end
            end

          true ->
            {:error, :not_found}
        end
      end)
    end
  end

  defp latest_deleted(id) do
    case File.ls(Path.join(dir(), @deleted)) do
      {:ok, names} ->
        names
        |> Enum.filter(&Regex.match?(~r/\A#{Regex.escape(id)}-\d{8}T\d{6}Z(-\d+)?\z/, &1))
        |> Enum.max_by(&deleted_order/1, fn -> nil end)
        |> case do
          nil -> nil
          name -> Path.join(@deleted, name)
        end

      _ ->
        nil
    end
  end

  # When the latest deleted copy of `id` was deleted, to the second.
  defp latest_deleted_at(id) do
    case latest_deleted(id) do
      nil -> nil
      where -> where |> Path.basename() |> deleted_order() |> elem(0) |> deleted_at()
    end
  end

  defp deleted_order(name) do
    case Regex.run(~r/-(\d{8}T\d{6}Z)(?:-(\d+))?\z/, name) do
      [_, stamp] -> {stamp, 0}
      [_, stamp, n] -> {stamp, String.to_integer(n)}
    end
  end

  @doc """
  The widgets that have a deleted copy and none in use, the most recently
  deleted first: `%{id, title, deleted_at, where}`, with `title` `nil`
  when the copy's files fail the checks. `restore/2` brings one back.
  """
  def deleted do
    live = MapSet.new(live_ids())

    deleted_names()
    |> Enum.group_by(fn {id, _name} -> id end, fn {_id, name} -> name end)
    |> Enum.reject(fn {id, _names} -> MapSet.member?(live, id) end)
    |> Enum.map(fn {id, names} ->
      name = Enum.max_by(names, &deleted_order/1)
      where = Path.join(@deleted, name)
      {stamp, _} = deleted_order(name)

      %{
        id: id,
        title: deleted_title(id, where),
        deleted_at: deleted_at(stamp),
        where: where
      }
    end)
    |> Enum.sort_by(&{&1.deleted_at && DateTime.to_unix(&1.deleted_at), &1.id}, :desc)
  end

  # Each deleted copy as {id, folder name}.
  defp deleted_names do
    case File.ls(Path.join(dir(), @deleted)) do
      {:ok, names} ->
        for name <- names,
            [_, id] <- [Regex.run(~r/\A([a-z0-9][a-z0-9-]*?)-\d{8}T\d{6}Z(?:-\d+)?\z/, name)],
            Spec.id?(id),
            do: {id, name}

      _ ->
        []
    end
  end

  defp deleted_title(id, where) do
    with {:ok, _folder} <- Vault.resolve(:widgets, where),
         {:ok, text} <- read_text(Path.split(where) ++ ["widget.md"], limit(:max_spec_bytes)),
         {:ok, widget} <- Widget.parse(id, text, limits()) do
      widget.spec["title"]
    else
      _ -> nil
    end
  end

  defp deleted_at(stamp) do
    case Regex.run(~r/\A(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})Z\z/, stamp) do
      [_, y, mo, d, h, mi, se] ->
        case DateTime.from_iso8601("#{y}-#{mo}-#{d}T#{h}:#{mi}:#{se}Z") do
          {:ok, at, _} -> at
          _ -> nil
        end

      _ ->
        nil
    end
  end

  # Arranging ----------------------------------------------------------------

  @doc """
  Changes the user's arrangement in `layout.json`: each of `changes`, in
  order, as `Joseph.Widgets.Layout.arrange/3` takes them, under the
  folder's lock, so that two pages arranging at once each see the
  other's change. Returns `{:ok, widgets}`, every widget in the new order
  as `list/0` gives them, or the first error: `{:not_found, id}`,
  `{:hidden, id}` (a hidden widget cannot be moved) or `{:invalid_layout,
  text}`, and then nothing is written.

  `opts`: `:by`, who arranged (`"user"` or `"Joseph"`), and `:now`. A
  change Joseph makes sets the mark for changes not seen, as any other
  change of Joseph's does; the user's own does not. Arranging changes no
  widget's spec or version.
  """
  def arrange(changes, opts \\ []) when is_list(changes) do
    now = now(opts)

    # The widgets are read again after the lock is let go, so that their
    # reads never hold it.
    arranged =
      locked(fn ->
        live = live_ids()

        result =
          Enum.reduce_while(changes, {:ok, layout()}, fn change, {:ok, layout} ->
            case Layout.arrange(layout, live, change) do
              {:ok, layout} -> {:cont, {:ok, layout}}
              error -> {:halt, error}
            end
          end)

        with {:ok, layout} <- result,
             {:ok, _layout} <- write_layout(%{layout | updated_at: now, updated_by: opts[:by]}) do
          write_index()
          if opts[:by] not in [nil, "user"], do: put_mark("widgets.changed_at", mark_at(opts))
          broadcast(:widgets_arranged)
          if opts[:by] not in [nil, "user"], do: broadcast({:widget_marks, marks()})
          :ok
        end
      end)

    with :ok <- arranged, do: {:ok, list()}
  end

  # The layout keeps entries for widgets there are and for deleted ones
  # that can be restored; the rest are dropped.
  defp write_layout(layout) do
    keep = MapSet.new(live_ids() ++ Enum.map(deleted_names(), &elem(&1, 0)))
    layout = Layout.prune(layout, &MapSet.member?(keep, &1))

    with :ok <- commit([{@layout, Layout.encode(layout)}]), do: {:ok, layout}
  end

  # A deleted widget keeps its place and width in the layout, but comes
  # back shown when it is restored.
  defp show_again(id) do
    layout = layout()

    case Layout.entry_for(layout, id) do
      %{hidden: true} ->
        entries =
          Enum.map(layout.entries, fn
            %{id: ^id} = entry -> %{entry | hidden: false}
            entry -> entry
          end)

        commit([{@layout, Layout.encode(%{layout | entries: entries})}])

      _ ->
        :ok
    end
  end

  # The reads made while the lock is held share `@locked_read_budget`. A
  # write waits at most `@lock_wait` for its turn (`Joseph.Vault.Queue`),
  # and is otherwise refused with `:busy`.
  defp locked(fun, wait \\ lock_wait()),
    do: Vault.locked(:widgets, fn -> within(@locked_read_budget, fun) end, timeout: wait)

  defp lock_wait,
    do: Keyword.get(Application.get_env(:joseph, :widgets) || [], :lock_wait, @lock_wait)

  defp get_good(id) do
    with {:ok, widget} <- get(id),
         :ok <- check_repairable(widget) do
      case widget do
        %Widget{spec: nil, problems: problems} -> {:error, {:broken, id, problems}}
        widget -> {:ok, widget}
      end
    end
  end

  # A `widget.md` that cannot be read at all (a link, a second name, too
  # big, not UTF-8) is not a spec that fails the checks: what it holds is
  # unknown, so it is neither repaired, which would start its version and
  # identity again, nor written over.
  defp check_repairable(%Widget{spec_problem: :unreadable, id: id, problems: problems}) do
    problem = Enum.find_value(problems, &(&1.path == "widget.md" && &1.message))
    {:error, {:unreadable_spec, id, problem || "it cannot be read"}}
  end

  defp check_repairable(_widget), do: :ok

  defp count do
    case File.ls(dir()) do
      {:ok, names} -> Enum.count(names, &Spec.id?/1)
      _ -> 0
    end
  end

  defp check_spec_size(%Widget{} = widget) do
    size = byte_size(Widget.to_file(widget))
    max = limit(:max_spec_bytes)

    if size > max,
      do:
        {:error, {:limit, "widget.md of #{widget.id} would be #{size} bytes of #{max} allowed"}},
      else: {:ok, widget}
  end

  defp check_data_size(%Widget{} = widget) do
    size = byte_size(Widget.data_file(widget))
    max = limit(:max_data_bytes)

    if size > max,
      do:
        {:error, {:limit, "data.json of #{widget.id} would be #{size} bytes of #{max} allowed"}},
      else: :ok
  end

  # With `:only_if`, a function of the widget as it is under the lock, the
  # write goes ahead only when it returns `:ok`; anything else is the
  # answer. A feeder's write checks the widget's `fed_by` so.
  defp only_if(widget, opts) do
    case opts[:only_if] do
      nil -> :ok
      check when is_function(check, 1) -> check.(widget)
    end
  end

  # With `:min_interval`, a write that comes within `write_interval`
  # seconds of the latest of `times` is refused, with the seconds to wait.
  # The times are those in the files (a widget's last change, or when a
  # widget of its id was deleted), so this holds across a restart and for
  # every path that writes. They are kept to the second, so the interval
  # is counted from the end of the second they name.
  defp check_rate(times, opts) do
    interval = limit(:write_interval)
    last = times |> Enum.reject(&is_nil/1) |> Enum.max(DateTime, fn -> nil end)

    if opts[:min_interval] != true or interval <= 0 or last == nil do
      :ok
    else
      allowed = DateTime.add(last, interval + 1, :second)
      wait = DateTime.diff(allowed, opts[:now] || DateTime.utc_now(), :millisecond)
      if wait <= 0, do: :ok, else: {:error, {:rate_limited, div(wait + 999, 1000)}}
    end
  end

  defp written_at(%Widget{updated_at: updated, modified: modified}), do: [updated, modified]

  defp check_identity(widget, opts) do
    case opts[:identity] do
      nil ->
        :ok

      expected ->
        if identity(widget) == expected, do: :ok, else: {:error, {:widget_changed, widget.id}}
    end
  end

  # A data write whose values, series, pictures and error are what the
  # widget had is no change to look at: it still moves `updated_at`, which
  # staleness counts from, but the card's `changed_at` and the user's
  # unseen mark stay where they were. The overlay is told all the same, so
  # that its "updated" time stays right.
  defp stamp_data_change(widget, before, now) do
    changed_at =
      if visible?(widget, before), do: now, else: before.data_changed_at || before.updated_at

    %{widget | data_changed_at: changed_at}
  end

  defp visible?(widget, before) do
    widget.values != before.values or widget.series != before.series or
      widget.images != before.images or widget.error != before.error
  end

  defp changed(widget, opts, visible? \\ true) do
    if visible? do
      put_mark("widgets.changed_at", mark_at(opts))
      broadcast({:widget_changed, widget.id})
      broadcast({:widget_marks, marks()})
    else
      broadcast({:widget_changed, widget.id})
    end

    {:ok, widget}
  end

  defp check_id(id) do
    if Spec.id?(id), do: :ok, else: {:error, {:invalid_id, id}}
  end

  defp check_spec(spec) do
    case Spec.validate(spec, limits()) do
      {:ok, spec} -> {:ok, spec}
      {:error, problems} -> {:error, {:invalid_spec, problems}}
    end
  end

  defp check_notes(nil), do: :ok

  defp check_notes(notes) do
    max = limit(:max_notes_bytes)

    if byte_size(notes) <= max,
      do: :ok,
      else: {:error, {:limit, "the notes are #{byte_size(notes)} bytes of #{max} allowed"}}
  end

  defp check_values(values, widget) do
    with {:ok, values} <- Spec.validate_values(values, widget.spec["data"]["values"]),
         [] <- Spec.check_bound_lines(values, widget.spec) do
      {:ok, values}
    else
      {:error, problems} -> {:error, {:invalid_data, problems}}
      problems when is_list(problems) -> {:error, {:invalid_data, problems}}
    end
  end

  # The labels and notes of items values, each also checked alone, as a
  # spec's strings are. A longer list than an items value may be is
  # refused by `check_values/2`.
  defp item_strings(pairs), do: Enum.flat_map(pairs, fn {_name, v} -> Widget.item_strings(v) end)

  defp check_error(nil), do: :ok

  defp check_error(error) when is_binary(error) do
    if String.length(error) <= 200,
      do: :ok,
      else:
        {:error,
         {:invalid_data, [%{path: "/error", message: "at most 200 characters are allowed"}]}}
  end

  defp check_error(_error),
    do: {:error, {:invalid_data, [%{path: "/error", message: "expected text or null"}]}}

  # A version that is given must be one: a whole number above 0. Anything
  # else would otherwise be taken as none, and turn the check off.
  defp check_version_given(nil), do: :ok
  defp check_version_given(version) when is_integer(version) and version > 0, do: :ok
  defp check_version_given(version), do: {:error, {:invalid_version, version}}

  defp check_version(_widget, nil), do: :ok
  defp check_version(%Widget{version: version}, version), do: :ok
  defp check_version(%Widget{version: version}, _given), do: {:error, {:conflict, version}}

  # A write that would put data.json in place of one that cannot be read
  # is refused, since it would replace the values the file holds with
  # those it is given. Moving the widget aside (`delete/2`) keeps the file.
  defp check_data(%Widget{data_problem: nil}), do: :ok

  defp check_data(%Widget{id: id, data_problem: problem}),
    do: {:error, {:unreadable_data, id, problem}}

  # A write that would change a series file that cannot be read, putting
  # in its place only the points the write gives or taking points out of
  # what it does not know, is refused, as one over a data.json that cannot
  # be read is. `names` are the series the write changes; emptying one
  # whole, which keeps nothing of it whatever it held, is not among them.
  defp check_series(%Widget{id: id, series_problems: problems}, names) do
    case Enum.find(Enum.sort(names), &Map.has_key?(problems, &1)) do
      nil -> :ok
      name -> {:error, {:unreadable_series, id, name, problems[name]}}
    end
  end

  # The widget, the values a new spec still declares with the same type,
  # the series that it no longer declares, and whether data.json has to be
  # written again without some values. Losing any value, or a series with
  # points, needs drop_data.
  defp keep_data(%Widget{spec: nil} = widget, spec, drop?), do: repair_data(widget, spec, drop?)

  defp keep_data(widget, spec, drop?) do
    declared = spec["data"]["values"]

    {kept, lost} =
      Enum.split_with(widget.values, fn {name, _value} ->
        declared[name] == widget.spec["data"]["values"][name]
      end)

    gone =
      for {name, _} <- widget.series, not Map.has_key?(spec["data"]["series"], name), do: name

    # A series whose file cannot be read may hold points: it is lost only
    # with drop_data, as `series_points?/2` has it for a repair.
    lost_names =
      Enum.map(lost, &elem(&1, 0)) ++
        Enum.reject(
          gone,
          &(widget.series[&1] == [] and not Map.has_key?(widget.series_problems, &1))
        )

    cond do
      lost_names == [] or drop? -> {:ok, widget, Map.new(kept), gone, lost != []}
      true -> {:error, {:drops_data, Enum.sort(lost_names)}}
    end
  end

  # A widget whose spec fails the checks has no old spec to compare with,
  # so its files are read as the new spec declares them: a value data.json
  # holds that the new spec does not declare, or not with that type, and a
  # series file it does not declare, are what would be lost.
  defp repair_data(widget, spec, drop?) do
    fixed = load_files(%{widget | spec: spec, spec_problem: nil, problems: []})
    lost_values = stored_values(widget.id) -- Map.keys(fixed.values)
    gone = series_files(widget.id) -- Map.keys(spec["data"]["series"])
    lost_series = Enum.filter(gone, &series_points?(widget.id, &1))

    cond do
      (lost_values == [] and lost_series == []) or drop? ->
        {:ok, fixed, fixed.values, gone, lost_values != []}

      true ->
        {:error, {:drops_data, Enum.sort(lost_values ++ lost_series)}}
    end
  end

  # The names of the values data.json holds, whatever spec declares them.
  defp stored_values(id) do
    with {:ok, text} <- read_text([id, "data.json"], limit(:max_data_bytes)),
         {:ok, %{"values" => %{} = values}} <- Jason.decode(text) do
      for {name, value} <- values, value != nil, do: name
    else
      _ -> []
    end
  end

  # The series a widget's folder holds files for.
  defp series_files(id) do
    with {:ok, folder} <- Vault.resolve(:widgets, id <> "/series"),
         {:ok, names} <- File.ls(folder) do
      for name <- names,
          String.ends_with?(name, ".csv"),
          series = String.replace_suffix(name, ".csv", ""),
          Spec.slot?(series),
          do: series
    else
      _ -> []
    end
  end

  defp series_points?(id, name) do
    case read_text([id, "series", name <> ".csv"], limit(:max_series_bytes)) do
      {:ok, text} -> Widget.put_series(%Widget{}, name, text).series[name] != []
      {:error, :enoent} -> false
      {:error, _} -> true
    end
  end

  # The spec's text and the notes, checked for anything that looks like a
  # secret. Each string is checked alone, so that JSON's quoting does not
  # hide one.
  defp check_secret(spec, notes), do: check_secret([notes | strings(spec)])

  defp check_secret(strings) do
    if Enum.any?(strings, &(is_binary(&1) and Joseph.Secrets.secret?(&1))),
      do: {:error, :secret},
      else: :ok
  end

  # Each value is checked as JSON with its name beside it, so that one
  # held under a secret's name is caught as well as one that looks like a
  # secret alone; the card's message the same way. What is not a map of
  # values is refused later, by `check_values/2`.
  defp check_secret_values(values, error) do
    pairs = if is_map(values), do: Enum.reject(values, fn {_n, v} -> is_nil(v) end), else: []
    pairs = if is_binary(error), do: [{"error", error} | pairs], else: pairs

    pairs
    |> Enum.map(fn {name, value} -> Jason.encode(%{to_string(name) => value}) end)
    |> Enum.flat_map(fn
      {:ok, json} -> [json]
      {:error, _} -> []
    end)
    |> Kernel.++(item_strings(pairs))
    |> check_secret()
  end

  defp strings(value), do: Widget.strings(value)

  defp now(opts), do: (opts[:now] || DateTime.utc_now()) |> DateTime.truncate(:second)

  # `:by` as the files will keep it (`Joseph.Widgets.Widget.who/2`), made
  # before the lock is taken.
  defp who(opts, field) do
    case opts[:by] do
      nil -> opts
      by -> Keyword.put(opts, :by, Widget.who(by, field))
    end
  end

  # The marks keep the time to the microsecond, unlike the files: a change
  # made in the second the user looked must still count as one not seen.
  defp mark_at(opts), do: opts[:now] || DateTime.utc_now()

  defp broadcast(message), do: Phoenix.PubSub.broadcast(Joseph.PubSub, @topic, message)

  # The index ----------------------------------------------------------------

  # WIDGETS.md: one line for each widget, in the user's order. It is
  # written again whole after each change to the set or a layout, under
  # the lock and within what is left of its read budget. A widget whose
  # widget.md could not be read in time is not left out: it keeps its
  # line from the index being replaced, and when even that cannot be read
  # the index is not written at all. Either way it is marked to be done
  # again (`retry_index/0`, which `Joseph.Widgets.Stale` calls), so a slow
  # read never leaves a widget out of it for long.
  defp write_index do
    {layout_read, layout} = read_layout()
    heads = Layout.place(layout, heads_by_age())
    late = for %Widget{} = widget <- heads, late?(widget), into: MapSet.new(), do: widget.id

    kept =
      cond do
        layout_read == :late ->
          :unknown

        MapSet.size(late) == 0 ->
          %{}

        true ->
          case read_text([@index], @max_layout_bytes) do
            {:ok, text} -> index_lines(text)
            {:error, :enoent} -> %{}
            {:error, _reason} -> :unknown
          end
      end

    if kept == :unknown do
      mark_index(:stale)
      :ok
    else
      lines =
        for %Widget{} = widget <- heads,
            line = index_line(widget, kept),
            line != nil,
            do: line

      text =
        "# Widgets\n\nOne line for each widget, in the user's order, kept by the server.\n\n" <>
          Enum.join(lines, "\n") <> if(lines == [], do: "", else: "\n")

      with :ok <- commit([{@index, text}]) do
        mark_index(if(MapSet.size(late) == 0, do: :done, else: :stale))
        :ok
      end
    end
  end

  defp index_line(%Widget{spec: nil} = widget, kept), do: if(late?(widget), do: kept[widget.id])

  defp index_line(%Widget{spec: spec} = widget, _kept) do
    about = if spec["description"], do: ": " <> spec["description"], else: ""
    hidden = if widget.hidden, do: " (hidden)", else: ""
    fed = if widget.fed_by, do: " (fed by the schedule #{widget.fed_by})", else: ""
    "- [#{spec["title"]}](#{widget.id}/widget.md)#{hidden}#{about}#{fed}"
  end

  # The lines of an index, by the widget each links to.
  defp index_lines(text) do
    for line <- String.split(text, "\n"),
        [_, id] <- [Regex.run(~r/\]\(([a-z0-9][a-z0-9-]*)\/widget\.md\)/, line)],
        into: %{},
        do: {id, line}
  end

  # A widget.md that was there but was not read in time.
  defp late?(%Widget{spec_problem: :unreadable, problems: problems}),
    do: Enum.any?(problems, &(&1.path == "widget.md" and &1.message == @late))

  defp late?(_widget), do: false

  defp mark_index(:stale), do: :persistent_term.put({__MODULE__, :index_stale}, true)

  defp mark_index(:done) do
    if :persistent_term.get({__MODULE__, :index_stale}, false),
      do: :persistent_term.erase({__MODULE__, :index_stale})
  end

  @doc """
  Writes `WIDGETS.md` again when an earlier write had to leave widgets
  as they were in it, because their files could not be read in time.
  Returns `:ok`, `:not_needed`, or an error such as `{:error, :busy}`.
  """
  def retry_index do
    if :persistent_term.get({__MODULE__, :index_stale}, false),
      do: locked(&write_index/0),
      else: :not_needed
  end

  @prompt_widgets 200
  @prompt_bytes 25 * 1024

  @doc """
  The widgets for Joseph's instructions, as data, or "" when there are
  none: a JSON list, one widget to a line in the user's order, of its id,
  title, description, whether it is hidden and the schedule that feeds
  it, for the caller to fence and say what it is. A title or description
  may come from a task's request, so each is cut short and escaped so
  that no backtick, angle bracket or line break in it can end the fence or
  read as markup: it stays a JSON string. At most 200 widgets or 25 KB,
  with a last line that says so when some are left out. Only `widget.md`
  is read, not the data.
  """
  def index_for_prompt do
    entries =
      for %Widget{spec: spec} = widget <- heads(), spec != nil do
        [
          id: widget.id,
          title: cut_text(spec["title"], 80),
          description: cut_text(spec["description"], 200),
          hidden: widget.hidden == true,
          fed_by: widget.fed_by
        ]
        |> Enum.reject(fn {_key, value} -> value in [nil, false] end)
        |> Jason.OrderedObject.new()
      end

    case entries do
      [] ->
        ""

      _ ->
        {lines, _bytes} =
          entries
          |> Enum.take(@prompt_widgets)
          |> Enum.map(&prompt_json/1)
          |> Enum.reduce_while({[], 0}, fn line, {lines, bytes} ->
            bytes = bytes + byte_size(line) + 2

            if bytes > @prompt_bytes,
              do: {:halt, {lines, bytes}},
              else: {:cont, {[line | lines], bytes}}
          end)

        lines = Enum.reverse(lines)
        text = "[\n" <> Enum.join(lines, ",\n") <> "\n]"

        if length(lines) < length(entries),
          do:
            text <>
              "\n(#{length(entries) - length(lines)} more not shown. Call list_widgets for them.)",
          else: text
    end
  end

  # One widget as JSON in which a string cannot close a Markdown fence or
  # open a tag.
  defp prompt_json(entry) do
    entry
    |> Jason.encode!(escape: :javascript_safe)
    |> String.replace("`", "\\u0060")
    |> String.replace("<", "\\u003C")
    |> String.replace(">", "\\u003E")
    |> String.replace("&", "\\u0026")
  end

  defp cut_text(nil, _max), do: nil

  defp cut_text(text, max) when is_binary(text) do
    if String.length(text) > max, do: String.slice(text, 0, max - 1) <> "…", else: text
  end

  defp cut_text(_other, _max), do: nil

  # Every widget's `widget.md` alone, in the user's order.
  defp heads, do: Layout.place(layout(), heads_by_age())

  # The marks for the header ---------------------------------------------------

  @doc """
  When a widget last changed (made, its layout changed, its data set, or
  restored) and when the user last looked at the widgets, as
  `%{changed_at: at, seen_at: at}`, either of which may be `nil`.
  """
  def marks do
    stored =
      Repo.all(
        from p in Preference,
          where: p.key in ["widgets.changed_at", "widgets.seen_at"],
          select: {p.key, p.value}
      )
      |> Map.new()

    %{
      changed_at: parse_mark(stored["widgets.changed_at"]),
      seen_at: parse_mark(stored["widgets.seen_at"])
    }
  end

  @doc "Whether there are changes the user has not seen."
  def unseen?(%{changed_at: nil}), do: false
  def unseen?(%{changed_at: _changed, seen_at: nil}), do: true
  def unseen?(%{changed_at: changed, seen_at: seen}), do: DateTime.compare(changed, seen) == :gt

  @doc """
  Records that the user has seen the widgets as they were at `at` (now,
  when the overlay opens and reads them afresh), and tells every page.
  Returns the marks. The mark never goes back: a page that closes passes
  the last change it drew, which may be older than a look on another
  device. Times are kept to the microsecond, so that a change in the same
  second as a look is not taken as seen.
  """
  def mark_seen(at \\ DateTime.utc_now())

  def mark_seen(nil), do: marks()

  def mark_seen(%DateTime{} = at) do
    case marks() do
      %{seen_at: %DateTime{} = seen} = marks ->
        if DateTime.compare(at, seen) == :gt, do: put_seen(at), else: marks

      _marks ->
        put_seen(at)
    end
  end

  defp put_seen(at) do
    put_mark("widgets.seen_at", at)
    marks = marks()
    broadcast({:widget_marks, marks})
    marks
  end

  defp put_mark(key, at) do
    Repo.insert!(%Preference{key: key, value: DateTime.to_iso8601(at)},
      on_conflict: {:replace, [:value, :updated_at]},
      conflict_target: :key
    )
  end

  defp parse_mark(nil), do: nil

  defp parse_mark(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> at
      _ -> nil
    end
  end
end
