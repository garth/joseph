defmodule Joseph.Drafts do
  @moduledoc """
  Stashed drafts: messages the user began in the conversation and put
  aside, to take back later.

  They are kept in the database, so they are there after a reload or a
  restart of the server, and on every device that is logged in. There is
  one user and one conversation with Joseph, so there is one list. A draft
  does not belong to one of Joseph's sessions, because resetting the
  conversation makes a new session and the user's unsent words should not
  go with the old one.

  The text is kept exactly as it was typed, line breaks and white space
  included. Every change is broadcast, so each open page shows the same
  list.
  """

  import Ecto.Query

  alias Joseph.Drafts.Draft
  alias Joseph.Repo

  @pubsub Joseph.PubSub
  @topic "drafts"

  # Far more than anyone types, and a stop to a page that sends something
  # huge.
  @max_length 100_000

  @doc "Subscribes the caller to `:drafts_changed` messages."
  def subscribe, do: Phoenix.PubSub.subscribe(@pubsub, @topic)

  @doc "The drafts, newest first."
  def list do
    Repo.all(from d in Draft, order_by: [desc: d.inserted_at, desc: d.id])
  end

  @doc """
  Stashes `body`. White space alone is not a draft (`{:error, :empty}`),
  and neither is text beyond the limit (`{:error, :too_long}`).
  """
  def stash(body, device \\ nil) when is_binary(body) do
    with {:ok, draft} <- insert(body, device) do
      changed()
      {:ok, draft}
    end
  end

  @doc """
  Takes a draft out of the list and returns its text as `{:ok, body}`. A
  draft that is no longer there, as when another device took it first, is
  `{:error, :not_found}`.
  """
  def take(id) do
    case get(id) do
      %Draft{} = draft ->
        Repo.delete!(draft)
        changed()
        {:ok, draft.body}

      nil ->
        {:error, :not_found}
    end
  end

  @doc "Deletes a draft without restoring it. Deleting one that has gone is fine."
  def delete(id) do
    with %Draft{} = draft <- get(id), do: Repo.delete!(draft)
    changed()
    :ok
  end

  defp get(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> Repo.get(Draft, id)
      :error -> nil
    end
  end

  defp insert(body, device) do
    cond do
      String.trim(body) == "" -> {:error, :empty}
      String.length(body) > @max_length -> {:error, :too_long}
      true -> {:ok, Repo.insert!(%Draft{body: body, device: device})}
    end
  end

  defp changed, do: Phoenix.PubSub.broadcast(@pubsub, @topic, :drafts_changed)
end
