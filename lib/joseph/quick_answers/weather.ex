defmodule Joseph.QuickAnswers.Weather do
  @moduledoc """
  The quick lane's weather: today's and tomorrow's, for the one place the
  settings name, from Open-Meteo.

  The request that goes out holds the place's coordinates, rounded to two
  decimal places (about a kilometre), and the names of the figures
  wanted. It holds nothing else: no key, no account, nothing of the
  request's words, nothing that says who asks. The reply is never shown
  to a model. Its figures are checked to be numbers in a sane range and
  the sentence is put together here, so nothing a weather service sends
  can put words in the answer.

  A question about the weather anywhere else is not answered here, and
  the word list sends it to the unlock flow. Forecasts are kept for
  fifteen minutes, so pressing the button again asks nobody.
  """

  alias Joseph.QuickAnswers

  @service "https://api.open-meteo.com/v1/forecast"
  @table __MODULE__
  @keep_ms 15 * 60 * 1000

  @now "(?: right)?(?: now| today| outside| out| currently| at the moment| like)*"

  @current [
    ~r/^(?:what is|how is) the (?:weather|temperature)(?: like)?#{@now}$/,
    ~r/^(?:what is|how is) (?:the )?(?:weather|temperature)(?: like)? (?:outside|today|now)$/,
    ~r/^(?:what is|how is) it like outside#{@now}$/,
    ~r/^(?:what is|what does) the (?:weather )?forecast(?: say| look like)?(?: for today| today)?$/,
    ~r/^(?:the )?(?:weather|forecast|temperature)(?: today| now| outside)?$/,
    ~r/^how (?:cold|hot|warm) is it#{@now}$/,
    ~r/^is it (?:cold|hot|warm|raining|snowing|windy|sunny)#{@now}$/,
    ~r/^(?:will|is) it(?: going to)? (?:rain|snow)(?: today| later| this afternoon| this evening| tonight)?$/,
    ~r/^do i need (?:an umbrella|a coat|a jacket)(?: today| now)?$/
  ]

  @tomorrow [
    ~r/^(?:what is|how is) the (?:weather|temperature)(?: like| going to be| going to be like)? tomorrow$/,
    ~r/^(?:what is|what does) the (?:weather )?forecast(?: say| look like)? (?:for )?tomorrow$/,
    ~r/^(?:what is|what does) tomorrow's (?:weather )?forecast(?: say| look like)?$/,
    ~r/^(?:what will|how will) the weather be(?: like)? tomorrow$/,
    ~r/^(?:the )?(?:weather|forecast) (?:for )?tomorrow$/,
    ~r/^tomorrow's (?:weather|forecast)$/,
    ~r/^(?:will|is) it(?: going to)?(?: be)? (?:rain|snow|cold|hot|warm|raining|snowing) tomorrow$/,
    ~r/^do i need (?:an umbrella|a coat|a jacket) tomorrow$/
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

  @doc """
  Which day a plain request (`Joseph.QuickAnswers.Phrase`) asks the
  weather of, `:today` or `:tomorrow`, or `:none` when it is not a
  question about the weather that this module answers. A request that
  names the configured place ("… in Leeds") counts. One that names any
  other place does not.
  """
  def asks(plain) when is_binary(plain) do
    plain = without_place(plain)

    cond do
      Enum.any?(@tomorrow, &Regex.match?(&1, plain)) -> :tomorrow
      Enum.any?(@current, &Regex.match?(&1, plain)) -> :today
      true -> :none
    end
  end

  @doc """
  The weather for `day` at the configured place, as a sentence:
  `{:ok, sentence}`, or `{:error, reason}` (`:no_place`, `:timeout`,
  `:service_down`, `:service_failed` or `:bad_answer`). `now` is the
  instant it is asked at, and the day is counted from the date at the
  place then, whenever the forecast was fetched.
  """
  def answer(day, now \\ DateTime.utc_now()) when day in [:today, :tomorrow] do
    with {:ok, place} <- place(),
         {:ok, forecast} <- forecast(place),
         {:ok, figures} <- figures(forecast, day, now) do
      sentence(day, place, forecast, figures)
    end
  end

  @doc "The configured place, `{:ok, %{name:, latitude:, longitude:}}`, or `{:error, :no_place}`."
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
      # Three, so that a forecast kept over midnight still has a tomorrow.
      forecast_days: 3,
      timezone: "auto"
    ]
  end

  @doc "Forgets the forecasts kept. For tests."
  def forget do
    if :ets.whereis(@table) != :undefined, do: :ets.delete_all_objects(@table)
    :ok
  end

  defp without_place(plain) do
    case place() do
      {:ok, %{name: name}} ->
        said =
          name |> String.downcase() |> String.replace(~r/[^\p{L}\p{N}]+/u, " ") |> String.trim()

        if said == "",
          do: plain,
          else: String.replace(plain, ~r/ (?:in|for|at) #{Regex.escape(said)}(?= |$)/u, "")

      _ ->
        plain
    end
  end

  defp forecast(place) do
    key = {place.latitude, place.longitude}
    now = System.monotonic_time(:millisecond)

    case kept(key) do
      {at, forecast} when now - at < @keep_ms ->
        {:ok, forecast}

      _ ->
        with {:ok, forecast} <- fetch(place) do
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
        retry: false,
        redirect: false,
        receive_timeout: config[:weather_timeout]
      ]
      |> Keyword.merge(config[:req_options])

    case Req.get(request) do
      {:ok, %Req.Response{status: 200, body: body}} when is_map(body) -> read(body)
      {:ok, %Req.Response{}} -> {:error, :service_failed}
      {:error, %{reason: :timeout}} -> {:error, :timeout}
      {:error, _exception} -> {:error, :service_down}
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
         "time" => [_, _, _] = dates,
         "weather_code" => [_, _, _] = codes,
         "temperature_2m_max" => [_, _, _] = highs,
         "temperature_2m_min" => [_, _, _] = lows,
         "precipitation_probability_max" => [_, _, _] = chances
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
      if forecast.wind >= 30, do: " The wind is #{forecast.wind} kilometres an hour.", else: ""

    {:ok,
     "In #{place.name} it's #{@skies[forecast.sky]} and #{forecast.temperature} degrees#{feels}.#{wind} " <>
       "Today has a high of #{today.high} and a low of #{today.low}#{rain(today.chance)}."}
  end

  defp sentence(:tomorrow, place, _forecast, tomorrow) do
    {:ok,
     "Tomorrow in #{place.name}: #{@days[tomorrow.sky]}, with a high of #{tomorrow.high} and a low of #{tomorrow.low}#{rain(tomorrow.chance)}."}
  end

  defp rain(nil), do: ""
  defp rain(chance), do: ", with a #{chance} percent chance of rain"
end
