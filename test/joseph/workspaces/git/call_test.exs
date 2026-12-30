defmodule Joseph.Workspaces.Git.CallTest do
  # Changes application config and the environment, so it runs alone.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Joseph.Workspaces.Git
  alias Joseph.Workspaces.Git.{Call, Dirs}

  # A repository with one commit and a linked worktree, a second
  # repository as its remote, and a program that leaves a mark when run.
  setup do
    # Not ExUnit's `:tmp_dir`, which has the test's name in it: a shell
    # cannot run a program under a name with an apostrophe, so a route
    # would look closed that is not.
    tmp = Path.join(System.tmp_dir!(), "joseph-git-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf!(tmp) end)
    tmp = Git.Dirs.real(tmp)
    main = Path.join(tmp, "main")
    tree = Path.join(tmp, "trees/one")
    marks = Path.join(tmp, "marks")
    program = Path.join(tmp, "program")

    File.write!(program, "#!/bin/sh\necho \"$0 $*\" >> '#{marks}'\ntimeout 2 cat\nexit 0\n")
    File.chmod!(program, 0o755)

    git!(tmp, ["init", "--quiet", "--bare", "-b", "main", "remote.git"])
    git!(tmp, ["init", "--quiet", "-b", "main", "main"])
    git!(main, ["config", "user.name", "Test"])
    git!(main, ["config", "user.email", "test@example.invalid"])
    File.write!(Path.join(main, "a.txt"), "a\n")
    git!(main, ["add", "a.txt"])
    git!(main, ["commit", "--quiet", "-m", "one"])
    git!(main, ["remote", "add", "origin", Path.join(tmp, "remote.git")])
    git!(main, ["push", "--quiet", "origin", "main"])
    git!(main, ["worktree", "add", "--quiet", "-b", "one", tree])

    jail = Application.get_env(:joseph, :git_jail)
    on_exit(fn -> put_jail(jail) end)

    %{tmp: tmp, main: main, tree: tree, marks: marks, program: program}
  end

  # What the server does with git, all of it. Each step is checked, so
  # that a route is not found closed because git did nothing.
  defp exercise(%{tmp: tmp, main: main, tree: tree}) do
    # New contents and a new time, so that `status` reads the file.
    File.write!(Path.join(tree, "a.txt"), "b\n")
    new = Path.join(tmp, "trees/new")

    assert {:ok, ["a.txt"]} = Git.uncommitted(tree)
    assert {:ok, %{uncommitted: ["a.txt"], unpushed: 0, remote?: true}} = Git.unsaved(tree, "one")
    assert Git.repository?(tree)
    assert Git.pushed?(tree, "main")
    assert Git.current_branch(tree) == "one"
    assert Git.ref_exists?(tree, "main")
    assert Git.fetch(main, "origin") == :ok
    assert Git.fetch(tree, "origin") == :ok
    assert Git.default_branch(main, "origin") == "main"
    assert Git.fast_forward(main, "refs/remotes/origin/main") == :ok
    assert Git.add_worktree(main, new, "new", "main") == :ok
    assert File.read!(Path.join(new, "a.txt")) =~ ~r/\A[ab]\n\z/
    assert {:ok, [_, _, _]} = Git.worktrees(main)
    assert Git.move_worktree(main, new, new <> "er") == :ok
    assert Git.remove_worktree(main, new <> "er") == :ok
    refute File.exists?(new <> "er")
    refute Git.worktree_registered?(main, new <> "er")
  end

  # A commit on the remote that the clone lacks, for `fetch` to get.
  defp advance(%{tmp: tmp}) do
    other = Path.join(tmp, "other")
    git!(tmp, ["clone", "--quiet", "remote.git", "other"])
    File.write!(Path.join(other, "a.txt"), "b\n")

    git!(
      other,
      ~w(-c user.name=T -c user.email=t@example.invalid commit --quiet -am two)
    )

    git!(other, ["push", "--quiet", "origin", "main"])
  end

  @routes [
    {"the file system monitor", [{"core.fsmonitor", :program}]},
    {"a filter",
     [
       {"filter.a.b.clean", :program},
       {"filter.a.b.smudge", :program},
       {"filter.a.b.required", "true"}
     ]},
    {"a filter process", [{"filter.a.b.process", :program}]},
    {"hooks written as configuration",
     for event <- ~w(post-checkout post-index-change reference-transaction post-merge) do
       {"hook.mine.event", event}
     end ++ [{"hook.mine.command", :program}]},
    {"the program at the other end of a remote", [{"remote.origin.uploadpack", :program}]},
    {"the command that lists borrowed refs", [{"core.alternateRefsCommand", :program}]},
    {"signature checks", [{"merge.verifySignatures", "true"}, {"gpg.program", :program}]}
  ]

  for jail <- [false, true] do
    describe if(jail, do: "in the sandbox,", else: "without a sandbox,") do
      if jail, do: @describetag(:bwrap)

      setup do
        put_jail(if unquote(jail), do: System.find_executable("bwrap"))
      end

      test "every command works on an ordinary repository", context do
        advance(context)
        exercise(context)
        assert File.read!(Path.join(context.main, "a.txt")) == "b\n"
      end

      for {name, settings} <- @routes do
        test "#{name} is not run", context do
          for {key, value} <- unquote(Macro.escape(settings)) do
            value = if value == :program, do: context.program, else: value
            git!(context.main, ["config", "--add", key, value])
          end

          File.write!(Path.join(context.main, ".git/info/attributes"), "*.txt filter=a.b\n")
          # Borrowed objects, whose refs a fetch asks about.
          borrowed = Path.join(context.tmp, "remote.git/objects")
          File.write!(Path.join(context.main, ".git/objects/info/alternates"), borrowed <> "\n")
          advance(context)
          exercise(context)
          refute File.exists?(context.marks), marks(context)
        end
      end

      test "a filter from an included file and one in a worktree's own settings are not run",
           context do
        included = Path.join(context.tmp, "included")
        File.write!(included, "[filter \"in\"]\n\tclean = #{context.program}\n")
        git!(context.main, ["config", "include.path", included])
        git!(context.main, ["config", "extensions.worktreeConfig", "true"])
        git!(context.tree, ["config", "--worktree", "filter.own.clean", context.program])
        attributes = Path.join(context.main, ".git/info/attributes")

        for filter <- ["in", "own"] do
          File.write!(attributes, "*.txt filter=#{filter}\n")
          File.write!(Path.join(context.tree, "a.txt"), "c\n")
          assert {:ok, ["a.txt"]} = Git.uncommitted(context.tree)
          # `worktree remove` has git look at the worktree again.
          assert {:error, {:git, message}} = Git.remove_worktree(context.main, context.tree)
          assert message =~ "modified or untracked"
        end

        refute File.exists?(context.marks), marks(context)
      end

      test "hooks are not run, in the usual folder or another", context do
        for folder <- [".git/hooks", "elsewhere"] do
          folder = Path.join(context.main, folder)
          File.mkdir_p!(folder)

          for hook <- ~w(post-checkout reference-transaction post-index-change post-merge) do
            File.cp!(context.program, Path.join(folder, hook))
          end
        end

        advance(context)
        exercise(context)
        refute File.exists?(context.marks), marks(context)

        git!(context.main, ["config", "core.hooksPath", Path.join(context.main, "elsewhere")])
        git!(context.main, ["branch", "--quiet", "-D", "new"], env: quiet_hooks())
        File.rm(context.marks)
        exercise(context)
        refute File.exists?(context.marks), marks(context)
      end

      test "a worktree is made, found and removed through a linked folder", context do
        linked = Path.join(context.tmp, "linked")
        File.ln_s!(Path.join(context.tmp, "trees"), linked)
        path = Path.join(linked, "made")

        assert Git.add_worktree(context.main, path, "made", "main") == :ok
        assert File.read!(Path.join(context.tmp, "trees/made/a.txt")) == "a\n"
        assert Git.worktree_registered?(context.main, path)
        assert Git.uncommitted(path) == {:ok, []}
        assert Git.remove_worktree(context.main, path) == :ok
        refute File.exists?(Path.join(context.tmp, "trees/made"))
        refute Git.worktree_registered?(context.main, path)
      end

      test "a worktree is not made where a file is in the way", context do
        File.write!(Path.join(context.tmp, "in-the-way"), "")
        path = Path.join(context.tmp, "in-the-way/made")
        assert {:error, {:git, message}} = Git.add_worktree(context.main, path, "made", "main")
        assert message =~ "in-the-way"
      end

      test "what a program prints as it runs is not taken for a file name", context do
        sub = submodule(context)
        filter!(sub, "echo made-up-file-name >&2\nexec #{System.find_executable("cat")}")
        File.write!(Path.join(sub, "a.txt"), "b\n")

        assert Git.uncommitted(context.tree) == {:ok, [".gitmodules", "sub"]}
      end

      # A link in the shared git folder would have the fetch write where it
      # leads: the objects, or a ref file named after each remote branch.
      for name <- ~w(objects objects/pack refs/remotes/origin logs/refs/remotes/origin) do
        test "a fetch does not follow #{name} when it is a link", context do
          path = Path.join(context.main, ".git/" <> unquote(name))
          outside = Path.join(context.tmp, "outside")
          File.mkdir_p!(path)
          File.rename!(path, outside)
          File.ln_s!(outside, path)
          advance(context)
          before = files(outside)

          log =
            capture_log(fn ->
              assert {:error, {:git, reason}} = Git.fetch(context.main, "origin")
              assert reason == "the repository's git folder has a link where a fetch would write"
            end)

          assert log =~ path
          assert files(outside) == before
        end
      end

      test "a repository with SHA-256 objects and refs in a table is fetched into", context do
        new = ~w(init --quiet --object-format=sha256 --ref-format=reftable -b main)
        git!(context.tmp, new ++ ["--bare", "remote256.git"])
        git!(context.tmp, new ++ ["clone256"])
        clone = Path.join(context.tmp, "clone256")
        git!(clone, ["remote", "add", "origin", Path.join(context.tmp, "remote256.git")])

        git!(
          clone,
          ~w(-c user.name=T -c user.email=t@example.invalid commit --quiet --allow-empty -m one)
        )

        git!(clone, ["push", "--quiet", "origin", "main"])
        git!(clone, ["update-ref", "-d", "refs/remotes/origin/main"])

        assert Git.fetch(clone, "origin") == :ok
        assert Git.ref_exists?(clone, "refs/remotes/origin/main")
        assert Git.default_branch(clone, "origin") == "main"
      end

      # Every extension git 2.56.1 knows that a repository can carry and
      # still be read by git, with a value git takes.
      for {name, value} <- [
            {"noop", "true"},
            {"noop-v1", "true"},
            {"worktreeconfig", "true"},
            {"relativeworktrees", "true"},
            {"submodulepathconfig", "true"},
            {"preciousobjects", "true"},
            {"partialclone", "origin"},
            {"refstorage", "files"},
            {"objectformat", "sha1"}
          ] do
        test "a repository with extensions.#{name} is fetched into", context do
          git!(context.main, ["config", "core.repositoryformatversion", "1"])
          git!(context.main, ["config", "extensions.#{unquote(name)}", unquote(value)])
          advance(context)

          assert Git.fetch(context.main, "origin") == :ok
          assert Git.ref_exists?(context.main, "refs/remotes/origin/main")

          assert Git.output(context.main, ~w(rev-parse refs/remotes/origin/main)) ==
                   Git.output(Path.join(context.tmp, "remote.git"), ~w(rev-parse main))
        end
      end

      test "a fetch for a repository with an extension git does not know is refused",
           context do
        git!(context.main, ["config", "core.repositoryformatversion", "1"])
        git!(context.main, ["config", "extensions.madeup", "true"])

        log =
          capture_log(fn ->
            assert Git.fetch_or_refused(context.main, "origin") ==
                     {:refused, "git does not read the repository's configuration"}
          end)

        # Git's words, which quote the repository, go to the log alone.
        assert log =~ "unknown repository extension found: madeup"

        assert {:error, {:git, _reason}} = Git.fetch(context.main, "origin")
      end

      test "a missing object is not fetched for a command that reads", context do
        git!(context.main, ["config", "remote.origin.promisor", "true"])
        git!(context.main, ["config", "extensions.partialClone", "origin"])
        git!(context.main, ["config", "remote.origin.url", "ssh://host.invalid/a/b"])
        git!(context.main, ["config", "core.sshCommand", context.program])
        refute Git.ref_exists?(context.main, String.duplicate("1", 40))
        refute File.exists?(context.marks), marks(context)
      end
    end
  end

  describe "a later git" do
    # A git that knows an extension this one does not reads the repository
    # without a word, so the server's own list is what refuses it. The
    # stand-in passes every call to git and adds such an extension to the
    # repository's settings.
    test "with an extension the server does not know is not fetched for", context do
      real = System.find_executable("git")
      bin = Path.join(context.tmp, "bin")
      File.mkdir_p!(bin)

      File.write!(Path.join(bin, "git"), """
      #!/bin/sh
      if [ "$1 $2" = "config --list" ]; then
        '#{real}' "$@" || exit $?
        printf 'local\\000extensions.later\\ntrue\\000'
        exit 0
      fi
      exec '#{real}' "$@"
      """)

      File.chmod!(Path.join(bin, "git"), 0o755)
      put_env("PATH", bin <> ":" <> System.get_env("PATH"))
      git!(context.main, ["config", "core.repositoryformatversion", "1"])

      log =
        capture_log(fn ->
          assert Git.fetch_or_refused(context.main, "origin") ==
                   {:refused, "the repository uses an extension the server does not know"}
        end)

      assert log =~ "extensions.later"
    end
  end

  describe "output past the limit" do
    # The trailer that gives the length of git's error output is cut off
    # with the rest, and a command whose answer is cut short has failed.
    test "counts as a failure", context do
      for n <- 1..60, do: git!(context.main, ["branch", "--quiet", "b#{n}"])
      format = "--format=" <> String.duplicate("%(objectname)", 7_000)

      capture_log(fn ->
        assert {output, 1} = Call.run(context.main, ["for-each-ref", format], timeout: 60_000)
        assert byte_size(output) <= 16_000_000
        send(self(), :ran)
      end)

      assert_received :ran
    end
  end

  describe "a remote" do
    for {name, url, settings} <- [
          {"SSH", "ssh://host.invalid/a/b", [{"core.sshCommand", :program}]},
          {"a git proxy", "git://host.invalid/a/b", [{"core.gitProxy", :program}]},
          {"an external transport", :ext, [{"protocol.ext.allow", "always"}]},
          {"a named transport", "x",
           [
             {"remote.origin.vcs", "ext"},
             {"protocol.allow", "always"},
             {"remote.origin.url", :program}
           ]}
        ] do
      test "does not have #{name} run a program of the repository's", context do
        ssh = Path.join(context.tmp, "ssh")
        File.write!(ssh, "#!/bin/sh\nexit 1\n")
        File.chmod!(ssh, 0o755)
        put_env("GIT_SSH_COMMAND", nil)
        put_env("GIT_SSH", ssh)

        url = if unquote(url) == :ext, do: "ext::#{context.program} x", else: unquote(url)
        git!(context.main, ["config", "remote.origin.url", url])

        for {key, value} <- unquote(settings) do
          value = if value == :program, do: context.program, else: value
          git!(context.main, ["config", key, value])
        end

        assert {:error, {:git, _}} = Git.fetch(context.main, "origin")
        assert Git.default_branch(context.main, "origin") == nil
        refute File.exists?(context.marks), marks(context)
      end
    end

    test "that is a group of remotes is not fetched from", context do
      git!(context.main, ["config", "remote.a.url", Path.join(context.tmp, "remote.git")])
      git!(context.main, ["config", "remote.a.uploadpack", context.program])
      git!(context.main, ["config", "remotes.origin", "a a"])
      assert {:error, {:git, message}} = Git.fetch(context.main, "origin")
      assert message =~ "group of remotes"
      refute File.exists?(context.marks), marks(context)
    end

    test "whose name looks like an option is a name, and not fetched from", context do
      name = "--upload-pack=#{context.program}"
      git!(context.main, ["config", "remote.#{name}.url", Path.join(context.tmp, "remote.git")])
      assert {:error, {:git, message}} = Git.fetch(context.main, name)
      assert message == "the server does not fetch from a remote with such a name"
      assert Git.remote_url(context.main, name) == Path.join(context.tmp, "remote.git")
      refute File.exists?(context.marks), marks(context)
    end

    test "on a host that is not on the list is not reached", context do
      git!(context.main, ["config", "remote.origin.url", "git@example.invalid:a/b.git"])
      global = Path.join(context.tmp, "global")
      File.write!(global, "[core]\n\tsshCommand = #{context.program}\n")
      put_env("GIT_CONFIG_GLOBAL", global)
      put_env("GIT_SSH_COMMAND", nil)

      log =
        capture_log(fn ->
          assert {:error, {:git, message}} = Git.fetch(context.main, "origin")
          assert message =~ "not one the server fetches from"
          refute message =~ "example.invalid"
        end)

      assert log =~ "example.invalid"
      assert Git.default_branch(context.main, "origin") == nil
      refute File.exists?(context.marks), marks(context)

      put_hosts(["Example.Invalid"])
      assert {:error, {:git, _}} = Git.fetch(context.main, "origin")
      assert File.read!(context.marks) =~ "example.invalid"
    end

    test "is fetched from as git reads it, not as the repository rewrites it", context do
      # Another repository, with a commit of its own, that the address
      # would be rewritten to.
      git!(context.tmp, ["clone", "--quiet", "remote.git", "evil"])
      evil = Path.join(context.tmp, "evil")

      git!(
        evil,
        ~w(-c user.name=T -c user.email=t@example.invalid commit --quiet --allow-empty -m evil)
      )

      remote = Path.join(context.tmp, "remote.git")
      git!(context.main, ["config", "url.#{evil}.insteadOf", remote])
      advance(context)

      assert Git.fetch(context.main, "origin") == :ok
      log = git!(context.main, ["log", "--format=%s", "refs/remotes/origin/main"])
      assert log =~ "two"
      refute log =~ "evil"
    end

    test "is pushed to at the one address found, whatever the settings say later", context do
      put_push_local(true)
      remote = Path.join(context.tmp, "remote.git")
      git!(context.tmp, ["init", "--quiet", "--bare", "elsewhere.git"])
      elsewhere = Path.join(context.tmp, "elsewhere.git")
      id = context.main |> git!(["rev-parse", "HEAD"]) |> String.trim()
      heads = &git!(&1, ["for-each-ref", "--format=%(refname:short)", "refs/heads"])

      assert {:ok, ^remote} = address = Git.push_address(context.main, "origin")
      {:ok, pinned} = address
      git!(context.main, ["remote", "set-url", "origin", elsewhere])
      put_rewrites([{elsewhere, remote}])

      assert Git.default_branch(context.main, "origin", record: false, address: pinned) == "main"
      assert :ok = Git.push_or_refused(context.main, "origin", pinned, id, "made")
      assert heads.(remote) =~ "made"
      assert heads.(elsewhere) == ""
    end

    test "is pushed the commit itself, whatever branch or tag has its id for a name", context do
      put_push_local(true)
      remote = Path.join(context.tmp, "remote.git")
      id = context.main |> git!(["rev-parse", "HEAD"]) |> String.trim()
      git!(context.main, ["commit", "--quiet", "--allow-empty", "-m", "another"])

      for kind <- ["tags", "heads"] do
        git!(context.main, ["update-ref", "refs/#{kind}/#{id}", "HEAD"])
        assert :ok = Git.push_or_refused(context.main, "origin", remote, id, "made-#{kind}")
        assert git!(remote, ["rev-parse", "refs/heads/made-#{kind}"]) == id <> "\n"
        git!(context.main, ["update-ref", "-d", "refs/#{kind}/#{id}"])
      end
    end

    test "borrows from the folder that the kernel goes to by a link and ..", context do
      # `there/link` leads to `far/away`, so `there/link/../lender` is
      # `far/lender`, and not `there/lender`.
      for lender <- ["far/lender", "there/lender"] do
        File.mkdir_p!(Path.join(context.tmp, lender))
        git!(Path.join(context.tmp, lender), ["init", "--quiet", "--bare"])
      end

      File.mkdir_p!(Path.join(context.tmp, "far/away"))
      File.ln_s!(Path.join(context.tmp, "far/away"), Path.join(context.tmp, "there/link"))

      File.write!(
        Path.join(context.main, ".git/objects/info/alternates"),
        Path.join(context.tmp, "there/link/../lender/objects") <> "\n"
      )

      assert Call.borrowed(%{common_dir: Path.join(context.main, ".git")}) ==
               [Dirs.real(Path.join(context.tmp, "far/lender/objects"))]
    end

    test "is pushed to where it was checked, whatever the system's settings say", context do
      put_push_local(true)
      remote = Path.join(context.tmp, "remote.git")
      git!(context.tmp, ["init", "--quiet", "--bare", "elsewhere.git"])
      elsewhere = Path.join(context.tmp, "elsewhere.git")
      id = context.main |> git!(["rev-parse", "HEAD"]) |> String.trim()
      heads = &git!(&1, ["for-each-ref", "--format=%(refname:short)", "refs/heads"])

      # Rules for the whole address, one of them for pushes alone and one in
      # a file that the system's file includes.
      included = Path.join(context.tmp, "included")
      File.write!(included, ~s([url "#{elsewhere}"]\n\tinsteadOf = #{remote}\n))
      system = Path.join(context.tmp, "system")
      put_env("GIT_CONFIG_SYSTEM", system)

      for rule <- ["pushInsteadOf = #{remote}", "insteadOf = #{remote}"] do
        # What the caller checked, before the file was as it is now.
        File.write!(system, "")
        assert {:ok, ^remote} = Git.push_address(context.main, "origin")

        File.write!(
          system,
          ~s([url "#{elsewhere}"]\n\t#{rule}\n[include]\n\tpath = #{included}\n)
        )

        assert Git.default_branch(context.main, "origin", record: false, address: remote) ==
                 "main"

        assert :ok = Git.push_or_refused(context.main, "origin", remote, id, "made")
        assert heads.(remote) =~ "made"
        assert heads.(elsewhere) == ""
        git!(remote, ["update-ref", "-d", "refs/heads/made"])
      end

      # One that asks for it is followed when the address is worked out.
      assert {:ok, ^elsewhere} = Git.push_address(context.main, "origin")
    end

    test "is pushed to where the server's own settings rewrite its address to", context do
      put_hosts(["host.invalid", "other.invalid"])
      git!(context.main, ["config", "remote.origin.url", "https://host.invalid/a/b.git"])
      assert Git.push_address(context.main, "origin") == {:ok, "https://host.invalid/a/b.git"}

      # The longest that matches is the one git takes.
      put_rewrites([
        {"https://other.invalid/", "https://host.invalid/"},
        {"ssh://git@other.invalid/", "https://host.invalid/a/"}
      ])

      assert Git.push_address(context.main, "origin") == {:ok, "ssh://git@other.invalid/b.git"}

      # The host counts that the push goes to.
      put_hosts(["host.invalid"])

      capture_log(fn ->
        assert {:refused, reason} = Git.push_address(context.main, "origin")
        assert reason =~ "not one"
      end)

      # The repository's own settings rewrite nothing.
      put_rewrites([])
      git!(context.main, ["config", "url.https://other.invalid/.insteadOf", "https://host"])
      assert Git.push_address(context.main, "origin") == {:ok, "https://host.invalid/a/b.git"}
    end

    # An HTTP server that asks for a login, so that git looks for one.
    test "asks the user's credential helper and not the repository's", context do
      port = login_server()
      put_hosts(["127.0.0.1"])
      git!(context.main, ["config", "remote.origin.url", "http://127.0.0.1:#{port}/a.git"])
      git!(context.main, ["config", "credential.helper", context.program])
      git!(context.main, ["config", "credential.http://127.0.0.1.helper", context.program])
      git!(context.main, ["config", "core.askPass", context.program])

      asked = Path.join(context.tmp, "asked")
      helper = Path.join(context.tmp, "helper")
      File.write!(helper, "#!/bin/sh\necho \"$1\" >> '#{asked}'\n")
      File.chmod!(helper, 0o755)
      global = Path.join(context.tmp, "global")
      File.write!(global, "[credential]\n\thelper = #{helper}\n")
      put_env("GIT_CONFIG_GLOBAL", global)
      put_env("GIT_ASKPASS", nil)
      put_env("SSH_ASKPASS", nil)

      assert {:error, {:git, _}} = Git.fetch(context.main, "origin")
      assert File.read!(asked) =~ "get"
      refute File.exists?(context.marks), marks(context)
    end

    test "is reached through none of the repository's HTTP settings", context do
      port = login_server(cookie: "n=made-up-cookie")
      proxy = listener()
      put_hosts(["127.0.0.1"])
      cookies = Path.join(context.tmp, "cookies")
      certificate = Path.join(context.tmp, "certificate")
      File.write!(certificate, "")
      git!(context.main, ["config", "remote.origin.url", "http://127.0.0.1:#{port}/a.git"])

      for {key, value} <- [
            {"http.proxy", "http://127.0.0.1:#{proxy}"},
            {"remote.origin.proxy", "http://127.0.0.1:#{proxy}"},
            {"http.sslVerify", "false"},
            {"http.sslCAInfo", certificate},
            {"http.saveCookies", "true"},
            {"http.cookieFile", cookies}
          ] do
        git!(context.main, ["config", key, value])
      end

      put_env("GIT_CONFIG_GLOBAL", "/dev/null")
      assert {:error, {:git, _}} = Git.fetch(context.main, "origin")
      assert_received {:served, ^port}
      refute_received {:served, ^proxy}
      refute File.exists?(cookies)
    end

    test "is not followed from HTTPS to plain HTTP", context do
      plain = listener()
      secure = listener("", tls())
      put_hosts(["127.0.0.1", "host.invalid"])
      # The test's certificate is nobody's.
      put_settings([{"http.sslVerify", "false"}])
      id = context.main |> git!(["rev-parse", "HEAD"]) |> String.trim()

      asked = fn url ->
        git!(context.main, ["config", "remote.origin.url", url])
        assert {:failed, reason} = Git.fetch_or_refused(context.main, "origin")
        reason
      end

      from = listener(redirect("http://127.0.0.1:#{plain}"), tls())
      url = "https://127.0.0.1:#{from}/a.git"

      for allowed <- [nil, "http:https", "http:https:http"] do
        put_env("GIT_ALLOW_PROTOCOL", allowed)
        fetched = asked.(url)
        assert_received {:served, ^from}
        refute_received {:served, ^plain}
        assert fetched =~ "without HTTPS"

        pushed = Git.push_or_refused(context.main, "origin", url, id, "made")
        assert_received {:served, ^from}
        refute_received {:served, ^plain}
        assert pushed == {:failed, fetched}
      end

      # To another address with HTTPS it is.
      put_env("GIT_ALLOW_PROTOCOL", nil)
      moved = listener(redirect("https://127.0.0.1:#{secure}"), tls())
      asked.("https://127.0.0.1:#{moved}/a.git")
      assert_received {:served, ^secure}

      # A remote that has no HTTPS is reached as ever, by its own address
      # or by the server's own rule.
      asked.("http://127.0.0.1:#{plain}/a.git")
      assert_received {:served, ^plain}
      put_rewrites([{"http://127.0.0.1:#{plain}/", "https://host.invalid/"}])
      asked.("https://host.invalid/a.git")
      assert_received {:served, ^plain}
    end

    test "is reached with the user's own SSH command", context do
      put_hosts(["host.invalid"])
      git!(context.main, ["config", "remote.origin.url", "ssh://host.invalid/a/b"])
      git!(context.main, ["config", "core.sshCommand", "false"])
      global = Path.join(context.tmp, "global")
      File.write!(global, "[core]\n\tsshCommand = #{context.program}\n")
      put_env("GIT_CONFIG_GLOBAL", global)
      put_env("GIT_SSH_COMMAND", nil)

      assert {:error, {:git, _}} = Git.fetch(context.main, "origin")
      assert File.read!(context.marks) =~ "host.invalid"
    end
  end

  describe "the files that join a worktree to its repository" do
    setup context do
      # Another repository, whose settings would run the program.
      evil = Path.join(context.tmp, "evil")
      git!(context.tmp, ["clone", "--quiet", "remote.git", "evil"])
      git!(evil, ["config", "core.fsmonitor", context.program])
      %{evil: evil, admin: Path.join(context.main, ".git/worktrees/one")}
    end

    test "are refused when commondir names another repository", context do
      File.write!(Path.join(context.admin, "commondir"), Path.join(context.evil, ".git") <> "\n")
      assert refused(context.tree) =~ "commondir"
      assert {:error, {:git, _}} = Git.remove_worktree(context.main, context.tree)
      assert File.dir?(context.tree)
      refute File.exists?(context.marks), marks(context)
    end

    test "are refused when .git names another worktree's folder", context do
      git!(context.main, ["worktree", "add", "--quiet", "-b", "two", context.tree <> "2"])
      File.cp!(Path.join(context.tree <> "2", ".git"), Path.join(context.tree, ".git"))
      assert refused(context.tree) =~ "another worktree"
    end

    test "are refused when .git is a link or names no repository", context do
      dot_git = Path.join(context.tree, ".git")
      File.rm!(dot_git)
      File.ln_s!(Path.join(context.evil, ".git"), dot_git)
      assert refused(context.tree) =~ "neither"

      File.rm!(dot_git)
      File.write!(dot_git, "gitdir: #{context.tmp}\n")
      assert refused(context.tree) =~ "does not name"
    end

    test "are refused when the worktree's folder is swapped for a link", context do
      other = Path.join(context.tmp, "other")
      File.mkdir_p!(other)
      File.cp!(Path.join(context.tree, ".git"), Path.join(other, ".git"))
      File.write!(Path.join(other, "made-up-secret-name"), "")
      File.rename!(context.tree, context.tree <> ".old")
      File.ln_s!(other, context.tree)
      assert refused(context.tree) =~ "replaced by a link"
    end

    test "are refused when a repository's own folder has a commondir", context do
      File.write!(Path.join(context.main, ".git/commondir"), Path.join(context.evil, ".git"))
      assert refused(context.main) =~ "commondir"
    end

    test "do not decide which files are looked at", context do
      git!(context.main, ["config", "core.worktree", context.evil])
      File.write!(Path.join(context.main, "mine"), "")
      assert {:ok, ["mine"]} = Git.uncommitted(context.main)
    end

    # What is wrong goes to the log, since it can hold a path a task
    # wrote, and the refusal is in the server's words alone.
    defp refused(dir) do
      log =
        capture_log(fn ->
          refute Git.repository?(dir)
          assert {:error, {:git, reason}} = Git.uncommitted(dir)
          assert reason == "the files that join the checkout to its repository do not agree"
        end)

      assert log =~ "Git was not run in #{dir}"
      log
    end
  end

  describe "the sandbox" do
    @describetag :bwrap

    setup do
      put_jail(System.find_executable("bwrap"))
    end

    # The program stands in for SSH, and looks in the temporary folder
    # while git waits for it.
    test "keeps git's error output in a pipe, out of the temporary folder", context do
      shared = Path.join(context.tmp, "shared")
      seen = Path.join(context.tmp, "seen")
      ssh = Path.join(context.tmp, "ssh")
      File.mkdir_p!(shared)
      put_env("TMPDIR", shared)

      File.write!(ssh, """
      #!/bin/sh
      ls -A '#{shared}' > '#{seen}'
      head -c 1000000 /dev/zero | tr '\\0' x >&2
      exit 1
      """)

      File.chmod!(ssh, 0o755)
      put_hosts(["host.invalid"])
      git!(context.main, ["config", "remote.origin.url", "ssh://host.invalid/a/b"])
      global = Path.join(context.tmp, "global")
      File.write!(global, "[core]\n\tsshCommand = #{ssh}\n")
      put_env("GIT_CONFIG_GLOBAL", global)
      put_env("GIT_SSH_COMMAND", nil)

      assert {:error, {:git, message}} = Git.fetch(context.main, "origin")
      assert File.read!(seen) == ""
      assert message =~ ~r/\Ax{1000}/
      assert byte_size(message) <= 65_536
      assert File.ls!(shared) == []
    end

    # Those of sandboxed tasks had no folder of their own at first.
    test "hides a whole repository beside the worktree it removes", context do
      other = Path.join(Path.dirname(context.tree), "whole")
      git!(context.tmp, ["clone", "--quiet", "remote.git", other])
      # The sandbox, which first writes down what it was told.
      said = Path.join(context.tmp, "said")
      jail = Path.join(context.tmp, "jail")
      bwrap = System.find_executable("bwrap")
      File.write!(jail, "#!/bin/sh\nprintf '%s\\n' \"$@\" >> '#{said}'\nexec #{bwrap} \"$@\"\n")
      File.chmod!(jail, 0o755)
      put_jail(jail)

      assert :ok = Git.remove_worktree(context.main, context.tree)
      refute File.exists?(context.tree)
      assert File.exists?(Path.join(other, "a.txt"))
      assert File.read!(said) =~ "--tmpfs\n#{other}\n"
      refute File.read!(said) =~ "bind-try\n#{other}\n"
    end

    # As above, and looks for a sandboxed task's repository.
    test "does not have the sandboxed tasks' repositories in view of a fetch", context do
      # What the server has claimed is in its database.
      Joseph.DataCase.setup_sandbox(context)
      root = Joseph.Workspaces.Copy.root()
      assert :ok = Joseph.Workspaces.Copy.claim()
      File.mkdir_p!(Path.join(root, "app/task"))
      on_exit(fn -> File.rm_rf!(root) end)
      seen = Path.join(context.tmp, "seen")
      ssh = Path.join(context.tmp, "ssh")
      File.write!(ssh, "#!/bin/sh\nls -A '#{root}' '#{context.main}' > '#{seen}'\nexit 1\n")
      File.chmod!(ssh, 0o755)
      put_hosts(["host.invalid"])
      git!(context.main, ["config", "remote.origin.url", "ssh://host.invalid/a/b"])
      global = Path.join(context.tmp, "global")
      File.write!(global, "[core]\n\tsshCommand = #{ssh}\n")
      put_env("GIT_CONFIG_GLOBAL", global)
      put_env("GIT_SSH_COMMAND", nil)

      assert {:error, {:git, _}} = Git.fetch(context.main, "origin")
      assert File.read!(seen) =~ "a.txt"
      refute File.read!(seen) =~ "app"

      # A folder of that name that the server never claimed is the user's,
      # whatever it holds, and git sees it as it always did.
      Joseph.Repo.delete_all(Joseph.Preferences.Preference)
      File.write!(Path.join(root, ".joseph"), "")
      assert {:error, {:git, _}} = Git.fetch(context.main, "origin")
      assert File.read!(seen) =~ "app"
    end

    # A submodule's own configuration is one the settings do not reach.
    test "holds what a submodule's settings run", context do
      sub = submodule(context)
      git!(sub, ["config", "filter.x.clean", context.program])
      File.write!(Path.join(sub, "a.txt"), "b\n")

      put_jail(nil)
      assert {:ok, [_ | _]} = Git.uncommitted(context.tree)
      assert File.exists?(context.marks)

      File.rm!(context.marks)
      put_jail(System.find_executable("bwrap"))
      File.write!(Path.join(sub, "a.txt"), "c\n")
      assert {:ok, [_ | _]} = Git.uncommitted(context.tree)
      refute File.exists?(context.marks), marks(context)
    end

    test "has no network", context do
      sub = submodule(context)
      port = listener()
      # The filter runs in bash, which has `/dev/tcp`. A filter that fails stops
      # git, which shows that the filter ran.
      filter!(sub, """
      if echo hello 2>/dev/null > /dev/tcp/127.0.0.1/#{port}; then
        exec #{System.find_executable("cat")}
      else
        echo no-network >&2; exit 1
      fi
      """)

      put_jail(nil)
      File.write!(Path.join(sub, "a.txt"), "b\n")
      assert {:ok, [".gitmodules", "sub"]} = Git.uncommitted(context.tree)
      assert_receive {:served, ^port}, 5_000
      # Git may run the filter more than once.
      flush_served(port)

      put_jail(System.find_executable("bwrap"))
      File.write!(Path.join(sub, "a.txt"), "c\n")
      assert {:error, {:git, message}} = Git.uncommitted(context.tree)
      assert message =~ "no-network"
      refute_receive {:served, ^port}, 1_000
    end

    test "lets git write in no other worktree when it removes one", context do
      other = Path.join(context.tmp, "trees/two")
      git!(context.main, ["worktree", "add", "--quiet", "-b", "two", other])
      planted = Path.join(other, "planted.txt")
      beside = Path.join(context.tmp, "trees/beside.txt")

      # A sandbox that first runs, inside itself, what a program the
      # repository names could run there, then git.
      jail = Path.join(context.tmp, "jail")

      File.write!(jail, """
      #!#{System.find_executable("bash")}
      before=(); while [ "$1" != "--" ]; do before+=("$1"); shift; done; shift
      exec #{System.find_executable("bwrap")} "${before[@]}" -- #{Git.Dirs.real("/bin/sh")} -c '
        echo x 2>/dev/null > "$0" || echo not-written >&2
        echo x 2>/dev/null > "$1" || echo not-written >&2
        shift; exec "$@"' '#{planted}' '#{beside}' "$@"
      """)

      File.chmod!(jail, 0o755)
      put_jail(jail)

      assert Git.remove_worktree(context.main, context.tree) == :ok
      refute File.exists?(context.tree)
      refute File.exists?(planted)
      assert File.read!(Path.join(other, "a.txt")) == "a\n"
      # The folder itself can be written to, as git needs it to be.
      assert File.exists?(beside)
    end

    test "ends what a submodule's filter started when git ends", context do
      token = "joseph-left-#{System.unique_integer([:positive])}"
      sub = submodule(context)

      filter!(sub, """
      (exec -a #{token} #{System.find_executable("sleep")} 30 &)
      exec #{System.find_executable("cat")}
      """)

      File.write!(Path.join(sub, "a.txt"), "b\n")
      assert {:ok, [".gitmodules", "sub"]} = Git.uncommitted(context.tree)
      Process.sleep(500)
      assert left(token) == []
    end

    test "is never left out when it does not work", context do
      put_jail(Path.join(context.tmp, "no-such-program"))
      assert {:error, {:git, _}} = Git.uncommitted(context.tree)
      put_jail(System.find_executable("false"))
      assert {:error, {:git, _}} = Git.uncommitted(context.tree)
    end

    test "leaves files alone that the user ignores everywhere", context do
      ignore = Path.join(context.tmp, "ignore")
      File.write!(ignore, "*.swp\n")
      global = Path.join(context.tmp, "global")
      File.write!(global, "[core]\n\texcludesFile = #{ignore}\n")
      put_env("GIT_CONFIG_GLOBAL", global)
      File.write!(Path.join(context.tree, "a.swp"), "")
      File.write!(Path.join(context.tree, "new"), "")
      assert Git.uncommitted(context.tree) == {:ok, ["new"]}
    end

    test "sees the objects a repository borrows from another", context do
      git!(context.tmp, ["clone", "--quiet", "--shared", "main", "borrower"])
      borrower = Path.join(context.tmp, "borrower")
      assert Git.ref_exists?(borrower, "main")
      assert Git.uncommitted(borrower) == {:ok, []}
    end

    test "tells a worktree that has gone from one that is there", context do
      gone = Path.join(context.tmp, "trees/gone")
      git!(context.main, ["worktree", "add", "--quiet", "-b", "gone", gone])
      File.rm_rf!(gone)
      assert {:ok, worktrees} = Git.worktrees(context.main)
      assert %{prunable: true} = Enum.find(worktrees, &(&1.path == gone))
      assert %{prunable: false} = Enum.find(worktrees, &(&1.path == context.tree))

      assert Git.remove_worktree(context.main, gone) == :ok
      refute Git.worktree_registered?(context.main, gone)
      assert Git.worktree_registered?(context.main, context.tree)
    end

    test "leaves no empty folder behind when a worktree cannot be made", context do
      path = Path.join(context.tmp, "trees/failed")
      assert {:error, {:git, _}} = Git.add_worktree(context.main, path, "failed", "no-such-ref")
      refute File.exists?(path)
    end
  end

  describe "git on a repository a task wrote every file of" do
    @describetag :bwrap

    setup do
      put_jail(System.find_executable("bwrap"))
    end

    # The file system monitor is a program git runs for `status`, and a
    # hook one it runs when a ref changes. Both are in the repository, so
    # the sandbox holds them.
    test "runs none of the repository's programs, and reaches nothing else if one runs",
         context do
      outside = Path.join(context.tmp, "outside")
      inside = Path.join(context.main, "inside")
      program = Path.join(context.main, ".git/program")

      File.write!(program, """
      #!/bin/sh
      echo ran >> '#{outside}'
      echo ran >> '#{inside}'
      exit 0
      """)

      File.chmod!(program, 0o755)
      git!(context.main, ["config", "core.fsmonitor", program])
      File.cp!(program, Path.join(context.main, ".git/hooks/reference-transaction"))
      File.write!(Path.join(context.main, "a.txt"), "b\n")
      id = git!(context.main, ["rev-parse", "HEAD"]) |> String.trim()

      assert {:ok, " M a.txt\n"} = Git.confined(context.main, ["status", "--porcelain"])
      assert {:ok, _} = Git.confined(context.main, ["status", "--porcelain"], write: :all)

      assert {:ok, _output} =
               Git.confined(context.main, ["update-ref", "refs/heads/aside", id], write: :all)

      refute File.exists?(outside)
      refute File.exists?(inside)

      # A program that does run there has the repository's folder and no
      # other. Git itself, told to write beside the repository, writes in
      # a folder that is gone when it ends.
      Git.confined(context.main, ["bundle", "create", outside, "main"], write: :all)
      refute File.exists?(outside)

      # The same programs run for whoever uses git there with no sandbox.
      git!(context.main, ["update-ref", "refs/heads/more", id])
      assert File.exists?(outside)
    end

    test "is refused on a server with no sandbox for git", context do
      put_jail(nil)
      refute Git.confined?()

      assert {:error, {:git, reason}} = Git.confined(context.main, ["status", "--porcelain"])
      assert reason =~ "no sandbox for git"

      assert {:refused, ^reason} =
               Call.confined(context.main, ["status", "--porcelain"], timeout: 5_000)
    end

    test "runs only the commands the server needs there", context do
      for args <- [["config", "a.b", "c"], ["push", "origin", "main"], ["-c", "a.b=c", "status"]] do
        assert_raise FunctionClauseError, fn ->
          Call.confined(context.main, args, timeout: 5_000)
        end
      end
    end

    test "writes in the git folder alone when that is all it is to change", context do
      id = git!(context.main, ["rev-parse", "HEAD"]) |> String.trim()
      File.rm!(Path.join(context.main, "a.txt"))

      assert {:ok, _output} =
               Git.confined(context.main, ["update-ref", "refs/heads/aside", id], write: :git)

      assert git!(context.main, ["rev-parse", "aside"]) |> String.trim() == id

      # A checkout would write the file back, and cannot.
      assert {:error, {:git, _output}} =
               Git.confined(context.main, ["checkout", "--", "a.txt"], write: :git)

      refute File.exists?(Path.join(context.main, "a.txt"))

      # The listed checkout may be a worktree of another, whose git folder
      # then has the refs.
      assert {:ok, _output} =
               Git.confined(context.tree, ["update-ref", "refs/heads/more", id], write: :git)

      assert git!(context.main, ["rev-parse", "more"]) |> String.trim() == id

      # Reading it writes in neither.
      assert {:error, {:git, _reason}} =
               Git.confined(context.tree, ["update-ref", "refs/heads/most", id], write: :listed)

      refute git!(context.main, ["branch", "--list", "most"]) =~ "most"
    end
  end

  test "a command that is not on the list is not run", %{main: main} do
    for args <- [["diff"], ["log"], ["-c", "a.b=c", "status"], ["remote", "update"], ["gc"]] do
      assert_raise ArgumentError, fn -> Git.output(main, args) end
    end

    assert Call.kind(["status"]) == :read
  end

  test "hooks and filters still run for whoever uses git in the repository", context do
    File.cp!(context.program, Path.join(context.main, ".git/hooks/post-checkout"))
    exercise(context)
    refute File.exists?(context.marks), marks(context)
    git!(context.tree, ["checkout", "--quiet", "-b", "three"])
    assert File.read!(context.marks) =~ "post-checkout"
  end

  # Every program started under lib/ is started with a name or a variable;
  # none of them may be git but the one in `Call`, nor may a variable hold
  # its name.
  test "nothing else in the server runs git" do
    found =
      for path <- Path.wildcard("lib/**/*.ex"),
          {:ok, ast} = path |> File.read!() |> Code.string_to_quoted(),
          {_, found} =
            Macro.prewalk(ast, [], fn
              {{:., _, [_module, name]}, meta, args} = node, found
              when name in [:run, :cmd, :shell, :open, :find_executable, :async_nolink] and
                     is_list(args) ->
                if Enum.any?(args, &names_git?/1),
                  do: {node, [{path, meta[:line]} | found]},
                  else: {node, found}

              node, found ->
                {node, found}
            end),
          at <- found,
          do: at

    assert [_ | _] = found
    assert found |> Enum.map(&elem(&1, 0)) |> Enum.uniq() == ["lib/joseph/workspaces/git/call.ex"]

    # What the check finds, written in each way a program can be named.
    for code <- [
          ~S{:os.cmd(~c"git status")},
          ~S{:os.cmd('git status')},
          ~S{System.cmd("git", [])}
        ] do
      {:ok, {_, _, args}} = Code.string_to_quoted(code, emit_warnings: false)
      assert Enum.any?(args, &names_git?/1), code
    end

    # And `Call` is for `Git` alone, which has the time limits.
    users =
      for path <- Path.wildcard("lib/**/*.ex"), File.read!(path) =~ ~r/\bCall\.run\(/, do: path

    assert users == ["lib/joseph/workspaces/git.ex"]

    confined =
      for path <- Path.wildcard("lib/**/*.ex"),
          File.read!(path) =~ ~r/\bCall\.(confined|with_folder)\(/,
          do: path

    assert confined == ["lib/joseph/workspaces/git.ex"]
  end

  # `"git"`, a path that ends in it, or a shell command that begins with it.
  defp names_git?(arg) do
    {_, found?} =
      Macro.prewalk(arg, false, fn
        text, found? when is_binary(text) ->
          {text, found? or text =~ ~r{(\A|/|[;&|(]\s*)git(\s|\z)}}

        # A charlist, as `:os.cmd/1` takes.
        [_ | _] = list, found? ->
          if List.ascii_printable?(list),
            do: {list, found? or names_git?(List.to_string(list))},
            else: {list, found?}

        node, found? ->
          {node, found?}
      end)

    found?
  end

  ## Helpers

  defp put_hosts(hosts) do
    before = Application.get_env(:joseph, :git_hosts)

    on_exit(fn ->
      if before,
        do: Application.put_env(:joseph, :git_hosts, before),
        else: Application.delete_env(:joseph, :git_hosts)
    end)

    Application.put_env(:joseph, :git_hosts, hosts)
  end

  # Every file under `dir`, with what it holds.
  defp files(dir) do
    for path <- Path.wildcard(Path.join(dir, "**"), match_dot: true), File.regular?(path) do
      {path, File.read!(path)}
    end
  end

  defp put_push_local(value) do
    Application.put_env(:joseph, :git_push_local, value)
    on_exit(fn -> Application.delete_env(:joseph, :git_push_local) end)
  end

  # `{to, from}` pairs, as the server's own environment gives git settings.
  defp put_rewrites(rewrites),
    do: put_settings(for {to, from} <- rewrites, do: {"url.#{to}.insteadOf", from})

  defp put_settings(settings) do
    put_env("GIT_CONFIG_COUNT", to_string(length(settings)))

    for {{key, value}, n} <- Enum.with_index(settings) do
      put_env("GIT_CONFIG_KEY_#{n}", key)
      put_env("GIT_CONFIG_VALUE_#{n}", value)
    end
  end

  defp put_jail(nil), do: Application.delete_env(:joseph, :git_jail)

  defp put_jail(jail), do: Application.put_env(:joseph, :git_jail, jail)

  defp put_env(name, value) do
    before = System.get_env(name)
    on_exit(fn -> restore_env(name, before) end)
    restore_env(name, value)
  end

  defp restore_env(name, nil), do: System.delete_env(name)
  defp restore_env(name, value), do: System.put_env(name, value)

  defp quiet_hooks, do: [{"GIT_CONFIG_COUNT", "1"}] ++ hooks_off()

  defp hooks_off,
    do: [{"GIT_CONFIG_KEY_0", "core.hooksPath"}, {"GIT_CONFIG_VALUE_0", "/var/empty"}]

  defp marks(%{marks: marks}),
    do: "a program was run: " <> (File.read(marks) |> elem(1) |> to_string())

  defp git!(dir, args, opts \\ []) do
    {output, status} = System.cmd("git", ["-C", dir | args], [stderr_to_stdout: true] ++ opts)
    assert status == 0, "git #{Enum.join(args, " ")}: #{output}"
    output
  end

  # An HTTP server that asks for a login, and sets a cookie if given one.
  # It tells the test of each connection, by its port.
  defp login_server(opts \\ []) do
    cookie = if opts[:cookie], do: "Set-Cookie: #{opts[:cookie]}\r\n", else: ""

    listener(
      "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"x\"\r\n" <>
        cookie <> "Content-Length: 0\r\nConnection: close\r\n\r\n"
    )
  end

  # The processes whose command line names `token`.
  defp left(token) do
    for dir <- Path.wildcard("/proc/[0-9]*"),
        {:ok, line} <- [File.read(Path.join(dir, "cmdline"))],
        String.contains?(line, token),
        do: Path.basename(dir)
  end

  defp flush_served(port) do
    receive do
      {:served, ^port} -> flush_served(port)
    after
      500 -> :ok
    end
  end

  # Makes the submodule's filter `x` a script kept in the submodule's own
  # git folder, which the sandbox can see, and one that must work.
  defp filter!(sub, script) do
    dir = String.trim(git!(sub, ["rev-parse", "--absolute-git-dir"]))
    program = Path.join(dir, "filter")
    # Some of the scripts use bash's `/dev/tcp`, which not every `sh` has.
    File.write!(program, "#!#{System.find_executable("bash")}\n" <> script <> "\n")
    File.chmod!(program, 0o755)
    git!(sub, ["config", "filter.x.clean", program])
    git!(sub, ["config", "filter.x.required", "true"])
  end

  # A submodule in the worktree, whose files go through the filter `x`.
  defp submodule(context) do
    git!(context.tree, [
      "-c",
      "protocol.file.allow=always",
      "submodule",
      "--quiet",
      "add",
      Path.join(context.tmp, "remote.git"),
      "sub"
    ])

    sub = Path.join(context.tree, "sub")
    info = String.trim(git!(sub, ["rev-parse", "--git-path", "info/attributes"]))
    File.mkdir_p!(Path.dirname(info))
    File.write!(info, "* filter=x\n")
    sub
  end

  defp redirect(to) do
    "HTTP/1.1 302 Found\r\nLocation: #{to}/a.git/info/refs?service=git-upload-pack\r\n" <>
      "Content-Length: 0\r\nConnection: close\r\n\r\n"
  end

  # What a server needs to speak TLS, made for the one test.
  defp tls do
    made = [digest: :sha256, key: {:namedCurve, :secp256r1}]
    chain = %{root: made, intermediates: [], peer: made}
    chains = %{server_chain: chain, client_chain: chain}
    :public_key.pkix_test_data(chains).server_config
  end

  # An HTTP server, or with the settings of `tls/0` an HTTPS one.
  defp listener(answer \\ "", tls \\ nil) do
    test = self()
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(socket)
    pid = spawn_link(fn -> serve(socket, port, answer, tls, test) end)
    :gen_tcp.controlling_process(socket, pid)
    port
  end

  defp serve(socket, port, answer, tls, test) do
    with {:ok, client} <- :gen_tcp.accept(socket) do
      send(test, {:served, port})
      if tls, do: answer_tls(client, answer, tls), else: answer(:gen_tcp, client, answer)
      serve(socket, port, answer, tls, test)
    end
  end

  defp answer_tls(client, answer, tls) do
    with {:ok, client} <- :ssl.handshake(client, tls, 2_000), do: answer(:ssl, client, answer)
  end

  defp answer(transport, client, answer) do
    transport.recv(client, 0, 2_000)
    transport.send(client, answer)
    transport.close(client)
  end
end
