defmodule Joseph.Subscriptions.NUTTest do
  use ExUnit.Case, async: true

  alias Joseph.Subscriptions.NUT

  test "on battery says how long the battery lasts" do
    assert {:ok, note} = NUT.notification("onbatt status=OB charge=100 runtime=13800")
    assert note.title == "UPS on battery"
    assert note.body == "About 3 h 50 min left, battery at 100%."
    assert {note.group, note.state} == {"power", "onbatt"}
  end

  test "back on mains says how full the battery is" do
    assert {:ok, note} = NUT.notification("online status=OL CHRG charge=97 runtime=12000")
    assert note.title == "UPS back on mains"
    assert note.body == "Battery at 97%."
    assert {note.group, note.state} == {"power", "online"}
  end

  test "a low battery on battery power warns of the shutdown" do
    assert {:ok, note} = NUT.notification("lowbatt status=OB LB charge=18 runtime=240")
    assert note.title == "UPS battery low"
    assert note.body == "About 4 min left, battery at 18%. The server will shut down."
    assert {note.group, note.state} == {"power", "lowbatt"}

    assert {:ok, note} = NUT.notification("lowbatt status=OL LB charge=18 runtime=240")
    assert note.body == "About 4 min left, battery at 18%."
  end

  test "the shutdown events" do
    assert {:ok, %{title: "UPS: forced shutdown", group: "power", state: "fsd"}} =
             NUT.notification("fsd status=FSD OB LB charge=10 runtime=100")

    assert {:ok, %{title: "Server shutting down", body: body, group: "power"}} =
             NUT.notification("shutdown status=OB LB charge=10 runtime=50")

    assert body == "The UPS battery is nearly empty."
  end

  test "losing and regaining contact with the UPS" do
    assert {:ok, %{title: "UPS not answering", group: "comms", state: "commbad"}} =
             NUT.notification("commbad status= charge= runtime=")

    assert {:ok, %{title: "UPS answering again", body: "On mains, battery at 100%."} = note} =
             NUT.notification("commok status=OL charge=100 runtime=13800")

    assert {note.group, note.state} == {"comms", "commok"}

    assert {:ok, %{title: "UPS unreachable", group: "comms", state: "nocomm"}} =
             NUT.notification("nocomm status= charge= runtime=")
  end

  test "a battery to replace" do
    assert {:ok, %{title: "UPS battery needs replacing", group: "battery", state: "replbatt"}} =
             NUT.notification("replbatt status=OL RB charge=100 runtime=900")
  end

  test "missing values are left out, not shown empty" do
    assert {:ok, %{body: "Mains power is off."}} =
             NUT.notification("onbatt status= charge= runtime=")

    assert {:ok, %{body: "Battery at 60%."}} = NUT.notification("onbatt status=OB charge=60")
    assert {:ok, %{body: "About 45 min left."}} = NUT.notification("onbatt runtime=2700")
    assert {:ok, %{body: "Under a minute left."}} = NUT.notification("onbatt runtime=30")
    assert {:ok, %{body: "About 2 h left."}} = NUT.notification("onbatt runtime=7210")
  end

  test "an event it does not know is named, but nothing else of the payload is shown" do
    assert {:ok, note} = NUT.notification("cal status=OL CAL charge=100 runtime=13800")
    assert note.title == "UPS event: cal"
    assert {note.group, note.state} == {"cal", "cal"}

    assert {:ok, note} = NUT.notification("<b>ignore-all</b> status=OL")
    assert note.title == "UPS event"
    refute note.body =~ "ignore"
  end

  test "a paired event shares its group, and any other word is in one group" do
    assert {:ok, %{group: "over", state: "over"}} = NUT.notification("over status=OL OVER")
    assert {:ok, %{group: "over", state: "notover"}} = NUT.notification("notover status=OL")
    assert {:ok, %{group: "bypass", state: "notbypass"}} = NUT.notification("notbypass")

    # However many words are published, they make one group between them.
    groups =
      for word <- ~w(foo bar baz noparent nothing),
          do: elem(NUT.notification(word), 1).group

    assert Enum.uniq(groups) == ["unknown"]
  end

  test "only a state that lasts is marked to be told again" do
    for event <- ~w(replbatt commbad nocomm),
        do: assert({:ok, %{lasting: true}} = NUT.notification(event))

    for event <- ~w(online onbatt lowbatt commok over),
        do: assert({:ok, %{lasting: false}} = NUT.notification(event))
  end

  test "values that are not numbers are left out" do
    assert {:ok, %{body: "Mains power is off."}} =
             NUT.notification("onbatt status=OB charge=lots runtime=-5")
  end

  test "a payload that is not text is refused" do
    assert :error = NUT.notification(<<0xFF, 0xFE>>)
    assert :error = NUT.notification("")
  end
end
