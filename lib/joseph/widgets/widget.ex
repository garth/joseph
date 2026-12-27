defmodule Joseph.Widgets.Widget do
  @moduledoc """
  A widget as `Joseph.Widgets` keeps it: the checked spec, the notes, the
  fields the server sets, and its data.

  On disk a widget is the folder `<id>/` in the vault's `widgets/`
  folder, holding `widget.md` and `data.json`. `widget.md` reads like a
  memory file: front matter with what a person reads first and the
  server's own fields, one fenced `json` block with the spec's `data` and
  `body`, and then notes, which the server keeps but never reads:

      ---
      title: Calories today
      icon: hero-fire
      size: half
      stale_after: 2h
      version: 3
      created: 2026-12-11T19:00:00Z
      modified: 2026-12-11T19:25:00Z
      requested_by: joseph
      fed_by: calories-refresh
      ---

      ```json
      { "data": {...}, "body": {...} }
      ```

      Fed by the schedule calories-refresh.

  A value in the front matter is written bare when that is safe and as a
  JSON string otherwise, which YAML reads the same.

  `fed_by`, which only Joseph sets, names the schedule whose tasks may set
  and append the widget's data without asking Joseph
  (`Joseph.Widgets.Requests`). It is not part of the spec, so no spec a
  task sends can carry it.

  `data.json` holds `values`, `updated_at`, `changed_at` (when the data last
  differed, as against `updated_at`, when it was last set), `updated_by` and `error`, and
  `images` once the widget has any: each image's name with its `type`,
  `bytes`, `width`, `height` and `sha256` (`Joseph.Widgets.Images`). The
  image itself is `images/<name>`, beside it. A `data.json` that is there
  but cannot be read sets `data_problem`, and `Joseph.Widgets` then
  refuses every write that would replace it.

  `data.json` also holds `series` once the spec declares any: each series
  file's name (without `.csv`) with its `bytes` and `sha256`, or `null`
  for one whose file could not be read when `data.json` was written, so
  that what it holds is not known; a series with no points has no file
  and no entry. It is what a crash part way through a write is put right
  by (`Joseph.Widgets`' sweep), never what a reader checks a file
  against, since a series file may be edited by hand. Not every edit
  made by hand is kept, though. Points added in the file's own format,
  an instant and a value to a line, are kept. A line with a plain date,
  a file with no line that can be read, and a file made by hand for a
  series that has no points yet can be dropped or written over by a
  later write, so a new series is started through Joseph. A `data.json`
  with no `series` was written by an earlier release, and says nothing
  of the files.

  `width` and `hidden` are the user's arrangement from `layout.json`
  (`Joseph.Widgets.Layout`), never part of these files: `width` is `nil`
  while the user has not chosen one, and `width/1` then gives the spec's
  `size`.

  Each series is `series/<name>.csv`: the header `t,v`, then one point to a
  line, sorted by time, with `t` in UTC (`2026-12-11T00:00:00Z,1840`). A
  line that cannot be read is skipped and named, with its number, among the
  widget's problems; the other points are kept. A series file that is
  there but cannot be read at all (a link, a second name, too big, not
  UTF-8, not opened or read in time) is named in `series_problems`, with
  no points, and `Joseph.Widgets` then refuses every write that would
  replace it or drop it with what it does not know it holds.
  """

  alias Joseph.Widgets.{Images, Spec}

  @spec_keys ~w(title description icon size tz stale_after)
  @server_keys ~w(version created modified requested_by fed_by)

  defstruct [
    :id,
    :spec,
    :version,
    :created,
    :modified,
    :requested_by,
    :fed_by,
    notes: "",
    values: %{},
    series: %{},
    images: %{},
    updated_at: nil,
    data_changed_at: nil,
    updated_by: nil,
    error: nil,
    data_problem: nil,
    series_problems: %{},
    spec_problem: nil,
    described_images: :unknown,
    described_series: nil,
    problems: [],
    width: nil,
    hidden: false
  ]

  @doc "The text of `widget.md` for a widget."
  def to_file(%__MODULE__{} = widget) do
    front =
      for key <- @spec_keys ++ @server_keys,
          value = front_value(widget, key),
          value != nil,
          do: "#{key}: #{scalar(value)}\n"

    json =
      %{"data" => widget.spec["data"], "body" => widget.spec["body"]}
      |> ordered()
      |> Jason.encode!(pretty: true)

    notes = String.trim(widget.notes || "")

    IO.iodata_to_binary([
      "---\n",
      front,
      "---\n\n```json\n",
      json,
      "\n```\n",
      if(notes == "", do: "", else: ["\n", notes, "\n"])
    ])
  end

  defp front_value(widget, key) when key in @spec_keys, do: widget.spec[key]
  defp front_value(widget, "version"), do: widget.version
  defp front_value(widget, "created"), do: stamp(widget.created)
  defp front_value(widget, "modified"), do: stamp(widget.modified)
  defp front_value(widget, "requested_by"), do: widget.requested_by
  defp front_value(widget, "fed_by"), do: widget.fed_by

  defp stamp(nil), do: nil
  defp stamp(%DateTime{} = at), do: at |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  defp scalar(value) when is_integer(value), do: Integer.to_string(value)

  defp scalar(value) when is_binary(value) do
    if Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9 ._\/+()-]*\z/, value) and
         not String.ends_with?(value, " ") and value not in ~w(true false null yes no on off),
       do: value,
       else: Jason.encode!(value)
  end

  # A node's type first, then the rest in order, so that a person reading
  # the file sees what each object is before its fields.
  defp ordered(%{} = map) do
    keys = map |> Map.keys() |> Enum.sort_by(&{&1 != "type", &1})
    Jason.OrderedObject.new(Enum.map(keys, &{&1, ordered(map[&1])}))
  end

  defp ordered(list) when is_list(list), do: Enum.map(list, &ordered/1)
  defp ordered(value), do: value

  @doc """
  Reads `widget.md`. Returns `{:ok, widget}` with no data yet, or
  `{:error, problems}`.

  The file may have been changed by hand or come back from a backup, so
  it is held to what a write is: a string in the spec (a key or a value),
  the notes or the server's fields that `Joseph.Secrets.secret?/2`
  objects to refuse the whole file, with a problem that does not repeat
  it. That check comes before the spec's own, whose problems may quote
  what they find, and no problem that holds a secret is given.
  """
  def parse(id, text, limits \\ []) do
    case check(id, text, limits) do
      {:ok, widget} -> {:ok, widget}
      {:error, _kind, problems} -> {:error, problems}
    end
  end

  @doc """
  Reads `widget.md` as `parse/3` does, but one that fails the checks
  gives `{:error, widget}`: the widget with `spec: nil`, its problems,
  `spec_problem` (`:secret` when it was withheld for holding a secret,
  `:invalid` otherwise) and what `put_head/2` can still read of it.
  """
  def read(id, text, limits \\ []) do
    case check(id, text, limits) do
      {:ok, widget} ->
        {:ok, widget}

      {:error, kind, problems} ->
        {:error, put_head(%__MODULE__{id: id, spec_problem: kind, problems: problems}, text)}
    end
  end

  defp check(id, text, limits) do
    with {:ok, front, rest} <- split(text),
         {:ok, json, notes} <- json_block(rest),
         {:ok, fields} <- front_matter(front),
         {:ok, layout} <- decode(json),
         :ok <- no_secret(strings(layout) ++ [notes | Map.values(fields)]),
         {:ok, fed_by} <- fed_by(fields["fed_by"]),
         spec = Map.merge(Map.take(fields, @spec_keys), layout),
         {:ok, spec} <- Spec.validate(spec, limits) do
      {:ok,
       %__MODULE__{
         id: id,
         spec: spec,
         notes: notes,
         version: integer(fields["version"]) || 1,
         created: instant(fields["created"]),
         modified: instant(fields["modified"]),
         requested_by: fields["requested_by"],
         fed_by: fed_by
       }}
    else
      {:error, :secret} -> {:error, :secret, [withheld_file()]}
      {:error, problems} -> {:error, :invalid, scrub(problems, "widget.md")}
    end
  end

  @doc """
  Puts into a widget whose `widget.md` fails the checks what can still be
  read of it: the server's fields in the front matter and the notes. An
  update that repairs the spec carries them on, and the widget keeps its
  `identity`. A field that cannot be read is left as it is, and so is
  one that `Joseph.Secrets.secret?/2` objects to, so that nothing a file
  was withheld for reaches Joseph or a repair.
  """
  def put_head(%__MODULE__{} = widget, text) do
    with {:ok, front, rest} <- split(text),
         {:ok, fields} <- front_matter(front) do
      notes =
        case json_block(rest) do
          {:ok, _json, notes} -> unless_secret(notes, widget.notes)
          _ -> widget.notes
        end

      fed_by =
        case fed_by(fields["fed_by"]) do
          {:ok, fed_by} -> unless_secret(fed_by, nil)
          _ -> nil
        end

      %{
        widget
        | notes: notes,
          version: integer(fields["version"]) || 1,
          created: instant(fields["created"]),
          modified: instant(fields["modified"]),
          requested_by: unless_secret(fields["requested_by"], nil),
          fed_by: fed_by
      }
    else
      _ -> widget
    end
  end

  defp unless_secret(text, instead) when is_binary(text),
    do: if(secret?(text), do: instead, else: text)

  defp unless_secret(other, _instead), do: other

  defp no_secret(strings) do
    if strings |> Enum.filter(&is_binary/1) |> Enum.uniq() |> Enum.any?(&secret?/1),
      do: {:error, :secret},
      else: :ok
  end

  defp withheld_file,
    do: %{
      path: "widget.md",
      message:
        "it holds what looks like a password, token or key, so the widget is not " <>
          "shown; take it out of the file"
    }

  # Problems found in a file the server did not write may quote it; one
  # whose path or message holds what looks like a secret is given without
  # them.
  defp scrub(problems, file) do
    Enum.map(problems, fn problem ->
      if secret?(to_string(problem.path)) or secret?(problem.message),
        do: %{
          path: file,
          message: "it holds what looks like a password, token or key, so it is not shown"
        },
        else: problem
    end)
  end

  defp secret?(text), do: Joseph.Secrets.secret?(text)

  @doc "Every string in a spec, its keys included, each to be checked alone."
  def strings(value) when is_binary(value), do: [value]
  def strings(%{} = map), do: Enum.flat_map(map, fn {k, v} -> [k | strings(v)] end)
  def strings(list) when is_list(list), do: Enum.flat_map(list, &strings/1)
  def strings(_value), do: []

  defp fed_by(nil), do: {:ok, nil}

  defp fed_by(id) do
    if Joseph.Schedules.Schedule.valid_id?(id),
      do: {:ok, id},
      else: {:error, [%{path: "fed_by", message: "fed_by must be a schedule's ID"}]}
  end

  defp split(text) do
    case Regex.run(~r/\A---[ \t]*\r?\n(.*?)\r?\n---[ \t]*\r?\n(.*)\z/s, text) do
      [_, front, rest] ->
        {:ok, front, rest}

      nil ->
        {:error,
         [%{path: "", message: "widget.md must begin with front matter between --- lines"}]}
    end
  end

  defp json_block(rest) do
    case Regex.run(~r/\A\s*```json[ \t]*\r?\n(.*?)\r?\n```[ \t]*(?:\r?\n(.*))?\z/s, rest) do
      [_, json] ->
        {:ok, json, ""}

      [_, json, notes] ->
        {:ok, json, String.trim(notes)}

      nil ->
        {:error,
         [%{path: "", message: "widget.md must have a ```json block after the front matter"}]}
    end
  end

  # Lines of `key: value`. A value in double quotes is a JSON string.
  defp front_matter(front) do
    front
    |> String.split(~r/\r?\n/, trim: true)
    |> Enum.reduce_while({:ok, %{}}, fn line, {:ok, fields} ->
      case Regex.run(~r/\A([a-z_]+):[ \t]*(.*?)[ \t]*\z/, line) do
        [_, key, "\"" <> _ = quoted] ->
          case Jason.decode(quoted) do
            {:ok, value} when is_binary(value) -> {:cont, {:ok, Map.put(fields, key, value)}}
            _ -> {:halt, bad_line(line)}
          end

        [_, key, value] ->
          {:cont, {:ok, Map.put(fields, key, value)}}

        nil ->
          {:halt, bad_line(line)}
      end
    end)
  end

  defp bad_line(line) do
    shown = String.slice(line, 0, 60)

    message =
      if secret?(line) or secret?(shown),
        do: "a front matter line cannot be read",
        else: "a front matter line cannot be read: #{shown}"

    {:error, [%{path: "", message: message}]}
  end

  defp decode(json) do
    case Jason.decode(json) do
      {:ok, %{} = layout} ->
        {:ok, layout}

      {:ok, _other} ->
        {:error, [%{path: "", message: "the json block must hold an object with data and body"}]}

      {:error, %Jason.DecodeError{position: at}} ->
        {:error, [%{path: "", message: "the json block is not valid JSON (at byte #{at})"}]}
    end
  end

  defp integer(nil), do: nil

  defp integer(text) do
    case Integer.parse(text) do
      {n, ""} when n > 0 -> n
      _ -> nil
    end
  end

  defp instant(nil), do: nil

  defp instant(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> at
      _ -> nil
    end
  end

  @doc "The text of `data.json` for a widget."
  def data_file(%__MODULE__{} = widget) do
    %{
      "values" => widget.values,
      "updated_at" => stamp(widget.updated_at),
      "changed_at" => stamp(widget.data_changed_at),
      "updated_by" => widget.updated_by,
      "error" => widget.error
    }
    |> then(fn data ->
      if data["changed_at"] == nil, do: Map.delete(data, "changed_at"), else: data
    end)
    |> then(fn data ->
      if widget.images == %{}, do: data, else: Map.put(data, "images", widget.images)
    end)
    |> then(fn data ->
      case series_record(widget) do
        nil -> data
        record -> Map.put(data, "series", record)
      end
    end)
    |> ordered()
    |> Jason.encode!(pretty: true)
    |> Kernel.<>("\n")
  end

  # What data.json says of the series files: each file's size and SHA-256,
  # as the write leaves it; for a series whose file could not be read,
  # what the data.json before said, or `nil`, unknown. None for a widget
  # with no series that never had a record.
  defp series_record(%__MODULE__{series: series, described_series: described} = widget) do
    if series == %{} and not is_map(described) do
      nil
    else
      known = if is_map(described), do: described, else: %{}

      Map.new(
        for {name, points} <- series,
            entry = series_entry(widget, known, name, points),
            entry != :none,
            do: {name, entry}
      )
    end
  end

  defp series_entry(widget, known, name, points) do
    cond do
      Map.has_key?(widget.series_problems, name) ->
        case known[name] do
          {bytes, sha256} -> %{"bytes" => bytes, "sha256" => sha256}
          _unknown -> nil
        end

      points == [] ->
        :none

      true ->
        file = series_file(points)
        %{"bytes" => byte_size(file), "sha256" => digest(file)}
    end
  end

  @doc "The SHA-256 of a file's bytes as data.json keeps it: lower-case hex."
  def digest(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  @doc """
  What a data.json's `series` says of the series files: `nil` when it has
  none (an earlier release wrote it), `:unknown` when it is not an
  object, or else each name with `{bytes, sha256}`, or `:unknown` for an
  entry that is `null` or cannot be read.
  """
  def described_series(nil), do: nil

  def described_series(%{} = record) do
    Map.new(record, fn {name, meta} -> {name, series_meta(meta)} end)
  end

  def described_series(_other), do: :unknown

  defp series_meta(%{"bytes" => bytes, "sha256" => sha256})
       when is_integer(bytes) and bytes >= 0 and is_binary(sha256) do
    if Regex.match?(~r/\A[0-9a-f]{64}\z/, sha256), do: {bytes, sha256}, else: :unknown
  end

  defp series_meta(_meta), do: :unknown

  @doc """
  Puts the data from the text of `data.json` into a widget. A value that
  the spec no longer declares, or that is not of its type, is left out and
  named among the widget's problems; the rest is kept.

  As a write is, each value is checked for a secret with its name beside
  it, and so are the card's message and who last set the data: one that
  `Joseph.Secrets.secret?/2` objects to is left out and named, never
  repeated.
  """
  def put_data(%__MODULE__{} = widget, nil), do: widget

  def put_data(%__MODULE__{} = widget, text) do
    case Jason.decode(text) do
      {:ok, %{} = data} ->
        declared = widget.spec["data"]["values"]
        values = if is_map(data["values"]), do: data["values"], else: %{}

        {kept, problems} =
          Enum.reduce(values, {%{}, []}, fn {name, value}, {kept, problems} ->
            case Spec.validate_values(%{name => value}, declared) do
              {:ok, ok} ->
                if secret_value?(name, value),
                  do: {kept, problems ++ [withheld("/values/#{name}")]},
                  else: {Map.merge(kept, ok), problems}

              {:error, more} ->
                {kept, problems ++ more}
            end
          end)

        {images, image_problems} = images(data["images"])
        {error, error_problems} = text_field(data, "error")
        {updated_by, by_problems} = text_field(data, "updated_by")
        problems = problems ++ image_problems ++ error_problems ++ by_problems

        described =
          case data["images"] do
            %{} = images -> Map.keys(images)
            nil -> []
            _other -> :unknown
          end

        %{
          widget
          | values: Map.reject(kept, fn {_k, v} -> is_nil(v) end),
            images: images,
            described_images: described,
            described_series: described_series(data["series"]),
            updated_at: instant(text_or_nil(data["updated_at"])),
            data_changed_at: instant(text_or_nil(data["changed_at"])),
            updated_by: updated_by,
            error: error,
            problems:
              widget.problems ++
                (problems
                 |> Enum.map(&%{&1 | path: "data.json" <> &1.path})
                 |> scrub("data.json"))
        }

      _other ->
        %{
          widget
          | data_problem: "data.json is not a JSON object",
            problems:
              widget.problems ++ [%{path: "data.json", message: "data.json is not a JSON object"}]
        }
    end
  end

  # The images data.json describes, as far as each description is whole.
  defp images(nil), do: {%{}, []}

  defp images(%{} = images) do
    Enum.reduce(images, {%{}, []}, fn {name, meta}, {kept, problems} ->
      if Images.name?(name) and Images.meta?(meta),
        do: {Map.put(kept, name, Map.take(meta, ~w(type bytes width height sha256))), problems},
        else:
          {kept,
           problems ++
             [%{path: "/images/" <> name, message: "the image's description cannot be read"}]}
    end)
  end

  defp images(_other), do: {%{}, [%{path: "/images", message: "expected an object"}]}

  defp text_or_nil(value) when is_binary(value), do: value
  defp text_or_nil(_value), do: nil

  # A value checked as a write checks it: as JSON with its name beside it,
  # and each label and note of an items value alone.
  defp secret_value?(_name, nil), do: false

  defp secret_value?(name, value) do
    case Jason.encode(%{name => value}) do
      {:ok, json} -> secret?(json) or Enum.any?(item_strings(value), &secret?/1)
      {:error, _} -> true
    end
  end

  @doc """
  The labels and notes of an items value, which a secret check reads each
  alone as well, so that JSON's quoting does not hide one. Only as many
  items as an items value may hold are read; a longer list is refused by
  the value checks.
  """
  def item_strings(list) when is_list(list) do
    for %{} = item <- Enum.take(list, Spec.max_items()),
        key <- ["label", "note"],
        is_binary(item[key]),
        do: item[key]
  end

  def item_strings(_value), do: []

  @doc """
  Who asked for a widget (`:requested_by`, in `widget.md`) or last set its
  data (`:updated_by`, in `data.json`), as the files keep it. It can hold
  a task's name, which nothing checks for a secret when the task is
  started, and reading the file again withholds the whole `widget.md`,
  or leaves `updated_by` out and names it, for one; so what a read would
  refuse is masked here, and `nil` is kept when even the masked text
  would be refused.
  """
  def who(nil, _field), do: nil

  def who(text, field) when is_binary(text) do
    if refused_who?(text, field) do
      masked = Joseph.Secrets.masked(text)
      if refused_who?(masked, field), do: nil, else: masked
    else
      text
    end
  end

  # As `check/3` and `put_data/2` read the field back.
  defp refused_who?(text, :requested_by), do: secret?(text)
  defp refused_who?(text, :updated_by), do: secret_value?("updated_by", text)

  defp text_field(data, key) do
    case text_or_nil(data[key]) do
      nil -> {nil, []}
      text -> if secret_value?(key, text), do: {nil, [withheld("/" <> key)]}, else: {text, []}
    end
  end

  defp withheld(path),
    do: %{path: path, message: "it looks like a password, token or key, so it is not shown"}

  @doc "The text of a series' CSV file."
  def series_file(points) do
    IO.iodata_to_binary([
      "t,v\n"
      | Enum.map(points, fn {at, v} -> [DateTime.to_iso8601(at), ",", number(v), "\n"] end)
    ])
  end

  defp number(v) when is_integer(v), do: Integer.to_string(v)
  defp number(v) when is_float(v), do: Float.to_string(v)

  @doc """
  Puts the points from the text of a series' CSV file into a widget. A
  line that cannot be read is skipped and named among its problems.
  """
  def put_series(%__MODULE__{} = widget, _name, nil), do: widget

  def put_series(%__MODULE__{} = widget, name, text) do
    {points, problems} =
      text
      |> String.split(~r/\r?\n/)
      |> Enum.with_index(1)
      |> Enum.reduce({[], []}, fn
        {"", _n}, acc ->
          acc

        {"t,v", 1}, acc ->
          acc

        {line, n}, {points, bad} ->
          case parse_point(line) do
            {:ok, point} -> {[point | points], bad}
            :error -> {points, [{line, n} | bad]}
          end
      end)

    # At most 20 problems are kept, so only those lines are looked at
    # for a secret, which is never quoted.
    problems =
      problems
      |> Enum.reverse()
      |> Enum.take(max(20 - length(widget.problems), 0))
      |> Enum.map(fn {line, n} ->
        shown = String.slice(line, 0, 60)

        message =
          if secret?(line) or secret?(shown),
            do: "line #{n} cannot be read",
            else: "line #{n} cannot be read: #{shown}"

        %{path: "series/#{name}.csv", message: message}
      end)

    %{
      widget
      | series: Map.put(widget.series, name, points |> Enum.reverse() |> Spec.tidy()),
        problems: (widget.problems ++ problems) |> Enum.take(20)
    }
  end

  defp parse_point(line) do
    with [t, v] <- String.split(line, ","),
         {:ok, at, _offset} <- DateTime.from_iso8601(String.trim(t)),
         {:ok, v} <- value(String.trim(v)) do
      {:ok, {DateTime.truncate(at, :second), v}}
    else
      _ -> :error
    end
  end

  # A value written without a point or an exponent is a whole number, read
  # as one, so that it comes back exactly as it was written, however large:
  # through a float, 9007199254740993 would come back one less.
  defp value(text) do
    parsed =
      if String.contains?(text, [".", "e", "E"]),
        do: Float.parse(text),
        else: Integer.parse(text)

    case parsed do
      {v, ""} -> {:ok, v}
      _ -> :error
    end
  end

  @doc """
  When the widget last changed to the eye: its layout or spec, or the last
  write that left its values, series, pictures or error different,
  whichever is later. A write that set what was already there moves
  `updated_at`, which staleness counts from, and leaves this alone.
  A `data.json` from before `changed_at` was kept counts from `updated_at`.
  """
  def changed_at(%__MODULE__{modified: modified, updated_at: updated, data_changed_at: data}) do
    [modified, data || updated]
    |> Enum.reject(&is_nil/1)
    |> Enum.max(DateTime, fn -> nil end)
  end

  @doc """
  The width the card is drawn at: the user's choice from the layout, or
  else the size the spec suggests, or `full` for a widget whose files fail
  the checks.
  """
  def width(%__MODULE__{width: width}) when width in ["half", "full"], do: width
  def width(%__MODULE__{spec: %{"size" => size}}) when size in ["half", "full"], do: size
  def width(%__MODULE__{spec: nil}), do: "full"
  def width(%__MODULE__{}), do: "half"

  @doc "Whether the data is older than the spec's `stale_after`."
  def stale?(%__MODULE__{spec: spec, updated_at: %DateTime{} = at}, now) do
    case Spec.seconds(spec["stale_after"]) do
      nil -> false
      seconds -> DateTime.diff(now, at) > seconds
    end
  end

  def stale?(_widget, _now), do: false
end
