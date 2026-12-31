defmodule Joseph.Auth do
  @unused_days 30

  @moduledoc """
  Who may use the web app.

  Joseph has one user. There are two ways to log a browser in:

    * A login link, made by running `joseph login` on the machine the
      server runs on. Being able to run it shows that the person can log
      in to that machine. The link works once and for a few minutes, and
      the command shows it as a QR code as well as text.
    * The password, if the user has set one in their preferences. There is
      none until they do.

  A browser that has logged in is a device. It holds a random token in its
  session cookie; the server keeps the token's hash, so a device can be
  revoked and a copy of the database does not let anyone in. The device's
  ID is what events record as the `device` behind an action.

  A device that is not used for #{@unused_days} days is logged out. The
  server decides that, by one rule that every look at a device goes
  through (`active_devices/2` in a query, `active?/2` for a device in
  hand), so it holds for a page, an open connection, the editor, the
  Android app and a copy of the cookie alike. Use is a request
  (`touch/1`), or a page, a terminal, an editor tab or the app's
  connection being open (`check_in/1`). Neither can bring back a device
  whose time has run out. `Joseph.Auth.Expiry` then revokes it, which
  ends what it left behind. However old a login is, use keeps it.

  Every new device is announced, whichever way it logged in: a line in
  the server's log, and `{:device_logged_in, device}` to whoever called
  `subscribe/0`. `Joseph.Push.Notifier` turns that into a notification
  for the other devices and `JosephWeb.Auth` into a notice on the pages
  they have open, and a page opened later shows the logins it has yet to
  show and those nobody has been told of (`unseen_logins/1`), so a login
  the user did not make is seen. It detects and does not prevent: what stops a
  login is the link, the code or the password.

  The way in and the time are the server's own record. The device's
  name is not: it is made from the User-Agent its browser sent
  (`JosephWeb.Auth.device_name/1`), which whoever logs in chooses, so a
  login can be made to look like one of the user's own devices. The
  words for it (`login_line/1`) put the way in and the time first and
  give the name as what the browser reported.
  """

  import Ecto.Query

  require Logger

  alias Joseph.Auth.{Credential, Device, LoginLink, Throttle}
  alias Joseph.Repo

  @link_lifetime 5 * 60
  # A link token is 32 random bytes in unpadded base64url: 43 characters.
  @token_bytes 32
  @token_length 43
  # The whole input must be one link: an optional scheme and host, then
  # the path, with nothing after the token but white space.
  @pasted_link ~r"\A\s*(?:https?://[^/\s?#]+)?/login/link/([A-Za-z0-9_-]{#{@token_length}})\s*\z"
  @min_password 10
  @topic "auth:devices"
  @default_iterations 600_000
  # How old the record of a device's last use may be before a request, or
  # an open connection, writes it again, in seconds.
  @touch_every 60
  @check_in_every 5 * 60

  ## Login links

  @doc """
  Makes a login link. `base` is the address the browser will use for the
  web app, when that is not the one the server is configured with.
  Returns `%{url: url, expires_at: time}`.
  """
  def create_login_link(base \\ nil) do
    token = random_token()
    expires_at = DateTime.add(DateTime.utc_now(), @link_lifetime)
    Repo.delete_all(from l in LoginLink, where: l.expires_at < ^DateTime.utc_now())
    code = random_code()

    Repo.insert!(%LoginLink{
      token_hash: hash(token),
      code_hash: hash(code),
      expires_at: expires_at
    })

    base = String.trim_trailing(base || JosephWeb.Endpoint.url(), "/")

    %{
      url: base <> "/login/link/" <> token,
      code: String.slice(code, 0, 4) <> "-" <> String.slice(code, 4, 4),
      expires_at: expires_at
    }
  end

  @doc """
  Logs a browser in with what a person typed or pasted on the login page:
  the short code from `joseph login`, or the whole link. An installed app
  keeps its own cookies, so a link opened in the phone's browser does not
  log the app in; the code does.

  Returns `{:ok, device, device_token}`, `{:error, :invalid}`,
  `{:error, {:wait, seconds}}` after too many wrong codes, or
  `{:error, :unavailable}` when the throttle does not answer. Wrong codes
  and wrong passwords are counted together (see `Joseph.Auth.Throttle`).

  A pasted link is not counted and is not held off: its token is 256
  random bits, which nobody can guess, and the link's own page takes it
  unthrottled anyway. So a user whom someone else's guesses have locked
  out can still log the app in with a fresh link. Only the whole input
  passes as a link: an address or a bare path ending in
  `/login/link/<token>`, with a token of exactly the length
  `create_login_link/1` makes, and white space around it. Anything else is
  taken as a code and counted.
  """
  def log_in_with_code(input, device_name) when is_binary(input) do
    case Regex.run(@pasted_link, input) do
      [_, token] -> redeem_login_link(token, device_name)
      nil -> throttled(fn -> redeem(:code_hash, normalise_code(input), device_name) end)
    end
  end

  # Typed codes come in any case, with or without the dash, and people
  # read 0 as O and 1 as I or L. None of those four letters is in a code.
  defp normalise_code(input) do
    input
    |> String.upcase()
    |> String.replace(["O"], "0")
    |> String.replace(["I", "L"], "1")
    |> String.replace(~r/[^0-9A-Z]/, "")
  end

  @doc "Whether `token` is a login link that can still be used."
  def login_link_valid?(token) when is_binary(token) do
    now = DateTime.utc_now()

    Repo.exists?(
      from l in LoginLink,
        where: l.token_hash == ^hash(token) and is_nil(l.used_at) and l.expires_at > ^now
    )
  end

  @doc """
  Uses a login link and registers the browser as a device. Returns
  `{:ok, device, device_token}` or `{:error, :invalid}`. A link works once.
  """
  def redeem_login_link(token, device_name) when is_binary(token),
    do: redeem(:token_hash, token, device_name)

  # The link and the code are two ways to use the same login, which works
  # once whichever is used.
  defp redeem(_field, "", _device_name), do: {:error, :invalid}

  defp redeem(field, secret, device_name) do
    now = DateTime.utc_now()

    {used, _} =
      Repo.update_all(
        from(l in LoginLink,
          where: field(l, ^field) == ^hash(secret) and is_nil(l.used_at) and l.expires_at > ^now
        ),
        set: [used_at: now]
      )

    if used == 1, do: create_device(device_name, method(field)), else: {:error, :invalid}
  end

  defp method(:token_hash), do: "link"
  defp method(:code_hash), do: "code"

  ## Password

  def password_set?, do: Repo.exists?(Credential)

  @doc "Sets or replaces the password. It must have at least #{@min_password} characters."
  def set_password(password) when is_binary(password) do
    if String.length(password) < @min_password do
      {:error, {:too_short, @min_password}}
    else
      salt = :crypto.strong_rand_bytes(16)
      iterations = Application.get_env(:joseph, :password_iterations, @default_iterations)

      Repo.insert!(
        %Credential{
          id: 1,
          salt: Base.encode64(salt),
          iterations: iterations,
          password_hash: derive(password, salt, iterations)
        },
        on_conflict: {:replace, [:salt, :iterations, :password_hash, :updated_at]},
        conflict_target: :id
      )

      :ok
    end
  end

  def remove_password do
    Repo.delete_all(Credential)
    :ok
  end

  @doc "Whether `password` is the password. False when none is set."
  def password_valid?(password) when is_binary(password) do
    case Repo.one(Credential) do
      nil ->
        # The same work as a real check, so the answer's timing does not
        # say whether a password is set.
        derive(password, "no password is set", @default_iterations)
        false

      credential ->
        expected = credential.password_hash
        given = derive(password, Base.decode64!(credential.salt), credential.iterations)
        Plug.Crypto.secure_compare(given, expected)
    end
  end

  @doc """
  Logs a browser in with the password. Returns `{:ok, device, device_token}`,
  `{:error, :invalid}`, `{:error, {:wait, seconds}}` after too many wrong
  passwords (see `Joseph.Auth.Throttle`), or `{:error, :unavailable}` when
  the throttle does not answer.
  """
  def log_in_with_password(password, device_name) when is_binary(password) do
    throttled(fn ->
      if password_valid?(password),
        do: create_device(device_name, "password"),
        else: {:error, :invalid}
    end)
  end

  @doc """
  Checks the password for a device that is already logged in, as the
  settings page does before the password is changed. Returns `:ok`,
  `{:error, :invalid}`, `{:error, {:wait, seconds}}` or
  `{:error, :unavailable}`. It counts with
  logging in, so a stolen session cannot be used to guess the password
  faster than the login page allows.
  """
  def check_password(password) when is_binary(password) do
    throttled(fn -> if password_valid?(password), do: :ok, else: {:error, :invalid} end)
  end

  # Runs one try at a secret under the throttle. The ticket is taken before
  # `check` runs and counts as a wrong guess until `check` says otherwise,
  # so a check that raises or never returns stays counted. A throttle that
  # does not answer refuses the try without checking it.
  defp throttled(check) do
    case Throttle.reserve() do
      {:ok, ticket} ->
        try do
          result = check.()
          if success?(result), do: Throttle.succeeded(ticket)
          result
        after
          Throttle.finished(ticket)
        end

      {:wait, seconds} ->
        {:error, {:wait, seconds}}

      {:error, :unavailable} ->
        {:error, :unavailable}
    end
  end

  defp success?(:ok), do: true
  defp success?({:ok, _device, _token}), do: true
  defp success?(_result), do: false

  ## Devices

  @doc "How many days a device may go unused before it is logged out."
  def unused_days, do: @unused_days

  @doc """
  The devices of `query` that can still log in at `now`: not revoked, and
  used in the last #{@unused_days} days. Everything that lets a device
  in, or sends it something, asks this or `active?/2`.
  """
  def active_devices(query \\ Device, now \\ DateTime.utc_now()) do
    from d in query,
      where:
        is_nil(d.revoked_at) and
          coalesce(d.last_seen_at, d.inserted_at) >
            type(^unused_since(now), :utc_datetime_usec)
  end

  @doc "`active_devices/2` for a device that has been read."
  def active?(%Device{} = device, now \\ DateTime.utc_now()) do
    is_nil(device.revoked_at) and used_since?(device, unused_since(now))
  end

  defp used_since?(device, at),
    do: DateTime.after?(device.last_seen_at || device.inserted_at, at)

  # The devices that are not revoked and that `active_devices/2` leaves
  # out: their time has run out.
  defp unused_devices(query, now) do
    from d in query,
      where:
        is_nil(d.revoked_at) and
          coalesce(d.last_seen_at, d.inserted_at) <=
            type(^unused_since(now), :utc_datetime_usec)
  end

  defp unused_since(now), do: DateTime.add(now, -@unused_days, :day)

  @doc "The device that holds `token`, unless it has been logged out."
  def get_device_by_token(token) when is_binary(token) do
    Repo.one(from d in active_devices(), where: d.token_hash == ^hash(token))
  end

  def get_device_by_token(_token), do: nil

  @doc "Whether the device `id` exists and can still log in."
  def active_device?(id), do: active_device(id) != nil

  defp active_device(id) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> Repo.one(from d in active_devices(), where: d.id == ^id)
      :error -> nil
    end
  end

  defp active_device(_id), do: nil

  @doc "Notes that a device has just been used, at most once a minute."
  def touch(%Device{} = device) do
    touch(device, @touch_every)
    :ok
  end

  # Only a device that can still log in is written to, so a use that comes
  # too late, or beside a logout, brings nothing back. Returns `false` for
  # one that the write found logged out.
  defp touch(device, every) do
    now = DateTime.utc_now()

    if device.last_seen_at == nil or DateTime.diff(now, device.last_seen_at) > every do
      {count, _} =
        Repo.update_all(from(d in active_devices(Device, now), where: d.id == ^device.id),
          set: [last_seen_at: now]
        )

      count == 1
    else
      true
    end
  end

  @doc """
  `active_device?/1` for a connection, which asks when it opens and then
  from time to time, and is use of the device. A tab or an app that stays
  connected makes no requests, and would otherwise be logged out while in
  use.

  The use is written down at most every #{div(@check_in_every, 60)} minutes. A device that was
  logged out between the look and the write is not logged in. A write that
  fails says nothing of that, and is left to the connection's next check.
  """
  def check_in(id) do
    case active_device(id) do
      nil -> false
      device -> note_use(device)
    end
  end

  defp note_use(device) do
    touch(device, @check_in_every)
  rescue
    error ->
      Logger.warning(
        "The use of a device was not recorded, and is at its next check: " <>
          Joseph.Failure.describe(:error, error, __STACKTRACE__)
      )

      true
  end

  @doc """
  Records the time zone a device's browser says it is in, an IANA name
  such as `America/Toronto`. The browser is taken at its word only as far
  as the time zone database knows the name: anything else is refused with
  `{:error, :invalid_time_zone}` and what was recorded before stays.

  The time of the report is kept too, so that the zone reported last can
  be told from the others. It is written again at most once a minute
  while the zone stays the same.
  """
  def report_time_zone(%Device{} = device, zone) do
    now = DateTime.utc_now()

    cond do
      not Joseph.Schedules.Zone.valid?(zone) ->
        {:error, :invalid_time_zone}

      device.time_zone == zone and device.time_zone_at != nil and
          DateTime.diff(now, device.time_zone_at) <= 60 ->
        {:ok, device}

      true ->
        Repo.update_all(from(d in Device, where: d.id == ^device.id),
          set: [time_zone: zone, time_zone_at: now]
        )

        {:ok, %{device | time_zone: zone, time_zone_at: now}}
    end
  end

  @doc "The zone the device `id` last reported, or `nil`."
  def time_zone(id) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> Repo.one(from d in Device, where: d.id == ^id, select: d.time_zone)
      :error -> nil
    end
  end

  @doc "The zone reported most recently by any device that can still log in, or `nil`."
  def last_time_zone do
    Repo.one(
      from d in active_devices(),
        where: not is_nil(d.time_zone),
        order_by: [desc: d.time_zone_at, desc: d.id],
        limit: 1,
        select: d.time_zone
    )
  end

  @doc """
  The zone reported most recently by a device that was logged in before
  `device` logged in, or `nil`. A device's own report, or one from a
  device that logged in after it, does not count: the clock on which a
  login is told to the user must not be one that login could set.
  """
  def time_zone_before(%Device{id: id, inserted_at: %DateTime{} = at}) do
    Repo.one(
      from d in Device,
        where:
          d.id != ^id and d.inserted_at < ^at and (is_nil(d.revoked_at) or d.revoked_at > ^at) and
            not is_nil(d.time_zone),
        order_by: [desc: d.time_zone_at, desc: d.id],
        limit: 1,
        select: d.time_zone
    )
  end

  def time_zone_before(%Device{}), do: nil

  @doc "Devices that can still log in, most recently used first."
  def list_devices do
    Repo.all(
      from d in active_devices(),
        order_by: [desc: coalesce(d.last_seen_at, d.inserted_at), desc: d.id]
    )
  end

  @doc """
  Logs a device out for good and closes any page it has open. The editor
  is restarted (`Joseph.Editor.Guard`), since a terminal the device opened
  there would otherwise go on running.

  The editor is shut and its restart asked for before the device is
  revoked, and the guard keeps that in a file. So a server that stops
  between the two starts with the editor still shut and the restart still
  owed, where the other order would leave a revoked device's terminals
  running with nothing left to say so.

  Once the device is revoked its pages are closed before anything else is
  done, so that nothing which fails after that can leave one open.

  `by` is the device it is done from, which is kept with it
  (`logged_out_elsewhere?/1`).
  """
  def revoke_device(id, by \\ nil) do
    # Not `active_device?/1`: a device whose time has run out can log in
    # no more, and still has to be revoked.
    if unrevoked?(id) do
      Joseph.Editor.Guard.restart()
      revoke(from(d in Device, where: is_nil(d.revoked_at)), id, by && by.id)
    end

    :ok
  end

  # Revokes the device `id` if it is one of `query` as the write is made,
  # and says whether it was. That the editor has to be restarted for it is
  # recorded by the same write, so neither is ever there without the other.
  defp revoke(query, id, by) do
    {count, _} =
      Repo.update_all(from(d in query, where: d.id == ^id),
        set: [
          revoked_at: DateTime.utc_now(),
          revoked_by: by,
          editor_restart_owed: Joseph.Editor.socket() != nil
        ]
      )

    if count == 1 do
      JosephWeb.Endpoint.broadcast(live_socket_id(id), "disconnect", %{})
      # The editor that is running now is the one to end. After
      # `revoke_device/2` that is the one already held, unless it
      # restarted while the revoke waited for the database, and the device
      # was let into the new one.
      Joseph.Editor.Guard.restart()
      clear_outbox(id)
    end

    count == 1
  end

  @doc """
  Whether a device was logged out and the editor has not been restarted
  for it yet (`Joseph.Editor.Guard`).
  """
  def editor_restart_owed?, do: Repo.exists?(from d in Device, where: d.editor_restart_owed)

  @doc "Records that the editor has restarted, for every logout so far."
  def editor_restarted do
    Repo.update_all(from(d in Device, where: d.editor_restart_owed),
      set: [editor_restart_owed: false]
    )

    :ok
  end

  defp unrevoked?(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> Repo.exists?(from d in Device, where: d.id == ^id and is_nil(d.revoked_at))
      :error -> false
    end
  end

  @doc """
  Revokes the devices that have gone unused for #{@unused_days} days at
  `now`, as `revoke_device/2` does, and returns how many there were, or
  `:all_unused` when there are some and no other device is in use. They
  could not log in any more as it was. This ends what is left of them,
  such as a terminal in the editor and what waited for their app.

  Whether a device is unused is asked again by the write that revokes it,
  so one that checked in since it was listed stays logged in, and the
  editor is left alone.

  With `:all_unused` nothing is revoked. A clock that is weeks ahead makes
  every device look unused, and a revoked one stays logged out when the
  clock is right again. If the user really has been away, the devices are
  refused all the same, and they are revoked once the user has logged in.
  What they left in the editor is ended by `Joseph.Auth.Expiry`, which can
  be done on a wrong clock too.
  """
  def revoke_unused(now \\ DateTime.utc_now()) do
    ids = Repo.all(from d in unused_devices(Device, now), select: d.id)

    if ids != [] and not Repo.exists?(active_devices(Device, now)) do
      :all_unused
    else
      Enum.count(ids, fn id ->
        revoked? = revoke(unused_devices(Device, now), id, nil)

        if revoked?,
          do:
            Logger.info(
              "Device #{id} was not used for #{@unused_days} days and has been logged out"
            )

        revoked?
      end)
    end
  end

  # What waited for the device's Android app is the words of
  # notifications, which are not kept for a device that cannot come for
  # them. The device is logged out whether or not they can be deleted now:
  # `Joseph.Phone.Outbox.prune/1` deletes them later if not.
  defp clear_outbox(id) do
    Joseph.Phone.Outbox.clear(id)
  catch
    kind, reason ->
      Logger.warning(
        "The notifications kept for a device that was logged out were not deleted, and are " <>
          "deleted at the next clean-up: " <>
          Joseph.Failure.describe(kind, reason, __STACKTRACE__)
      )
  end

  @doc """
  Whether a device is known to have been logged out from another one.
  `false` when it logged itself out, or it is not known who did.
  """
  def logged_out_elsewhere?(%Device{revoked_at: at, revoked_by: by, id: id}),
    do: at != nil and by != nil and by != id

  @doc "The ID that names every live page of a device, for disconnecting them."
  def live_socket_id(device_id), do: "devices:" <> device_id

  @doc """
  Subscribes the caller to new devices: it gets `{:device_logged_in,
  device}` each time a browser or the app logs in, by any route.
  """
  def subscribe, do: Phoenix.PubSub.subscribe(Joseph.PubSub, @topic)

  @doc """
  How a device logged in, in words that follow "logged in": `with the
  password`, `with a login code` (the short code `joseph login` shows,
  typed on the login page, which is how the installed app logs in),
  `with a login link`, or `with a login link or code` for a device made
  before the two were told apart.
  """
  def how(%Device{method: "password"}), do: "with the password"
  def how(%Device{method: "code"}), do: "with a login code"
  def how(%Device{method: "link"}), do: "with a login link"
  def how(%Device{}), do: "with a login link or code"

  @doc """
  A login in a line, for a notice to the user, beginning with what the
  server knows for certain: `with the password at 14:32 CET on 15
  December, from a browser reported as Chrome on Linux (ID 3f2a9c1b)`.
  The name is what the browser said of itself (see the moduledoc), masked
  like any text that goes into a notification. The ID (`short_id/1`) is
  the server's, and the list of logged-in browsers in Settings shows it
  beside the same time, so two browsers that report the same name can be
  told apart there. Nothing else about the login is in it: no token, code
  or address.
  """
  def login_line(%Device{id: nil} = device),
    do: "#{how(device)} at #{login_time(device)}, #{reported_as(device)}"

  def login_line(%Device{} = device),
    do: "#{how(device)} at #{login_time(device)}, #{reported_as(device)} (ID #{short_id(device)})"

  @doc """
  The first eight characters of a device's id, which the notices of a
  login and the list of logged-in browsers show to match one to the
  other. It is no secret: the id is not what logs a browser in.
  """
  def short_id(%Device{id: id}) when is_binary(id), do: String.slice(id, 0, 8)

  @doc """
  Where a login came from, as its browser told it: `from a browser
  reported as Chrome on Linux`, or `from a browser that gave no name`.
  """
  def reported_as(%Device{} = device) do
    case Joseph.Secrets.masked(device.name || "", timeout: 2_000) do
      "" -> "from a browser that gave no name"
      name -> "from a browser reported as #{name}"
    end
  end

  @doc """
  When a device logged in, on the user's clock as the devices logged in
  before it had last reported it (`Joseph.Schedules.Zone.before_login/1`),
  or in the configured zone, or in UTC: `14:32 CET on 15 December`. The
  zone was set at the login, so the time in a notice stays the time in
  Settings.
  """
  def login_time(%Device{} = device) do
    at = device.inserted_at || DateTime.utc_now()

    local =
      try do
        {zone, _source} = Joseph.Schedules.Zone.before_login(device)
        Joseph.Schedules.Zone.local(at, zone)
      rescue
        _ -> at
      catch
        # A database that does not answer must not cost the notice.
        :exit, _ -> at
      end

    Calendar.strftime(local, "%H:%M %Z on %-d %B")
  end

  @unseen_window_hours 24

  @doc """
  The logins of other devices that a page of `device` has to show, oldest
  first, those logged out since among them. None of them is one the
  device has said it was shown. They are

  - the logins after its own in the last day, or after the place it took
    from its browser's older record while that one was there
    (`there_for?/2`); and
  - the logins nobody has been told of (`alerted_at`), before its own or
    after it. In the last day they are shown on every device. After that
    they are shown until a page of one device has shown them.

  The second kind is for a user who logs in again, their browser logged
  out or its cookie gone, when someone else's login was the one before:
  their new session may be the first that can say so.

  Nothing is marked here: a page that is in the
  background, or loses its connection before the notice reaches it, has
  shown nothing, so a page says what it showed with `logins_seen/2`
  once it is on screen.
  """
  def unseen_logins(%Device{id: id} = device, now \\ DateTime.utc_now()) do
    mark = device.logins_seen_seq || 0
    own = device.login_seq || 0
    since = DateTime.add(now, -@unseen_window_hours, :hour)
    # A browser that took its older record's place was there from then,
    # except while that record was logged out (`there_for?/2`).
    place = device.place_seq || own
    until = device.place_until || now

    # Whoever else has a mark at the login or past it was shown it.
    shown =
      from e in Device,
        where: e.id not in [^id, parent_as(:login).id],
        where: e.logins_seen_seq >= parent_as(:login).login_seq

    Repo.all(
      from d in Device,
        as: :login,
        where: d.id != ^id and d.login_seq > ^mark,
        where:
          d.login_seq > ^own or is_nil(d.alerted_at) or
            (d.login_seq > ^place and d.inserted_at < ^until),
        where: d.inserted_at > ^since or (is_nil(d.alerted_at) and not exists(shown)),
        order_by: [asc: d.login_seq]
    )
  end

  @doc """
  Records that a page of `device` has shown the logins of the devices
  `ids`, on screen. The device's mark (`logins_seen_seq`) moves past the
  unseen logins, oldest first, as far as each of them is among `ids`, and
  stops at the first that is not, so a login shown later or out of order
  is not skipped. The mark is a login's number and not its time, so a
  login recorded after this one is beyond the mark whatever its time.
  Ids that are not unseen logins are ignored.
  """
  def logins_seen(%Device{} = device, ids) when is_list(ids) do
    seen = MapSet.new(ids)
    # The page's own copy of the device may be old; the mark is the row's.
    device = Repo.get(Device, device.id) || device

    device
    |> unseen_logins()
    |> Enum.take_while(&MapSet.member?(seen, &1.id))
    |> List.last()
    |> case do
      nil -> :ok
      %Device{login_seq: seq} -> mark_logins_seen(device, seq)
    end
  end

  # Records that `device` has been shown every login up to number `seq`.
  defp mark_logins_seen(%Device{id: id}, seq) do
    Repo.update_all(
      from(d in Device,
        where: d.id == ^id and (is_nil(d.logins_seen_seq) or d.logins_seen_seq < ^seq)
      ),
      set: [logins_seen_seq: seq]
    )

    :ok
  end

  @doc """
  Numbers the logins that have no number, after all the others and in
  the order of their times. The release before the numbers left them so,
  if it was run again for a while after the update.
  """
  def number_logins do
    Repo.transact(fn ->
      from(d in Device, where: is_nil(d.login_seq), order_by: [asc: d.inserted_at, asc: d.id])
      |> Repo.all()
      |> Enum.each(&(&1 |> Ecto.Changeset.change(login_seq: next_login_seq()) |> Repo.update!()))

      {:ok, :ok}
    end)

    :ok
  end

  defp next_login_seq, do: (Repo.aggregate(Device, :max, :login_seq) || 0) + 1

  @doc """
  The devices whose logins no other device has been told of
  (`Joseph.Push.Notifier`), oldest first, those since logged out among
  them. There is no limit on their age: a login made just before the
  server was off for days is still news.

  With `among`, only those that one of the devices `among` may have been
  there for (`there_for/2`) and whose page has not shown them
  (`logins_seen_seq`), and none when it is empty. The others are for a
  page to show, as no notification would be sent of them, and loading
  them every hour would cost more with every login there has been.
  """
  def unalerted_logins do
    Repo.all(
      from d in Device,
        where: is_nil(d.alerted_at) and not is_nil(d.login_seq),
        order_by: [asc: d.login_seq]
    )
  end

  def unalerted_logins(among) do
    ids = Enum.to_list(among)

    if ids == [] do
      []
    else
      there =
        from r in Device,
          where: r.id in ^ids and r.id != parent_as(:login).id,
          where: coalesce(r.place_seq, r.login_seq) < parent_as(:login).login_seq,
          where: is_nil(r.revoked_at) or r.revoked_at > parent_as(:login).inserted_at,
          where:
            coalesce(r.last_seen_at, r.inserted_at) >
              datetime_add(parent_as(:login).inserted_at, ^(-@unused_days), "day"),
          where: coalesce(r.logins_seen_seq, 0) < parent_as(:login).login_seq

      Repo.all(
        from d in Device,
          as: :login,
          where: is_nil(d.alerted_at) and not is_nil(d.login_seq),
          where: exists(there),
          order_by: [asc: d.login_seq]
      )
    end
  end

  @doc """
  The devices that were there for at least one of `logins`: logged in
  before the last of them (`there_for?/2`), and not logged out, or unused
  for too long, before the first. With `among`, only those of the
  devices with those ids.
  """
  def there_for(logins, among \\ nil)

  def there_for([], _among), do: []

  def there_for([%Device{} | _] = logins, among) do
    last = logins |> Enum.map(& &1.login_seq) |> Enum.max()
    first = logins |> Enum.map(& &1.inserted_at) |> Enum.min(DateTime)
    ids = if among, do: Enum.to_list(among)

    query =
      if ids,
        do: from(d in Device, where: d.id in ^ids),
        else: Device

    Repo.all(
      from d in query,
        where: coalesce(d.place_seq, d.login_seq) < ^last,
        where: is_nil(d.revoked_at) or d.revoked_at > ^first,
        where:
          coalesce(d.last_seen_at, d.inserted_at) >
            type(^unused_since(first), :utc_datetime_usec),
        order_by: [asc: d.login_seq]
    )
  end

  @doc """
  Whether `device` was logged in when `login` was made: it had logged in
  before it, and had not been logged out or gone unused for too long. A
  browser that logged in again
  and claimed its push subscription was there from the login it had
  before (`place_seq`), but not while that one was logged out
  (`place_until`). No device is there for its own login.
  """
  def there_for?(%Device{} = device, %Device{} = login) do
    device.id != login.id and
      (is_nil(device.revoked_at) or DateTime.after?(device.revoked_at, login.inserted_at)) and
      used_since?(device, unused_since(login.inserted_at)) and
      (device.login_seq < login.login_seq or held_place?(device, login))
  end

  defp held_place?(%Device{place_seq: nil}, _login), do: false

  defp held_place?(%Device{place_seq: place, place_until: until}, login) do
    place < login.login_seq and (is_nil(until) or DateTime.after?(until, login.inserted_at))
  end

  @doc """
  Records that another device has been told of these devices' logins. A
  login nobody was told of is not to be marked, or `unseen_logins/1`
  would keep it from the user's next session.
  """
  def mark_alerted(devices, at \\ DateTime.utc_now()) do
    ids = Enum.map(devices, & &1.id)

    Repo.update_all(from(d in Device, where: d.id in ^ids and is_nil(d.alerted_at)),
      set: [alerted_at: at]
    )

    :ok
  end

  # Every way in ends here, so every new device is announced.
  defp create_device(name, method) do
    token = random_token()

    zone = login_zone()

    # The transaction holds the database's one write lock, so no two
    # logins get the same number and none is recorded out of order.
    {:ok, device} =
      Repo.transact(fn ->
        {:ok,
         Repo.insert!(%Device{
           name: name |> to_string() |> String.slice(0, 80),
           method: method,
           token_hash: hash(token),
           last_seen_at: DateTime.utc_now(),
           login_seq: next_login_seq(),
           login_zone: zone
         })}
      end)

    announce(device)
    {:ok, device, token}
  end

  # The zone the login will be told in: the user's as the devices before
  # it have reported it, or the configured one, or UTC. It is kept with
  # the login, so that neither the new device nor a later report changes
  # what time a login is said to have been at.
  defp login_zone do
    {zone, _source} = Joseph.Schedules.Zone.of_user()
    zone
  rescue
    error ->
      Logger.warning(
        "No time zone for a new login: #{Joseph.Failure.describe(:error, error, __STACKTRACE__)}"
      )

      nil
  catch
    # A database that does not answer must not stop the login here.
    :exit, _ -> nil
  end

  # Telling the others must never be what stops a login.
  defp announce(%Device{} = device) do
    Logger.info("New device #{device.id} logged in #{how(device)}: #{inspect(device.name)}")
    Phoenix.PubSub.broadcast(Joseph.PubSub, @topic, {:device_logged_in, device})
    :ok
  rescue
    error ->
      Logger.warning(
        "New device not announced: #{Joseph.Failure.describe(:error, error, __STACKTRACE__)}"
      )
  end

  defp random_token,
    do: @token_bytes |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

  # Eight characters from an alphabet of 32, which is 40 bits: enough for
  # five minutes behind the throttle. I, L, O and U are left out. A code
  # that could be taken for a ticket's key, a range, a time or a size
  # (`TEST-1234`, `2025-2026`, `10AM-12PM`) is drawn again, which leaves
  # 39 bits, so that the masking finds every code that is printed
  # (`Joseph.Secrets.Rules.login_code_pattern/0`).
  @code_alphabet ~c"0123456789ABCDEFGHJKMNPQRSTVWXYZ"

  defp random_code do
    code =
      for <<index::5 <- :crypto.strong_rand_bytes(5)>>, into: "" do
        <<Enum.at(@code_alphabet, index)>>
      end

    if Regex.match?(~r/#{Joseph.Secrets.Rules.login_code_pattern()}/, code),
      do: code,
      else: random_code()
  end

  defp hash(token), do: :sha256 |> :crypto.hash(token) |> Base.encode16(case: :lower)

  defp derive(password, salt, iterations) do
    :sha256 |> :crypto.pbkdf2_hmac(password, salt, iterations, 32) |> Base.encode64()
  end
end
