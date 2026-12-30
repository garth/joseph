defmodule Joseph.Repo.Migrations.NeedsAnswers do
  use Ecto.Migration

  # The conditions of the partial indexes, which the queries of
  # Joseph.Needs repeat.
  @live "state != 'closed'"

  def up do
    alter table(:needs) do
      # The matters a question puts to the user (Joseph.Needs), its own first.
      add :keys, {:array, :string}, null: false, default: "[]"
      # The commit of a pull request, from the same answer of GitHub's as
      # its state. The next look, within a minute, brings the first one.
      add :head, :string
      # Whether Joseph is still to be told that the question closed.
      add :owed, :boolean, null: false, default: false
    end

    create index(:needs, [:owed], where: "owed", name: :needs_owed_index)

    # The answer each matter has. `down` leaves the table, so that an
    # answer on its way is not lost when an update is undone and made again.
    create_if_not_exists table(:needs_answers, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :key, :string, null: false
      add :state, :string, null: false
      add :session_id, :binary_id, null: false
      add :input_seq, :integer, null: false
      add :words, :text
      add :chosen, :string
      add :question, :text
      add :delivered_at, :utc_datetime_usec
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create_if_not_exists unique_index(:needs_answers, [:key], where: @live)
    create_if_not_exists index(:needs_answers, [:session_id, :input_seq])

    create_if_not_exists index(:needs_answers, [:state],
                           where: "delivered_at IS NULL AND #{@live}",
                           name: :needs_answers_open_index
                         )

    flush()

    own_keys()
    task_keys()
    what_became_of_answers()
    answers_on_their_way()
    answers_to_tasks()
  end

  def down do
    drop index(:needs, [:owed], name: :needs_owed_index)

    alter table(:needs) do
      remove :keys
      remove :head
      remove :owed
    end
  end

  defp own_keys do
    repo().query!("""
    UPDATE needs SET keys = json_array('question:' || session_id || ':' || seq)
    WHERE kind = 'question'
    """)
  end

  # A question that a task waits for is that task's question too: the newest
  # the task had asked by then. One that was answered counts as well while
  # the task waits, since the answer may not have reached it. The task's
  # events are read from the end.
  defp task_keys do
    %{rows: waiting} =
      repo().query!("""
      SELECT id, session_id, seq, task_id, inserted_at FROM needs
      WHERE kind = 'question' AND waits AND task_id IS NOT NULL AND (settled_at IS NULL
        OR task_id IN (SELECT id FROM sessions WHERE status = 'waiting_input'))
      """)

    for [id, session, seq, task, at] <- waiting do
      %{rows: asked} =
        repo().query!(
          """
          SELECT seq FROM events WHERE session_id = ?1 AND type = 'input_requested'
            AND inserted_at <= ?2 ORDER BY seq DESC LIMIT 1
          """,
          [task, at]
        )

      for [asked] <- asked do
        keys = ["question:#{session}:#{seq}", "task:#{task}:#{asked}"]
        repo().query!("UPDATE needs SET keys = ?1 WHERE id = ?2", [Jason.encode!(keys), id])
      end
    end
  end

  # After an update that was undone: the server from before kept no answers,
  # so what it did with their inputs is written now.
  defp what_became_of_answers do
    repo().query!("""
    UPDATE needs_answers SET state = 'answered', delivered_at = inserted_at
    WHERE #{@live} AND delivered_at IS NULL AND EXISTS (SELECT 1 FROM inputs
      WHERE inputs.session_id = needs_answers.session_id AND inputs.seq = needs_answers.input_seq
        AND inputs.state = 'delivered')
    """)

    repo().query!("""
    UPDATE needs_answers SET state = 'unclear'
    WHERE #{@live} AND delivered_at IS NULL AND EXISTS (SELECT 1 FROM inputs
      WHERE inputs.session_id = needs_answers.session_id AND inputs.seq = needs_answers.input_seq
        AND inputs.state IN ('unconfirmed', 'cancelled', 'dropped', 'undelivered'))
    """)
  end

  # An answer of the user's that has not arrived as the server is updated.
  # It gets the record it would have now. Which question it answers is in
  # the event that queued it: the conversation it was sent to, or the
  # earlier one that the reply names.
  defp answers_on_their_way do
    %{rows: inputs} =
      repo().query!("""
      SELECT session_id, seq, state, inserted_at FROM inputs
      WHERE sender = 'user' AND state IN ('queued', 'sent', 'unconfirmed')
        AND session_id IN (SELECT session_id FROM needs WHERE kind = 'question'
          UNION SELECT id FROM sessions WHERE kind = 'coordinator')
      """)

    for [session, seq, state, at] <- inputs do
      %{rows: found} =
        repo().query!(
          """
          SELECT needs.id, needs.keys, needs.answer, needs.chosen,
            json_extract(asked.payload, '$.message')
          FROM events AS queued
          JOIN needs ON needs.kind = 'question'
            AND needs.settled_how IN ('answered', 'replied')
            AND needs.session_id =
              coalesce(json_extract(queued.payload, '$.reply_to.session'), queued.session_id)
            AND needs.seq = coalesce(json_extract(queued.payload, '$.reaction.message'),
              json_extract(queued.payload, '$.reply_to.message'))
          JOIN events AS asked ON asked.session_id = needs.session_id AND asked.seq = needs.seq
          WHERE queued.session_id = ?1 AND queued.type = 'input_queued'
            AND json_extract(queued.payload, '$.input_seq') = ?2
          LIMIT 1
          """,
          [session, seq]
        )

      for [need, keys, words, chosen, question] <- found, key <- Jason.decode!(keys) do
        unclear? = state == "unconfirmed"

        repo().query!(
          """
          INSERT OR IGNORE INTO needs_answers
            (id, key, state, session_id, input_seq, words, chosen, question, inserted_at)
          VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
          """,
          [
            Ecto.UUID.generate(),
            key,
            if(unclear?, do: "unclear", else: "answered"),
            session,
            seq,
            words,
            chosen,
            question,
            at
          ]
        )

        # A question is settled at the time of its answer.
        repo().query!("UPDATE needs SET settled_at = ?1 WHERE id = ?2", [at, need])
      end
    end

    # A question whose answer is in doubt is open.
    repo().query!("""
    UPDATE needs SET settled_at = NULL, settled_how = NULL, answer = NULL, chosen = NULL
    WHERE settled_how IN ('answered', 'replied') AND 'question:' || session_id || ':' || seq IN
      (SELECT key FROM needs_answers WHERE state = 'unclear')
    """)
  end

  # The same for what the user or Joseph wrote to a task that waits at a
  # question: the first message sent after the question was its answer.
  defp answers_to_tasks do
    %{rows: inputs} =
      repo().query!("""
      SELECT i.session_id, i.seq, i.state, i.body, i.inserted_at
      FROM inputs AS i JOIN sessions AS s ON s.id = i.session_id
      WHERE s.kind != 'coordinator' AND s.status = 'waiting_input'
        AND i.state IN ('queued', 'sent', 'unconfirmed')
        AND i.sender IN ('user', 'session/' || s.parent_id)
      ORDER BY i.session_id, i.seq
      """)

    for [task, input, state, words, at] <- inputs do
      repo().query!(
        """
        INSERT OR IGNORE INTO needs_answers
          (id, key, state, session_id, input_seq, words, question, inserted_at)
        SELECT ?1, 'task:' || ?2 || ':' || asked.seq, ?4, ?2, ?3, ?5,
          json_extract(asked.payload, '$.question'), ?6
        FROM (SELECT seq, payload FROM events
          WHERE session_id = ?2 AND type = 'input_requested' ORDER BY seq DESC LIMIT 1) AS asked
        WHERE NOT EXISTS (SELECT 1 FROM events WHERE session_id = ?2 AND seq > asked.seq
            AND type = 'status_changed' AND json_extract(payload, '$.to') = 'running')
          AND EXISTS (SELECT 1 FROM events WHERE session_id = ?2 AND seq > asked.seq
            AND type = 'input_queued' AND json_extract(payload, '$.input_seq') = ?3)
        """,
        [
          Ecto.UUID.generate(),
          task,
          input,
          if(state == "unconfirmed", do: "unclear", else: "answered"),
          words,
          at
        ]
      )
    end
  end
end
