#!/usr/bin/env bash
set -euo pipefail

# Tests bin/host/check.sh with stand-ins for the commands it asks (apt, dpkg,
# uname, systemd-detect-virt and docker), a made-up /proc and a fixed time: a
# server that is up to date, then each finding when it appears, within its grace period and
# after it, the start of a new period when the outdated version changes, an LXC
# container, commands that fail, and the details it adds to the report.
#
# Needs no docker and no network. Usage: tests/host-check.sh
# Run by CI (.github/workflows/ci.yml). The same test as in
# tiles.versatiles.org and geocode.versatiles.org.

cd "$(dirname "$0")/.."

TMP=$(mktemp -d)
STUBS=(apt-get apt-cache dpkg-query uname systemd-detect-virt docker)
PIDS=(1 20 21 30 40 50 60)
cleanup() {
    for stub in "${STUBS[@]}"; do rm -f "$TMP/bin/$stub"; done
    for pid in "${PIDS[@]}"; do
        rm -f "$TMP/proc/$pid/maps" "$TMP/proc/$pid/cgroup" "$TMP/proc/$pid/stat" "$TMP/proc/$pid/comm"
        rmdir "$TMP/proc/$pid" 2>/dev/null || true
    done
    rm -f "$TMP/proc/sys/kernel/random/boot_id"
    rmdir "$TMP/proc/sys/kernel/random" "$TMP/proc/sys/kernel" "$TMP/proc/sys" "$TMP/proc" 2>/dev/null || true
    rm -f "$TMP/state/first-seen" "$TMP/state/first-seen.new" "$TMP/os-release" "$TMP/out" "$TMP/details"
    rmdir "$TMP/bin" "$TMP/state" "$TMP" 2>/dev/null || true
}
trap cleanup EXIT
mkdir -p "$TMP/bin" "$TMP/state" "$TMP/proc/sys/kernel/random"

failed=0
fail() {
    echo "  FAIL: $*"
    failed=1
}
ok() { echo "  ok: $*"; }

# The stand-ins answer from the variables that defaults() sets.
cat >"$TMP/bin/apt-get" <<'STUB'
#!/usr/bin/env bash
case " $* " in
*" update "*) exit "$APT_UPDATE_EXIT" ;;
*" dist-upgrade "*) printf '%s\n' "Reading package lists..." "$APT_INST"; exit "$APT_SIMULATE_EXIT" ;;
esac
exit 2
STUB
cat >"$TMP/bin/apt-cache" <<'STUB'
#!/usr/bin/env bash
case $2 in
docker-ce) printf 'docker-ce:\n  Installed: %s\n  Candidate: %s\n' "$DOCKER_INSTALLED" "$DOCKER_CANDIDATE" ;;
containerd.io) printf 'containerd.io:\n  Installed: 2.2.1-1~debian.12~bookworm\n  Candidate: 2.2.1-1~debian.12~bookworm\n' ;;
esac
STUB
cat >"$TMP/bin/dpkg-query" <<'STUB'
#!/usr/bin/env bash
[ -n "$KERNELS_INSTALLED" ] || exit 1
printf '%s\n' "$KERNELS_INSTALLED"
STUB
cat >"$TMP/bin/uname" <<'STUB'
#!/usr/bin/env bash
case $1 in
-r) echo 6.1.0-44-amd64 ;;
-v) echo "#1 SMP PREEMPT_DYNAMIC Debian $KERNEL_RUNNING (2026-03-09)" ;;
esac
STUB
cat >"$TMP/bin/systemd-detect-virt" <<'STUB'
#!/usr/bin/env bash
exit "$NOT_A_CONTAINER"
STUB
# Two containers: web runs a published image, local one that was built here.
cat >"$TMP/bin/docker" <<'STUB'
#!/usr/bin/env bash
case "$1 $2" in
"compose ps") [ "$DOCKER_EXIT" = 0 ] || exit "$DOCKER_EXIT"; printf 'c1\nc2\n' ;;
"inspect -f") case $4 in
    c1) echo "/web|example.org:5000/web:1|$WEB_IMAGE" ;;
    c2) echo "/local|project-local|sha256:local" ;;
    esac ;;
"image inspect") case $5 in
    sha256:local) echo "project|" ;;
    sha256:forgotten | sha256:index-*) echo "|" ;;
    *) echo "|example.org:5000/web@sha256:index-${5#sha256:} " ;;
    esac ;;
"buildx imagetools") [ "$REGISTRY_EXIT" = 0 ] || exit "$REGISTRY_EXIT"; printf %s "$WEB_PUBLISHED" ;;
*) exit 2 ;;
esac
STUB
for stub in "${STUBS[@]}"; do chmod +x "$TMP/bin/$stub"; done
export PATH="$TMP/bin:$PATH" STATE_DIR="$TMP/state" OS_RELEASE="$TMP/os-release" PROC_DIR="$TMP/proc"

# 2026-12-17T07:30:00Z
START=1797492600
DAY=86400

# process <pid> <name> <cgroup> <start time> [old]: a running process; with
# "old", the files it uses include two libraries that were replaced.
process() {
    local dir=$PROC_DIR/$1 mark=""
    mkdir -p "$dir"
    [ "${5:-}" != old ] || mark=" (deleted)"
    {
        echo "aaaa0000-aaaa1000 r-xp 00000000 fe:01 100        /usr/sbin/$2"
        echo "ffff0000-ffff1000 r-xp 00000000 fe:01 101        /usr/lib/x86_64-linux-gnu/libc.so.6$mark"
        echo "ffff1000-ffff2000 r--p 00001000 fe:01 101        /usr/lib/x86_64-linux-gnu/libc.so.6$mark"
        echo "ffff2000-ffff3000 r-xp 00000000 fe:01 102        /usr/lib/x86_64-linux-gnu/libcrypto.so.3$mark"
        # Deleted, but no libraries: a cache, shared memory and a temporary file.
        echo "ffff3000-ffff4000 r--p 00000000 fe:01 103        /usr/lib/locale/locale-archive (deleted)"
        echo "ffff4000-ffff5000 rw-s 00000000 00:01 104        /dev/zero (deleted)"
        echo "ffff5000-ffff6000 r-xp 00000000 fe:01 105        /tmp/plugin.so (deleted)"
        echo "ffff6000-ffff7000 rw-p 00000000 00:00 0          [stack]"
    } >"$dir/maps"
    echo "0::$3" >"$dir/cgroup"
    echo "$2" >"$dir/comm"
    echo "$1 ($2 a) b) S 1 1 1 0 -1 4194560 1 2 3 4 5 6 7 8 20 0 1 0 $4 1000 200" >"$dir/stat"
}

# A server that is up to date, with empty notes.
defaults() {
    export APT_UPDATE_EXIT=0 APT_SIMULATE_EXIT=0 DOCKER_EXIT=0 REGISTRY_EXIT=0 NOT_A_CONTAINER=1
    export APT_INST="Inst bash [5.2.15-2+b7] (5.2.15-2+b13 Debian:12.15/oldstable [arm64])"
    export DOCKER_INSTALLED="5:29.1.2-1~debian.12~bookworm" DOCKER_CANDIDATE="5:29.1.2-1~debian.12~bookworm"
    export KERNEL_RUNNING=6.1.164-1
    # An older one is still installed, and the configuration of a removed one is left.
    export KERNELS_INSTALLED=$'ii  6.1.99-1\nii  6.1.164-1\nrc  6.1.170-1'
    export WEB_IMAGE=sha256:a WEB_PUBLISHED=sha256:index-a
    printf 'ID=debian\nVERSION_ID="12"\n' >"$OS_RELEASE"
    echo 11111111-2222-3333-4444-555555555555 >"$PROC_DIR/sys/kernel/random/boot_id"
    process 1 systemd /init.scope 1
    process 20 sshd /system.slice/ssh.service 100
    process 21 sshd /system.slice/ssh.service 101
    process 30 cron /system.slice/cron.service 102
    process 40 dockerd /system.slice/docker.service 103
    # Never counted: a container and a login session.
    process 50 node /system.slice/docker-0123456789abcdef.scope 104 old
    process 60 bash /user.slice/user-0.slice/session-3.scope 105 old
    rm -f "$STATE_DIR/first-seen"
}

# expect <days after the start> <exit code> <pattern for the last line> <name>
expect() {
    local code=0
    NOW=$((START + $1 * DAY)) bin/host/check.sh >"$TMP/out" 2>&1 || code=$?
    if [ "$code" = "$2" ] && grep -qE "$3" < <(tail -n 1 "$TMP/out"); then
        ok "$4"
    else
        fail "$4: exit code $code, output:"
        cat "$TMP/out"
    fi
}

echo "Checking bin/host/check.sh..."

defaults
expect 0 0 "^Everything is up to date\.$" "a server that is up to date passes"

INST="Inst libssl3 [3.0.15-1] (3.0.17-1 Debian:12.15/oldstable, Debian-Security:12/oldstable-security [arm64])"
export APT_INST=$INST$'\n'"Inst linux-image-6.1.0-45-arm64 (6.1.170-1 Debian-Security:12/oldstable-security [arm64])"
expect 0 0 "^OK, waiting for: 2 security updates pending\.$" "new security updates pass, with a note"
expect 1 0 "2 security updates pending" "they still pass after a day"
expect 2 1 "^Needs a look: security updates pending for over 2 days: libssl3 linux-image-6.1.0-45-arm64\.$" "they fail after 2 days"
export APT_INST="Inst libssl3 [3.0.17-1] (3.0.18-1 Debian-Security:12/oldstable-security [arm64])"
expect 3 0 "waiting for: 1 security updates pending" "the next update of an updated package starts a new period"

defaults
export WEB_PUBLISHED=sha256:index-b
expect 0 0 "waiting for: web runs an older image than the published example.org:5000/web:1" "a newer image passes, with a note"
export WEB_PUBLISHED=sha256:index-c
expect 2 1 "^Needs a look: web runs an older image" "the same old image fails after 2 days, even if yet another was published"
export WEB_IMAGE=sha256:b
expect 3 0 "waiting for: web runs an older image" "an updated container starts a new period"
export WEB_PUBLISHED=sha256:index-b
expect 4 0 "^Everything is up to date\.$" "the published image passes"
export WEB_PUBLISHED=sha256:index-c
expect 5 0 "waiting for: web" "a finding that was gone starts again"

defaults
export WEB_IMAGE=sha256:index-a
expect 0 0 "^Everything is up to date\.$" "an image whose ID is the published digest passes"
export WEB_IMAGE=sha256:forgotten
expect 0 0 "waiting for: web runs an older image" "an old image without digests isn't taken for one that was built here"

defaults
process 20 sshd /system.slice/ssh.service 100 old
process 21 sshd /system.slice/ssh.service 101 old
process 30 cron /system.slice/cron.service 102 old
process 40 dockerd /system.slice/docker.service 103 old
expect 0 0 "waiting for: a restart to load updated libraries: ssh.service cron.service docker.service\.$" \
    "services with old libraries pass, with a note, without containers and sessions"
if grep -qx "ssh.service still uses old libraries (fails after 2 days): libc.so.6 libcrypto.so.3" "$TMP/out"; then
    ok "the log names the libraries"
else
    fail "the log doesn't name the libraries: $(cat "$TMP/out")"
fi
expect 2 1 "^Needs a look: restart to load updated libraries: ssh.service\.$" "SSH fails after 2 days, named once"
process 20 sshd /system.slice/ssh.service 900
process 21 sshd /system.slice/ssh.service 901
expect 3 0 "libraries: cron.service docker.service\.$" "a restarted SSH passes"
process 20 sshd /system.slice/ssh.service 900 old
expect 4 0 "libraries: ssh.service cron.service docker.service\.$" "the next update starts a new period"
process 20 sshd /system.slice/ssh.service 902
expect 7 1 "^Needs a look: restart to load updated libraries: cron.service\.$" "other services fail after 7 days"
process 30 cron /system.slice/cron.service 903
expect 13 0 "libraries: docker.service\.$" "Docker still passes after 13 days"
expect 14 1 "libraries: docker.service\.$" "and fails after 14 days"
echo 99999999-2222-3333-4444-555555555555 >"$PROC_DIR/sys/kernel/random/boot_id"
expect 15 0 "libraries: docker.service\.$" "a reboot starts a new period, even with the same process ID and start time"
: >"$PROC_DIR/1/maps"
expect 16 0 "waiting for: the running processes can't be read; run this as root" "unreadable processes are noted"

defaults
export KERNEL_RUNNING=6.1.99-1
expect 0 0 "waiting for: kernel 6.1.164-1 needs a reboot; 6.1.99-1 is running" "a new kernel passes, with a note"
expect 2 1 "Needs a look: kernel 6.1.164-1 needs a reboot" "a reboot due for 2 days fails"
export NOT_A_CONTAINER=0 KERNELS_INSTALLED=""
expect 3 0 "^Everything is up to date\.$" "the kernel isn't checked in an LXC container"
export NOT_A_CONTAINER=1
expect 4 0 "waiting for: can't compare the running kernel" "an unknown kernel passes at first"
expect 6 1 "Needs a look: can't compare the running kernel" "and fails after 2 days"

defaults
export DOCKER_CANDIDATE="5:29.2.0-1~debian.12~bookworm"
expect 0 0 "waiting for: docker 29.2.0 is available; 29.1.2 is installed" "a newer Docker passes, with a note"
expect 13 0 "waiting for: docker 29.2.0" "it still passes after 13 days"
export DOCKER_CANDIDATE="5:29.3.0-1~debian.12~bookworm"
expect 14 1 "Needs a look: docker 29.3.0 is available" "it fails after 14 days, even if yet another came out"
export DOCKER_INSTALLED="(none)" DOCKER_CANDIDATE="(none)"
expect 15 0 "waiting for: the package docker-ce isn't installed" "a Docker from elsewhere is noted"

defaults
export APT_UPDATE_EXIT=100 APT_SIMULATE_EXIT=100 DOCKER_EXIT=1
expect 0 0 "apt-get update fails; the pending security updates can't be read; the running containers can't be listed" \
    "commands that fail once pass, with a note"
expect 2 1 "Needs a look: apt-get update fails; the pending" "commands that keep failing fail the check"

defaults
export REGISTRY_EXIT=1
expect 0 0 "waiting for: web: the published example.org:5000/web:1 can't be read" "an unreadable registry passes at first"
expect 2 1 "Needs a look: web: the published" "and fails after 2 days"

defaults
# 2027-12-29 and 2027-12-30, more and less than 183 days before 2028-06-30.
expect 377 0 "^Everything is up to date\.$" "Debian passes half a year before its end"
expect 378 1 "^Needs a look: Debian 12 gets security updates only until 2028-06-30\.$" "and fails at once after that"
printf 'ID=debian\nVERSION_ID="99"\n' >"$OS_RELEASE"
expect 0 1 "Debian '99' has no end of support" "an unknown Debian fails"

defaults
export WEB_PUBLISHED=sha256:index-b KERNEL_RUNNING=6.1.99-1 DOCKER_CANDIDATE="5:29.2.0-1~debian.12~bookworm" APT_INST=$INST
process 30 cron /system.slice/cron.service 102 old
: >"$TMP/details"
REPORT_DETAILS="$TMP/details" expect 0 0 "waiting for" "all findings at once"
want="debian=12 (support until 2028-06-30)
security_updates=1
old_libraries=cron.service
kernel=6.1.99-1
kernel_installed=6.1.164-1
docker=29.1.2
docker_newest=29.2.0
containerd=2.2.1
images_checked=1
images_outdated=web"
if [ "$(cat "$TMP/details")" = "$want" ]; then
    ok "the versions go into the report's details"
else
    fail "details: $(cat "$TMP/details")"
fi

if [ "$failed" -ne 0 ]; then
    exit 1
fi
echo "bin/host/check.sh passed."
