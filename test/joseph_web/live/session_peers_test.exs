defmodule JosephWeb.SessionPeersTest do
  @moduledoc """
  What a task's page shows of the tasks Joseph linked it to: the Peers
  section with each link's chains, and messages titled with the names of
  their sender and receiver.
  """

  use JosephWeb.ConnCase

  import Joseph.SessionHelpers
  import Phoenix.LiveViewTest

  alias Joseph.Messages
  alias Joseph.Sessions

  setup do
    stop_sessions_on_exit()
    joseph = running_session(%{kind: "coordinator", name: "coordinator"})

    [author, reviewer] =
      for name <- ["author", "reviewer"] do
        task = running_session(%{name: name, harness: "claude-code", parent_id: joseph.id})
        {:ok, task} = Sessions.set_status(task.id, "idle")
        task
      end

    {:ok, link} = Messages.link(joseph, author.id, reviewer.id, "review of PR 240")
    %{author: author, reviewer: reviewer, link: link}
  end

  test "the Peers section names each peer, what the link is for and its chains",
       %{conn: conn, author: author, reviewer: reviewer, link: link} do
    {:ok, sent} =
      Messages.send_message(Sessions.get_session(reviewer.id), %{
        to: author.id,
        body: "Is the retry capped?",
        expects_reply: true
      })

    {:ok, view, _html} = live(conn, ~p"/sessions/#{author.id}")

    assert has_element?(
             view,
             "#peers #peer-#{link.id} a[href='/sessions/#{reviewer.id}']",
             "reviewer"
           )

    assert has_element?(view, "#peer-#{link.id}", "review of PR 240")
    assert has_element?(view, "#peer-#{link.id}-#{sent.chain}[data-status=active]", "1 hop")

    # The message is titled with its sender's name, linked to its page.
    assert has_element?(
             view,
             "#events a[id$='-peer'][href='/sessions/#{reviewer.id}']",
             "reviewer"
           )

    {:ok, view, _html} = live(conn, ~p"/sessions/#{reviewer.id}")
    assert has_element?(view, "#events a[id$='-peer'][href='/sessions/#{author.id}']", "author")
  end

  test "a task with no peers has no Peers section", %{conn: conn} do
    lone = running_session(%{name: "lone", harness: "claude-code"})
    {:ok, view, _html} = live(conn, ~p"/sessions/#{lone.id}")
    refute has_element?(view, "#peers")
  end
end
