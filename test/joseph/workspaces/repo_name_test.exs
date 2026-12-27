defmodule Joseph.Workspaces.RepoNameTest do
  # It sets GH_HOST and a token in the environment.
  use ExUnit.Case, async: false

  import Joseph.Workspaces, only: [repo_name: 1]

  @variables ~w(GH_HOST GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN)

  setup do
    before = Map.new(@variables, &{&1, System.get_env(&1)})
    Enum.each(@variables, &System.delete_env/1)
    on_exit(fn -> System.put_env(before) end)
  end

  test "names a repository on GitHub, however its address is written" do
    for address <- [
          "https://github.com/example/app.git",
          "https://github.com/example/app",
          "https://github.com/example/app/",
          "https://someone@github.com/example/app.git",
          "git@github.com:example/app.git",
          "ssh://git@github.com/example/app.git",
          "ssh://git@ssh.github.com:443/example/app.git"
        ] do
      assert repo_name(address) == "example/app", address
    end
  end

  test "names nothing for an address that is not a repository on a host" do
    for address <- [
          "/srv/git/app.git",
          "../app",
          "file:///srv/git/app.git",
          "https://github.com/example",
          "https://github.com/example/app/extra",
          "https://github.com/--repo/app",
          "https://github.com/example/app\n--web"
        ] do
      assert repo_name(address) == nil, address
    end
  end

  test "names another host only when no token could be sent to it" do
    address = "https://git.example.org/example/app.git"
    assert repo_name(address) == "git.example.org/example/app"

    System.put_env("GH_TOKEN", "made-up")
    assert repo_name(address) == nil
    assert repo_name("https://github.com/example/app") == "example/app"

    System.put_env("GH_HOST", "git.example.org")
    assert repo_name(address) == "git.example.org/example/app"
  end
end
