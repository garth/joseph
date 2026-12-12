defmodule JosephWeb.SettingsLiveTest do
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Joseph.Auth

  defp submit(view, params) do
    view |> form("#password-form", password: params) |> render_submit()
  end

  test "the progress setting is shown and saved", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/settings")
    assert has_element?(view, "#progress-important input[checked]")
    refute has_element?(view, "#progress-all input[checked]")

    view |> form("#progress-form", progress: %{level: "all"}) |> render_submit()
    assert Joseph.Preferences.progress() == "all"
    assert has_element?(view, "#progress-all input[checked]")

    view |> form("#progress-form", progress: %{level: "off"}) |> render_submit()
    assert Joseph.Preferences.progress() == "off"
    assert has_element?(view, "#progress-off input[checked]")
  end

  test "the days an archived task's files are kept are shown and saved", %{conn: conn} do
    # Tests configure 0 days when nothing is chosen.
    {:ok, view, _html} = live(conn, ~p"/settings")
    assert has_element?(view, "#archive-days[value='0'][min='0'][max='365']")
    # The days are not a promise: the disk running short of space cuts them short.
    assert has_element?(view, "#archive", "runs short of space")

    view |> form("#archive-form", archive: %{days: "14"}) |> render_submit()
    assert Joseph.Preferences.archive_days() == 14
    assert has_element?(view, "#archive-days[value='14']")

    for bad <- ["366", "-1", "1.5", "soon"] do
      html = view |> form("#archive-form", archive: %{days: bad}) |> render_submit()
      assert html =~ "Give a whole number of days from 0 to 365."
      assert Joseph.Preferences.archive_days() == 14
    end

    view |> form("#archive-form", archive: %{days: "0"}) |> render_submit()
    assert Joseph.Preferences.archive_days() == 0
  end

  test "a browser that logged in with a link sets a password without giving one",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/settings")
    assert has_element?(view, "#password-state", "No password is set")
    refute has_element?(view, "#password-current")

    submit(view, %{password: "short", confirmation: "short"})
    assert has_element?(view, "#password-error", "at least 10 characters")

    submit(view, %{password: "correct horse battery", confirmation: "correct horse"})
    assert has_element?(view, "#password-error", "not the same")
    refute Auth.password_set?()

    submit(view, %{password: "correct horse battery", confirmation: "correct horse battery"})
    assert has_element?(view, "#password-state", "A password is set")
    assert Auth.password_valid?("correct horse battery")

    # It logged in with a link, so it can still change it freely.
    refute has_element?(view, "#password-current")
  end

  test "a browser that logged in with the password has to give it again", %{conn: conn} do
    {conn, _device} = log_in(conn, "password")
    {:ok, view, _html} = live(conn, ~p"/settings")
    assert has_element?(view, "#password-current")

    submit(view, %{
      current: "wrong",
      password: "another password",
      confirmation: "another password"
    })

    assert has_element?(view, "#password-error", "current password is not right")
    assert Auth.password_valid?("correct horse battery")

    submit(view, %{
      current: "correct horse battery",
      password: "another password",
      confirmation: "another password"
    })

    assert Auth.password_valid?("another password")
  end

  test "wrong current passwords are held off like wrong logins", %{conn: conn} do
    {conn, _device} = log_in(conn, "password")
    {:ok, view, _html} = live(conn, ~p"/settings")
    params = %{current: "wrong", password: "another password", confirmation: "another password"}

    for _ <- 1..5, do: submit(view, params)
    submit(view, %{params | current: "correct horse battery"})

    assert has_element?(view, "#password-error", "Too many wrong passwords")
    assert Auth.password_valid?("correct horse battery")
  end

  test "a throttle that does not answer gets a message, not a crash", %{conn: conn} do
    {conn, _device} = log_in(conn, "password")
    {:ok, view, _html} = live(conn, ~p"/settings")
    Joseph.ThrottleHelpers.stop_throttle_answering()

    submit(view, %{
      current: "correct horse battery",
      password: "another password",
      confirmation: "another password"
    })

    assert has_element?(view, "#password-error", "Try again shortly")
    assert Auth.password_valid?("correct horse battery")
  end

  test "the password can be removed", %{conn: conn} do
    :ok = Auth.set_password("correct horse battery")
    {:ok, view, _html} = live(conn, ~p"/settings")

    view |> form("#password-form") |> render_submit(%{remove: "true"})

    refute Auth.password_set?()
    assert has_element?(view, "#password-state", "No password is set")
    refute has_element?(view, "#password-remove")
  end

  describe "model and effort" do
    alias Joseph.Preferences

    setup do
      Joseph.SessionHelpers.stop_sessions_on_exit()
      on_exit(fn -> File.rm_rf!(Joseph.Paths.get(:config)) end)
      :ok
    end

    defp save(view, scope, params) do
      view |> form("##{scope}-form", agent: params) |> render_submit()
    end

    test "offers what the harness takes, for Joseph and for session agents",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")

      for scope <- ~w(coordinator tasks) do
        {:ok, options} = Joseph.Harness.options("claude-code")

        for model <- options.models do
          assert has_element?(view, ~s(##{scope}-model option[value="#{model}"]))
        end

        for effort <- options.efforts do
          assert has_element?(view, ~s(##{scope}-effort option[value="#{effort}"]))
        end

        assert has_element?(view, ~s(##{scope}-model option[value=""][selected]), "the harness")
        assert has_element?(view, ~s(##{scope}-effort option[value=""][selected]), "the harness")
        refute has_element?(view, "##{scope}-clear")
      end

      assert has_element?(view, "#coordinator-form h3", "Joseph")
      assert has_element?(view, "#agents", "does not override a request or a rule")
      assert has_element?(view, "#coordinator-note", "next conversation")
      assert has_element?(view, "#tasks-note", "next task")
      assert has_element?(view, "#tasks-note", "already running are not changed")
    end

    test "the default entry says what AGENTS.md gives", %{conn: conn} do
      File.mkdir_p!(Joseph.Paths.get(:config))

      File.write!(
        Joseph.Policy.path(),
        "---\ndelegation:\n  default_model: sonnet\ncoordinator:\n  effort: high\n---\n"
      )

      {:ok, view, _html} = live(conn, ~p"/settings")

      assert has_element?(view, ~s(#tasks-model option[value=""]), "sonnet, from AGENTS.md")
      assert has_element?(view, ~s(#tasks-effort option[value=""]), "the harness chooses")
      assert has_element?(view, ~s(#coordinator-effort option[value=""]), "high, from AGENTS.md")
    end

    test "saves a choice, shows it again and clears it", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")

      save(view, "tasks", %{model: "haiku", effort: "medium"})
      assert Preferences.get(:tasks) == %{model: "haiku", effort: "medium"}
      assert Preferences.get(:coordinator) == %{model: nil, effort: nil}
      assert render(view) =~ "applies from the next task"

      save(view, "coordinator", %{model: "opus", effort: ""})
      assert Preferences.get(:coordinator) == %{model: "opus", effort: nil}
      assert render(view) =~ "applies from the next conversation"

      # A page opened afresh shows what was saved.
      {:ok, view, _html} = live(conn, ~p"/settings")
      assert has_element?(view, ~s(#tasks-model option[value="haiku"][selected]))
      assert has_element?(view, ~s(#tasks-effort option[value="medium"][selected]))
      assert has_element?(view, ~s(#coordinator-model option[value="opus"][selected]))

      view |> form("#tasks-form") |> render_submit(%{clear: "true"})
      assert Preferences.get(:tasks) == %{model: nil, effort: nil}
      assert Preferences.get(:coordinator) == %{model: "opus", effort: nil}
      refute has_element?(view, "#tasks-clear")

      save(view, "coordinator", %{model: "", effort: ""})
      assert Preferences.get(:coordinator) == %{model: nil, effort: nil}
    end

    test "with one harness there is no choice of harness", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      refute has_element?(view, "#tasks-harness")
      assert has_element?(view, "#agents h2", "Model and effort")
    end

    test "with two harnesses, each keeps its own model and effort", %{conn: conn} do
      harnesses = Application.get_env(:joseph, :harnesses)
      Application.put_env(:joseph, :harnesses, Map.put(harnesses, "bare", Joseph.Harness.Bare))
      on_exit(fn -> Application.put_env(:joseph, :harnesses, harnesses) end)

      {:ok, view, _html} = live(conn, ~p"/settings")
      assert has_element?(view, "#agents h2", "Harness, model and effort")

      assert has_element?(
               view,
               ~s(#tasks-harness option[value="claude-code"][selected]),
               "from AGENTS.md"
             )

      save(view, "tasks", %{harness: "claude-code", model: "haiku", effort: "low"})
      assert Preferences.get(:tasks) == %{model: "haiku", effort: "low"}

      # The other harness takes neither, and choosing it says so.
      view |> form("#tasks-form", agent: %{harness: "bare"}) |> render_change()
      assert has_element?(view, "#tasks-none", "takes neither")
      refute has_element?(view, "#tasks-model")

      save(view, "tasks", %{harness: "bare"})
      assert {:ok, %{default_harness: "bare", default_model: nil}} = Preferences.policy()
      assert has_element?(view, ~s(#tasks-harness option[value="bare"][selected]))

      # Back on Claude Code, what was saved for it is there again.
      view |> form("#tasks-form", agent: %{harness: "claude-code"}) |> render_change()
      assert has_element?(view, ~s(#tasks-model option[value="haiku"][selected]))
      save(view, "tasks", %{harness: "claude-code", model: "haiku", effort: "low"})

      assert {:ok, %{default_harness: "claude-code", default_model: "haiku"}} =
               Preferences.policy()

      assert {:ok, %{chosen_harness: nil}} = Preferences.describe(:tasks)

      # Joseph's harness is its own.
      assert has_element?(view, ~s(#coordinator-harness option[value="claude-code"][selected]))
    end

    test "takes a full model name, and says what is wrong with one it cannot take",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")
      refute has_element?(view, "#tasks-model-name")

      view |> form("#tasks-form", agent: %{model: "~other"}) |> render_change()
      assert has_element?(view, "#tasks-model-name")

      save(view, "tasks", %{model: "~other", model_name: "  "})
      assert has_element?(view, "#tasks-error", "full name")

      save(view, "tasks", %{model: "~other", model_name: "gpt-9"})
      assert has_element?(view, "#tasks-error", "has no model called gpt-9")
      assert has_element?(view, "#tasks-error", "fable, opus, sonnet, haiku")
      # What was typed is still there to put right.
      assert has_element?(view, ~s(#tasks-model-name[value="gpt-9"]))
      assert Preferences.get(:tasks) == %{model: nil, effort: nil}

      save(view, "tasks", %{model: "~other", model_name: "claude-opus-5-5", effort: "high"})
      refute has_element?(view, "#tasks-error")
      assert Preferences.get(:tasks) == %{model: "claude-opus-5-5", effort: "high"}
      assert has_element?(view, ~s(#tasks-model option[value="~other"][selected]))
      assert has_element?(view, ~s(#tasks-model-name[value="claude-opus-5-5"]))
    end

    test "the next task and the next conversation use what was saved", %{conn: conn} do
      {:ok, first} = Joseph.Coordinator.ensure_started()
      {:ok, view, _html} = live(conn, ~p"/settings")
      assert has_element?(view, "#coordinator-state", "the harness's own choice of model")

      save(view, "tasks", %{model: "sonnet", effort: "low"})
      save(view, "coordinator", %{model: "opus", effort: "max"})

      assert {:ok, %{model: "sonnet", effort: "low"}} =
               Joseph.Tasks.start_task(first, %{brief: "a"})

      # The conversation in progress is as it was, and the page says so.
      assert %{model: nil, effort: nil} = Joseph.Sessions.get_session(first.id)
      assert has_element?(view, "#coordinator-state", "the harness's own choice of model")

      {:ok, dashboard, _html} = live(conn, ~p"/")
      dashboard |> element("#new-conversation") |> render_click()

      assert %{model: "opus", effort: "max"} = Joseph.Sessions.coordinator()
    end

    test "says so when AGENTS.md cannot be read", %{conn: conn} do
      File.mkdir_p!(Joseph.Paths.get(:config))
      File.write!(Joseph.Policy.path(), "---\ndelegation:\n  when_busy: panic\n---\n")

      {:ok, view, _html} = live(conn, ~p"/settings")
      assert has_element?(view, "#agents-error", "AGENTS.md")
      refute has_element?(view, "#tasks-form")
    end
  end

  test "notifications follow what the browser reports", %{conn: conn, device: device} do
    {:ok, view, _html} = live(conn, ~p"/settings")
    assert has_element?(view, "#notifications[phx-hook=Notifications]")
    refute has_element?(view, "#push-enable")

    render_hook(view, "push_state", %{state: "insecure"})
    assert has_element?(view, "#push-state", "HTTPS")
    refute has_element?(view, "#push-enable")

    # The Android app's WebView has no Web Push.
    render_hook(view, "push_state", %{state: "app"})
    assert has_element?(view, "#push-state", "Android app")
    refute has_element?(view, "#push-enable")

    render_hook(view, "push_state", %{state: "off"})
    view |> element("#push-enable") |> render_click()
    assert_push_event view, "push:enable", %{key: key}
    assert key == Joseph.Push.public_key()

    {public, _private} = Joseph.Push.Message.generate_key()

    render_hook(view, "push_subscribed", %{
      endpoint: "https://push.example/abc",
      keys: %{
        p256dh: Joseph.Push.Message.b64(public),
        auth: Joseph.Push.Message.b64(:crypto.strong_rand_bytes(16))
      }
    })

    assert Joseph.Push.subscribed?(device)
    assert has_element?(view, "#push-test")

    Req.Test.stub(Joseph.Push, &Plug.Conn.send_resp(&1, 201, ""))
    Req.Test.allow(Joseph.Push, self(), view.pid)
    view |> element("#push-test") |> render_click()
    assert render(view) =~ "Sent."

    view |> element("#push-disable") |> render_click()
    assert_push_event view, "push:disable", %{}
    render_hook(view, "push_unsubscribed", %{})
    refute Joseph.Push.subscribed?(device)
    assert has_element?(view, "#push-enable")
  end

  test "lists the logged-in browsers and logs another one out", %{conn: conn, device: device} do
    {_other_conn, other} = log_in(build_conn())
    {:ok, view, _html} = live(conn, ~p"/settings")

    assert has_element?(view, "#device-#{device.id}", "this browser")
    refute has_element?(view, "#revoke-#{device.id}")
    # Logging out this browser is here, and nowhere in the page header.
    assert has_element?(
             view,
             ~s(#device-#{device.id} a#logout[href="/logout"][data-method="delete"])
           )

    refute has_element?(view, "#nav-logout")
    assert has_element?(view, ~s(a#nav-settings[href="/settings"]))
    assert has_element?(view, ~s(a#nav-home[href="/"]))

    view |> element("#revoke-#{other.id}") |> render_click()

    refute has_element?(view, "#device-#{other.id}")
    assert [%{id: id}] = Auth.list_devices()
    assert id == device.id
  end

  test "actions record the device that made them", %{conn: conn, device: device} do
    {:ok, coordinator} = Joseph.Coordinator.ensure_started()
    {:ok, view, _html} = live(conn, ~p"/")

    view |> form("#message-form", message: %{body: "hello"}) |> render_submit()

    assert [%{device: device_id}] = Joseph.Sessions.list_inputs(coordinator.id)
    assert device_id == device.id
  end

  test "ends with a link to the server status page", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/settings")

    assert has_element?(
             view,
             "#server-status-section:last-child #settings-server-status[href='/dashboard/live']",
             "Server status"
           )
  end

  @tag :logged_out
  test "needs a logged-in browser", %{conn: conn} do
    assert {:error, {:redirect, %{to: "/login"}}} = live(conn, ~p"/settings")
  end
end
