#!/bin/sh
# Offline gates: no network. Exit 1 on any failure.
#   1. leak gate: private names and hosts
#   2. formatter
#   3. the ExUnit suite (live tests are tagged :integration and excluded)
# Regenerating vectors (needs node + network for npm install) is manual:
#   cd scripts/vectors && npm install && node gen_vectors.mjs > ../../test/vectors/genlayer_js_2.2.0.json
set -e
cd "$(dirname "$0")/.."

# Leak gate. The deny-list is assembled from fragments so that no denied word appears
# literally anywhere in this repository (this file included). Extra basic-regex patterns,
# one per line, can come from $LEAK_PATTERNS_FILE or the git-ignored
# checks/leak-patterns.local.
deny="mic""ro[-_ ]\?mar""kets"
deny="$deny\|\bM""M_\|y""gr\.ai\|t\.me/\|genlayer-con""sensus"
deny="$deny\|deck""ard\|graf""ana\|\bpor""tal\b"
extra=${LEAK_PATTERNS_FILE:-checks/leak-patterns.local}
set -- -e "$deny"
[ -f "$extra" ] && set -- "$@" -f "$extra"
if grep -rIni --exclude-dir=_build --exclude-dir=deps --exclude-dir=.git --exclude-dir=node_modules --exclude=leak-patterns.local "$@" . ; then
  echo "FAIL leak gate: private names or hosts found above"
  exit 1
fi
echo "ok   leak gate"

mix format --check-formatted
echo "ok   format"

mix test
