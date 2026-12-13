defmodule Joseph.History.Mask do
  @moduledoc """
  The masked copy of one event of Joseph's conversations, identified like
  the event by `session_id` and `seq` (see `Joseph.History.Masks`).

    * `version`, the rules and projection it was made by
      (`Joseph.History.Masks.version/0`); a copy of another version is
      not read
    * `kind`: `user`, `reaction`, `report`, `joseph`, `joseph_reaction`
      or `compact_failed`
    * `payload`, the fields of the event's payload an agent may be given,
      every string masked
    * `sender`, the event's sender, masked
    * `folded`, the masked text of a message (`user` or `joseph`),
      casefolded, which a search matches; nil for anything else
    * `withheld`, why a string was withheld (`too_large`, `timeout`,
      `match_limit`, `error`), or nil
  """

  use Ecto.Schema

  @primary_key false

  schema "event_masks" do
    field :session_id, :binary_id, primary_key: true
    field :seq, :integer, primary_key: true
    field :version, :string
    field :kind, :string
    field :payload, :map, default: %{}
    field :sender, :string
    field :folded, :string
    field :withheld, :string

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
