defmodule Joseph.HarnessConfigTest do
  # The environment is the whole virtual machine's.
  use ExUnit.Case, async: false

  @env ~w(DATABASE_PATH SECRET_KEY_BASE HOME PATH CODEX_HOME OPENAI_API_KEY) ++
         ~w(JOSEPH_CODEX JOSEPH_CODEX_COMMAND)

  setup do
    before = Map.new(@env, &{&1, System.get_env(&1)})

    on_exit(fn ->
      for {name, value} <- before do
        if value, do: System.put_env(name, value), else: System.delete_env(name)
      end
    end)

    # A home where nobody has logged in to anything, and a `codex` on the
    # PATH, which is what the NixOS module gives a new install.
    dir = Path.join(System.tmp_dir!(), "harness-config-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    codex = Path.join(dir, "codex")
    File.write!(codex, "#!/bin/sh\nexit 1\n")
    File.chmod!(codex, 0o755)

    for name <- @env, do: System.delete_env(name)
    System.put_env("DATABASE_PATH", "/nowhere/joseph.db")
    System.put_env("SECRET_KEY_BASE", String.duplicate("k", 64))
    System.put_env("HOME", dir)
    System.put_env("PATH", dir)
    :ok
  end

  defp harnesses do
    Config.Reader.read!("config/runtime.exs", env: :prod)[:joseph][:harnesses] || %{}
  end

  test "Codex is offered as soon as its command is there, before anyone logs in to it" do
    assert Map.has_key?(harnesses(), "codex")

    # And the guides say so.
    for guide <- ~w(docs/setup.md docs/harnesses.md) do
      assert File.read!(guide) =~ "whether or not anyone has logged in to it"
    end
  end

  test "Codex is not offered when it is turned off or not installed" do
    System.put_env("JOSEPH_CODEX", "0")
    refute Map.has_key?(harnesses(), "codex")

    System.delete_env("JOSEPH_CODEX")
    System.put_env("PATH", "/nowhere")
    refute Map.has_key?(harnesses(), "codex")
  end
end
