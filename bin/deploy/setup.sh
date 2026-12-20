#!/usr/bin/env bash
set -euo pipefail

# Fresh server setup script for tiles.versatiles.org
# Run this after: installing Docker, cloning the repo, and configuring .env.
# No credentials are required — tile data is fetched from the public CDN.
#
# Usage: setup.sh [--fast]
#   --fast  Bring the server up immediately serving every dataset straight from
#           the CDN (no tile download — transient config). The server is live in
#           minutes and uses no tile disk. Run ./bin/update.sh afterwards to
#           download the data and switch to local-disk serving with no downtime.

cd "$(dirname "$0")/../.."
source bin/deploy/helpers.sh

# Argument parsing
FAST=false
for arg in "$@"; do
	case "$arg" in
		--fast|--fast-start) FAST=true ;;
		-h|--help) sed -n '8,12p' "$0"; exit 0 ;;
		*) echo "Unknown argument: $arg" >&2; echo "Usage: $0 [--fast]" >&2; exit 1 ;;
	esac
done

echo "============================================"
echo "tiles.versatiles.org — Fresh Server Setup"
echo "============================================"
echo ""

# --- Preflight Checks ---

echo "Running preflight checks..."

ERRORS=0
fail() { echo -e "  \033[0;31m✗ $*\033[0m"; ERRORS=$((ERRORS + 1)); }
pass() { echo -e "  \033[0;32m✓ $*\033[0m"; }

# Root is needed for what the setup does to the host: an /etc/fstab entry and
# the mount for the RAM disk, ownership of the tile directories, root's crontab.
if [ "$(id -u)" -eq 0 ]; then
	pass "Running as root"
else
	fail "Not running as root — run this script as root (or with sudo)"
fi

# Check Docker
if command -v docker &>/dev/null; then
	pass "Docker is installed"
else
	fail "Docker is not installed"
fi

# Check Docker Compose
if docker compose version &>/dev/null; then
	pass "Docker Compose is installed"
else
	fail "Docker Compose is not installed"
fi

# Other tools the scripts call on the host.
MISSING_TOOLS=""
for tool in curl gzip tar openssl python3 crontab; do
	command -v "$tool" &>/dev/null || MISSING_TOOLS="$MISSING_TOOLS $tool"
done
if [ -z "$MISSING_TOOLS" ]; then
	pass "Required tools are installed (curl, gzip, tar, openssl, python3, crontab)"
else
	fail "Missing tools:$MISSING_TOOLS — on Debian/Ubuntu: apt-get install curl gzip tar openssl python3 cron"
fi

# Check .env file and required variables
if [ -f .env ]; then
	pass ".env exists"
	source .env
else
	fail ".env is missing — create it with: cp template.env .env   then edit it"
fi

REQUIRED_VARS="DOMAIN_NAME RAM_DISK_GB EMAIL"
for var in $REQUIRED_VARS; do
	if [ -n "${!var:-}" ]; then
		pass "$var is set"
	else
		fail "$var is not set in .env"
	fi
done

if [ -n "${RAM_DISK_GB:-}" ] && ! [[ "$RAM_DISK_GB" =~ ^[1-9][0-9]*$ ]]; then
	fail "RAM_DISK_GB must be a positive whole number (is: \"$RAM_DISK_GB\")"
fi

# template.env ships a placeholder address; Let's Encrypt refuses to register
# an account with an example.org address, which would fail late, at step 5.
case "${EMAIL:-}" in
	*@example.org|*@example.com) fail "EMAIL is still a placeholder ($EMAIL) — set a real address in .env" ;;
esac

# Check ports 80 and 443
for port in 80 443; do
	if grep -q ":${port} " < <(ss -tlnp 2>/dev/null) || lsof -i ":${port}" &>/dev/null; then
		fail "Port ${port} is already in use"
	else
		pass "Port ${port} is available"
	fi
done

if [ "$ERRORS" -gt 0 ]; then
	echo ""
	echo -e "\033[0;31mPreflight failed with $ERRORS error(s). Fix the issues above and re-run.\033[0m"
	exit 1
fi

echo ""
echo "All preflight checks passed."
echo ""

# --- Deployment ---

echo "Starting deployment..."
echo ""

# 1. Build (ensure, fetch assets, pull/build images)
# build.sh exits 10 when it downloaded a new frontend/styles bundle. On a fresh
# server that always happens, and there is nothing running yet to restart or
# cache to clear, so treat 10 the same as success here. Any other non-zero exit
# is a real failure.
set +e
./bin/deploy/build.sh
BUILD_EXIT=$?
set -e
if [ $BUILD_EXIT -ne 0 ] && [ $BUILD_EXIT -ne 10 ]; then
	echo "ERROR: build.sh failed (exit $BUILD_EXIT)."
	exit 1
fi

# 2. Tile data
if [ "$FAST" = "true" ]; then
	# Fast start: write a transient versatiles.yaml that serves every dataset
	# straight from the CDN (prepare downloads nothing), so the server can come
	# up right away. Run ./bin/update.sh later to populate local disk.
	echo "Fast start: writing transient config (serving from the CDN, no download)..."
	set +e
	docker compose run --rm download-updater --mode=prepare
	PREP_EXIT=$?
	set -e
	# prepare exits 0 (needs update — always true on a fresh server) or 2
	# (already current); anything else is a real error.
	if [ $PREP_EXIT -ne 0 ] && [ $PREP_EXIT -ne 2 ]; then
		echo "ERROR: download-updater (prepare) failed (exit $PREP_EXIT)."
		exit 1
	fi
else
	# Full population: download/build all datasets to local disk before starting.
	echo "Running download pipeline (full local population)..."
	docker compose run --rm download-updater
fi

# 3. Create dummy SSL certificates
echo "Creating dummy SSL certificates..."
./bin/cert/create_dummy.sh "$DOMAIN_NAME"

# 4. Start services
echo "Starting services..."
docker compose up --detach
wait_for_healthy nginx

# 5. Create valid Let's Encrypt certificates
echo "Creating Let's Encrypt certificates..."
./bin/cert/create_valid.sh "$DOMAIN_NAME"

# 6. Publish the deployed versions as /version.json
./bin/deploy/write_version.sh

# 7. Verify deployment
echo ""
echo "Running verification..."
./bin/verify.sh

echo ""
echo "Setup complete!"
if [ "$FAST" = "true" ]; then
	echo ""
	echo "Fast start: all tiles are currently served from the CDN — no local data yet."
	echo "Run ./bin/update.sh to download the data and switch to local disk (no downtime)."
fi
