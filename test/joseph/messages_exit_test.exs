defmodule Joseph.MessagesExitTest do
  @moduledoc """
  The exit cases of the messaging plan's first phase, driven through the
  tools the agents have: an author and a reviewer on one repository go
  through two rounds of review with no turn of Joseph's between them, and
  a forced loop pauses and is ended by Joseph. Also what each harness's
  worker instructions say about peers.
  """

  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Harness.Fake
  alias Joseph.MCP.Tools
  alias Joseph.Messages.Chain
  alias Joseph.Sessions
  alias Joseph.Sessions.Session

  @repo "app"

  setup do
    stop_sessions_on_exit()
    Fake.observe()

    root = Path.join(System.tmp_dir!(), "joseph-messages-#{System.unique_integer([:positive])}")
    repo = Path.join(root, @repo)
    File.mkdir_p!(repo)

    for args <- [
          ["init", "--quiet", "--initial-branch=main"],
          ["commit", "--quiet", "--allow-empty", "-m", "first"]
        ] do
      {_, 0} =
        System.cmd("git", ["-c", "user.name=Test", "-c", "user.email=test@example.com" | args],
          cd: repo,
          stderr_to_stdout: true
        )
    end

    paths = Application.get_env(:joseph, :paths)

    Application.put_env(
      :joseph,
      :paths,
      Keyword.merge(paths,
        workspaces: Path.join(root, "workspaces"),
        config: Path.join(root, "config")
      )
    )

    Application.put_env(:joseph, :repos, %{@repo => repo})

    on_exit(fn ->
      Application.put_env(:joseph, :paths, paths)
      Application.delete_env(:joseph, :repos)
      File.rm_rf!(root)
    end)

    %{joseph: running_session(%{kind: "coordinator", name: "coordinator"})}
  end

  defp start(joseph, args) do
    assert {:ok, %{task: %{id: id}}} = Tools.call(joseph, "start_task", args)
    assert_receive {:harness, :start, ^id, brief}
    {Sessions.get_session(id), brief}
  end

  defp given(task) do
    id = task.id
    assert_receive {:harness, op, ^id, text} when op in [:send, :resume, :interject]
    text
  end

  # A turn of `task`'s agent, which calls `fun` and ends.
  defp turn(task, fun \\ fn -> :ok end) do
    :ok = Sessions.signal(task.id, "turn_started")
    result = fun.()
    :ok = Sessions.signal(task.id, "turn_ended")
    result
  end

  defp tool(task, name, args), do: Tools.call(Sessions.get_session(task.id), name, args)

  defp reports(joseph) do
    for input <- Sessions.list_inputs(joseph.id), do: Jason.decode!(input.body)["type"]
  end

  test "an author and a reviewer go through two rounds with no turn of Joseph's", %{
    joseph: joseph
  } do
    {author, _} =
      start(joseph, %{
        "brief" => "Fix the retry bug and open a PR",
        "name" => "author",
        "workspace" => %{"type" => "repo", "repo" => @repo}
      })

    turn(author)

    {reviewer, brief} =
      start(joseph, %{
        "brief" => "Review the author's PR",
        "name" => "reviewer",
        "workspace" => %{"type" => "repo", "repo" => @repo},
        "peers" => [author.id],
        "peer_purpose" => "review of the retry PR"
      })

    assert brief =~ ~s|"author" (task #{author.id}), in a repo workspace on app|
    assert given(author) =~ "Joseph has linked your task"
    turn(author)

    assert {:ok, %{peers: [peer]}} = tool(reviewer, "list_peers", %{})
    assert %{task_id: id, name: "author", purpose: "review of the retry PR"} = peer
    assert id == author.id

    for round <- 1..2 do
      sent =
        turn(reviewer, fn ->
          {:ok, sent} =
            tool(reviewer, "send_message", %{
              "to" => "author",
              "body" => "Round #{round}: the retry has no cap.",
              "expects_reply" => true
            })

          sent
        end)

      assert %Session{attention: "awaiting_peer"} = Sessions.get_session(reviewer.id)
      assert given(author) =~ "Round #{round}: the retry has no cap."

      turn(author, fn ->
        assert {:ok, %{chain: chain}} =
                 tool(author, "send_message", %{
                   "to" => reviewer.id,
                   "body" => "Capped, round #{round}."
                 })

        assert chain == sent.chain
      end)

      assert given(reviewer) =~ "Capped, round #{round}."
    end

    :ok = Sessions.signal(reviewer.id, "turn_started")

    assert {:ok, _} =
             tool(reviewer, "complete_task", %{
               "outcome" => "Approved after two rounds: the retry is capped."
             })

    # Joseph heard nothing until the reviewer finished, and then only that.
    assert reports(joseph) == ["task_completed"]
    [report] = for input <- Sessions.list_inputs(joseph.id), do: Jason.decode!(input.body)
    assert %{"sent" => 2, "received" => 2} = report["payload"]["messages"]
    assert [%Chain{status: "active"}] = Repo.all(Chain)

    assert {:ok, %{messages: messages}} =
             Tools.call(joseph, "get_task", %{"task_id" => author.id})

    assert messages.sent == 2
  end

  test "a forced loop pauses, and Joseph ends it", %{joseph: joseph} do
    {a, _} =
      start(joseph, %{"brief" => "Say thanks", "name" => "a", "workspace" => %{"type" => "none"}})

    turn(a)

    {b, _} =
      start(joseph, %{"brief" => "Say thanks", "name" => "b", "workspace" => %{"type" => "none"}})

    turn(b)

    assert {:ok, %{link: _}} =
             Tools.call(joseph, "link_tasks", %{"a" => a.id, "b" => b.id, "purpose" => "thanks"})

    for task <- [a, b] do
      assert given(task) =~ "Joseph has linked"
      turn(task)
    end

    # Each answers the other with the same words, in the turn the other's
    # message began.
    {:ok, _} = turn(a, fn -> tool(a, "send_message", %{"to" => "b", "body" => "Thanks!"}) end)

    results =
      for _round <- 1..2, {from, to} <- [{b, a}, {a, b}] do
        given(from)
        turn(from, fn -> tool(from, "send_message", %{"to" => to.name, "body" => "Thanks!"}) end)
      end

    assert {:ok, %{held: "chain_paused", limit: "identical_messages"}} = List.last(results)

    [report] =
      for input <- Sessions.list_inputs(joseph.id),
          report = Jason.decode!(input.body),
          report["type"] == "chain_paused",
          do: report

    assert report["payload"]["loop"] == true
    chain = report["payload"]["chain"]

    assert {:ok, %{cancelled: 1}} =
             Tools.call(joseph, "end_chain", %{
               "chain" => chain,
               "pause" => report["payload"]["pause"],
               "reason" => "a loop of thanks"
             })

    for task <- [a, b] do
      assert given(task) =~ "a loop of thanks"
      turn(task)
    end

    # A reply in the ended chain is refused; a new message starts a new one.
    [%{payload: %{"message" => last}} | _] =
      for %{type: "message_sent"} = e <- Enum.reverse(Sessions.list_events(a.id)), do: e

    assert {:error, message} =
             tool(a, "send_message", %{"to" => "b", "body" => "Thanks!", "reply_to" => last})

    assert message =~ "has ended (a loop of thanks)"

    assert {:ok, %{chain: fresh, hop: 1}} =
             tool(a, "send_message", %{"to" => "b", "body" => "One more thing."})

    assert fresh != chain
  end

  test "Joseph's tools explain a refusal", %{joseph: joseph} do
    {a, _} = start(joseph, %{"brief" => "x", "name" => "a", "workspace" => %{"type" => "none"}})

    assert {:error, message} =
             Tools.call(joseph, "link_tasks", %{"a" => a.id, "b" => joseph.id, "purpose" => "x"})

    assert message =~ "not a task"

    assert {:error, message} = tool(a, "send_message", %{"to" => joseph.id, "body" => "hi"})
    assert message =~ "not one of your peers"
    assert :unknown_tool = tool(a, "link_tasks", %{"a" => a.id, "b" => a.id, "purpose" => "x"})
    assert :unknown_tool = Tools.call(joseph, "send_message", %{"to" => a.id, "body" => "hi"})
  end

  test "every harness's worker instructions hold the rules for peers", %{joseph: joseph} do
    alias Joseph.Harness.{ClaudeCode, Codex, Copilot, OpenCode}

    {task, _} = start(joseph, %{"brief" => "x", "name" => "a"})
    shared = Joseph.Harness.context(task).instructions

    for {adapter, send_message} <- [
          {ClaudeCode, "send_message"},
          {Codex, "tools.mcp__joseph__send_message"},
          {Copilot, "joseph-send_message"},
          {OpenCode, "joseph_send_message"}
        ] do
      Code.ensure_loaded!(adapter)

      instructions =
        if function_exported?(adapter, :worker_instructions, 2),
          do: adapter.worker_instructions(task, shared),
          else: shared

      assert instructions =~ send_message, inspect(adapter)
      assert instructions =~ "<joseph-message>", inspect(adapter)
      assert instructions =~ ~r/workspace is scratch,\s+named\s+or\s+none/, inspect(adapter)
      assert instructions =~ ~r/check a claim in them\s+before acting/, inspect(adapter)
      assert instructions =~ ~r/request_input first/, inspect(adapter)
      assert instructions =~ "expects_reply", inspect(adapter)
    end

    joseph_text = Joseph.Coordinator.instructions()

    for word <- ~w(link_tasks chain_paused end_chain resume_chain peer_no_reply) do
      assert joseph_text =~ word
    end
  end
end
