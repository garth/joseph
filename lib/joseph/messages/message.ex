defmodule Joseph.Messages.Message do
  @moduledoc """
  A message from one task to its peer (`Joseph.Messages`). `body` is the
  text after masking; the raw text is kept nowhere.

  `state` is `queued` once the message is an input of the receiver's,
  whose own state then says how far it has got (`input_seq` names it), or
  else one the message never left: `held` (a chain of its link is
  paused), `cancelled` (Joseph ended the chain) or `undelivered` (the
  receiver closed before it read the message, or had closed when the
  chain was resumed; `undelivered_reported_at` says when the sender was
  told). A message over the sender's daily limit is refused and not kept.
  """

  use Ecto.Schema

  schema "messages" do
    field :chain_id, :integer
    field :hop, :integer
    field :from_id, :binary_id
    field :to_id, :binary_id
    field :link_id, :integer
    field :reply_to, :integer
    field :body, :string
    field :expects_reply, :boolean, default: false
    field :state, :string
    field :held_reason, :string
    field :input_seq, :integer
    field :key, :string
    field :no_reply_reported_at, :utc_datetime_usec
    field :undelivered_reported_at, :utc_datetime_usec

    timestamps(type: :utc_datetime_usec)
  end

  @doc "The message's ID as agents see it: `m_81`."
  def ref(%__MODULE__{id: id}), do: "m_#{id}"
  def ref(id) when is_integer(id), do: "m_#{id}"
end
