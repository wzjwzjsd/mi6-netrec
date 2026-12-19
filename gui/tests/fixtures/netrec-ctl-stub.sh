#!/bin/sh
# netrec-ctl-stub.sh — host-side fixture implementing the v3 netrec-ctl.sh
# protocol for tests/shell_wifi_probe.c and tests/shell_flash_probe.c.
# It is NOT used on the device.
set -u
RUN="${NETREC_RUN:-/tmp/netrec}"
mkdir -p "$RUN" 2>/dev/null || true
FIX=$(cd "$(dirname "$0")" && pwd)
cmd="${1:-}"
shift 2>/dev/null || true

# status / wifi-status reflect the last wifi state file, like the real ctl.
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

print_lock_busy() {
    printf 'ok=0\nerror=lock-busy\nlock=flash\nowner=web\nop=flash\nopid=op-web-flash\nlock_owner=web\nlock_op=flash\nmessage=网页端正在刷写，请稍候\n'
}

case "$cmd" in
status)
    IFS='|' read -r wst wssid wip <<EOW
$(wifi_kv)
EOW
    printf 'mode=recovery\n'
    printf 'device=Android 设备\n'
    printf 'kernel=Linux 4.4.78 · aarch64\n'
    printf 'version=3.0\nbuild=2026-12-17\ngit=gui-v3\ngui_version=3.0\n'
    printf 'target_part=recovery\n'
    printf 'target_dev=/dev/disk/by-partlabel/recovery\n'
    printf 'images_dir=/cache/images\nbackup_dir=/cache/backups\n'
    printf 'scripts_dir=/usr/share/netrec\n'
    printf 'log_file=/tmp/netrec.log\nconfig_file=/etc/netrec/netrec.conf\n'
    printf 'wifi=%s\n' "$wst"
    printf 'ssid=%s\n' "$wssid"
    printf 'ip=%s\n' "$wip"
    printf 'gateway=192.168.2.1\niface=wlan0\n'
    if [ "$wst" = "up" ]; then
        printf 'wifi_signal=79\n'
    else
        printf 'wifi_signal=-1\n'
    fi
    printf 'ssh_up=1\nssh_ports=22 2222\nssh_port=22\nSSH_CODE=314159\n'
    printf 'web_up=1\nweb_port=8080\n'
    printf 'flash_dryrun=1\nuptime=1234\n'
    printf 'free_space=2147483648\ncache_free=1932735283\n'
    printf 'images_count=2\nbackups_count=2\n'
    if [ -n "${STUB_LOCK_BUSY:-}" ]; then
        printf 'lock=flash\nlock_owner=web\nlock_op=flash\nlock_opid=op-web-flash\n'
        printf 'lock_message=网页端正在刷写，请稍候\n'
    else
        printf 'lock=idle\nlock_owner=\nlock_op=\nlock_opid=\nlock_message=\n'
    fi
    printf 'stock_backup=1\nstock_backup_name=recovery-orig.img\n'
    printf 'stock_backup_md5=6d4f8a2c1e9b7d3f5a0c2e4b6d8f1a3c\n'
    printf 'stock_backup_source=cache\n'
    printf 'rollback_available=1\nrollback_name=recovery-orig.img\n'
    printf 'rollback_md5=6d4f8a2c1e9b7d3f5a0c2e4b6d8f1a3c\n'
    printf 'rollback_running=0\nrollback_done=0\nrollback_msg=\n'
    ;;
images|scan-images)
    cat "$FIX/images-list.txt" 2>/dev/null || :
    ;;
image-check)
    name="${1:-}"; target="${2:-}"
    case "$target" in boot|recovery|system) ;; *)
        printf 'ok=0\nname=%s\nsize=\nmd5=\ntarget=%s\npart_size=\npart_dev=\nbootimg=\nrisk=\nerror=bad-target\n' "$name" "$target"
        exit 1 ;;
    esac
    if [ "$name" != "test-recovery.img" ] && [ "$name" != "netrec-nura-r22.img" ]; then
        printf 'ok=0\nname=%s\nsize=\nmd5=\ntarget=%s\npart_size=\npart_dev=\nbootimg=na\nrisk=low\nerror=not-found\n' "$name" "$target"
        exit 1
    fi
    printf 'ok=1\nname=%s\nsize=8388608\nmd5=0123456789abcdef0123456789abcdef\n' "$name"
    printf 'target=%s\npart_size=67108864\npart_dev=/dev/block/by-name/%s\nbootimg=1\nrisk=low\nerror=\n' "$target" "$target"
    ;;
image-delete)
    name="${1:-}"
    if [ -n "${STUB_LOCK_BUSY:-}" ]; then print_lock_busy; exit 1; fi
    case "$name" in
        */*|"") printf 'name=%s\nok=0\nerror=bad-name\n' "$name"; exit 1 ;;
        missing.img) printf 'name=%s\nok=0\nerror=not-found\n' "$name"; exit 1 ;;
    esac
    printf 'name=%s\nok=1\n' "$name"
    ;;
flash-start)
    img="${1:-}"; target="${2:-recovery}"
    dry=1; confirm=0; danger=0; owner=gui
    for a in "$@"; do
        case "$a" in
            dryrun=*) dry="${a#*=}" ;;
            confirm=*) confirm="${a#*=}" ;;
            danger_ack=*) danger="${a#*=}" ;;
            owner=*) owner="${a#*=}" ;;
        esac
    done
    if [ -n "${STUB_FLASH_START_FAIL:-}" ]; then
        cp "$FIX/flash-status-error-dryrun.txt" "$RUN/flash.state"
        cat "$FIX/flash-start-error-missing.stdout.txt" 2>/dev/null
        exit 1
    fi
    if [ "$dry" != "1" ] && [ "$confirm" != "1" ]; then
        printf 'state=error\nerror=confirm-required\nmessage=正式刷写需要 confirm=1\n'
        exit 1
    fi
    if [ "$dry" != "1" ] && [ "$target" = "system" ] && [ "$danger" != "1" ]; then
        printf 'state=error\nerror=danger-ack-required\nmessage=写入 system 分区需要 danger_ack=1\n'
        exit 1
    fi
    if [ -n "${STUB_LOCK_BUSY:-}" ]; then print_lock_busy; exit 1; fi
    sed "s/^dryrun=.*/dryrun=$dry/" "$FIX/flash-status-running.txt" >"$RUN/flash.state"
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
        printf 'state=error\npercent=50\nwritten=4194304\ntotal=8388608\nspeed=0\nimage=test-recovery.img\ntarget=recovery\ndryrun=1\nphase=cancelled\nerror=中止失败（stub）\nerror_token=io-error\nmessage=中止失败（stub）\n' >"$RUN/flash.state"
        printf 'state=error\nerror=io-error\nmessage=中止失败（stub）\n'
        exit 1
    fi
    cp "$FIX/flash-status-cancelled.txt" "$RUN/flash.state"
    cat "$FIX/flash-status-cancelled.txt"
    ;;
flash-clear)
    rm -f "$RUN/flash.state" "$RUN/flash.pid" 2>/dev/null
    ;;
backup-list)
    printf 'backup|recovery-orig.img|recovery|67108864|6d4f8a2c1e9b7d3f5a0c2e4b6d8f1a3c|1700000000|stock=1|source=/cache/backups/recovery-orig.img\n'
    printf 'backup|boot-20261216.img|boot|33554432|11223344556677889900aabbccddeeff|1700000200|stock=0|source=/cache/backups/boot-20261216.img\n'
    ;;
backup-start)
    part="${1:-recovery}"; mode="${2:-cache}"; name=""; overwrite=0; owner=gui
    shift 2>/dev/null || true
    for a in "$@"; do
        case "$a" in
            name=*) name="${a#*=}" ;;
            overwrite=*) overwrite="${a#*=}" ;;
            owner=*) owner="${a#*=}" ;;
        esac
    done
    [ -n "$name" ] || name="${part}-20261217.img"
    if [ -n "${STUB_LOCK_BUSY:-}" ]; then print_lock_busy; exit 1; fi
    if [ "$mode" = "cache" ] && [ "$part" = "system" ]; then
        printf 'ok=0\nerror=stream-only\nmessage=system 分区请直接保存到电脑\n'
        exit 1
    fi
    if [ "$mode" = "stream" ]; then
        now=$(date +%s); exp=$((now + 300))
        printf 'ok=1\nstate=offer\nopid=op-stream1\npartition=%s\ndest=stream\nname=%s\n' "$part" "$name"
        printf 'token=tok1234567890abcdef\n'
        printf 'url=http://192.168.2.240:8080/api/backups/stream?token=tok1234567890abcdef\n'
        printf 'expires=%s\nexpires_in=300\ntotal=67108864\nowner=%s\n' "$exp" "$owner"
        printf 'message=请在电脑网页端接收\n'
        printf 'state=offer\npercent=0\nwritten=0\ntotal=67108864\nspeed=0\n' >"$RUN/backup.state"
        printf 'partition=%s\nname=%s\ndest=stream\nphase=offer\nerror=\nmessage=请在电脑网页端接收\n' "$part" "$name" >>"$RUN/backup.state"
        printf 'opid=op-stream1\nowner=%s\ntoken=tok1234567890abcdef\nexpires_at=%s\nexpires_in=300\n' "$owner" "$exp" >>"$RUN/backup.state"
        printf 'url=http://192.168.2.240:8080/api/backups/stream?token=tok1234567890abcdef\n' >>"$RUN/backup.state"
        exit 0
    fi
    if [ -n "${STUB_BACKUP_EXISTS:-}" ] && [ "$overwrite" != "1" ]; then
        printf 'ok=0\nerror=exists\nmessage=备份文件已存在\n'
        exit 1
    fi
    printf 'ok=1\nstate=running\nopid=op-bk1\npartition=%s\ndest=cache\nname=%s\ntotal=67108864\nowner=%s\n' "$part" "$name" "$owner"
    printf 'state=running\npercent=50\nwritten=33554432\ntotal=67108864\nspeed=16777216\npartition=%s\nname=%s\ndest=cache\nmd5=\nphase=write\nerror=\nmessage=正在备份\nopid=op-bk1\nowner=%s\ntoken=\nexpires_at=\nexpires_in=0\nurl=\n' "$part" "$name" "$owner" >"$RUN/backup.state"
    ;;
backup-status)
    if [ -f "$RUN/backup.state" ]; then
        cat "$RUN/backup.state"
    else
        printf 'state=idle\npercent=0\nwritten=0\ntotal=0\nspeed=0\npartition=\nname=\ndest=\nmd5=\nphase=\nerror=\nmessage=\nopid=\nowner=\ntoken=\nexpires_at=\nexpires_in=0\nurl=\n'
    fi
    ;;
backup-cancel)
    printf 'state=cancelled\npercent=50\nwritten=33554432\ntotal=67108864\nspeed=0\npartition=recovery\nname=recovery-20261217.img\ndest=cache\nmd5=\nphase=cancelled\nerror=\nmessage=已取消（未完成）\nopid=op-bk1\nowner=gui\ntoken=\nexpires_at=\nexpires_in=0\nurl=\n' >"$RUN/backup.state"
    cat "$RUN/backup.state"
    ;;
backup-delete)
    name="${1:-}"
    if [ -n "${STUB_LOCK_BUSY:-}" ]; then print_lock_busy; exit 1; fi
    case "$name" in */*|"") printf 'ok=0\nerror=bad-name\n'; exit 1 ;; esac
    printf 'name=%s\nok=1\n' "$name"
    ;;
restore-check)
    name="${1:-}"; part="${2:-recovery}"
    case "$part" in boot|recovery|system) ;; *)
        printf 'ok=0\nname=%s\nsize=\nmd5=\npartition=%s\npart_size=\npart_dev=\nstock=0\nsource=\nrisk=\ndanger_required=0\nerror=bad-target\n' "$name" "$part"
        exit 1 ;;
    esac
    if [ "$name" != "recovery-orig.img" ] && [ "$name" != "boot-20261216.img" ]; then
        printf 'ok=0\nname=%s\nsize=\nmd5=\npartition=%s\npart_size=\npart_dev=\nstock=0\nsource=\nrisk=\ndanger_required=0\nerror=not-found\n' "$name" "$part"
        exit 1
    fi
    stock=0; [ "$name" = "recovery-orig.img" ] && stock=1
    danger=0; [ "$part" = "system" ] && danger=1
    printf 'ok=1\nname=%s\nsize=67108864\nmd5=6d4f8a2c1e9b7d3f5a0c2e4b6d8f1a3c\n' "$name"
    printf 'partition=%s\npart_size=67108864\npart_dev=/dev/block/by-name/%s\nstock=%s\n' "$part" "$part" "$stock"
    printf 'source=/cache/backups/%s\nrisk=low\ndanger_required=%s\nerror=\n' "$name" "$danger"
    ;;
restore-start)
    name="${1:-}"; part="${2:-recovery}"; confirm=0; danger=0; owner=gui
    for a in "$@"; do
        case "$a" in
            confirm=*) confirm="${a#*=}" ;;
            danger_ack=*) danger="${a#*=}" ;;
            owner=*) owner="${a#*=}" ;;
        esac
    done
    if [ "$confirm" != "1" ]; then
        printf 'ok=0\nerror=confirm-required\nmessage=恢复需要 confirm=1\n'; exit 1
    fi
    if [ "$part" = "system" ] && [ "$danger" != "1" ]; then
        printf 'ok=0\nerror=danger-ack-required\nmessage=恢复 system 分区需要 danger_ack=1\n'; exit 1
    fi
    if [ -n "${STUB_LOCK_BUSY:-}" ]; then print_lock_busy; exit 1; fi
    printf 'ok=1\nstate=running\nopid=op-rs1\nname=%s\npartition=%s\ntotal=67108864\nowner=%s\n' "$name" "$part" "$owner"
    printf 'state=running\npercent=50\nwritten=33554432\ntotal=67108864\nspeed=18454937\nname=%s\npartition=%s\nphase=write\nverify_md5=\nmd5=6d4f8a2c1e9b7d3f5a0c2e4b6d8f1a3c\nerror=\nmessage=恢复中\nopid=op-rs1\nowner=%s\n' "$name" "$part" "$owner" >"$RUN/restore.state"
    ;;
restore-status)
    if [ -f "$RUN/restore.state" ]; then
        cat "$RUN/restore.state"
    else
        printf 'state=idle\npercent=0\nwritten=0\ntotal=0\nspeed=0\nname=\npartition=\nphase=\nverify_md5=\nerror=\nmessage=\n'
    fi
    ;;
restore-cancel)
    printf 'state=cancelled\npercent=50\nwritten=33554432\ntotal=67108864\nspeed=0\nname=recovery-orig.img\npartition=recovery\nphase=cancelled\nverify_md5=\nmd5=6d4f8a2c1e9b7d3f5a0c2e4b6d8f1a3c\nerror=\nmessage=已取消（未完成）\nopid=op-rs1\nowner=gui\n' >"$RUN/restore.state"
    cat "$RUN/restore.state"
    ;;
reboot)
    if [ -n "${STUB_REBOOT_FAIL:-}" ]; then
        cat "$FIX/reboot-error-no-misc.stdout.txt" 2>/dev/null
        exit 1
    fi
    printf '%s\n' "${1:-system}" >"$RUN/reboot.called"
    ;;
rollback-start)
    if [ -n "${STUB_ROLLBACK_FAIL:-}" ]; then
        cat "$FIX/rollback-missing.stdout.txt" 2>/dev/null
        exit 1
    fi
    printf 'rollback_running=1\nrollback_done=0\nrollback_msg=回滚执行中\n'
    ;;
log-list)
    printf 'log|netrec|/tmp/netrec.log|1200|12\n'
    printf 'log|gui|/cache/nura-gui.log|300|3\n'
    ;;
log-read)
    printf '[14:04:51] netrec: recovery environment ready\n'
    printf '[14:04:52] netrec: wlan0 associated\n'
    ;;
dmesg-summary)
    printf 'ath10k: firmware ready\n'
    printf 'wlan0: link up\n'
    ;;
ui-prefs)
    printf 'theme=%s\nlang=%s\n' "${STUB_THEME:-dark}" "${STUB_LANG:-zh}"
    ;;
ui-prefs-set)
    if [ -n "${STUB_PREFS_FAIL:-}" ]; then
        printf 'error=bad-value\n'
        exit 1
    fi
    theme=""; lang=""
    for a in "$@"; do
        case "$a" in theme=*) theme="${a#*=}" ;; lang=*) lang="${a#*=}" ;; esac
    done
    [ -n "$theme" ] || theme="${STUB_THEME:-dark}"
    [ -n "$lang" ] || lang="${STUB_LANG:-zh}"
    printf 'ok=1\ntheme=%s\nlang=%s\n' "$theme" "$lang"
    ;;
wifi-status)
    IFS='|' read -r wst wssid wip <<EOW
$(wifi_kv)
EOW
    if [ "$wst" = "up" ]; then
        printf 'wifi-status|connected=1|ssid=%s|ip=%s|gw=192.168.2.1|signal=79\n' "$wssid" "$wip"
    else
        printf 'wifi-status|connected=0|ssid=|ip=|gw=|signal=\n'
    fi
    ;;
wifi-scan)
    printf 'state=scanning\ncount=0\n' >"$RUN/wifi.scan.state"
    sleep 0.2
    printf 'wifi|HomeNet-5G|-42|91|WPA2|5180|0\n'
    printf 'wifi|OfficeNet|-55|79|WPA2|5745|0\n'
    printf 'wifi|HomeNet-2.4G|-61|71|OPEN|2437|1\n'
    printf 'wifi|Test AP Space|-70|50|WPA2|2412|0\n'
    printf 'wifi||-80|0||2437|0\n'
    printf 'wifi-scan|done|count=4\n'
    printf 'state=done\ncount=4\n' >"$RUN/wifi.scan.state"
    ;;
wifi-connect)
    ssid="${1:-}"; sec="${2:-OPEN}"; psk="${3:-}"
    cur=""
    if [ -f "$RUN/wifi.state" ] && grep -q '^state=connected' "$RUN/wifi.state" 2>/dev/null; then
        cur=$(sed -n 's/^ssid=//p' "$RUN/wifi.state")
    fi
    if [ -n "${STUB_EMPTY_CONNECT_SSID:-}" ]; then
        printf 'state=connecting\nssid=\nerror=\nip=\n' >"$RUN/wifi.state"
    else
        printf 'state=connecting\nssid=%s\nerror=\nip=\n' "$ssid" >"$RUN/wifi.state"
    fi
    sleep "${STUB_CONNECT_DELAY:-0.3}"
    if [ "$psk" = "wrongpass" ]; then
        printf 'state=failed\nssid=%s\nerror=bad-psk\nip=\n' "$ssid" >"$RUN/wifi.state"
        printf 'wifi-connect|fail|error=bad-psk|owner=|op=|message=密码错误，请重新输入\n'
    elif [ "$ssid" = "$cur" ]; then
        printf 'state=connected\nssid=%s\nerror=\nip=192.168.2.50\n' "$ssid" >"$RUN/wifi.state"
        printf 'wifi-connect|ok|ssid=%s|ip=192.168.2.50\n' "$ssid"
    else
        printf 'wifi-connect|ok|reboot=1\n'
        (
            sleep "${STUB_REBOOT_DELAY:-0.5}"
            printf 'state=connected\nssid=%s\nerror=\nip=192.168.2.50\n' "$ssid" >"$RUN/wifi.state"
        ) >/dev/null 2>&1 &
    fi
    ;;
wifi-disconnect)
    printf 'state=disconnected\nssid=\nerror=\nip=\n' >"$RUN/wifi.state"
    printf 'wifi-disconnect|ok|reboot=1\n'
    (
        sleep "${STUB_REBOOT_DELAY:-0.5}"
        printf 'state=connected\nssid=HomeNet-2.4G\nerror=\nip=192.168.2.50\n' >"$RUN/wifi.state"
    ) >/dev/null 2>&1 &
    ;;
*)
    echo "stub: unknown command '$cmd'" >&2
    exit 1
    ;;
esac
