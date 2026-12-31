defmodule JosephWeb.SettingsPanelTest do
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest
  import JosephWeb.OverlayHelpers, only: [found?: 3, text: 3, push_to: 4]

  alias Joseph.Auth

  # The settings overlay, opened over the dashboard by its address. Its
  # forms are in a portal, which LiveViewTest's form/3 cannot reach, so
  # each is sent as the event the form sends, with the params it sends.
  defp open_settings(conn, path \\ ~p"/?settings=1") do
    {:ok, view, _html} = live(conn, path)
    render(view)
    assert found?(view, "settings", "#settings-panel")
    view
  end

  defp has?(view, selector), do: found?(view, "settings", selector)

  defp has?(view, selector, words) do
    has?(view, selector) and text(view, "settings", selector) =~ words
  end

  defp send_event(view, event, params \\ %{}) do
    push_to(view, "#settings-menu", event, params)
    render(view)
  end

  defp submit(view, params), do: send_event(view, "set_password", %{"password" => params})

  test "the progress setting is shown and saved", %{conn: conn} do
    view = open_settings(conn)
    assert has?(view, "#progress-important input[checked]")
    refute has?(view, "#progress-all input[checked]")

    send_event(view, "progress_save", %{"progress" => %{"level" => "all"}})
    assert Joseph.Preferences.progress() == "all"
    assert has?(view, "#progress-all input[checked]")

    send_event(view, "progress_save", %{"progress" => %{"level" => "off"}})
    assert Joseph.Preferences.progress() == "off"
    assert has?(view, "#progress-off input[checked]")
  end

  # The choice is kept in the browser, so the server draws the box unticked
  # and leaves the section to its hook (assets/js/wake_lock.js).
  test "keeping the screen on is offered for this device, unticked", %{conn: conn} do
    view = open_settings(conn)

    assert has?(view, "#screen[phx-hook='KeepScreenOnSetting'][phx-update='ignore']")
    assert has?(view, "#screen label", "Keep the screen on while Joseph is open")
    assert has?(view, "#keep-screen-on[type='checkbox'][aria-describedby='keep-screen-on-state']")
    refute has?(view, "#keep-screen-on[checked]")
    assert has?(view, "#keep-screen-on-state[role='status']")
  end

  test "the days an archived task's files are kept are shown and saved", %{conn: conn} do
    # Tests configure 0 days when nothing is chosen.
    view = open_settings(conn)
    assert has?(view, "#archive-days[value='0'][min='0'][max='365']")
    # The days are not a promise: the disk running short of space cuts them short.
    assert has?(view, "#archive", "runs short of space")

    send_event(view, "archive_save", %{"archive" => %{"days" => "14"}})
    assert Joseph.Preferences.archive_days() == 14
    assert has?(view, "#archive-days[value='14']")

    for bad <- ["366", "-1", "1.5", "soon"] do
      send_event(view, "archive_save", %{"archive" => %{"days" => bad}})
      assert has?(view, "#archive-form", "Give a whole number of days from 0 to 365.")
      assert Joseph.Preferences.archive_days() == 14
    end

    send_event(view, "archive_save", %{"archive" => %{"days" => "0"}})
    assert Joseph.Preferences.archive_days() == 0
  end

  test "the days after which a finished task is archived are shown and saved", %{conn: conn} do
    view = open_settings(conn)
    assert has?(view, "#archive-after-days[value='14'][min='0'][max='365']")
    # Archiving starts the days the files are kept for, and the text says so.
    assert has?(view, "#archive", "Archiving starts the days above")

    send_event(view, "archive_after_save", %{"archive_after" => %{"days" => "30"}})
    assert Joseph.Preferences.archive_after_days() == 30
    assert has?(view, "#archive-after-days[value='30']")

    for bad <- ["366", "-1", "1.5", "soon"] do
      send_event(view, "archive_after_save", %{"archive_after" => %{"days" => bad}})
      assert has?(view, "#archive-after-form", "Give a whole number of days from 0 to 365.")
      assert Joseph.Preferences.archive_after_days() == 30
    end

    send_event(view, "archive_after_save", %{"archive_after" => %{"days" => "0"}})
    assert Joseph.Preferences.archive_after_days() == 0
    # The other setting is as it was.
    assert has?(view, "#archive-days[value='0']")
  end

  test "a browser that logged in with a link sets a password without giving one",
       %{conn: conn} do
    view = open_settings(conn)
    assert has?(view, "#password-state", "No password is set")
    refute has?(view, "#password-current")

    submit(view, %{password: "short", confirmation: "short"})
    assert has?(view, "#password-error", "at least 10 characters")

    submit(view, %{password: "correct horse battery", confirmation: "correct horse"})
    assert has?(view, "#password-error", "not the same")
    refute Auth.password_set?()

    submit(view, %{password: "correct horse battery", confirmation: "correct horse battery"})
    assert has?(view, "#password-state", "A password is set")
    assert Auth.password_valid?("correct horse battery")

    # It logged in with a link, so it can still change it freely.
    refute has?(view, "#password-current")
  end

  test "a browser that logged in with the password has to give it again", %{conn: conn} do
    {conn, _device} = log_in(conn, "password")
    view = open_settings(conn)
    assert has?(view, "#password-current")

    submit(view, %{
      current: "wrong",
      password: "another password",
      confirmation: "another password"
    })

    assert has?(view, "#password-error", "current password is not right")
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
    view = open_settings(conn)
    params = %{current: "wrong", password: "another password", confirmation: "another password"}

    for _ <- 1..5, do: submit(view, params)
    submit(view, %{params | current: "correct horse battery"})

    assert has?(view, "#password-error", "Too many wrong passwords")
    assert Auth.password_valid?("correct horse battery")
  end

  test "a throttle that does not answer gets a message, not a crash", %{conn: conn} do
    {conn, _device} = log_in(conn, "password")
    view = open_settings(conn)
    Joseph.ThrottleHelpers.stop_throttle_answering()

    submit(view, %{
      current: "correct horse battery",
      password: "another password",
      confirmation: "another password"
    })

    assert has?(view, "#password-error", "Try again shortly")
    assert Auth.password_valid?("correct horse battery")
  end

  test "the password can be removed", %{conn: conn} do
    :ok = Auth.set_password("correct horse battery")
    view = open_settings(conn)

    send_event(view, "set_password", %{"password" => %{}, "remove" => "true"})

    refute Auth.password_set?()
    assert has?(view, "#password-state", "No password is set")
    refute has?(view, "#password-remove")
  end

  describe "model and effort" do
    alias Joseph.Preferences

    setup do
      Joseph.SessionHelpers.stop_sessions_on_exit()
      on_exit(fn -> File.rm_rf!(Joseph.Paths.get(:config)) end)
      :ok
    end

    defp save(view, scope, params, extra \\ %{}) do
      agent = Map.put(params, :scope, "settings-#{scope}")
      send_event(view, "agent_save", Map.put(extra, "agent", agent))
    end

    defp change(view, scope, params) do
      send_event(view, "agent_change", %{"agent" => Map.put(params, :scope, "settings-#{scope}")})
    end

    test "offers what the harness takes, for Joseph and for session agents",
         %{conn: conn} do
      view = open_settings(conn)

      for scope <- ~w(coordinator tasks) do
        {:ok, options} = Joseph.Harness.options("claude-code")

        for model <- options.models do
          assert has?(view, ~s(#settings-#{scope}-model option[value="#{model}"]))
        end

        for effort <- options.efforts do
          assert has?(view, ~s(#settings-#{scope}-effort option[value="#{effort}"]))
        end

        assert has?(view, ~s(#settings-#{scope}-model option[value=""][selected]), "the harness")
        assert has?(view, ~s(#settings-#{scope}-effort option[value=""][selected]), "the harness")
        refute has?(view, "#settings-#{scope}-clear")
      end

      assert has?(view, "#settings-coordinator-form h3", "Joseph")
      assert has?(view, "#agents", "does not override a request or a rule")
      assert has?(view, "#settings-coordinator-note", "next conversation")
      assert has?(view, "#settings-tasks-note", "next task")
      assert has?(view, "#settings-tasks-note", "already running are not changed")
    end

    test "the default entry says what AGENTS.md gives", %{conn: conn} do
      File.mkdir_p!(Joseph.Paths.get(:config))

      File.write!(
        Joseph.Policy.path(),
        "---\ndelegation:\n  default_model: sonnet\ncoordinator:\n  effort: high\n---\n"
      )

      view = open_settings(conn)

      assert has?(view, ~s(#settings-tasks-model option[value=""]), "sonnet, from AGENTS.md")
      assert has?(view, ~s(#settings-tasks-effort option[value=""]), "the harness chooses")
      assert has?(view, ~s(#settings-coordinator-effort option[value=""]), "high, from AGENTS.md")
    end

    test "saves a choice, shows it again and clears it", %{conn: conn} do
      view = open_settings(conn)

      save(view, "tasks", %{model: "haiku", effort: "medium"})
      assert Preferences.get(:tasks) == %{model: "haiku", effort: "medium"}
      assert Preferences.get(:coordinator) == %{model: nil, effort: nil}
      assert has?(view, "#settings-status", "applies from the next task")

      save(view, "coordinator", %{model: "opus", effort: ""})
      assert Preferences.get(:coordinator) == %{model: "opus", effort: nil}
      assert has?(view, "#settings-status", "applies from the next conversation")

      # The overlay opened afresh shows what was saved.
      view = open_settings(conn)
      assert has?(view, ~s(#settings-tasks-model option[value="haiku"][selected]))
      assert has?(view, ~s(#settings-tasks-effort option[value="medium"][selected]))
      assert has?(view, ~s(#settings-coordinator-model option[value="opus"][selected]))

      save(view, "tasks", %{}, %{"clear" => "true"})
      assert Preferences.get(:tasks) == %{model: nil, effort: nil}
      assert Preferences.get(:coordinator) == %{model: "opus", effort: nil}
      refute has?(view, "#settings-tasks-clear")

      save(view, "coordinator", %{model: "", effort: ""})
      assert Preferences.get(:coordinator) == %{model: nil, effort: nil}
    end

    test "with one harness there is no choice of harness", %{conn: conn} do
      view = open_settings(conn)
      refute has?(view, "#settings-tasks-harness")
      assert has?(view, "#agents h2", "Model and effort")
    end

    test "with two harnesses, each keeps its own model and effort", %{conn: conn} do
      harnesses = Application.get_env(:joseph, :harnesses)
      Application.put_env(:joseph, :harnesses, Map.put(harnesses, "bare", Joseph.Harness.Bare))
      on_exit(fn -> Application.put_env(:joseph, :harnesses, harnesses) end)

      view = open_settings(conn)
      assert has?(view, "#agents h2", "Harness, model and effort")

      assert has?(
               view,
               ~s(#settings-tasks-harness option[value="claude-code"][selected]),
               "from AGENTS.md"
             )

      save(view, "tasks", %{harness: "claude-code", model: "haiku", effort: "low"})
      assert Preferences.get(:tasks) == %{model: "haiku", effort: "low"}

      # The other harness takes neither, and choosing it says so.
      change(view, "tasks", %{harness: "bare"})
      assert has?(view, "#settings-tasks-none", "takes neither")
      refute has?(view, "#settings-tasks-model")

      save(view, "tasks", %{harness: "bare"})
      assert {:ok, %{default_harness: "bare", default_model: nil}} = Preferences.policy()
      assert has?(view, ~s(#settings-tasks-harness option[value="bare"][selected]))

      # Back on Claude Code, what was saved for it is there again.
      change(view, "tasks", %{harness: "claude-code"})
      assert has?(view, ~s(#settings-tasks-model option[value="haiku"][selected]))
      save(view, "tasks", %{harness: "claude-code", model: "haiku", effort: "low"})

      assert {:ok, %{default_harness: "claude-code", default_model: "haiku"}} =
               Preferences.policy()

      assert {:ok, %{chosen_harness: nil}} = Preferences.describe(:tasks)

      # Joseph's harness is its own.
      assert has?(view, ~s(#settings-coordinator-harness option[value="claude-code"][selected]))
    end

    test "takes a full model name, and says what is wrong with one it cannot take",
         %{conn: conn} do
      view = open_settings(conn)
      refute has?(view, "#settings-tasks-model-name")

      change(view, "tasks", %{model: "~other"})
      assert has?(view, "#settings-tasks-model-name")

      save(view, "tasks", %{model: "~other", model_name: "  "})
      assert has?(view, "#settings-tasks-error", "full name")

      save(view, "tasks", %{model: "~other", model_name: "gpt-9"})
      assert has?(view, "#settings-tasks-error", "has no model called gpt-9")
      assert has?(view, "#settings-tasks-error", "fable, opus, sonnet, haiku")
      # What was typed is still there to put right.
      assert has?(view, ~s(#settings-tasks-model-name[value="gpt-9"]))
      assert Preferences.get(:tasks) == %{model: nil, effort: nil}

      save(view, "tasks", %{model: "~other", model_name: "claude-opus-5-5", effort: "high"})
      refute has?(view, "#settings-tasks-error")
      assert Preferences.get(:tasks) == %{model: "claude-opus-5-5", effort: "high"}
      assert has?(view, ~s(#settings-tasks-model option[value="~other"][selected]))
      assert has?(view, ~s(#settings-tasks-model-name[value="claude-opus-5-5"]))
    end

    test "the next task and the next conversation use what was saved", %{conn: conn} do
      {:ok, first} = Joseph.Coordinator.ensure_started()
      view = open_settings(conn)
      assert has?(view, "#settings-coordinator-state", "the harness's own choice of model")

      save(view, "tasks", %{model: "sonnet", effort: "low"})
      save(view, "coordinator", %{model: "opus", effort: "max"})

      assert {:ok, %{model: "sonnet", effort: "low"}} =
               Joseph.Tasks.start_task(first, %{brief: "a"})

      # The conversation in progress is as it was, and the page says so.
      assert %{model: nil, effort: nil} = Joseph.Sessions.get_session(first.id)
      assert has?(view, "#settings-coordinator-state", "the harness's own choice of model")

      {:ok, dashboard, _html} = live(conn, ~p"/")
      dashboard |> element("#new-conversation") |> render_click()

      assert %{model: "opus", effort: "max"} = Joseph.Sessions.coordinator()
    end

    test "says so when AGENTS.md cannot be read", %{conn: conn} do
      File.mkdir_p!(Joseph.Paths.get(:config))
      File.write!(Joseph.Policy.path(), "---\ndelegation:\n  when_busy: panic\n---\n")

      view = open_settings(conn)
      assert has?(view, "#agents-error", "AGENTS.md")
      refute has?(view, "#settings-tasks-form")
    end
  end

  test "notifications follow what the browser reports", %{conn: conn, device: device} do
    view = open_settings(conn)
    # The hook's events come to the overlay's component, not the page.
    assert has?(view, "#notifications[phx-hook=Notifications][phx-target]")
    refute has?(view, "#push-enable")

    send_event(view, "push_state", %{state: "insecure"})
    assert has?(view, "#push-state", "HTTPS")
    refute has?(view, "#push-enable")

    # The Android app's WebView has no Web Push. Its notifications come
    # over the phone's own connection (settings_phone_test.exs).
    send_event(view, "push_state", %{state: "app"})
    assert has?(view, "#push-state", "this phone's own connection")
    refute has?(view, "#push-enable")

    send_event(view, "push_state", %{state: "off"})
    send_event(view, "push_enable")
    assert_push_event view, "push:enable", %{key: key}
    assert key == Joseph.Push.public_key()

    {public, _private} = Joseph.Push.Message.generate_key()

    send_event(view, "push_subscribed", %{
      endpoint: "https://push.example/abc",
      keys: %{
        p256dh: Joseph.Push.Message.b64(public),
        auth: Joseph.Push.Message.b64(:crypto.strong_rand_bytes(16))
      }
    })

    assert Joseph.Push.subscribed?(device)
    assert has?(view, "#push-test")

    Req.Test.stub(Joseph.Push, &Plug.Conn.send_resp(&1, 201, ""))
    Req.Test.allow(Joseph.Push, self(), view.pid)
    send_event(view, "push_test")
    assert has?(view, "#settings-status", "Sent.")

    send_event(view, "push_disable")
    assert_push_event view, "push:disable", %{}
    send_event(view, "push_unsubscribed")
    refute Joseph.Push.subscribed?(device)
    assert has?(view, "#push-enable")
  end

  test "a browser is on only when the server has its subscription", %{
    conn: conn,
    device: device
  } do
    {_conn, other} = log_in(build_conn())
    {public, _private} = Joseph.Push.Message.generate_key()

    subscription = fn endpoint ->
      %{
        "endpoint" => endpoint,
        "keys" => %{
          "p256dh" => Joseph.Push.Message.b64(public),
          "auth" => Joseph.Push.Message.b64(:crypto.strong_rand_bytes(16))
        }
      }
    end

    # Another device holds this address, with other keys.
    :ok = Joseph.Push.subscribe(other, subscription.("https://push.example/held"))
    view = open_settings(conn)

    send_event(view, "push_state", %{
      state: "on",
      subscription: subscription.("https://push.example/held")
    })

    assert has?(view, "#push-state", "none arrive here")
    assert has?(view, "#push-enable")
    refute has?(view, "#push-test")
    refute Joseph.Push.subscribed?(device)

    # An older page says "on" alone, which is believed only of a device
    # that has one.
    send_event(view, "push_state", %{state: "on"})
    assert has?(view, "#push-enable")

    # One the server had lost is recorded again.
    send_event(view, "push_state", %{
      state: "on",
      subscription: subscription.("https://push.example/own")
    })

    assert has?(view, "#push-test")
    refute has?(view, "#push-enable")
    assert Joseph.Push.subscribed?(device)
  end

  test "lists the logged-in browsers and logs another one out", %{conn: conn, device: device} do
    {_other_conn, other} = log_in(build_conn())
    view = open_settings(conn)

    assert has?(view, "#device-#{device.id}", "this browser")
    refute has?(view, "#revoke-#{device.id}")
    # Logging out this browser is here, and nowhere in the page header.
    assert has?(
             view,
             ~s(#device-#{device.id} a#logout[href="/logout"][data-method="delete"])
           )

    refute has_element?(view, "#nav-logout")
    assert has_element?(view, "button#settings-toggle")
    assert has_element?(view, ~s(a#nav-home[href="/"]))

    send_event(view, "revoke", %{"id" => other.id})

    refute has?(view, "#device-#{other.id}")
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
    view = open_settings(conn)

    assert has?(
             view,
             "#server-status-section:last-child #settings-server-status[href='/dashboard/live']",
             "Server status"
           )
  end

  describe "the overlay" do
    test "the header's button opens it over the page and closes it again", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      refute found?(view, "settings", "#settings-panel")
      assert has_element?(view, ~s(#settings-toggle[aria-expanded="false"]))

      view |> element("#settings-toggle") |> render_click()
      assert found?(view, "settings", "#settings-panel")
      assert has_element?(view, ~s(#settings-toggle[aria-expanded="true"]))
      # No navigation: the dashboard is still the page under it.
      assert has_element?(view, "#messages")
      assert has?(view, "#agents")
      assert has?(view, "#progress-form")
      assert has?(view, "#archive-form")
      assert has?(view, "#memory-toggle")
      assert has?(view, "#password-form")
      assert has?(view, "#notifications")
      assert has?(view, "#devices")

      view |> element("#settings-toggle") |> render_click()
      refute found?(view, "settings", "#settings-panel")
    end

    test "Esc and the close button close it, and it registers with Back", %{conn: conn} do
      view = open_settings(conn)

      # The OverlayPanel hook registers the panel with the Back stack
      # (assets/js/viewers.js) through the close button it names.
      assert has?(
               view,
               ~s(#settings-panel[phx-hook="OverlayPanel"][data-close-button="settings-close"])
             )

      assert has_element?(view, ~s(#settings-menu[phx-key="Escape"]))
      view |> element("#settings-menu") |> render_keydown(%{"key" => "Escape"})
      refute found?(view, "settings", "#settings-panel")
      refute has_element?(view, ~s(#settings-menu[phx-key]))

      push_to(view, "#settings-menu", "open", %{})
      assert found?(view, "settings", "#settings-panel")
      push_to(view, "#settings-menu", "close", %{})
      refute found?(view, "settings", "#settings-panel")
    end

    test "the phone's menu opens it", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      assert has_element?(view, ~s(#app-menu button#menu-settings[aria-haspopup="dialog"]))

      view |> element("#menu-settings") |> render_click()
      assert found?(view, "settings", "#settings-panel")
    end

    test "opens over other pages too", %{conn: conn} do
      view = open_settings(conn, other_page() <> "?settings=1")
      assert has_element?(view, "#history-conversation")
      assert has?(view, "#password-form")
    end

    test "its events change nothing while it is closed", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      push_to(view, "#settings-menu", "progress_save", %{"progress" => %{"level" => "off"}})
      assert Joseph.Preferences.progress() == "important"
    end

    test "the old page's address opens it over the dashboard", %{conn: conn} do
      assert redirected_to(get(conn, ~p"/settings")) == "/?settings=1"

      # Other parameters come along.
      to = redirected_to(get(conn, "/settings?task=abc&settings=0"))
      assert %URI{path: "/", query: query} = URI.parse(to)
      assert URI.decode_query(query) == %{"settings" => "1", "task" => "abc"}

      assert {:error, {:redirect, %{to: to}}} = live(conn, ~p"/settings")
      open_settings(conn, to)
    end
  end

  @tag :logged_out
  test "needs a logged-in browser", %{conn: conn} do
    assert redirected_to(get(conn, ~p"/settings")) == "/login"
    assert {:error, {:redirect, %{to: "/login"}}} = live(conn, ~p"/?settings=1")
  end
end
