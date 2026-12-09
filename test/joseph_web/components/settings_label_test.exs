defmodule JosephWeb.SettingsLabelTest do
  use ExUnit.Case, async: true

  import JosephWeb.JosephComponents, only: [short_model: 1, short_settings_label: 1]

  describe "short_model/1" do
    test "gives each family and its version" do
      assert short_model("claude-opus-5-5") == "opus 5.5"
      assert short_model("claude-fable-5-2") == "fable 5.2"
      assert short_model("claude-sonnet-5-5") == "sonnet 5.5"
      assert short_model("claude-haiku-5-5") == "haiku 5.5"
    end

    test "drops a date or other suffix" do
      assert short_model("claude-opus-5-5-20261101") == "opus 5.5"
      assert short_model("claude-opus-5-5[1m]") == "opus 5.5"
      assert short_model("claude-opus-4-20250514") == "opus 4"
    end

    test "leaves an alias or an unknown name as it is" do
      assert short_model("opus") == "opus"
      assert short_model("gpt-9") == "gpt-9"
      assert short_model("claude-3-5-sonnet-20241022") == "claude-3-5-sonnet-20241022"
    end

    test "has nothing for nil or default" do
      assert short_model(nil) == nil
      assert short_model("default") == nil
    end
  end

  describe "short_settings_label/1" do
    defp session(fields) do
      Map.merge(
        %{model: nil, effort: nil, model_in_use: nil, effort_in_use: nil},
        Map.new(fields)
      )
    end

    test "prefers what is in use" do
      assert short_settings_label(
               session(
                 model: "opus",
                 effort: "high",
                 model_in_use: "claude-opus-5-5",
                 effort_in_use: "medium"
               )
             ) == "opus 5.5 · medium"
    end

    test "falls back to what the session was launched with" do
      assert short_settings_label(session(model: "opus", effort: "high")) == "opus · high"

      assert short_settings_label(session(model: "claude-fable-5-2", effort: "high")) ==
               "fable 5.2 · high"
    end

    test "leaves out a part that is not known" do
      assert short_settings_label(session(model_in_use: "claude-fable-5-2")) == "fable 5.2"
      assert short_settings_label(session(effort: "default", effort_in_use: "low")) == "low"
      assert short_settings_label(session(model: "default", effort: "medium")) == "medium"
    end

    test "is nil when nothing is known" do
      assert short_settings_label(session([])) == nil
      assert short_settings_label(session(model: "default", effort: "default")) == nil
    end
  end
end
