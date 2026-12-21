defmodule Joseph.Phone.PermissionBodiesMigrationTest do
  use Joseph.DataCase

  import Joseph.PhoneHelpers

  alias Joseph.Phone
  alias Joseph.Phone.{Key, Notice, Outbox}
  alias Joseph.Repo.Migrations.AppNoticesPermissionBodies

  @migration "priv/repo/migrations/20270110090000_app_notices_permission_bodies.exs"

  setup_all do
    unless Code.ensure_loaded?(AppNoticesPermissionBodies), do: Code.require_file(@migration)
    :ok
  end

  # The migration is not compiled with the app, so it is called by name.
  defp rewrite, do: Repo.query!(apply(AppNoticesPermissionBodies, :rewrite, []))

  defp notice(device, attrs) do
    Repo.insert!(
      struct!(
        %Notice{device_id: device.id, kind: "notify", inserted_at: DateTime.utc_now()},
        attrs
      )
    )
  end

  test "a permission notification the app has not acknowledged loses its old words" do
    phone = device("Joseph app on Android")
    {public, _private} = key_pair()
    {:ok, _key} = Phone.enrol(phone, public)

    # Written by the earlier version: never sent, and sent but not
    # acknowledged, which the next connection sends again.
    unsent =
      notice(phone, %{
        tag: "permission-a-1",
        category: "permission",
        payload: %{
          title: "builder needs your decision",
          body: "It wants to use connect (hunter2).",
          url: "/sessions/a"
        }
      })

    sent =
      notice(phone, %{
        tag: "permission-a-2",
        category: "permission",
        sent_at: DateTime.utc_now(),
        payload: %{title: "builder needs your decision", body: "Path permission needed: hunter2."}
      })

    # Not a permission request, acknowledged already, or a withdrawal:
    # left alone.
    message =
      notice(phone, %{
        tag: "message-a-3",
        category: "message",
        payload: %{title: "Joseph", body: "The build is done."}
      })

    catch_up =
      notice(phone, %{
        tag: "catch-up",
        category: "permission",
        payload: %{title: "Joseph", body: "2 tasks need your decision."}
      })

    acked =
      notice(phone, %{
        tag: "permission-a-4",
        category: "permission",
        delivered_at: DateTime.utc_now(),
        payload: nil
      })

    dismiss =
      Repo.insert!(%Notice{
        device_id: phone.id,
        kind: "dismiss",
        tag: "permission-a-5",
        category: "permission",
        inserted_at: DateTime.utc_now()
      })

    rewrite()

    assert %{
             "title" => "builder needs your decision",
             "body" => "It wants to use a tool.",
             "url" => "/sessions/a"
           } = Repo.reload!(unsent).payload

    assert %{"title" => "builder needs your decision", "body" => "It wants to use a tool."} =
             Repo.reload!(sent).payload

    assert Repo.reload!(message).payload == %{
             "title" => "Joseph",
             "body" => "The build is done."
           }

    assert %{"body" => "2 tasks need your decision."} = Repo.reload!(catch_up).payload
    assert Repo.reload!(acked).payload == nil
    assert Repo.reload!(dismiss).payload == nil

    # What the phone is sent when it connects again holds none of it.
    taken = Outbox.take(Repo.get_by!(Key, device_id: phone.id), [])
    refute inspect(taken) =~ "hunter2"

    assert [
             %{tag: "permission-a-1", body: "It wants to use a tool."},
             %{tag: "permission-a-2", body: "It wants to use a tool."},
             %{tag: "message-a-3", body: "The build is done."},
             %{tag: "catch-up", body: "2 tasks need your decision."},
             %{tag: "permission-a-5"}
           ] = taken
  end
end
