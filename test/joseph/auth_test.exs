defmodule Joseph.AuthTest do
  use Joseph.DataCase

  import ExUnit.CaptureLog
  import Joseph.DeviceHelpers

  alias Joseph.Auth
  alias Joseph.Auth.{Device, QR, Throttle}
  alias Joseph.MCP.Protocol

  setup do
    Throttle.reset()
    :ok
  end

  defp token(%{url: url}), do: url |> String.split("/") |> List.last()

  describe "login links" do
    test "a link logs one browser in, once" do
      link = Auth.create_login_link()
      assert link.url == JosephWeb.Endpoint.url() <> "/login/link/" <> token(link)
      assert DateTime.diff(link.expires_at, DateTime.utc_now()) in 295..300
      assert Auth.login_link_valid?(token(link))

      assert {:ok, %Device{name: "Phone", method: "link"} = device, device_token} =
               Auth.redeem_login_link(token(link), "Phone")

      assert Auth.get_device_by_token(device_token).id == device.id

      refute Auth.login_link_valid?(token(link))
      assert {:error, :invalid} = Auth.redeem_login_link(token(link), "Someone else")
    end

    test "the address can be the one the browser will use" do
      link = Auth.create_login_link("https://joseph.example/")
      assert String.starts_with?(link.url, "https://joseph.example/login/link/")
    end

    test "a link that has expired, or was never made, does nothing" do
      link = Auth.create_login_link()

      Repo.update_all(Auth.LoginLink,
        set: [expires_at: DateTime.add(DateTime.utc_now(), -1)]
      )

      assert {:error, :invalid} = Auth.redeem_login_link(token(link), "Phone")
      assert {:error, :invalid} = Auth.redeem_login_link("made-up", "Phone")
      assert Auth.list_devices() == []
    end

    test "neither the link's token nor the device's is stored" do
      link = Auth.create_login_link()
      {:ok, _device, device_token} = Auth.redeem_login_link(token(link), "Phone")

      stored =
        inspect(Repo.all(Auth.LoginLink)) <> inspect(Repo.all(Device))

      refute stored =~ token(link)
      refute stored =~ device_token
    end

    test "the socket gives a link only to a caller with no session" do
      request =
        ~s({"jsonrpc":"2.0","id":1,"method":"joseph/login","params":{"base":"http://box:4000"}})

      assert %{"result" => %{"url" => "http://box:4000/login/link/" <> token}} =
               request |> Protocol.handle_line(nil) |> IO.iodata_to_binary() |> Jason.decode!()

      assert Auth.login_link_valid?(token)

      {:ok, session} = Joseph.Sessions.create_session(%{kind: "worker"})

      assert %{"error" => _} =
               request
               |> Protocol.handle_line(session)
               |> IO.iodata_to_binary()
               |> Jason.decode!()
    end
  end

  describe "login codes" do
    test "a link comes with a short code that logs in instead of it" do
      link = Auth.create_login_link()
      assert link.code =~ ~r/\A[0-9A-HJKMNP-TV-Z]{4}-[0-9A-HJKMNP-TV-Z]{4}\z/

      assert {:ok, %Device{method: "code"}, device_token} =
               Auth.log_in_with_code(link.code, "App")

      assert Auth.get_device_by_token(device_token)

      # The code and the link are one login.
      assert {:error, :invalid} = Auth.log_in_with_code(link.code, "Again")
      assert {:error, :invalid} = Auth.redeem_login_link(token(link), "Browser")
    end

    # A code is drawn again until the masking cannot take it for a
    # ticket's key, a range or a time, so none is printed that would be
    # shown to an agent as it is.
    test "every code is one the masking finds, in any case and without its dash" do
      for _ <- 1..200 do
        code = Auth.create_login_link().code
        assert code =~ ~r/\A(?=.{0,3}[0-9])(?=.{0,3}[A-Z]).{4}-(?=.{0,3}[0-9])(?=.{0,3}[A-Z])/

        for text <- [
              "Log in with #{code}",
              "#{code}",
              "log in with #{String.downcase(code)}",
              "the login code is #{String.replace(code, "-", "")}"
            ] do
          refute Joseph.Secrets.masked(text) =~ ~r/#{code}|#{String.replace(code, "-", "")}/i,
                 text
        end
      end
    end

    test "using the link spends the code too" do
      link = Auth.create_login_link()
      {:ok, _, _} = Auth.redeem_login_link(token(link), "Browser")

      assert {:error, :invalid} = Auth.log_in_with_code(link.code, "App")
    end

    test "a code is read as a person would type it" do
      for write <- [
            &String.downcase/1,
            &String.replace(&1, "-", ""),
            &(" " <> &1 <> " "),
            &String.replace(&1, "-", " ")
          ] do
        link = Auth.create_login_link()
        assert {:ok, _, _} = Auth.log_in_with_code(write.(link.code), "App")
      end

      # O for 0, and I or L for 1.
      {link, code} =
        Enum.find_value(1..200, fn _ ->
          link = Auth.create_login_link()
          if link.code =~ ~r/[01]/, do: {link, link.code}
        end)

      mistyped = code |> String.replace("0", "o") |> String.replace("1", "l")
      assert {:ok, _, _} = Auth.log_in_with_code(mistyped, "App")
      refute Auth.login_link_valid?(token(link))
    end

    test "the whole link can be pasted in place of the code" do
      link = Auth.create_login_link()
      assert {:ok, _, _} = Auth.log_in_with_code("  " <> link.url <> "\n", "App")
    end

    test "a pasted link may be the address or the path alone" do
      link = Auth.create_login_link("https://joseph.example:8443")
      assert {:ok, _, _} = Auth.log_in_with_code("/login/link/" <> token(link), "App")

      link = Auth.create_login_link("https://joseph.example:8443")
      assert {:ok, _, _} = Auth.log_in_with_code(link.url, "App")
    end

    test "a link's token is 43 characters, the length a pasted link must have" do
      assert String.length(token(Auth.create_login_link())) == 43
    end

    # Review of pull request #96, finding 2: anything that merely held the
    # path skipped the throttle.
    test "only an input that is a whole link skips the throttle" do
      link = Auth.create_login_link()
      t = token(link)

      not_links = [
        "junk " <> link.url,
        link.url <> " junk",
        link.url <> "?x=1",
        link.url <> "/",
        "/login/link/" <> t <> "A",
        "/login/link/" <> String.slice(t, 0, 42),
        "/login/link/ABCD-EFGH",
        "ftp://joseph.example/login/link/" <> t,
        "https://joseph.example/joseph/login/link/" <> t,
        "login/link/" <> t
      ]

      # Each is taken as a code and counted, so the fifth starts a wait and
      # the rest are held off without being looked at.
      results = for input <- not_links, do: Auth.log_in_with_code(input, "x")
      assert Enum.take(results, 5) == List.duplicate({:error, :invalid}, 5)
      assert Enum.all?(Enum.drop(results, 5), &match?({:error, {:wait, _}}, &1))
      assert %{failures: 5} = Throttle.state()

      # None of them spent the link.
      assert Auth.login_link_valid?(t)
    end

    test "a link with a token of the right shape that was never made is refused" do
      made_up = String.duplicate("A", 43)
      assert {:error, :invalid} = Auth.log_in_with_code("/login/link/" <> made_up, "App")
      assert %{failures: 0} = Throttle.state()
    end

    test "wrong codes are slowed down like wrong passwords" do
      link = Auth.create_login_link()

      assert {:error, :invalid} = Auth.log_in_with_code("", "x")
      for _ <- 1..4, do: assert({:error, :invalid} = Auth.log_in_with_code("AAAA-AAAA", "x"))

      assert {:error, {:wait, _seconds}} = Auth.log_in_with_code(link.code, "x")
    end

    test "an expired code does nothing, and the code is not stored" do
      link = Auth.create_login_link()
      refute inspect(Repo.all(Auth.LoginLink)) =~ String.replace(link.code, "-", "")

      Repo.update_all(Auth.LoginLink, set: [expires_at: DateTime.add(DateTime.utc_now(), -1)])
      assert {:error, :invalid} = Auth.log_in_with_code(link.code, "App")
    end
  end

  describe "the password" do
    test "there is none until one is set" do
      refute Auth.password_set?()
      refute Auth.password_valid?("")
      assert {:error, :invalid} = Auth.log_in_with_password("anything at all", "Laptop")
    end

    test "can be set, used, changed and removed" do
      assert {:error, {:too_short, 10}} = Auth.set_password("too short")
      assert :ok = Auth.set_password("correct horse battery")
      assert Auth.password_set?()

      assert {:ok, %Device{method: "password"}, _token} =
               Auth.log_in_with_password("correct horse battery", "Laptop")

      assert {:error, :invalid} = Auth.log_in_with_password("correct horse", "Laptop")

      assert :ok = Auth.set_password("a different password")
      refute Auth.password_valid?("correct horse battery")
      assert Auth.password_valid?("a different password")

      assert :ok = Auth.remove_password()
      refute Auth.password_valid?("a different password")
    end

    test "is stored as a salted hash" do
      :ok = Auth.set_password("correct horse battery")
      [credential] = Repo.all(Auth.Credential)

      refute inspect(credential) =~ "correct horse"
      assert byte_size(Base.decode64!(credential.salt)) == 16
    end

    test "wrong guesses are slowed down, and the right password is held off too" do
      :ok = Auth.set_password("correct horse battery")

      for _ <- 1..5, do: assert({:error, :invalid} = Auth.log_in_with_password("wrong", "x"))

      assert {:error, {:wait, seconds}} = Auth.log_in_with_password("correct horse battery", "x")
      assert seconds in 1..30
    end

    # Review finding F8: the throttle was checked before the hash and
    # counted after it, so every guess sent while the first few were being
    # hashed got through. With no password set the check still runs the
    # full 600,000 iterations, which keeps each guess in flight long
    # enough for the others to arrive.
    test "parallel wrong guesses get no more tries than the limit" do
      results =
        1..20
        |> Task.async_stream(fn _ -> Auth.log_in_with_password("guess", "x") end,
          max_concurrency: 20,
          timeout: :infinity
        )
        |> Enum.map(fn {:ok, result} -> result end)

      checked = Enum.count(results, &(&1 == {:error, :invalid}))
      held_off = Enum.count(results, &match?({:error, {:wait, _}}, &1))

      assert checked <= 5
      assert checked + held_off == 20
    end

    test "parallel wrong codes get no more tries than the limit" do
      _link = Auth.create_login_link()

      results =
        1..20
        |> Task.async_stream(fn _ -> Auth.log_in_with_code("0000-0000", "x") end,
          max_concurrency: 20,
          timeout: :infinity
        )
        |> Enum.map(fn {:ok, result} -> result end)

      assert Enum.count(results, &(&1 == {:error, :invalid})) <= 5
    end

    test "a pasted link logs in while wrong guesses hold everything else off" do
      :ok = Auth.set_password("correct horse battery")
      for _ <- 1..5, do: Auth.log_in_with_password("wrong", "x")
      assert {:error, {:wait, _}} = Auth.log_in_with_code("ABCD-EFGH", "x")

      link = Auth.create_login_link()
      assert {:ok, %Device{method: "link"}, _token} = Auth.log_in_with_code(link.url, "Phone")

      # The link proves nothing about the guesses, so they stay held off.
      assert {:error, {:wait, _}} = Auth.log_in_with_password("correct horse battery", "x")
    end

    test "the right password or code clears the count" do
      :ok = Auth.set_password("correct horse battery")
      for _ <- 1..4, do: Auth.log_in_with_password("wrong", "x")
      assert %{failures: 4} = Throttle.state()

      assert {:ok, _device, _token} = Auth.log_in_with_password("correct horse battery", "x")
      assert %{failures: 0, until: nil, pending: 0} = Throttle.state()

      for _ <- 1..4, do: Auth.log_in_with_code("ABCD-EFGH", "x")
      assert {:ok, _device, _token} = Auth.log_in_with_code(Auth.create_login_link().code, "x")
      assert %{failures: 0, until: nil} = Throttle.state()
    end

    test "a throttle that does not answer refuses every try without checking it" do
      :ok = Auth.set_password("correct horse battery")
      link = Auth.create_login_link()
      Joseph.ThrottleHelpers.stop_throttle_answering()

      assert {:error, :unavailable} = Auth.log_in_with_password("correct horse battery", "x")
      assert {:error, :unavailable} = Auth.check_password("correct horse battery")
      assert {:error, :unavailable} = Auth.log_in_with_code(link.code, "x")

      # The code was not looked at, so it still works with the link.
      assert Auth.login_link_valid?(token(link))
      assert Auth.list_devices() == []
    end

    test "checking the password on the settings page counts with logging in" do
      :ok = Auth.set_password("correct horse battery")
      for _ <- 1..5, do: assert({:error, :invalid} = Auth.check_password("wrong"))

      assert {:error, {:wait, _}} = Auth.check_password("correct horse battery")
      assert {:error, {:wait, _}} = Auth.log_in_with_password("correct horse battery", "x")
    end
  end

  describe "a device that is not used" do
    setup do
      {:ok, device, token} =
        Auth.create_login_link() |> token() |> Auth.redeem_login_link("Phone")

      %{device: device, token: token}
    end

    test "is logged in just under 30 days on", %{device: device, token: token} do
      almost_unused(device)
      assert %Device{} = found = Auth.get_device_by_token(token)
      assert Auth.active?(found)
      assert Auth.active_device?(device.id)
      assert [_] = Auth.list_devices()
    end

    test "is logged out just over 30 days on", %{device: device, token: token} do
      unused(device)
      assert Auth.get_device_by_token(token) == nil
      refute Auth.active?(Repo.get!(Device, device.id))
      refute Auth.active_device?(device.id)
      assert Auth.list_devices() == []
    end

    test "is out at 30 days exactly, in a query and in hand", %{device: device} do
      now = ~U[2027-03-31 12:00:00.000000Z]

      for {used, active} <- [
            {~U[2027-03-01 12:00:00.000001Z], true},
            {~U[2027-03-01 12:00:00.000000Z], false},
            {~U[2027-03-01 11:59:59.999999Z], false}
          ] do
        Repo.update_all(Device, set: [last_seen_at: used])
        assert Auth.active?(%{device | last_seen_at: used}, now) == active
        assert Repo.exists?(Auth.active_devices(Device, now)) == active
      end
    end

    test "with no use on record is counted from its login", %{device: device} do
      now = DateTime.utc_now()

      for {days, active} <- [{29, true}, {31, false}] do
        at = DateTime.add(now, -days, :day)
        Repo.update_all(Device, set: [last_seen_at: nil, inserted_at: at])
        assert Auth.active_device?(device.id) == active
        assert Auth.active?(Repo.get!(Device, device.id)) == active
      end
    end

    test "however old its login, stays logged in while it is used", %{device: device} do
      Repo.update_all(Device, set: [inserted_at: DateTime.add(DateTime.utc_now(), -900, :day)])
      almost_unused(device)
      assert Auth.active_device?(device.id)
      assert Auth.revoke_unused() == 0
    end

    test "is not brought back by a use that comes too late", %{device: device} do
      then = unused(device)
      Auth.touch(Repo.get!(Device, device.id))
      refute Auth.check_in(device.id)
      assert last_used(device) == then
    end

    test "is not brought back by a use beside its logout", %{device: device} do
      held = %{Repo.get!(Device, device.id) | last_seen_at: nil}
      Auth.revoke_device(device.id)
      then = last_used(device)
      Auth.touch(held)
      assert last_used(device) == then
    end

    test "being open is use, written down every five minutes at most", %{device: device} do
      then = last_used(device, 4 * 60)
      assert Auth.check_in(device.id)
      assert last_used(device) == then

      last_used(device, 6 * 60)
      assert Auth.check_in(device.id)
      assert just_used?(device)
    end

    test "a use that cannot be written leaves the device logged in", %{device: device} do
      last_used(device, 6 * 60)
      Repo.query!("PRAGMA query_only = ON")
      log = capture_log(fn -> assert Auth.check_in(device.id) end)
      Repo.query!("PRAGMA query_only = OFF")
      assert log =~ "not recorded"
    end

    test "is revoked, by nobody, and the others are left alone", %{device: device} do
      {:ok, kept, _token} = Auth.create_login_link() |> token() |> Auth.redeem_login_link("Mac")
      almost_unused(kept)
      unused(device)

      assert Auth.revoke_unused() == 1
      assert %{revoked_at: %DateTime{}, revoked_by: nil} = Repo.get!(Device, device.id)
      assert Repo.get!(Device, kept.id).revoked_at == nil
      assert Auth.revoke_unused() == 0
    end

    test "is logged out when that happened between the look and the write", %{device: device} do
      last_used(device, 6 * 60)

      after_query(~r/\ASELECT .* FROM "devices"/, fn ->
        Repo.update_all(Device, set: [revoked_at: DateTime.utc_now()])
      end)

      refute Auth.check_in(device.id)
    end

    test "is left alone when it checked in after the server had listed it", %{device: device} do
      Joseph.EditorUpstream.start()
      another()
      unused(device)
      JosephWeb.Endpoint.subscribe(Auth.live_socket_id(device.id))

      # A write that a check-in began in time and that lands late.
      after_query(~r/\ASELECT .* FROM "devices" .*<=/, fn -> last_used(device, 0) end)

      assert Auth.revoke_unused() == 0
      assert Auth.active_device?(device.id)
      refute_received %Phoenix.Socket.Broadcast{event: "disconnect"}
      refute Joseph.Editor.Guard.held?()
    end

    # As a machine that boots with a clock that is weeks ahead has it.
    test "is not revoked while every device looks unused", %{device: device} do
      other = another()
      ahead = DateTime.add(DateTime.utc_now(), 40, :day)

      assert Auth.revoke_unused(ahead) == :all_unused
      assert Auth.active_device?(device.id)
      assert Auth.active_device?(other.id)

      # Once one of them is in use again, the other is.
      unused(device)
      assert Auth.revoke_unused() == 1
    end

    test "is revoked by the server's own look", %{device: device} do
      another()
      unused(device)
      start_supervised!({Joseph.Auth.Expiry, 20})
      wait_until(fn -> Repo.get!(Device, device.id).revoked_at end)
    end

    test "the server looks for such devices when its setting is there" do
      refute Enum.any?(Joseph.Application.timed(), &match?({Joseph.Auth.Expiry, _}, &1))
      Application.put_env(:joseph, :device_expiry, 1_000)
      on_exit(fn -> Application.put_env(:joseph, :device_expiry, nil) end)
      assert {Joseph.Auth.Expiry, 1_000} in Joseph.Application.timed()
    end

    defp another do
      {:ok, device, _token} = Auth.create_login_link() |> token() |> Auth.redeem_login_link("Mac")
      device
    end

    # Runs `fun` once, in this process, as the first query like `like` is
    # done and before what comes after it.
    defp after_query(like, fun) do
      test = self()
      name = "auth-test-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        name,
        [:joseph, :repo, :query],
        fn _event, _measurements, %{query: query}, _config ->
          if self() == test and query =~ like do
            :telemetry.detach(name)
            fun.()
            send(test, {:ran, name})
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(name) end)
    end

    defp wait_until(check, tries \\ 200) do
      cond do
        check.() -> :ok
        tries == 0 -> flunk("the condition never held")
        true -> Process.sleep(10) && wait_until(check, tries - 1)
      end
    end
  end

  describe "devices" do
    test "a revoked device is logged out" do
      {:ok, device, device_token} =
        Auth.create_login_link() |> token() |> Auth.redeem_login_link("Phone")

      JosephWeb.Endpoint.subscribe(Auth.live_socket_id(device.id))
      assert :ok = Auth.revoke_device(device.id)

      assert Auth.get_device_by_token(device_token) == nil
      assert Auth.list_devices() == []
      assert_receive %Phoenix.Socket.Broadcast{event: "disconnect"}
    end

    test "a revoked device's pages are closed when what waits for its app cannot be deleted" do
      {:ok, device, device_token} =
        Auth.create_login_link() |> token() |> Auth.redeem_login_link("Phone")

      Joseph.Repo.insert!(%Joseph.Phone.Notice{device_id: device.id, kind: "notify", tag: "a"})

      Joseph.Repo.query!("""
      CREATE TRIGGER broken BEFORE DELETE ON app_notices
      BEGIN SELECT RAISE(ABORT, 'broken by the test'); END
      """)

      JosephWeb.Endpoint.subscribe(Auth.live_socket_id(device.id))

      log =
        ExUnit.CaptureLog.capture_log(fn -> assert :ok = Auth.revoke_device(device.id) end)

      assert log =~ "were not deleted"
      assert Auth.get_device_by_token(device_token) == nil
      assert_receive %Phoenix.Socket.Broadcast{event: "disconnect"}
    end
  end

  describe "a new device" do
    setup do
      Auth.subscribe()
      :ok
    end

    test "is announced when it logs in with a link" do
      {:ok, %Device{id: id}, _} =
        Auth.create_login_link() |> token() |> Auth.redeem_login_link("Chrome on Linux")

      assert_receive {:device_logged_in, %Device{id: ^id, method: "link"} = device}
      assert Auth.how(device) == "with a login link"
      at = Calendar.strftime(device.inserted_at, "%H:%M UTC on %-d %B")

      assert Auth.login_line(device) ==
               "with a login link at #{at}, from a browser reported as Chrome on Linux " <>
                 "(ID #{String.slice(id, 0, 8)})"
    end

    test "is announced when it logs in with the code, as the app does" do
      {:ok, %Device{id: id}, _} =
        Auth.log_in_with_code(Auth.create_login_link().code, "Joseph app on Android")

      assert_receive {:device_logged_in, %Device{id: ^id, method: "code"} = device}

      assert Auth.login_line(device) =~
               ~r/\Awith a login code at .*Joseph app on Android \(ID [0-9a-f]{8}\)\z/
    end

    test "is announced when a link is pasted where the code goes" do
      {:ok, %Device{id: id}, _} =
        Auth.log_in_with_code(Auth.create_login_link().url, "Firefox on macOS")

      assert_receive {:device_logged_in, %Device{id: ^id, method: "link"}}
    end

    test "is announced when it logs in with the password" do
      :ok = Auth.set_password("correct horse battery")
      {:ok, %Device{id: id}, _} = Auth.log_in_with_password("correct horse battery", "Safari")

      assert_receive {:device_logged_in, %Device{id: ^id, method: "password"} = device}

      assert Auth.login_line(device) =~
               ~r/\Awith the password at .*reported as Safari \(ID [0-9a-f]{8}\)\z/
    end

    test "nothing is announced for a login that fails" do
      :ok = Auth.set_password("correct horse battery")

      assert {:error, :invalid} = Auth.log_in_with_password("wrong horse battery", "Safari")
      assert {:error, :invalid} = Auth.log_in_with_code("AAAA-AAAA", "App")
      assert {:error, :invalid} = Auth.redeem_login_link("made-up", "Phone")

      refute_receive {:device_logged_in, _}, 50
    end

    test "the words hold the name and the way in, and nothing of the login itself" do
      link = Auth.create_login_link()
      {:ok, device, device_token} = Auth.log_in_with_code(link.code, "Chrome on Linux")

      words = Auth.login_line(device)
      refute words =~ device_token
      refute words =~ link.code
      refute words =~ token(link)
      refute words =~ device.token_hash
    end

    test "a name that looks like a secret is masked, and one with no name still reads" do
      masked =
        Auth.login_line(%Device{
          name: "token: ghp_R7xK2mQ9vL4pZ8wN3jH6tY1cF5bD0sA2gE7u",
          method: "link"
        })

      refute masked =~ "ghp_"
      assert masked =~ "with a login link at "

      assert Auth.reported_as(%Device{name: "", method: "password"}) ==
               "from a browser that gave no name"
    end

    # Recorded as `link` before codes were told apart, and nothing says
    # which it was.
    test "a device from before the link and the code were told apart says either" do
      assert Auth.how(%Device{method: "link_or_code"}) == "with a login link or code"
    end
  end

  describe "unseen_logins/1" do
    test "gives the other devices' logins of the last day, oldest first, until they are seen" do
      {:ok, mine, _} = Auth.log_in_with_code(Auth.create_login_link().code, "Mine")
      assert Auth.unseen_logins(mine) == []

      {:ok, first, _} = Auth.log_in_with_code(Auth.create_login_link().code, "First")
      {:ok, second, _} = Auth.log_in_with_code(Auth.create_login_link().code, "Second")
      :ok = Auth.revoke_device(second.id)

      assert Enum.map(Auth.unseen_logins(mine), & &1.id) == [first.id, second.id]
      # Giving them is not showing them.
      assert Enum.map(Auth.unseen_logins(mine), & &1.id) == [first.id, second.id]

      :ok = Auth.logins_seen(mine, [first.id, second.id])
      assert Auth.unseen_logins(Repo.get!(Device, mine.id)) == []
    end

    # The mark moves only past logins that were all shown: one seen out
    # of order does not take an unseen one with it, and two at the same
    # instant are told apart.
    test "the mark moves only past logins that were all seen" do
      {:ok, mine, _} = Auth.log_in_with_code(Auth.create_login_link().code, "Mine")

      [a, b, c] =
        for name <- ~w(A B C),
            do: elem(Auth.log_in_with_code(Auth.create_login_link().code, name), 1)

      same = DateTime.utc_now()
      Repo.update_all(from(d in Device, where: d.id in ^[b.id, c.id]), set: [inserted_at: same])

      unseen = fn ->
        mine.id |> then(&Repo.get!(Device, &1)) |> Auth.unseen_logins() |> Enum.map(& &1.id)
      end

      # Only a later one: nothing moves.
      :ok = Auth.logins_seen(mine, [b.id])
      assert unseen.() == [a.id, b.id, c.id]

      # The first and the third: past the first only.
      :ok = Auth.logins_seen(mine, [a.id, c.id])
      assert unseen.() == [b.id, c.id]

      :ok = Auth.logins_seen(mine, [b.id, c.id, "not-a-login"])
      assert unseen.() == []

      # A page with an older notice does not take the mark back.
      :ok = Auth.logins_seen(mine, [a.id])
      assert unseen.() == []
    end

    test "logins the release before recorded without a number get the next ones" do
      [mine, b, a] =
        for name <- ~w(Mine B A),
            do: elem(Auth.log_in_with_code(Auth.create_login_link().code, name), 1)

      for {device, seconds} <- [{a, 10}, {b, 20}] do
        at = DateTime.add(mine.inserted_at, seconds, :second)

        Repo.update_all(from(d in Device, where: d.id == ^device.id),
          set: [login_seq: nil, inserted_at: at]
        )
      end

      :ok = Auth.number_logins()
      mark = Repo.get!(Device, mine.id).login_seq
      assert Repo.get!(Device, a.id).login_seq == mark + 1
      assert Repo.get!(Device, b.id).login_seq == mark + 2
    end

    # The time is taken before the row is written, so a login can be
    # recorded after another with a later time, or with the same one.
    test "a login recorded after one that was seen is unseen, whatever its time" do
      {:ok, mine, _} = Auth.log_in_with_code(Auth.create_login_link().code, "Mine")
      {:ok, seen, _} = Auth.log_in_with_code(Auth.create_login_link().code, "Seen")
      :ok = Auth.logins_seen(mine, [seen.id])

      for seconds <- [0, -1] do
        {:ok, late, _} = Auth.log_in_with_code(Auth.create_login_link().code, "Late")
        at = DateTime.add(seen.inserted_at, seconds, :second)
        Repo.update_all(from(d in Device, where: d.id == ^late.id), set: [inserted_at: at])

        mine = Repo.get!(Device, mine.id)
        assert Enum.map(Auth.unseen_logins(mine), & &1.id) == [late.id]
        :ok = Auth.logins_seen(mine, [late.id])
      end
    end

    test "leaves out what came before the device and what is more than a day old" do
      ago = fn hours -> DateTime.add(DateTime.utc_now(), -hours, :hour) end

      at = fn name, hours ->
        {:ok, device, _} = Auth.log_in_with_code(Auth.create_login_link().code, name)

        Repo.update_all(from(d in Device, where: d.id == ^device.id),
          set: [inserted_at: ago.(hours)]
        )

        Repo.get!(Device, device.id)
      end

      before_mine = at.("Before mine", 31)
      mine = at.("Mine", 30)
      too_old = at.("Too old", 25)
      recent = at.("Recent", 1)
      :ok = Auth.mark_alerted([before_mine, too_old])

      assert Enum.map(Auth.unseen_logins(mine), & &1.id) == [recent.id]
    end
  end

  # A login nobody has been told of waits for the next session, on
  # whichever device that is and however long it takes.
  describe "unseen_logins/1 of a login nobody was told of" do
    defp log_in(name, hours_ago \\ 0) do
      {:ok, device, _} = Auth.log_in_with_code(Auth.create_login_link().code, name)
      at = DateTime.add(DateTime.utc_now(), -hours_ago, :hour)
      Repo.update_all(from(d in Device, where: d.id == ^device.id), set: [inserted_at: at])
      Repo.get!(Device, device.id)
    end

    defp unseen(device),
      do: Device |> Repo.get!(device.id) |> Auth.unseen_logins() |> Enum.map(& &1.name)

    test "is given to a session that began after it, days later too, until one has shown it" do
      user = log_in("User", 200)
      :ok = Auth.mark_alerted([user])
      intruder = log_in("Intruder", 72)
      again = log_in("User again", 48)
      assert unseen(again) == ["Intruder"]

      :ok = Auth.logins_seen(again, [intruder.id])
      assert unseen(again) == []

      # The next is given only the one that nobody has seen.
      assert "User once more" |> log_in() |> unseen() == ["User again"]
    end

    test "is given to an older session however late it comes back" do
      user = log_in("User", 100)
      _intruder = log_in("Intruder", 72)
      assert unseen(user) == ["Intruder"]
    end

    # Whoever logs in twice can have the second session show the first,
    # which hides neither from the user for a day.
    test "is given to the next session within the day, whoever has shown it" do
      user = log_in("User", 30)
      :ok = Auth.mark_alerted([user])
      first = log_in("Intruder")
      second = log_in("Intruder again")
      :ok = Auth.logins_seen(second, [first.id])
      :ok = Auth.logins_seen(first, [second.id])

      assert "User again" |> log_in() |> unseen() == ["Intruder", "Intruder again"]
    end

    test "is not given to a session that began after it once somebody was told" do
      :ok = Auth.mark_alerted([log_in("User"), log_in("Phone")])
      assert "Tablet" |> log_in() |> unseen() == []
    end
  end

  describe "QR" do
    test "draws a square code with a quiet border, black on white" do
      lines = QR.lines("http://localhost:4000/login/link/abc")

      assert Enum.all?(lines, &String.starts_with?(&1, "\e[30;47m"))
      assert Enum.all?(lines, &String.ends_with?(&1, "\e[0m"))

      widths =
        lines
        |> Enum.map(&(&1 |> String.replace(~r/\e\[[0-9;]*m/, "") |> String.length()))
        |> Enum.uniq()

      assert [width] = widths
      # Two rows of the code to a line of text.
      assert length(lines) == div(width + 1, 2)
      assert hd(lines) =~ ~r/^\e\[30;47m +\e\[0m$/
    end
  end
end
