defmodule Joseph.Usage.Copilot do
  @moduledoc """
  The GitHub Copilot plan's monthly allowance, from Copilot CLI's headless
  server (`Joseph.Harness.Copilot.Headless`), which answers
  `account.getQuota` and `account.getCurrentAuth` without using any of
  it. Both are marked experimental in the CLI's schema
  (`schemas/api.schema.json`) and were checked against Copilot CLI
  1.0.108.

  `account.getQuota` gives a snapshot for each kind of quota, keyed by
  type (`chat`, `completions`, `premium_interactions`), each with
  `isUnlimitedEntitlement`, `entitlementRequests` (the allowance),
  `usedRequests`, `remainingPercentage`, `resetDate` and whether use goes
  on once it is spent (`usageAllowedWithExhaustedQuota`,
  `overageAllowedWithExhaustedQuota`). Only a limited one is a window
  here: on a plan billed in AI credits that is `premium_interactions`,
  the plan's monthly credits, shown as "Monthly". `account.getCurrentAuth`
  says who is signed in (`authInfo`, of one of several kinds, each with a
  `type`; with only `authErrors` nobody is), names the
  account where the kind has a `login` and its `copilotUser` the plan
  (`copilot_plan`) and the reset (`quota_reset_date_utc`), which is
  used in place of the snapshot's `resetDate` when that is not in the
  future: Copilot 1.0.108 was seen to give the time of the request there.
  """

  alias Joseph.Harness.Copilot.Headless

  @harness "copilot"

  @doc """
  Asks Copilot's headless server and returns the reading, or
  `{:error, kind}`. Options as `Joseph.Harness.Copilot.Headless.call/2`.
  """
  def fetch(opts \\ []) do
    case Headless.call([{"account.getQuota", %{}}, {"account.getCurrentAuth", %{}}], opts) do
      {:ok, [quota, auth]} -> reading(quota, auth, DateTime.utc_now())
      {:error, :no_command} -> {:error, :no_command}
      {:error, :timeout} -> {:error, :timeout}
      {:error, {:exited, _status}} -> {:error, :exited}
      {:error, _other} -> {:error, :unavailable}
    end
  end

  @doc """
  The reading in the answers to `account.getQuota` and
  `account.getCurrentAuth` (each `{:ok, result}` or `{:error, message}`),
  taken at `observed_at`.
  """
  def reading({:ok, %{"quotaSnapshots" => %{} = snapshots}}, auth, observed_at) do
    user = user(auth)

    with true <- signed_in?(auth),
         windows when is_list(windows) <- windows(snapshots, user, observed_at) do
      {:ok,
       %{
         harness: @harness,
         source: "quota_api",
         observed_at: observed_at,
         account: login(auth),
         plan: plan(user),
         allowed: allowed(snapshots["premium_interactions"]),
         windows: windows
       }}
    else
      false -> {:error, :not_signed_in}
      :error -> {:error, :unexpected_shape}
    end
  end

  def reading({:error, message}, _auth, _observed_at) when is_binary(message) do
    if message =~ ~r/auth|sign|login|token/i,
      do: {:error, :not_signed_in},
      else: {:error, :unexpected_shape}
  end

  def reading(_quota, _auth, _observed_at), do: {:error, :unexpected_shape}

  # Signed in is an `authInfo` of any of its kinds: each has a `type`, and
  # only some have a `login` (a token's has none). Without one, as with
  # `authErrors` alone, nobody is signed in. When the question itself
  # failed, the quota's answer stands.
  defp signed_in?({:ok, %{"authInfo" => %{} = info}}),
    do: is_binary(info["type"]) or is_binary(info["login"])

  defp signed_in?({:ok, %{}}), do: false
  defp signed_in?(_auth), do: true

  defp login({:ok, %{"authInfo" => %{"login" => login}}}) when is_binary(login), do: login
  defp login(_auth), do: nil

  defp user({:ok, %{"authInfo" => %{"copilotUser" => %{} = user}}}), do: user
  defp user(_auth), do: %{}

  defp plan(%{"copilot_plan" => plan}) when is_binary(plan) and plan != "",
    do: String.capitalize(plan)

  defp plan(_user), do: nil

  defp windows(snapshots, user, observed_at) do
    windows =
      for {kind, %{} = snapshot} <- Enum.sort(snapshots),
          snapshot["isUnlimitedEntitlement"] == false,
          do: window(kind, snapshot, user, observed_at)

    if Enum.all?(windows, &is_map/1), do: windows, else: :error
  end

  defp window(kind, %{"remainingPercentage" => remaining} = snapshot, user, observed_at)
       when is_number(remaining) do
    {name, label} = name(kind)

    %{
      window: name,
      label: label,
      model: nil,
      minutes: nil,
      percent: max(100 - remaining, 0) / 1,
      resets_at: resets_at(snapshot["resetDate"], user["quota_reset_date_utc"], observed_at)
    }
  end

  defp window(_kind, _snapshot, _user, _observed_at), do: :error

  defp name("premium_interactions"), do: {"monthly", "Monthly"}
  defp name(kind), do: {kind, String.capitalize(String.replace(kind, "_", " ")) <> " (monthly)"}

  # The snapshot's reset when it is still to come, else the account's.
  defp resets_at(snapshot, account, observed_at) do
    Enum.find_value([snapshot, account], fn text ->
      with true <- is_binary(text),
           {:ok, at, _offset} <- DateTime.from_iso8601(text),
           :gt <- DateTime.compare(at, observed_at) do
        DateTime.truncate(at, :second)
      else
        _ -> nil
      end
    end)
  end

  # Whether the account may go on using Copilot: not once the allowance
  # is spent and neither more use nor overage is allowed.
  defp allowed(%{"remainingPercentage" => remaining} = snapshot) when is_number(remaining) do
    remaining > 0 or snapshot["usageAllowedWithExhaustedQuota"] == true or
      snapshot["overageAllowedWithExhaustedQuota"] == true
  end

  defp allowed(_snapshot), do: nil
end
