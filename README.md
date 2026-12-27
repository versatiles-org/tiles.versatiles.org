[![CI status](https://img.shields.io/github/actions/workflow/status/versatiles-org/tiles.versatiles.org/ci.yml)](https://github.com/versatiles-org/tiles.versatiles.org/actions/workflows/ci.yml)
[![License](https://img.shields.io/badge/license-MIT-green)](LICENSE)

# tiles.versatiles.org

Production setup for serving VersaTiles map tiles with nginx reverse proxy, SSL via Let's Encrypt, and RAM disk caching.

This repository serves **tiles.versatiles.org** (tile serving). The file downloads at **download.versatiles.org** are served separately from Cloudflare R2 and are maintained in the [download.versatiles.org](https://github.com/versatiles-org/download.versatiles.org) repository — they are no longer part of this setup.

## Features

- **Tile Serving**: Fast tile delivery via VersaTiles server with nginx caching
- **Caching**: RAM disk cache for fast tile serving
- **SSL**: Automatic Let's Encrypt certificates
- **Security**: Rate limiting, anonymized logging, no-new-privileges containers
- **Health checks**: Container health monitoring for all services

## Architecture

- **versatiles**: Tile server serving `.versatiles` files from local disk
- **download-updater**: One-shot pipeline that produces the local `.versatiles` files in `volumes/tiles/` from the CDN (cdn.versatiles.cloud) and generates `versatiles.yaml` for the tile server. Each dataset is defined declaratively in [`download/sources.json`](download/sources.json) — most are mirrored as-is (aria2c), some are derived with [VPL](https://docs.versatiles.org) via `versatiles convert`
- **nginx**: Reverse proxy in front of the tile server (TLS termination, caching, rate limiting)
- **certbot**: SSL certificate management

The inputs are hosted on a Cloudflare bucket behind **cdn.versatiles.cloud** (each is a stable `<slug>/<slug>.versatiles` key with a `.md5` sidecar). The `download-updater` keeps a local copy so the tile server reads from fast local disk; while a dataset is updating, the tile server temporarily reads it from the CDN so there is no downtime. No credentials are involved — the CDN is public.

**Derived dataset** (configured in [`download/sources.json`](download/sources.json), see [`download/README.md`](download/README.md)):

- `/tiles/satellite-raster/` — too large to mirror in full (about 1.7 TB), so only zoom levels 0–16 are kept locally (several hundred GB) and levels 17 and up are served straight from the CDN, stacked via a VPL pipeline.

`/tiles/osm-vector/` and `/tiles/landcover-vector/` are plain mirrors of separate datasets. The land cover is not merged into OSM: a style draws it as a source of its own under OSM ([Using it with OSM](https://github.com/versatiles-org/landcover-vectors#using-it-with-osm)).

Each tileset name ends with its format (`<content>-<format>`). The old names (`/tiles/osm/`, `/tiles/satellite/`, `/tiles/landcover-vectors/`, …) still work as aliases: they serve the same tiles, and their `tiles.json` points to the new name.

## Volume Directories

All persistent data is stored under `./volumes/` and bind-mounted into Docker containers. Created by `bin/deploy/setup.sh`.

| Directory                      | Purpose                               | Mode  | Owner       | Writer           | Reader(s)         |
|--------------------------------|---------------------------------------|-------|-------------|------------------|-------------------|
| `volumes/tiles/`               | Downloaded `.versatiles` tile files   | rw/ro | `1001:1001` | download-updater | versatiles        |
| `volumes/versatiles_conf/`     | Generated `versatiles.yaml` (+ `.vpl`) | rw/ro | `1001:1001` | download-updater | versatiles        |
| `volumes/frontend/`            | Frontend and styles bundles (two tar files) | ro | root       | Host scripts     | versatiles        |
| `volumes/cache/`               | Nginx tile cache (RAM disk / tmpfs)   | rw    | root        | nginx (UID 101)  | nginx             |
| `volumes/certbot-cert/`        | Let's Encrypt certificates            | rw    | root        | certbot          | —                 |
| `volumes/certbot-www/`         | ACME challenge files                  | rw/ro | root        | certbot          | nginx             |
| `volumes/nginx-cert/`          | SSL certs copied for nginx            | ro    | root        | Host scripts     | nginx             |
| `volumes/nginx-log/`           | Nginx access/error logs               | rw    | root        | nginx (UID 101)  | Host scripts      |
| `volumes/static/`              | `version.json` and `tile-stats.json`, served by nginx under these names | ro | root   | Host scripts     | nginx             |
| `volumes/tile-stats/`          | Cached counts for `tile-stats.json`   | —     | root        | Host scripts     | Host scripts      |

**Mode** shows container mount modes. `rw/ro` means the writer mounts read-write, readers mount read-only.

`volumes/tiles/` can be relocated to another filesystem via the `TILES_DIR` setting — see [Relocating tile storage](#relocating-tile-storage).

### Permissions

- **download-updater volumes** (`tiles/`, `versatiles_conf/`): Must be owned by UID 1001 (`appuser` inside the container). The setup script runs `chown 1001:1001` on these after creation.
- **Tile server**: Runs as UID 1001 too and mounts everything read-only. It must be able to read `tiles/`, `versatiles_conf/` and the two tar files in `frontend/`.
- **nginx writable volumes** (`cache/`, `nginx-log/`): nginx master starts as root and manages file ownership internally. `cache/` is a tmpfs mount recreated on each boot.
- **certbot volumes** (`certbot-cert/`, `certbot-www/`): Certbot runs as root — default ownership works.
- **Host-written volumes** (`frontend/`, `nginx-cert/`): Written by host scripts (running as root), mounted read-only in containers. The files in `frontend/` must be readable by everyone (`chmod a+r`), as the tile server doesn't run as root.

### Troubleshooting

If download-updater fails with `EACCES` errors, fix ownership:
```bash
chown 1001:1001 volumes/tiles volumes/versatiles_conf
```

Run `./bin/verify.sh` to check all volume directories exist and have correct ownership.

## Server Installation

All commands below, and the scripts in `bin/`, are run as **root**: they write an `/etc/fstab` entry and mount the RAM disk, set the ownership of the tile directories, and install cron jobs in root's crontab.

### 1. Install Dependencies (Debian/Ubuntu)

```bash
apt-get update && apt-get -y upgrade
apt-get -y install git wget ca-certificates curl gzip tar openssl python3 cron
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian $(. /etc/os-release && echo "$VERSION_CODENAME") stable" | tee /etc/apt/sources.list.d/docker.list > /dev/null
apt-get update && apt-get -y install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
shutdown -r now
```

### 2. Clone Repository

```bash
git clone https://github.com/versatiles-org/tiles.versatiles.org.git
cd tiles.versatiles.org
```

### 3. Configure Environment

```bash
cp template.env .env
nano .env
```

### 4. Deploy

```bash
./bin/deploy/setup.sh
```

This first runs preflight checks — root, Docker, the required tools, a complete `.env` with a real e-mail address, free ports 80 and 443 — and stops with a list of what to fix if any of them fails. Then it sets up everything: volumes, RAM disk, frontend, styles, Docker images, SSL certificates, and all services. It downloads the full tile data to local disk before starting, which can take a long time.

#### Fast start

To get the server live in minutes without waiting for the (large) tile download:

```bash
./bin/deploy/setup.sh --fast
```

This sets up everything as above but writes a **transient config** that serves every dataset straight from the CDN (no tile download, no tile disk used). The server is immediately available — just slower per tile. When ready, run `./bin/update.sh` to download the data and switch to local-disk serving **with no downtime**.

## Configuration

Edit `.env` to configure:

| Variable            | Description                                     | Example                         |
|---------------------|-------------------------------------------------|---------------------------------|
| `DOMAIN_NAME`  | Tiles domain                                      | tiles.versatiles.org         |
| `RAM_DISK_GB`  | RAM disk size for caching                         | 4                            |
| `EMAIL`        | Email for Let's Encrypt                           | mail@versatiles.org          |
| `CDN_BASE_URL` | Where the tile data comes from (optional, defaults to `https://cdn.versatiles.cloud`, the storage bucket itself) | https://cdn.versatiles.cloud |
| `TILES_DIR`    | Tile data directory — relocate to another filesystem if needed (optional, defaults to `./volumes/tiles`) | /mnt/bigdisk/tiles |

No credentials are required — the tile data is fetched from the public CDN.

### Changing the cache size

The nginx cache lives on a RAM disk mounted at `volumes/cache`; nginx uses up to 90% of it. To change its size, set `RAM_DISK_GB` in `.env` and run `./bin/update.sh`. That resizes the mounted RAM disk in place (the cached files stay), updates its entry in `/etc/fstab`, and recreates the nginx container so it picks up the new limit. When making it smaller, the RAM disk must not hold more data than the new size — if the resize is refused, empty the cache with `./bin/ramdisk/clear.sh` and run the update again.

### Relocating tile storage

`volumes/tiles/` holds the `.versatiles` files and is by far the largest volume (hundreds of GB). To put it on another filesystem, set `TILES_DIR` in `.env` to an absolute path **before** running `bin/deploy/setup.sh` (or run `bin/deploy/ensure.sh` after changing it — it creates the directory and sets ownership to `1001:1001`). The container-internal paths are unchanged, so nothing else needs adjusting. To migrate an existing install: stop the stack, move the files to the new location, set `TILES_DIR`, then `./bin/deploy/ensure.sh` and restart.

## Operations

### Update

One command updates everything — repository code, frontend, styles, Docker images and tile data — whether the repository changed, new `.versatiles` files were published to the CDN, or both:

```bash
./bin/update.sh
```

The script runs a safe two-phase update that keeps the tile server available throughout. Here are all the steps in order:

**1. `git pull`** — pull the latest code. If that brought new commits, the script starts itself again, so the new version of all scripts runs from here on. A lock makes sure only one of `update.sh`, `restart.sh` and `serve-mode.sh` runs at a time; a second one stops with a message.

**2. `bin/deploy/build.sh`**
- `bin/deploy/ensure.sh` — create volume directories, fix ownership, init RAM disk, configure cron jobs
- `bin/frontend/update.sh` — fetch latest frontend assets
- `bin/styles/update.sh` — fetch latest map styles
- `docker compose --profile donotstart pull` — pull the latest images for all services, including certbot (a plain `pull` skips profiled services)
- `docker compose build --pull download-updater` — rebuild the download-updater image on fresh base images

**3. download-updater `--mode=prepare`** (Phase 1) — compares each dataset against the CDN and writes a *transitional* `versatiles.yaml`. A stale dataset keeps serving its **old local file** while it's rebuilt, as long as that file exists and the build is atomic (mirror: download to temp → rename); only datasets with no local file, or a delete-old-first build (e.g. satellite), point at the CDN during the update. Downloads nothing. **Exits 0** if anything needs updating, or **exits 2** if all tile data is already current (see "Without new tile data" below). Mode, comparison, and exit-code details: [`download/README.md`](download/README.md).

**4. Reload tile server — CDN fallback config.** VersaTiles reloads `versatiles.yaml` on SIGHUP, in place. Stale datasets keep serving their old local data where possible; only those without a local file or with a delete-old-first build are served from the CDN (slower, but available) — those local files can now be safely replaced.

**5. download-updater `--mode=finalize`** (Phase 2) — deletes datasets no longer listed and (re)builds new/changed ones: most are downloaded, derived datasets (e.g. satellite) are built with `versatiles convert`. Then writes the final `versatiles.yaml`. How builds and the generated config work: [`download/README.md`](download/README.md).

**6. Replace the tile server container — local files.** A SIGHUP is not enough here: versatiles only reopens a tile source whose entry in `versatiles.yaml` changed, and a dataset that was downloaded again keeps its path. Datasets are now served from local disk at full speed (satellite still reads its high zoom levels from the CDN).

**7. Reload nginx** — re-render the config templates, test the result with `nginx -t` and reload gracefully. This applies nginx config changes from step 1, both `nginx/nginx.conf` and the templates; an invalid config stops the update before it is loaded. If the nginx container itself is out of date — a new nginx image was pulled, or its definition in `compose.yaml` changed — it is recreated instead. That is the one step that cannot be done without a gap: only one container can hold ports 80/443, so new connections are refused until the replacement listens — about 3 seconds.

**8. `bin/ramdisk/clear.sh`** — flush the nginx RAM disk cache so stale tiles are not served.

**9. `bin/deploy/write_version.sh`** — write `volumes/static/version.json` with the versions now deployed (see [Which versions are running](#which-versions-are-running)).

**10. `bin/verify.sh`** — smoke-test the live endpoints to confirm the deployment succeeded.

**Without new tile data** (prepare exited 2), steps 4 and 5 are skipped. nginx is reloaded or recreated as in step 7, and the tile server container is replaced if it needs to be — see below — followed by the cache clear (8), the version file (9) and the verification (10).

**When the tile server container is replaced instead of reloaded.** A SIGHUP only re-reads `versatiles.yaml`. The container is replaced when

- new tile data was installed (step 6), also by an earlier update that stopped before it replaced the container,
- a new frontend or styles bundle was downloaded in step 2 (versatiles reads those tars only at startup), or
- the container is out of date: a new image was pulled, or its definition in `compose.yaml` changed (version pin, mounts, logging, …).

Replacing is done without a gap: a new container is started next to the running one, nginx starts using it as soon as it answers, and the old container is stopped only once the new one is healthy. If the new one never becomes healthy, it is removed and the old one keeps serving. In tests at about 100 requests per second, a replacement cost between zero and a handful of failed requests.

The tile server is always serving valid data: between steps 4 and 6 stale datasets come from the CDN or from their old local file; afterwards each dataset comes from local disk (satellite additionally reads its high zoom levels from the CDN).

### Ensure Infrastructure Only

To re-apply infrastructure prerequisites without a full update (e.g., after changing volume config or cron jobs):

```bash
./bin/deploy/ensure.sh
```

This is idempotent and safe to run repeatedly. It ensures:
- All volume directories exist with correct ownership
- RAM disk is mounted
- Cron jobs (cert renewal, log rotation, tile statistics, nginx and tile server updates, host check) are configured

Both `bin/deploy/setup.sh` and `bin/update.sh` call this automatically.

### Switching serving mode (transient ↔ local)

Manually flip where the tile server reads its data, without downloading, building, or deleting anything. This only rewrites `versatiles.yaml` and reloads the tile server (SIGHUP, no downtime), so it is fast and reversible:

```bash
./bin/serve-mode.sh transient   # serve every dataset from the CDN
./bin/serve-mode.sh local       # serve datasets present on local disk from disk
```

- **`transient`** — serve all datasets straight from the CDN. Local tile files are left untouched, just not used. Useful to free the tile server from local data before moving/repairing the `volumes/tiles` volume, or to keep serving while local data is incomplete.
- **`local`** — serve each dataset whose local file exists from disk; any missing dataset falls back to the CDN. This is presence-based (it serves whatever is on disk), not a freshness check.

To actually **download or refresh** local data (and switch back to local serving as part of it), use `./bin/update.sh` — that's the full two-phase, no-downtime path. `serve-mode.sh` is only for flipping the active source.

### Restarting with minimal downtime

Restart what is already deployed — no pull, no build, no change to tile data or `versatiles.yaml`:

```bash
./bin/restart.sh                # replace the tile server container, clear the cache
./bin/restart.sh --with-nginx   # additionally recreate the nginx container
./bin/restart.sh --keep-cache   # leave cached responses in place
```

The default path keeps :80/:443 bound the whole time, so no client gets a refused connection. It replaces the tile server container the gap-free way described under [Update](#update): the new container starts next to the old one, and the old one is stopped once the new one is healthy. nginx follows the tile server through Docker's DNS, so it needs no reload. The cache is cleared afterwards.

Use it when the tile server must re-read something it only reads at startup. `./bin/update.sh` does this on its own when it is needed; `restart.sh` is for doing it by hand.

`--with-nginx` is the one option with real downtime: only one container can hold the published ports, so :80/:443 are unbound until the replacement listens (about 3 seconds). It is only needed for a new nginx base image or changed `ports:`/`volumes:`/`environment:`/`logging:` — config, template and certificate changes are all applied by a graceful reload. `./bin/update.sh` recreates the nginx container on its own when it is out of date, so this option is for doing it by hand.

A change to `networks:` is the exception that neither option applies: compose keeps the old network and only prints a warning. Recreating the network stops every container on it, so at a quiet time run `docker compose up --detach --force-recreate` on the whole project, then `./bin/verify.sh`. Both containers stop, and the site is down until the tile server is healthy again and nginx has started. Without `--force-recreate`, compose restarts the old containers on the new network but drops their service names: the tile server reports healthy, yet nginx cannot find `versatiles` and every uncached request returns 502. `./bin/update.sh` runs a plain `docker compose up` when it recreates nginx, so apply a network change by hand before that run does it unattended.

Because two tile server containers can exist for a moment, the tile server has no fixed container name. Address it by service: `docker compose exec versatiles versatiles --version`, `docker compose logs versatiles`.

### Upgrading versatiles

The tile server follows the moving tag `versatiles/versatiles:latest` in `compose.yaml`. That one line also sets the version of the `versatiles` binary inside the `download-updater` image, so the server and the pipeline always run the same release. `bin/update.sh` pulls images on every run and replaces the tile server container without a gap whenever a new image arrived, so every run upgrades to the newest release — including major ones. (The [nightly rollout](#tile-server-updates) never changes the version.) Check the "Upgrading" notes of new major releases and, if something breaks, pin the tag in `compose.yaml` to the last known-good version (`versatiles/versatiles:vX.Y.Z`) and run `./bin/update.sh` to roll back.

### Which versions are running

`https://<domain>/version.json` tells which tile server, frontend and styles release a server runs, and when it was last updated:

```json
{
  "versatiles": "5.1.0",
  "frontend": "v3.16.1",
  "styles": "v6.2.0",
  "updated": "2026-10-19T08:00:00Z"
}
```

The file is written by `bin/deploy/write_version.sh` at the end of `update.sh`, `setup.sh` and `restart.sh` and served by nginx straight from `volumes/static/` — not through the tile server or the proxy cache, and with `Cache-Control: no-cache`, so it is never stale. `"versatiles"` is `null` when no tile server container was running at the time.

### Patched images

nginx and certbot don't run as the official images, but as patched ones: each official image with Alpine's package updates on top (`apk upgrade`), published as `ghcr.io/versatiles-org/server-<name>` under the official image's tag, for amd64 and arm64. A fix in an Alpine package, such as OpenSSL or BusyBox, then reaches this server without waiting until the official image is rebuilt. nginx itself and certbot with its Python libraries aren't Alpine packages and stay as in the official image.

status.versatiles.org builds them, daily at 02:00 UTC when Alpine has updates. This server pulls nginx daily (see [nginx updates](#nginx-updates)) and certbot before each renewal (`bin/cert/renew.sh`). The packages are public, so no token is needed. When the images move to a new tag, Dependabot proposes it here.

### Security scan

`.github/workflows/scan-images.yml` scans the images this server runs for known vulnerabilities every day at 05:00 UTC: nginx, certbot and the `download-updater` image it builds. The tile server image is scanned in versatiles-docker. The list comes from `compose.yaml`, so a version bump there needs no change to the workflow. A run fails, and GitHub sends a failure email, when an image has a CRITICAL or HIGH vulnerability with a fix available; the findings are under Security → Code scanning. The scan checks the images in the registry, not the server (the [host check](#host-check) does that): new nginx and tile server images are rolled out daily (see [nginx updates](#nginx-updates) and [Tile server updates](#tile-server-updates)), certbot is pulled before each renewal, and the `download-updater` is rebuilt by `./bin/update.sh`. Trivy can't check nginx itself in the official nginx image, only the other packages in it (the workflow explains why).

### Certificate Renewal

Certificates are renewed automatically via weekly cron job. Manual renewal:
```bash
./bin/cert/renew.sh
```

### nginx updates

nginx faces the internet directly, and fixes for it reach the official image the day nginx releases them. So a daily cron job (4:30am, set up by `bin/deploy/ensure.sh`) rolls out a new nginx image without waiting for the next `./bin/update.sh`:

```bash
./bin/nginx/update.sh   # what the cron job runs; safe to run by hand
```

It pulls the nginx image and does nothing else unless a newer one arrived under the same tag. Then it checks that the nginx config loads in the new image (`tests/nginx-config.sh`), recreates the nginx container — about 3 seconds of refused connections — and runs `./bin/verify.sh`. If the config does not load, nginx keeps running the previous image; if the new container does not become healthy, nginx is recreated from the previous image. It never pulls code, touches tile data or clears the cache, and it skips the run when `compose.yaml` describes nginx differently from the running container: that change belongs to `./bin/update.sh`. Its output goes to `/var/log/nginx-update.log`; it exits 1 whenever something needs a look.

The rollout only picks up new images under the tag `compose.yaml` names (`server-nginx:1.31-…`, see [Patched images](#patched-images)). Once nginx.org stops releasing fixes for 1.31, that tag gets no new images, and the rollout alone would say "up to date" every day. So after each run, `bin/nginx/check_version.sh` compares the running nginx with nginx's releases (GitHub's list for nginx/nginx) and exits 1 when a newer release of the same line has been out for more than 2 days, or when the line is no longer one of the two nginx.org maintains (mainline and stable). Then move the tag in `compose.yaml` to a maintained line and run `./bin/update.sh`. If the release list can't be read, that is only a warning. The running and the newest version go into the job's report for the private dashboard (see [Cron job reports](#cron-job-reports)).

```bash
./bin/nginx/check_version.sh 1.31.10   # check a version by hand
```

### Tile server updates

versatiles-docker rebuilds the tile server image whenever Alpine has updates for a package in it. A daily cron job (5am, set up by `bin/deploy/ensure.sh`) rolls such a rebuild out without waiting for the next `./bin/update.sh`:

```bash
./bin/versatiles/update.sh   # what the cron job runs; safe to run by hand
```

It pulls the image and does nothing else unless a newer one arrived under the same tag. It replaces the container without a gap, as described under [Update](#update), and runs `./bin/verify.sh`. If the new container does not become healthy, it is removed and the old one keeps serving. It never pulls code, touches tile data or clears the cache, and it skips the run when `compose.yaml` describes the tile server differently from the running container.

It only rolls out the versatiles version that already runs. A new release waits for `./bin/update.sh`, because it may need a look at its upgrade notes; the job's report then says so, and the [host check](#host-check) fails after 2 days as a reminder. The output goes to `/var/log/versatiles-update.log`; it exits 1 whenever something needs a look.

### Host check

A daily cron job (7:30am, set up by `bin/deploy/ensure.sh`) runs `bin/host/check.sh`, which checks that the server really runs what is published and installed. It changes nothing but apt's package lists, and fails when one of these is overdue:

| What | Fails after |
|---|---|
| a running container whose image isn't the one published under its tag | 2 days |
| a pending Debian security update (unattended upgrades should install it) | 2 days |
| a reboot for a newer installed kernel (not in an LXC container) | 2 days |
| SSH still using a library that an update has replaced | 2 days |
| something it couldn't check, such as a registry that doesn't answer | 2 days |
| any other service still using a replaced library | 7 days |
| Docker or containerd still using a replaced library | 14 days |
| a newer Docker or containerd, which are updated by hand | 14 days |
| less than 6 months until the end of Debian's long-term support | at once |

Until then it passes, and its last line says what is waiting; `volumes/host-check/first-seen` notes since when. Its output goes to `/var/log/host-check.log`.

```bash
./bin/host/check.sh   # run it by hand, as root
```

What to do about a finding:

- **An older image:** nginx and the tile server are rolled out every night, so look at that job's report first. For the tile server it usually means that a new versatiles release is out, which waits for `./bin/update.sh`.
- **A replaced library:** a process keeps the old file until it is restarted, so `systemctl restart <service>`, for example for `ssh`. For `dbus`, `systemd-logind` and the like, reboot instead. `init.scope` is systemd itself: `systemctl daemon-reexec`.
- **Docker or containerd:** restarting or updating them (`apt-get install docker-ce docker-ce-cli containerd.io`) interrupts all containers, so do it at a quiet time. An update also loads the new libraries.

### Cron job reports

The cron jobs (certificate renewal, log rotation, tile statistics, nginx and tile server updates, host check) run through `bin/cron/run.sh`, which reports each run to the private dashboard on status.versatiles.org: the exit code, the last line of output, and when the next run is due, so a job that stops running shows too. The job's output still goes to its log file, and a report that fails never fails the job. These reports stay private, because some of them concern security.

To turn them on, copy `REPORT_TOKEN_TILES` from status.versatiles.org's `.env` into this server's `.env` as `REPORT_TOKEN`. `./bin/verify.sh` warns while it is missing. To check it by hand:

```bash
./bin/cron/run.sh nginx-update 86400 ./bin/nginx/update.sh   # runs the job and reports it, as cron does
```

### Logs

There are two kinds of logs.

**Container output** — what the tile server and nginx print (startup messages, tile server errors). Docker keeps at most 3 × 10 MB per container:

```bash
docker compose logs -f              # All services
docker compose logs -f versatiles   # Tile server only
```

**nginx log files** in `volumes/nginx-log/`. `bin/log/rotate.sh` runs every night and moves the access and error logs into one archive per day (`<name>.<YYYY-MM-DD>.…`), which is deleted after 28 days. The referer statistics go into one archive per month (`referer_stats.<YYYY-MM>.tsv.gz`) on the 1st and are kept.

| File                   | Contains                                                                                   |
|------------------------|--------------------------------------------------------------------------------------------|
| `access.tsv.gz`        | Requests that went wrong (4xx/5xx, redirects) — for finding problems. Not logged: 2xx, 304, client aborts, and 404 for tiles outside a dataset's coverage. |
| `referer_stats.tsv.gz` | Requests that were served (2xx and 304) — for the usage statistics below.                  |
| `error.log`            | nginx's own error log (upstream failures, rate limiting).                                  |

What is stored about a client:

- **Client address:** only anonymised — the last octet of an IPv4 address is zeroed, an IPv6 address is cut to its first two groups.
- **Referer:** only `scheme://host`, never the path or query string of the referring page.
- **Request:** the path without its query string; in `access.tsv.gz` also the user agent.
- **CDN:** in `referer_stats.tsv.gz`, the name of the CDN a request came through (`cloudflare` when the address is in Cloudflare's published ranges, `<cdn>-header` when only a header says so, which a client can fake) and the Cloudflare zone of a Worker. The address itself is not stored.
- **Exception:** nginx writes `error.log` in a fixed format that includes the full client address and request line. It is anonymised in the same way when it is rotated, which happens every night — so full addresses exist only in the live file, for a day at most.

The two access logs are compressed while they are written and reach the file with up to a minute's delay.

### Referer statistics

nginx records a per-request referer log (`volumes/nginx-log/referer_stats*.tsv.gz`). A tile that a client revalidates (`304 Not Modified`) counts as a tile request with 0 bytes. Summarise the log by referer domain — total transmitted data (MB) and number of tile requests — as an aligned table sorted by data descending:

```bash
./bin/log/referer_stats.sh                # current month (default)
./bin/log/referer_stats.sh --month all    # all months (live log + rotated files)
./bin/log/referer_stats.sh --month 2026-05  # a specific rotated month
```

The logs rotate monthly, so the timespan is selected by `--month` (`current`, `all`, or `YYYY-MM`). Explicit `*.tsv.gz` file arguments override `--month`.

For a per-month overview — tile requests, tile data, and total data per month — use:

```bash
./bin/log/monthly_traffic.sh
```

It prints one row per month (`month`, `tiles`, `tile_MB`, `total_MB`), oldest first. The month comes from each line's hour column (UTC); older lines without one use the file name, and those in the live log show as `current`. With no arguments it reads all `referer_stats*.tsv.gz`; pass specific files to scope it.

To estimate what the sites using the server would pay at Mapbox and MapTiler, use:

```bash
./bin/log/cost_estimate.sh                  # last complete month (default)
./bin/log/cost_estimate.sh --month 2026-12  # a specific rotated month
```

It lists each site with its tile requests, its map starts and the monthly prices in USD, both by sessions and by tile requests. Map starts are counted from the sprite, style and glyph files a map loads once when it starts; they are unknown (`?`) for sites that host these files themselves, and too low for months before December 2026. The comments in the script explain the method and its limits. The vendors' prices are constants in the script with the date they were checked: update them when they change.

To group domains by company, create `volumes/companies.tsv` (not in git), tab-separated, with one domain per line; it includes the subdomains. The type is `commercial` (may not use MapTiler's free plan), `non-commercial` or `ignore`:

```
example.com	Example Inc.	commercial
```

### Tile statistics

`https://<domain>/tile-stats.json` says how many tiles were served. The front page of versatiles.org uses it to show the tiles and what they would cost at commercial providers; the prices are kept there, not here.

```json
{
  "until": "2026-12-27T00:00:00Z",
  "months": { "2026-12": { "osm": 25200, "satellite": 50400, "elevation": 7 } },
  "last30Days": { "osm": 25210, "satellite": 50400, "elevation": 7 },
  "tilesPerSecond": { "osm": [1.0, …], "satellite": [2.0, …], "elevation": [0.0, …] }
}
```

- **Only full days count** (UTC): everything ends at `until`, the last midnight. `last30Days` are the 30 days before it.
- `tilesPerSecond` is the average of the last 7 full days for each hour of the day (24 numbers, UTC), to estimate the current value.
- It contains totals only: no websites, and nothing about clients.

`bin/log/tile_stats.sh` writes the file every night at 00:30, after the log rotation. It reads only what is new in the logs: the counts so far and the position in each log are cached in `volumes/tile-stats/counts.tsv`. The first run reads all logs, which takes about 5 minutes; so does a run after the cache was deleted. It runs at the lowest CPU and disk priority. Its output goes to `/var/log/tile-stats.log`.

## Development

This repository is shell scripts (`bin/`, `download/update-tiles.sh`), a Docker
Compose stack (`compose.yaml`), and nginx config (`nginx/`) — there is no
Node.js/npm component. The tile-data updater is a single bash script
(`download/update-tiles.sh`) running in a minimal Alpine container; see
[`download/README.md`](download/README.md) for its modes and pipeline.

### Prerequisites

- Docker + Docker Compose plugin
- [ShellCheck](https://www.shellcheck.net/) (for linting the scripts)

### Running the updater locally

```bash
docker compose build download-updater
docker compose run --rm download-updater --mode=check   # report only, no changes
```

## Contributing

Before submitting a PR, run the same checks as CI (`.github/workflows/ci.yml`):

1. ShellCheck passes: `git ls-files -z '*.sh' '*.envsh' | xargs -0 shellcheck`
2. Docker compose validates: `cp template.env .env && docker compose config --quiet`
3. YAML lints cleanly: `yamllint compose.yaml`
4. The nginx config loads: `./tests/nginx-config.sh` — renders the template and runs `nginx -t` in the pinned nginx image.
5. The update pipeline generates the expected configuration: `./tests/pipeline.sh` — builds the updater image and compares the `versatiles.yaml` it writes with the files in `tests/expected/`. After an intended change to `download/sources.json` or the generator, update those files to match the diff the test prints.
6. The cost estimate counts and calculates correctly: `./tests/cost-estimate.sh` — runs `bin/log/cost_estimate.sh` on a made-up log. After a price change, update the expected values in the test.
7. The tile statistics are right: `./tests/tile-stats.sh` — runs `bin/log/tile_stats.sh` on made-up logs: only new lines are read, the log rotation, changed logs.
8. Outdated tile servers are recognised: `./tests/tile-data-age.sh` — compares made-up tile files with the start time of a stand-in container.

Tests 4 and 5 need Docker, start no server and download no tile data.
