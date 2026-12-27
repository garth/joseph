#!/usr/bin/env bash
# Says what a change touches, for the jobs of .github/workflows/ci.yml that
# can be left out: `code=true` unless only documentation changed, and
# `nix=true` when the Nix package or module may be affected. Anything it does
# not know counts as code. Usage: .github/changes.sh <base commit>
set -euo pipefail

files=$(git diff --name-only --no-renames "$1" HEAD)
echo "$files" >&2

code=false
nix=false

while IFS= read -r file; do
  case $file in
    "") ;;
    docs/* | .claude/skills/*.md | LICENSE.md | NOTICE) ;;
    */*) code=true ;;
    *.md) ;;
    *) code=true ;;
  esac

  case $file in
    nix/* | flake.nix | flake.lock | mix.exs | mix.lock | .github/workflows/ci.yml) nix=true ;;
  esac
done <<< "$files"

echo "code=$code"
echo "nix=$nix"
