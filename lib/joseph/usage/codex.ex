defmodule Joseph.Usage.Codex do
  @moduledoc """
  The ChatGPT plan's Codex allowance, from Codex's app server
  (`Joseph.Usage.Codex.AppServer`), which answers `account/rateLimits/read`
  without using any of it. The request is marked experimental in Codex's
  schema (`GetAccountRateLimitsResponse`) and was checked against Codex
  0.177.

  Only `rateLimits`, the plan's own limit, is read: its `primary` and
  `secondary` windows, each with `usedPercent`, `windowDurationMins` and
  `resetsAt` in Unix seconds, and its `planType`; with the answer's
  `accountId` and `ordinaryUsageAllowed`, which is false when the account
  may not use the plan's allowance now, whatever the figures say. An
  answer with any part of another shape is refused whole.
  """

  @harness "codex"

  @doc "The reading in an answer taken at `observed_at`, or `{:error, :unexpected_shape}`."
  def rate_limits(%{"rateLimits" => %{} = limits} = answer, observed_at) do
    allowed = answer["ordinaryUsageAllowed"]
    account = answer["accountId"]
    plan = limits["planType"]
    windows = for slot <- ["primary", "secondary"], limits[slot] != nil, do: window(limits[slot])
    names = Enum.map(windows, &(is_map(&1) && &1.window))

    if (is_nil(allowed) or is_boolean(allowed)) and text_or_nil?(account) and text_or_nil?(plan) and
         windows != [] and Enum.all?(windows, &is_map/1) and Enum.uniq(names) == names do
      {:ok,
       %{
         harness: @harness,
         source: "app_server",
         observed_at: observed_at,
         account: account,
         plan: plan && String.capitalize(plan),
         allowed: allowed,
         windows: windows
       }}
    else
      {:error, :unexpected_shape}
    end
  end

  def rate_limits(_answer, _observed_at), do: {:error, :unexpected_shape}

  defp window(%{"usedPercent" => used, "windowDurationMins" => minutes} = window)
       when is_number(used) and used >= 0 and is_integer(minutes) and minutes > 0 do
    with {:ok, resets_at} <- unix(window["resetsAt"]) do
      {name, label} = name(minutes)

      %{
        window: name,
        label: label,
        model: nil,
        minutes: minutes,
        percent: used / 1,
        resets_at: resets_at
      }
    end
  end

  defp window(_window), do: :error

  defp name(300), do: {"five_hour", "5-hour"}
  defp name(10_080), do: {"seven_day", "Weekly"}

  defp name(minutes) when rem(minutes, 1440) == 0,
    do: {"#{minutes}m", "#{div(minutes, 1440)}-day"}

  defp name(minutes) when rem(minutes, 60) == 0, do: {"#{minutes}m", "#{div(minutes, 60)}-hour"}
  defp name(minutes), do: {"#{minutes}m", "#{minutes}-minute"}

  defp unix(nil), do: {:ok, nil}

  defp unix(seconds) when is_integer(seconds) and seconds > 0 do
    case DateTime.from_unix(seconds) do
      {:ok, at} -> {:ok, at}
      _ -> :error
    end
  end

  defp unix(_other), do: :error

  defp text_or_nil?(value), do: is_nil(value) or is_binary(value)
end
