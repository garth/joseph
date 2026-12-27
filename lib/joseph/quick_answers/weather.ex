defmodule Joseph.QuickAnswers.Weather do
  @moduledoc """
  The quick lane's weather: today's and tomorrow's, from Open-Meteo.

  It is the weather where the phone is, unless the question names a place:

    * With no place named, the app of the phone that was spoken to is
      asked where it is (`Joseph.Phone.Location.nearby/2`), and only then.
      It answers to about a kilometre. The answer says "where you are",
      because no name is looked up for it and the coordinates are never
      said.
    * A town or city named in the question is looked up in a list on the
      server (`Joseph.QuickAnswers.Places`), and its name is sent nowhere.
      The place in the settings, if one is set, is known without that.
    * A place only the user would know ("at home", "at Mum's") and a name
      that is not on the list are not answered here, and wait for the
      unlock.
    * When the phone gives no location, the answer says so, and goes on
      with the weather at the place in the settings if one is set.

  The request that goes out holds the place's coordinates, rounded to two
  decimal places (about a kilometre), and the names of the figures
  wanted. It holds nothing else: no key, no account, nothing of the
  request's words, nothing that says who asks. The reply is never shown
  to a model, and neither is the location. The figures are checked to be
  numbers in a sane range and the sentence is put together here, so
  nothing the forecast says can put words in the answer.

  Forecasts for named places are kept for fifteen minutes, so pressing the
  button again asks nobody. One for where the phone is is not kept, since
  what it is kept under would say where the phone was.
  """

  alias Joseph.Phone.Location
  alias Joseph.QuickAnswers
  alias Joseph.QuickAnswers.Fetch
  alias Joseph.QuickAnswers.Places

  @service "https://api.open-meteo.com/v1/forecast"
  @table __MODULE__
  @keep_ms 15 * 60 * 1000

  @later "later|tonight|this afternoon|this evening"
  @now "(?: right)?(?: now| today| outside| out| currently| at the moment| like| #{String.replace(@later, "|", "| ")})*"

  # "Do I need an umbrella", "should I take a coat".
  @wrap "(?:(?:do|will|would|should) i (?:need|take|bring|wear)|do i need to (?:take|bring|wear)) " <>
          "(?:an|a|my) (?:umbrella|brolly|coat|raincoat|jacket)"

  @current [
    ~r/^(?:what is|how is) the (?:weather|temperature)(?: like)?#{@now}$/,
    ~r/^(?:what is|how is) (?:the )?(?:weather|temperature)(?: like)? (?:outside|today|now)$/,
    ~r/^(?:what is|how is) it like outside#{@now}$/,
    ~r/^(?:what is|what does) the (?:weather )?forecast(?: say| look like)?#{@now}$/,
    ~r/^(?:the )?(?:weather|forecast|temperature)#{@now}$/,
    ~r/^how (?:cold|hot|warm) is it#{@now}$/,
    ~r/^is it (?:cold|hot|warm|raining|snowing|windy|sunny)#{@now}$/,
    ~r/^(?:will|is) it(?: going to)? (?:rain|snow)#{@now}$/,
    ~r/^#{@wrap}#{@now}$/
  ]

  @tomorrow [
    ~r/^(?:what is|how is) the (?:weather|temperature)(?: like| going to be| going to be like)? tomorrow$/,
    ~r/^(?:what is|what does) the (?:weather )?forecast(?: say| look like)? tomorrow$/,
    ~r/^(?:what will|how will) the weather be(?: like)? tomorrow$/,
    ~r/^(?:the )?(?:weather|forecast|temperature) tomorrow$/,
    ~r/^(?:will|is) it(?: going to)?(?: be)? (?:rain|snow|cold|hot|warm|raining|snowing) tomorrow$/,
    ~r/^#{@wrap} tomorrow$/
  ]

  # WMO weather codes, as Open-Meteo gives them.
  @skies %{
    0 => "clear",
    1 => "mostly clear",
    2 => "partly cloudy",
    3 => "overcast",
    45 => "foggy",
    48 => "foggy, with frost",
    51 => "drizzling lightly",
    53 => "drizzling",
    55 => "drizzling heavily",
    56 => "drizzling and freezing",
    57 => "drizzling and freezing",
    61 => "raining lightly",
    63 => "raining",
    65 => "raining heavily",
    66 => "raining and freezing",
    67 => "raining and freezing",
    71 => "snowing lightly",
    73 => "snowing",
    75 => "snowing heavily",
    77 => "snowing in grains",
    80 => "showery",
    81 => "showery",
    82 => "showery, and heavily",
    85 => "snowing in showers",
    86 => "snowing in heavy showers",
    95 => "thundery",
    96 => "thundery, with hail",
    99 => "thundery, with hail"
  }

  @days %{
    0 => "clear skies",
    1 => "mostly clear skies",
    2 => "some cloud",
    3 => "cloud",
    45 => "fog",
    48 => "freezing fog",
    51 => "light drizzle",
    53 => "drizzle",
    55 => "heavy drizzle",
    56 => "freezing drizzle",
    57 => "freezing drizzle",
    61 => "light rain",
    63 => "rain",
    65 => "heavy rain",
    66 => "freezing rain",
    67 => "freezing rain",
    71 => "light snow",
    73 => "snow",
    75 => "heavy snow",
    77 => "snow grains",
    80 => "showers",
    81 => "showers",
    82 => "heavy showers",
    85 => "snow showers",
    86 => "heavy snow showers",
    95 => "thunderstorms",
    96 => "thunderstorms with hail",
    99 => "thunderstorms with hail"
  }

  # Ways to say "where I am".
  @here Regex.compile!(
          " (?:(?:(?:for|in|from|at|around|round|near|over) )?(?:here|where i am|where i'm at)" <>
            "|nearby|near by|(?:near|around|round) me" <>
            "|(?:in|for|at|around|near) (?:my|this) (?:current )?(?:area|location|town|city|village))(?= |$)"
        )

  # Ways to say a day that are said another way in the patterns:
  # "tomorrow's weather" is "the weather tomorrow", and "the weather for
  # tomorrow" is that too.
  @days_weather ~r/\b(today|tomorrow|tonight)'s ((?:weather forecast|weather|forecast|temperature)(?: going to be)?(?: like| say| look like)?)(?= |$)/
  @for_day ~r/ for(?= (?:today|tomorrow|tonight)(?: |$))/

  # What may follow the place in a question: "in Leeds tomorrow".
  @trailing "(?: (?:right now|now|today|tomorrow|outside|currently|at the moment|#{@later}))*"

  @doc """
  What a plain request (`Joseph.QuickAnswers.Phrase`) asks of the
  weather: `{day, place}`, with `:today` or `:tomorrow` and `:here`,
  `:configured` or `{:town, town}` (a town as
  `Joseph.QuickAnswers.Places.find/3` gives it); `:private` when it asks
  for the weather at a place only the user would know; `:unlisted` when
  the place it names is no town on the list; or `:none` when it is not a
  question about the weather that this module answers. `names` are the
  names the server knows, which no town may have.
  """
  def asks(plain, names \\ []) when is_binary(plain) do
    plain =
      plain
      |> String.replace(@days_weather, "the \\2 \\1")
      |> String.replace(@for_day, "")

    if day = day(String.replace(plain, @here, "", global: false)),
      do: {day, :here},
      else: elsewhere(plain, names)
  end

  @doc "Whether a plain request asks about the wind, so that the answer says it however light it is."
  def windy?(plain), do: Regex.match?(~r/\bwindy\b/, plain)

  defp day(plain) do
    cond do
      Enum.any?(@tomorrow, &Regex.match?(&1, plain)) -> :tomorrow
      Enum.any?(@current, &Regex.match?(&1, plain)) -> :today
      true -> nil
    end
  end

  # Every "in", "for" or the like may be the one before the place
  # ("the forecast for tomorrow in Leeds"), so each is tried.
  defp elsewhere(plain, names) do
    found =
      for {before, word, said, rest} <- places_in(plain),
          day = day(before <> rest),
          do: {day, vet(word, said, names)}

    refusals = for {_day, refusal} <- found, refusal in [:private, :unlisted], do: refusal

    cond do
      place = Enum.find(found, fn {_day, place} -> place not in refusals end) -> place
      :private in refusals -> :private
      refusals != [] -> :unlisted
      true -> :none
    end
  end

  defp places_in(plain) do
    for [{start, length}, {at, size}] <-
          Regex.scan(~r/ (in|for|at|near|around)(?= )/, plain, return: :index) do
      from = start + length
      tail = binary_part(plain, from, byte_size(plain) - from)
      [_, said, rest] = Regex.run(~r/\A (.*?)(#{@trailing})\z/u, tail)
      {binary_part(plain, 0, start), binary_part(plain, at, size), said, rest}
    end
  end

  # "At" goes with a place of one's own ("at Sarah's", "at Heathrow"), and
  # a town is something one is in.
  defp vet(word, said, names) do
    cond do
      configured?(said) ->
        :configured

      word == "at" ->
        :private

      true ->
        with {:ok, town} <- Places.find(said, word, names), do: {:town, town}
    end
  end

  @doc """
  The weather for `day` at `place` (as `asks/2` gives it), as a sentence:
  `{:ok, sentence}`, or `{:error, reason}` (`:no_place`, `:timeout`,
  `:service_down`, `:service_failed` or `:bad_answer`).

  `opts[:device]` is the device that was spoken to, whose app is asked for
  `:here`. `opts[:now]` is the instant it is asked at, and the day is
  counted from the date at the place then, whenever the forecast was
  fetched. With `opts[:wind]` today's wind is said even when it is light.
  """
  def answer(day, place, opts \\ [])

  def answer(day, :here, opts) do
    now = now(opts)

    case Location.nearby(opts[:device], now: now) do
      {:ok, fix} -> at(day, Map.put(fix, :name, :here), opts)
      {:error, reason} -> without_location(day, reason, opts)
    end
  end

  def answer(day, :configured, opts) do
    with {:ok, place} <- place(), do: at(day, place, opts)
  end

  def answer(day, {:town, town}, opts), do: at(day, town, opts)

  defp now(opts), do: opts[:now] || DateTime.utc_now()

  defp at(day, place, opts) do
    with {:ok, forecast} <- forecast(place),
         {:ok, figures} <- figures(forecast, day, now(opts)) do
      {:ok, sentence(day, place, Map.put(forecast, :say_wind, opts[:wind] == true), figures)}
    end
  end

  defp without_location(day, reason, opts) do
    why = "I can't tell where you are#{why(reason)}."

    case place() do
      {:ok, place} ->
        with {:ok, sentence} <- at(day, place, opts), do: {:ok, why <> " " <> sentence}

      {:error, :no_place} ->
        {:ok, why <> " Ask again with the name of a town."}
    end
  end

  defp why(:off), do: ", because location is off in the Joseph app's settings"
  defp why({:phone, "off"}), do: why(:off)

  defp why({:phone, reason}) when reason in ["permission", "background"],
    do: ", because Android doesn't let the Joseph app read the location"

  defp why({:phone, "disabled"}), do: ", because location is switched off on the phone"
  defp why(_reason), do: " just now"

  @doc """
  The place in the settings, which need not have one:
  `{:ok, %{name:, latitude:, longitude:}}`, or `{:error, :no_place}`.
  """
  def place do
    config = QuickAnswers.config()

    with name when is_binary(name) and name != "" <- config[:place],
         latitude when is_number(latitude) and latitude >= -90 and latitude <= 90 <-
           config[:latitude],
         longitude when is_number(longitude) and longitude >= -180 and longitude <= 180 <-
           config[:longitude] do
      {:ok,
       %{
         name: name |> String.replace(~r/[^\p{L}\p{N} '.-]/u, "") |> String.slice(0, 40),
         latitude: Float.round(latitude * 1.0, 2),
         longitude: Float.round(longitude * 1.0, 2)
       }}
    else
      _ -> {:error, :no_place}
    end
  end

  @doc "The query sent to the weather service for `place`. It is all that is sent."
  def query(place) do
    [
      latitude: place.latitude,
      longitude: place.longitude,
      current: "temperature_2m,apparent_temperature,weather_code,wind_speed_10m",
      daily: "weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max",
      # Yesterday, and two days from today, so that midnight may pass
      # between the question and the forecast, or while one is kept.
      past_days: 1,
      forecast_days: 3,
      timezone: "auto"
    ]
  end

  @doc "Forgets the forecasts kept. For tests."
  def forget do
    if :ets.whereis(@table) != :undefined, do: :ets.delete_all_objects(@table)
    :ok
  end

  defp configured?(said) do
    case place() do
      {:ok, %{name: name}} -> said != "" and Places.fold(name) == Places.fold(said)
      _ -> false
    end
  end

  # One for where the phone is is not kept.
  defp forecast(%{name: :here} = place), do: fetch(place)

  defp forecast(place) do
    key = {place.latitude, place.longitude}
    now = System.monotonic_time(:millisecond)

    case kept(key) do
      {at, forecast} when now - at < @keep_ms ->
        {:ok, forecast}

      _ ->
        with {:ok, forecast} <- fetch(place) do
          forget_old(now)
          keep(key, {now, forecast})
          {:ok, forecast}
        end
    end
  end

  defp kept(key) do
    with ref when ref != :undefined <- :ets.whereis(@table),
         [{^key, entry}] <- :ets.lookup(@table, key) do
      entry
    else
      _ -> nil
    end
  end

  defp forget_old(now) do
    if :ets.whereis(@table) != :undefined,
      do: :ets.select_delete(@table, [{{:_, {:"$1", :_}}, [{:<, :"$1", now - @keep_ms}], [true]}])
  end

  defp keep(key, entry) do
    if :ets.whereis(@table) != :undefined, do: :ets.insert(@table, {key, entry})
    :ok
  end

  @doc false
  # Makes the table forecasts are kept in. `Joseph.QuickAnswers.Limiter`
  # owns it, so that it lives as long as the server does.
  def table do
    :ets.new(@table, [:named_table, :public, :set])
    :ok
  end

  defp fetch(place) do
    config = QuickAnswers.config()

    request =
      [
        url: @service,
        params: query(place),
        receive_timeout: config[:weather_timeout]
      ]
      |> Keyword.merge(config[:req_options])

    case Fetch.json(request) do
      {:ok, 200, body} when is_map(body) -> read(body)
      {:ok, _status, _body} -> {:error, :service_failed}
      {:error, :timeout} -> {:error, :timeout}
      {:error, :down} -> {:error, :service_down}
    end
  end

  # The figures for `day`, found by its date at the place.
  defp figures(forecast, day, now) do
    date = now |> DateTime.add(forecast.offset) |> DateTime.to_date()

    case forecast.days[if(day == :today, do: date, else: Date.add(date, 1))] do
      nil -> {:error, :bad_answer}
      figures -> {:ok, figures}
    end
  end

  # The figures of a reply, each checked: a temperature between -90 and
  # 60, a wind between 0 and 400, a chance between 0 and 100, a known
  # weather code, a date for each day and an offset from UTC that some
  # place on Earth has. Anything else and there is no answer.
  defp read(%{"current" => current, "daily" => daily, "utc_offset_seconds" => offset})
       when is_map(current) and is_map(daily) and is_integer(offset) and abs(offset) <= 14 * 3600 do
    with {:ok, temperature} <- degrees(current["temperature_2m"]),
         {:ok, feels} <- degrees(current["apparent_temperature"]),
         {:ok, sky} <- code(current["weather_code"]),
         {:ok, wind} <- within(current["wind_speed_10m"], 0, 400),
         {:ok, days} <- days(daily) do
      {:ok,
       %{
         temperature: temperature,
         feels: feels,
         sky: sky,
         wind: wind,
         days: days,
         offset: offset
       }}
    end
  end

  defp read(_body), do: {:error, :bad_answer}

  # The days of a reply by their dates.
  defp days(%{
         "time" => [_, _, _, _] = dates,
         "weather_code" => [_, _, _, _] = codes,
         "temperature_2m_max" => [_, _, _, _] = highs,
         "temperature_2m_min" => [_, _, _, _] = lows,
         "precipitation_probability_max" => [_, _, _, _] = chances
       }) do
    [dates, codes, highs, lows, chances]
    |> Enum.zip()
    |> Enum.reduce_while({:ok, %{}}, fn {date, code, high, low, chance}, {:ok, days} ->
      with true <- is_binary(date),
           {:ok, date} <- Date.from_iso8601(date),
           {:ok, code} <- code(code),
           {:ok, high} <- degrees(high),
           {:ok, low} <- degrees(low),
           {:ok, chance} <- chance(chance) do
        {:cont, {:ok, Map.put(days, date, %{sky: code, high: high, low: low, chance: chance})}}
      else
        _ -> {:halt, {:error, :bad_answer}}
      end
    end)
  end

  defp days(_daily), do: {:error, :bad_answer}

  defp degrees(value), do: within(value, -90, 60)

  # The chance of rain is missing from some forecasts, which is no error.
  defp chance(nil), do: {:ok, nil}
  defp chance(value), do: within(value, 0, 100)

  defp within(value, low, high) when is_number(value) and value >= low and value <= high,
    do: {:ok, round(value)}

  defp within(_value, _low, _high), do: {:error, :bad_answer}

  defp code(code) when is_map_key(@skies, code), do: {:ok, code}
  defp code(_code), do: {:error, :bad_answer}

  defp sentence(:today, place, forecast, today) do
    feels =
      if abs(forecast.feels - forecast.temperature) >= 3,
        do: ", and feels like #{forecast.feels}",
        else: ""

    wind =
      if forecast.wind >= 30 or forecast.say_wind,
        do: " The wind is #{forecast.wind} kilometres an hour.",
        else: ""

    now = "#{@skies[forecast.sky]} and #{forecast.temperature} degrees"

    now =
      if place.name == :here,
        do: "It's #{now} where you are#{feels}.",
        else: "In #{place.name} it's #{now}#{feels}."

    "#{now}#{wind} Today has a high of #{today.high} and a low of #{today.low}#{rain(today.chance)}."
  end

  defp sentence(:tomorrow, place, _forecast, tomorrow) do
    where = if place.name == :here, do: "where you are", else: "in #{place.name}"

    "Tomorrow #{where}: #{@days[tomorrow.sky]}, with a high of #{tomorrow.high} and a low of #{tomorrow.low}#{rain(tomorrow.chance)}."
  end

  defp rain(nil), do: ""
  defp rain(chance), do: ", with #{article(chance)} #{chance} percent chance of rain"

  # "An" before eight, eleven, eighteen and eighty to eighty-nine.
  defp article(chance) when chance in [8, 11, 18] or chance in 80..89, do: "an"
  defp article(_chance), do: "a"
end
