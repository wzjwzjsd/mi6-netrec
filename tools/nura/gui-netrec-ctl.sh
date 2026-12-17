#!/bin/sh
# netrec-ctl.sh — the only bridge between the touch GUI and the recovery
# environment.  The GUI (backend "shell") only runs this script and parses its
# key=value output, so all knowledge about partitions / interfaces / scripts
# stays here and the GUI keeps working with the hybrid TWRP recovery or a
# distro initramfs (only the config differs).
#
# Protocol (stable, all values plain text):
#   netrec-ctl.sh status            -> key=value lines (see status below)
#   netrec-ctl.sh images            -> "image|<name>|<size>|<md5|->|<path>|<mtime>"
#   netrec-ctl.sh scan-images       -> drop md5 cache, then print the image list
#   netrec-ctl.sh flash-start <img> -> starts write, progress in $RUN/flash.state;
#                                      on failure prints "state=error" + "error=..."
#                                      and exits non-zero (R22 P1-12)
#   netrec-ctl.sh flash-status      -> state/percent/written/total/speed/image/
#                                      dryrun/message/error (R22 P0-1 canonical keys)
#   netrec-ctl.sh flash-cancel      -> abort running write; sets state=cancelled
#                                      and prints the new state (R22 P1-8)
#   netrec-ctl.sh flash-clear       -> reset flash state
#   netrec-ctl.sh rollback-start    -> write the recovery backup back
#   netrec-ctl.sh reboot system|recovery
#                                      recovery: resolve misc (DEV_MISC ->
#                                      MISC_PART_DEV -> MISC_PART -> scan),
#                                      write+verify the BCB, exit non-zero on
#                                      failure (R22 P1-14)
#   netrec-ctl.sh wifi-reconnect | ssh-start | adb-start
#   netrec-ctl.sh log-tail [n]      -> raw log lines
#
# Wi-Fi scan/connect (R17, implementation in netrec-wifi.sh):
#   netrec-ctl.sh wifi-scan         -> "wifi|<ssid>|<dbm>|<pct>|<security>|<freq>|<connected>"
#                                      ... + "wifi-scan|done|count=<N>" (or
#                                      "wifi-scan|fail|error=<token>"); writes
#                                      $RUN/wifi.scan.state (state/count/error)
#   netrec-ctl.sh wifi-status       -> "wifi-status|connected=0|1|ssid=..|ip=..|gw=..|signal=<pct>"
#   netrec-ctl.sh wifi-connect <ssid> <security> [psk]
#                                   -> R28: pass-through to netrec-wifi.sh.
#                                      Same SSID: immediate ok with ssid/ip.
#                                      Different SSID: saves the profile, writes
#                                      misc boot-recovery and reboots recovery;
#                                      prints "wifi-connect|ok|reboot=1".
#                                      Errors: "wifi-connect|fail|error=<token>".
#                                      $RUN/wifi.state carries the state.
#   netrec-ctl.sh wifi-disconnect   -> removes the profile + reboot (R28),
#                                      prints "wifi-disconnect|ok|reboot=1"
# security is one of OPEN WEP WPA WPA2 WPA2/WPA3 WPA3.  See docs/wifi-gui.md.
#
# Safety: FLASH_DRYRUN=1 by default (progress is simulated, no device writes).
# Set FLASH_DRYRUN=0 in /etc/netrec/netrec.conf only after the image and target
# partition have been verified (see docs/gui-design.md).
#
# POSIX sh / busybox ash compatible.  Test hooks: NETREC_ROOT=<dir> prefixes
# every file access for host-side smoke tests.
set -u

ROOT="${NETREC_ROOT:-}"
RUN="${NETREC_RUN:-/tmp/netrec}"
CONF="${NETREC_CONF:-$ROOT/etc/netrec/netrec.conf}"

CTL_LOG="$RUN/netrec-ctl.log"
FLASH_STATE="$RUN/flash.state"
FLASH_PID="$RUN/flash.pid"
ROLLBACK_STATE="$RUN/rollback.state"
MD5_CACHE="$RUN/md5.cache"

mkdir -p "$RUN" 2>/dev/null || true

# ---------------------------------------------------------------------------
# defaults (override in the config file)
# ---------------------------------------------------------------------------
MODE=""
DEVICE="Xiaomi Mi 6 (sagit)"
TARGET_PART="recovery"
TARGET_PART_DEV=""
IMAGES_DIRS="/images /cache/images"
SCRIPTS_DIR="/usr/share/netrec"
LOG_FILE="/tmp/netrec.log"
IFACE="wlan0"
SSID=""
STATIC_IP=""
GATEWAY=""
NETMASK="255.255.255.0"
SSH_PORT=22
ADB_PORT=5555
ROLLBACK_IMG="/images/recovery-orig.img"
FLASH_DRYRUN=1
ROLLBACK_EXECUTE=0
HOOK_WIFI="$SCRIPTS_DIR/wifi-start.sh"
HOOK_SSH="$SCRIPTS_DIR/ssh-start.sh"
HOOK_ADB="$SCRIPTS_DIR/adb-start.sh"
HOOK_ROLLBACK="$SCRIPTS_DIR/rollback.sh"
MISC_PART=""
MISC_PART_DEV=""
MISC_PART_SECTORS=8192   # misc is the 4 MiB (8192 * 512 B) partition on sagit
CFG_FILE_DISPLAY="$CONF"

if [ -f "$CONF" ]; then
    # shellcheck disable=SC1090
    . "$CONF"
fi

log() { printf '%s\n' "$*" >>"$CTL_LOG" 2>/dev/null; }
have() { command -v "$1" >/dev/null 2>&1; }
rpath() { printf '%s%s' "$ROOT" "$1"; }

# ---------------------------------------------------------------------------
# Wi-Fi backend (R17): scan/connect/disconnect/status live in netrec-wifi.sh
# (installed as /etc/netrec/netrec-wifi.sh).  This bridge only maps the GUI
# subcommands to it and keeps the line protocol stable; the state dir is the
# same $RUN the GUI already polls for flash.state.
# ---------------------------------------------------------------------------
WIFI_BACKEND=0
WIFI_LIB="${NETREC_WIFI_LIB:-}"
if [ -z "$WIFI_LIB" ]; then
    for _cand in "$(rpath /etc/netrec/netrec-wifi.sh)" \
                 "$(dirname "$0")/netrec-wifi.sh" \
                 "$(rpath /usr/share/netrec/netrec-wifi.sh)"; do
        if [ -r "$_cand" ]; then
            WIFI_LIB=$_cand
            break
        fi
    done
fi
if [ -r "$WIFI_LIB" ]; then
    WIFI_RUN="$RUN"
    WIFI_IFACE="$IFACE"
    NETREC_CONF="$CONF"
    export WIFI_RUN WIFI_IFACE NETREC_CONF
    # shellcheck disable=SC1090
    . "$WIFI_LIB"
    WIFI_BACKEND=1
fi

detect_mode() {
    if [ -n "$MODE" ]; then
        printf '%s' "$MODE"
    elif [ -f "$(rpath /etc/alpine-release)" ]; then
        printf 'distro'
    elif [ -f "$(rpath /sbin/recovery)" ] || [ -f "$(rpath /init.rc)" ]; then
        printf 'recovery'
    else
        printf 'recovery'
    fi
}

resolve_target_dev() {
    if [ -n "$TARGET_PART_DEV" ] && [ -e "$TARGET_PART_DEV" ]; then
        printf '%s' "$TARGET_PART_DEV"
        return 0
    fi
    for p in "$(rpath /dev/disk/by-partlabel/$TARGET_PART)" \
             "$(rpath /dev/block/by-name/$TARGET_PART)" \
             "$(rpath /dev/block/bootdevice/by-name/$TARGET_PART)"; do
        if [ -e "$p" ]; then
            printf '%s' "$p"
            return 0
        fi
    done
    printf '%s' "$(rpath /dev/block/by-name/$TARGET_PART)"
}

# ---------------------------------------------------------------------------
# network state
# ---------------------------------------------------------------------------
iface_ip() {
    _ip=""
    if have ip; then
        _ip=$(ip -4 addr show dev "$1" 2>/dev/null |
              awk '/inet /{print $2; exit}' | cut -d/ -f1)
    fi
    if [ -z "$_ip" ] && have ifconfig; then
        _ip=$(ifconfig "$1" 2>/dev/null | awk '/inet /{print $2; exit}')
    fi
    printf '%s' "$_ip"
}

iface_gateway() {
    if have ip; then
        ip route show default 2>/dev/null | awk '/default/{print $3; exit}'
    fi
}

wifi_state() {
    if [ ! -e "$(rpath /sys/class/net/$IFACE)" ]; then
        printf 'down'
        return
    fi
    _ip=$(iface_ip "$IFACE")
    if [ -n "$_ip" ]; then
        printf 'up'
        return
    fi
    _oper=$(cat "$(rpath /sys/class/net/$IFACE/operstate)" 2>/dev/null)
    if [ "$_oper" = "up" ]; then
        printf 'connecting'
    else
        printf 'down'
    fi
}

wifi_ssid() {
    _ssid=""
    if have iw && [ -n "$IFACE" ]; then
        _ssid=$(iw dev "$IFACE" link 2>/dev/null | sed -n 's/^[[:space:]]*SSID: //p')
    fi
    [ -z "$_ssid" ] && _ssid="$SSID"
    printf '%s' "$_ssid"
}

wifi_signal() {
    _sig=""
    if have iw; then
        _dbm=$(iw dev "$IFACE" link 2>/dev/null |
               sed -n 's/.*signal: \(-\{0,1\}[0-9][0-9]*\) dBm.*/\1/p' | head -1)
        if [ -n "$_dbm" ]; then
            _sig=$(awk -v d="$_dbm" 'BEGIN{
                p = 2 * (d + 100);
                if (p < 0) p = 0;
                if (p > 100) p = 100;
                printf "%d", p
            }')
        fi
    fi
    if [ -z "$_sig" ]; then
        printf -- '-1'
    else
        printf '%s' "$_sig"
    fi
}

port_listen() { # $1 = port (decimal)
    _hex=$(printf '%04X' "$1" 2>/dev/null) || return 1
    for f in "$(rpath /proc/net/tcp)" "$(rpath /proc/net/tcp6)"; do
        [ -r "$f" ] || continue
        if awk -v p=":$_hex" '$2 ~ p && $4 == "0A" {found=1} END{exit !found}' "$f" 2>/dev/null; then
            return 0
        fi
    done
    return 1
}

# R19: per-boot 6-digit SSH login code, published by /etc/netrec/netrec-ssh.sh.
# Source of truth is /cache/nura-ssh-code.txt (survives the ramfs /run); the
# /run marker is the fallback when the cache partition is not mounted.
ssh_code_read() {
    for _f in "$(rpath /cache/nura-ssh-code.txt)" "$RUN/netrec.ssh.done"; do
        [ -r "$_f" ] || continue
        case "$_f" in
            */netrec.ssh.done)
                _c=$(sed -n 's/^SSH_CODE=//p' "$_f" 2>/dev/null | head -n 1 | tr -d ' \r\n')
                ;;
            *)
                _c=$(tr -d ' \t\r\n' <"$_f" 2>/dev/null)
                ;;
        esac
        case "$_c" in
            [0-9][0-9][0-9][0-9][0-9][0-9])
                printf '%s' "$_c"
                return 0
                ;;
        esac
    done
    printf ''
    return 0
}

uptime_s() {
    if [ -r "$(rpath /proc/uptime)" ]; then
        cut -d. -f1 <"$(rpath /proc/uptime)" 2>/dev/null
    else
        printf '0'
    fi
}

# ---------------------------------------------------------------------------
# status
# ---------------------------------------------------------------------------
cmd_status() {
    _mode=$(detect_mode)
    _target=$(resolve_target_dev)
    _wifi=$(wifi_state)
    _ssid=$(wifi_ssid)
    _ip=$(iface_ip "$IFACE")
    _gw=$(iface_gateway)
    [ -z "$_gw" ] && _gw="$GATEWAY"
    _sig=$(wifi_signal)
    _ssh=0; port_listen "$SSH_PORT" && _ssh=1
    _adb=0; port_listen "$ADB_PORT" && _adb=1
    _rb_avail=0
    if [ -f "$(rpath "$ROLLBACK_IMG")" ] || [ -f "$ROLLBACK_IMG" ]; then
        _rb_avail=1
    fi
    _rb_md5=""
    if [ -f "$MD5_CACHE" ] && [ "$_rb_avail" = "1" ]; then
        _rb_md5=$(grep -F "$ROLLBACK_IMG|" "$MD5_CACHE" 2>/dev/null | head -1 | cut -d'|' -f4)
    fi
    _free=""
    for d in $IMAGES_DIRS; do
        if [ -d "$(rpath "$d")" ]; then
            _free=$(df -Pk "$(rpath "$d")" 2>/dev/null | awk 'NR==2{printf "%d", $4 * 1024}')
            break
        fi
    done
    _images_dir=$IMAGES_DIRS
    for d in $IMAGES_DIRS; do
        if [ -d "$(rpath "$d")" ]; then
            _images_dir="$d"
            break
        fi
    done

    printf 'mode=%s\n' "$_mode"
    printf 'device=%s\n' "$DEVICE"
    printf 'kernel=%s\n' "$(uname -r 2>/dev/null)"
    printf 'target_part=%s\n' "$TARGET_PART"
    printf 'target_dev=%s\n' "$_target"
    printf 'images_dir=%s\n' "$_images_dir"
    printf 'scripts_dir=%s\n' "$SCRIPTS_DIR"
    printf 'log_file=%s\n' "$LOG_FILE"
    printf 'config_file=%s\n' "$CFG_FILE_DISPLAY"
    printf 'wifi=%s\n' "$_wifi"
    printf 'ssid=%s\n' "$_ssid"
    printf 'ip=%s\n' "$_ip"
    printf 'gateway=%s\n' "$_gw"
    printf 'iface=%s\n' "$IFACE"
    printf 'wifi_signal=%s\n' "$_sig"
    printf 'ssh_up=%s\n' "$_ssh"
    printf 'SSH_CODE=%s\n' "$(ssh_code_read)"
    printf 'adb_up=%s\n' "$_adb"
    printf 'flash_dryrun=%s\n' "$FLASH_DRYRUN"
    printf 'ssh_port=%s\n' "$SSH_PORT"
    printf 'adb_port=%s\n' "$ADB_PORT"
    printf 'cfg_ssid=%s\n' "$SSID"
    printf 'cfg_ip=%s\n' "$STATIC_IP"
    printf 'cfg_gateway=%s\n' "$GATEWAY"
    printf 'cfg_netmask=%s\n' "$NETMASK"
    printf 'uptime=%s\n' "$(uptime_s)"
    printf 'free_space=%s\n' "$_free"
    # rollback summary (availability + optional running/done/msg from state)
    printf 'rollback_available=%s\n' "$_rb_avail"
    printf 'rollback_name=%s\n' "$(basename "$ROLLBACK_IMG")"
    printf 'rollback_md5=%s\n' "$_rb_md5"
    if [ -f "$ROLLBACK_STATE" ]; then
        grep -E '^rollback_(running|done|msg)=' "$ROLLBACK_STATE" 2>/dev/null
    fi
}

# ---------------------------------------------------------------------------
# images
# ---------------------------------------------------------------------------
md5_cached() { # $1 = path
    _p="$1"
    [ -r "$_p" ] || { printf -- '-'; return; }
    _size=$(wc -c <"$_p" 2>/dev/null | tr -d ' ')
    _mtime=$(stat -c %Y "$_p" 2>/dev/null || echo 0)
    _key="$_p|$_size|$_mtime"
    if [ -f "$MD5_CACHE" ]; then
        _known=$(grep -F "$_key|" "$MD5_CACHE" 2>/dev/null | head -1 | cut -d'|' -f4)
        if [ -n "$_known" ]; then
            printf '%s' "$_known"
            return
        fi
    fi
    if have md5sum; then
        _md5=$(md5sum "$_p" 2>/dev/null | cut -d' ' -f1)
    elif have busybox; then
        _md5=$(busybox md5sum "$_p" 2>/dev/null | cut -d' ' -f1)
    else
        _md5=""
    fi
    if [ -n "$_md5" ]; then
        printf '%s|%s\n' "$_key" "$_md5" >>"$MD5_CACHE" 2>/dev/null
        printf '%s' "$_md5"
    else
        printf -- '-'
    fi
}

cmd_images() {
    _found=0
    for d in $IMAGES_DIRS; do
        _dir=$(rpath "$d")
        [ -d "$_dir" ] || continue
        for f in "$_dir"/*.img; do
            [ -f "$f" ] || continue
            _name=$(basename "$f")
            _size=$(wc -c <"$f" 2>/dev/null | tr -d ' ')
            _mtime=$(stat -c %Y "$f" 2>/dev/null || echo 0)
            _md5=$(md5_cached "$f")
            _shown="$f"
            printf 'image|%s|%s|%s|%s|%s\n' "$_name" "$_size" "$_md5" "$_shown" "$_mtime"
            _found=$((_found + 1))
        done
    done
    log "scan-images: $_found image(s)"
}

cmd_scan_images() {
    rm -f "$MD5_CACHE" 2>/dev/null
    cmd_images
}

# ---------------------------------------------------------------------------
# flash
# ---------------------------------------------------------------------------
# Progress is written directly (no atomic rename): the GUI polls every 300ms
# and tolerates a partial line, while rename would race between the parent
# shell and the background writer.
write_flash_state() { # key=value lines on stdin
    cat >"$FLASH_STATE"
}

flash_progress() { # $1 written $2 total $3 speed $4 image $5 pct
    printf 'state=running\npercent=%s\nwritten=%s\ntotal=%s\nspeed=%s\nimage=%s\ndryrun=%s\nmessage=%s\n' \
        "$5" "$1" "$2" "$3" "$4" "$FLASH_DRYRUN" "写入中 dd bs=4M conv=fsync"
}

cmd_flash_start() {
    _img="$1"
    if [ -z "$_img" ] || [ ! -f "$_img" ]; then
        _msg="镜像不存在: ${_img:-?}"
        printf 'state=error\npercent=0\nwritten=0\ntotal=0\nimage=%s\ndryrun=%s\nerror=%s\n' \
            "$(basename "${_img:-?}")" "$FLASH_DRYRUN" "$_msg" | write_flash_state
        printf 'state=error\nerror=%s\n' "$_msg"
        log "flash-start: $_msg"
        return 1
    fi
    _total=$(wc -c <"$_img" 2>/dev/null | tr -d ' ')
    case "$_total" in
        ''|*[!0-9]*) _total=0 ;;
    esac
    if [ "$_total" -le 0 ]; then
        _msg="镜像为空: $_img"
        printf 'state=error\npercent=0\nwritten=0\ntotal=0\nimage=%s\ndryrun=%s\nerror=%s\n' \
            "$(basename "$_img")" "$FLASH_DRYRUN" "$_msg" | write_flash_state
        printf 'state=error\nerror=%s\n' "$_msg"
        log "flash-start: $_msg"
        return 1
    fi
    _target=$(resolve_target_dev)
    _md5=$(md5_cached "$_img")
    log "flash-start: img=$_img total=$_total target=$_target md5=$_md5 dryrun=$FLASH_DRYRUN"

    rm -f "$FLASH_PID" 2>/dev/null
    # first state immediately so the GUI switches pages without a gap
    flash_progress "0" "$_total" "0" "$(basename "$_img")" "0" | write_flash_state
    if [ "$FLASH_DRYRUN" = "1" ]; then
        (
            _w=0
            _speed=$((40 * 1024 * 1024))
            while [ "$_w" -lt "$_total" ]; do
                _w=$((_w + 4 * 1024 * 1024))
                [ "$_w" -gt "$_total" ] && _w=$_total
                _pct=$((_w * 100 / _total))
                flash_progress "$_w" "$_total" "$_speed" "$(basename "$_img")" "$_pct" |
                    write_flash_state
                sleep 0.1 2>/dev/null || sleep 1
            done
            printf 'state=done\npercent=100\nwritten=%s\ntotal=%s\nspeed=%s\nimage=%s\ndryrun=1\nmessage=%s\n' \
                "$_total" "$_total" "$_speed" "$(basename "$_img")" \
                "试运行完成（未写入设备）" | write_flash_state
        ) >/dev/null 2>&1 &
        echo $! >"$FLASH_PID"
    else
        (
            _off=0
            _start=$(date +%s 2>/dev/null || echo 0)
            while [ "$_off" -lt "$_total" ]; do
                if ! dd if="$_img" of="$_target" bs=4194304 \
                        skip=$((_off / 4194304)) seek=$((_off / 4194304)) \
                        count=1 conv=fsync 2>/dev/null; then
                    printf 'state=error\npercent=%s\nwritten=%s\ntotal=%s\nimage=%s\ndryrun=0\nerror=%s\n' \
                        $((_off * 100 / _total)) "$_off" "$_total" "$(basename "$_img")" \
                        "dd 写入失败（offset $_off）" | write_flash_state
                    exit 1
                fi
                _off=$((_off + 4194304))
                [ "$_off" -gt "$_total" ] && _off=$_total
                _now=$(date +%s 2>/dev/null || echo 0)
                _el=$((_now - _start))
                [ "$_el" -lt 1 ] && _el=1
                _speed=$((_off / _el))
                _pct=$((_off * 100 / _total))
                flash_progress "$_off" "$_total" "$_speed" "$(basename "$_img")" "$_pct" |
                    write_flash_state
            done
            sync
            printf 'state=done\npercent=100\nwritten=%s\ntotal=%s\nspeed=%s\nimage=%s\ndryrun=0\nmessage=%s\n' \
                "$_total" "$_total" "$_speed" "$(basename "$_img")" \
                "写入完成（未回读校验，请人工核对）" | write_flash_state
        ) >/dev/null 2>&1 &
        echo $! >"$FLASH_PID"
    fi
    return 0
}

cmd_flash_status() {
    if [ -f "$FLASH_STATE" ]; then
        cat "$FLASH_STATE"
    else
        printf 'state=idle\npercent=0\nwritten=0\ntotal=0\ndryrun=%s\n' "$FLASH_DRYRUN"
    fi
}

cmd_flash_cancel() {
    _img=""; _total=0; _written=0; _pct=0
    if [ -f "$FLASH_STATE" ]; then
        _img=$(sed -n 's/^image=//p' "$FLASH_STATE" 2>/dev/null | head -n 1)
        _total=$(sed -n 's/^total=//p' "$FLASH_STATE" 2>/dev/null | head -n 1)
        _written=$(sed -n 's/^written=//p' "$FLASH_STATE" 2>/dev/null | head -n 1)
        _pct=$(sed -n 's/^percent=//p' "$FLASH_STATE" 2>/dev/null | head -n 1)
    fi
    case "$_total" in ''|*[!0-9]*) _total=0 ;; esac
    case "$_written" in ''|*[!0-9]*) _written=0 ;; esac
    case "$_pct" in ''|*[!0-9]*) _pct=0 ;; esac
    if [ -f "$FLASH_PID" ]; then
        _pid=$(cat "$FLASH_PID" 2>/dev/null)
        if [ -n "$_pid" ]; then
            kill "$_pid" 2>/dev/null
            _n=0
            while [ "$_n" -lt 10 ] && kill -0 "$_pid" 2>/dev/null; do
                sleep 0.05 2>/dev/null || break
                _n=$((_n + 1))
            done
        fi
        rm -f "$FLASH_PID" 2>/dev/null
    fi
    printf 'state=cancelled\npercent=%s\nwritten=%s\ntotal=%s\nimage=%s\ndryrun=%s\nmessage=%s\n' \
        "$_pct" "$_written" "$_total" "$_img" "$FLASH_DRYRUN" "已中止" | write_flash_state
    log "flash-cancel: cancelled (percent=${_pct}% written=${_written}/${_total})"
    cat "$FLASH_STATE" 2>/dev/null
    return 0
}

cmd_flash_clear() {
    [ -f "$FLASH_PID" ] && kill "$(cat "$FLASH_PID" 2>/dev/null)" 2>/dev/null
    rm -f "$FLASH_STATE" "$FLASH_PID" 2>/dev/null
}

# ---------------------------------------------------------------------------
# rollback / reboot / network services
# ---------------------------------------------------------------------------
cmd_rollback_start() {
    if [ ! -f "$(rpath "$ROLLBACK_IMG")" ] && [ ! -f "$ROLLBACK_IMG" ]; then
        printf 'rollback_running=0\nrollback_done=1\nrollback_msg=备份镜像不存在\n' \
            >"$ROLLBACK_STATE"
        cat "$ROLLBACK_STATE" 2>/dev/null
        return 1
    fi
    if [ "$ROLLBACK_EXECUTE" != "1" ] || [ ! -x "$HOOK_ROLLBACK" ]; then
        printf 'rollback_running=0\nrollback_done=1\nrollback_msg=未执行回滚：%s\n' \
            "$([ "$ROLLBACK_EXECUTE" = "1" ] && echo "回滚脚本缺失" || echo "dry-run (ROLLBACK_EXECUTE=0)")" \
            >"$ROLLBACK_STATE"
        cat "$ROLLBACK_STATE" 2>/dev/null
        return 0
    fi
    printf 'rollback_running=1\nrollback_done=0\nrollback_msg=回滚执行中\n' >"$ROLLBACK_STATE"
    cat "$ROLLBACK_STATE" 2>/dev/null
    (
        "$HOOK_ROLLBACK" "$ROLLBACK_IMG" "$(resolve_target_dev)" \
            >>"$CTL_LOG" 2>&1
        _rc=$?
        if [ "$_rc" = "0" ]; then
            printf 'rollback_running=0\nrollback_done=1\nrollback_msg=回滚完成\n' >"$ROLLBACK_STATE"
        else
            printf 'rollback_running=0\nrollback_done=1\nrollback_msg=回滚失败 (rc=%s)\n' \
                "$_rc" >"$ROLLBACK_STATE"
        fi
    ) >/dev/null 2>&1 &
    return 0
}

# ---------------------------------------------------------------------------
# misc partition (BCB) — R22 P1-14
# ---------------------------------------------------------------------------
# On the Nura recovery the GPT names are not exposed as /dev/block/by-name/misc
# and netrec.conf configures MISC_PART_DEV (not the old MISC_PART).  Resolve
# the misc device in this order:
#   1. DEV_MISC from the discovery file ($NETREC_DEVS_FILE or /run/netrec.devs)
#   2. MISC_PART_DEV from netrec.conf
#   3. MISC_PART (legacy key)
#   4. /dev/block/by-name/misc, /dev/block/bootdevice/by-name/misc,
#      /dev/disk/by-partlabel/misc
#   5. 4 MiB (8192-sector) partition scan via sysfs, preferring the cache /
#      target LUN, then the unique 4 MiB partition
#   6. static fallback $NETREC_MISC_FALLBACK (default /dev/sda9)
# Every candidate is checked for existence and, when sysfs knows it, the
# expected 4 MiB size so a wrong MISC_PART_DEV cannot overwrite another
# partition.

dev_disk_of() { # sda15 -> sda
    case "${1##*/}" in
    sd[a-z][0-9])    printf '%s' "${1##*/}" | sed 's/[0-9]$//' ;;
    sd[a-z][0-9][0-9]) printf '%s' "${1##*/}" | sed 's/[0-9][0-9]$//' ;;
    *)               printf '' ;;
    esac
}

devs_get() { # $1 = key, $2 = devs file -> value
    [ -r "$2" ] || return 0
    sed -n "s/^$1=//p" "$2" 2>/dev/null | head -n 1 | tr -d ' \r'
}

misc_sysfs_size() { # $1 = dev path -> sector count (empty when unknown)
    _p="$1"
    _real="$_p"
    if have readlink; then
        _r=$(readlink -f "$_p" 2>/dev/null) && [ -n "$_r" ] && _real="$_r"
    fi
    _n="${_real##*/}"
    for _base in "${NETREC_SYS_BLOCK:-/sys/class/block}" /sys/class/block; do
        if [ -r "$_base/$_n/size" ]; then
            cat "$_base/$_n/size" 2>/dev/null
            return 0
        fi
    done
    return 1
}

misc_candidate_ok() { # $1 = path; must exist and look like the 4 MiB misc
    [ -n "$1" ] || return 1
    [ -e "$1" ] || return 1
    [ -d "$1" ] && return 1
    _sz=$(misc_sysfs_size "$1") || _sz=""
    if [ -n "$_sz" ] && [ "$_sz" != "$MISC_PART_SECTORS" ]; then
        return 1
    fi
    return 0
}

resolve_misc_dev() {
    _devs="${NETREC_DEVS_FILE:-$(rpath /run/netrec.devs)}"
    _cache=""
    if [ -r "$_devs" ]; then
        _d=$(devs_get DEV_MISC "$_devs")
        if misc_candidate_ok "$_d"; then
            printf '%s' "$_d"
            return 0
        fi
        _cache=$(devs_get DEV_CACHE "$_devs")
    fi
    # config: the key the image actually ships (R22 P1-14)
    if misc_candidate_ok "${MISC_PART_DEV:-}"; then
        printf '%s' "$MISC_PART_DEV"
        return 0
    fi
    if misc_candidate_ok "${MISC_PART:-}"; then
        printf '%s' "$MISC_PART"
        return 0
    fi
    for _p in "$(rpath /dev/block/by-name/misc)" \
              "$(rpath /dev/block/bootdevice/by-name/misc)" \
              "$(rpath /dev/disk/by-partlabel/misc)"; do
        if misc_candidate_ok "$_p"; then
            printf '%s' "$_p"
            return 0
        fi
    done
    # size scan: 4 MiB partition on the cache LUN first, then any unique one
    [ -n "$_cache" ] || _cache=$(resolve_target_dev)
    _luns="$(dev_disk_of "$_cache") X"
    for _lun in $_luns; do
        [ "$_lun" = "X" ] && _lun=""
        _cnt=0; _first=""; _same=""
        for _blk in "${NETREC_SYS_BLOCK:-/sys/class/block}"/sd*[0-9]*; do
            [ -r "$_blk/size" ] || continue
            [ "$(cat "$_blk/size" 2>/dev/null)" = "$MISC_PART_SECTORS" ] || continue
            _name="${_blk##*/}"
            _cand="$(rpath "/dev/$_name")"
            misc_candidate_ok "$_cand" || continue
            _cnt=$((_cnt + 1))
            _first="$_cand"
            if [ -n "$_lun" ] && [ "$(dev_disk_of "$_name")" = "$_lun" ]; then
                _same="$_cand"
            fi
        done
        if [ -n "$_same" ]; then
            printf '%s' "$_same"
            return 0
        fi
        if [ -z "$_lun" ] && [ "$_cnt" -eq 1 ]; then
            printf '%s' "$_first"
            return 0
        fi
    done
    _fb="${NETREC_MISC_FALLBACK:-/dev/sda9}"
    for _p in "$(rpath "$_fb")" "$_fb"; do
        if misc_candidate_ok "$_p"; then
            printf '%s' "$_p"
            return 0
        fi
    done
    return 1
}

bcb_probe() { # readable?
    dd if="$1" bs=512 count=1 of=/dev/null 2>/dev/null
}

bcb_read() { # first 32 bytes, NULs stripped (bootloader message)
    dd if="$1" bs=1 count=32 2>/dev/null | tr -d '\000'
}

bcb_write() { # $1 = misc dev, $2 = command (empty clears the BCB)
    _tmp="$RUN/netrec-bcb.tmp"
    dd if=/dev/zero of="$_tmp" bs=1024 count=4 2>/dev/null || return 1
    if [ -n "$2" ]; then
        printf '%s' "$2" | dd of="$_tmp" bs=1 conv=notrunc 2>/dev/null || {
            rm -f "$_tmp"
            return 1
        }
    fi
    dd if="$_tmp" of="$1" bs=4096 count=1 conv=notrunc 2>>"$CTL_LOG" || {
        rm -f "$_tmp"
        return 1
    }
    sync
    rm -f "$_tmp" 2>/dev/null
    return 0
}

cmd_reboot() {
    _what="${1:-system}"
    sync
    if [ "$_what" = "recovery" ]; then
        _misc=$(resolve_misc_dev) || _misc=""
        if [ -z "$_misc" ]; then
            log "reboot: ERROR no misc partition found (DEV_MISC/MISC_PART_DEV/MISC_PART/scan)"
            printf 'error=未找到 misc 分区，无法写入 boot-recovery\n'
            return 1
        fi
        _sz=$(misc_sysfs_size "$_misc") || _sz=""
        if [ -n "$_sz" ] && [ "$_sz" != "$MISC_PART_SECTORS" ]; then
            log "reboot: ERROR misc=$_misc size=$_sz sectors != $MISC_PART_SECTORS"
            printf 'error=misc 分区大小不符（%s 扇区），拒绝写入\n' "$_sz"
            return 1
        fi
        if ! bcb_probe "$_misc"; then
            log "reboot: ERROR misc=$_misc is not readable"
            printf 'error=无法读取 misc 分区: %s\n' "$_misc"
            return 1
        fi
        _before=$(bcb_read "$_misc" 2>/dev/null)
        log "reboot: recovery misc=$_misc bcb_before='$_before'"
        if ! bcb_write "$_misc" "boot-recovery"; then
            log "reboot: ERROR writing boot-recovery to $_misc failed"
            printf 'error=写入 boot-recovery 失败: %s\n' "$_misc"
            return 1
        fi
        _after=$(bcb_read "$_misc" 2>/dev/null)
        case "$_after" in
            boot-recovery*)
                log "reboot: misc <- boot-recovery verified on $_misc (bcb='$_after')"
                ;;
            *)
                log "reboot: ERROR BCB readback mismatch on $_misc: '$_after'"
                printf 'error=BCB 回读校验失败: %s\n' "$_after"
                return 1
                ;;
        esac
    fi
    log "reboot: $_what"
    if have reboot; then
        if reboot -f 2>/dev/null; then
            return 0
        fi
        if reboot 2>/dev/null; then
            return 0
        fi
    elif have busybox; then
        if busybox reboot -f 2>/dev/null; then
            return 0
        fi
    else
        if echo b >"$(rpath /proc/sysrq-trigger)" 2>/dev/null; then
            return 0
        fi
    fi
    log "reboot: ERROR reboot command failed"
    printf 'error=重启命令执行失败\n'
    return 1
}

run_hook() { # $1 = hook path, $2 = description
    if [ -x "$1" ]; then
        log "hook: $1"
        "$1" >>"$CTL_LOG" 2>&1 &
        printf 'ok=1\nmessage=%s 已触发\n' "$2"
    else
        log "hook missing: $1"
        printf 'ok=0\nmessage=%s 脚本未配置: %s\n' "$2" "$1"
    fi
}

cmd_log_tail() {
    _n="${1:-16}"
    if [ -r "$(rpath "$LOG_FILE")" ]; then
        tail -n "$_n" "$(rpath "$LOG_FILE")"
    elif [ -r "$LOG_FILE" ]; then
        tail -n "$_n" "$LOG_FILE"
    else
        printf '[gui] 日志文件不存在: %s\n' "$LOG_FILE"
    fi
}

# ---------------------------------------------------------------------------
# Wi-Fi scan/connect (R17).  Protocol strings and state files are defined in
# docs/wifi-gui.md; all device-side logic is in netrec-wifi.sh so the GUI
# never needs to know about iw/wpa_cli/udhcpc.
# ---------------------------------------------------------------------------
wifi_backend_missing() { # $1 = subcommand
    case "$1" in
        scan)
            printf 'state=failed\ncount=0\nerror=wifi-backend-missing\n' \
                >"$RUN/wifi.scan.state" 2>/dev/null
            printf 'wifi-scan|fail|error=wifi-backend-missing\n'
            ;;
        connect)
            printf 'state=failed\nssid=\nerror=wifi-backend-missing\nip=\n' \
                >"$RUN/wifi.state" 2>/dev/null
            printf 'wifi-connect|fail|error=wifi-backend-missing\n'
            ;;
        disconnect)
            printf 'wifi-disconnect|fail|error=wifi-backend-missing\n'
            ;;
        *)
            printf 'wifi-status|connected=0|ssid=|ip=|gw=|signal=0\n'
            ;;
    esac
    return 1
}

cmd_wifi_scan() {
    if [ "$WIFI_BACKEND" != "1" ]; then
        wifi_backend_missing scan
        return 1
    fi
    wifi_scan
}

cmd_wifi_status() {
    if [ "$WIFI_BACKEND" != "1" ]; then
        wifi_backend_missing status
        return 1
    fi
    wifi_status
}

cmd_wifi_connect() { # args: <ssid> [security] [psk]
    # R28: pure pass-through.  All decisions (same-SSID fast path vs profile +
    # reboot) live in netrec-wifi.sh so ctl and GUI stay protocol-compatible.
    _ssid="${1:-}"
    _sec="${2:-OPEN}"
    _psk="${3:-}"
    if [ "$WIFI_BACKEND" != "1" ]; then
        printf 'state=failed\nssid=%s\nerror=wifi-backend-missing\nip=\n' \
            "$_ssid" >"$RUN/wifi.state" 2>/dev/null
        printf 'wifi-connect|fail|error=wifi-backend-missing\n'
        return 1
    fi
    wifi_connect "$_ssid" "$_sec" "$_psk"
}

cmd_wifi_disconnect() {
    if [ "$WIFI_BACKEND" != "1" ]; then
        wifi_backend_missing disconnect
        return 1
    fi
    wifi_disconnect
}

# ---------------------------------------------------------------------------
case "${1:-}" in
    status)        cmd_status ;;
    images)        cmd_images ;;
    scan-images)   cmd_scan_images ;;
    flash-start)   shift; cmd_flash_start "${1:-}" ;;
    flash-status)  cmd_flash_status ;;
    flash-cancel)  cmd_flash_cancel ;;
    flash-clear)   cmd_flash_clear ;;
    rollback-start) cmd_rollback_start ;;
    reboot)        shift; cmd_reboot "${1:-system}" ;;
    wifi-reconnect) run_hook "$HOOK_WIFI" "Wi-Fi 重连" ;;
    wifi-scan)     cmd_wifi_scan ;;
    wifi-status)   cmd_wifi_status ;;
    wifi-connect)  shift; cmd_wifi_connect "${1:-}" "${2:-OPEN}" "${3:-}" ;;
    wifi-disconnect) cmd_wifi_disconnect ;;
    ssh-start)     run_hook "$HOOK_SSH" "SSH" ;;
    adb-start)     run_hook "$HOOK_ADB" "ADB" ;;
    log-tail)      shift; cmd_log_tail "${1:-16}" ;;
    *)
        echo "netrec-ctl.sh: unknown command '${1:-}'" >&2
        echo "commands: status images scan-images flash-start flash-status flash-cancel flash-clear rollback-start reboot wifi-reconnect wifi-scan wifi-status wifi-connect wifi-disconnect ssh-start adb-start log-tail" >&2
        exit 2
        ;;
esac
