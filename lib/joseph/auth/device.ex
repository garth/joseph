defmodule Joseph.Auth.Device do
  @moduledoc "A browser that has logged in, and how."

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}

  schema "devices" do
    field :name, :string
    field :token_hash, :string
    # How it logged in: `link`, `code` or `password`, or `link_or_code`
    # for a device made before the two were told apart (15 December 2026).
    field :method, :string
    field :last_seen_at, :utc_datetime_usec
    field :revoked_at, :utc_datetime_usec
    # The device it was logged out from, which is its own id when it
    # logged itself out. `nil` when that is not known.
    field :revoked_by, :binary_id
    # Whether the editor has still to be restarted for this logout
    # (`Joseph.Editor.Guard`). Set by the write that sets `revoked_at`.
    field :editor_restart_owed, :boolean, default: false
    # The logins in the order they were recorded, from 1. Two logins can
    # have the same time, and one can be recorded after another with a
    # later time, but never with a higher number.
    field :login_seq, :integer
    # The number of the login this browser had before, when it logged in
    # again and claimed the push subscription of its older record
    # (`Joseph.Push.subscribe/2`). It has been there since then, so it is
    # told of the logins in between. `nil` when it claimed none.
    field :place_seq, :integer
    # When the older record was logged out, if it was: the browser was not
    # there from then until its own login, so it is not told of a login
    # made in that time. `nil` when it was there all along.
    field :place_until, :utc_datetime_usec
    # The number of the newest login of another device that this one has
    # been shown, with every one before it.
    field :logins_seen_seq, :integer
    # When another device had been told of this one's login
    # (`Joseph.Push.Notifier`), `nil` for as long as none has. A page that
    # shows the login does not set it.
    field :alerted_at, :utc_datetime_usec
    # The IANA zone the time of this login is told in, set at the login.
    field :login_zone, :string
    # The IANA zone the browser last reported, and when it did.
    field :time_zone, :string
    field :time_zone_at, :utc_datetime_usec

    timestamps(type: :utc_datetime_usec)
  end
end
