#!/usr/bin/env bash
set -euo pipefail

# Estimates what the websites using this server would pay per month at Mapbox
# and MapTiler, from the nginx referer logs.
#
# Both vendors sell map tiles in two ways, so there are two prices for each:
#   sessions   one per map start. Needs the vendor's own JavaScript library.
#   requests   one per tile. For other libraries, such as MapLibre.
#
# MAP STARTS are not logged, but a map loads its sprite, style and first glyph
# file once when it starts. Browsers have to revalidate these files every time
# (`no-cache`, since 24 November 2026), so each start shows up in the log. A map
# can load several of each kind, so the count of the one file a site requested
# most is used, not the sum. Before that date browsers kept these files, and
# returning visitors are missing: the starts of older months are too low.
#
# A site that hosts its own style, sprites and fonts only loads tiles from here.
# Its starts are unknown ("?") and only the requests have a price. The same goes
# for a site with more than MAX_TILES_PER_START tiles per start: there, only a
# small part of the maps loads these files from here.
#
# The estimate is on the low side:
#   - Only osm tiles (vector) and satellite and elevation tiles (raster) have a
#     price. Hillshade, bathymetry and land cover are left out.
#   - A raster tile counts as one request. MapTiler charges 4 for some.
#   - Requests without a referer (native apps, some websites) belong to nobody.
# The vendors' tiles have other zoom levels and cache times, so their number of
# requests would differ. Mapbox has no public price above 5M sessions and 20M
# requests: the price of the last tier is used there.
#
# Usage: cost_estimate.sh [--month YYYY-MM|current] [--companies FILE] [--all] [FILE.tsv.gz ...]
#   --month YYYY-MM    a rotated month (default: the last complete month)
#   --month current    the live log. An incomplete month: its prices are too low
#   --companies FILE   which domains belong to whom (default: volumes/companies.tsv)
#   --all              also list sites that would pay nothing
#   FILE...            explicit files, together ONE month (overrides --month)
#
# The companies file is optional. It stays out of git, as this repository is
# public. Tab-separated, one domain per line, which includes its subdomains:
#   domain <TAB> name <TAB> type
# Type is one of:
#   commercial       may not use MapTiler's free plan, so pays at least $30
#   non-commercial   may use it
#   ignore           is not listed
# An unlisted site is its own row, has the type "?", and may use the free plan.
#
# Output: an aligned table, prices in USD per month, the highest first.
#   tiles, raster         priced vector and raster tile requests
#   starts, per_start     map starts, and tiles (of both kinds) per start
#   mapbox_s, maptiler_s  price by sessions
#   mapbox_r, maptiler_r  price by requests
#   low, high             the lowest and highest of these prices

cd "$(dirname "$0")/../.."
source bin/log/helpers.sh

LOG_DIR="volumes/nginx-log"
COMPANIES="volumes/companies.tsv"
# In May 2026, 9 of 10 sites had fewer than 100 tiles per start.
MAX_TILES_PER_START=200

usage() { sed -n '/^# Usage:/,/^#   FILE/p' "$0" | sed 's/^# \{0,1\}//'; }

# The month before the current one (UTC), without GNU or BSD date options.
last_month() {
	local year month
	year=$(date -u +%Y)
	month=$(date -u +%m)
	month=$((10#$month - 1))
	if [ "$month" -eq 0 ]; then
		month=12
		year=$((year - 1))
	fi
	printf '%d-%02d' "$year" "$month"
}

# --- Arguments ---
MONTH=""
SHOW_ALL=0
companies_given=0
files=()
while [ "$#" -gt 0 ]; do
	case "$1" in
		--month) MONTH="${2-}"; [ -n "$MONTH" ] || { echo "--month needs a value" >&2; exit 1; }; shift 2 ;;
		--month=*) MONTH="${1#--month=}"; shift ;;
		--companies) COMPANIES="${2-}"; companies_given=1; [ -n "$COMPANIES" ] || { echo "--companies needs a value" >&2; exit 1; }; shift 2 ;;
		--companies=*) COMPANIES="${1#--companies=}"; companies_given=1; shift ;;
		--all) SHOW_ALL=1; shift ;;
		-h|--help) usage; exit 0 ;;
		-*) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
		*) files+=("$1"); shift ;;
	esac
done

if [ "${#files[@]}" -eq 0 ]; then
	[ -n "$MONTH" ] || MONTH="$(last_month)"
	case "$MONTH" in
		current) files=("$LOG_DIR/referer_stats.tsv.gz") ;;
		[0-9][0-9][0-9][0-9]-[0-9][0-9]) files=("$LOG_DIR/referer_stats.$MONTH.tsv.gz") ;;
		*) echo "Invalid --month '$MONTH' (use: current or YYYY-MM)." >&2; exit 1 ;;
	esac
fi
for f in "${files[@]}"; do
	if [ ! -r "$f" ]; then
		echo "Cannot read $f." >&2
		exit 1
	fi
done

if [ ! -r "$COMPANIES" ]; then
	if [ "$companies_given" -eq 1 ]; then
		echo "Cannot read $COMPANIES." >&2
		exit 1
	fi
	COMPANIES=/dev/null
fi

# Align output with column(1) when available, otherwise emit raw TSV.
format() {
	if command -v column >/dev/null 2>&1; then
		column -t -s "$(printf '\t')"
	else
		cat
	fi
}

# Step 1: count per referer. This sees every line of the log, so it only does
# cheap string comparisons. Output: kind, referer, (file,) count.
count() {
	LC_ALL=C awk -F'\t' '
		substr($2, 1, 7) == "/tiles/" {
			if (substr($2, length($2) - 4) == ".json") next
			source = substr($2, 8, 3)
			if (source == "osm") vector[$1]++
			else if (source == "sat" || source == "ele") raster[$1]++
			next
		}
		substr($2, 1, 8) != "/assets/" { next }
		{ file = "" }
		substr($2, 9, 7) == "sprites" && $2 ~ /\.json$/ && $2 !~ /\/index\.json$/ {
			# A screen loads either x.json or x@2x.json.
			file = $2
			sub(/@[0-9]+x\.json$/, ".json", file)
		}
		substr($2, 9, 6) == "styles" && $2 ~ /\.json$/ && $2 !~ /\/index\.json$/ { file = $2 }
		substr($2, 9, 6) == "glyphs" && $2 ~ /\/0-255\.pbf$/ { file = $2 }
		file != "" { start[$1 "\t" file]++ }
		END {
			for (r in vector) printf "vector\t%s\t%.0f\n", r, vector[r]
			for (r in raster) printf "raster\t%s\t%.0f\n", r, raster[r]
			for (k in start) printf "start\t%s\t%.0f\n", k, start[k]
		}
	'
}

# Step 2: referers to hosts, hosts to companies, and the prices.
price() {
	LC_ALL=C awk -F'\t' -v max_ratio="$MAX_TILES_PER_START" -v show_all="$SHOW_ALL" '
		# ---- Prices in USD, checked on 20 December 2026 ----
		# Each tier is "up to this number : price per 1,000".
		# https://www.mapbox.com/pricing
		# https://www.maptiler.com/cloud/pricing/
		BEGIN {
			MAPBOX_SESSIONS = "50000:0 100000:5 200000:4 1000000:3 inf:2.5"
			MAPBOX_VECTOR   = "200000:0 2000000:0.25 4000000:0.2 inf:0.15"
			MAPBOX_RASTER   = "750000:0 2000000:0.25 4000000:0.2 inf:0.15"
			# MapTiler Flex: a base price that includes a first amount.
			MAPTILER_BASE     = 30
			MAPTILER_SESSIONS = "25000:0 inf:2.5"
			MAPTILER_REQUESTS = "500000:0 inf:0.15"
			# MapTiler Free
			FREE_SESSIONS = 5000
			FREE_REQUESTS = 100000
		}

		function tiers(amount, spec,    n, i, list, tier, from, to, sum) {
			n = split(spec, list, " ")
			from = 0
			sum = 0
			for (i = 1; i <= n && amount > from; i++) {
				split(list[i], tier, ":")
				to = (tier[1] == "inf" || amount < tier[1] + 0) ? amount : tier[1] + 0
				sum += (to - from) * tier[2] / 1000
				from = to
			}
			return sum
		}

		function maptiler(amount, spec, free, type) {
			if (type != "commercial" && amount <= free) return 0
			return MAPTILER_BASE + tiers(amount, spec)
		}

		function host_of(referer,    h) {
			h = referer
			sub(/^[a-zA-Z][a-zA-Z0-9+.-]*:\/\//, "", h)
			sub(/[\/:?#].*$/, "", h)
			h = tolower(h)
			sub(/\.$/, "", h)
			return h
		}

		# The entry of the companies file for this host: the host itself or the
		# closest parent domain. Empty if there is none.
		function entry_of(host,    h) {
			h = host
			while (h != "") {
				if (h in name) return h
				if (index(h, ".") == 0) return ""
				h = substr(h, index(h, ".") + 1)
			}
			return ""
		}

		# Development machines, addresses, and our own websites.
		function is_private(host) {
			return host !~ /\./ || host ~ /^[0-9.]+$/ || host ~ /\.(localhost|local|test|internal|home|lan)$/ \
				|| host == "versatiles.org" || host ~ /\.versatiles\.org$/
		}

		# ---- The companies file ----
		FILENAME != "-" {
			sub(/\r$/, "")
			if ($0 ~ /^[ \t]*(#|$)/) next
			if (NF < 3 || $1 == "" || $2 == "" || $3 !~ /^(commercial|non-commercial|ignore)$/) {
				printf "%s, line %d: expected domain <TAB> name <TAB> commercial|non-commercial|ignore\n", FILENAME, FNR > "/dev/stderr"
				bad = 1
				exit 1
			}
			name[tolower($1)] = $2
			type[tolower($1)] = $3
			next
		}

		# ---- The counts of step 1 ----
		{ host = host_of($2); hosts[host] = 1 }
		$1 == "vector" { vector[host] += $3 }
		$1 == "raster" { raster[host] += $3 }
		# http:// and https:// of the same host are added up first.
		$1 == "start"  { start[host "\t" $3] += $4 }

		END {
			if (bad) exit 1
			for (k in start) {
				split(k, part, "\t")
				if (start[k] > starts[part[1]]) starts[part[1]] = start[k]
			}

			for (h in hosts) {
				n = vector[h] + raster[h]
				all += n
				if (h == "" || h == "-") { none += n; continue }
				if (is_private(h)) { private += n; continue }

				e = entry_of(h)
				if (e == "") {
					c = h
					sub(/^www\./, "", c)
					t = "?"
				} else {
					c = name[e]
					t = type[e]
				}
				if (t == "ignore") { ignored += n; continue }

				# One commercial domain makes the company commercial.
				if (!(c in group) || t == "commercial") group[c] = t
				v[c] += vector[h]
				r[c] += raster[h]
				if (starts[h] > 0 && n <= max_ratio * starts[h]) {
					s[c] += starts[h]
					known[c] += n
				}
			}

			for (c in group) {
				n = v[c] + r[c]
				if (n == 0) continue
				t = group[c]

				mapbox_r = tiers(v[c], MAPBOX_VECTOR) + tiers(r[c], MAPBOX_RASTER)
				maptiler_r = maptiler(n, MAPTILER_REQUESTS, FREE_REQUESTS, t)
				low = mapbox_r < maptiler_r ? mapbox_r : maptiler_r
				high = mapbox_r > maptiler_r ? mapbox_r : maptiler_r

				# Starts count only if they cover nearly all of the tiles.
				if (s[c] > 0 && known[c] >= 0.9 * n) {
					mapbox_s = tiers(s[c], MAPBOX_SESSIONS)
					maptiler_s = maptiler(s[c], MAPTILER_SESSIONS, FREE_SESSIONS, t)
					if (mapbox_s < low) low = mapbox_s
					if (maptiler_s < low) low = maptiler_s
					if (mapbox_s > high) high = mapbox_s
					if (maptiler_s > high) high = maptiler_s
					sessions = sprintf("%.0f\t%.0f\t%.0f\t%.0f", s[c], n / s[c], mapbox_s, maptiler_s)
				} else {
					sessions = "?\t?\t?\t?"
				}

				if (high < 0.5 && !show_all) { hidden++; continue }
				printf "%s\t%s\t%.0f\t%.0f\t%s\t%.0f\t%.0f\t%.0f\t%.0f\n", \
					c, t, v[c], r[c], sessions, mapbox_r, maptiler_r, low, high
			}

			if (all > 0) {
				printf "Not in the table, of %.0f priced tile requests: %.1f%% without a referer, %.1f%% from local or our own sites, %.1f%% ignored.\n", \
					all, 100 * none / all, 100 * private / all, 100 * ignored / all > "/dev/stderr"
			}
			if (hidden) printf "%d sites that would pay nothing are hidden (--all shows them).\n", hidden > "/dev/stderr"
		}
	' "$COMPANIES" -
}

if [[ "$MONTH" == current ]]; then
	echo "Note: the live log is an incomplete month, so the prices are too low." >&2
elif [[ -n "$MONTH" && "$MONTH" < "2026-12" ]]; then
	echo "Note: before December 2026 map starts are undercounted, and so are the session prices." >&2
fi

# A mistake in the companies file should show now, not after reading the logs.
price </dev/null

progress_init "${files[@]}"
counts="$(for f in "${files[@]}"; do read_log "$f"; done | count)"
progress_done
rows="$(printf '%s\n' "$counts" | price | sort -t"$(printf '\t')" -k12,12nr -k3,3nr)"

{
	printf 'company\ttype\ttiles\traster\tstarts\tper_start\tmapbox_s\tmaptiler_s\tmapbox_r\tmaptiler_r\tlow\thigh\n'
	if [ -n "$rows" ]; then printf '%s\n' "$rows"; fi
} | format
