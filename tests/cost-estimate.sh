#!/usr/bin/env bash
set -euo pipefail

# Tests bin/log/cost_estimate.sh with a made-up log: how map starts are counted,
# when they are unknown, how domains are grouped into companies, what is left
# out, and the prices, which are worked out by hand below.
#
# Needs no docker and no network. Usage: tests/cost-estimate.sh
# Run by CI (.github/workflows/ci.yml).

cd "$(dirname "$0")/.."

TMP=$(mktemp -d)
cleanup() {
    rm -f "$TMP/log.tsv.gz" "$TMP/companies.tsv" "$TMP/bad.tsv" "$TMP/out" "$TMP/err"
    rmdir "$TMP" 2>/dev/null || true
}
trap cleanup EXIT

failed=0
fail() {
    echo "  FAIL: $*"
    failed=1
}
ok() { echo "  ok: $*"; }

# row COMPANY EXPECTED: the row of COMPANY, with single spaces.
row() {
    local got
    got=$(awk -v c="$1" '$1 == c { $1 = $1; print }' "$TMP/out")
    if [ "$got" = "$2" ]; then ok "$1"; else fail "$1: expected '$2', got '$got'"; fi
}
says() {
    if grep -qF -- "$1" "$TMP/err"; then ok "says: $1"; else fail "does not say '$1': $(cat "$TMP/err")"; fi
}

# Lines of the log: "COUNT REFERER PATH".
awk '{ for (i = 0; i < $1; i++) printf "%s\t%s\t100\t200\t2026-12-01T00\t-\t-\n", $2, $3 }' <<'LOG' | gzip >"$TMP/log.tsv.gz"
600000 https://www.shop.example /tiles/osm/14/1/2
40000 https://www.shop.example /assets/sprites/base@2x.json
20000 http://www.shop.example /assets/sprites/base.json
60000 https://www.shop.example /assets/sprites/icons.json
59000 https://www.shop.example /assets/glyphs/noto_sans_regular/0-255.pbf
59000 https://www.shop.example /assets/glyphs/noto_sans_bold/0-255.pbf
500 https://www.shop.example /tiles/osm/tiles.json
700 https://www.shop.example /tiles/hillshade-vector/8/1/2
300000 https://app.tiles-only.example /tiles/osm-vector/14/1/2
1 https://app.tiles-only.example /assets/sprites/base.json
100000 https://tiles-only.example:8443 /tiles/osm-vector/14/1/2
760000 https://raster.example /tiles/satellite-raster/14/1/2
10000 https://raster.example /assets/styles/satellite/style.json
1000 https://small-company.example /tiles/osm/14/1/2
100 https://small-company.example /assets/sprites/base.json
1000 https://hobby.example /tiles/osm/14/1/2
150000 https://ignored.example /tiles/osm/14/1/2
150000 https://notignored.example /tiles/osm/14/1/2
1000 http://localhost:5173 /tiles/osm/14/1/2
1000 https://versatiles.org /tiles/osm/14/1/2
2000 - /tiles/osm/14/1/2
LOG

printf '%s\t%s\t%s\n' \
    "# a comment" "" "" \
    tiles-only.example TilesOnly commercial \
    small-company.example SmallCompany commercial \
    ignored.example Ignored ignore >"$TMP/companies.tsv"

echo "Prices"
bin/log/cost_estimate.sh --companies "$TMP/companies.tsv" "$TMP/log.tsv.gz" >"$TMP/out" 2>"$TMP/err" || fail "exit code $?"

# 60,000 starts: the busiest file, with 1x and 2x, http and https added up.
# Sessions: 10,000 x $5 = 50; 30 + 35,000 x $2.50 = 117.50.
# Requests: 400,000 x $0.25 = 100; 30 + 100,000 x $0.15 = 45.
row shop.example "shop.example ? 600000 0 60000 10 50 118 100 45 45 118"
# One sprite for 300,000 tiles says nothing about the starts.
# 200,000 x $0.25 = 50; within the 500,000 of the base price.
row TilesOnly "TilesOnly commercial 400000 0 ? ? ? ? 50 30 30 50"
# Raster has its own free amount: 10,000 x $0.25 = 2.50; 30 + 260,000 x $0.15.
row raster.example "raster.example ? 0 760000 10000 76 0 30 2 69 0 69"
# A company may not use the free plan.
row SmallCompany "SmallCompany commercial 1000 0 100 10 0 30 0 30 0 30"
# A domain matches whole labels only.
row notignored.example "notignored.example ? 150000 0 ? ? ? ? 0 30 0 30"

echo "What is left out"
row hobby.example ""
row Ignored ""
row localhost ""
row versatiles.org ""
says "1 sites that would pay nothing are hidden"
says "0.1% without a referer, 0.1% from local or our own sites, 7.3% ignored"
bin/log/cost_estimate.sh --all --companies "$TMP/companies.tsv" "$TMP/log.tsv.gz" >"$TMP/out" 2>"$TMP/err" || fail "exit code $?"
row hobby.example "hobby.example ? 1000 0 ? ? ? ? 0 0 0 0"

echo "Wrong input"
printf 'shop.example\tShop\tunknown-type\n' >"$TMP/bad.tsv"
if bin/log/cost_estimate.sh --companies "$TMP/bad.tsv" "$TMP/log.tsv.gz" >"$TMP/out" 2>"$TMP/err"; then
    fail "accepts a wrong type"
else
    says "line 1: expected domain"
fi
if bin/log/cost_estimate.sh --month all >"$TMP/out" 2>"$TMP/err"; then
    fail "accepts --month all"
else
    says "Invalid --month 'all'"
fi

if [ "$failed" -ne 0 ]; then
    echo "Failed."
    exit 1
fi
echo "All passed."
