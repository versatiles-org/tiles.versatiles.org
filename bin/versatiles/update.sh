#!/usr/bin/env bash
set -euo pipefail

# Rolls out a rebuilt image of the tile server, and nothing else. Runs daily
# from cron (see setup_auto_update.sh). versatiles-docker rebuilds
# versatiles/versatiles whenever Alpine has updates for a package in it, so a
# fix there is live within a day instead of waiting for the next
# ./bin/update.sh.
#
# Unlike update.sh this touches nothing but the tile server container: no git
# pull, no tile data, no cache clear. And since it runs unattended, it only acts
# when it is safe to:
#   - It does nothing if no newer image arrived under the same tag, or if
#     compose.yaml describes the tile server differently from the running
#     container (that change belongs to ./bin/update.sh).
#   - It only rolls out a rebuild of the versatiles version that runs. The tag
#     `latest` also brings new releases, even major ones: those wait for
#     ./bin/update.sh, and bin/host/check.sh reminds of them after 2 days.
#   - The container is replaced without a gap (replace_tile_server). If the new
#     one doesn't become healthy, it is removed and the old one keeps serving.
#
# Exits 0 when the tile server is up to date, was updated or waits for a new
# release, 1 when something needs a look — see /var/log/versatiles-update.log.

cd "$(dirname "$0")/../.."
source bin/deploy/helpers.sh

log() { echo "$(date -u +%FT%TZ) $*"; }

acquire_deploy_lock

if ! service_is_running versatiles; then
    log "Error: the tile server is not running. Not starting it unattended — run ./bin/update.sh."
    exit 1
fi

cid=$(docker compose ps -q versatiles | head -n 1)

# The same hash compose stored when it created the container.
want_hash=$(docker compose config --hash versatiles | awk '{print $2}')
have_hash=$(docker inspect -f '{{ index .Config.Labels "com.docker.compose.config-hash" }}' "$cid")
if [ "$want_hash" != "$have_hash" ]; then
    log "Error: compose.yaml describes the tile server differently from the running container. Run ./bin/update.sh."
    exit 1
fi

image_ref=$(docker inspect -f '{{.Config.Image}}' "$cid")
old_image=$(docker inspect -f '{{.Image}}' "$cid")

docker compose pull --quiet versatiles
new_image=$(docker image inspect -f '{{.Id}}' "$image_ref")

# The version of versatiles in an image, e.g. 5.17.1.
version_of() { docker run --rm --network none "$1" --version | awk 'NR == 1 { print $2 }'; }
version=$(version_of "$old_image")
if [ -n "${REPORT_DETAILS:-}" ]; then echo "versatiles=$version" >>"$REPORT_DETAILS"; fi

if [ "$new_image" = "$old_image" ]; then
    log "The tile server is up to date ($image_ref, versatiles $version)."
    exit 0
fi
log "A new $image_ref arrived: ${old_image:7:12} → ${new_image:7:12}."

# Point the tag back at the image the tile server runs, so that nothing (this
# script, or restart.sh) picks up an image that was not rolled out. The next
# pull fetches the new one again.
restore_old_tag() { docker tag "$old_image" "$image_ref"; }

new_version=$(version_of "$new_image") || new_version=""
if [ -z "$new_version" ]; then
    restore_old_tag
    log "Error: the new image can't tell its version. The tile server keeps running versatiles $version."
    exit 1
fi
if [ "$new_version" != "$version" ]; then
    restore_old_tag
    if [ -n "${REPORT_DETAILS:-}" ]; then echo "versatiles_newest=$new_version" >>"$REPORT_DETAILS"; fi
    log "versatiles $new_version is a new release and waits for ./bin/update.sh; the tile server keeps running $version."
    exit 0
fi

if ! replace_tile_server; then
    restore_old_tag
    log "Error: the new tile server did not become healthy. The previous one keeps serving."
    exit 1
fi

./bin/deploy/write_version.sh
log "The tile server now runs the new image. Verifying..."
./bin/verify.sh

# The replaced image. Without this, every rebuild would leave one behind. It
# stays if something still uses it.
docker image rm "$old_image" >/dev/null 2>&1 || true
log "The tile server runs the rebuilt image of versatiles $version."
