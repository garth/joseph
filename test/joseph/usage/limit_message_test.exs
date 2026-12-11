defmodule Joseph.Usage.LimitMessageTest do
  use ExUnit.Case, async: true

  alias Joseph.Usage.LimitMessage

  @now ~U[2026-12-11 07:14:46Z]

  describe "Claude Code's messages" do
    test "a limit for one model, with the day and the time it resets" do
      # The message Claude Code 2.1.331 showed when a worker on Fable stopped.
      message = "You've hit your Fable limit · resets Dec 13, 9pm (America/New_York)"

      assert LimitMessage.parse("claude-code", message, @now) == %{
               limit: "Fable",
               key: "seven_day:fable",
               label: "Weekly · Fable",
               model: "fable",
               window_minutes: 10_080,
               resets_at: ~U[2026-12-14 02:00:00Z]
             }
    end

    test "the session and weekly limits are the plan's own windows" do
      assert %{key: "five_hour", model: nil, window_minutes: 300} =
               LimitMessage.parse(
                 "claude-code",
                 "You've hit your session limit · resets 3pm (Europe/London)",
                 @now
               )

      assert %{key: "seven_day", model: nil, label: "Weekly"} =
               LimitMessage.parse("claude-code", "You've hit your weekly limit", @now)
    end

    test "a time with no date is the next time the clock shows it" do
      # 07:14 UTC is 02:14 in New York, so 9pm is the same day there.
      assert LimitMessage.resets_at("resets 9pm (America/New_York)", @now) ==
               ~U[2026-12-12 02:00:00Z]

      # 07:14 UTC is past 3am in London, so 3am is the next day.
      assert LimitMessage.resets_at("resets 3am (Europe/London)", @now) ==
               ~U[2026-12-12 03:00:00Z]

      assert LimitMessage.resets_at("resets 9:30pm (America/New_York)", @now) ==
               ~U[2026-12-12 02:30:00Z]

      assert LimitMessage.resets_at("resets 12am (UTC)", @now) == ~U[2026-12-12 00:00:00Z]
      assert LimitMessage.resets_at("resets 12pm (UTC)", @now) == ~U[2026-12-11 12:00:00Z]
    end

    test "a date with no year falls in the year nearest to now" do
      new_year = ~U[2026-12-31 12:00:00Z]

      assert LimitMessage.resets_at("resets Jan 2, 9am (UTC)", new_year) ==
               ~U[2027-01-02 09:00:00Z]

      assert LimitMessage.resets_at("resets December 13th, 9pm (America/New_York)", @now) ==
               ~U[2026-12-14 02:00:00Z]
    end

    test "a time that cannot be placed gives no reset" do
      assert LimitMessage.resets_at("resets 9pm (Nowhere/Atlantis)", @now) == nil
      assert LimitMessage.resets_at("resets 9pm", @now) == nil
      assert LimitMessage.resets_at("resets 25pm (UTC)", @now) == nil

      assert %{limit: "Fable", resets_at: nil} =
               LimitMessage.parse("claude-code", "You've hit your Fable limit", @now)
    end

    test "a limit that is no window has no key" do
      for name <- ["monthly spend", "usage", "fast", "org's monthly spend"] do
        assert %{limit: ^name, key: nil, model: nil} =
                 LimitMessage.parse("claude-code", "You've hit your #{name} limit", @now)
      end
    end

    test "a message about anything else is not a limit" do
      assert LimitMessage.parse("claude-code", "API Error: Rate limit reached", @now) == nil
      assert LimitMessage.parse("claude-code", nil, @now) == nil
    end
  end

  describe "Codex's messages" do
    test "say a limit was hit, and no reset is read from the local time they give" do
      message =
        "You've hit your usage limit. Upgrade to Pro (https://chatgpt.com/explore/pro) " <>
          "or try again at 9:05 PM."

      assert %{limit: "usage", key: nil, resets_at: nil} =
               LimitMessage.parse("codex", message, @now)

      assert LimitMessage.parse("codex", "stream disconnected", @now) == nil
    end
  end

  describe "times that are hard to place" do
    test "a time that comes twice is the first one still to come" do
      # 01:10 EST on 1 November 2026, after the clocks went back from EDT:
      # 01:30 has already come once, as EDT, and comes again as EST.
      now = ~U[2026-11-01 06:10:00Z]

      assert LimitMessage.resets_at("resets 1:30am (America/New_York)", now) ==
               ~U[2026-11-01 06:30:00Z]

      assert LimitMessage.resets_at("resets Nov 1, 1:30am (America/New_York)", now) ==
               ~U[2026-11-01 06:30:00Z]

      # Before either, the first of the two.
      earlier = ~U[2026-11-01 04:00:00Z]

      assert LimitMessage.resets_at("resets 1:30am (America/New_York)", earlier) ==
               ~U[2026-11-01 05:30:00Z]
    end

    test "a month, an hour or a minute that cannot be gives no time" do
      assert LimitMessage.resets_at("resets Xyz 14, 5pm (UTC)", @now) == nil
      assert LimitMessage.resets_at("resets Dec 14, 17pm (UTC)", @now) == nil
      assert LimitMessage.resets_at("resets 0am (UTC)", @now) == nil
      assert LimitMessage.resets_at("resets 25 (UTC)", @now) == nil
      assert LimitMessage.resets_at("resets 9:75pm (UTC)", @now) == nil

      assert LimitMessage.resets_at("resets 12am (UTC)", @now) == ~U[2026-12-12 00:00:00Z]
      assert LimitMessage.resets_at("resets 12pm (UTC)", @now) == ~U[2026-12-11 12:00:00Z]
      assert LimitMessage.resets_at("resets 17 (UTC)", @now) == ~U[2026-12-11 17:00:00Z]
    end

    # Review 2: "Decaf 14" was read as 14 December.
    test "a month is its name, its first three letters or those with a full stop" do
      for month <- ["Decaf", "Dece", "Decembers", "Ja", "Septe"] do
        assert LimitMessage.resets_at("resets #{month} 14, 5pm (UTC)", @now) == nil, month
      end

      for month <- ["Dec", "dec", "Dec.", "December", "DECEMBER"] do
        assert LimitMessage.resets_at("resets #{month} 14, 5pm (UTC)", @now) ==
                 ~U[2026-12-14 17:00:00Z],
               month
      end

      assert LimitMessage.resets_at("resets Sept 14, 5pm (UTC)", @now) ==
               ~U[2026-09-14 17:00:00Z]

      assert LimitMessage.resets_at("resets Sep. 14, 5pm (UTC)", @now) ==
               ~U[2026-09-14 17:00:00Z]
    end
  end
end
