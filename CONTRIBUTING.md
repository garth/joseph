# Contributing to Joseph

Thank you for considering a contribution. Joseph is at an early stage, so please open an issue to discuss anything larger than a small fix before you start work. Report a security fault privately, as [SECURITY.md](SECURITY.md) says, and not in an issue. The design is described in [docs/design-spec.md](docs/design-spec.md).

## Licence and the contributor licence agreement

Joseph is source-available under the [PolyForm Noncommercial 1.0.0](LICENSE.md) licence. Because the project may also be offered under commercial terms, every contributor signs a short [contributor licence agreement](CLA.md) (CLA). In it you:

- confirm that you have the right to submit your work;
- grant the maintainer a perpetual, irrevocable licence to use, modify, sublicense and relicense it, including commercially;
- keep your copyright. Everyone else receives your contribution under the project's licence.

One file has another licence: `nix/speech/joseph_speech.py`, the program that reads replies aloud, is under the GNU General Public License, version 3 or later, because it imports Piper, which is under that licence. The text is in [nix/speech/COPYING](nix/speech/COPYING). Do not copy code between that file and the rest of the repository, and import nothing of the server into it.

Exceptions can be agreed case by case; ask in the issue or pull request.

### Signing

A bot checks each pull request. If you have not signed yet, it comments with instructions. To sign, reply on the pull request with:

> I have read the CLA Document and I hereby sign the CLA

You sign once; the signature covers your later pull requests. A pull request cannot be merged until all of its authors have signed.

## Making a change

```sh
mix setup        # fetch deps, create and migrate the database, build assets
mix test         # run the tests
mix precommit    # compile with warnings as errors, unlock unused deps, format, test
```

Run `mix precommit` before you open a pull request and keep each pull request to one topic. GitHub runs the same checks on it; [docs/ci.md](docs/ci.md) says what to do when one is red.

### Before you open a pull request

- `mix precommit` passes. `mix test` also runs the JavaScript tests in `assets/test/` when Node is installed, so install it; the tests that need a browser use the Chromium that `dev/screenshots` finds and say so when they are skipped.
- When a change alters how Joseph is installed, configured or used, update the guides under [docs/](docs/) and the relevant section of [docs/design-spec.md](docs/design-spec.md) in the same pull request.
- Write in British English ("licence", "artefacts", "colour"), in the app, the docs, comments and commit messages. The repository has a `humanizer` skill for Claude Code (`.claude/skills/humanizer/`) that the maintainer runs over every change to prose; plain, direct text passes it unchanged.
- Call the agent the user talks to Joseph. `coordinator` survives only in identifiers.
- If you develop on a machine that also runs an installed Joseph service, keep your development server off its state: run `. dev/isolated-env.sh` first, which drops the service's settings from the shell and points the database, folders, socket and tmux server at a temporary folder. Tests set their own.
- After changing dependencies, update the `hash` in `nix/package.nix`.
- Leave AI attribution out of commit messages and pull request text: no `Co-Authored-By:` trailer naming an AI tool, no "Generated with" line and no robot emoji. `mix setup` turns on the `commit-msg` hook in `.githooks/` that refuses them, and the "No AI attribution" check fails a pull request that has one.
- Retake the README's screenshots when you change a page they show ([dev/screenshots/README.md](dev/screenshots/README.md)).
