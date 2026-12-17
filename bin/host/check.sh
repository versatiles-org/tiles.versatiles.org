#!/usr/bin/env bash
set -euo pipefail

# Checks that this server runs what it should: the published images, Debian's
# security updates (in its running services too), the newest installed kernel, a
# current Docker and a Debian that still gets updates. The image scans on GitHub only see what is
# published, not what runs here, and nothing else notices when the unattended
# upgrades or a nightly rollout stop working.
#
# Usage: bin/host/check.sh
# Runs daily from cron (see setup_cron.sh) through bin/cron/run.sh, which
# reports it as `host-check`. Changes nothing but apt's package lists and its
# own notes, so it is safe to run by hand.
#
# Most findings are normal for a while (an update appears, the nightly job
# installs it), so each has a grace period and fails the check only after it:
#   - 2 days: a running container whose image differs from the one published
#     under its tag, a pending security update, a reboot that is due for a new
#     kernel, SSH still using an old library, and anything that couldn't be
#     checked,
#   - 7 days: any other service still using an old library; a reboot for a new
#     kernel often comes first,
#   - 14 days: a newer Docker or containerd, which are updated by hand, and the
#     two still using an old library: restarting them stops all containers.
# When each was first seen is kept in volumes/host-check/first-seen. The note
# belongs to the outdated version: when an image or a package is updated and
# something newer appears later, the time starts again.
# Debian itself fails at once when less than 6 months of support remain.
#
# In an LXC container the kernel is the host's, so it is only reported.
#
# Exits 1 when something is overdue, 0 otherwise. The last line sums it up, as
# the report's message. The details are versions and would help an attacker:
# they go to the private dashboard only.
#
# STATE_DIR, OS_RELEASE, PROC_DIR and NOW (seconds since 1970) are for
# tests/host-check.sh. The same script in tiles.versatiles.org,
# geocode.versatiles.org and status.versatiles.org: keep all three alike.

cd "$(dirname "$0")/../.."

DAY=$((24 * 60 * 60))
NOW=${NOW:-$(date +%s)}
STATE_DIR=${STATE_DIR:-volumes/host-check}
OS_RELEASE=${OS_RELEASE:-/etc/os-release}
PROC_DIR=${PROC_DIR:-/proc}

detail() {
    if [ -n "${REPORT_DETAILS:-}" ]; then echo "$1=$2" >>"$REPORT_DETAILS"; fi
}

mkdir -p "$STATE_DIR"
state=$STATE_DIR/first-seen
touch "$state"
: >"$state.new"

overdue=()
waiting=()

# Notes a finding and says whether its grace period is over.
# $1: a key without spaces that stays the same while the finding does, $2: days.
is_overdue() {
    local since
    since=$(awk -v key="$1" '$1 == key { print $2; exit }' "$state")
    since=${since:-$NOW}
    echo "$1 $since" >>"$state.new"
    # An hour less, because cron doesn't start the job at the exact second.
    [ $((NOW - since)) -ge $(($2 * DAY - 3600)) ]
}

# $1: key, $2: days, $3: what is wrong.
finding() {
    if is_overdue "$1" "$2"; then
        overdue+=("$3")
        echo "Overdue: $3"
    else
        waiting+=("$3")
        echo "Waiting (fails after $2 days): $3"
    fi
}

# --- Debian ---

# The end of Debian's long-term support, see https://wiki.debian.org/LTS.
release=$(sed -n 's/^VERSION_ID="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' "$OS_RELEASE")
case $release in
12) support_end=2028-06-30 ;;
13) support_end=2030-06-30 ;;
*) support_end="" ;;
esac
detail debian "${release:-unknown}${support_end:+ (support until $support_end)}"
if [ -z "$support_end" ]; then
    overdue+=("Debian '$release' has no end of support in bin/host/check.sh; add it")
else
    # Midnight UTC, with GNU date and with BSD date.
    end=$(date -u -d "$support_end" +%s 2>/dev/null || date -u -j -f '%F %T' "$support_end 00:00:00" +%s)
    if [ $((end - NOW)) -lt $((183 * DAY)) ]; then
        overdue+=("Debian $release gets security updates only until $support_end")
    else
        echo "Debian $release is supported until $support_end."
    fi
fi

# --- Debian's security updates ---

if ! apt-get update -qq -o APT::Update::Error-Mode=any >/dev/null; then
    finding apt-update 2 "apt-get update fails"
fi
# One line per package: "<name> <installed version, or new>".
if simulation=$(LC_ALL=C apt-get -s -o Debug::NoLocking=true dist-upgrade); then
    pending=$(awk '/^Inst / && /-security/ {
        old = ($3 ~ /^\[/) ? substr($3, 2, length($3) - 2) : "new"; print $2, old }' <<<"$simulation")
    count=0
    late=""
    while read -r package version; do
        [ -n "$package" ] || continue
        count=$((count + 1))
        if is_overdue "security:$package:$version" 2; then late+="${late:+ }$package"; fi
    done <<<"$pending"
    detail security_updates "$count"
    if [ -n "$late" ]; then
        overdue+=("security updates pending for over 2 days: $(cut -c 1-100 <<<"$late")")
        echo "Overdue security updates: $late"
    elif [ "$count" -gt 0 ]; then
        waiting+=("$count security updates pending")
        echo "Waiting (fails after 2 days): security updates for $(cut -d ' ' -f 1 <<<"$pending" | tr '\n' ' ')"
    else
        echo "No security updates are pending."
    fi
else
    finding apt-simulation 2 "the pending security updates can't be read"
fi

# --- Services that still use an old library ---

# When an update replaces a library, a running process keeps the old file, which
# /proc/<pid>/maps then marks as "(deleted)", until it is restarted. Left out:
#   - containers, whose libraries come from their image (checked below),
#   - login sessions (user.slice), which end by themselves.
old_library=' /(usr/(local/)?)?lib[^ ]*\.so[^ ]* \(deleted\)$'
# Reads a byte, because files in /proc always have the size 0.
if [ -n "$(head -c 1 "$PROC_DIR/1/maps" 2>/dev/null)" ]; then
    boot=$(cut -c 1-8 "$PROC_DIR/sys/kernel/random/boot_id")
    units=""
    late=""
    # A process can end at any point in here, so nothing may fail on it.
    while read -r maps; do
        [ -n "$maps" ] || continue
        process=${maps%/maps}
        cgroup=$(cat "$process/cgroup" 2>/dev/null || true)
        # Field 22, the start time: with the boot, it tells a restarted service
        # from the old process. The name before it can contain spaces.
        started=$(sed 's/.*) //' "$process/stat" 2>/dev/null | cut -d ' ' -f 20 || true)
        if [ -z "$cgroup" ] || [ -z "$started" ]; then continue; fi
        if grep -qE '/docker[-/]|/user\.slice/' <<<"$cgroup"; then continue; fi
        unit=$(sed -nE 's#^.*/([^/]+\.(service|scope))(/.*)?$#\1#p' <<<"$cgroup" | head -n 1)
        unit=${unit:-$(cat "$process/comm" 2>/dev/null || echo unknown)}
        unit=${unit// /_}
        case $unit in
        ssh.service | sshd.service) days=2 ;;
        docker.service | containerd.service) days=14 ;;
        *) days=7 ;;
        esac
        # Several processes can belong to one service; name it once.
        if is_overdue "library:$unit:${process##*/}:$boot-$started" "$days"; then
            [[ " $late " == *" $unit "* ]] || late+="${late:+ }$unit"
        fi
        if [[ " $units " != *" $unit "* ]]; then
            units+="${units:+ }$unit"
            libraries=$(grep -oE "$old_library" "$maps" 2>/dev/null | sed -E 's#.*/##; s/ \(deleted\)$//' | sort -u | tr '\n' ' ' || true)
            echo "$unit still uses old libraries (fails after $days days): ${libraries% }"
        fi
    done < <(grep -lE "$old_library" "$PROC_DIR"/[0-9]*/maps 2>/dev/null || true)
    detail old_libraries "${units:-none}"
    if [ -n "$late" ]; then
        overdue+=("restart to load updated libraries: $(cut -c 1-100 <<<"$late")")
    elif [ -n "$units" ]; then
        waiting+=("a restart to load updated libraries: $(cut -c 1-100 <<<"$units")")
    else
        echo "No service uses an old library."
    fi
else
    finding processes 2 "the running processes can't be read; run this as root"
fi

# --- The kernel ---

if systemd-detect-virt --container --quiet; then
    detail kernel "$(uname -r) (the host's)"
    echo "The kernel $(uname -r) belongs to the host of this container."
else
    # The package version, because a fix can keep the name in `uname -r`:
    # "#1 SMP PREEMPT_DYNAMIC Debian 6.1.164-1 (2026-03-09)".
    running=$(uname -v | sed -n 's/.*Debian \([^ ]*\).*/\1/p')
    installed=$(dpkg-query -W -f '${db:Status-Abbrev} ${Version}\n' 'linux-image-[0-9]*' 2>/dev/null |
        awk '$1 == "ii" { print $2 }' | sort -V | tail -n 1 || true)
    detail kernel "${running:-$(uname -r)}"
    if [ -z "$running" ] || [ -z "$installed" ]; then
        finding kernel-unknown 2 "can't compare the running kernel ('$running') with the installed one ('$installed')"
    elif [ "$running" != "$installed" ]; then
        detail kernel_installed "$installed"
        finding "kernel:$running" 2 "kernel $installed needs a reboot; $running is running"
    else
        echo "The newest installed kernel is running: $running."
    fi
fi

# --- Docker ---

for package in docker-ce containerd.io; do
    policy=$(LC_ALL=C apt-cache policy "$package" 2>/dev/null || true)
    installed=$(awk '$1 == "Installed:" { print $2 }' <<<"$policy")
    candidate=$(awk '$1 == "Candidate:" { print $2 }' <<<"$policy")
    # Without its epoch and distribution: 5:29.1.2-1~debian.12~bookworm → 29.1.2.
    short() { sed -E 's/^[0-9]+://; s/-.*//' <<<"$1"; }
    key=${package%-ce}
    key=${key%.io}
    if [ -z "$installed" ] || [ "$installed" = "(none)" ]; then
        detail "$key" unknown
        finding "$package-missing" 2 "the package $package isn't installed, so its version isn't checked"
        continue
    fi
    detail "$key" "$(short "$installed")"
    if [ "$installed" != "$candidate" ]; then
        detail "${key}_newest" "$(short "$candidate")"
        finding "$package:$installed" 14 "$key $(short "$candidate") is available; $(short "$installed") is installed"
    else
        echo "$key $(short "$installed") is the newest version."
    fi
done

# --- The running containers ---

if ! containers=$(docker compose ps --quiet); then
    finding containers 2 "the running containers can't be listed"
    containers=""
fi
checked=0
outdated=""
for container in $containers; do
    IFS='|' read -r name ref image < <(docker inspect -f '{{.Name}}|{{.Config.Image}}|{{.Image}}' "$container")
    name=${name#/}
    # Compose labels the images it builds with its project.
    IFS='|' read -r built digests < <(docker image inspect \
        -f '{{index .Config.Labels "com.docker.compose.project"}}|{{range .RepoDigests}}{{.}} {{end}}' "$image" 2>/dev/null || echo '|')
    if [ -n "$built" ]; then
        echo "$name: $ref was built here, so there is no published image to compare."
        continue
    fi
    if ! published=$(docker buildx imagetools inspect "$ref" --format '{{.Manifest.Digest}}') || [ -z "$published" ]; then
        finding "registry:$name" 2 "$name: the published $ref can't be read"
        continue
    fi
    checked=$((checked + 1))
    # Docker's containerd image store uses the published digest as the image's ID
    # and forgets RepoDigests once a newer image is pulled under the tag. The
    # older store keeps RepoDigests and has IDs of its own.
    if [ "$image" = "$published" ] || grep -qF "@$published" <<<"$digests"; then
        echo "$name runs the published $ref."
    else
        outdated+="${outdated:+ }$name"
        finding "image:$name:$image" 2 "$name runs an older image than the published $ref"
    fi
done
detail images_checked "$checked"
detail images_outdated "${outdated:-none}"

mv "$state.new" "$state"

# The last line is the report's message.
join() {
    local text=$1
    shift
    for part in "$@"; do text+="; $part"; done
    echo "$text"
}
if [ "${#overdue[@]}" -gt 0 ]; then
    echo "Needs a look: $(join "${overdue[@]}")."
    exit 1
elif [ "${#waiting[@]}" -gt 0 ]; then
    echo "OK, waiting for: $(join "${waiting[@]}")."
else
    echo "Everything is up to date."
fi
