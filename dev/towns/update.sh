#!/usr/bin/env bash
# Makes the town list that Joseph.QuickAnswers.Places reads: fetches the
# lists of GeoNames and the US Census Bureau's lists of people's names in
# 1990, and writes priv/towns/towns.txt, regions.txt and COPYRIGHT, the
# last with the SHA-256 of every file it was made from. Needs curl and
# Python 3; about 210 MB is fetched, and 3.3 MB is kept.
#
#   dev/towns/update.sh             fetch the sources
#   dev/towns/update.sh <folder>    use the sources in a folder
#
# GeoNames changes its files every day under the same names, so the result
# is committed and no build fetches it.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
OUT=$ROOT/priv/towns

GEONAMES=(cities5000.zip alternateNamesV2.zip admin1CodesASCII.txt admin2Codes.txt countryInfo.txt)
CENSUS=(dist.female.first dist.male.first dist.all.last)

if [ $# -gt 0 ]; then
  WORK=$(cd "$1" && pwd)
else
  WORK=$(mktemp -d)
  trap 'rm -rf "$WORK"' EXIT
  for file in "${GEONAMES[@]}"; do
    curl -fsSL -o "$WORK/$file" "https://download.geonames.org/export/dump/$file"
  done
  for file in "${CENSUS[@]}"; do
    curl -fsSL -o "$WORK/$file" "https://www2.census.gov/topics/genealogy/1990surnames/$file"
  done
fi

mkdir -p "$OUT"
python3 -I "$HERE/convert.py" "$WORK" "$OUT"

{
  cat <<'TEXT'
towns.txt and regions.txt are made from the geographical database of
GeoNames, https://www.geonames.org/, which is licensed under the Creative
Commons Attribution 4.0 International Licence,
https://creativecommons.org/licenses/by/4.0/. GeoNames provides the data
"as is", without warranty or any representation of accuracy, timeliness or
completeness.

They are changed from the original: dev/towns/convert.py keeps the towns
that still exist, with their English names, their country, region and
county, and their coordinates to two decimal places. It marks the names
that people also have, from the lists of names of 1990 of the US Census
Bureau, which are in the public domain, and a short list of its own.

Made from these files (SHA-256):

TEXT
  cd "$WORK"
  sha256sum "${GEONAMES[@]}" "${CENSUS[@]}"
} > "$OUT/COPYRIGHT"
