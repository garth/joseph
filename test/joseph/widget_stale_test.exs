defmodule Joseph.WidgetStaleTest do
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Sessions
  alias Joseph.Widgets
  alias Joseph.Widgets.Stale

  @spec_json %{
    "title" => "Calories today",
    "stale_after" => "2h",
    "data" => %{"values" => %{"eaten" => "number"}},
    "body" => %{"type" => "stat", "value" => %{"$value" => "eaten"}}
  }

  @t0 ~U[2026-12-12 08:00:00Z]

  setup do
    stop_sessions_on_exit()
    root = Path.join(System.tmp_dir!(), "joseph-stale-#{System.unique_integer([:positive])}")
    Application.put_env(:joseph, :vault_folders, widgets: Path.join(root, "widgets"))

    on_exit(fn ->
      Application.delete_env(:joseph, :vault_folders)
      File.rm_rf!(root)
    end)

    {:ok, _} =
      Widgets.create("calories", @spec_json,
        notes: "Fed by the schedule calories-refresh, from the food diary.",
        now: @t0
      )

    {:ok, _} = Widgets.set_data("calories", %{"eaten" => 900}, by: "joseph", now: @t0)
    :ok
  end

  defp later(minutes), do: DateTime.add(@t0, minutes * 60)

  defp reports(joseph) do
    joseph.id
    |> Sessions.list_inputs()
    |> Enum.map(&{&1, Jason.decode!(&1.body)})
    |> Enum.filter(fn {_input, body} -> body["type"] == "widget_stale" end)
  end

  test "Joseph hears once when a widget goes stale, with its notes" do
    joseph = running_session(%{kind: "coordinator", name: "coordinator"})

    assert Stale.check(later(60)) == []
    assert Stale.check(later(121)) == ["calories"]

    assert [{input, report}] = reports(joseph)
    assert input.sender == "widget/calories"
    assert report["widget"] == %{"id" => "calories", "title" => "Calories today"}
    assert report["payload"]["stale_after"] == "2h"
    assert report["payload"]["updated_at"] == "2026-12-12T08:00:00Z"
    assert report["payload"]["updated_by"] == "joseph"
    assert report["payload"]["stale_for_seconds"] == 121 * 60
    assert report["payload"]["notes"] =~ "calories-refresh"
    assert report["payload"]["fed_by"] == nil
    assert report["payload"]["message"] =~ "only report until new data arrives"

    # Not again while the episode lasts, nor after a restart of the check.
    assert Stale.check(later(180)) == []
    assert Stale.check(later(600)) == []
    assert length(reports(joseph)) == 1
  end

  test "new data ends the episode, and going stale again is a new one" do
    joseph = running_session(%{kind: "coordinator", name: "coordinator"})

    assert Stale.check(later(130)) == ["calories"]

    {:ok, _} = Widgets.set_data("calories", %{"eaten" => 1400}, now: later(200))
    assert Stale.check(later(201)) == []
    assert Repo.get(Joseph.Preferences.Preference, "widgets.stale:calories") == nil

    assert Stale.check(later(330)) == ["calories"]
    assert [{_, first}, {_, second}] = reports(joseph)
    assert first["payload"]["updated_at"] == "2026-12-12T08:00:00Z"
    assert second["payload"]["updated_at"] == "2026-12-12T11:20:00Z"
  end

  test "new data that goes stale before a check is still a new episode" do
    joseph = running_session(%{kind: "coordinator", name: "coordinator"})

    assert Stale.check(later(130)) == ["calories"]
    {:ok, _} = Widgets.set_data("calories", %{"eaten" => 1400}, now: later(140))
    assert Stale.check(later(400)) == ["calories"]
    assert length(reports(joseph)) == 2
  end

  test "with no open session for Joseph nothing is sent or kept, until there is one" do
    assert Stale.check(later(130)) == []
    assert Repo.get(Joseph.Preferences.Preference, "widgets.stale:calories") == nil

    joseph = running_session(%{kind: "coordinator", name: "coordinator"})
    assert Stale.check(later(131)) == ["calories"]
    assert length(reports(joseph)) == 1
  end

  test "the report names the feeder schedule from fed_by in the widget's front matter" do
    joseph = running_session(%{kind: "coordinator", name: "coordinator"})
    {:ok, _} = Widgets.create("weight", @spec_json, fed_by: "weight-refresh", now: @t0)
    {:ok, _} = Widgets.set_data("weight", %{"eaten" => 1}, now: @t0)

    assert File.read!(Path.join(Widgets.dir(), "weight/widget.md")) =~
             "fed_by: weight-refresh"

    assert Stale.check(later(121)) |> Enum.sort() == ["calories", "weight"]
    by_id = Map.new(reports(joseph), fn {_, r} -> {r["widget"]["id"], r} end)
    assert by_id["weight"]["payload"]["fed_by"] == "weight-refresh"
    assert by_id["calories"]["payload"]["fed_by"] == nil
  end

  test "a widget with no stale_after, or no data yet, is never stale" do
    joseph = running_session(%{kind: "coordinator", name: "coordinator"})
    {:ok, _} = Widgets.create("fresh", Map.delete(@spec_json, "stale_after"), now: @t0)
    {:ok, _} = Widgets.set_data("fresh", %{"eaten" => 1}, now: @t0)
    {:ok, _} = Widgets.create("empty", @spec_json, now: @t0)

    assert Stale.check(later(10_000)) == ["calories"]
    assert [{_, %{"widget" => %{"id" => "calories"}}}] = reports(joseph)
  end

  test "a deleted widget's episode is forgotten" do
    running_session(%{kind: "coordinator", name: "coordinator"})
    assert Stale.check(later(130)) == ["calories"]
    {:ok, _} = Widgets.delete("calories")
    assert Stale.check(later(131)) == []
    assert Repo.get(Joseph.Preferences.Preference, "widgets.stale:calories") == nil
  end

  test "Joseph's instructions say what a widget_stale report is for" do
    assert Joseph.Coordinator.widgets() =~ "widget_stale"
  end
end
