#!/bin/sh
# Nura netrec recovery — safety watchdog.
#
# Armed by /init at boot. If the recovery is not confirmed online within
# NETREC_TIMEOUT seconds (default 240, see /etc/netrec/netrec.conf), clear the
# Android BCB in the misc partition (first 4 KiB, /dev/sda9 on sagit) and
# force-reboot into Android.  This is the recovery loop escape hatch for the
# "no USB, no fastboot" device: a bad recovery image must never leave the
# phone unusable/unreachable.
#
# "Online" (R23 P0-2, hardened in R27) is netrec_is_online() from
# netrec-common.sh:
#   * the ONLINE marker exists (/run/netrec.online, written by mark_online on
#     the boot path and by netrec-wifi.sh after a successful GUI connect), OR
#   * [ -f "$ONLINE" ] || netrec_online_now -- i.e. wlan0 is ASSOCIATED
#     (`iw dev wlan0 link` -> "Connected to"), has a usable IPv4 address AND
#     sshd is listening (all three required).  A leftover/stale IP with a dead
#     supplicant no longer counts as online (2026-12-17 incident).
#
# Host test hook: NETREC_ETC / NETREC_RUN override the /etc/netrec and /run
# prefixes (see tools/nura/tests/test-runtime.sh).

# shellcheck disable=SC1091
. "${NETREC_ETC:-/etc/netrec}/netrec-common.sh"
# shellcheck disable=SC1091
. "${NETREC_ETC:-/etc/netrec}/netrec-devs.sh"
[ -r "${NETREC_RUN:-/run}/netrec.devs" ] && . "${NETREC_RUN:-/run}/netrec.devs"

_waited=0
while [ "$_waited" -lt "$NETREC_TIMEOUT" ]; do
    if netrec_is_online; then
        log "watchdog: online confirmed after ${_waited}s (ONLINE marker or wlan0 associated + IPv4 + sshd), disarmed"
        exit 0
    fi
    sleep 2
    _waited=$((_waited + 2))
done
if netrec_is_online; then
    log "watchdog: online confirmed after ${_waited}s (ONLINE marker or wlan0 associated + IPv4 + sshd), disarmed"
    exit 0
fi

log "WATCHDOG: no online signal (ONLINE marker or wlan0 associated + IPv4 + sshd) after ${NETREC_TIMEOUT}s -> FALLBACK TO ANDROID"
dump_dmesg
_misc=${DEV_MISC:-$NETREC_MISC_FALLBACK}
if [ -b "$_misc" ]; then
    log "watchdog: misc=$_misc bcb='$(read_bcb "$_misc")'"
    if write_bcb "$_misc" ""; then
        log "watchdog: misc BCB cleared (bootloader will pick normal boot)"
    else
        log "watchdog: writing misc BCB FAILED"
    fi
else
    log "watchdog: misc device '$_misc' missing - plain reboot (bootloader may re-enter recovery)"
fi
sync
sleep 1
log "watchdog: reboot -f"
_reboot_try=0
while :; do
    reboot -f
    _reboot_try=$((_reboot_try + 1))
    log "watchdog: reboot -f returned (try $_reboot_try), retrying in 3s"
    sleep 3
done
