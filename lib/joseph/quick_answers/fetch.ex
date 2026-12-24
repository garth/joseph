defmodule Joseph.QuickAnswers.Fetch do
  @moduledoc """
  The quick lane's requests for JSON over HTTP. Each is made once: it is
  not tried again, a redirect is not followed, since that would take the
  words or the key to another address, and a reply of more than 256 kB is
  dropped as it comes in.
  """

  # The largest real reply, a model's, is a few kilobytes.
  @most_bytes 256 * 1024

  @doc "The most bytes a reply may have."
  def most_bytes, do: @most_bytes

  @doc """
  Makes the request that `options` describe, as `Req.request/1` takes
  them: `{:ok, status, body}` with the decoded body, which is `nil` when
  it is no JSON or too long, or `{:error, reason}`: `:timeout` or `:down`.
  """
  def json(options) do
    options =
      Keyword.merge(options,
        into: &collect/2,
        # The reply comes as it is, so that the limit counts all of it.
        compressed: false,
        raw: true,
        decode_body: false,
        retry: false,
        redirect: false
      )

    case Req.request(options) do
      {:ok, %Req.Response{status: status, body: body}} -> {:ok, status, decode(body)}
      {:error, %{reason: :timeout}} -> {:error, :timeout}
      {:error, _exception} -> {:error, :down}
    end
  end

  defp collect({:data, data}, {request, response}) do
    body = response.body <> data

    if byte_size(body) > @most_bytes,
      do: {:halt, {request, %{response | body: ""}}},
      else: {:cont, {request, %{response | body: body}}}
  end

  defp decode(body) when is_binary(body) do
    case JSON.decode(body) do
      {:ok, decoded} -> decoded
      {:error, _reason} -> nil
    end
  end

  defp decode(_body), do: nil
end
