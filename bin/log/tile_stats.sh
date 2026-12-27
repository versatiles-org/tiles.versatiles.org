#!/usr/bin/env bash
set -euo pipefail

# Counts the served osm, satellite and elevation tiles from the nginx referer
# logs, and writes volumes/static/tile-stats.json, which nginx serves as
# /tile-stats.json. The front page of versatiles.org shows these numbers:
#
#   {
#     "until": "2026-12-27T00:00:00Z",     everything below ends here
#     "months": { "2026-03": { "osm": 1, "satellite": 2, "elevation": 3 }, … },
#     "last30Days": { "osm": …, … },       the 30 full days before `until`
#     "tilesPerSecond": { "osm": [24 numbers], … }
#   }                                      average of the last 7 full days, for
#                                          each hour of the day (UTC)
#
# Only full days (UTC) are published, as today's numbers are still growing. The
# file holds only totals: no websites and nothing about clients.
#
# A tile that a client revalidates (304) counts too. A tileset counts by its
# name up to the first hyphen: osm and osm-vector are the same.
#
# HOW IT STAYS CHEAP: the logs are large, so nothing is read twice. The cache
# (volumes/tile-stats/counts.tsv) keeps the counts per hour, and the position up
# to which each log was read. This works because nginx compresses each block of
# lines on its own: the end of the file is always a place to continue from.
#
# When rotate.sh moves the live log to its archive, the archive is recognised by
# its beginning (a checksum of the first bytes), and reading continues in there.
# A log that doesn't match its cached position any more is counted again.
#
# Deleting the cache is safe: the next run counts all logs again, which takes
# about 5 minutes.
#
# Usage: tile_stats.sh
#   Run by cron every day after rotate.sh (bin/log/setup_tile_stats.sh).
#
# For tests/tile-stats.sh, the environment can set LOG_DIR, CACHE_DIR, OUT_FILE
# and TODAY (YYYY-MM-DD).

cd "$(dirname "$0")/../.."

LOG_DIR="${LOG_DIR:-volumes/nginx-log}"
CACHE_DIR="${CACHE_DIR:-volumes/tile-stats}"
OUT_FILE="${OUT_FILE:-volumes/static/tile-stats.json}"
TODAY="${TODAY:-$(date -u +%Y-%m-%d)}"

case "${1-}" in
	"") ;;
	-h|--help) sed -n '4,38p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
	*) echo "Unknown argument: $1" >&2; exit 1 ;;
esac

# The tile server goes first: lowest priority for CPU and disk.
renice -n 19 $$ >/dev/null 2>&1 || true
if command -v ionice >/dev/null 2>&1; then ionice -c 3 -p $$ || true; fi

mkdir -p "$CACHE_DIR" "$(dirname "$OUT_FILE")"

# One run at a time. The lock ends with the process.
if command -v flock >/dev/null 2>&1; then
	exec 9>"$CACHE_DIR/lock"
	if ! flock -n 9; then
		echo "Another run is still counting." >&2
		exit 1
	fi
fi

# While rotate.sh is archiving the log, its lines are in neither place.
for _ in {1..60}; do
	[ -e "$LOG_DIR/referer_stats.tsv.gz.rotating" ] || break
	sleep 10
done
if [ -e "$LOG_DIR/referer_stats.tsv.gz.rotating" ]; then
	echo "The log rotation did not finish: $LOG_DIR/referer_stats.tsv.gz.rotating is still there." >&2
	exit 1
fi

# The cache is one file, so counts and positions always belong together:
#   position <TAB> log <TAB> bytes read <TAB> checksum of the beginning
#   count    <TAB> log <TAB> hour <TAB> tileset <TAB> tiles
# `log` is the month of an archive, or "live". `hour` is YYYY-MM-DDTHH, or only
# YYYY-MM for lines from before nginx logged the hour (October 2026).
CACHE="$CACHE_DIR/counts.tsv"
NEW=$(mktemp "$CACHE_DIR/.counts.XXXXXX")
NEXT=$(mktemp "$CACHE_DIR/.next.XXXXXX")
TMP_OUT=""
cleanup() { rm -f "$NEW" "$NEXT" ${TMP_OUT:+"$TMP_OUT"}; }
trap cleanup EXIT
if [ -f "$CACHE" ]; then cat "$CACHE" >"$NEW"; fi

file_of() {
	if [ "$1" = live ]; then
		printf '%s/referer_stats.tsv.gz' "$LOG_DIR"
	else
		printf '%s/referer_stats.%s.tsv.gz' "$LOG_DIR" "$1"
	fi
}

size_of() { echo $(($(wc -c <"$1"))); }

# checksum FILE BYTES: of the first 4096 bytes, or fewer if fewer were read.
checksum() {
	local n=$2
	[ "$n" -le 4096 ] || n=4096
	head -c "$n" "$1" | cksum | tr ' ' '-'
}

# position LOG: "bytes checksum" from the cache, or nothing.
position() { awk -F'\t' -v log_="$1" '$1 == "position" && $2 == log_ { print $3, $4 }' "$NEW"; }

# matches FILE BYTES CHECKSUM: whether FILE still begins with what was read.
matches() { [ -f "$1" ] && [ "$(size_of "$1")" -ge "$2" ] && [ "$(checksum "$1" "$2")" = "$3" ]; }

# rewrite AWK-PROGRAM [-v …]: changes the working copy of the cache.
rewrite() {
	local program=$1
	shift
	awk -F'\t' -v OFS='\t' "$@" "$program" "$NEW" >"$NEXT"
	cat "$NEXT" >"$NEW"
}
# shellcheck disable=SC2016
forget() { rewrite '$2 != log_' -v log_="$1"; }

# All archives by month, oldest first.
archives=()
for f in "$LOG_DIR"/referer_stats.[0-9][0-9][0-9][0-9]-[0-9][0-9].tsv.gz; do
	[ -f "$f" ] || continue
	f=${f##*/referer_stats.}
	archives+=("${f%.tsv.gz}")
done

# --- Has the live log been rotated? Then its counts now belong to an archive. ---
read -r bytes sum <<<"$(position live)" || true
if [ -n "${bytes:-}" ] && ! matches "$(file_of live)" "$bytes" "$sum"; then
	archive=""
	for month in ${archives[@]+"${archives[@]}"}; do
		if [ -z "$(position "$month")" ] && matches "$(file_of "$month")" "$bytes" "$sum"; then
			archive=$month
			break
		fi
	done
	if [ -n "$archive" ]; then
		echo "The log was rotated: continuing in the archive of $archive."
		# shellcheck disable=SC2016
		rewrite '$2 == "live" { $2 = month } { print }' -v month="$archive"
	else
		echo "Warning: the live log is a different one, and no archive continues it. Counting it again." >&2
		forget live
	fi
fi

# --- Count what is new in each log ---
for log in ${archives[@]+"${archives[@]}"} live; do
	file=$(file_of "$log")
	[ -f "$file" ] || continue

	bytes=0
	sum=""
	read -r bytes sum <<<"$(position "$log")" || true
	bytes=${bytes:-0}
	if [ "$bytes" -gt 0 ] && ! matches "$file" "$bytes" "$sum"; then
		echo "Warning: $file has changed. Counting it again." >&2
		forget "$log"
		bytes=0
	fi

	size=$(size_of "$file")
	[ "$size" -gt "$bytes" ] || continue

	# The end of the live log may be a block that nginx is still writing. Then
	# gzip fails, and a moment later the block is complete.
	for attempt in 1 2 3; do
		set +e
		tail -c "+$((bytes + 1))" "$file" 2>/dev/null | head -c "$((size - bytes))" | gzip -cd 2>/dev/null |
			LC_ALL=C awk -F'\t' -v log_="$log" '
				substr($2, 1, 7) != "/tiles/" || $2 ~ /\.json$/ { next }
				{
					split($2, path, /[\/-]/)
					tileset = path[3]
					if (tileset != "osm" && tileset != "satellite" && tileset != "elevation") next
					hour = $5
					if (hour !~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]$/) {
						if (log_ == "live") next
						hour = log_
					}
					n[hour "\t" tileset]++
				}
				END { for (k in n) printf "count\t%s\t%s\t%.0f\n", log_, k, n[k] }
			' >"$NEXT"
		status=("${PIPESTATUS[@]}")
		set -e
		if [ "${status[3]}" -ne 0 ]; then
			echo "Counting $file failed." >&2
			exit 1
		fi
		[ "${status[2]}" -ne 0 ] || break
		[ "$attempt" -lt 3 ] || break
		sleep 2
		size=$(size_of "$file")
	done
	if [ "${status[2]}" -ne 0 ]; then
		echo "Warning: a part of $file can't be decompressed and is not counted." >&2
	fi

	cat "$NEXT" >>"$NEW"
	# shellcheck disable=SC2016
	rewrite '!($1 == "position" && $2 == log_)' -v log_="$log"
	printf 'position\t%s\t%s\t%s\n' "$log" "$size" "$(checksum "$file" "$size")" >>"$NEW"
	echo "Read $((size - bytes)) new bytes of $file."
done

# Add up the counts of the same hour, and replace the cache in one step.
awk -F'\t' '
	$1 == "count" { n[$2 "\t" $3 "\t" $4] += $5; next }
	{ print }
	END { for (k in n) printf "count\t%s\t%.0f\n", k, n[k] }
' "$NEW" | LC_ALL=C sort >"$NEXT"
mv "$NEXT" "$CACHE"

# --- Publish ---
# days_before N: the date N days before TODAY, with GNU date or BSD date.
days_before() {
	date -u -d "$TODAY $1 days ago" +%Y-%m-%d 2>/dev/null || date -u -j -v-"$1"d -f %Y-%m-%d "$TODAY" +%Y-%m-%d
}

TMP_OUT=$(mktemp "$(dirname "$OUT_FILE")/.tile-stats.json.XXXXXX")
LC_ALL=C awk -F'\t' -v today="$TODAY" -v from30="$(days_before 30)" -v from7="$(days_before 7)" '
	BEGIN { types = split("osm satellite elevation", type, " ") }
	# "2026-12-27T00" is not less than "2026-12-27", so today is left out.
	$1 != "count" || $3 >= today { next }
	{
		month = substr($3, 1, 7)
		if (!(month in seen)) { seen[month] = 1; months++ }
		sum[month, $4] += $5
		if (length($3) < 13) next
		if ($3 >= from30) last30[$4] += $5
		if ($3 >= from7) hourly[$4, substr($3, 12, 2) + 0] += $5
	}
	function counts(month,    i, out) {
		for (i = 1; i <= types; i++)
			out = out sprintf("%s\"%s\": %.0f", (i > 1 ? ", " : ""), type[i], (month == "" ? last30[type[i]] : sum[month, type[i]]))
		return "{ " out " }"
	}
	END {
		if (!months) { print "No tiles found in the logs." > "/dev/stderr"; exit 1 }
		# awk has no sort: take the smallest month that is left.
		printf "{\n  \"until\": \"%sT00:00:00Z\",\n  \"months\": {\n", today
		for (i = 1; i <= months; i++) {
			first = ""
			for (m in seen) if (first == "" || m < first) first = m
			delete seen[first]
			printf "    \"%s\": %s%s\n", first, counts(first), (i < months ? "," : "")
		}
		printf "  },\n  \"last30Days\": %s,\n  \"tilesPerSecond\": {\n", counts("")
		for (i = 1; i <= types; i++) {
			printf "    \"%s\": [", type[i]
			for (h = 0; h < 24; h++) printf "%s%.3f", (h ? ", " : ""), hourly[type[i], h] / 7 / 3600
			printf "]%s\n", (i < types ? "," : "")
		}
		printf "  }\n}\n"
	}
' "$CACHE" >"$TMP_OUT"
chmod 644 "$TMP_OUT"
mv "$TMP_OUT" "$OUT_FILE"
TMP_OUT=""
echo "Wrote $OUT_FILE with the tiles until $TODAY, 00:00 UTC."
