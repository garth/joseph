defmodule Joseph.ConversationMigrationTest do
  use Joseph.DataCase

  alias Joseph.Repo.Migrations.SessionsConversation
  alias Joseph.Sessions.Session

  @migration "priv/repo/migrations/20261218090000_sessions_conversation.exs"

  setup_all do
    unless Code.ensure_loaded?(SessionsConversation), do: Code.require_file(@migration)
    :ok
  end

  # The migration is not compiled with the app, so it is called by name.
  defp number, do: apply(SessionsConversation, :number, [])

  defp session(kind, at) do
    Repo.insert!(%Session{
      kind: kind,
      name: kind,
      origin: "server",
      harness: "claude-code",
      status: "completed",
      created_at: at
    })
  end

  test "numbers Joseph's sessions in the order they were created, and no other" do
    start = ~U[2026-12-01 00:00:00.000000Z]

    # Two created at the same moment are told apart by their IDs.
    sessions =
      for n <- 1..30 do
        at = DateTime.add(start, div(n, 2), :second)
        session(if(rem(n, 3) == 0, do: "worker", else: "coordinator"), at)
      end

    Repo.query!(number())

    numbered =
      Repo.all(
        from s in Session,
          where: s.kind == "coordinator",
          order_by: [asc: s.created_at, asc: s.id],
          select: s.conversation
      )

    assert numbered == Enum.to_list(1..20)

    workers = for s <- sessions, s.kind == "worker", do: Repo.reload!(s).conversation
    assert Enum.all?(workers, &is_nil/1)
  end

  test "reads the sessions once, with no count of the earlier ones for each" do
    %{rows: rows} = Repo.query!("EXPLAIN QUERY PLAN " <> number())
    plan = Enum.map_join(rows, "\n", &List.last/1)

    refute plan =~ "CORRELATED", plan
  end
end
