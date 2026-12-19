#!/bin/sh
# netrec-ctl-slow.sh — host fixture with deliberately slow ctl commands.
# Used to prove periodic ctl calls run asynchronously so backend_poll()
# stays fast and the LVGL loop keeps processing events.
set -u
RUN="${NETREC_RUN:-/tmp/netrec}"
mkdir -p "$RUN" 2>/dev/null || true
FIX=$(cd "$(dirname "$0")" && pwd)
cmd="${1:-}"
shift 2>/dev/null || true

case "$cmd" in
status)
    sleep 0.6
    printf 'mode=recovery\ndevice=Android 设备\nkernel=Linux 4.4.78 · aarch64\n'
    printf 'version=3.0\nbuild=2026-12-17\ngit=gui-v3\ngui_version=3.0\n'
    printf 'wifi=up\nssid=SlowAP\nip=192.168.2.240\ngateway=192.168.2.1\n'
    printf 'iface=wlan0\nwifi_signal=66\nssh_up=1\nssh_ports=22 2222\nssh_port=22\n'
    printf 'SSH_CODE=314159\nweb_up=1\nweb_port=8080\ntarget_part=recovery\n'
    printf 'target_dev=/dev/disk/by-partlabel/recovery\nflash_dryrun=1\n'
    printf 'lock=idle\nlock_owner=\nlock_op=\nlock_opid=\nlock_message=\n'
    printf 'images_count=1\nbackups_count=1\nstock_backup=0\n'
    ;;
images|scan-images)
    sleep 0.8
    printf 'image|slow.img|8388608|-|/images/slow.img|1700000000\n'
    ;;
backup-list)
    sleep 0.2
    printf 'backup|slow-bk.img|recovery|67108864|-|1700000000|stock=0|source=/cache/backups/slow-bk.img\n'
    ;;
ui-prefs)
    sleep 0.1
    printf 'theme=dark\nlang=zh\n'
    ;;
log-read)
    sleep 0.3
    printf 'slow log line\n'
    ;;
dmesg-summary)
    sleep 0.1
    printf 'slow dmesg line\n'
    ;;
flash-start)
    sed "s/^dryrun=.*/dryrun=1/" "$FIX/flash-status-running.txt" >"$RUN/flash.state"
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
