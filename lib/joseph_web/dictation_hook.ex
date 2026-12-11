defmodule JosephWeb.DictationHook do
  @moduledoc """
  `on_mount` for every page of a logged-in device: answers the
  `dictation_token` event, which the `Dictation` hook sends when the user
  opens the microphone, with a token for `JosephWeb.DictationChannel`.
  The token lives five minutes, so the page never holds one for long.

  It also takes `dictation_learn`, which the hook sends when the user
  retypes dictated words (`kind: "misheard"`) or undoes a correction
  (`kind: "undone"`), and hands it to `Joseph.Dictation.Learned`, which
  keeps it only for a term of the vocabulary.
  """

  import Phoenix.LiveView

  alias JosephWeb.DictationChannel

  def on_mount(:default, _params, _session, socket) do
    {:cont, attach_hook(socket, :dictation, :handle_event, &token/3)}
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

  defp token("dictation_learn", %{"kind" => kind, "heard" => heard, "meant" => meant}, socket)
       when kind in ["misheard", "undone"] and is_binary(heard) and is_binary(meant) do
    result =
      if kind == "misheard",
        do: Joseph.Dictation.Learned.learn(heard, meant),
        else: Joseph.Dictation.Learned.reject(heard, meant)

    {:halt, %{ok: result == :ok}, socket}
  end

  defp token("dictation_learn", _params, socket), do: {:halt, %{ok: false}, socket}

  defp token(_event, _params, socket), do: {:cont, socket}
end
