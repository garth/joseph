defmodule Joseph.DraftsTest do
  use Joseph.DataCase

  alias Joseph.Drafts

  test "a stashed draft is kept as it was typed, and the newest comes first" do
    body = "  First line\n\n\tSecond line\n"
    {:ok, first} = Drafts.stash(body)
    {:ok, second} = Drafts.stash("Another")

    assert [%{id: id2, body: "Another"}, %{id: id1, body: ^body}] = Drafts.list()
    assert id1 == first.id
    assert id2 == second.id
  end

  test "white space alone is not a draft, and neither is something huge" do
    assert {:error, :empty} = Drafts.stash(" \n\t ")
    assert {:error, :too_long} = Drafts.stash(String.duplicate("a", 100_001))
    assert Drafts.list() == []
  end

  test "taking a draft removes it and gives its text" do
    {:ok, draft} = Drafts.stash("One\nTwo")
    {:ok, other} = Drafts.stash("Stays")

    assert {:ok, "One\nTwo"} = Drafts.take(draft.id)
    assert [%{id: id}] = Drafts.list()
    assert id == other.id
    assert {:error, :not_found} = Drafts.take(draft.id)
  end

  test "a draft that has gone gives nothing" do
    assert {:error, :not_found} = Drafts.take(Ecto.UUID.generate())
    assert {:error, :not_found} = Drafts.take("not an id")
    assert Drafts.list() == []
  end

  test "deleting removes one draft, and every change is broadcast" do
    Drafts.subscribe()
    {:ok, keep} = Drafts.stash("Keep")
    {:ok, drop} = Drafts.stash("Drop")
    assert_received :drafts_changed

    assert :ok = Drafts.delete(drop.id)
    assert :ok = Drafts.delete(drop.id)
    assert [%{id: id}] = Drafts.list()
    assert id == keep.id
  end
end
