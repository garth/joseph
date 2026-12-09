defmodule Joseph.Attachments.Attachment do
  @moduledoc """
  A file the user attached to a message.

  `name` is what the browser called the file, kept for people to read and
  never used as a path. `stored_name` is the name the server gave the file
  on disk. `content_type` is what the server made of the file, not what
  the browser said. `session_id` is the session the message went to.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: false}

  schema "attachments" do
    field :session_id, :binary_id
    field :name, :string
    field :stored_name, :string
    field :content_type, :string
    field :size, :integer
    field :device, :string

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
