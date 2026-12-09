defmodule Joseph.Schedules.Cron do
  @moduledoc """
  Cron expressions of five fields: minute, hour, day of the month, month
  and day of the week.

  A field is `*`, a number, a range (`1-5`), a step (`*/15`, `10-40/10`,
  `5/20`) or a list of those joined by commas. Months and days of the week
  may be named by their first three letters in English (`JAN`, `MON`), and
  Sunday is `0` or `7`.

  When both the day of the month and the day of the week are restricted,
  a day matches if either does, as in cron itself. When one of them begins
  with `*`, both have to match, which with a plain `*` means the other
  field decides.
  """

  @enforce_keys [:minutes, :hours, :days, :months, :weekdays]
  defstruct [:minutes, :hours, :days, :months, :weekdays, :any_hour?, :either_day?]

  @months ~w(JAN FEB MAR APR MAY JUN JUL AUG SEP OCT NOV DEC)
  @weekdays ~w(SUN MON TUE WED THU FRI SAT)

  @fields [
    {:minutes, "minute", 0..59, []},
    {:hours, "hour", 0..23, []},
    {:days, "day of the month", 1..31, []},
    {:months, "month", 1..12, Enum.with_index(@months, 1)},
    {:weekdays, "day of the week", 0..7, Enum.with_index(@weekdays)}
  ]

  @doc """
  Reads a cron expression. Returns `{:ok, cron}` or `{:error, problem}`,
  a sentence that says which field is wrong.
  """
  def parse(expression) when is_binary(expression) do
    case String.split(expression) do
      [_, hour, day, _, weekday] = texts ->
        @fields
        |> Enum.zip(texts)
        |> Enum.reduce_while({:ok, []}, fn {{key, name, range, names}, text}, {:ok, acc} ->
          case field(text, range, names) do
            {:ok, values} -> {:cont, {:ok, [{key, values} | acc]}}
            :error -> {:halt, {:error, "the #{name} #{inspect(text)} is not one cron has"}}
          end
        end)
        |> case do
          {:ok, fields} ->
            cron = struct!(__MODULE__, fields)

            {:ok,
             %{
               cron
               | weekdays: sunday(cron.weekdays),
                 any_hour?: star?(hour),
                 either_day?: not star?(day) and not star?(weekday)
             }}

          error ->
            error
        end

      _ ->
        {:error, "a cron expression has five fields, such as \"0 7 * * MON\""}
    end
  end

  def parse(_expression), do: {:error, "a cron expression is text of five fields"}

  @doc "Whether `date` is a day on which `cron` fires."
  def day?(%__MODULE__{} = cron, %Date{} = date) do
    day = date.day in cron.days
    weekday = rem(Date.day_of_week(date), 7) in cron.weekdays

    date.month in cron.months and
      if(cron.either_day?, do: day or weekday, else: day and weekday)
  end

  @doc "The times of day at which `cron` fires on a day it fires on, in order."
  def times(%__MODULE__{} = cron) do
    for hour <- cron.hours, minute <- cron.minutes, do: Time.new!(hour, minute, 0)
  end

  defp star?(text), do: String.starts_with?(text, "*")

  # 7 is Sunday too.
  defp sunday(weekdays) do
    weekdays |> Enum.map(&rem(&1, 7)) |> Enum.uniq() |> Enum.sort()
  end

  defp field(text, range, names) do
    text
    |> String.split(",")
    |> Enum.reduce_while({:ok, []}, fn part, {:ok, acc} ->
      case part(part, range, names) do
        {:ok, values} -> {:cont, {:ok, values ++ acc}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, values |> Enum.uniq() |> Enum.sort()}
      :error -> :error
    end
  end

  defp part(part, first..last//_ = range, names) do
    {span, step} =
      case String.split(part, "/") do
        [span] -> {span, "1"}
        [span, step] -> {span, step}
        _ -> {nil, nil}
      end

    with true <- is_binary(span),
         {:ok, step} when step > 0 <- number(step, []),
         {:ok, from, to} <- span(span, range, names, String.contains?(part, "/")),
         true <- from >= first and to <= last and from <= to do
      {:ok, Enum.to_list(from..to//step)}
    else
      _ -> :error
    end
  end

  defp span("*", first..last//_, _names, _step?), do: {:ok, first, last}

  defp span(span, _first..last//_, names, step?) do
    case String.split(span, "-") do
      # `5/20` runs from 5 to the end of the field.
      [one] ->
        with {:ok, value} <- number(one, names),
             do: {:ok, value, if(step?, do: last, else: value)}

      [from, to] ->
        with {:ok, from} <- number(from, names),
             {:ok, to} <- number(to, names),
             do: {:ok, from, to}

      _ ->
        :error
    end
  end

  defp number(text, names) do
    case List.keyfind(names, String.upcase(text), 0) do
      {_name, value} ->
        {:ok, value}

      nil ->
        case Integer.parse(text) do
          {value, ""} when value >= 0 -> {:ok, value}
          _ -> :error
        end
    end
  end
end
