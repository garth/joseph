#!/usr/bin/env bash
# Says what a change touches, for the jobs of .github/workflows/ci.yml that
# can be left out: `code=true` unless only documentation changed, and
# `nix=true` when it changes something the release is built from
# (nix/package.nix), the flake or the workflow. Anything it does not know
# counts as code. It prints those two lines and nothing else, and fails,
# printing neither, when git cannot compare with the base.
# Usage: .github/changes.sh <base commit>
set -euo pipefail

# On purpose, for one run: "CI passed" has to be red when this script fails.
echo "Failing on purpose." >&2
exit 1

# Names end with a NUL, so git writes each as it is, without quotes. They
# are never printed: the runner reads commands from what a job prints, and
# a pull request chooses its file names.
list=$(mktemp)
trap 'rm -f "$list"' EXIT
git diff --name-only --no-renames -z "$1" HEAD -- > "$list"

code=false
nix=false
count=0

while IFS= read -r -d '' file; do
  count=$((count + 1))

  case $file in
    docs/* | .claude/skills/*.md | LICENSE.md | NOTICE) ;;
    */*) code=true ;;
    *.md) ;;
    *) code=true ;;
  esac

  case $file in
    nix/* | flake.nix | flake.lock | .github/workflows/ci.yml) nix=true ;;
    mix.exs | mix.lock | .formatter.exs | config/* | lib/* | priv/* | assets/*) nix=true ;;
  esac
done < "$list"

echo "$count files changed" >&2
echo "code=$code"
echo "nix=$nix"
