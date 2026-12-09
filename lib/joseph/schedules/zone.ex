defmodule Joseph.Schedules.Zone do
  @moduledoc """
  Time zones, by their IANA names (`America/Toronto`).

  The server keeps every instant in UTC and does its arithmetic there. A
  zone matters in two places only: turning a time on the clock that a
  schedule names into the instant it means, and saying an instant back to
  the user. Neither reads the machine's own zone, which may be anything.

  The zone database is the `tz` package, which is built from the IANA
  data it ships with. It asks nothing of the network or of the machine,
  so it is the same in a Nix build as anywhere else, and it is brought up
  to date by updating the package (`version/0` says which release of the
  data is in use).

  The user's own zone comes from their browser, which reports it when a
  page connects (`Joseph.Auth.report_time_zone/2`). `of_user/1` says
  which zone a schedule should be made in when nobody names one.
  """

  import Ecto.Query

  alias Joseph.Auth
  alias Joseph.Repo
  alias Joseph.Sessions.{Event, Session}

  @database Tz.TimeZoneDatabase
  @utc "Etc/UTC"

  @doc "The time zone database every conversion here goes through."
  def database, do: @database

  @doc "The release of the IANA data in use, such as `2026d`."
  def version, do: Tz.iana_version()

  @doc "The zone a schedule is in when nothing says otherwise."
  def utc, do: @utc

  @doc "Whether `name` is a zone the database knows. Names are case-sensitive."
  def valid?(name) when is_binary(name) do
    byte_size(name) <= 64 and String.printable?(name) and
      match?({:ok, _now}, DateTime.now(name, @database))
  end

  def valid?(_name), do: false

  # Every name the database answers to: the zones and the links (old or
  # other names for a zone, such as US/Eastern) in the IANA files it was
  # compiled from, read once when this module is compiled.
  @iana_files ~w(africa antarctica asia australasia backward etcetera europe northamerica southamerica)
  @iana_dir Path.join(to_string(:code.priv_dir(:tz)), "tzdata#{Tz.iana_version()}")
  for file <- @iana_files, do: @external_resource(Path.join(@iana_dir, file))

  @names for(
           file <- @iana_files,
           line <- File.stream!(Path.join(@iana_dir, file)),
           name <-
             case String.split(line) do
               ["Zone", name | _] -> [name]
               ["Link", _target, name | _] -> [name]
               _ -> []
             end,
           uniq: true,
           do: name
         )
         |> Enum.sort()

  @doc """
  Every zone name `valid?/1` accepts, in order. They come from the IANA
  files the database was compiled from, so the list changes with the
  `tz` package and with nothing else.
  """
  def names, do: Enum.filter(@names, &valid?/1)

  @doc """
  The zones with the offset from UTC each has at `at`, such as
  `{"America/Toronto", "UTC-05:00"}`, for a list to choose from.
  """
  def choices(%DateTime{} = at \\ DateTime.utc_now()) do
    for name <- names(), do: {name, "UTC" <> offset(local(at, name))}
  end

  @doc """
  What a search for a zone is matched against: the name in lower case,
  with underscores and runs of white space as one space, so that
  `America/New_York` is found by "new york" as well as "York". The
  zone picker in the browser (`assets/js/zone_search.js`) does the same.
  """
  def search_key(text) when is_binary(text) do
    text |> String.downcase() |> String.replace(~r/[\s_]+/u, " ") |> String.trim()
  end

  @doc "Whether the zone `name` matches what someone typed."
  def matches?(name, query), do: String.contains?(search_key(name), search_key(query))

  @doc "The instant `at` as the clock shows it in `zone`."
  def local(%DateTime{} = at, zone), do: DateTime.shift_zone!(at, zone, @database)

  @doc "The instant `at` in UTC, to the second."
  def to_utc(%DateTime{} = at) do
    at |> DateTime.shift_zone!(@utc, @database) |> DateTime.truncate(:second)
  end

  @doc """
  The instants at which the clock in `zone` shows `naive`, in UTC and in
  order. There is one as a rule. There are two for a time in the hour that
  is repeated when clocks go back. For a time in the hour that is left
  out when clocks go forward there is one, the moment the clocks change,
  which is the first valid instant after it.
  """
  def instants(%NaiveDateTime{} = naive, zone) do
    case DateTime.from_naive(naive, zone, @database) do
      {:ok, at} -> [to_utc(at)]
      {:ambiguous, first, second} -> [to_utc(first), to_utc(second)]
      {:gap, _before, afterwards} -> [to_utc(afterwards)]
    end
  end

  @doc """
  A time for a person and a time for a program: `%{local: "Wed 9 Dec 2026
  21:00 EST (UTC-05:00)", utc: "2026-12-10T02:00:00Z", time_zone: zone}`.
  """
  def describe(%DateTime{} = at, zone) do
    local = local(at, zone)

    %{
      local: Calendar.strftime(local, "%a %-d %b %Y %H:%M %Z") <> " (UTC#{offset(local)})",
      utc: at |> to_utc() |> DateTime.to_iso8601(),
      time_zone: zone
    }
  end

  defp offset(%DateTime{utc_offset: utc, std_offset: std}) do
    seconds = utc + std
    sign = if seconds < 0, do: "-", else: "+"
    minutes = div(abs(seconds), 60)

    sign <>
      String.pad_leading("#{div(minutes, 60)}", 2, "0") <>
      ":" <> String.pad_leading("#{rem(minutes, 60)}", 2, "0")
  end

  @doc """
  The user's zone, for a schedule that Joseph (`session`) makes without
  naming one. Returns `{zone, source}`, where `source` is:

    * `:message_device`: the zone of the browser that sent the last
      message in the session's log, which is the one the user is at
    * `:last_report`: the zone a browser reported most recently, when the
      last message came from no browser or from one that has reported none
    * `:configured`: `config :joseph, :default_time_zone`, when no browser
      has reported a zone
    * `:none`: UTC, because there is nothing to go by
  """
  def of_user(session \\ nil) do
    with nil <- message_zone(session),
         nil <- last_reported(),
         nil <- configured() do
      {@utc, :none}
    end
  end

  defp message_zone(%Session{id: id}) do
    device =
      Repo.one(
        from e in Event,
          where:
            e.session_id == ^id and e.type == "input_queued" and e.sender == "user" and
              not is_nil(e.device),
          order_by: [desc: e.seq],
          limit: 1,
          select: e.device
      )

    with id when is_binary(id) <- device,
         zone when is_binary(zone) <- Auth.time_zone(id),
         true <- valid?(zone) do
      {zone, :message_device}
    else
      _ -> nil
    end
  end

  defp message_zone(_session), do: nil

  defp last_reported do
    case Auth.last_time_zone() do
      zone when is_binary(zone) -> if valid?(zone), do: {zone, :last_report}
      nil -> nil
    end
  end

  defp configured do
    case Application.get_env(:joseph, :default_time_zone) do
      zone when is_binary(zone) -> if valid?(zone), do: {zone, :configured}
      _ -> nil
    end
  end
end
