defmodule Joseph.Subscriptions.LogFilter do
  @moduledoc """
  Keeps the MQTT password out of the log. `tortoise311` holds the
  password in its connection's state, and a process that crashes has
  its state written to the log, so while the server is connected this
  primary `:logger` filter looks for the password in every error and
  every plain message and writes `[MQTT password]` in its place.
  """

  @id :joseph_mqtt_password
  @errors [:error, :critical, :alert, :emergency]

  @doc "Starts hiding `password`. A second call replaces the first."
  def hide(password) when is_binary(password) and password != "" do
    :logger.remove_primary_filter(@id)
    :ok = :logger.add_primary_filter(@id, {&__MODULE__.filter/2, password})
  end

  def hide(_password), do: :ok

  @doc false
  def filter(%{msg: {:string, text}} = event, password) do
    text = IO.chardata_to_string(text)

    if String.contains?(text, password),
      do: %{event | msg: {:string, String.replace(text, password, "[MQTT password]")}},
      else: :ignore
  end

  def filter(%{level: level} = event, password) when level in @errors do
    text = inspect(event.msg, limit: :infinity, printable_limit: :infinity)

    if String.contains?(text, password) do
      %{event | msg: {:string, String.replace(text, password, "[MQTT password]")}}
    else
      :ignore
    end
  rescue
    _ -> :ignore
  end

  def filter(_event, _password), do: :ignore
end
