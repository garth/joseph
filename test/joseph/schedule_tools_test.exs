defmodule Joseph.ScheduleToolsTest do
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Auth
  alias Joseph.MCP.Tools
  alias Joseph.Paths
  alias Joseph.Schedules
  alias Joseph.Schedules.Zone
  alias Joseph.Sessions

  import Joseph.VaultHelpers

  # The vault, and the schedules in it, are this test's own.
  setup :own_vault

  setup do
    stop_sessions_on_exit()
    Schedules.reload()

    on_exit(fn ->
      File.rm_rf!(Paths.get(:vault))
      Schedules.reload()
      Application.delete_env(:joseph, :default_time_zone)
    end)

    %{coordinator: running_session(%{kind: "coordinator", name: "coordinator"})}
  end

  # A logged-in browser that has reported `zone`.
  defp device(zone) do
    "/login/link/" <> link = URI.parse(Auth.create_login_link().url).path
    {:ok, device, _token} = Auth.redeem_login_link(link, "Browser")
    {:ok, device} = Auth.report_time_zone(device, zone)
    device
  end

  defp says(coordinator, device, text \\ "Run it at nine tonight") do
    {:ok, _input} =
      Sessions.send_input(coordinator.id, %{body: text, sender: "user", device: device.id})
  end

  defp create(coordinator, args) do
    Tools.call(coordinator, "create_schedule", Map.merge(%{"prompt" => "Do the thing."}, args))
  end

  defp file(id), do: File.read!(Path.join([Paths.get(:vault), "schedules", id <> ".md"]))

  describe "the zone of a schedule" do
    test "comes from the browser the user's last message came from", %{coordinator: coordinator} do
      desktop = device("America/Toronto")
      says(coordinator, desktop)
      # Another browser reports a zone later, but the message was not its.
      _phone = device("Europe/Paris")

      assert {:ok, result} = create(coordinator, %{"id" => "evening", "when" => "0 21 * * *"})

      assert result.schedule.time_zone == "America/Toronto"
      assert result.time_zone_source == "the browser the user's last message came from"
      assert result.schedule.when == "0 21 * * *"
      assert result.schedule.next_run.local =~ ~r/ 21:00 E[SD]T \(UTC-0[45]:00\)$/
      assert result.schedule.next_run.time_zone == "America/Toronto"
      assert {:ok, _at, 0} = DateTime.from_iso8601(result.schedule.next_run.utc)
      assert result.now.time_zone == "America/Toronto"

      # The zone is in the file, by name, and the time is as the user said it.
      assert %{tz: "America/Toronto", trigger: {:cron, "0 21 * * *"}} = Schedules.get("evening")
      assert file("evening") =~ ~s(tz: "America/Toronto")

      # The next firing is 21:00 on Toronto's clock.
      {:ok, next, 0} = DateTime.from_iso8601(result.schedule.next_run.utc)
      assert %{hour: 21, minute: 0} = Zone.local(next, "America/Toronto")
    end

    test "follows the message, so a later one from another browser changes the default",
         %{coordinator: coordinator} do
      says(coordinator, device("America/Toronto"))
      says(coordinator, device("Australia/Sydney"))

      assert {:ok, result} = create(coordinator, %{"id" => "evening", "when" => "0 21 * * *"})
      assert result.schedule.time_zone == "Australia/Sydney"
    end

    test "is the zone reported last when the message came from no browser",
         %{coordinator: coordinator} do
      _first = device("America/Toronto")
      _second = device("Europe/Paris")

      assert {:ok, result} = create(coordinator, %{"id" => "evening", "when" => "0 21 * * *"})
      assert result.schedule.time_zone == "Europe/Paris"
      assert result.time_zone_source == "the browser that reported its time zone most recently"
    end

    test "is the one the call names, whatever the browser says", %{coordinator: coordinator} do
      says(coordinator, device("America/Toronto"))

      assert {:ok, result} =
               create(coordinator, %{
                 "id" => "evening",
                 "when" => "0 21 * * *",
                 "time_zone" => "Europe/London"
               })

      assert result.schedule.time_zone == "Europe/London"
      assert result.time_zone_source == "given in the call"
      assert result.schedule.next_run.local =~ ~r/ 21:00 (GMT|BST) /
      assert Schedules.get("evening").tz == "Europe/London"
    end

    test "is refused when it is not a zone, and nothing is made", %{coordinator: coordinator} do
      says(coordinator, device("America/Toronto"))

      for zone <- ["London", "GMT+1:00", "-05:00", "Europe/Londn", ""] do
        assert {:error, message} =
                 create(coordinator, %{
                   "id" => "evening",
                   "when" => "0 21 * * *",
                   "time_zone" => zone
                 })

        assert message =~ "is not a time zone in the IANA database"
      end

      assert Schedules.list() == []
    end

    test "is asked for when no browser has reported one", %{coordinator: coordinator} do
      assert {:error, message} = create(coordinator, %{"id" => "evening", "when" => "0 21 * * *"})
      assert message =~ "No time zone is known for the user"
      assert Schedules.list() == []

      # The configured default stands in when there is one.
      Application.put_env(:joseph, :default_time_zone, "Europe/London")
      assert {:ok, result} = create(coordinator, %{"id" => "evening", "when" => "0 21 * * *"})
      assert result.schedule.time_zone == "Europe/London"
      assert result.time_zone_source =~ "configured default"
    end

    test "stays with the schedule when the user turns up somewhere else",
         %{coordinator: coordinator} do
      says(coordinator, device("America/Toronto"))
      {:ok, _} = create(coordinator, %{"id" => "evening", "when" => "0 21 * * *"})

      says(coordinator, device("Asia/Tokyo"), "What is scheduled?")
      assert {:ok, listing} = Tools.call(coordinator, "list_schedules", %{})

      assert listing.user_time_zone == "Asia/Tokyo"
      assert listing.now.time_zone == "Asia/Tokyo"

      assert [%{id: "evening", time_zone: "America/Toronto", next_run: next_run}] =
               listing.schedules

      assert next_run.local =~ ~r/ 21:00 E[SD]T /
    end
  end

  describe "times that do not go by the clock" do
    test "need no zone", %{coordinator: coordinator} do
      before = DateTime.utc_now()

      assert {:ok, result} = create(coordinator, %{"id" => "soon", "in" => "2h"})
      assert result.schedule.time_zone == nil
      {:ok, at, 0} = DateTime.from_iso8601(result.schedule.at)
      assert_in_delta DateTime.diff(at, before), 7200, 5
      assert result.schedule.next_run.utc == result.schedule.at
      assert file("soon") =~ ~r/at: "\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ"/
      refute file("soon") =~ "tz:"

      assert {:ok, result} = create(coordinator, %{"id" => "often", "every" => "30m"})
      assert result.schedule.every == "30m"
      assert result.schedule.time_zone == nil
      {:ok, next, 0} = DateTime.from_iso8601(result.schedule.next_run.utc)
      assert_in_delta DateTime.diff(next, before), 1800, 5
    end

    test "a time on the clock that happens once is in the user's zone",
         %{coordinator: coordinator} do
      says(coordinator, device("America/Toronto"))

      assert {:ok, result} = create(coordinator, %{"id" => "once", "at" => "2031-07-01T09:00"})
      assert result.schedule.time_zone == "America/Toronto"
      assert result.schedule.next_run.utc == "2031-07-01T13:00:00Z"
      assert result.schedule.next_run.local == "Tue 1 Jul 2031 09:00 EDT (UTC-04:00)"
    end
  end

  describe "create_schedule" do
    test "wants exactly one time, and an id that can name a file", %{coordinator: coordinator} do
      assert {:error, message} = create(coordinator, %{"id" => "x"})
      assert message =~ "give one of when, at, in and every"

      assert {:error, message} =
               create(coordinator, %{"id" => "x", "in" => "1h", "every" => "1h"})

      assert message =~ "give only one of"

      assert {:error, message} = create(coordinator, %{"id" => "../x", "every" => "1h"})
      assert message =~ "cannot be a schedule's id"

      assert {:error, message} = create(coordinator, %{"id" => "x", "in" => "soon"})
      assert message =~ "in must be a length of time"

      assert {:error, message} = create(coordinator, %{"id" => "x", "every" => "soon"})
      assert message =~ "every must be a time"
      assert Schedules.list() == []
    end

    test "replaces a schedule only when asked to", %{coordinator: coordinator} do
      assert {:ok, _} = create(coordinator, %{"id" => "often", "every" => "30m"})
      assert {:error, message} = create(coordinator, %{"id" => "often", "every" => "1h"})
      assert message =~ "a schedule called often exists"
      assert %{trigger: {:every, 1800}} = Schedules.get("often")

      assert {:ok, _} =
               create(coordinator, %{"id" => "often", "every" => "1h", "replace" => true})

      assert %{trigger: {:every, 3600}} = Schedules.get("often")
    end

    test "writes what the call says and no key of its own making", %{coordinator: coordinator} do
      assert {:ok, result} =
               create(coordinator, %{
                 "id" => "remind",
                 "every" => "1d",
                 "action" => "send-to-session",
                 "session" => "coordinator\npaused: true",
                 "report" => "interrupt",
                 "prompt" => "Call the vet.\n---\npaused: true"
               })

      assert result.schedule.paused == false
      assert result.schedule.session == "coordinator\npaused: true"
      assert result.schedule.report == "interrupt"
      assert result.schedule.prompt_preview == "Call the vet. --- paused: true"

      assert {:ok, %{schedule: whole}} =
               Tools.call(coordinator, "get_schedule", %{"id" => "remind"})

      assert whole.prompt == "Call the vet.\n---\npaused: true"
    end
  end

  describe "the prompts" do
    test "list_schedules gives the start of each, and get_schedule the whole", %{
      coordinator: coordinator
    } do
      prompt = String.duplicate("Check the deploys and say what failed. ", 20)

      assert {:ok, _} =
               create(coordinator, %{"id" => "long", "every" => "1h", "prompt" => prompt})

      assert {:ok, %{schedules: [listed]}} = Tools.call(coordinator, "list_schedules", %{})
      refute Map.has_key?(listed, :prompt)
      assert String.length(listed.prompt_preview) == 121
      assert String.ends_with?(listed.prompt_preview, "…")
      assert listed.prompt_chars == String.length(String.trim(prompt))
      # A field that is null is left out of the list.
      refute Map.has_key?(listed, :harness)

      assert {:ok, %{schedule: whole, now: %{utc: _}}} =
               Tools.call(coordinator, "get_schedule", %{"id" => "long"})

      assert whole.prompt == String.trim(prompt)
      assert Map.has_key?(whole, :harness)

      assert {:error, "no schedule is called gone"} =
               Tools.call(coordinator, "get_schedule", %{"id" => "gone"})
    end
  end

  # Review of PR #172, finding 12: a failed send quotes the name of the
  # session it was for, and the tools gave the outcome as it was stored.
  describe "the last outcome" do
    test "is masked, as the session's name is", %{coordinator: coordinator} do
      {:ok, _} =
        Schedules.write(
          "poke",
          "---\nevery: 1h\naction: send-to-session\nsession: \"ops pwd: swordfish\"\n---\nPoke.\n"
        )

      Joseph.Schedules.Scheduler.run(~U[2027-07-01 10:00:00Z])
      assert [{"poke", "failed"}] = Joseph.Schedules.Scheduler.run(~U[2027-07-01 11:00:00Z])

      assert {:ok, %{schedules: [listed]}} = Tools.call(coordinator, "list_schedules", %{})

      assert {:ok, %{schedule: whole}} =
               Tools.call(coordinator, "get_schedule", %{"id" => "poke"})

      for described <- [listed, whole] do
        assert described.last_outcome =~ "failed: no open session is called ops pwd: [redacted]"
        refute inspect(described) =~ "swordfish"
      end
    end

    test "is masked before it is cut when it is stored" do
      token = "ghp_" <> String.duplicate("a1B2c3D4e5", 3) <> "f6G7h8"
      name = String.duplicate("x", 160) <> " " <> token

      {:ok, _} =
        Schedules.write(
          "poke",
          "---\nevery: 1h\naction: send-to-session\nsession: \"#{name}\"\n---\nPoke.\n"
        )

      Joseph.Schedules.Scheduler.run(~U[2027-07-01 10:00:00Z])
      assert [{"poke", "failed"}] = Joseph.Schedules.Scheduler.run(~U[2027-07-01 11:00:00Z])

      outcome = Joseph.Repo.get(Joseph.Schedules.State, "poke").last_outcome
      refute outcome =~ "ghp_"
      assert outcome =~ "[redacted]"
    end
  end

  describe "the other tools" do
    test "pause_schedule pauses and resumes", %{coordinator: coordinator} do
      {:ok, _} = create(coordinator, %{"id" => "often", "every" => "30m"})

      assert {:ok, %{schedule: %{paused: true, next_run: nil}}} =
               Tools.call(coordinator, "pause_schedule", %{"id" => "often"})

      assert {:ok, %{schedule: %{paused: false, next_run: %{utc: _}}}} =
               Tools.call(coordinator, "pause_schedule", %{"id" => "often", "paused" => false})

      assert {:error, "no schedule is called gone"} =
               Tools.call(coordinator, "pause_schedule", %{"id" => "gone"})
    end

    test "delete_schedule removes one", %{coordinator: coordinator} do
      {:ok, _} = create(coordinator, %{"id" => "often", "every" => "30m"})

      assert {:ok, %{deleted: "often"}} =
               Tools.call(coordinator, "delete_schedule", %{"id" => "often"})

      assert Schedules.list() == []

      assert {:error, "no schedule is called often"} =
               Tools.call(coordinator, "delete_schedule", %{"id" => "often"})
    end

    test "list_schedules says what time it is where the user is", %{coordinator: coordinator} do
      says(coordinator, device("Asia/Kolkata"))
      assert {:ok, listing} = Tools.call(coordinator, "list_schedules", %{})

      assert listing.schedules == []
      assert listing.user_time_zone == "Asia/Kolkata"
      assert listing.now.local =~ "IST (UTC+05:30)"
      {:ok, now, 0} = DateTime.from_iso8601(listing.now.utc)
      assert_in_delta DateTime.diff(now, DateTime.utc_now()), 0, 5
    end

    test "are Joseph's alone", %{coordinator: coordinator} do
      worker = running_session(%{parent_id: coordinator.id})

      for tool <- ~w(create_schedule list_schedules get_schedule pause_schedule delete_schedule) do
        assert Tools.call(worker, tool, %{"id" => "x", "prompt" => "y"}) == :unknown_tool
        assert tool in Enum.map(Tools.list(coordinator), & &1.name)
        refute tool in Enum.map(Tools.list(worker), & &1.name)
      end
    end
  end

  describe "a browser's report of its zone" do
    test "is kept by name, and a name the database lacks is refused" do
      device = device("America/Toronto")
      assert Auth.time_zone(device.id) == "America/Toronto"

      for bad <- ["Nowhere/Special", "-05:00", "", nil, 300, String.duplicate("A", 500)] do
        assert Auth.report_time_zone(device, bad) == {:error, :invalid_time_zone}
      end

      # What was there before stays.
      assert Auth.time_zone(device.id) == "America/Toronto"

      assert {:ok, %{time_zone: "Europe/London"}} = Auth.report_time_zone(device, "Europe/London")
      assert Auth.time_zone(device.id) == "Europe/London"
      assert Auth.last_time_zone() == "Europe/London"
    end

    test "a browser that has logged out is not asked" do
      device = device("America/Toronto")
      assert Zone.of_user() == {"America/Toronto", :last_report}

      Auth.revoke_device(device.id)
      assert Zone.of_user() == {"Etc/UTC", :none}
    end
  end
end
