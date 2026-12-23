defmodule Joseph.Subscriptions.Topic do
  @moduledoc """
  MQTT topic filters, as MQTT 3.1.1 defines them: `+` stands for one
  level and `#`, at the end, for any number of levels, including none.
  A topic that begins with `$` (the broker's own, such as `$SYS/...`) is
  never matched by a wildcard in the first level.

  A subscription may not use `#` alone, nor a filter that begins with
  `$`, whatever the allow-list says.
  """

  @max_bytes 1024

  @doc "Whether `topic` is one the filter `filter` matches."
  def match?(filter, topic) when is_binary(filter) and is_binary(topic) do
    if String.starts_with?(topic, "$") and not String.starts_with?(filter, "$"),
      do: false,
      else: levels_match?(String.split(filter, "/"), String.split(topic, "/"))
  end

  defp levels_match?(["#"], _topic), do: true
  defp levels_match?([], []), do: true
  defp levels_match?(["+" | filter], [_level | topic]), do: levels_match?(filter, topic)
  defp levels_match?([level | filter], [level | topic]), do: levels_match?(filter, topic)
  defp levels_match?(_filter, _topic), do: false

  @doc """
  Whether `filter` is a well-formed filter that a subscription may use:
  UTF-8 with no NUL, at most #{@max_bytes} bytes, `+` and `#` only as
  whole levels and `#` only at the end, not `#` alone and not a `$`
  topic.
  """
  def valid_filter?(filter) when is_binary(filter) do
    filter != "" and byte_size(filter) <= @max_bytes and String.valid?(filter) and
      not String.contains?(filter, <<0>>) and filter != "#" and
      not String.starts_with?(filter, "$") and well_formed?(String.split(filter, "/"))
  end

  def valid_filter?(_filter), do: false

  defp well_formed?([]), do: true
  defp well_formed?(["#"]), do: true

  defp well_formed?([level | rest]) do
    level not in ["#"] and not (level != "+" and String.contains?(level, ["+", "#"])) and
      well_formed?(rest)
  end

  @doc """
  Whether every topic `filter` matches is matched by one of the filters
  in `allowed`: the check that a subscription stays within the topics
  the server's configuration allows.
  """
  def within?(filter, allowed) when is_binary(filter) and is_list(allowed) do
    levels = String.split(filter, "/")
    Enum.any?(allowed, &covers?(String.split(&1, "/"), levels))
  end

  defp covers?(["#"], _filter), do: true
  defp covers?([], []), do: true
  defp covers?(["+" | allowed], [level | filter]) when level != "#", do: covers?(allowed, filter)

  defp covers?([level | allowed], [level | filter]) when level not in ["+", "#"],
    do: covers?(allowed, filter)

  defp covers?(_allowed, _filter), do: false
end
