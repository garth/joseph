---
name: finish-joseph-change
description: Get a branch of this repository (Joseph) ready to merge, from migration timestamps and mix precommit to Nix checks, docs and the pull request. Use when adding or editing an Ecto migration here, or when a change is done and needs its final checks, a pull request, or an update against master. Not for writing the feature or for deploying it.
---

# Finish a change to Joseph

GitHub runs the same checks on every pull request, and the Nix ones when something the release is built from changes. [docs/ci.md](../../../docs/ci.md) has what each check does and what to do when one is red. Run them here first all the same: a red check costs a push and another wait.

Work on the task's branch. Never push to `master`, never force-push, and never merge a pull request without the user's approval. `mix precommit` never touches the live service. To see the change running, use the `run-joseph-locally` skill.

## Migrations

Timestamps here run ahead of the calendar, so the one `mix ecto.gen.migration` gives is too early. A new migration has to sort after master's latest and must not share a timestamp with one on another open branch. List what is taken:

```sh
git fetch origin
latest=$(git ls-tree --name-only origin/master priv/repo/migrations/ | grep -oE '[0-9]{14}_.*' | tail -1)
echo "master: $latest"
for b in $(git for-each-ref --format='%(refname:short)' refs/remotes/origin); do
  git ls-tree --name-only $b priv/repo/migrations/ 2>/dev/null | grep -oE '[0-9]{14}_.*' |
    awk -v l="$latest" -v b="$b" '$0 > l {print b": "$0}'
done
```

Generate the file, then rename it to a day after the latest of these, at `090000`. Check again just before the pull request is merged: whichever branch comes second has to rename, and that is safe only while the migration has run nowhere but in development and test databases.

- The installed service migrates its database when it starts, so your migration meets real rows with nobody watching. Try it on a database with rows in it: seed an isolated server's folder from master, then run `mix ecto.migrate` on the same folder from your branch. A development server does not migrate by itself, and every page is a 503 until you do.
- Never run a migration, or a query of your own, against the live database.
- After you edit or rename a migration that has already run in your checkout, delete `joseph_test.db` and its `-shm` and `-wal` files. Otherwise the tests go on with the old table.
- The event log is the source of truth. A new table that is a projection of it needs a way to be rebuilt.
- Rows that wait to be sent again, such as those in `app_notices`, keep the text they were written with. A change to that text needs a migration that rewrites them.

## Bring in master

```sh
git fetch origin
git merge origin/master
mix deps.get
```

Merge `origin/master`, because a worktree's local `master` is often old. Do not rebase a branch that is pushed. In `docs/upgrading.md` a conflict is nearly always two notes at the top: keep both, newest first.

## Run the checks

```sh
(cd dev/screenshots && npm install --no-audit --no-fund)   # once in a checkout
git add -A
mix precommit > _build/precommit.log 2>&1; echo "exit $?"
grep -E "^(Result|Failed)|^  +[0-9]+\) " _build/precommit.log
git status --short
```

- Do not pipe it into `tail`: the exit status is then `tail`'s, and a failed run looks like a pass.
- `git add` comes first because `test/joseph/docs_test.exs` counts only files git knows. The docs it covers may name a path, a module or a function only while it exists.
- It formats the code, so commit what `git status` shows afterwards.
- The browser tests in `assets/test/` skip themselves when `dev/screenshots/node_modules` or Chromium is missing, and `mix test` still passes. Check that `node --test assets/test/` ends with `skipped 0`.
- `mix test` leaves out tests whose program is missing, such as `tmux`, `jq` or `node`. `test/test_helper.exs` has the list.
- Two runs of `mix test` in one checkout share `joseph_test.db`, so run one at a time, or give each a `MIX_TEST_PARTITION` of its own: the database is then `joseph_test<partition>.db`.
- With several agents at work the machine is slow and tests with short time limits fail. `mix precommit --max-cases 4` is steadier. It takes about seven minutes.

Then what the change calls for:

| Changed | Also run |
| --- | --- |
| `nix/`, `flake.nix`, or an environment variable the server reads | `nix build --no-link .#checks.x86_64-linux.{module,server-env,harnesses,subscriptions,auto-compact-window}` (about a minute) |
| `nix/module.nix`, or what a new host needs | `nix build --no-link .#checks.x86_64-linux.install`, which boots a machine and needs `/dev/kvm` |
| `mix.lock` | the hash below |
| `android/` | the Gradle tests, as in the `run-joseph-locally` skill's `android.md`. `mix test` does not run them |
| An MCP tool | the lists of tools in `test/joseph/mcp_test.exs`, and arguments for it in `test/joseph/mcp/no_raw_text_test.exs` |
| A page the README shows | `dev/screenshots/run.sh`, and look at each picture |

The flake sees only files git knows, so add new ones first.

Nix does not notice that a dependency changed while the hash in `nix/package.nix` stays the same. After a change to `mix.lock`, set the hash there to `sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=`, run `nix build --no-link .#joseph`, and put in the one it reports under `got:`. Then build again.

## A test that fails

Do not call it flaky until you have shown that it is. Run it alone, ten times:

```sh
for i in $(seq 10); do mix test test/path/to_test.exs:42 > _build/one.log 2>&1 && echo pass || echo fail; done
uptime
```

- Run its whole file too. On its own a test with a limit of a few milliseconds can fail every time, because the first page it opens has all the code to load, and pass after the others in the file.
- If it always fails, see whether master fails too, in a checkout of its own: `git worktree add --detach /path/to/folder origin/master`, then `mix deps.get` there. Remove it with `git worktree remove`.
- If it fails sometimes, look for a time limit or a sleep in the test, and compare the load average with the number of cores. Then run it again when the machine is quieter.
- Report the count, the load and whether master does the same. Fix a race your change made. Do not raise a time limit just to get a pass.

## Docs

The table under "Where things are written down" in [CLAUDE.md](../../../CLAUDE.md#where-things-are-written-down) says which file each kind of fact belongs in. Before the pull request:

- Update the guide the change belongs in, the section of `docs/design-spec.md`, and the file in `docs/architecture/` for code it describes. Those files have one sentence to a line.
- Add a note to `docs/upgrading.md` when an update needs a step or changes behaviour. The heading is `## 24 December 2026: what changed`, with the date of the merge, so correct it if the merge comes later.
- Put a plan in `docs/<name>-plan.md`, with an italic status line at the top and a row in `docs/README.md`.
- Name a Kotlin member as `FILES_PATH` in `Server.kt`. Written with a dot between them, the docs test takes the two for an Elixir module.
- Run everything a person or an agent reads through the `humanizer` skill, the commit messages and the pull request included.

## The pull request

The repository is public. Before you push, read the whole diff (`git diff origin/master...HEAD`) for names, hosts, addresses, tokens and real conversations.

```sh
git push -u origin HEAD
gh pr create --base master --title "..." --body-file /path/to/body.md
```

- No `Co-Authored-By:` trailer and no other AI attribution, in commits or in the pull request. `.githooks` refuses such a commit once `mix setup` has turned the hooks on, and a workflow checks again. To fix a message that is already pushed, ask the user: it would take a force-push.
- In the body, say what changed and why, which checks ran and with what result, what was tried by hand and what was not. Reviews and their answers are kept in the body and the commit messages too.
- For screenshots, commit them, note the commit's SHA, and remove them in the next commit. Link to `blob/<sha>/<path>?raw=true`.
- If the branch is checked out in another worktree, work on `git checkout --detach origin/<branch>` and push with `git push origin HEAD:<branch>`.

### Stacked pull requests

GitHub deletes a branch when its pull request is merged, and may then close the ones based on it. So before the lower one is merged, look for others with `gh pr list --base <branch>` and point each at master with `gh pr edit <number> --base master`. Pull requests are merged with a merge commit; a squash would make the next one in the stack conflict with itself.

## Ready to merge

Report the pull request as ready when all of these hold, and leave the merge to the user:

- It contains the current `origin/master`, and the checks ran after that merge.
- No migration timestamp clashes.
- `git status` is clean and everything is pushed.
- `gh pr checks` passes, "CI passed" among them.
- Any failure you did not fix is in the report, with the evidence.
