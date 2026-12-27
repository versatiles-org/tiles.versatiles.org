#!/usr/bin/env bash
set -euo pipefail

# Sets up the cron job for bin/log/tile_stats.sh: every night at 00:30, after
# the log rotation at 00:10, count yesterday's tiles for /tile-stats.json.
# Can be run again at any time; bin/deploy/ensure.sh does so on every update.

cd "$(dirname "$0")/../.."

PROJECT_DIR="$(pwd)"
LOG_FILE="/var/log/tile-stats.log"
CRON_NIGHTLY="30 0 * * * cd '${PROJECT_DIR}' && ./bin/cron/run.sh tile-stats 86400 ./bin/log/tile_stats.sh >> ${LOG_FILE} 2>&1"

CURRENT=$(crontab -l 2>/dev/null || true)

if grep -qxF "$CRON_NIGHTLY" <<<"$CURRENT" \
    && [ "$(echo "$CURRENT" | grep -c "bin/log/tile_stats.sh")" = "1" ]; then
    echo "Tile statistics cron job already configured"
else
    # Replace every existing entry (an older schedule, or one pointing at a
    # previous location of this repository) with the current one.
    {
        if [ -n "$CURRENT" ]; then
            echo "$CURRENT" | grep -v "bin/log/tile_stats.sh" || true
        fi
        echo "$CRON_NIGHTLY"
    } | crontab -
    echo "Tile statistics cron job set (nightly at 00:30) for ${PROJECT_DIR}"
fi
