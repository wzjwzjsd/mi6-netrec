#!/bin/sh
# Nura netrec recovery — safety watchdog.
#
# Armed by /init at boot. If wlan0 + static IP + sshd are not confirmed within
# NETREC_TIMEOUT seconds (default 150), clear the Android BCB in the misc
# partition (first 4 KiB, /dev/sda9 on sagit) and force-reboot into Android.
# This is the recovery loop escape hatch for the "no USB, no fastboot" device:
# a bad recovery image must never leave the phone unusable/unreachable.

# shellcheck disable=SC1091
. /etc/netrec/netrec-common.sh
# shellcheck disable=SC1091
. /etc/netrec/netrec-devs.sh
[ -r /run/netrec.devs ] && . /run/netrec.devs

_waited=0
while [ "$_waited" -lt "$NETREC_TIMEOUT" ]; do
    if [ -f "$ONLINE" ]; then
        log "watchdog: online confirmed after ${_waited}s, disarmed"
        exit 0
    fi
    sleep 2
    _waited=$((_waited + 2))
done
[ -f "$ONLINE" ] && exit 0

log "WATCHDOG: no wlan0+IP+sshd after ${NETREC_TIMEOUT}s -> FALLBACK TO ANDROID"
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
