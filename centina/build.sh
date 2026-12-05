#!/bin/zsh
# Bundles exact_entry.mjs and the Centina modules it imports into centina_exact.js (one classic
# script defining RendreExact) and copies it to the web edition: both editions run this file.
#   CENTINA   the Centina checkout (required)
#   WEB       the web edition checkout to copy into (default: none); its vendor/centina/ gets the bundle
# The header names the Centina commit, so a released Centina can replace it by rebuilding.
set -euo pipefail
H=${0:A:h}
: ${CENTINA:?set CENTINA to a Centina checkout}
ESBUILD=${ESBUILD:-$(command -v esbuild)}
BRANCH=$(git -C $CENTINA rev-parse --abbrev-ref HEAD)
COMMIT=$(git -C $CENTINA rev-parse HEAD)
git -C $CENTINA diff --quiet && git -C $CENTINA diff --cached --quiet || { echo "REFUSE: $CENTINA has uncommitted changes"; exit 1; }
TAG=$(git -C $CENTINA describe --tags --exact-match 2>/dev/null || echo "")
LABEL="$BRANCH ${COMMIT:0:7}${TAG:+ ($TAG)}"
OUT=$H/centina_exact.js
TMP=$(mktemp -t centina_exact)
$ESBUILD $H/exact_entry.mjs --bundle --format=iife --global-name=RendreExact --platform=neutral --target=es2020 \
  --alias:centina=$CENTINA --define:__CENTINA__="{\"commit\":\"$COMMIT\",\"label\":\"$LABEL\"}" \
  --legal-comments=none --log-level=warning --outfile=$TMP
{
  echo "/* centina_exact.js — Rendre's exact .3dm cutter (centina/exact_entry.mjs), built by centina/build.sh."
  echo "   Centina (MIT, https://github.com/philrenato/centina) $LABEL, commit $COMMIT:"
  echo "   io3dm.mjs, kernel/exchange.mjs, brepmesh.mjs, exactbounds.mjs, cdt2d.mjs, detmath.mjs and what they import."
  echo "   Do not edit: rebuild from a Centina checkout. */"
  cat $TMP
} > $OUT
rm -f $TMP
echo "wrote $OUT ($(wc -c < $OUT | tr -d ' ') bytes) from centina $LABEL"
if [[ -n "${WEB:-}" ]]; then
  mkdir -p $WEB/vendor/centina
  cp $OUT $WEB/vendor/centina/centina_exact.js
  echo "copied to $WEB/vendor/centina/centina_exact.js"
fi
