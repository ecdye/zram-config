#!/usr/bin/env bash
#
# Edge case tests for zram-config, run as root on a system where zram-config
# has just been installed and started. The service is stopped for the tests,
# which drive zram-config directly with their own ztab, and is started again
# with the original ztab afterwards.

ZC="/usr/local/sbin/zram-config"
LIST="/run/zram-config/zram-device-list"
ZLOG="/usr/local/share/zram-config/log/zram-config.log"
ZDIR="/opt/zram"
ROOT="/opt/zram-edge-tests"
FAILDIR="/run/zram-edge-tests"
failures=0

fail() {
    echo "Test failed: $*"
    failures=$(( failures + 1 ))
}

isOverlay() {
    [[ "$(findmnt -n -o FSTYPE --mountpoint "$1" | tail -n 1)" == "overlay" ]]
}

zramCount() {
    find /sys/block -maxdepth 1 -name 'zram*' | wc -l
}

zramSwapCount() {
    awk '$1 ~ /^\/dev\/zram/' /proc/swaps | wc -l
}

overlayCount() {
    findmnt -n -t overlay | wc -l
}

# Same naming as bindDirName in zram-config
bindDir() {
    local name="${1#/}"
    name="${name//%/%25}"
    echo "${ZDIR}/${name//\//%2F}.bind"
}

writeZtab() {
    printf '%b\n' "$@" > /etc/ztab
}

echo "Running zram-config edge case tests"

# Stop the installed service. The default ztab has a log entry with an
# oldlog_dir, so stopping must also remove its logrotate configuration.
if ! systemctl stop zram-config.service; then
    fail "systemctl stop zram-config.service failed."
fi
if [[ -e /etc/logrotate.d/00_oldlog ]]; then
    fail "/etc/logrotate.d/00_oldlog still exists after stop."
fi
if [[ -s $LIST ]]; then
    fail "device list not empty after stop: $(tr '\n' ';' < "$LIST")"
fi

cp /etc/ztab /etc/ztab.orig
rm -rf "$ROOT" "$FAILDIR"
mkdir -p "$ROOT"/a/data "$ROOT"/b/data "$ROOT"/pi "$ROOT"/pi2 "$ROOT"/logs
baseZram="$(zramCount)"
baseOverlays="$(overlayCount)"

# Two swaps, two targets that share a basename, a target whose path is a prefix
# of another, and a log target with an oldlog directory.
writeZtab \
    "swap\tlzo-rle\t50M\t150M\t75\t0\t150" \
    "swap\tlzo-rle\t50M\t150M\t75\t0\t150" \
    "dir\tlzo-rle\t20M\t60M\t${ROOT}/a/data" \
    "dir\tlzo-rle\t20M\t60M\t${ROOT}/b/data" \
    "dir\tlzo-rle\t20M\t60M\t${ROOT}/pi2" \
    "dir\tlzo-rle\t20M\t60M\t${ROOT}/pi" \
    "log\tlzo-rle\t20M\t60M\t${ROOT}/logs\t${ROOT}/oldlog"

if ! "$ZC" start; then
    fail "start exited non-zero."
fi
if [[ $(zramSwapCount) -ne 2 ]]; then
    fail "expected 2 zram swaps, found $(zramSwapCount)."
fi
for target in a/data b/data pi2 pi logs; do
    if ! isOverlay "${ROOT}/${target}"; then
        fail "overlay for '${ROOT}/${target}' not found."
    fi
done
if ! [[ -f /etc/logrotate.d/00_oldlog ]]; then
    fail "/etc/logrotate.d/00_oldlog not created for log entry."
fi
echo "A" > "$ROOT"/a/data/fileA
echo "B" > "$ROOT"/b/data/fileB

# Starting again must not create any new devices.
count="$(zramCount)"
if ! "$ZC" start; then
    fail "second start exited non-zero."
fi
if [[ $(zramCount) -ne $count ]] || [[ $(zramSwapCount) -ne 2 ]]; then
    fail "second start changed devices: $(zramCount) zram devices, $(zramSwapCount) swaps."
fi

# A busy target must not be lazily unmounted by sync or stop.
sleep 600 > "$ROOT"/a/data/busy &
busyPid=$!
sleep 1
overlays="$(overlayCount)"
if "$ZC" sync "${ROOT}/a/data"; then
    fail "sync of a busy target exited zero."
fi
if ! isOverlay "${ROOT}/a/data" || [[ $(overlayCount) -ne $overlays ]]; then
    fail "busy target was unmounted by sync."
fi
if ! "$ZC" sync "${ROOT}/b/data"; then
    fail "sync of an idle target exited non-zero."
fi
if ! [[ -f "$(bindDir "${ROOT}/b/data")/fileB" ]]; then
    fail "sync did not merge fileB to persistent storage."
fi
if ! isOverlay "${ROOT}/b/data"; then
    fail "overlay for '${ROOT}/b/data' not remounted after sync."
fi

if "$ZC" stop; then
    fail "stop with a busy target exited zero."
fi
if ! [[ -s $LIST ]] || [[ $(wc -l < "$LIST") -ne 1 ]] || ! grep -q "${ROOT}/a/data" "$LIST"; then
    fail "device list after failed stop is wrong: $(tr '\n' ';' < "$LIST" 2> /dev/null)"
fi
if ! isOverlay "${ROOT}/a/data"; then
    fail "busy target was unmounted by stop."
fi
for target in b/data pi2 pi logs; do
    if isOverlay "${ROOT}/${target}"; then
        fail "overlay for '${ROOT}/${target}' still mounted after stop."
    fi
done
if [[ $(zramSwapCount) -ne 0 ]]; then
    fail "zram swaps still active after stop."
fi
if [[ -e /etc/logrotate.d/00_oldlog ]]; then
    fail "/etc/logrotate.d/00_oldlog still exists after log entry stopped."
fi
if ! [[ -f "$ROOT"/b/data/fileB ]] || [[ -e "$ROOT"/b/data/fileA ]]; then
    fail "files for '${ROOT}/b/data' were not merged to the right directory."
fi

kill "$busyPid"
wait "$busyPid" 2> /dev/null
if ! "$ZC" stop; then
    fail "stop retry exited non-zero."
fi
if [[ -s $LIST ]]; then
    fail "device list not empty after stop retry: $(tr '\n' ';' < "$LIST")"
fi
if isOverlay "${ROOT}/a/data"; then
    fail "overlay for '${ROOT}/a/data' still mounted after stop retry."
fi
if ! [[ -f "$ROOT"/a/data/fileA ]] || [[ -e "$ROOT"/a/data/fileB ]]; then
    fail "files for '${ROOT}/a/data' were not merged to the right directory."
fi
if [[ $(zramCount) -ne $baseZram ]] || [[ $(overlayCount) -ne $baseOverlays ]]; then
    fail "devices left after stop: $(zramCount) zram devices, $(overlayCount) overlays."
fi

# A target on tmpfs cannot be mirrored (there is no mkfs.tmpfs). Start must
# undo everything it set up for it, print the error, and exit non-zero when
# nothing else is running.
mkdir -p "$FAILDIR"
writeZtab "dir\tlzo-rle\t20M\t60M\t${FAILDIR}"
output="$("$ZC" start 2>&1)"
retVal=$?
if [[ $retVal -ne 1 ]]; then
    fail "start with only a failing entry exited ${retVal}, expected 1."
fi
if ! grep -q '| ERR |' <<< "$output"; then
    fail "start did not print its error to the console."
fi
if [[ -e "$(bindDir "$FAILDIR")" ]]; then
    fail "bind directory left behind after failed start."
fi
if [[ $(zramCount) -ne $baseZram ]] || [[ $(overlayCount) -ne $baseOverlays ]]; then
    fail "devices leaked after failed start: $(zramCount) zram devices, $(overlayCount) overlays."
fi
if [[ -s $LIST ]]; then
    fail "device list not empty after failed start: $(tr '\n' ';' < "$LIST")"
fi

# With one working entry, a partial failure must not fail start, otherwise
# stop would never run and the working device would be left behind.
writeZtab "swap\tlzo-rle\t50M\t150M\t75\t0\t150" "dir\tlzo-rle\t20M\t60M\t${FAILDIR}"
if ! "$ZC" start > /dev/null 2>&1; then
    fail "start with a partial failure exited non-zero."
fi
if [[ $(zramSwapCount) -ne 1 ]]; then
    fail "expected 1 zram swap after partial failure, found $(zramSwapCount)."
fi
if ! "$ZC" stop; then
    fail "stop after partial failure exited non-zero."
fi
if [[ $(zramCount) -ne $baseZram ]]; then
    fail "devices left after partial failure stop: $(zramCount) zram devices."
fi

# Overlays used to be mounted with metacopy=on. A metadata-only change such as
# chown then left a metacopy file in upper, and merging it copied the
# trusted.overlay.metacopy xattr to persistent storage, after which the file
# could no longer be accessed through the overlay. Start must repair such a
# file, and chown followed by sync and stop must not leave the marker behind.
# A file renamed with metacopy=on may have lost its data, which start must log.
# Renaming a file and moving it to a new directory must keep its contents.
mkdir -p "$ROOT"/meta
echo "damaged" > "$ROOT"/meta/damaged
echo "chowned" > "$ROOT"/meta/chowned
echo "renamed" > "$ROOT"/meta/renamed
echo "moved" > "$ROOT"/meta/moved
echo "renamed2" > "$ROOT"/meta/renamed2
echo "moved2" > "$ROOT"/meta/moved2
echo "lost" > "$ROOT"/meta/lost
if ! setfattr --name=trusted.overlay.metacopy --value="" "$ROOT"/meta/damaged; then
    fail "could not set up the damaged file for the metacopy test."
fi
if ! setfattr --name=trusted.overlay.metacopy --value="" "$ROOT"/meta/lost ||
    ! setfattr --name=trusted.overlay.redirect --value="original" "$ROOT"/meta/lost; then
    fail "could not set up the lost file for the metacopy test."
fi
writeZtab "dir\tlzo-rle\t20M\t60M\t${ROOT}/meta"
if ! "$ZC" start; then
    fail "start for the metacopy test exited non-zero."
fi
if findmnt -n -o OPTIONS --mountpoint "$ROOT"/meta | grep -q 'metacopy=on'; then
    fail "overlay for '${ROOT}/meta' is mounted with metacopy=on."
fi
if [[ "$(cat "$ROOT"/meta/damaged 2>&1)" != "damaged" ]]; then
    fail "file with a metacopy marker on persistent storage not repaired by start."
fi
if ! grep -q "Contents of .*/lost are probably lost" "$ZLOG"; then
    fail "start did not warn about a file that lost its contents."
fi
if grep -q "Contents of .*/damaged are probably lost" "$ZLOG"; then
    fail "start warned about lost contents of a repairable file."
fi
chown nobody "$ROOT"/meta/chowned
mv "$ROOT"/meta/renamed "$ROOT"/meta/renamed.1
mkdir "$ROOT"/meta/new
mv "$ROOT"/meta/moved "$ROOT"/meta/new/
if ! "$ZC" sync "${ROOT}/meta"; then
    fail "sync for the metacopy test exited non-zero."
fi
if [[ "$(cat "$ROOT"/meta/chowned 2>&1)" != "chowned" ]]; then
    fail "chowned file not readable through the overlay after sync."
fi
if [[ "$(cat "$ROOT"/meta/renamed.1 "$ROOT"/meta/new/moved 2>&1 | tr '\n' ' ')" != "renamed moved " ]]; then
    fail "renamed files not readable through the overlay after sync."
fi
chown nobody "$ROOT"/meta/damaged
mv "$ROOT"/meta/renamed2 "$ROOT"/meta/renamed2.1
mkdir "$ROOT"/meta/new2
mv "$ROOT"/meta/moved2 "$ROOT"/meta/new2/
if ! "$ZC" stop; then
    fail "stop for the metacopy test exited non-zero."
fi
if getfattr --recursive --absolute-names --name=trusted.overlay.metacopy "$ROOT"/meta 2> /dev/null | grep -q '^# file: '; then
    fail "metacopy marker left on persistent storage after sync and stop."
fi
if [[ "$(stat -c '%U' "$ROOT"/meta/chowned "$ROOT"/meta/damaged | tr '\n' ' ')" != "nobody nobody " ]]; then
    fail "chown through the overlay was not merged to persistent storage."
fi
if [[ "$(cat "$ROOT"/meta/chowned "$ROOT"/meta/damaged 2>&1 | tr '\n' ' ')" != "chowned damaged " ]]; then
    fail "file contents changed by the metacopy test."
fi
if [[ "$(cat "$ROOT"/meta/{renamed.1,new/moved,renamed2.1,new2/moved2} 2>&1 | tr '\n' ' ')" != "renamed moved renamed2 moved2 " ]]; then
    fail "contents of renamed files changed on persistent storage."
fi
for file in renamed moved renamed2 moved2; do
    if [[ -e $ROOT/meta/$file ]]; then
        fail "renamed file '${file}' still exists under its old name."
    fi
done

# Restore the original configuration and service.
mv -f /etc/ztab.orig /etc/ztab
rm -rf "$ROOT" "$FAILDIR"
if ! systemctl start zram-config.service; then
    fail "systemctl start zram-config.service failed after edge case tests."
fi
if ! isOverlay /var/log; then
    fail "overlay for '/var/log' not found after restarting the service."
fi

if [[ $failures -eq 0 ]]; then
    echo "Edge case tests passed."
else
    echo "Edge case tests: ${failures} failure(s)."
    exit 1
fi

# vim: ts=4 sts=4 sw=4 et
