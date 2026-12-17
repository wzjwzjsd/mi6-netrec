#!/bin/sh
# netrec-ctl-stub.sh — host-side fixture implementing just enough of the
# netrec-ctl.sh protocol to exercise backend_shell's Wi-Fi (R18) and flash
# (R22) code paths (tests/shell_wifi_probe.c, tests/shell_flash_probe.c).
# It is NOT used on the device.
#
# Protocol references: docs/gui-design.md §"Wi-Fi 页面" / R17 task.
set -u
RUN="${NETREC_RUN:-/tmp/netrec}"
mkdir -p "$RUN" 2>/dev/null || true
FIX=$(cd "$(dirname "$0")" && pwd)
cmd="${1:-}"
ssid="${2:-}"
sec="${3:-OPEN}"
psk="${4:-}"

# status / wifi-status both reflect the last wifi-connect state file, like
# the real ctl does via wpa_cli + ip addr.
wifi_kv() {
    st=""
    [ -f "$RUN/wifi.state" ] && st=$(cat "$RUN/wifi.state" 2>/dev/null)
    vssid=$(printf '%s\n' "$st" | sed -n 's/^ssid=//p')
    vip=$(printf '%s\n' "$st" | sed -n 's/^ip=//p')
    case "$st" in
    *state=connected*)   printf 'up|%s|%s' "$vssid" "$vip" ;;
    *state=connecting*)  printf 'connecting|%s|' "$vssid" ;;
    *)                   printf 'down||' ;;
    esac
}

case "$cmd" in
status)
    IFS='|' read -r wst wssid wip <<EOF
$(wifi_kv)
EOF
    printf 'mode=recovery\n'
    printf 'device=Xiaomi Mi 6 (sagit)\n'
    printf 'kernel=4.4.78-perf-g075c3f9\n'
    printf 'wifi=%s\n' "$wst"
    printf 'ssid=%s\n' "$wssid"
    printf 'ip=%s\n' "$wip"
    printf 'gateway=192.168.2.1\niface=wlan0\n'
    if [ "$wst" = "up" ]; then
        printf 'wifi_signal=79\n'
    else
    printf 'wifi_signal=-1\n'
    fi
    printf 'ssh_up=1\nadb_up=0\n'
    printf 'target_part=recovery\n'
    printf 'target_dev=/dev/disk/by-partlabel/recovery\n'
    printf 'flash_dryrun=1\n'
    printf 'rollback_available=1\nrollback_name=recovery-orig.img\n'
    ;;
images)
    cat "$FIX/images-list.txt" 2>/dev/null || :
    ;;
scan-images)
    cat "$FIX/images-list.txt" 2>/dev/null || :
    ;;
log-tail)
    printf 'stub: recovery environment online\n'
    printf 'stub: wlan0 associated\n'
    ;;
flash-start)
    # R22: ctls print "state=error\nerror=..." on stdout when starting fails
    if [ -n "${STUB_FLASH_START_FAIL:-}" ]; then
        cat "$FIX/flash-start-error-missing.stdout.txt" 2>/dev/null
        exit 1
    fi
    cp "$FIX/flash-status-running.txt" "$RUN/flash.state"
    ;;
flash-status)
    if [ -f "$RUN/flash.state" ]; then
        cat "$RUN/flash.state"
    else
        cat "$FIX/flash-status-idle.txt"
    fi
    ;;
flash-cancel)
    if [ -n "${STUB_FLASH_CANCEL_FAIL:-}" ]; then
        printf 'state=error\nerror=中止失败（stub）\n'
        exit 1
    fi
    cp "$FIX/flash-status-cancelled.txt" "$RUN/flash.state"
    cat "$FIX/flash-status-cancelled.txt"
    rm -f "$RUN/flash.pid" 2>/dev/null
    ;;
flash-clear)
    rm -f "$RUN/flash.state" "$RUN/flash.pid" 2>/dev/null
    ;;
reboot)
    if [ -n "${STUB_REBOOT_FAIL:-}" ]; then
        cat "$FIX/reboot-error-no-misc.stdout.txt" 2>/dev/null
        exit 1
    fi
    printf '%s\n' "${2:-system}" >"$RUN/reboot.called"
    ;;
rollback-start)
    if [ -n "${STUB_ROLLBACK_FAIL:-}" ]; then
        cat "$FIX/rollback-missing.stdout.txt" 2>/dev/null
        exit 1
    fi
    printf 'rollback_running=1\nrollback_done=0\nrollback_msg=回滚执行中\n'
    ;;
wifi-status)
    IFS='|' read -r wst wssid wip <<EOF
$(wifi_kv)
EOF
    if [ "$wst" = "up" ]; then
        printf 'wifi-status|connected=1|ssid=%s|ip=%s|gw=192.168.2.1|signal=79\n' \
            "$wssid" "$wip"
    else
        printf 'wifi-status|connected=0|ssid=|ip=|gw=|signal=\n'
    fi
    ;;
wifi-scan)
    printf 'state=scanning\ncount=0\n' >"$RUN/wifi.scan.state"
    sleep 0.2
    printf 'wifi|MyRouter-5G|-42|91|WPA2|5180|0\n'
    printf 'wifi|Xiaomi_5G|-55|79|WPA2|5745|0\n'
    printf 'wifi|MyRouter-2.4G|-61|71|OPEN|2437|1\n'
    printf 'wifi|Test AP Space|-70|50|WPA2|2412|0\n'
    printf 'wifi||-80|0||2437|0\n'
    printf 'wifi-scan|done|count=4\n'
    printf 'state=done\ncount=4\n' >"$RUN/wifi.scan.state"
    ;;
wifi-connect)
    if [ -n "${STUB_EMPTY_CONNECT_SSID:-}" ]; then
        # exercises wifi_apply_connect_state()'s empty-SSID path (R22 P2)
        printf 'state=connecting\nssid=\nerror=\nip=\n' >"$RUN/wifi.state"
    else
        printf 'state=connecting\nssid=%s\nerror=\nip=\n' "$ssid" >"$RUN/wifi.state"
    fi
    sleep "${STUB_CONNECT_DELAY:-0.3}"
    if [ "$psk" = "wrongpass" ]; then
        printf 'state=failed\nssid=%s\nerror=pre-shared key mismatch\nip=\n' \
            "$ssid" >"$RUN/wifi.state"
        printf 'wifi-connect|fail|error=pre-shared key mismatch\n'
    else
        printf 'state=connected\nssid=%s\nerror=\nip=192.168.2.50\n' \
            "$ssid" >"$RUN/wifi.state"
        printf 'wifi-connect|ok|ssid=%s|ip=192.168.2.50\n' "$ssid"
    fi
    ;;
wifi-disconnect)
    printf 'state=disconnected\nssid=\nerror=\nip=\n' >"$RUN/wifi.state"
    printf 'wifi-disconnect|ok\n'
    ;;
disconnect-state-for-tests)
    rm -f "$RUN/wifi.state"
    ;;
*)
    echo "stub: unknown command '$cmd'" >&2
    exit 1
    ;;
esac
