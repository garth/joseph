defmodule Joseph.Usage.CopilotTest do
  use Joseph.DataCase

  alias Joseph.Usage
  alias Joseph.Usage.Copilot

  @observed ~U[2026-12-12 00:30:00Z]

  defp snapshot(overrides \\ %{}) do
    Map.merge(
      %{
        "isUnlimitedEntitlement" => false,
        "entitlementRequests" => 1500,
        "usedRequests" => 300,
        "usageAllowedWithExhaustedQuota" => false,
        "overage" => 0,
        "overageAllowedWithExhaustedQuota" => false,
        "remainingPercentage" => 80,
        # Copilot 1.0.108 was seen to give the time of the request here.
        "resetDate" => "2026-12-12T00:01:59.108Z"
      },
      overrides
    )
  end

  defp quota(premium) do
    unlimited = snapshot(%{"isUnlimitedEntitlement" => true, "remainingPercentage" => 100})

    {:ok,
     %{
       "quotaSnapshots" => %{
         "chat" => unlimited,
         "completions" => unlimited,
         "premium_interactions" => premium
       }
     }}
  end

  @auth {:ok,
         %{
           "authInfo" => %{
             "login" => "someone",
             "host" => "https://github.com",
             "type" => "gh-cli",
             "copilotUser" => %{
               "copilot_plan" => "individual",
               "quota_reset_date_utc" => "2027-01-01T00:00:00.000Z"
             }
           }
         }}

  test "the monthly AI credits are one window, with the account's reset" do
    assert {:ok, reading} = Copilot.reading(quota(snapshot()), @auth, @observed)

    assert reading == %{
             harness: "copilot",
             source: "quota_api",
             observed_at: @observed,
             account: "someone",
             plan: "Individual",
             allowed: true,
             windows: [
               %{
                 window: "monthly",
                 label: "Monthly",
                 model: nil,
                 minutes: nil,
                 percent: 20.0,
                 resets_at: ~U[2027-01-01 00:00:00Z]
               }
             ]
           }

    assert :ok = Usage.record(reading)

    assert [%{harness: "copilot", name: "GitHub Copilot", plan: "Individual", windows: [window]}] =
             Usage.current(@observed)

    assert %{window: "monthly", percent: 20.0, source: "quota_api"} = window
  end

  test "a spent allowance with no more use allowed is not allowed" do
    spent = snapshot(%{"remainingPercentage" => 0, "resetDate" => "2027-01-01T00:00:00Z"})

    assert {:ok, %{allowed: false, windows: [%{percent: 100.0}]}} =
             Copilot.reading(quota(spent), @auth, @observed)

    overage = Map.put(spent, "overageAllowedWithExhaustedQuota", true)
    assert {:ok, %{allowed: true}} = Copilot.reading(quota(overage), @auth, @observed)
  end

  test "an answer of another shape, or with no sign-in, is refused" do
    assert {:error, :unexpected_shape} = Copilot.reading({:ok, %{}}, @auth, @observed)

    assert {:error, :unexpected_shape} =
             Copilot.reading(quota(%{"isUnlimitedEntitlement" => false}), @auth, @observed)

    assert {:error, :not_signed_in} =
             Copilot.reading({:error, "Not authenticated"}, @auth, @observed)

    assert {:error, :not_signed_in} =
             Copilot.reading(quota(snapshot()), {:ok, %{"authInfo" => %{}}}, @observed)
  end

  test "a token's sign-in, which has no login, is signed in with no account named" do
    # The kinds of authInfo in Copilot CLI 1.0.108's schema that have no
    # login: a token, a token provider, a Copilot API token, HMAC.
    for type <- ~w(token token-provider copilot-api-token hmac) do
      auth = {:ok, %{"authInfo" => %{"type" => type, "host" => "https://github.com"}}}

      assert {:ok, %{account: nil, plan: nil, windows: [%{window: "monthly"}]}} =
               Copilot.reading(quota(snapshot()), auth, @observed),
             type
    end
  end

  test "an answer with only sign-in errors is not signed in" do
    auth = {:ok, %{"authErrors" => ["No authentication information found."]}}

    assert {:error, :not_signed_in} = Copilot.reading(quota(snapshot()), auth, @observed)
    assert {:error, :not_signed_in} = Copilot.reading(quota(snapshot()), {:ok, %{}}, @observed)
  end
end
