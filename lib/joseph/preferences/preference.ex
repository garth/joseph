defmodule Joseph.Preferences.Preference do
  @moduledoc "One setting the user chose in the web app, by the name of the policy key it stands in for."

  use Ecto.Schema

  @primary_key {:key, :string, autogenerate: false}

  schema "preferences" do
    field :value, :string

    timestamps(type: :utc_datetime_usec)
  end
end
