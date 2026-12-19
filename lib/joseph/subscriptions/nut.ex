defmodule Joseph.Subscriptions.NUT do
  @moduledoc """
  Reads the events of a UPS that NUT's `upsmon` watches, as the host's
  notify command publishes them (`format: nut` in a subscription), and
  turns each into a notification.

  A message is the event, in lower case, then the UPS's status, charge
  and runtime as `upsc` gives them, any of which may be empty:

      onbatt status=OB DISCHRG charge=100 runtime=13800

  becomes "UPS on battery", "About 3 h 50 min left, battery at 100%."

  Each notification has a `group` and a `state`, so that a repeat of the
  state a group is already in can be dropped
  (`Joseph.Subscriptions.Dispatcher`): `power` (`onbatt`, `online`,
  `lowbatt`, `fsd`, `shutdown`), `comms` (`commbad`, `commok`, `nocomm`)
  and `battery` (`replbatt`). An event not listed is a group of its own.

  Whoever can publish to the topic writes the payload, so nothing of it
  is shown as written: the event is shown only when it is a short word
  of letters, the status only as the words below, and the charge and
  runtime only as numbers.
  """

  @power ~w(onbatt online lowbatt fsd shutdown)
  @comms ~w(commbad commok nocomm)
  @battery ~w(replbatt)

  @doc """
  The notification for one message: `{:ok, %{title:, body:, group:,
  state:}}`, or `:error` for a payload that is not text.
  """
  def notification(payload) when is_binary(payload) do
    with true <- String.valid?(payload),
         [event | fields] <- payload |> String.trim() |> String.split(~r/\s+(?=[a-z_.]+=)/),
         true <- event != "" do
      values = Map.new(fields, &field/1)
      event = event |> String.trim() |> String.downcase()
      {:ok, build(event, values)}
    else
      _ -> :error
    end
  end

  def notification(_payload), do: :error

  defp field(text) do
    case String.split(text, "=", parts: 2) do
      [key, value] -> {key, String.trim(value)}
      [key] -> {key, ""}
    end
  end

  defp build("onbatt", values) do
    body =
      case sentence([left(values), charge(values)]) do
        nil -> "Mains power is off."
        text -> text
      end

    note("UPS on battery", body, "onbatt")
  end

  defp build("online", values),
    do: note("UPS back on mains", sentence([charge(values)]), "online")

  defp build("lowbatt", values) do
    shutdown = if on_battery?(values), do: " The server will shut down.", else: ""
    body = (sentence([left(values), charge(values)]) || "") <> shutdown
    note("UPS battery low", String.trim(body), "lowbatt")
  end

  defp build("fsd", _values),
    do: note("UPS: forced shutdown", "The server is shutting down.", "fsd")

  defp build("shutdown", _values),
    do: note("Server shutting down", "The UPS battery is nearly empty.", "shutdown")

  defp build("commbad", _values),
    do: note("UPS not answering", "The server has lost contact with the UPS.", "commbad")

  defp build("commok", values),
    do: note("UPS answering again", sentence([power(values), charge(values)]), "commok")

  defp build("nocomm", _values),
    do: note("UPS unreachable", "The server cannot reach the UPS.", "nocomm")

  defp build("replbatt", _values),
    do:
      note(
        "UPS battery needs replacing",
        "The UPS says its battery should be replaced.",
        "replbatt"
      )

  defp build(event, values) do
    body = sentence([power(values), charge(values)])

    if Regex.match?(~r/\A[a-z]{1,20}\z/, event),
      do: note("UPS event: #{event}", body, event),
      else: note("UPS event", body, "unknown")
  end

  defp note(title, body, state) do
    %{title: title, body: body || "", group: group(state), state: state}
  end

  defp group(state) when state in @power, do: "power"
  defp group(state) when state in @comms, do: "comms"
  defp group(state) when state in @battery, do: "battery"
  defp group(state), do: state

  defp status(values), do: values |> Map.get("status", "") |> String.split()

  defp on_battery?(values), do: "OB" in status(values)

  defp power(values) do
    cond do
      "OB" in status(values) -> "on battery"
      "OL" in status(values) -> "on mains"
      true -> nil
    end
  end

  defp charge(values) do
    case number(values["charge"]) do
      nil -> nil
      percent -> "battery at #{percent}%"
    end
  end

  defp left(values) do
    case number(values["runtime"]) do
      nil -> nil
      seconds when seconds < 60 -> "under a minute left"
      seconds -> "about #{duration(seconds)} left"
    end
  end

  defp duration(seconds) do
    minutes = div(seconds + 30, 60)

    case {div(minutes, 60), rem(minutes, 60)} do
      {0, minutes} -> "#{minutes} min"
      {hours, 0} -> "#{hours} h"
      {hours, minutes} -> "#{hours} h #{minutes} min"
    end
  end

  # A whole number of at most nine digits, or a decimal one rounded:
  # upsc gives the charge as `100` and some drivers as `100.0`.
  defp number(nil), do: nil

  defp number(text) do
    case Float.parse(text) do
      {value, ""} when value >= 0 and value < 1.0e9 -> round(value)
      _ -> nil
    end
  end

  defp sentence(parts) do
    case Enum.reject(parts, &is_nil/1) do
      [] ->
        nil

      parts ->
        text = Enum.join(parts, ", ")
        String.upcase(String.first(text)) <> String.slice(text, 1..-1//1) <> "."
    end
  end
end
