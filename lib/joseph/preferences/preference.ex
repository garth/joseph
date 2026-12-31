defmodule Joseph.Preferences.Preference do
  @moduledoc """
  One setting the user chose in the web app, by the name of the policy key
  it stands in for. The folder that `Joseph.Workspaces.Copy.claim/0`
  claims is kept here too, under a key of its own.
  """

  use Ecto.Schema

  @primary_key {:key, :string, autogenerate: false}

  schema "preferences" do
    field :value, :string

    timestamps(type: :utc_datetime_usec)
  end
end
