defmodule Joseph.Topics.MessageTopic do
  @moduledoc """
  A message filed under a topic. The message is an event of Joseph's
  session (`session_id`, `seq`), and `source` says who filed it. See
  `Joseph.Topics`.
  """

  use Ecto.Schema

  @primary_key false

  schema "message_topics" do
    field :session_id, :binary_id
    field :seq, :integer
    field :topic_id, :integer
    field :source, :string

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
