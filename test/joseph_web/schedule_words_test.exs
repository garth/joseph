defmodule JosephWeb.ScheduleWordsTest do
  use ExUnit.Case, async: true

  alias Joseph.Schedules.Schedule
  alias JosephWeb.ScheduleWords

  describe "cron/1" do
    for {expression, words} <- [
          {"30 7 * * *", "Every day at 07:30"},
          {"30 7 * * 1", "Every Monday at 07:30"},
          {"0 12 * * 0", "Every Sunday at 12:00"},
          {"0 12 * * 7", "Every Sunday at 12:00"},
          {"30 7 * * MON-FRI", "Every weekday at 07:30"},
          {"0 9,17 * * 1-5", "Every weekday at 09:00 and 17:00"},
          {"0 9 * * MON,WED,FRI", "Every Monday, Wednesday and Friday at 09:00"},
          {"0 10 * * SAT,SUN", "Every Saturday and Sunday at 10:00"},
          {"0 9 * * 1-6", "Every day from Monday to Saturday at 09:00"},
          {"45 7 1 * *", "On the 1st of every month at 07:45"},
          {"0 9 1,15 * *", "On the 1st and 15th of every month at 09:00"},
          {"0 0 22 * *", "On the 22nd of every month at 00:00"},
          {"0 0 13 * *", "On the 13th of every month at 00:00"},
          {"0 6 1-7 * *", "Every day from the 1st to the 7th of every month at 06:00"},
          {"0 0 25 12 *", "On the 25th of December at 00:00"},
          {"0 9 1 1,7 *", "On the 1st of January and July at 09:00"},
          {"0 9 * 12 *", "Every day in December at 09:00"},
          {"0 9 * 3-10 MON", "Every Monday from March to October at 09:00"},
          {"* * * * *", "Every minute"},
          {"*/15 * * * *", "Every 15 minutes"},
          {"0,30 * * * *", "Every 30 minutes"},
          {"0 * * * *", "Every hour, on the hour"},
          {"15 * * * *", "Every hour at 15 minutes past"},
          {"5,35 * * * *", "Every hour at 5 and 35 minutes past"},
          {"0 */6 * * *", "Every day at 00:00, 06:00, 12:00 and 18:00"},
          {"0 */2 * * *", "Every 2 hours from 00:00 to 22:00"},
          {"0 8-18/2 * * *", "Every 2 hours from 08:00 to 18:00"},
          {"0 9-17 * * *", "Every hour from 09:00 to 17:00"},
          {"30 9-17 * * MON-FRI", "Every hour from 09:30 to 17:30 on weekdays"},
          {"*/15 9-17 * * 1-5", "Every 15 minutes from 09:00 to 17:45 on weekdays"},
          {"*/30 * * * SAT", "Every 30 minutes on Saturdays"},
          {"0 9,13,17 * * *", "Every day at 09:00, 13:00 and 17:00"},
          # Both day fields given: cron fires when either matches, and with
          # one of them full that is every day.
          {"0 9 1-31 * MON", "Every day at 09:00"}
        ] do
      test "says #{expression} as #{words}" do
        assert ScheduleWords.cron(unquote(expression)) == unquote(words)
      end
    end

    # Shapes these words do not cover come back as they are, never as a
    # description that would be wrong.
    for expression <- [
          # A day of the month or a day of the week: either fires.
          "0 9 1 * MON",
          # 7 does not divide 60, so the gap at the top of the hour differs.
          "*/7 * * * *",
          "0 9 */2 * *",
          "0 1,5,9,13,20 * * *",
          "0 9 * 1,3,5,7,9 *",
          "not cron",
          "61 * * * *"
        ] do
      test "gives #{expression} as it stands" do
        assert ScheduleWords.cron(unquote(expression)) == unquote(expression)
      end
    end
  end

  describe "describe/1 and raw/1" do
    defp schedule(trigger), do: %Schedule{id: "s", trigger: trigger, prompt: "p"}

    test "a cron expression" do
      s = schedule({:cron, "30 7 * * 1"})
      assert ScheduleWords.describe(s) == "Every Monday at 07:30"
      assert ScheduleWords.raw(s) == "30 7 * * 1"
      assert ScheduleWords.described?(s)
    end

    test "one it cannot describe" do
      s = schedule({:cron, "*/7 * * * *"})
      assert ScheduleWords.describe(s) == "*/7 * * * *"
      refute ScheduleWords.described?(s)
    end

    test "an interval" do
      assert ScheduleWords.describe(schedule({:every, 6 * 3600})) == "Every 6 hours"
      assert ScheduleWords.raw(schedule({:every, 6 * 3600})) == "every 6h"
      assert ScheduleWords.describe(schedule({:every, 3600})) == "Every hour"
      assert ScheduleWords.describe(schedule({:every, 60})) == "Every minute"
      assert ScheduleWords.describe(schedule({:every, 90 * 60})) == "Every 90 minutes"
      assert ScheduleWords.describe(schedule({:every, 2 * 86_400})) == "Every 2 days"
      assert ScheduleWords.describe(schedule({:every, 45})) == "Every 45 seconds"
    end

    test "a time on the clock, once" do
      s = schedule({:at, ~N[2027-01-01 09:00:00]})
      assert ScheduleWords.describe(s) == "Once on Fri 1 Jan 2027 at 09:00"
      assert ScheduleWords.raw(s) == "once at 2027-01-01T09:00:00"

      assert ScheduleWords.describe(schedule({:at, ~N[2027-01-01 09:00:30]})) ==
               "Once on Fri 1 Jan 2027 at 09:00:30"
    end

    test "an instant in UTC, once" do
      s = schedule({:at, ~U[2027-03-14 18:45:00Z]})
      assert ScheduleWords.describe(s) == "Once on Sun 14 Mar 2027 at 18:45 UTC"
      assert ScheduleWords.raw(s) == "once at 2027-03-14T18:45:00Z"
    end
  end
end
