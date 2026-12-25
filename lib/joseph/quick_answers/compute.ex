defmodule Joseph.QuickAnswers.Compute do
  @moduledoc """
  The quick lane's answers that are worked out in code, with no model:
  sums, unit conversions, the time and the date.

  `answer/3` takes a request made plain (`Joseph.QuickAnswers.Phrase`),
  the instant it was asked and the user's time zone, and answers only a
  request it recognises from its first word to its last. "What is 2 plus
  2" is a sum. "What is 2 plus 2 and what did Anna write" is nothing
  here, and goes on to the word list. So an answer is a function of the
  request and the clock, and nothing a request says can make it anything
  else.

  Temperatures are in Celsius unless asked otherwise, measures are spelt
  the British way, the clock is the 24-hour one and a cup or a spoon is
  the American one, which the answer says.
  """

  alias Joseph.Schedules.Zone

  @doc """
  `{:ok, kind, sentence}` for a request this module answers (`kind` is
  `:sum`, `:conversion`, `:time` or `:date`), or `:none`.
  """
  def answer(plain, %DateTime{} = now, zone) when is_binary(plain) and is_binary(zone) do
    local = DateTime.shift_zone!(now, zone, Zone.database())
    numbered = numbers(plain)

    with :none <- time(plain, now, local),
         :none <- date(plain, numbered, local),
         :none <- conversion(numbered),
         :none <- percentage(numbered),
         :none <- sum(numbered) do
      :none
    end
  rescue
    # A sum too large to work out, or a date that does not exist.
    ArithmeticError -> :none
    ArgumentError -> :none
  end

  ## The time

  @time ~r/^(?:what time is it|what is the time|what is the current time|what time is it now|the time|time|current time|do you have the time)(?: now| currently)?$/
  @time_in ~r/^(?:what time is it|what is the time|what is the current time|time|the time|current time)(?: now| right now)? in (?:the )?(.+?)(?: now| right now)?$/

  @places %{
    "uk" => "Europe/London",
    "britain" => "Europe/London",
    "england" => "Europe/London",
    "scotland" => "Europe/London",
    "wales" => "Europe/London",
    "ireland" => "Europe/Dublin",
    "france" => "Europe/Paris",
    "germany" => "Europe/Berlin",
    "spain" => "Europe/Madrid",
    "italy" => "Europe/Rome",
    "netherlands" => "Europe/Amsterdam",
    "holland" => "Europe/Amsterdam",
    "belgium" => "Europe/Brussels",
    "austria" => "Europe/Vienna",
    "switzerland" => "Europe/Zurich",
    "sweden" => "Europe/Stockholm",
    "norway" => "Europe/Oslo",
    "denmark" => "Europe/Copenhagen",
    "finland" => "Europe/Helsinki",
    "poland" => "Europe/Warsaw",
    "greece" => "Europe/Athens",
    "turkey" => "Europe/Istanbul",
    "japan" => "Asia/Tokyo",
    "india" => "Asia/Kolkata",
    "china" => "Asia/Shanghai",
    "beijing" => "Asia/Shanghai",
    "korea" => "Asia/Seoul",
    "south korea" => "Asia/Seoul",
    "new zealand" => "Pacific/Auckland",
    "california" => "America/Los_Angeles",
    "san francisco" => "America/Los_Angeles",
    "seattle" => "America/Los_Angeles",
    "new york city" => "America/New_York",
    "nyc" => "America/New_York",
    "washington" => "America/New_York",
    "boston" => "America/New_York",
    "miami" => "America/New_York",
    "texas" => "America/Chicago",
    "dallas" => "America/Chicago",
    "houston" => "America/Chicago",
    "utc" => "Etc/UTC",
    "gmt" => "Etc/UTC"
  }

  defp time(plain, now, local) do
    cond do
      Regex.match?(@time, plain) ->
        {:ok, :time, "It's #{clock(local)}."}

      match = Regex.run(@time_in, plain) ->
        place = Enum.at(match, 1)

        case zone_of(place) do
          nil ->
            :none

          zone ->
            {:ok, :time,
             "In #{title(place)} it's #{clock(DateTime.shift_zone!(now, zone, Zone.database()))}."}
        end

      true ->
        :none
    end
  end

  # The parts of the world whose zones are named after cities and islands.
  # Others are names such as Etc/GMT+1, US/Eastern and Brazil/West.
  @regions ~w(Africa America Asia Atlantic Australia Europe Indian Pacific)

  # Zones in those that nobody would mean by the word: Christmas and
  # Easter are islands, and the rest are compass points and other words.
  @no_place ~w(christmas easter north south west act lhi wake midway center)

  # A place's zone: one of the few names above, or the city an IANA zone
  # is named after (Europe/Paris, America/New_York).
  defp zone_of(place) do
    cond do
      zone = @places[place] ->
        if Zone.valid?(zone), do: zone

      place in @no_place ->
        nil

      true ->
        wanted = String.replace(place, " ", "_")

        Enum.find(Zone.names(), fn name ->
          [region | rest] = String.split(name, "/")

          region in @regions and rest != [] and
            rest |> List.last() |> String.downcase() == wanted
        end)
    end
  end

  defp clock(%DateTime{hour: hour, minute: minute}),
    do: "#{hour}:#{String.pad_leading("#{minute}", 2, "0")}"

  defp title(place) when place in ["uk", "utc", "gmt", "nyc"], do: String.upcase(place)
  defp title(place), do: place |> String.split() |> Enum.map_join(" ", &String.capitalize/1)

  ## The date

  @weekdays ~w(Monday Tuesday Wednesday Thursday Friday Saturday Sunday)
  @months ~w(January February March April May June July August September October November December)

  @today ~r/^(?:what is the date|what is the date today|what is todays date|what is today's date|what date is it|what date is it today|what day is it|what day is it today|what day of the week is it|what day of the week is it today|what is today|todays date|today's date|the date|what is the day today)$/
  @tomorrow ~r/^(?:what is the date tomorrow|what is tomorrows date|what is tomorrow's date|what day is it tomorrow|what day is tomorrow|what date is tomorrow|what is tomorrow)$/
  @year ~r/^what year is it$/
  @month ~r/^what month is it$/
  @week ~r/^(?:what week is it|what week number is it|what is the week number|which week is it)$/
  @until ~r/^how (?:many days|long)(?: is it| are there| are left| left)? (?:until|till|to|before) (.+)$/
  @weekday_of ~r/^what day(?: of the week)? (?:is|was) (.+?)(?: this year| on)?$/

  @named %{
    "christmas" => {12, 25},
    "christmas day" => {12, 25},
    "christmas eve" => {12, 24},
    "boxing day" => {12, 26},
    "new year" => {1, 1},
    "new years" => {1, 1},
    "new year's" => {1, 1},
    "the new year" => {1, 1},
    "new years day" => {1, 1},
    "new year's day" => {1, 1},
    "new years eve" => {12, 31},
    "new year's eve" => {12, 31},
    "halloween" => {10, 31},
    "valentines day" => {2, 14},
    "valentine's day" => {2, 14}
  }

  defp date(plain, numbered, local) do
    today = DateTime.to_date(local)

    cond do
      Regex.match?(@today, plain) ->
        {:ok, :date, "It's #{long(today)}."}

      Regex.match?(@tomorrow, plain) ->
        {:ok, :date, "Tomorrow is #{long(Date.add(today, 1))}."}

      Regex.match?(@year, plain) ->
        {:ok, :date, "It's #{today.year}."}

      Regex.match?(@month, plain) ->
        {:ok, :date, "It's #{Enum.at(@months, today.month - 1)}."}

      Regex.match?(@week, plain) ->
        {_year, week} = :calendar.iso_week_number(Date.to_erl(today))
        {:ok, :date, "It's week #{week}."}

      match = Regex.run(@until, numbered) ->
        with {name, {month, day}} <- day_of(Enum.at(match, 1)) do
          on = next(today, month, day)

          case Date.diff(on, today) do
            0 -> {:ok, :date, "#{name} is today."}
            1 -> {:ok, :date, "#{name} is tomorrow, #{long(on)}."}
            days -> {:ok, :date, "#{name} is in #{days} days, on #{long(on)}."}
          end
        end

      match = Regex.run(@weekday_of, numbered) ->
        with {_name, {month, day}} <- day_of(Enum.at(match, 1)) do
          on = Date.new!(today.year, month, day)
          verb = if Date.compare(on, today) == :lt, do: "was", else: "is"

          {:ok, :date,
           "#{on.day} #{Enum.at(@months, month - 1)} #{on.year} #{verb} a #{weekday(on)}."}
        end

      true ->
        :none
    end
  end

  @day ~r/^(?:the )?(\d{1,2})(?:st|nd|rd|th)?(?: of)? ([a-z]+)$/
  @day_after ~r/^([a-z]+) (?:the )?(\d{1,2})(?:st|nd|rd|th)?$/

  # The day a phrase names, as {what to call it, {month, day}}.
  defp day_of(phrase) do
    cond do
      named = @named[phrase] ->
        {phrase |> String.replace("the ", "") |> sentence_case(), named}

      match = Regex.run(@day, phrase) ->
        [_, day, month] = match
        dated(String.to_integer(day), month)

      match = Regex.run(@day_after, phrase) ->
        [_, month, day] = match
        dated(String.to_integer(day), month)

      true ->
        :none
    end
  end

  defp dated(day, month) do
    case Enum.find_index(@months, &(String.downcase(&1) == month)) do
      nil ->
        :none

      index ->
        # 2024 is a leap year, so 29 February counts as a day.
        if Calendar.ISO.valid_date?(2024, index + 1, day),
          do: {"#{day} #{Enum.at(@months, index)}", {index + 1, day}},
          else: :none
    end
  end

  # The next time the day comes, today included.
  defp next(today, month, day) do
    Enum.find_value(0..8, fn ahead ->
      with {:ok, on} <- Date.new(today.year + ahead, month, day),
           true <- Date.compare(on, today) != :lt do
        on
      else
        _ -> nil
      end
    end)
  end

  defp long(%Date{} = date),
    do: "#{weekday(date)} #{date.day} #{Enum.at(@months, date.month - 1)} #{date.year}"

  defp weekday(date), do: Enum.at(@weekdays, Date.day_of_week(date) - 1)

  defp sentence_case(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest

  ## Conversions

  # Each unit: the measure it is of, how many of the measure's base unit
  # one of it is, and its name for one and for many.
  @units [
    {~w(millimetre millimetres millimeter millimeters mm), :length, 0.001, "millimetre",
     "millimetres"},
    {~w(centimetre centimetres centimeter centimeters cm), :length, 0.01, "centimetre",
     "centimetres"},
    {~w(metre metres meter meters m), :length, 1.0, "metre", "metres"},
    {~w(kilometre kilometres kilometer kilometers km k), :length, 1000.0, "kilometre",
     "kilometres"},
    {~w(inch inches in), :length, 0.0254, "inch", "inches"},
    {~w(foot feet ft), :length, 0.3048, "foot", "feet"},
    {~w(yard yards yd), :length, 0.9144, "yard", "yards"},
    {~w(mile miles mi), :length, 1609.344, "mile", "miles"},
    {["nautical mile", "nautical miles"], :length, 1852.0, "nautical mile", "nautical miles"},
    {~w(milligram milligrams mg), :mass, 0.001, "milligram", "milligrams"},
    {~w(gram grams g gramme grammes), :mass, 1.0, "gram", "grams"},
    {~w(kilogram kilograms kg kilo kilos), :mass, 1000.0, "kilogram", "kilograms"},
    {~w(tonne tonnes), :mass, 1_000_000.0, "tonne", "tonnes"},
    {~w(ounce ounces oz), :mass, 28.349523125, "ounce", "ounces"},
    {~w(pound pounds lb lbs), :mass, 453.59237, "pound", "pounds"},
    {~w(stone stones st), :mass, 6350.29318, "stone", "stone"},
    {~w(millilitre millilitres milliliter milliliters ml), :volume, 1.0, "millilitre",
     "millilitres"},
    {~w(litre litres liter liters l), :volume, 1000.0, "litre", "litres"},
    {~w(teaspoon teaspoons tsp), :volume, 4.92892159375, "US teaspoon", "US teaspoons"},
    {~w(tablespoon tablespoons tbsp), :volume, 14.78676478125, "US tablespoon", "US tablespoons"},
    {~w(cup cups), :volume, 236.5882365, "US cup", "US cups"},
    {["fluid ounce", "fluid ounces", "fl oz"], :volume, 29.5735295625, "US fluid ounce",
     "US fluid ounces"},
    {~w(second seconds sec secs s), :time, 1.0, "second", "seconds"},
    {~w(minute minutes min mins), :time, 60.0, "minute", "minutes"},
    {~w(hour hours hr hrs h), :time, 3600.0, "hour", "hours"},
    {~w(day days), :time, 86_400.0, "day", "days"},
    {~w(week weeks), :time, 604_800.0, "week", "weeks"},
    {[
       "metres per second",
       "meters per second",
       "metre per second",
       "metres a second",
       "meters a second"
     ], :speed, 1.0, "metre per second", "metres per second"},
    {[
       "kilometres per hour",
       "kilometers per hour",
       "kilometre per hour",
       "kilometer per hour",
       "kilometres an hour",
       "kilometers an hour",
       "kph",
       "kmh"
     ], :speed, 1 / 3.6, "kilometre per hour", "kilometres per hour"},
    {["miles per hour", "mile per hour", "miles an hour", "mph"], :speed, 0.44704,
     "mile per hour", "miles per hour"},
    {~w(knot knots), :speed, 1852 / 3600, "knot", "knots"},
    {[
       "celsius",
       "degrees celsius",
       "degree celsius",
       "centigrade",
       "degrees centigrade",
       "degrees c",
       "c"
     ], :temperature, :celsius, "degree Celsius", "degrees Celsius"},
    {["fahrenheit", "degrees fahrenheit", "degree fahrenheit", "degrees f", "f"], :temperature,
     :fahrenheit, "degree Fahrenheit", "degrees Fahrenheit"},
    {["kelvin", "kelvins", "degrees kelvin"], :temperature, :kelvin, "kelvin", "kelvin"}
  ]

  @unit Map.new(
          for {names, measure, size, one, many} <- @units, name <- names do
            {name, %{measure: measure, size: size, one: one, many: many}}
          end
        )

  @number "(-?\\d+(?:\\.\\d+)?|a|an)"
  @conversions [
    {Regex.compile!(
       "^(?:what is |what are |how much is |how many is |how far is |how long is |how heavy is |how hot is |how cold is |convert )?#{@number} (.+?) (?:in|to|into|as) (.+)$"
     ), [:amount, :from, :to]},
    {Regex.compile!("^how many (.+?) (?:are |is )?(?:there )?(?:in|to|make) #{@number} (.+)$"),
     [:to, :amount, :from]},
    {Regex.compile!("^how many (.+?) (?:is|are) #{@number} (.+)$"), [:to, :amount, :from]}
  ]

  defp conversion(numbered) do
    Enum.find_value(@conversions, :none, fn {pattern, order} ->
      with [_ | parts] <- Regex.run(pattern, numbered),
           %{amount: amount, from: from, to: to} = Map.new(Enum.zip(order, parts)),
           %{} = from <- @unit[from],
           %{} = to <- @unit[to],
           true <- from.measure == to.measure do
        amount = if amount in ["a", "an"], do: 1.0, else: to_number(amount)
        result = convert(amount, from, to)

        {:ok, :conversion,
         "#{say(amount)} #{named(from, amount)} is #{say(result)} #{named(to, result)}."}
      else
        _ -> nil
      end
    end)
  end

  defp convert(amount, %{measure: :temperature, size: from}, %{size: to}) do
    celsius =
      case from do
        :celsius -> amount
        :fahrenheit -> (amount - 32) / 1.8
        :kelvin -> amount - 273.15
      end

    case to do
      :celsius -> celsius
      :fahrenheit -> celsius * 1.8 + 32
      :kelvin -> celsius + 273.15
    end
  end

  defp convert(amount, from, to), do: amount * from.size / to.size

  defp named(unit, amount), do: if(amount == 1, do: unit.one, else: unit.many)

  ## Sums

  @percentage_of ~r/^(?:what percentage|what percent) of (-?\d+(?:\.\d+)?) is (-?\d+(?:\.\d+)?)$/
  @percentage_is ~r/^(-?\d+(?:\.\d+)?) is (?:what percentage|what percent) of (-?\d+(?:\.\d+)?)$/

  defp percentage(numbered) do
    case Regex.run(@percentage_of, numbered) || swap(Regex.run(@percentage_is, numbered)) do
      [_, whole, part] ->
        {whole, part} = {to_number(whole), to_number(part)}

        if whole == 0,
          do: :none,
          else: {:ok, :sum, "#{say(part)} is #{say(part / whole * 100)}% of #{say(whole)}."}

      nil ->
        :none
    end
  end

  defp swap([all, part, whole]), do: [all, whole, part]
  defp swap(nil), do: nil

  @sum_opening ~r/^(?:what is|what does|what are|how much is|calculate|compute|work out|what do you get for) /
  @sum_closing ~r/ (?:equal|equals|make|makes|come to|comes to|is)$/

  # The words of a sum, as what they mean. Longer phrases come first. A
  # `:part` is of what follows it: "20 divided by half of 10" is 4.
  @operators [
    {"the square root of", [:sqrt]},
    {"square root of", [:sqrt]},
    {"to the power of", [:power]},
    {"multiplied by", [:times]},
    {"divided by", [:over]},
    {"percent of", [:percent_of]},
    {"a quarter of", [{:part, 0.25, "a quarter of"}]},
    {"a third of", [{:part, 1 / 3, "a third of"}]},
    {"half of", [{:part, 0.5, "half of"}]},
    {"squared", [:power, 2.0]},
    {"cubed", [:power, 3.0]},
    {"double", [{:part, 2.0, "double"}]},
    {"twice", [{:part, 2.0, "twice"}]},
    {"times", [:times]},
    {"over", [:over]},
    {"plus", [:plus]},
    {"add", [:plus]},
    {"minus", [:minus]},
    {"take away", [:minus]}
  ]

  defp sum(numbered) do
    body =
      numbered
      |> String.replace(@sum_opening, "")
      |> String.replace(@sum_closing, "")

    with {:ok, tokens} <- tokens(body),
         true <- Enum.any?(tokens, &(not is_float(&1))),
         {:ok, value} <- evaluate(tokens),
         spoken when is_binary(spoken) <- say(value) do
      {:ok, :sum, "#{echo(tokens)} is #{spoken}."}
    else
      :divided_by_zero -> {:ok, :sum, "Nothing can be divided by zero."}
      _ -> :none
    end
  end

  defp tokens(""), do: :none
  defp tokens(body), do: tokens(body, [])

  defp tokens("", done), do: {:ok, Enum.reverse(done)}

  defp tokens(rest, done) do
    rest = String.trim_leading(rest)

    operator =
      Enum.find(@operators, fn {words, _} ->
        rest == words or String.starts_with?(rest, words <> " ")
      end)

    cond do
      rest == "" ->
        {:ok, Enum.reverse(done)}

      operator ->
        {words, means} = operator
        tokens(String.replace_prefix(rest, words, ""), Enum.reverse(means) ++ done)

      match = Regex.run(~r/^-?\d+(?:\.\d+)?(?= |$)/, rest) ->
        [number] = match
        tokens(String.replace_prefix(rest, number, ""), [to_number(number) | done])

      true ->
        :none
    end
  end

  # Powers and roots bind closest, then "half of" and "percent of" with
  # what they are of, then times and over, then plus and minus, the last
  # two pairs from left to right.
  defp evaluate(tokens) do
    case additive(tokens) do
      {:ok, value, []} -> {:ok, value}
      :divided_by_zero -> :divided_by_zero
      _ -> :none
    end
  end

  defp additive(tokens) do
    with {:ok, left, rest} <- multiplicative(tokens), do: additive(left, rest)
  end

  defp additive(left, [operator | rest]) when operator in [:plus, :minus] do
    with {:ok, right, rest} <- multiplicative(rest) do
      additive(if(operator == :plus, do: left + right, else: left - right), rest)
    end
  end

  defp additive(left, rest), do: {:ok, left, rest}

  defp multiplicative(tokens) do
    with {:ok, left, rest} <- share(tokens), do: multiplicative(left, rest)
  end

  defp multiplicative(left, [operator | rest]) when operator in [:times, :over] do
    with {:ok, right, rest} <- share(rest) do
      case operator do
        :times -> multiplicative(left * right, rest)
        :over when right == 0 -> :divided_by_zero
        :over -> multiplicative(left / right, rest)
      end
    end
  end

  defp multiplicative(left, rest), do: {:ok, left, rest}

  defp share([{:part, part, _words} | rest]) do
    with {:ok, value, rest} <- share(rest), do: {:ok, part * value, rest}
  end

  defp share(tokens) do
    with {:ok, value, [:percent_of | rest]} <- power(tokens),
         {:ok, whole, rest} <- share(rest) do
      {:ok, value / 100 * whole, rest}
    end
  end

  # A minus in front is taken after the power, as it is written: -2² is -4.
  defp power([:minus, number, :power | rest]) when is_float(number) do
    with {:ok, value, rest} <- power([number, :power | rest]), do: {:ok, -value, rest}
  end

  defp power(tokens) do
    with {:ok, base, rest} <- single(tokens) do
      case rest do
        [:power | rest] ->
          with {:ok, exponent, rest} <- single(rest),
               true <- abs(exponent) <= 200 and abs(base) <= 1.0e12 do
            {:ok, :math.pow(base, exponent), rest}
          else
            _ -> :none
          end

        rest ->
          {:ok, base, rest}
      end
    end
  end

  defp single([:sqrt | rest]) do
    with {:ok, value, rest} <- single(rest),
         true <- value >= 0 do
      {:ok, :math.sqrt(value), rest}
    else
      _ -> :none
    end
  end

  defp single([:minus, number | rest]) when is_float(number), do: {:ok, -number, rest}
  defp single([number | rest]) when is_float(number), do: {:ok, number, rest}
  defp single(_tokens), do: :none

  defp echo(tokens) do
    tokens
    |> Enum.map(fn
      number when is_float(number) -> say(number) || "that"
      :plus -> "plus"
      :minus -> "minus"
      :times -> "times"
      :over -> "divided by"
      :power -> "to the power of"
      :percent_of -> "percent of"
      :sqrt -> "the square root of"
      {:part, _part, words} -> words
    end)
    |> Enum.join(" ")
    |> String.replace(~r/(\d) percent of /, "\\1% of ")
    |> sentence_case()
  end

  ## Numbers

  @ones ~w(zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen
           sixteen seventeen eighteen nineteen)
  @tens ~w(twenty thirty forty fifty sixty seventy eighty ninety)
  @scales %{"thousand" => 1_000, "million" => 1_000_000, "billion" => 1_000_000_000}

  @doc """
  The request with its numbers in figures: "twenty five" is "25" and
  "two hundred and six point five" is "206.5". Other words are left as
  they are, so this is only for the parsers here. So are number words
  that are not one number, such as a year said in two halves ("nineteen
  eighty four") or digits said one by one: no parser takes them.
  """
  def numbers(plain) do
    plain |> String.split() |> figures([]) |> Enum.join(" ")
  end

  defp figures([], done), do: Enum.reverse(done)

  defp figures([word | rest] = words, done) do
    if number_word?(word) do
      {said, rest} = run(words, [])

      with value when is_integer(value) <- cardinal(said),
           {:ok, number, rest} <- decimals("#{value}", rest) do
        figures(rest, [number | done])
      else
        _ -> figures(rest, Enum.reverse(said) ++ done)
      end
    else
      figures(rest, [word | done])
    end
  end

  defp number_word?(word), do: small(word) != nil or magnitude?(word)

  defp magnitude?(word), do: word == "hundred" or is_map_key(@scales, word)

  # The number words at the front of the list. An "and" belongs to them
  # where one is said inside a number: "two hundred and six".
  defp run(["and", next | rest], [last | _] = said) do
    if magnitude?(last) and small(next),
      do: run([next | rest], said),
      else: {Enum.reverse(said), ["and", next | rest]}
  end

  defp run([word | rest] = words, said) do
    if number_word?(word), do: run(rest, [word | said]), else: {Enum.reverse(said), words}
  end

  defp run([], said), do: {Enum.reverse(said), []}

  # The whole number that the words are, or `nil` when they are not one.
  defp cardinal(["zero"]), do: 0
  defp cardinal(words), do: cardinal(words, 0, nil)

  # Each scale said is smaller than the one before: thousands, then what
  # is left over.
  defp cardinal([], total, _above), do: total

  defp cardinal(words, total, above) do
    {part, rest} = below_thousand(words)

    case rest do
      [] when part != nil ->
        total + part

      [word | rest] when is_map_key(@scales, word) ->
        scale = @scales[word]

        if (part != nil or total == 0) and (above == nil or scale < above),
          do: cardinal(rest, total + (part || 1) * scale, scale)

      _ ->
        nil
    end
  end

  # "Two hundred six", "forty two", or `nil` when no such number comes first.
  defp below_thousand(words) do
    case below_hundred(words) do
      {hundreds, ["hundred" | rest]} ->
        {units, rest} = below_hundred(rest)
        {(hundreds || 1) * 100 + (units || 0), rest}

      number ->
        number
    end
  end

  defp below_hundred([word | rest] = words) do
    case small(word) do
      number when number in 1..19 ->
        {number, rest}

      number when is_integer(number) and number >= 20 ->
        case Enum.map(Enum.take(rest, 1), &small/1) do
          [unit] when unit in 1..9 -> {number + unit, tl(rest)}
          _ -> {number, rest}
        end

      _ ->
        {nil, words}
    end
  end

  defp below_hundred([]), do: {nil, []}

  # "Point five six" after a whole number.
  defp decimals(whole, ["point" | digits] = words) do
    {decimals, rest} =
      Enum.split_while(digits, &(&1 in Enum.take(@ones, 10) or Regex.match?(~r/^\d$/, &1)))

    cond do
      decimals == [] -> {:ok, whole, words}
      rest != [] and number_word?(hd(rest)) -> :none
      true -> {:ok, "#{whole}.#{Enum.map_join(decimals, &"#{small(&1) || &1}")}", rest}
    end
  end

  defp decimals(whole, rest), do: {:ok, whole, rest}

  defp small(word) do
    cond do
      index = Enum.find_index(@ones, &(&1 == word)) -> index
      index = Enum.find_index(@tens, &(&1 == word)) -> (index + 2) * 10
      true -> nil
    end
  end

  defp to_number(text) do
    {value, ""} = Float.parse(text)
    value
  end

  # A number as it is said: whole when it is whole, and otherwise to as
  # many places as its size leaves worth saying. `nil` for one too large
  # or too small to say.
  defp say(value) when is_float(value) do
    size = abs(value)
    nearest = Float.round(value)

    cond do
      size >= 1.0e15 -> nil
      abs(value - nearest) <= 1.0e-9 * max(1.0, size) -> grouped(trunc(nearest))
      size < 1.0e-6 -> nil
      size >= 1000 -> decimal(value, 1)
      size >= 100 -> decimal(value, 2)
      size >= 1 -> decimal(value, 3)
      true -> decimal(value, 3 - floor(:math.log10(size)))
    end
  end

  defp decimal(value, places) do
    text = :erlang.float_to_binary(value, [{:decimals, places}, :compact])
    [whole, rest] = String.split(text, ".")
    sign = if String.starts_with?(whole, "-"), do: "-", else: ""
    grouped = whole |> String.trim_leading("-") |> String.to_integer() |> grouped()
    if rest == "0", do: sign <> grouped, else: "#{sign}#{grouped}.#{rest}"
  end

  # Thousands are set apart from 10,000 up, so that a year reads as one.
  defp grouped(integer) when abs(integer) < 10_000, do: "#{integer}"

  defp grouped(integer) do
    sign = if integer < 0, do: "-", else: ""

    digits =
      "#{abs(integer)}"
      |> String.reverse()
      |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
      |> String.reverse()

    sign <> digits
  end
end
