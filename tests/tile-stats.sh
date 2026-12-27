#!/usr/bin/env bash
set -euo pipefail

# Tests bin/log/tile_stats.sh with made-up logs: what is counted, that today is
# left out, that a second run only reads what is new, the log rotation, and
# logs that changed.
#
# Needs no docker and no network. Usage: tests/tile-stats.sh
# Run by CI (.github/workflows/ci.yml).

cd "$(dirname "$0")/.."

TMP=$(mktemp -d)
export LOG_DIR="$TMP/log" CACHE_DIR="$TMP/cache" OUT_FILE="$TMP/out/tile-stats.json"
mkdir "$LOG_DIR"
LIVE="$LOG_DIR/referer_stats.tsv.gz"
cleanup() {
    : "${TMP:?}" # never clean up outside the temporary folder
    rm -f "$LIVE" "$LOG_DIR/referer_stats.2026-03.tsv.gz" "$LOG_DIR/referer_stats.2026-12.tsv.gz" \
        "$CACHE_DIR/counts.tsv" "$CACHE_DIR/lock" "$TMP/empty/counts.tsv" "$TMP/empty/lock" \
        "$OUT_FILE" "$TMP/none.json" "$TMP/same.json" "$TMP/stdout" "$TMP/stderr"
    rmdir "$LOG_DIR" "$CACHE_DIR" "$TMP/out" "$TMP/empty" "$TMP" 2>/dev/null || true
}
trap cleanup EXIT

failed=0
ok() { echo "  ok: $*"; }
fail() {
    echo "  FAIL: $*"
    failed=1
}

# add FILE COUNT PATH [HOUR]: appends lines as their own gzip block, like nginx.
add() {
    awk -v n="$2" -v path="$3" -v hour="${4-}" 'BEGIN {
        for (i = 0; i < n; i++) printf "https://a.example\t%s\t100\t200%s\n", path, (hour == "" ? "" : "\t" hour "\t-\t-")
    }' | gzip >>"$1"
}
# run DAY: runs the script as if today was DAY.
run() {
    if ! TODAY=$1 ./bin/log/tile_stats.sh >"$TMP/stdout" 2>"$TMP/stderr"; then
        fail "the script failed: $(cat "$TMP/stderr")"
    fi
}
# is JQ-FILTER EXPECTED
is() {
    local got
    got=$(jq -c "$1" "$OUT_FILE")
    if [ "$got" = "$2" ]; then ok "$1 = $2"; else fail "$1: expected $2, got $got"; fi
}
prints() { if grep -qF -- "$1" "$TMP/stdout" "$TMP/stderr"; then ok "says: $1"; else fail "does not say: $1"; fi; }
quiet() { if [ -s "$TMP/stderr" ]; then fail "unexpected: $(cat "$TMP/stderr")"; else ok "no warnings"; fi; }

echo "Counting"
# An archive from before nginx logged the hour.
add "$LOG_DIR/referer_stats.2026-03.tsv.gz" 5 /tiles/osm/1/0/0
add "$LOG_DIR/referer_stats.2026-03.tsv.gz" 2 /tiles/satellite/1/0/0
# Old and new names; what doesn't count.
add "$LIVE" 1 /tiles/osm-vector/1/0/0 2026-11-25T23
add "$LIVE" 10 /tiles/osm/1/0/0 2026-11-26T00
add "$LIVE" 7 /tiles/elevation-raster/1/0/0 2026-12-18T23
add "$LIVE" 25200 /tiles/osm-vector/1/0/0 2026-12-19T05
add "$LIVE" 50400 /tiles/satellite-raster/1/0/0 2026-12-25T23
add "$LIVE" 100 /tiles/osm/meta.json 2026-12-25T10
add "$LIVE" 100 /tiles/index.json 2026-12-25T10
add "$LIVE" 100 /tiles/hillshade-vector/1/0/0 2026-12-25T10
add "$LIVE" 100 /assets/sprites/base.json 2026-12-25T10
add "$LIVE" 3 /tiles/osm/1/0/0 2026-12-26T00
run 2026-12-26
quiet
is .until '"2026-12-26T00:00:00Z"'
is '.months | keys' '["2026-03","2026-11","2026-12"]'
is '.months["2026-03"]' '{"osm":5,"satellite":2,"elevation":0}'
is '.months["2026-11"]' '{"osm":11,"satellite":0,"elevation":0}'
is '.months["2026-12"]' '{"osm":25200,"satellite":50400,"elevation":7}'
# 30 days: from 26 November on. 7 days: from 19 December on.
is .last30Days '{"osm":25210,"satellite":50400,"elevation":7}'
is '.tilesPerSecond | map_values(length)' '{"osm":24,"satellite":24,"elevation":24}'
is '[.tilesPerSecond.osm[5], .tilesPerSecond.satellite[23], .tilesPerSecond.osm[6]] | map(. * 1)' '[1,2,0]'

echo "The next day, with only the new lines"
before=$(wc -c <"$LIVE")
add "$LIVE" 4 /tiles/osm/1/0/0 2026-12-26T12
run 2026-12-27
quiet
prints "Read $(($(wc -c <"$LIVE") - before)) new bytes of $LIVE."
if grep -q 2026-03 "$TMP/stdout"; then fail "read the archive again"; else ok "did not read the archive again"; fi
is '.months["2026-12"].osm' 25207
is .last30Days.osm 25207

echo "The same day again"
cp "$OUT_FILE" "$TMP/same.json"
run 2026-12-27
if cmp -s "$OUT_FILE" "$TMP/same.json"; then ok "same result"; else fail "a different result"; fi
if grep -q "^Read" "$TMP/stdout"; then fail "read something again"; else ok "read nothing"; fi

echo "The log rotation"
# Written after the last run, before and after midnight; then into the new log.
add "$LIVE" 6 /tiles/osm/1/0/0 2026-12-31T23
add "$LIVE" 8 /tiles/osm/1/0/0 2027-01-01T00
mv "$LIVE" "$LOG_DIR/referer_stats.2026-12.tsv.gz"
add "$LIVE" 9 /tiles/osm/1/0/0 2027-01-01T00
run 2027-01-02
quiet
prints "continuing in the archive of 2026-12"
is '.months["2026-12"].osm' 25213
is '.months["2027-01"].osm' 17
is '.months["2026-03"].osm' 5

echo "A deleted cache gives the same result"
cp "$OUT_FILE" "$TMP/same.json"
rm "$CACHE_DIR/counts.tsv"
run 2027-01-02
if cmp -s "$OUT_FILE" "$TMP/same.json"; then ok "same result"; else fail "a different result"; fi

echo "A log that was replaced"
rm "$LOG_DIR/referer_stats.2026-03.tsv.gz"
add "$LOG_DIR/referer_stats.2026-03.tsv.gz" 50 /tiles/osm/2/0/0
run 2027-01-02
prints "has changed. Counting it again."
is '.months["2026-03"]' '{"osm":50,"satellite":0,"elevation":0}'
is '.months["2026-12"].osm' 25213

echo "An archive that was deleted keeps its counts"
rm "$LOG_DIR/referer_stats.2026-03.tsv.gz"
run 2027-01-02
is '.months["2026-03"].osm' 50

echo "No logs at all"
if LOG_DIR="$TMP" CACHE_DIR="$TMP/empty" OUT_FILE="$TMP/none.json" ./bin/log/tile_stats.sh >/dev/null 2>&1; then
    fail "succeeded without logs"
else
    ok "fails"
fi
if [ -e "$TMP/none.json" ]; then fail "wrote a file"; else ok "writes no file"; fi

if [ "$failed" -eq 0 ]; then echo "tile stats OK"; else exit 1; fi
