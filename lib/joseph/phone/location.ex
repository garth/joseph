defmodule Joseph.Phone.Location do
  @moduledoc """
  Where the phone is now, when Joseph asks (issue #53): one fix on
  request, and nothing else. There is no tracking and no history, and the
  server stores no location at all.

  It is off until the user turns it on, on the phone, in a question the
  app puts itself. The app tells the server whether it is on (`set/2`),
  so that Joseph can be told "off" without the phone being asked, but the
  switch that counts is the app's: a phone whose switch is off answers
  "off" whatever the server believes.

  `fix/1` asks the app over its connection (`JosephWeb.AppSocket`) and
  waits for the answer. The app asks Android for a current fix, shows the
  user a notification that Joseph read the phone's location, and answers
  with the coordinates, their accuracy and the time of the fix. The answer
  goes to the caller and nowhere else: not into a table, and not into an
  event. `Joseph.MCP.Tools` records in Joseph's log that a fix was asked
  for and how it ended, never the coordinates. They are in the tool's
  answer, so they are in Joseph's transcript and reach the model's
  provider, which the user accepted when the feature was designed.

  A fix is what the holder of the app's connection says, and is passed
  on as that (`Joseph.Phone`): the server cannot check a place. Which
  phone is asked is the app enrolled first among those that let Joseph
  ask, so a later enrolment cannot answer in the phone's place.
  """

  import Ecto.Query

  alias Joseph.Auth.Device
  alias Joseph.Phone
  alias Joseph.Phone.Key
  alias Joseph.Repo

  @pubsub Joseph.PubSub
  @timeout 30_000

  # What the app says when it has no fix to give.
  @reasons ~w(off permission background disabled timeout unavailable)

  @doc "Records what the app on `device_id` says of its switch: whether Joseph may ask."
  def set(device_id, on?) when is_boolean(on?) do
    # An app that says the same again changes nothing and tells nobody.
    {changed, _} =
      Repo.update_all(from(k in Key, where: k.device_id == ^device_id and k.location != ^on?),
        set: [location: on?]
      )

    if changed > 0,
      do: Phoenix.PubSub.broadcast(@pubsub, Phone.topic(), {:phone_changed, device_id})

    :ok
  end

  @doc """
  Asks the phone where it is now and waits up to `opts[:timeout]` ms
  (thirty seconds) for it.

  Returns `{:ok, fix}` with `:latitude` and `:longitude` in degrees,
  `:accuracy` in metres (or `nil`), `:time` (when the fix was made),
  `:provider` and `:device` (the device's name), or `{:error, reason}`:

    * `:no_phone`: no app is enrolled;
    * `:off`: the user has not let Joseph ask, on any phone;
    * `{:not_connected, last}`: the phone's app is not connected now, and
      `last` is when it last was, if ever;
    * `:no_answer`: the app did not answer in time;
    * `{:phone, reason}`: the app answered that it has no fix, with
      `"off"`, `"permission"` (Android's location permission is missing),
      `"background"` (it is not allowed all the time), `"disabled"`
      (location is off on the phone), `"timeout"` (no fix came) or
      `"unavailable"`.
  """
  def fix(opts \\ []) do
    case phone() do
      :no_phone ->
        {:error, :no_phone}

      :off ->
        {:error, :off}

      {key, device} ->
        if Phone.connected?(key.device_id),
          do: ask(key.device_id, device, opts[:timeout] || @timeout),
          else: {:error, {:not_connected, key.disconnected_at || key.connected_at}}
    end
  end

  # The app that may be asked: the one enrolled first among those whose
  # user has let Joseph ask, of a device that can still log in. Which
  # phone it is does not follow whoever connected or spoke last, so an app
  # enrolled later cannot put itself in the phone's place by connecting.
  defp phone do
    keys =
      Repo.all(
        from k in Key,
          join: d in Device,
          on: d.id == k.device_id,
          where: is_nil(d.revoked_at),
          order_by: [asc: k.inserted_at, asc: k.id],
          select: {k, d}
      )

    case {keys, Enum.find(keys, fn {key, _device} -> key.location end)} do
      {[], _} -> :no_phone
      {_, nil} -> :off
      {_, phone} -> phone
    end
  end

  # One caller asks a phone at a time, so that asking in a loop costs the
  # phone one fix at a time.
  defp ask(device_id, device, timeout) do
    :global.trans({{__MODULE__, device_id}, self()}, fn -> request(device_id, device, timeout) end)
  end

  defp request(device_id, device, timeout) do
    id = Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
    Phoenix.PubSub.subscribe(@pubsub, topic(device_id))

    Phoenix.PubSub.broadcast(
      @pubsub,
      Phone.device_topic(device_id),
      {:phone, :ask, "location", id}
    )

    receive do
      {:phone_location, ^id, {:ok, fix}} -> {:ok, Map.put(fix, :device, device.name)}
      {:phone_location, ^id, {:error, reason}} -> {:error, {:phone, reason}}
    after
      timeout -> {:error, :no_answer}
    end
  after
    Phoenix.PubSub.unsubscribe(@pubsub, topic(device_id))
  end

  @doc """
  The app on `device_id` has answered a request. The answer is checked
  and handed to whoever asked, and kept nowhere. One that is no fix and
  no reason the app is known to give is passed on as `"unavailable"`.
  """
  def answered(device_id, %{"id" => id} = answer) when is_binary(id) do
    Phoenix.PubSub.broadcast(@pubsub, topic(device_id), {:phone_location, id, read(answer)})
    :ok
  end

  def answered(_device_id, _answer), do: :ok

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

  @doc "The topic the app's answers are passed on (`{:phone_location, id, answer}`)."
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

  def explain(:no_answer), do: "The phone did not answer in time."
  def explain({:phone, "off"}), do: explain(:off)

  def explain({:phone, "permission"}),
    do: "Android does not let the app read the phone's location. The user allows it on the phone."

  def explain({:phone, "background"}),
    do:
      "Android lets the app read the location only while it is open. The user sets it to " <>
        "\"Allow all the time\" in the phone's settings for the app."

  def explain({:phone, "disabled"}), do: "Location is switched off on the phone."
  def explain({:phone, "timeout"}), do: "The phone could not get a fix in time."
  def explain({:phone, _reason}), do: "The phone could not give its location."

  @doc "One word for how a request ended, for the log: `ok` or the reason."
  def outcome({:ok, _fix}), do: "ok"
  def outcome({:error, {:phone, reason}}), do: reason
  def outcome({:error, {:not_connected, _last}}), do: "not_connected"
  def outcome({:error, reason}) when is_atom(reason), do: Atom.to_string(reason)
end
