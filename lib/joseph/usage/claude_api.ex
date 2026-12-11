defmodule Joseph.Usage.ClaudeApi do
  @moduledoc """
  Each Claude model's own limit (such as the weekly limit for Fable), from
  Anthropic's OAuth usage endpoint, as Omarchy 4.5 reads it. The endpoint
  is not documented, so `parse/3` refuses any answer it cannot read whole.

  The endpoint is asked with Claude Code's own sign-in: the access token
  in `.credentials.json` in Claude Code's folder (`CLAUDE_CONFIG_DIR`, or
  `~/.claude`). The file is only read. Of it, only `claudeAiOauth`'s
  token, its expiry and the expiry of the refresh token, and the
  account's ID and plan are taken. The token is never refreshed: Claude
  Code renews it when it runs. It is never stored, logged, broadcast or
  passed on: it is held in a closure, so that neither `inspect` nor a
  crash report can show it, and goes nowhere but the request's
  Authorization header. Every error is reduced to a kind with no data in
  it.

  The answer's `limits` entries that are scoped to a model become rows
  `model:<name>`. Its `five_hour` and `seven_day` are left alone: those
  windows come from the status line (`Joseph.Usage.ClaudeCode`) only.

  `Joseph.Usage.Collector` asks at most every 15 minutes, one request at
  a time, and later still when Anthropic says to wait.
  """

  @endpoint "https://api.anthropic.com/api/oauth/usage"
  @harness "claude-code"
  @max_file_bytes 1_048_576

  @doc "Claude Code's credentials file."
  def credentials_file do
    dir =
      Application.get_env(:joseph, :claude_config_dir) || System.get_env("CLAUDE_CONFIG_DIR") ||
        Path.expand("~/.claude")

    Path.join(dir, ".credentials.json")
  end

  @doc """
  Asks the endpoint. `{:ok, reading}`, or `{:error, kind}` where `kind` is
  `:signed_out` (no sign-in), `:token_expired` (the access token has
  lapsed and Claude Code renews it when it runs), `:sign_in_expired` (the
  refresh token has lapsed too), `:sign_in_refused` (401 or 403),
  `{:rate_limited, seconds}` (429, with Retry-After or 0), `:timeout`,
  `:unreachable`, `{:status, code}`, `:not_json` or `:unexpected_shape`.

  Options: `:credentials` (the file) and `:now` (Unix milliseconds).
  """
  def fetch(opts \\ []) do
    now = Keyword.get_lazy(opts, :now, fn -> System.system_time(:millisecond) end)

    with {:ok, login} <- login(Keyword.get_lazy(opts, :credentials, &credentials_file/0)),
         :ok <- usable(login, now),
         {:ok, body} <- request(login.token) do
      parse(body, DateTime.utc_now(), login)
    end
  end

  # What is taken from the credentials file. The token is a closure.
  defp login(path) do
    with {:ok, %File.Stat{size: size}} when size <= @max_file_bytes <- File.stat(path),
         {:ok, text} <- File.read(path),
         {:ok, %{} = file} <- decode(text),
         %{} = oauth <- file["claudeAiOauth"] do
      token = oauth["accessToken"]
      tier = oauth["rateLimitTier"]
      subscription = oauth["subscriptionType"]

      fields = [
        oauth["expiresAt"],
        oauth["refreshTokenExpiresAt"],
        oauth["accountUuid"],
        tier,
        subscription
      ]

      if is_binary(token) and token != "" and
           Enum.all?(Enum.take(fields, 2), &(is_nil(&1) or is_integer(&1))) and
           Enum.all?(Enum.drop(fields, 2), &(is_nil(&1) or is_binary(&1))) do
        {:ok,
         %{
           token: fn -> token end,
           expires_at: oauth["expiresAt"],
           refresh_expires_at: oauth["refreshTokenExpiresAt"],
           account: oauth["accountUuid"],
           plan: plan(subscription, tier)
         }}
      else
        {:error, :signed_out}
      end
    else
      {:error, :enoent} -> {:error, :signed_out}
      {:ok, %File.Stat{}} -> {:error, :unreadable}
      {:error, :not_json} -> {:error, :not_json}
      {:error, _reason} -> {:error, :unreadable}
      _ -> {:error, :signed_out}
    end
  end

  # "max" and "default_claude_max_20x" make "Max 20x".
  defp plan(nil, _tier), do: nil

  defp plan(subscription, tier) do
    case Regex.run(~r/max_(\d+x)/i, tier || "") do
      [_, times] -> String.capitalize(subscription) <> " " <> times
      _ -> String.capitalize(subscription)
    end
  end

  defp usable(%{expires_at: at, refresh_expires_at: refresh}, now) do
    cond do
      is_nil(at) or at > now -> :ok
      is_nil(refresh) or refresh > now -> {:error, :token_expired}
      true -> {:error, :sign_in_expired}
    end
  end

  defp request(token) do
    options =
      [
        url: @endpoint,
        auth: {:bearer, token.()},
        headers: [{"anthropic-beta", "oauth-2025-04-20"}, {"accept", "application/json"}],
        retry: false,
        redirect: false,
        decode_body: false,
        receive_timeout: 10_000,
        connect_options: [timeout: 5_000]
      ]
      |> Keyword.merge(
        :joseph
        |> Application.get_env(:usage, [])
        |> Keyword.get(:req_options, [])
      )

    try do
      case Req.get(options) do
        {:ok, %Req.Response{status: 200, body: body}} ->
          decode(body)

        {:ok, %Req.Response{status: 429} = response} ->
          {:error, {:rate_limited, retry_after(response)}}

        {:ok, %Req.Response{status: status}} when status in [401, 403] ->
          {:error, :sign_in_refused}

        {:ok, %Req.Response{status: status}} ->
          {:error, {:status, status}}

        {:error, %Req.TransportError{reason: :timeout}} ->
          {:error, :timeout}

        {:error, _reason} ->
          {:error, :unreachable}
      end
    rescue
      _ -> {:error, :unreachable}
    catch
      :exit, _ -> {:error, :unreachable}
    end
  end

  defp retry_after(response) do
    with [value | _] <- Req.Response.get_header(response, "retry-after"),
         {seconds, ""} when seconds >= 0 <- Integer.parse(value) do
      seconds
    else
      _ -> 0
    end
  end

  defp decode(text) do
    case Jason.decode(text) do
      {:ok, value} -> {:ok, value}
      {:error, _} -> {:error, :not_json}
    end
  end

  @doc """
  The reading in an answer: the account and plan of `login`, and a row for
  each entry of `limits` that is scoped to a model. Any such entry that
  cannot be read whole, or two for one model, refuse the answer.
  """
  def parse(%{} = answer, observed_at, login) do
    case model_limits(answer["limits"]) do
      {:ok, windows} ->
        {:ok,
         %{
           harness: @harness,
           source: "usage_api",
           observed_at: observed_at,
           account: login.account,
           plan: login.plan,
           windows: windows
         }}

      :error ->
        {:error, :unexpected_shape}
    end
  end

  def parse(_answer, _observed_at, _login), do: {:error, :unexpected_shape}

  defp model_limits(nil), do: {:ok, []}

  defp model_limits(limits) when is_list(limits) do
    windows = Enum.flat_map(limits, &model_limit/1)
    keys = Enum.map(windows, &(is_map(&1) && &1.window))

    if Enum.all?(windows, &is_map/1) and Enum.uniq(keys) == keys, do: {:ok, windows}, else: :error
  end

  defp model_limits(_limits), do: :error

  # An entry scoped to a model must be read whole; any other is passed over.
  defp model_limit(%{"scope" => %{"model" => %{"display_name" => name}}} = limit)
       when is_binary(name) and name != "" do
    used = number(limit["percent_precise"]) || number(limit["percent"])
    minutes = minutes(limit["group"], limit["kind"])

    with true <- used != nil and minutes != nil,
         {:ok, resets_at} <- iso(limit["resets_at"]) do
      slug =
        name |> String.downcase() |> String.replace(~r/[^a-z0-9.]+/, "-") |> String.trim("-")

      [
        %{
          window: "model:" <> slug,
          label: name <> if(minutes == 300, do: " 5-hour", else: " weekly"),
          model: slug,
          minutes: minutes,
          percent: used,
          resets_at: resets_at
        }
      ]
    else
      _ -> [:error]
    end
  end

  defp model_limit(%{"scope" => %{"model" => model}}) when model != nil, do: [:error]
  defp model_limit(%{}), do: []
  defp model_limit(_other), do: [:error]

  defp minutes("weekly", _kind), do: 10_080
  defp minutes("session", _kind), do: 300
  defp minutes(_group, "weekly" <> _), do: 10_080
  defp minutes(_group, _kind), do: nil

  defp number(value) when is_number(value) and value >= 0, do: value / 1
  defp number(_value), do: nil

  # A reset such as 01:59:59.942876 is meant as 02:00.
  defp iso(nil), do: {:ok, nil}

  defp iso(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} ->
        {:ok, at |> DateTime.add(500_000, :microsecond) |> DateTime.truncate(:second)}

      _ ->
        :error
    end
  end

  defp iso(_other), do: :error
end
