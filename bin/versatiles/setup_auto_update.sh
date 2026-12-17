#!/usr/bin/env bash
set -euo pipefail

# Sets up a daily cron job (5am) that rolls out a rebuilt tile server image, see
# bin/versatiles/update.sh. 5:00 comes after the nginx update (4:30), which takes
# the same lock, and before the host check (7:30).
# Can be run independently or is called by bin/deploy/ensure.sh.

# Navigate to the project's root directory relative to this script
cd "$(dirname "$0")/../.."

PROJECT_DIR="$(pwd)"
CRON_CMD="0 5 * * * cd '${PROJECT_DIR}' && ./bin/cron/run.sh versatiles-update 86400 ./bin/versatiles/update.sh >> /var/log/versatiles-update.log 2>&1"

if grep -qxF "$CRON_CMD" < <(crontab -l 2>/dev/null); then
    echo "Tile server update cron job already configured"
else
    # Replace any existing entry (e.g. one pointing to an old project path)
    (crontab -l 2>/dev/null | grep -v "bin/versatiles/update.sh" || true; echo "$CRON_CMD") | crontab -
    echo "Tile server update cron job set (daily at 5am) for ${PROJECT_DIR}"
fi
