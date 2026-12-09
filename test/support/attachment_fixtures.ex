defmodule Joseph.AttachmentFixtures do
  @moduledoc """
  Files for the tests of attachments, and a way to store one without a
  browser.
  """

  import ExUnit.Callbacks

  alias Joseph.Attachments

  @png Base.decode64!(
         "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
       )

  @doc "A real PNG, one pixel each way."
  def png, do: @png

  @doc "An SVG with a script in it."
  def svg,
    do: ~s|<svg xmlns="http://www.w3.org/2000/svg"><script>alert(document.cookie)</script></svg>|

  @doc "A page with a script in it."
  def html, do: "<!doctype html><script>alert(document.cookie)</script><h1>Hello</h1>"

  @doc "Removes every stored attachment when the test ends."
  def clear_uploads_on_exit do
    on_exit(fn -> File.rm_rf(Attachments.root()) end)
    :ok
  end

  @doc "Writes `content` to a temporary file and returns its path."
  def temp_file(content) do
    dir = Path.join(System.tmp_dir!(), "joseph-test/attachment-sources")
    File.mkdir_p!(dir)
    path = Path.join(dir, "source-#{System.unique_integer([:positive])}")
    File.write!(path, content)
    on_exit(fn -> File.rm(path) end)
    path
  end

  @doc "Stores `content` as an attachment called `name` on a message to the session."
  def attach(session_id, name, content, opts \\ []) do
    {:ok, attachment} = Attachments.store(session_id, temp_file(content), name, opts)
    attachment
  end
end
