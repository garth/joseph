defmodule Joseph.Phone.Location do
  @moduledoc """
  Where the phone is now, when Joseph asks (issue #53): one fix on
  request. The server keeps no record of its own of where the phone was:
  no table and no event holds a place.

  That is not the same as no copy anywhere. A fix Joseph asked for is the
  answer to a tool call, so it is in Joseph's transcript, which the harness keeps on this
  machine, and it reaches the model's provider. Whatever Joseph then
  writes from it is kept like the rest of what it writes: a message is in
  the conversation's log, its masked copy and the search, and may go out
  in a notification, and a brief is in the task's log and transcript. The
  tool's description tells Joseph to give a place in words and not to
  repeat the coordinates. The user accepted that a fix goes to the model
  when the feature was designed.

  It is off until the user turns it on, on the phone, in a question the
  app puts itself. The app tells the server whether it is on (`set/2`),
  so that Joseph can be told "off" without the phone being asked, but the
  switch that counts is the app's: a phone whose switch is off answers
  "off" whatever the server believes. Turned off while a request waits,
  the request ends as "off" at once, and a fix that still arrives is
  dropped.

  `fix/1` asks the app over its connection (`JosephWeb.AppSocket`) and
  waits for the answer. The app asks Android for a current fix, shows the
  user a notification that Joseph read the phone's location, and answers
  with the coordinates, their accuracy and the time of the fix. A phone
  that cannot show the notification gives no fix. The answer goes to the
  caller and nowhere else. `Joseph.MCP.Tools` records in Joseph's log that
  a fix was asked for and how it ended, never the coordinates.

  The phone is asked only so often: once in `:location_every` ms (a
  minute) and `:location_hourly` times in an hour (6), both under
  `config :joseph, :phone`. So one fix on request cannot be turned into a
  track by asking again and again. The times the phone was asked are kept
  on the app's row for an hour (`location_asked`), and nothing else is.
  The phone keeps a limit of its own, and shows each read as a
  notification of its own with a count.

  Which phone is asked does not follow what the apps say. It is the app
  that was enrolled first, of the devices that can still log in
  (`phone/0`). When that phone's switch is off the answer is "off", even
  if an app enrolled later says its own is on, so a later enrolment cannot
  answer in the phone's place. A fix is still the word of whoever holds
  that app's connection, and is passed on as that (`Joseph.Phone`): the
  server cannot check a place.

  ## For the weather

  `nearby/2` is the other way a place is asked for: by the quick lane,
  when the user has just asked a locked phone about the weather and named
  no place (`Joseph.QuickAnswers.Weather`). It has the same switch, and
  otherwise rules of its own:

    * It asks the phone that was spoken to, over that phone's own
      connection, with a request of its own kind (`weather`). An app that
      does not know the kind does not answer.
    * The app answers only just after the assistant gesture, so the server
      cannot use it to follow the phone. It shows no notification for it.
    * The app rounds the place to two decimal places, about a kilometre,
      before it answers, and `nearby/2` rounds it again. It sends no
      accuracy and no provider.
    * A place found more than fifteen minutes ago is refused.
    * It goes to the weather service. It reaches no model, no transcript,
      no event and no log.
    * It does not count towards the limits above, which are for Joseph's
      reads. The quick lane has its own (`Joseph.QuickAnswers.Limiter`),
      and so does the app.
  """

  import Ecto.Query

  alias Joseph.Auth.Device
  alias Joseph.Phone
  alias Joseph.Phone.Key
  alias Joseph.Repo

  @pubsub Joseph.PubSub
  @timeout 30_000

  # How often the phone is asked at most, unless the configuration says
  # otherwise.
  @every 60_000
  @hourly 6
  @hour 3_600_000

  # The oldest place the weather is asked for, in seconds, and how far
  # ahead of the server's the phone's clock may be.
  @oldest 15 * 60
  @ahead 2 * 60

  # What the app says when it has no fix to give.
  @reasons ~w(off permission background notifications too_often disabled timeout unavailable)

  @doc """
  Records what the app on `device_id` says of its switch: whether Joseph
  may ask. A request that waits for that phone ends when it says no.
  """
  def set(device_id, on?) when is_boolean(on?) do
    # An app that says the same again changes nothing and tells nobody.
    {changed, _} =
      Repo.update_all(from(k in Key, where: k.device_id == ^device_id and k.location != ^on?),
        set: [location: on?]
      )

    if changed > 0,
      do: Phoenix.PubSub.broadcast(@pubsub, Phone.topic(), {:phone_changed, device_id})

    unless on?, do: Phoenix.PubSub.broadcast(@pubsub, topic(device_id), :phone_location_off)

    :ok
  end

  @doc """
  The app Joseph asks, as `{key, device}`, or `nil` when none is
  enrolled: the one enrolled first, of the devices that can still log in.
  Nothing an app says changes which it is. A device that is disconnected
  in its app and connected again counts as enrolled then.
  """
  def phone do
    Repo.one(
      from k in Key,
        join: d in Device,
        on: d.id == k.device_id,
        where: is_nil(d.revoked_at),
        order_by: [asc: k.inserted_at, asc: k.id],
        limit: 1,
        select: {k, d}
    )
  end

  @doc """
  Asks the phone where it is now and waits up to `opts[:timeout]` ms
  (thirty seconds) for it.

  Returns `{:ok, fix}` with `:latitude` and `:longitude` in degrees,
  `:accuracy` in metres (or `nil`), `:time` (when the fix was made),
  `:provider` and `:device` (the device's name), or `{:error, reason}`:

    * `:no_phone`: no app is enrolled;
    * `:off`: the user has not let Joseph ask, on the phone that is asked;
    * `{:not_connected, last}`: the phone's app is not connected now, and
      `last` is when it last was, if ever;
    * `{:too_soon, seconds}`: the phone was asked less than
      `:location_every` ago, and may be asked again in `seconds`;
    * `{:too_many, seconds}`: it has been asked `:location_hourly` times
      in the last hour;
    * `:no_answer`: the app did not answer in time;
    * `{:phone, reason}`: the app answered that it has no fix, with
      `"off"`, `"permission"` (Android's location permission is missing),
      `"background"` (it is not allowed all the time), `"notifications"`
      (it cannot show the user that the location was read), `"too_often"`
      (the phone's own limit), `"disabled"` (location is off on the
      phone), `"timeout"` (no fix came) or `"unavailable"`.
  """
  def fix(opts \\ []) do
    case phone() do
      nil ->
        {:error, :no_phone}

      {%Key{location: false}, _device} ->
        {:error, :off}

      {key, device} ->
        if Phone.connected?(key.device_id),
          do: ask(key.device_id, device, opts[:timeout] || @timeout),
          else: {:error, {:not_connected, key.disconnected_at || key.connected_at}}
    end
  end

  @doc """
  About where the phone `device_id` is, for the weather: `{:ok,
  %{latitude:, longitude:}}` to two decimal places, or `{:error,
  reason}`, with `fix/1`'s reasons and `:old` for a place found too long
  ago. It waits `:location_timeout` ms of the quick lane's settings, or
  `opts[:timeout]`. `opts[:now]` is the instant a place's age is counted
  to.
  """
  def nearby(device_id, opts \\ [])
  def nearby(nil, _opts), do: {:error, :no_phone}

  def nearby(device_id, opts) do
    key =
      Repo.one(
        from k in Key,
          join: d in Device,
          on: d.id == k.device_id,
          where: k.device_id == ^device_id and is_nil(d.revoked_at)
      )

    cond do
      is_nil(key) ->
        {:error, :no_phone}

      not key.location ->
        {:error, :off}

      not Phone.connected?(device_id) ->
        {:error, {:not_connected, key.disconnected_at || key.connected_at}}

      true ->
        timeout = opts[:timeout] || Joseph.QuickAnswers.config()[:location_timeout]

        with {:ok, fix} <- request(device_id, "weather", timeout),
             do: recent(fix, opts[:now] || DateTime.utc_now())
    end
  end

  defp recent(%{time: %DateTime{} = time} = fix, now) do
    if DateTime.diff(now, time) in -@ahead..@oldest//1,
      do:
        {:ok,
         %{
           latitude: Float.round(fix.latitude * 1.0, 2),
           longitude: Float.round(fix.longitude * 1.0, 2)
         }},
      else: {:error, :old}
  end

  # With no time there is no telling how old it is.
  defp recent(_fix, _now), do: {:error, :old}

  # One caller asks a phone at a time, and each is held to the limits. The
  # request is counted before it is made, so that nothing that goes wrong
  # after lets another through sooner. One the phone answered with no
  # place was no read, and is not counted.
  defp ask(device_id, device, timeout) do
    :global.trans({{__MODULE__, device_id}, self()}, fn ->
      now = System.system_time(:millisecond)

      with :ok <- reserve(device_id, now) do
        answer = request(device_id, "location", timeout)
        if match?({:error, {:phone, _reason}}, answer), do: release(device_id, now)
        with {:ok, fix} <- answer, do: {:ok, Map.put(fix, :device, device.name)}
      end
    end)
  end

  defp reserve(device_id, now) do
    {every, hourly} = limits()

    case asked(device_id) do
      nil ->
        {:error, :no_phone}

      asked ->
        # A time later than now is from before the clock was set back.
        recent = Enum.filter(asked, &(&1 > now - @hour and &1 <= now))
        last = Enum.max(recent, fn -> nil end)

        cond do
          last && now - last < every ->
            {:error, {:too_soon, seconds(every - (now - last))}}

          recent != [] and length(recent) >= hourly ->
            {:error, {:too_many, seconds(Enum.min(recent) + @hour - now)}}

          true ->
            put_asked(device_id, recent ++ [now])
        end
    end
  end

  defp release(device_id, at) do
    case asked(device_id) do
      nil -> :ok
      asked -> put_asked(device_id, List.delete(asked, at))
    end
  end

  defp asked(device_id) do
    case Repo.one(
           from k in Key, where: k.device_id == ^device_id, select: {k.id, k.location_asked}
         ) do
      nil -> nil
      {_id, asked} -> asked || []
    end
  end

  defp put_asked(device_id, asked) do
    Repo.update_all(from(k in Key, where: k.device_id == ^device_id),
      set: [location_asked: asked]
    )

    :ok
  end

  defp limits do
    config = Application.get_env(:joseph, :phone, [])
    {config[:location_every] || @every, config[:location_hourly] || @hourly}
  end

  defp seconds(ms), do: max(1, ceil(ms / 1000))

  defp request(device_id, what, timeout) do
    id = Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
    Phoenix.PubSub.subscribe(@pubsub, topic(device_id))

    Phoenix.PubSub.broadcast(
      @pubsub,
      Phone.device_topic(device_id),
      {:phone, :ask, what, id}
    )

    receive do
      {:phone_location, ^id, {:ok, fix}} -> {:ok, fix}
      {:phone_location, ^id, {:error, reason}} -> {:error, {:phone, reason}}
      # The user turned it off on the phone while the request waited.
      :phone_location_off -> {:error, {:phone, "off"}}
    after
      timeout -> {:error, :no_answer}
    end
  after
    Phoenix.PubSub.unsubscribe(@pubsub, topic(device_id))
    forget()
  end

  # An answer that came after the caller stopped waiting, or to another
  # request, is not left in the caller's mailbox.
  defp forget do
    receive do
      {:phone_location, _id, _answer} -> forget()
      :phone_location_off -> forget()
    after
      0 -> :ok
    end
  end

  @doc """
  The app on `device_id` has answered a request. The answer is checked
  and handed to whoever asked, and kept nowhere. One that is no fix and
  no reason the app is known to give is passed on as `"unavailable"`, and
  a fix from an app that has said its switch is off is passed on as
  `"off"`.
  """
  def answered(device_id, %{"id" => id} = answer) when is_binary(id) do
    answer =
      case read(answer) do
        {:ok, _fix} = fix -> if on?(device_id), do: fix, else: {:error, "off"}
        error -> error
      end

    Phoenix.PubSub.broadcast(@pubsub, topic(device_id), {:phone_location, id, answer})
    :ok
  end

  def answered(_device_id, _answer), do: :ok

  defp on?(device_id),
    do: Repo.exists?(from k in Key, where: k.device_id == ^device_id and k.location)

  defp read(%{"latitude" => latitude, "longitude" => longitude} = answer)
       when is_number(latitude) and is_number(longitude) and latitude >= -90 and latitude <= 90 and
              longitude >= -180 and longitude <= 180 do
    {:ok,
     %{
       latitude: latitude,
       longitude: longitude,
       accuracy: accuracy(answer["accuracy"]),
       time: time(answer["time"]),
       provider: provider(answer["provider"])
     }}
  end

  defp read(%{"error" => reason}) when reason in @reasons, do: {:error, reason}
  defp read(_answer), do: {:error, "unavailable"}

  defp accuracy(metres) when is_number(metres) and metres >= 0, do: metres
  defp accuracy(_metres), do: nil

  # When the fix was made, which the app gives in milliseconds.
  defp time(ms) when is_integer(ms) do
    case DateTime.from_unix(ms, :millisecond) do
      {:ok, time} -> time
      {:error, _} -> nil
    end
  end

  defp time(_ms), do: nil

  defp provider(provider) when is_binary(provider), do: String.slice(provider, 0, 20)
  defp provider(_provider), do: nil

  @doc """
  The topic the app's answers are passed on (`{:phone_location, id,
  answer}`), and the word that its switch went off (`:phone_location_off`).
  """
  def topic(device_id), do: "phone-location:" <> device_id

  @doc "In words, for Joseph, why there is no fix."
  def explain(:no_phone),
    do: "No phone is connected to Joseph. The user connects one in the Android app's settings."

  def explain(:off),
    do:
      "The user has not let Joseph ask their phone where it is. They turn it on in the " <>
        "Android app's settings, under This phone."

  def explain({:not_connected, nil}),
    do: "The phone's app is not connected to the server, and has not been yet."

  def explain({:not_connected, %DateTime{} = last}),
    do:
      "The phone's app is not connected to the server now. It was last connected at " <>
        "#{DateTime.to_iso8601(DateTime.truncate(last, :second))}. It may be off, asleep or " <>
        "away from its network."

  def explain({:too_soon, seconds}),
    do:
      "The phone was asked where it is a moment ago, and the server asks it only so often. " <>
        "Use the answer you were given then, or ask again in #{seconds} seconds."

  def explain({:too_many, seconds}),
    do:
      "The phone has been asked where it is as often as the server allows in an hour. " <>
        "Use the last answer you were given, or ask again in about #{minutes(seconds)}."

  def explain(:no_answer), do: "The phone did not answer in time."
  def explain({:phone, "off"}), do: explain(:off)

  def explain({:phone, "permission"}),
    do: "Android does not let the app read the phone's location. The user allows it on the phone."

  def explain({:phone, "background"}),
    do:
      "Android lets the app read the location only while it is open. The user sets it to " <>
        "\"Allow all the time\" in the phone's settings for the app."

  def explain({:phone, "notifications"}),
    do:
      "Android does not let the app show notifications, and the phone gives its location " <>
        "only when it can show the user that it was read. The user allows notifications " <>
        "for the app in the phone's settings."

  def explain({:phone, "too_often"}),
    do:
      "The phone has given its location as often as it does in a short time. Use the last " <>
        "answer you were given, or ask again later."

  def explain({:phone, "disabled"}), do: "Location is switched off on the phone."
  def explain({:phone, "timeout"}), do: "The phone could not get a fix in time."
  def explain({:phone, _reason}), do: "The phone could not give its location."

  defp minutes(seconds) when seconds < 90, do: "a minute"
  defp minutes(seconds), do: "#{ceil(seconds / 60)} minutes"

  @doc "One word for how a request ended, for the log: `ok` or the reason."
  def outcome({:ok, _fix}), do: "ok"
  def outcome({:error, {:phone, reason}}), do: reason
  def outcome({:error, {:not_connected, _last}}), do: "not_connected"
  def outcome({:error, {:too_soon, _seconds}}), do: "too_soon"
  def outcome({:error, {:too_many, _seconds}}), do: "too_many"
  def outcome({:error, reason}) when is_atom(reason), do: Atom.to_string(reason)
end
