defmodule JosephWeb.Place do
  @moduledoc """
  The place a reader has in a conversation, which a page keeps when it
  connects again.

  A page that lost its connection joins again as a new process, which
  knows nothing of what the old one had drawn. Left to itself it draws the
  latest messages, and a reader who had gone back finds the messages they
  were reading gone.

  So the list of messages carries its place in `data-place` (`attr/5`):
  the page it is on, the conversation, the number of the first message it
  holds, and `end` when the page says that it held the conversation's
  last message too. `assets/js/place.js` sends the attribute back with
  every join, as the connect parameter `place`, without `end` for a
  reader who is not scrolled to the end of the page. The page reads it in
  its `mount/3` (`read/2`) and draws from that message on.

  The page as it is first sent has no place, so only a page that was
  connected before sends one. The parameter comes from the browser and is
  not to be trusted. `read/2` gives a place only for the page that asks,
  and the page uses it only for the conversation it names, and only up to
  a limit of its own: `JosephWeb.DashboardLive` draws the latest page for
  a place that is more than a thousand messages back, and
  `JosephWeb.HistoryLive` reads a window of the 400 messages it holds at
  most: the last 400 from the place on for a reader who was at the end
  of the conversation, so that the page comes back to the end, and the
  first 400 for any other.
  """

  import Phoenix.LiveView, only: [connected?: 1, get_connect_params: 1]

  # Longer than any place `attr/5` writes.
  @max_bytes 100
  # The largest number an event can have: SQLite's integers are signed and
  # 64 bits wide, and a query that is given a larger one fails.
  @max_seq 9_223_372_036_854_775_807

  @doc """
  What the list of messages of `page` carries in `data-place`: nothing
  until the page is connected, or while it holds no message. `at_end?`
  is for a page that can be on an earlier part of its conversation.
  """
  def attr(socket, page, conversation, first, at_end? \\ false)

  def attr(socket, page, conversation, first, at_end?)
      when is_atom(page) and is_binary(conversation) and is_integer(first) do
    if connected?(socket),
      do: "#{page}:#{conversation}:#{first}" <> if(at_end?, do: ":end", else: "")
  end

  def attr(_socket, _page, _conversation, _first, _at_end?), do: nil

  @doc """
  The place the browser sent for `page` as it joined: `{conversation,
  first, at_end?}`, or nil when it sent none, or one that `attr/5` would
  not have written for this page. Only `mount/3` can call it.
  """
  def read(socket, page) when is_atom(page) do
    with %{"place" => place} when is_binary(place) and byte_size(place) <= @max_bytes <-
           get_connect_params(socket),
         [name, conversation, first | rest] when rest in [[], ["end"]] <-
           String.split(place, ":"),
         true <- name == Atom.to_string(page),
         {first, ""} when first > 0 and first <= @max_seq <- Integer.parse(first) do
      {conversation, first, rest != []}
    else
      _ -> nil
    end
  end
end
