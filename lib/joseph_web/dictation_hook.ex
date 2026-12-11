defmodule JosephWeb.DictationHook do
  @moduledoc """
  `on_mount` for every page of a logged-in device: answers the
  `dictation_token` event, which the `Dictation` hook sends when the user
  opens the microphone, with a token for `JosephWeb.DictationChannel`.
  The token lives five minutes, so the page never holds one for long.
  """

  import Phoenix.LiveView

  alias JosephWeb.DictationChannel

  def on_mount(:default, _params, _session, socket) do
    {:cont, attach_hook(socket, :dictation_token, :handle_event, &token/3)}
  end

  defp token("dictation_token", _params, socket) do
    reply =
      case socket.assigns[:current_device] do
        %{id: id} when is_binary(id) ->
          if Joseph.Dictation.enabled?(),
            do: %{token: DictationChannel.token(id)},
            else: %{error: "not_enabled"}

        _none ->
          %{error: "unauthorised"}
      end

    {:halt, reply, socket}
  end

  defp token(_event, _params, socket), do: {:cont, socket}
end
