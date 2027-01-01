# Tests on GitHub

Every pull request, and `master` after each merge, runs what `mix precommit` runs, in [.github/workflows/ci.yml](../.github/workflows/ci.yml). A result takes about five minutes. The checks for the licence agreement and AI attribution are workflows of their own.

## What runs

| Check | Runs | When |
| --- | --- | --- |
| What changed | [.github/changes.sh](../.github/changes.sh), which decides whether the jobs below have anything to test | always |
| Compile, format, lock file, docs | `mix compile --warnings-as-errors`, `mix deps.unlock --check-unused`, `mix format --check-formatted`, and the test that the names and paths in the documentation exist | always |
| Tests (1 to 4 of 4) | `mix test --warnings-as-errors` in four parts, so a compiler warning in a test file fails them, with tmux, bubblewrap and jq installed | unless only documentation changed |
| JavaScript and browser tests | `node --test assets/test/` with Chromium, Firefox and WebKit, through [.github/javascript-tests.sh](../.github/javascript-tests.sh). It fails when a test was skipped or when none ran | unless only documentation changed |
| Nix (module checks), Nix (a machine installed from the module) | the flake's checks | when something the release is built from changed (`lib/`, `assets/`, `priv/`, `config/`, `mix.exs`, `mix.lock`, `.formatter.exs`), or `nix/`, `flake.nix`, `flake.lock` or the workflow itself |
| CI passed | [.github/gate.sh](../.github/gate.sh), which reads the results of the jobs above. It passes when every one of them passed, or was skipped because "What changed" said outright that it had nothing to test | always |

"CI passed" is the one check to require of a pull request. The others change their names and are skipped when they have nothing to do. Requiring it is a branch rule on `master`, which is set in the repository's settings and not by the workflow: until the rule is there, a red check stops no merge.

"CI passed" fails whenever it cannot tell. A job that failed or was cancelled fails it, and so does a job that is missing from the results, a job the script does not know, a result it does not expect, and an answer from "What changed" that is anything but `true` or `false`. "What changed" fails, and answers nothing, when git cannot compare the change with its base.

The machine installed from the module is the one job that builds the release and starts it, so it runs for most pull requests. It takes about three minutes (2 min 35 s and 3 min 30 s in two runs on 27 December 2026) and runs beside the tests, which take five, so the result comes no later for it.

GitHub tests a pull request as it would be after the merge with its base at that moment. A push to the pull request cancels the run before it. Only a pull request against `master` is tested, so one moved to `master` from another base has no "CI passed" until it is pushed to, or closed and reopened.

Not covered: the Android app's Gradle tests, the tests that need a real Whisper server (`:whisper`), and the release itself (`nix build .#joseph`), which only the "machine installed from the module" check builds.

## Running it here

```sh
mix precommit
```

runs everything but the Nix checks. The skill [finish-joseph-change](../.claude/skills/finish-joseph-change/SKILL.md) has the details, the Nix checks among them. To run one job's part:

```sh
MIX_ENV=test mix compile --warnings-as-errors
MIX_TEST_PARTITION=2 mix test --warnings-as-errors --partitions 4 --exclude node   # "Tests (2 of 4)"
.github/javascript-tests.sh                                   # needs Node 26 and the browsers, below
.github/changes.sh origin/master                              # which jobs a branch would run
mix test test/joseph/ci_test.exs                              # the tests of the workflow's own scripts
nix build --no-link .#checks.x86_64-linux.module
```

The browser tests want `npm install` in `dev/screenshots`, and then `npx playwright-core install chromium firefox webkit` there.

Each part has a database of its own (`joseph_test2.db` for part 2), so parts can run side by side in one checkout.

## When a check is red

1. Open the job that failed, not "CI passed". `gh run view <run> --log-failed` prints the log of the failed steps alone.
2. Run the named test here: `mix test test/path/to_test.exs:42`. For the format check run `mix format` and commit the result.
3. If it passes here, look at what differs on the runner before you call it chance:
   - `sh` is dash. It has no arrays and no `/dev/tcp`, and it refuses `kill -TERM -- -PID` (write `kill -s TERM -- -PID`).
   - `dd`, `head` and the rest are the Rust coreutils. GNU's have a `gnu` prefix, as in `gnudd`.
   - Files are made with umask 022, so a file that has to be private must be made so.
   - The machine is slower and has four processors. A limit of a second on something that starts a program is too short.
4. When a test fails by chance, find what it waits for and wait for that, in place of a fixed time. Do not add a retry. **Re-run failed jobs** on GitHub tells you whether it was chance; it does not repair the test, so open an issue with the log if you cannot fix it there and then.

When `master` itself is red, repair it before anything else is merged, because every pull request is tested with it.

## Changing the workflow

The repository is public, so the jobs run code that anyone may have sent. A pull request is tested with its own version of the workflow and of the scripts it runs, so a pull request that changes any of them needs a careful look before it is merged.

- The trigger stays `pull_request`, never `pull_request_target`, and the token stays read-only. No job gets a secret.
- Pin each action to a commit, with its version in a comment.
- Use GitHub's standard runners, which are free for a public repository.
- A new job goes into the `needs` of `passed` and into the rules at the top of `.github/gate.sh`. `test/joseph/ci_test.exs` fails until it is in both.
- A job is left out only on an answer of "What changed", written as `needs.changes.outputs.<answer> == 'true'`, and the gate's rules name that answer for it.
- Print nothing that a pull request chose, such as a file name, a branch name or a title: the runner takes commands from what a job prints. Give such a value to a step in `env`, never as `${{ }}` inside `run`.
- Every `run` step uses the workflow's default shell, which is bash with `pipefail`. Write a step's result straight to `$GITHUB_OUTPUT`, not through a pipe.
- A cache's key takes the runner's image from the output `image` of the setup action. `env.ImageOS` is empty in a key.
- The versions of Erlang and Elixir in [.github/actions/setup/action.yml](../.github/actions/setup/action.yml) are those of the flake's nixpkgs. Change them together with `flake.lock`. The coding agents do not move with it: see [Raising an agent's version](setup.md#raising-an-agents-version).
