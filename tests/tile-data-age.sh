#!/usr/bin/env bash
set -euo pipefail

# Tests datasets_newer_than_tile_server in bin/deploy/helpers.sh with a stand-in
# for docker and made-up tile files: data older and newer than the container,
# two containers, and the cases in which it cannot tell.
#
# Needs no docker and no network. Usage: tests/tile-data-age.sh
# Run by CI (.github/workflows/ci.yml).

cd "$(dirname "$0")/.."
source bin/deploy/helpers.sh

TMP=$(mktemp -d)
cleanup() {
    rm -f "$TMP/osm-vector.versatiles.md5" "$TMP/bathymetry-vector.versatiles.md5"
    rmdir "$TMP"
}
trap cleanup EXIT

# Stand-in for docker, called by the helper.
# shellcheck disable=SC2329
docker() {
    case "$1 $2" in
    "compose ps") printf '%s' "$CONTAINERS" ;;
    "inspect -f")
        case "$3:$4" in
        *StartedAt*:c1) echo "2026-12-22T12:00:00.123456789Z" ;;
        *StartedAt*:c2) echo "2026-12-22T16:00:00Z" ;;
        *Mounts*) echo "$TILES" ;;
        esac ;;
    *) return 2 ;;
    esac
}

failed=0
# expect <exit code> <output> <name>
expect() {
    local code=0 out
    out=$(datasets_newer_than_tile_server) || code=$?
    if [ "$code" = "$1" ] && [ "$out" = "$2" ]; then
        echo "  ok: $3"
    else
        echo "  FAIL: $3: exit code $code, output: $out"
        failed=1
    fi
}

# installed <dataset> <time in UTC, as for touch -t>
installed() { TZ=UTC touch -t "$2" "$TMP/$1.versatiles.md5"; }

echo "Checking datasets_newer_than_tile_server..."
CONTAINERS=c1 TILES=$TMP
expect 0 "" "no local data"

installed osm-vector 202612221100.00
installed bathymetry-vector 202612221200.00
expect 0 "" "data installed before the start, or in the same second"

installed bathymetry-vector 202612221200.01
expect 0 "bathymetry-vector" "one dataset installed after the start"

installed osm-vector 202612221500.00
expect 0 $'bathymetry-vector\nosm-vector' "two datasets installed after the start"

CONTAINERS=c2
expect 0 "" "a container started afterwards"

CONTAINERS=$'c2\nc1'
expect 0 $'bathymetry-vector\nosm-vector' "an old container next to a new one"

CONTAINERS=""
expect 1 "" "no container: cannot tell"

CONTAINERS=c1 TILES=""
expect 1 "" "no tile folder mounted: cannot tell"

if [ "$failed" -ne 0 ]; then
    exit 1
fi
echo "datasets_newer_than_tile_server passed."
