defmodule Joseph.Drafts do
  @moduledoc """
  Stashed drafts: messages the user began in the conversation and put
  aside, to take back later.

  They are kept in the database, so they are there after a reload or a
  restart of the server, and on every device that is logged in. There is
  one user and one conversation with Joseph, so there is one list. A draft
  does not belong to a coordinator session, because resetting the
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
  Takes a draft out of the list and returns its text.

  `current` is what the message box holds at that moment. If it is more
  than white space it is stashed in the same transaction, so that taking a
  draft swaps it with what was being typed and loses neither. Returns
  `{:ok, body, stashed}`, where `stashed` is the draft made from `current`
  or `nil`. A draft that is no longer there, as when another device took
  it first, is `{:error, :not_found}`, and then nothing is stashed.
  """
  def take(id, current \\ "", device \\ nil) do
    result =
      Repo.transaction(fn ->
        with %Draft{} = draft <- get(id),
             {:ok, stashed} <- stash_current(current, device) do
          Repo.delete!(draft)
          {draft.body, stashed}
        else
          nil -> Repo.rollback(:not_found)
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    with {:ok, {body, stashed}} <- result do
      changed()
      {:ok, body, stashed}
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

  defp stash_current(current, device) do
    case insert(current, device) do
      {:error, :empty} -> {:ok, nil}
      other -> other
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
