#!/bin/sh
# netrec-ctl-slow.sh — host fixture with deliberately slow ctl commands.
#
# Used by tests/shell_flash_probe.c to prove R22 P1-13: every periodic ctl
# call (status 600 ms, images 800 ms, log-tail 300 ms, flash-status 400 ms)
# runs asynchronously, so backend_poll() itself stays fast and the LVGL loop
# keeps processing touch/key events.  Before R22 a single poll could block for
# >1.7 s on this fixture.
set -u
RUN="${NETREC_RUN:-/tmp/netrec}"
mkdir -p "$RUN" 2>/dev/null || true
FIX=$(cd "$(dirname "$0")" && pwd)
cmd="${1:-}"

case "$cmd" in
status)
    sleep 0.6
    printf 'mode=recovery\n'
    printf 'device=Xiaomi Mi 6 (sagit)\n'
    printf 'kernel=4.4.78-perf-g075c3f9\n'
    printf 'wifi=up\nssid=SlowAP\nip=192.168.2.240\ngateway=192.168.2.1\n'
    printf 'iface=wlan0\nwifi_signal=66\nssh_up=1\nadb_up=0\n'
    printf 'target_part=recovery\n'
    printf 'target_dev=/dev/disk/by-partlabel/recovery\n'
    printf 'flash_dryrun=1\n'
    ;;
images)
    sleep 0.8
    printf 'image|slow.img|8388608|-|/images/slow.img|1700000000\n'
    ;;
scan-images)
    sleep 0.8
    printf 'image|slow.img|8388608|-|/images/slow.img|1700000000\n'
    ;;
log-tail)
    sleep 0.3
    printf 'slow log line\n'
    ;;
flash-start)
    cp "$FIX/flash-status-running.txt" "$RUN/flash.state"
    ;;
flash-status)
    sleep 0.4
    if [ -f "$RUN/flash.state" ]; then
        cat "$RUN/flash.state"
    else
        cat "$FIX/flash-status-idle.txt"
    fi
    ;;
flash-cancel)
    cp "$FIX/flash-status-cancelled.txt" "$RUN/flash.state"
    cat "$FIX/flash-status-cancelled.txt"
    ;;
flash-clear)
    rm -f "$RUN/flash.state" 2>/dev/null
    ;;
*)
    exit 0
    ;;
esac
