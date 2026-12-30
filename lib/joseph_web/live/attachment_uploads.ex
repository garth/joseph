defmodule JosephWeb.AttachmentUploads do
  @moduledoc """
  The part of attaching files that a LiveView with a message box needs:
  the upload itself, and handing what was uploaded to `Joseph.Attachments`
  when the message is sent. The dashboard and the session page share it,
  with the components in `JosephWeb.AttachmentComponents`.

  `init/1` allows the upload, with the limits from
  `Joseph.Attachments.limits/0`, and takes the two events the components
  send, so the LiveView needs no clauses for them. LiveView checks the
  number of files and the size of each one on the server, as the pieces
  arrive, whatever the browser claims. A file starts to upload as soon as
  it is chosen, so the list shows its progress before the message is sent.
  Until then it is held in a directory that only the server's user can
  read (`JosephWeb.AttachmentWriter`).

  `deliver/6` is for the LiveView's own `send` event.
  """

  import Phoenix.Component, only: [assign: 2, assign: 3, upload_errors: 1]
  import Phoenix.LiveView

  alias Joseph.Attachments
  alias JosephWeb.NeedsActions

  @upload :attachments

  @doc "Sets a socket up for attaching files. Call it from `mount/3`."
  def init(socket) do
    limits = Attachments.limits()

    socket
    |> assign(:attachment_notice, nil)
    |> assign(unconfirmed_files: [], unconfirmed_key: nil)
    |> allow_upload(@upload,
      accept: limits.accept,
      max_entries: limits.max_files,
      max_file_size: limits.max_file_size,
      auto_upload: true,
      # Held where other users of the machine cannot read it.
      writer: fn _name, _entry, _socket -> {JosephWeb.AttachmentWriter, []} end
    )
    |> attach_hook(:attachment_uploads, :handle_event, &event/3)
  end

  # The file input changed. LiveView has checked the files by now.
  defp event("attach", _params, socket),
    do: {:halt, assign(socket, :attachment_notice, nil)}

  defp event("cancel_attachment", %{"ref" => ref}, socket) do
    known? = Enum.any?(socket.assigns.uploads[@upload].entries, &(&1.ref == ref))
    socket = if known?, do: cancel_upload(socket, @upload, ref), else: socket
    {:halt, assign(socket, :attachment_notice, nil)}
  end

  # A file of a message that got no answer. It is taken off the box and
  # not deleted, because the message may have arrived with it.
  defp event("remove_unconfirmed", %{"id" => id}, socket) do
    left = Enum.reject(socket.assigns.unconfirmed_files, &(&1.id == id))

    {:halt,
     socket |> wait_with(left, socket.assigns.unconfirmed_key) |> assign(:attachment_notice, nil)}
  end

  defp event(_event, _params, socket), do: {:cont, socket}

  # The files that wait for the message with `key` to be sent again.
  defp wait_with(socket, [], _key),
    do: assign(socket, unconfirmed_files: [], unconfirmed_key: nil)

  defp wait_with(socket, files, key),
    do: assign(socket, unconfirmed_files: files, unconfirmed_key: key)

  @doc "Whether files are waiting to be sent, whatever state they are in."
  def pending?(socket),
    do: socket.assigns.uploads[@upload].entries != [] or socket.assigns.unconfirmed_files != []

  @doc """
  Sends a message with the files that are waiting. They are stored as
  attachments to a message for the session `session_id`, and `send` is
  called with them (an empty list when there are none). It returns what
  `Joseph.Sessions.send_input/2` does. `key` is the message's idempotency
  key. `admit` says whether the message would be taken, as
  `Joseph.Needs.admit/3` does. It is asked before uploaded files are
  stored, so that the files of an answer that is refused stay in the box.

  Returns `{:sent, socket}`, or `{:held, socket}` when nothing was sent and
  the message should stay in its box: a file is still uploading, cannot be
  sent and has to be removed first, or could not be stored. The socket then
  says why, in `attachment_notice`. `{:failed, socket}` means the files were
  ready and the message was refused all the same. The socket has the reason
  as a flash, and the files are deleted again. `{:refused, reason, socket}`
  is such a refusal of an answer (`JosephWeb.NeedsActions.refused?/1`),
  because its question has one or is over: the caller keeps the text and
  says why. If that came about only after `admit` was asked, the files are
  gone, and `attachment_notice` says that they have to be attached again.

  A session that gives no answer (`{:error, :unanswered}`) may still take
  the message, so that is `:held` too. The box keeps its text and the key
  it was sent with. The files are stored by then, so they are kept in
  `unconfirmed_files`, which the box lists, and go only with a message
  that has the same key: the same one, sent again unchanged. Any other
  message is `:held` while they wait, so that they neither go with it nor
  are lost without a word; the user can take them off. They are not
  deleted if the repeat is refused, because the first may have arrived
  with them.
  """
  def deliver(socket, session_id, device, key, send, admit) when is_function(send, 1) do
    if socket.assigns.unconfirmed_files != [] and socket.assigns.unconfirmed_key != key,
      do: {:held, assign(socket, :attachment_notice, notice(:other_message))},
      else: deliver_with_files(socket, session_id, device, key, send, admit)
  end

  defp deliver_with_files(socket, session_id, device, key, send, admit) do
    case take(socket, session_id, device, admit) do
      {:ok, attachments} ->
        case send.(socket.assigns.unconfirmed_files ++ attachments) do
          {:ok, _input} ->
            {:sent, socket |> wait_with([], nil) |> assign(:attachment_notice, nil)}

          {:error, :unanswered} ->
            {:held,
             socket
             |> wait_with(socket.assigns.unconfirmed_files ++ attachments, key)
             |> assign(:attachment_notice, notice(:unanswered))}

          {:error, reason} ->
            Attachments.discard(attachments)
            socket = wait_with(socket, [], nil)

            # The files went with the attempt, and what was typed stays.
            if NeedsActions.refused?(reason) do
              notice =
                if attachments != [],
                  do: "The files were not sent. Attach them again to send them."

              {:refused, reason, assign(socket, :attachment_notice, notice)}
            else
              {:failed,
               socket
               |> assign(:attachment_notice, nil)
               |> put_flash(:error, "Not sent: #{inspect(reason)}")}
            end
        end

      {:error, reason} when reason in [:uploading, :invalid] ->
        {:held, assign(socket, :attachment_notice, notice(reason))}

      {:error, reason} ->
        if NeedsActions.refused?(reason),
          do: {:refused, reason, assign(socket, :attachment_notice, nil)},
          else: {:held, assign(socket, :attachment_notice, "Not sent: #{notice(reason)}")}
    end
  end

  @doc "Holds a message that never got as far as a session, which was slow to answer."
  def hold(socket), do: assign(socket, :attachment_notice, notice(:not_started))

  # Stores the uploaded files, all or none, if the message would be taken.
  defp take(socket, session_id, device, admit) do
    config = socket.assigns.uploads[@upload]

    cond do
      config.entries == [] ->
        {:ok, []}

      upload_errors(config) != [] or Enum.any?(config.entries, &(not &1.valid?)) ->
        {:error, :invalid}

      Enum.any?(config.entries, &(not &1.done?)) ->
        {:error, :uploading}

      true ->
        with {:ok, _answers} <- admit.(),
             :ok <- Attachments.check_count(length(config.entries)) do
          # The files keep the order they were chosen in, whichever way
          # LiveView hands them over.
          results =
            socket
            |> consume_uploaded_entries(@upload, fn %{path: path}, entry ->
              stored = Attachments.store(session_id, path, entry.client_name, device: device)
              {:ok, {entry.ref, stored}}
            end)
            |> Map.new()

          results = for entry <- config.entries, do: Map.fetch!(results, entry.ref)
          stored = for {:ok, attachment} <- results, do: attachment

          case Enum.find(results, &match?({:error, _}, &1)) do
            nil ->
              {:ok, stored}

            {:error, reason} ->
              Attachments.discard(stored)
              {:error, reason}
          end
        end
    end
  end

  defp notice(:uploading), do: "Not sent yet: wait for the files to finish uploading."

  defp notice(:unanswered),
    do:
      "The server is slow to answer, so it is not known whether this message was sent. " <>
        "Send it again, unchanged: it will not be delivered twice."

  defp notice(:other_message),
    do:
      "Not sent: the files here belong to an earlier message that got no answer. " <>
        "Send that one again unchanged, or remove the files to send this one."

  defp notice(:not_started),
    do:
      "Not sent yet: Joseph's session is slow to answer. Your message is still here, so send it again."

  defp notice(:invalid), do: "Not sent: remove the files that cannot be sent, then send again."

  defp notice({:too_large, _size, max}),
    do: "a file is larger than #{Attachments.size_label(max)}"

  defp notice({:too_many, _count, max}), do: "a message takes #{max} files at most"
  defp notice({:type_refused, extension}), do: "files of type #{extension} are not taken"

  defp notice({:uploads_inside, dir}),
    do: "the uploads folder is inside #{dir}, where it must not be. Move it in the configuration."

  defp notice({:file, reason}),
    do: "a file could not be stored (#{reason}). Attach the files again to send them."

  defp notice(other), do: inspect(other)

  @doc """
  What LiveView's name for an upload error means, for the user.
  """
  def error_text(:too_large),
    do: "Too large. The limit is #{Attachments.size_label(Attachments.limits().max_file_size)}."

  def error_text(:too_many_files),
    do: "Too many files. A message takes #{Attachments.limits().max_files} at most."

  def error_text(:not_accepted), do: "This type of file is not accepted."
  def error_text(_other), do: "The upload failed. Remove the file and try again."

  @doc """
  The attachments an `input_queued` event recorded, as the conversation
  shows them: maps with `:id`, `:name`, `:size`, `:url`, `:image?` and
  `:present?`, which is whether the file is still on the server.
  """
  def views(%{payload: payload}) do
    for %{} = attachment <- List.wrap(payload["attachments"] || payload[:attachments]),
        id = attachment["id"] || attachment[:id],
        stored_name = attachment["stored_name"] || attachment[:stored_name],
        match?({:ok, _}, Ecto.UUID.cast(id)),
        is_binary(stored_name) do
      type = attachment["content_type"] || attachment[:content_type]

      %{
        id: id,
        name: attachment["name"] || attachment[:name] || stored_name,
        size: attachment["size"] || attachment[:size] || 0,
        url: Attachments.url_path(id, stored_name),
        image?: Attachments.image?(type),
        present?:
          match?({:ok, %File.Stat{type: :regular}}, File.lstat(Attachments.path(id, stored_name)))
      }
    end
  end
end
