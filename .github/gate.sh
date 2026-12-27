#!/usr/bin/env bash
# Decides "CI passed", the last job of .github/workflows/ci.yml, from the
# results of the jobs before it, which it reads as JSON (the workflow's
# `needs`) on its input. It passes only when every job passed, or was
# skipped because `changes` said outright that it had nothing to test.
# A job it does not know, one that is missing, a result other than those,
# an answer from `changes` that is not `true` or `false` and an input it
# cannot read all fail.
# Usage: .github/gate.sh < needs.json
set -euo pipefail

# Each job, with the answer of `changes` that decides whether it runs.
# A job with none always runs.
rules='{"changes": null, "checks": null, "test": "code", "javascript": "code", "nix": "nix"}'

# Only words from this script are printed, never a result or an answer as
# it came: the runner reads commands from what a job prints.
report=$(jq -rn --argjson rules "$rules" '
  def word:
    if type == "string" and test("\\A(success|failure|cancelled|skipped)\\z")
    then . else "an unexpected result" end;

  input
  | if type != "object" then error("the results are not an object") else . end
  | . as $needs
  | [
      ($rules | to_entries[] | . as {key: $job, value: $answer}
        | ($needs[$job] | if type == "object" then .result else null end) as $result
        | (if $answer == null then "true"
           else ($needs.changes | if type == "object" then .outputs else null end
                 | if type == "object" then .[$answer] else null end) end) as $wanted
        | if $result == null then {$job, ok: false, why: "missing"}
          elif $wanted == "true" then {$job, ok: ($result == "success"), why: ($result | word)}
          elif $wanted == "false" then
            {$job, ok: ($result == "skipped"), why: "\($result | word), with nothing to test"}
          else {$job, ok: false, why: "\($result | word), and no clear answer about \($answer)"}
          end),
      ($needs | keys_unsorted[] | . as $job | select($rules | has($job) | not)
        | {job: "a job this script does not know", ok: false, why: "add it to the rules"})
    ]
  | (.[] | "\(if .ok then "ok    " else "FAILED" end) \(.job): \(.why)"),
    (if length > 0 and all(.[]; .ok) then "CI passed." else "CI did not pass." end)
' 2>/dev/null) || report="CI did not pass: the results could not be read."

printf '%s\n' "$report"
[ "${report##*$'\n'}" = "CI passed." ]
