#!/usr/bin/env bash
set -euo pipefail

# Sets up a daily cron job (7:30am) that runs bin/host/check.sh, which checks
# that the server runs current images, packages and a current kernel, and
# reports to the private dashboard (bin/cron/run.sh). 7:30 comes after the
# nightly rollouts (4:30 and 5:00) and Debian's unattended upgrades (6:00 to
# 7:00).
# Safe to run again: it replaces an existing entry instead of adding a second.
# Can be run independently or is called by bin/deploy/ensure.sh.

cd "$(dirname "$0")/../.."
PROJECT_DIR="$(pwd)"
CRON_CMD="30 7 * * * cd '${PROJECT_DIR}' && ./bin/cron/run.sh host-check 86400 ./bin/host/check.sh >> /var/log/host-check.log 2>&1"

if grep -qxF "$CRON_CMD" < <(crontab -l 2>/dev/null); then
    echo "Host check cron job already configured."
else
    (crontab -l 2>/dev/null | grep -v "bin/host/check.sh" || true; echo "$CRON_CMD") | crontab -
    echo "Host check cron job set (daily at 7:30am)."
fi
