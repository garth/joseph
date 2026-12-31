defmodule Joseph.Usage.ClaudeApi do
  @moduledoc """
  Each Claude model's own limit (such as the weekly limit for Fable), from
  Anthropic's OAuth usage endpoint, as Omarchy 4.5 reads it. The endpoint
  is not documented, so `parse/3` refuses any answer it cannot read whole.

  The endpoint is asked with Claude Code's own sign-in: the access token
  in `.credentials.json` in the folder the server keeps Claude Code's
  sign-in in (`Joseph.Harness.ClaudeCode.login_dir/0`) when it has one,
  and otherwise in Claude Code's own folder (`CLAUDE_CONFIG_DIR`, or
  `~/.claude`). The file is only read. Of it, only `claudeAiOauth`'s
  token, its expiry and the expiry of the refresh token, and the
  account's ID and plan are taken. The token is never refreshed: Claude
  Code renews it when it runs. It is never stored, logged, broadcast or
  passed on: it is held in a closure, so that neither `inspect` nor a
  crash report can show it, and goes nowhere but the request's
  Authorization header. Every error is reduced to a kind with no data in
  it.

  The answer's `limits` entries that are scoped to a model become rows
  `model:<name>:<minutes>`, so that one model's five-hour and weekly
  limits are two rows. An entry of a group whose length is not known
  (such as a monthly one) is passed over. Its `five_hour` and `seven_day`
  are left alone: those windows come from the status line
  (`Joseph.Usage.ClaudeCode`) only. A model's name is Anthropic's text,
  cut to `@max_label` characters.

  The credentials file must be a regular file, so that a FIFO or a device
  put in its place cannot hold the read up. A symbolic link to one is
  followed: some setups link Claude Code's folder or its files into a
  dotfiles store, the file is only read, and it is read as the server's
  own user, so a link reaches nothing that user could not read anyway.
  In the folder the server keeps the sign-in in, a link is not followed:
  sandboxed tasks write to that folder, and they are not that user. The
  file there is opened once through `Joseph.VerifiedFile` and checked
  and read as it is open (`Joseph.Harness.ClaudeCode.Login.read/1`), so
  what a task puts in its place between a look and the read is never
  read.

  `Joseph.Usage.Collector` asks at most every 15 minutes, one request at
  a time, and later still when Anthropic says to wait.
  """

  alias Joseph.Harness.ClaudeCode.Login

  @endpoint "https://api.anthropic.com/api/oauth/usage"
  @harness "claude-code"
  @max_file_bytes 1_048_576
  @max_label 40

  @doc "Claude Code's credentials file."
  def credentials_file do
    dir =
      Joseph.Harness.ClaudeCode.login_dir() || Application.get_env(:joseph, :claude_config_dir) ||
        System.get_env("CLAUDE_CONFIG_DIR") || Path.expand("~/.claude")

    Path.join(dir, ".credentials.json")
  end

  @doc """
  Asks the endpoint. `{:ok, reading}`, or `{:error, kind}` where `kind` is
  `:not_signed_in` (no credentials file, or no Claude sign-in in it),
  `:unreadable` (not a regular file, too big or unreadable),
  `:token_expired` (the access token has
  lapsed and Claude Code renews it when it runs), `:sign_in_expired` (the
  refresh token has lapsed too), `:sign_in_refused` (401 or 403),
  `{:rate_limited, seconds}` (429, with Retry-After or 0), `:timeout`,
  `:unreachable`, `{:status, code}`, `:not_json` or `:unexpected_shape`
  (also for a sign-in whose fields are not of the expected types).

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

  # What is taken from the credentials file. The token is a closure. The
  # file's time says from when its account can have been in use.
  defp login(path) do
    with {:ok, text, mtime} <- credentials(path),
         {:ok, %{} = file} <- decode_file(text),
         %{} = oauth <- file["claudeAiOauth"],
         token when is_binary(token) and token != "" <- oauth["accessToken"] do
      tier = oauth["rateLimitTier"]
      subscription = oauth["subscriptionType"]

      fields = [
        oauth["expiresAt"],
        oauth["refreshTokenExpiresAt"],
        oauth["accountUuid"],
        tier,
        subscription
      ]

      if Enum.all?(Enum.take(fields, 2), &(is_nil(&1) or is_integer(&1))) and
           Enum.all?(Enum.drop(fields, 2), &(is_nil(&1) or is_binary(&1))) do
        {:ok,
         %{
           token: fn -> token end,
           expires_at: oauth["expiresAt"],
           refresh_expires_at: oauth["refreshTokenExpiresAt"],
           account: oauth["accountUuid"],
           plan: plan(subscription, tier),
           since: DateTime.from_unix!(mtime)
         }}
      else
        {:error, :unexpected_shape}
      end
    else
      {:error, :enoent} -> {:error, :not_signed_in}
      {:ok, %File.Stat{}} -> {:error, :unreadable}
      {:error, :not_json} -> {:error, :not_json}
      {:error, _reason} -> {:error, :unreadable}
      _ -> {:error, :not_signed_in}
    end
  end

  # The file's text and the time it was written. Sandboxed tasks write to
  # the folder the server keeps the sign-in in, so the file there is
  # opened once and checked and read as it is open
  # (`Joseph.Harness.ClaudeCode.Login.read/1`). Anywhere else it is the
  # user's own, and a link to it is followed.
  defp credentials(path) do
    shared = Joseph.Harness.ClaudeCode.login_dir()

    if shared && Path.dirname(path) == Path.expand(shared) do
      case Login.read(Path.dirname(path), Path.basename(path)) do
        {:ok, %{text: text, mtime: mtime}} -> {:ok, text, mtime}
        {:error, :no_file} -> {:error, :enoent}
        {:error, _reason} -> {:error, :unreadable}
      end
    else
      with {:ok, %File.Stat{type: :regular, size: size, mtime: mtime}}
           when size <= @max_file_bytes <- File.stat(path, time: :posix),
           {:ok, text} <- File.read(path) do
        {:ok, text, mtime}
      end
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

  # The credentials file is read as every other reader of the shared file
  # reads it (`Joseph.StrictJson`): a name twice is no sign-in to read, and
  # only means that no figures are shown.
  defp decode_file(text) do
    case Joseph.StrictJson.decode(text) do
      {:ok, value} -> {:ok, value}
      {:error, _} -> {:error, :not_json}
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
  each entry of `limits` that is scoped to a model and of a known length.
  Any such entry that cannot be read whole, or two for one model and
  length, refuse the answer.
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
           account_since: login[:since],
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

  # An entry scoped to a model must be read whole; any other, and one of a
  # length not known, is passed over.
  defp model_limit(%{"scope" => %{"model" => %{"display_name" => name}}} = limit)
       when is_binary(name) and name != "" do
    case minutes(limit["group"], limit["kind"]) do
      nil -> []
      minutes -> model_limit(limit, String.slice(name, 0, @max_label), minutes)
    end
  end

  defp model_limit(%{"scope" => %{"model" => model}}) when model != nil, do: [:error]
  defp model_limit(%{}), do: []
  defp model_limit(_other), do: [:error]

  defp model_limit(limit, name, minutes) do
    used = number(limit["percent_precise"]) || number(limit["percent"])

    with true <- used != nil,
         {:ok, resets_at} <- iso(limit["resets_at"]) do
      slug =
        name |> String.downcase() |> String.replace(~r/[^a-z0-9.]+/, "-") |> String.trim("-")

      [
        %{
          window: "model:#{slug}:#{minutes}",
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

  defp minutes("weekly", _kind), do: 10_080
  defp minutes("session", _kind), do: 300
  defp minutes(nil, "weekly" <> _), do: 10_080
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
