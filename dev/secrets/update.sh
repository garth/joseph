#!/usr/bin/env bash
# Vendors the gitleaks rule set that Joseph.Secrets runs: fetches
# config/gitleaks.toml and LICENSE at a gitleaks tag into priv/secrets/,
# and writes priv/secrets/gitleaks.json from the TOML, with the tag and
# the TOML's SHA-256, so that the app reads JSON and needs no TOML
# library. Needs curl and Python 3.11 or later (for tomllib).
#
#   dev/secrets/update.sh            the tag in priv/secrets/gitleaks.json
#   dev/secrets/update.sh v8.31.0    another tag
#
# The JSON alone is read at run time. A test checks that the SHA-256 it
# records is the TOML's, so the two cannot drift apart. A new rule set
# changes Joseph.Secrets.version/0, and the next boot masks the history
# again.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
OUT=$ROOT/priv/secrets

TAG=${1:-$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["source"]["tag"])' "$OUT/gitleaks.json")}
BASE=https://raw.githubusercontent.com/gitleaks/gitleaks/$TAG

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

curl -fsSL -o "$WORK/gitleaks.toml" "$BASE/config/gitleaks.toml"
curl -fsSL -o "$WORK/LICENSE" "$BASE/LICENSE"

python3 -I "$HERE/convert.py" "$WORK/gitleaks.toml" "$TAG" > "$WORK/gitleaks.json"

cp "$WORK/gitleaks.toml" "$OUT/gitleaks.toml"
cp "$WORK/LICENSE" "$OUT/LICENSE.gitleaks"
cp "$WORK/gitleaks.json" "$OUT/gitleaks.json"

echo "Vendored gitleaks $TAG into $OUT"
