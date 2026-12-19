#!/bin/sh
# netrec-ctl.sh — the only bridge between the touch GUI / Web backend and the
# recovery environment.  POSIX sh / busybox ash compatible.
#
# Legacy protocol (kept compatible):
#   status / images / scan-images / flash-start / flash-status / flash-cancel /
#   flash-clear / rollback-start / reboot / wifi-* / ssh-start / adb-start /
#   log-tail
#
# GUI v3 extensions:
#   version, image-check, image-delete, backup-list, backup-start,
#   backup-stream-read, backup-status, backup-cancel, backup-verify,
#   backup-delete, restore-check, restore-start, restore-status, restore-cancel,
#   op-status, lock-info, log-list, log-read, dmesg-summary, ui-prefs,
#   ui-prefs-set
#
# Test hooks: NETREC_ROOT prefixes device paths; NETREC_RUN is the state dir;
# NETREC_CONF is the config file; NETREC_LOCK_OWNER (or NETREC_OWNER) sets lock owner (gui|web).
set -u

ROOT="${NETREC_ROOT:-}"
RUN="${NETREC_RUN:-/tmp/netrec}"
CONF="${NETREC_CONF:-$ROOT/etc/netrec/netrec.conf}"

# remember a caller-supplied FLASH_DRYRUN (environment as default, wins over
# the config file when explicitly set)
_ENV_FLASH_DRYRUN=""
_ENV_FLASH_DRYRUN_SET=0
if [ "${FLASH_DRYRUN+x}" = "x" ]; then
    _ENV_FLASH_DRYRUN="$FLASH_DRYRUN"
    _ENV_FLASH_DRYRUN_SET=1
fi

CTL_LOG="$RUN/netrec-ctl.log"
FLASH_STATE="$RUN/flash.state"
FLASH_PID="$RUN/flash.pid"
BACKUP_STATE="$RUN/backup.state"
BACKUP_PID="$RUN/backup.pid"
RESTORE_STATE="$RUN/restore.state"
RESTORE_PID="$RUN/restore.pid"
ROLLBACK_STATE="$RUN/rollback.state"
MD5_CACHE="$RUN/md5.cache"
LOCK_DIR="$RUN/lock.d"
LOCK_INFO="$LOCK_DIR/info"
LOCK_MIRROR="$RUN/lock.info"
STREAM_OFFER="$RUN/stream.offer"
STREAM_ACTIVE="$RUN/stream.active"
STREAM_PIDFILE="$RUN/stream.pid"

mkdir -p "$RUN" 2>/dev/null || true

# ---------------------------------------------------------------------------
# defaults (override in the config file)
# ---------------------------------------------------------------------------
MODE=""
DEVICE="Xiaomi Mi 6 (sagit)"
TARGET_PART="recovery"
TARGET_PART_DEV=""
BOOT_PART_DEV=""
RECOVERY_PART_DEV=""
SYSTEM_PART_DEV=""
BOOT_PART_SIZE=""
RECOVERY_PART_SIZE=""
SYSTEM_PART_SIZE=""
PART_SIZE_OVERRIDE=""
PART_DEV_OVERRIDE=""
IMAGES_DIRS="/cache/images /images"
BACKUP_DIR="/cache/backups"
UI_CONF="/cache/netrec-ui.conf"
SCRIPTS_DIR="/usr/share/netrec"
LOG_FILE="/tmp/netrec.log"
IFACE="wlan0"
SSID=""
STATIC_IP=""
GATEWAY=""
NETMASK="255.255.255.0"
SSH_PORT=22
SSH_PORTS="22 2222"
WEB_PORT=8080
ADB_PORT=5555
ROLLBACK_IMG="/images/recovery-orig.img"
FLASH_DRYRUN=1
ROLLBACK_EXECUTE=0
PREFLASH_SNAPSHOT=1
STREAM_TTL=300
VERSION="3.0"
BUILD="2026-12-18"
GIT_HASH="74ee457"
GUI_VERSION="3.0"
HOOK_WIFI="$SCRIPTS_DIR/wifi-start.sh"
HOOK_SSH="$SCRIPTS_DIR/ssh-start.sh"
HOOK_ADB="$SCRIPTS_DIR/adb-start.sh"
HOOK_ROLLBACK="$SCRIPTS_DIR/rollback.sh"
MISC_PART=""
MISC_PART_DEV=""
MISC_PART_SECTORS=8192
CFG_FILE_DISPLAY="$CONF"

if [ -f "$CONF" ]; then
    # shellcheck disable=SC1090
    . "$CONF"
fi

if [ "$_ENV_FLASH_DRYRUN_SET" = "1" ]; then
    FLASH_DRYRUN="$_ENV_FLASH_DRYRUN"
fi
# environment overrides for test hooks (do not weaken production defaults)
if [ -n "${NETREC_LOCK_OWNER:-}" ]; then
    OWNER_DEFAULT="$NETREC_LOCK_OWNER"
elif [ -n "${NETREC_OWNER:-}" ]; then
    OWNER_DEFAULT="$NETREC_OWNER"
else
    OWNER_DEFAULT="gui"
fi
[ -n "${NETREC_STREAM_TTL:-}" ] && STREAM_TTL="$NETREC_STREAM_TTL"
[ -n "${NETREC_PREFLASH_SNAPSHOT:-}" ] && PREFLASH_SNAPSHOT="$NETREC_PREFLASH_SNAPSHOT"

log() { printf '%s\n' "$*" >>"$CTL_LOG" 2>/dev/null; }
have() { command -v "$1" >/dev/null 2>&1; }
rpath() { printf '%s%s' "$ROOT" "$1"; }

is_uint() {
    case "${1:-}" in ''|*[!0-9]*) return 1 ;; esac
    return 0
}

now_s() { date +%s 2>/dev/null || echo 0; }

# file_size_bytes <path> : size of a regular file / block device in bytes.
# Busybox `wc -c < largefile` reads the whole file and is very slow on this
# kernel (~0.7 s per 64 MiB), which made status/backup-list/image-check crawl
# on multi-hundred-MB images.  `stat -c %s` is O(1); keep `wc` as fallback.
file_size_bytes() {
    _fsb=$(stat -c %s "$1" 2>/dev/null) || _fsb=""
    case "$_fsb" in
        ''|*[!0-9]*) _fsb=$(wc -c <"$1" 2>/dev/null | tr -d ' ') ;;
    esac
    printf '%s' "$_fsb"
}

# ---------------------------------------------------------------------------
# random ids / tokens (POSIX + busybox)
# ---------------------------------------------------------------------------
rand_hex() { # $1 = bytes (default 16)
    _n=${1:-16}
    _h=""
    if [ -r /dev/urandom ]; then
        _h=$(dd if=/dev/urandom bs="$_n" count=1 2>/dev/null |
             od -An -tx1 2>/dev/null | tr -d ' \t\r\n')
    fi
    if [ -z "$_h" ]; then
        _h=$(printf '%s%s%s%s' "$(now_s)" "$$" "${2:-0}" "$_n" | tr -cd '0-9a-fA-F')
    fi
    printf '%s' "$_h"
}

# ---------------------------------------------------------------------------
# state file helpers (key=value, atomic replace)
# ---------------------------------------------------------------------------
write_state_atomic() { # $1 = file; key=value lines on stdin
    _wsf=$1
    _wstmp="$_wsf.tmp.$$"
    cat >"$_wstmp" 2>/dev/null || {
        rm -f "$_wstmp" 2>/dev/null
        return 1
    }
    mv -f "$_wstmp" "$_wsf" 2>/dev/null || {
        cat "$_wstmp" >"$_wsf" 2>/dev/null
        rm -f "$_wstmp" 2>/dev/null
    }
}

state_get() { # $1 = file, $2 = key
    [ -r "$1" ] || return 0
    sed -n "s/^$2=//p" "$1" 2>/dev/null | head -n 1
}

# ---------------------------------------------------------------------------
# shared operation lock (atomic mkdir, stale pid cleanup)
# ---------------------------------------------------------------------------
LK_OWNER=""; LK_OP=""; LK_OPID=""; LK_PID=""; LK_START=""
LK_IMAGE=""; LK_TARGET=""; LK_MESSAGE=""
LK_PARTITION=""; LK_TOKEN=""; LK_EXPIRES_AT=""

lk_get() { # $1 = key from current lock info
    _lgf=$LOCK_INFO
    [ -r "$_lgf" ] || _lgf="$LOCK_MIRROR"
    [ -r "$_lgf" ] || return 0
    sed -n "s/^$1=//p" "$_lgf" 2>/dev/null | head -n 1
}

lock_read_vars() {
    LK_OWNER=$(lk_get owner)
    LK_OP=$(lk_get op)
    LK_OPID=$(lk_get opid)
    LK_PID=$(lk_get pid)
    LK_START=$(lk_get start)
    LK_IMAGE=$(lk_get image)
    LK_TARGET=$(lk_get target)
    LK_PARTITION=$(lk_get partition)
    LK_TOKEN=$(lk_get token)
    LK_EXPIRES_AT=$(lk_get expires_at)
    LK_MESSAGE=$(lk_get message)
    return 0
}

lock_write_vars() {
    [ -d "$LOCK_DIR" ] || return 1
    for _lwf in "$LOCK_INFO" "$LOCK_MIRROR"; do
        _ltmp="${_lwf}.tmp.$$"
        {
            printf 'owner=%s\n' "$LK_OWNER"
            printf 'op=%s\n' "$LK_OP"
            printf 'opid=%s\n' "$LK_OPID"
            printf 'pid=%s\n' "$LK_PID"
            printf 'start=%s\n' "$LK_START"
            printf 'image=%s\n' "$LK_IMAGE"
            printf 'partition=%s\n' "${LK_PARTITION:-$LK_TARGET}"
            printf 'target=%s\n' "$LK_TARGET"
            printf 'token=%s\n' "${LK_TOKEN:-}"
            printf 'expires_at=%s\n' "${LK_EXPIRES_AT:-}"
            printf 'message=%s\n' "$LK_MESSAGE"
        } >"$_ltmp" 2>/dev/null || {
            rm -f "$_ltmp" 2>/dev/null
            return 1
        }
        mv -f "$_ltmp" "$_lwf" 2>/dev/null || {
            cat "$_ltmp" >"$_lwf" 2>/dev/null
            rm -f "$_ltmp" 2>/dev/null
        }
    done
    return 0
}

lock_cleanup_stale() {
    [ -d "$LOCK_DIR" ] || return 0
    _pid=$(lk_get pid)
    if [ -z "$_pid" ]; then
        _i=0
        while [ "$_i" -lt 5 ] && [ ! -s "$LOCK_INFO" ]; do
            sleep 0.02 2>/dev/null || true
            _i=$((_i + 1))
        done
        _pid=$(lk_get pid)
    fi
    case "$_pid" in
        ''|*[!0-9]*)
            rm -rf "$LOCK_DIR" "$LOCK_MIRROR" 2>/dev/null
            return 0
            ;;
    esac
    if ! kill -0 "$_pid" 2>/dev/null; then
        rm -rf "$LOCK_DIR" "$LOCK_MIRROR" 2>/dev/null
        return 0
    fi
    return 1
}

# lock_acquire <owner> <op> <opid> [image] [target] [message]
lock_acquire() {
    _la_owner=$1; _la_op=$2; _la_opid=$3
    _la_image=${4:-}; _la_target=${5:-}; _la_msg=${6:-}
    _la_i=0
    while [ "$_la_i" -lt 4 ]; do
        if mkdir "$LOCK_DIR" 2>/dev/null; then
            LK_OWNER="$_la_owner"
            LK_OP="$_la_op"
            LK_OPID="$_la_opid"
            LK_PID="$$"
            LK_START="$(now_s)"
            LK_IMAGE="$_la_image"
            LK_TARGET="$_la_target"
            LK_PARTITION="$_la_target"
            LK_TOKEN=""
            LK_EXPIRES_AT=""
            LK_MESSAGE="$_la_msg"
            lock_write_vars
            return 0
        fi
        if lock_cleanup_stale; then
            _la_i=$((_la_i + 1))
            continue
        fi
        lock_read_vars
        return 1
    done
    lock_read_vars
    return 1
}

lock_update_pid() {
    lock_read_vars
    LK_PID=$1
    lock_write_vars
}

# lock_update_stream <token> <expires_at>
lock_update_stream() {
    lock_read_vars
    LK_TOKEN=${1:-}
    LK_EXPIRES_AT=${2:-}
    lock_write_vars
}

# lock_update_info <image> <target> <message>
lock_update_info() {
    lock_read_vars
    [ -n "${1:-}" ] && LK_IMAGE=$1
    [ -n "${2:-}" ] && LK_TARGET=$2
    [ -n "${3:-}" ] && LK_MESSAGE=$3
    lock_write_vars
}

# lock_release [opid] — only removes the lock when opid matches (or omitted)
lock_release() {
    _lr_op=${1:-}
    [ -d "$LOCK_DIR" ] || return 0
    if [ -n "$_lr_op" ]; then
        _cur=$(lk_get opid)
        if [ -n "$_cur" ] && [ "$_cur" != "$_lr_op" ]; then
            return 0
        fi
    fi
    rm -rf "$LOCK_DIR" "$LOCK_MIRROR" 2>/dev/null
    return 0
}

# ensure_lock_free: 0 = free, 1 = busy (LK_* filled in via lock_read_vars)
ensure_lock_free() {
    offer_cleanup_expired
    if [ ! -d "$LOCK_DIR" ]; then
        rm -f "$LOCK_MIRROR" 2>/dev/null
        return 0
    fi
    if lock_cleanup_stale; then
        return 0
    fi
    lock_read_vars
    return 1
}

lock_busy_message() {
    _lbm_op=${LK_OP:-}
    _lbm_owner=${LK_OWNER:-}
    case "$_lbm_op" in
        flash) _lbm_what="刷写" ;;
        backup|backup-stream) _lbm_what="备份" ;;
        restore) _lbm_what="恢复" ;;
        *) _lbm_what="操作" ;;
    esac
    if [ "$_lbm_owner" = "web" ]; then
        printf '网页端正在执行%s操作' "$_lbm_what"
    elif [ "$_lbm_owner" = "gui" ]; then
        printf '设备端正在执行%s操作' "$_lbm_what"
    else
        printf '设备正在执行%s操作' "$_lbm_what"
    fi
}

print_lock_busy() {
    _plb_op=${LK_OP:-}
    _plb_owner=${LK_OWNER:-}
    _plb_opid=${LK_OPID:-}
    _plb_msg=$(lock_busy_message)
    printf 'ok=0\n'
    printf 'error=lock-busy\n'
    printf 'lock=%s\n' "$_plb_op"
    printf 'owner=%s\n' "$_plb_owner"
    printf 'op=%s\n' "$_plb_op"
    printf 'opid=%s\n' "$_plb_opid"
    printf 'lock_owner=%s\n' "$_plb_owner"
    printf 'lock_op=%s\n' "$_plb_op"
    printf 'message=%s\n' "$_plb_msg"
}

lock_state_percent() {
    case "$1" in
        flash) state_get "$FLASH_STATE" percent ;;
        backup|backup-stream) state_get "$BACKUP_STATE" percent ;;
        restore) state_get "$RESTORE_STATE" percent ;;
        *) printf '0' ;;
    esac
}

lock_state_message() {
    case "$1" in
        flash) state_get "$FLASH_STATE" message ;;
        backup|backup-stream) state_get "$BACKUP_STATE" message ;;
        restore) state_get "$RESTORE_STATE" message ;;
        *) printf '' ;;
    esac
}

# ---------------------------------------------------------------------------
# Wi-Fi backend (R17/R28) — unchanged protocol, lives in netrec-wifi.sh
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

cache_free_bytes() {
    if [ -n "${NETREC_CACHE_FREE_OVERRIDE:-}" ] && is_uint "$NETREC_CACHE_FREE_OVERRIDE"; then
        printf '%s' "$NETREC_CACHE_FREE_OVERRIDE"
        return 0
    fi
    _cf_dir=""
    if [ -d "$(rpath /cache)" ]; then
        _cf_dir="$(rpath /cache)"
    elif [ -z "$ROOT" ] && [ -d "/cache" ]; then
        _cf_dir="/cache"
    elif [ -d "$(rpath /)" ]; then
        _cf_dir="$(rpath /)"
    fi
    [ -n "$_cf_dir" ] || { printf '0'; return 0; }
    _cf=$(df -Pk "$_cf_dir" 2>/dev/null | awk 'NR==2{printf "%.0f", $4 * 1024}')
    is_uint "$_cf" || _cf=0
    printf '%s' "$_cf"
}

# ---------------------------------------------------------------------------
# status / version
# ---------------------------------------------------------------------------
cmd_status() {
    _mode=$(detect_mode)
    _target=$(resolve_target_dev)
    # real partition sizes/devices for the three allowed targets (boot, recovery,
    # system) so the GUI/Web show actual capacities instead of hardcoded values.
    _st_part_boot_dev=""; _st_part_boot_size=""
    _st_part_recovery_dev=""; _st_part_recovery_size=""
    _st_part_system_dev=""; _st_part_system_size=""
    for _st_p in boot recovery system; do
        _st_pd=$(part_dev_resolve "$_st_p" 2>/dev/null) || _st_pd=""
        _st_ps=""
        if [ -n "$_st_pd" ]; then _st_ps=$(part_size_for "$_st_p" 2>/dev/null); fi
        case "$_st_p" in
            boot) _st_part_boot_dev=$_st_pd; _st_part_boot_size=$_st_ps ;;
            recovery) _st_part_recovery_dev=$_st_pd; _st_part_recovery_size=$_st_ps ;;
            system) _st_part_system_dev=$_st_pd; _st_part_system_size=$_st_ps ;;
        esac
    done
    _wifi=$(wifi_state)
    _ssid=$(wifi_ssid)
    _ip=$(iface_ip "$IFACE")
    _gw=$(iface_gateway)
    [ -z "$_gw" ] && _gw="$GATEWAY"
    _sig=$(wifi_signal)
    _ssh=0
    for _sp in $SSH_PORTS; do
        if port_listen "$_sp"; then _ssh=1; break; fi
    done
    _adb=0; port_listen "$ADB_PORT" && _adb=1
    _web=0; port_listen "$WEB_PORT" && _web=1
    _rb_avail=0
    if [ -f "$(rpath "$BACKUP_DIR/recovery-orig.img")" ] || \
       [ -f "$(rpath "$ROLLBACK_IMG")" ] || [ -f "$ROLLBACK_IMG" ] || \
       [ -f "$(rpath /images/recovery-orig.img)" ]; then
        _rb_avail=1
    fi
    _rb_md5=""
    if [ -f "$MD5_CACHE" ] && [ "$_rb_avail" = "1" ]; then
        _rb_md5=$(grep -F "$ROLLBACK_IMG|" "$MD5_CACHE" 2>/dev/null | head -1 | cut -d'|' -f4)
    fi
    _free=""
    for d in $IMAGES_DIRS; do
        if [ -d "$(rpath "$d")" ]; then
            _free=$(df -Pk "$(rpath "$d")" 2>/dev/null | awk 'NR==2{printf "%.0f", $4 * 1024}')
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
    _cfree=$(cache_free_bytes)
    _stock=0
    _stock_path=""
    for _sp in "$(rpath "$BACKUP_DIR/recovery-orig.img")" \
                "$(rpath "$ROLLBACK_IMG")" \
                "$(rpath /images/recovery-orig.img)"; do
        if [ -f "$_sp" ]; then _stock=1; _stock_path="$_sp"; break; fi
    done
    _stock_md5=""
    _stock_source=""
    if [ "$_stock" = "1" ]; then
        _stock_md5=$(md5_cached "$_stock_path")
        [ "$_stock_md5" = "-" ] && _stock_md5=""
        case "$_stock_path" in
            "$(rpath /cache)"/*) _stock_source="cache" ;;
            *) _stock_source="ram" ;;
        esac
    fi
    _images_count=0
    for d in $IMAGES_DIRS; do
        _icd=$(rpath "$d")
        [ -d "$_icd" ] || continue
        for _icf in "$_icd"/*.img; do
            [ -f "$_icf" ] && _images_count=$((_images_count + 1))
        done
    done
    _backups_count=0
    _bcd=$(rpath "$BACKUP_DIR")
    if [ -d "$_bcd" ]; then
        for _bcf in "$_bcd"/*.img; do
            [ -f "$_bcf" ] && _backups_count=$((_backups_count + 1))
        done
    fi

    _lk_state="idle"; _lk_owner=""; _lk_op=""; _lk_opid=""; _lk_pid=""
    _lk_start=""; _lk_msg=""
    if ! ensure_lock_free; then
        _lk_state="${LK_OP:-}"
        _lk_owner="${LK_OWNER:-}"
        _lk_op="${LK_OP:-}"
        _lk_opid="${LK_OPID:-}"
        _lk_pid="${LK_PID:-}"
        _lk_start="${LK_START:-}"
        _lk_msg="${LK_MESSAGE:-}"
    fi

    printf 'mode=%s\n' "$_mode"
    printf 'device=%s\n' "$DEVICE"
    printf 'kernel=%s\n' "$(uname -r 2>/dev/null)"
    printf 'version=%s\n' "$VERSION"
    printf 'build=%s\n' "$BUILD"
    printf 'git=%s\n' "$GIT_HASH"
    printf 'gui_version=%s\n' "$GUI_VERSION"
    printf 'target_part=%s\n' "$TARGET_PART"
    printf 'target_dev=%s\n' "$_target"
    printf 'part_boot_dev=%s\n' "$_st_part_boot_dev"
    printf 'part_boot_size=%s\n' "$_st_part_boot_size"
    printf 'part_recovery_dev=%s\n' "$_st_part_recovery_dev"
    printf 'part_recovery_size=%s\n' "$_st_part_recovery_size"
    printf 'part_system_dev=%s\n' "$_st_part_system_dev"
    printf 'part_system_size=%s\n' "$_st_part_system_size"
    printf 'images_dir=%s\n' "$_images_dir"
    printf 'backup_dir=%s\n' "$BACKUP_DIR"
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
    printf 'ssh_ports=%s\n' "$SSH_PORTS"
    printf 'SSH_CODE=%s\n' "$(ssh_code_read)"
    printf 'web_up=%s\n' "$_web"
    printf 'web_port=%s\n' "$WEB_PORT"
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
    printf 'cache_free=%s\n' "$_cfree"
    printf 'lock=%s\n' "$_lk_state"
    printf 'lock_owner=%s\n' "$_lk_owner"
    printf 'lock_op=%s\n' "$_lk_op"
    printf 'lock_opid=%s\n' "$_lk_opid"
    printf 'lock_pid=%s\n' "$_lk_pid"
    printf 'lock_start=%s\n' "$_lk_start"
    printf 'lock_message=%s\n' "$_lk_msg"
    printf 'stock_backup=%s\n' "$_stock"
    printf 'stock_backup_name=recovery-orig.img\n'
    printf 'stock_backup_md5=%s\n' "$_stock_md5"
    printf 'stock_backup_source=%s\n' "$_stock_source"
    printf 'images_count=%s\n' "$_images_count"
    printf 'backups_count=%s\n' "$_backups_count"
    printf 'rollback_available=%s\n' "$_rb_avail"
    printf 'rollback_name=%s\n' "$(basename "$ROLLBACK_IMG")"
    printf 'rollback_md5=%s\n' "$_rb_md5"
    if [ -f "$ROLLBACK_STATE" ]; then
        grep -E '^rollback_(running|done|msg)=' "$ROLLBACK_STATE" 2>/dev/null
    fi
}

cmd_version() {
    printf 'version=%s\n' "$VERSION"
    printf 'build=%s\n' "$BUILD"
    printf 'git=%s\n' "$GIT_HASH"
    printf 'device=%s\n' "$DEVICE"
    printf 'kernel=%s\n' "$(uname -r 2>/dev/null)"
}

# ---------------------------------------------------------------------------
# image resolution / partitions / md5
# ---------------------------------------------------------------------------
name_valid() { # basename .img
    case "${1:-}" in
        ''|*/*|*..*|*[!A-Za-z0-9._-]*) return 1 ;;
    esac
    case "$1" in
        *.img) return 0 ;;
    esac
    return 1
}

# resolve image argument (basename or absolute path under allowed dirs)
# sets _ri_path, _ri_name, _ri_err, _ri_msg; returns 0/1
resolve_image_arg() {
    _ra_arg=${1:-}
    _ri_path=""; _ri_name=""; _ri_err=""; _ri_msg=""
    case "$_ra_arg" in
        */*)
            _ra_cand=""
            if [ -f "$_ra_arg" ]; then
                _ra_cand="$_ra_arg"
            elif [ -f "$(rpath "$_ra_arg")" ]; then
                _ra_cand="$(rpath "$_ra_arg")"
            fi
            if [ -z "$_ra_cand" ]; then
                _ri_err="not-found"
                _ri_msg="镜像不存在: $_ra_arg"
                return 1
            fi
            case "$_ra_cand" in
                *'/../'*|*'/..')
                    _ri_err="bad-name"
                    _ri_msg="镜像路径非法: $_ra_arg"
                    return 1
                    ;;
            esac
            _ra_ok=0
            for _ra_d in $IMAGES_DIRS; do
                _ra_base=$(rpath "$_ra_d")
                while :; do
                    case "$_ra_base" in
                        */) _ra_base=${_ra_base%/} ;;
                        *) break ;;
                    esac
                done
                [ -n "$_ra_base" ] || continue
                case "$_ra_cand" in
                    "$_ra_base"/*)
                        _ra_ok=1
                        break
                        ;;
                esac
            done
            if [ "$_ra_ok" != "1" ]; then
                _ri_err="bad-name"
                _ri_msg="镜像路径不在允许目录: $_ra_arg"
                return 1
            fi
            _ri_name=$(basename "$_ra_cand")
            if ! name_valid "$_ri_name"; then
                _ri_err="bad-name"
                _ri_msg="镜像名称非法: $_ri_name"
                return 1
            fi
            _ri_path="$_ra_cand"
            return 0
            ;;
        *)
            if ! name_valid "$_ra_arg"; then
                _ri_err="bad-name"
                _ri_msg="镜像名称非法: $_ra_arg"
                return 1
            fi
            for _ra_d in $IMAGES_DIRS; do
                _ra_cand="$(rpath "$_ra_d")/$_ra_arg"
                if [ -f "$_ra_cand" ]; then
                    _ri_path="$_ra_cand"
                    _ri_name="$_ra_arg"
                    return 0
                fi
            done
            _ri_err="not-found"
            _ri_msg="镜像不存在: $_ra_arg"
            return 1
            ;;
    esac
}

part_valid() {
    case "${1:-}" in boot|recovery|system) return 0 ;; esac
    return 1
}

part_risk() {
    case "$1" in
        boot) printf 'mid' ;;
        recovery) printf 'low' ;;
        system) printf 'high' ;;
        *) printf '' ;;
    esac
}

# part_dev_by_partname <name> : find a partition by GPT partition name via
# sysfs uevent PARTNAME (e.g. recovery=sda15, boot=sde40, system=sdf43 on
# sagit).  The minimal recovery rootfs has no udev/mdev by-name symlinks for
# all partitions, so /dev/disk/by-partlabel alone cannot resolve boot/system.
part_dev_by_partname() {
    _pbp_name=$1
    _pbp_sys="${NETREC_SYS_BLOCK:-}"
    if [ -z "$_pbp_sys" ]; then
        if [ -n "$ROOT" ]; then _pbp_sys="$ROOT/sys/class/block"; else _pbp_sys="/sys/class/block"; fi
    fi
    [ -d "$_pbp_sys" ] || return 1
    for _pbp_u in "$_pbp_sys"/sd*[0-9]*/uevent; do
        [ -r "$_pbp_u" ] || continue
        while IFS= read -r _pbp_line; do
            case "$_pbp_line" in
                "PARTNAME=$_pbp_name")
                    _pbp_base=${_pbp_u%/uevent}
                    _pbp_base=${_pbp_base##*/}
                    rpath "/dev/$_pbp_base"
                    return 0
                    ;;
            esac
        done <"$_pbp_u"
    done
    return 1
}

# resolve target device; prints path (or empty)
part_dev_resolve() {
    _pd_part=$1
    _pd_cand=""
    case "$_pd_part" in
        boot) _pd_cand="${BOOT_PART_DEV:-}" ;;
        recovery) _pd_cand="${RECOVERY_PART_DEV:-}" ;;
        system) _pd_cand="${SYSTEM_PART_DEV:-}" ;;
    esac
    if [ -z "$_pd_cand" ] && [ -n "${PART_DEV_OVERRIDE:-}" ]; then
        _pd_cand="$PART_DEV_OVERRIDE"
    fi
    if [ -z "$_pd_cand" ] && [ "$_pd_part" = "$TARGET_PART" ] && [ -n "${TARGET_PART_DEV:-}" ]; then
        _pd_cand="$TARGET_PART_DEV"
    fi
    if [ -n "$_pd_cand" ] && [ -e "$_pd_cand" ]; then
        printf '%s' "$_pd_cand"
        return 0
    fi
    for _pd_p in "$(rpath "/dev/disk/by-partlabel/$_pd_part")" \
                 "$(rpath "/dev/block/by-name/$_pd_part")" \
                 "$(rpath "/dev/block/bootdevice/by-name/$_pd_part")"; do
        if [ -e "$_pd_p" ]; then
            printf '%s' "$_pd_p"
            return 0
        fi
    done
    if _pd_p=$(part_dev_by_partname "$_pd_part" 2>/dev/null) && [ -n "$_pd_p" ] && [ -e "$_pd_p" ]; then
        printf '%s' "$_pd_p"
        return 0
    fi
    return 1
}

resolve_target_dev() {
    _rt_part="${1:-$TARGET_PART}"
    _rt_dev=$(part_dev_resolve "$_rt_part" 2>/dev/null) || _rt_dev=""
    if [ -n "$_rt_dev" ]; then
        printf '%s' "$_rt_dev"
        return 0
    fi
    printf '%s' "$(rpath "/dev/block/by-name/$TARGET_PART")"
}

part_size_for() { # $1 = partition name -> size bytes
    if [ -n "${PART_SIZE_OVERRIDE:-}" ] && is_uint "$PART_SIZE_OVERRIDE" && [ "$PART_SIZE_OVERRIDE" -gt 0 ]; then
        printf '%s' "$PART_SIZE_OVERRIDE"
        return 0
    fi
    case "$1" in
        boot) if [ -n "${BOOT_PART_SIZE:-}" ] && is_uint "$BOOT_PART_SIZE" && [ "$BOOT_PART_SIZE" -gt 0 ]; then printf '%s' "$BOOT_PART_SIZE"; return 0; fi ;;
        recovery) if [ -n "${RECOVERY_PART_SIZE:-}" ] && is_uint "$RECOVERY_PART_SIZE" && [ "$RECOVERY_PART_SIZE" -gt 0 ]; then printf '%s' "$RECOVERY_PART_SIZE"; return 0; fi ;;
        system) if [ -n "${SYSTEM_PART_SIZE:-}" ] && is_uint "$SYSTEM_PART_SIZE" && [ "$SYSTEM_PART_SIZE" -gt 0 ]; then printf '%s' "$SYSTEM_PART_SIZE"; return 0; fi ;;
    esac
    _pdp=$(part_dev_resolve "$1" 2>/dev/null) || _pdp=""
    if [ -z "$_pdp" ] || [ ! -e "$_pdp" ]; then
        printf ''
        return 1
    fi
    _ps_real="$_pdp"
    if have readlink; then
        _ps_r=$(readlink -f "$_pdp" 2>/dev/null)
        [ -n "$_ps_r" ] && _ps_real="$_ps_r"
    fi
    _ps_name=${_ps_real##*/}
    for _ps_base in "${NETREC_SYS_BLOCK:-}" "$(rpath /sys/class/block)"; do
        [ -n "$_ps_base" ] || continue
        if [ -r "$_ps_base/$_ps_name/size" ]; then
            _ps_sec=$(tr -d ' \t\r\n' <"$_ps_base/$_ps_name/size" 2>/dev/null)
            if is_uint "$_ps_sec" && [ "$_ps_sec" -gt 0 ]; then
                printf '%s' "$((_ps_sec * 512))"
                return 0
            fi
        fi
    done
    if [ -f "$_pdp" ]; then
        _ps_sz=$(wc -c <"$_pdp" 2>/dev/null | tr -d ' ')
        if is_uint "$_ps_sz"; then
            printf '%s' "$_ps_sz"
            return 0
        fi
    fi
    if have blockdev; then
        _ps_sz=$(blockdev --getsize64 "$_pdp" 2>/dev/null)
        if is_uint "$_ps_sz"; then
            printf '%s' "$_ps_sz"
            return 0
        fi
    fi
    printf ''
    return 1
}

md5_tool() {
    if have md5sum; then
        printf 'sum'
    elif have busybox; then
        printf 'busybox'
    else
        printf ''
    fi
}

md5_file_raw() { # $1 = path
    _mf_tool=$(md5_tool)
    [ -n "$_mf_tool" ] || { printf ''; return 1; }
    if [ "$_mf_tool" = "sum" ]; then
        md5sum "$1" 2>/dev/null | cut -d' ' -f1
    else
        busybox md5sum "$1" 2>/dev/null | cut -d' ' -f1
    fi
}

md5_prefix_raw() { # $1 = device/path, $2 = bytes
    _mp_dev=$1; _mp_bytes=$2
    _mp_tool=$(md5_tool)
    [ -n "$_mp_tool" ] || { printf ''; return 1; }
    if [ "$_mp_tool" = "sum" ]; then
        head -c "$_mp_bytes" "$_mp_dev" 2>/dev/null | md5sum 2>/dev/null | cut -d' ' -f1
    else
        head -c "$_mp_bytes" "$_mp_dev" 2>/dev/null | busybox md5sum 2>/dev/null | cut -d' ' -f1
    fi
}

md5_cache_lock() {
    _mcl_i=0
    while ! mkdir "$MD5_CACHE.lock" 2>/dev/null; do
        _mcl_p=$(cat "$MD5_CACHE.lock/pid" 2>/dev/null)
        if [ -n "$_mcl_p" ] && ! kill -0 "$_mcl_p" 2>/dev/null; then
            rm -rf "$MD5_CACHE.lock" 2>/dev/null
            continue
        fi
        if [ "$_mcl_i" -ge 20 ]; then
            return 1
        fi
        sleep 0.05 2>/dev/null || true
        _mcl_i=$((_mcl_i + 1))
    done
    printf '%s\n' "$$" >"$MD5_CACHE.lock/pid" 2>/dev/null
    return 0
}

md5_cache_unlock() {
    rm -rf "$MD5_CACHE.lock" 2>/dev/null
    return 0
}

md5_cached() { # $1 = path
    _p="$1"
    [ -r "$_p" ] || { printf -- '-'; return 0; }
    _size=$(file_size_bytes "$_p")
    _mtime=$(stat -c %Y "$_p" 2>/dev/null || echo 0)
    _key="$_p|$_size|$_mtime"
    if [ -f "$MD5_CACHE" ]; then
        _known=$(grep -F "$_key|" "$MD5_CACHE" 2>/dev/null | head -1 | cut -d'|' -f4)
        if [ -n "$_known" ]; then
            printf '%s' "$_known"
            return 0
        fi
    fi
    _md5=$(md5_file_raw "$_p")
    if [ -n "$_md5" ]; then
        if md5_cache_lock; then
            printf '%s|%s\n' "$_key" "$_md5" >>"$MD5_CACHE" 2>/dev/null
            md5_cache_unlock
        fi
        printf '%s' "$_md5"
    else
        printf -- '-'
    fi
}

# bootimg_status <path> -> prints 1 (valid) / 0 (invalid) / na
bootimg_status() {
    _bs_path=$1
    _bs_head=$(dd if="$_bs_path" bs=1 count=8 2>/dev/null)
    [ "$_bs_head" = "ANDROID!" ] || { printf '0'; return 0; }
    _bs_fields=$(dd if="$_bs_path" bs=1 skip=8 count=40 2>/dev/null | od -An -tu4 2>/dev/null)
    # shellcheck disable=SC2086
    set -- $_bs_fields
    if [ "$#" -lt 9 ]; then
        printf '0'
        return 0
    fi
    _bs_kernel_size=$1
    _bs_ramdisk_size=$3
    _bs_second_size=$5
    _bs_page_size=$8
    _bs_hdr_ver=$9
    case "$_bs_page_size" in
        2048|4096|8192|16384) ;;
        *) printf '0'; return 0 ;;
    esac
    case "$_bs_hdr_ver" in
        0|1|2|3|4) ;;
        *) printf '0'; return 0 ;;
    esac
    for _bs_n in "$_bs_kernel_size" "$_bs_ramdisk_size" "$_bs_second_size"; do
        case "$_bs_n" in ''|*[!0-9]*) printf '0'; return 0 ;; esac
        if [ "$_bs_n" -gt 1073741824 ]; then printf '0'; return 0; fi
    done
    if [ "$_bs_kernel_size" -eq 0 ] && [ "$_bs_ramdisk_size" -eq 0 ]; then
        printf '0'
        return 0
    fi
    _bs_total=$(file_size_bytes "$_bs_path")
    is_uint "$_bs_total" || _bs_total=0
    _bs_pg=$_bs_page_size
    _bs_a1=$(( (_bs_kernel_size + _bs_pg - 1) / _bs_pg * _bs_pg ))
    _bs_a2=$(( (_bs_ramdisk_size + _bs_pg - 1) / _bs_pg * _bs_pg ))
    _bs_a3=$(( (_bs_second_size + _bs_pg - 1) / _bs_pg * _bs_pg ))
    _bs_need=$(( _bs_pg + _bs_a1 + _bs_a2 + _bs_a3 ))
    if [ "$_bs_hdr_ver" -le 2 ]; then
        if [ "$_bs_total" -lt "$_bs_need" ]; then
            printf '0'
            return 0
        fi
    else
        if [ "$_bs_total" -lt "$_bs_pg" ]; then
            printf '0'
            return 0
        fi
    fi
    printf '1'
    return 0
}

# ---------------------------------------------------------------------------
# images
# ---------------------------------------------------------------------------
cmd_images() {
    _found=0
    for d in $IMAGES_DIRS; do
        _dir=$(rpath "$d")
        [ -d "$_dir" ] || continue
        for f in "$_dir"/*.img; do
            [ -f "$f" ] || continue
            _name=$(basename "$f")
            _size=$(file_size_bytes "$f")
            _mtime=$(stat -c %Y "$f" 2>/dev/null || echo 0)
            _md5=$(md5_cached "$f")
            printf 'image|%s|%s|%s|%s|%s\n' "$_name" "$_size" "$_md5" "$f" "$_mtime"
            _found=$((_found + 1))
        done
    done
    log "scan-images: $_found image(s)"
}

cmd_scan_images() {
    rm -f "$MD5_CACHE" 2>/dev/null
    cmd_images
}

cmd_image_check() {
    _ic_arg=${1:-}
    _ic_target=${2:-}
    if ! part_valid "$_ic_target"; then
        printf 'ok=0\nname=%s\nsize=\nmd5=\ntarget=%s\npart_size=\npart_dev=\nbootimg=\nrisk=\nerror=bad-target\n' \
            "$_ic_arg" "$_ic_target"
        return 1
    fi
    _ic_risk=$(part_risk "$_ic_target")
    if ! resolve_image_arg "$_ic_arg"; then
        printf 'ok=0\nname=%s\nsize=\nmd5=\ntarget=%s\npart_size=\npart_dev=\nbootimg=na\nrisk=%s\nerror=%s\n' \
            "$_ic_arg" "$_ic_target" "$_ic_risk" "$_ri_err"
        return 1
    fi
    _ic_path=$_ri_path
    _ic_name=$_ri_name
    _ic_size=$(file_size_bytes "$_ic_path")
    is_uint "$_ic_size" || _ic_size=0
    _ic_md5=$(md5_cached "$_ic_path")
    [ "$_ic_md5" = "-" ] && _ic_md5=""
    _ic_dev=$(part_dev_resolve "$_ic_target" 2>/dev/null) || _ic_dev=""
    _ic_psz=""
    if [ -n "$_ic_dev" ]; then
        _ic_psz=$(part_size_for "$_ic_target")
    fi
    if [ "$_ic_target" = "system" ]; then
        _ic_bootimg="na"
    else
        _ic_bootimg=$(bootimg_status "$_ic_path")
    fi
    _ic_err=""
    if [ "$_ic_size" -le 0 ]; then
        _ic_err="empty"
    elif [ -z "$_ic_dev" ] || ! is_uint "$_ic_psz" || [ "$_ic_psz" -le 0 ]; then
        _ic_err="no-partition"
    elif [ "$_ic_size" -gt "$_ic_psz" ]; then
        _ic_err="too-large"
    elif [ "$_ic_target" != "system" ] && [ "$_ic_bootimg" = "0" ]; then
        _ic_err="bad-bootimg"
    elif [ -z "$_ic_md5" ]; then
        _ic_err="md5-failed"
    fi
    printf 'ok=%s\n' "$([ -z "$_ic_err" ] && echo 1 || echo 0)"
    printf 'name=%s\n' "$_ic_name"
    printf 'size=%s\n' "$_ic_size"
    printf 'md5=%s\n' "$_ic_md5"
    printf 'target=%s\n' "$_ic_target"
    printf 'part_size=%s\n' "$_ic_psz"
    printf 'part_dev=%s\n' "$_ic_dev"
    printf 'bootimg=%s\n' "$_ic_bootimg"
    printf 'risk=%s\n' "$_ic_risk"
    printf 'error=%s\n' "$_ic_err"
    [ -z "$_ic_err" ]
}

cmd_image_delete() {
    _id_name=${1:-}
    if ! ensure_lock_free; then
        print_lock_busy
        return 1
    fi
    printf 'name=%s\n' "$_id_name"
    if ! name_valid "$_id_name"; then
        printf 'ok=0\nerror=bad-name\n'
        return 1
    fi
    _id_path=""
    for _id_d in $IMAGES_DIRS; do
        _id_cand="$(rpath "$_id_d")/$_id_name"
        if [ -f "$_id_cand" ]; then
            _id_path="$_id_cand"
            break
        fi
    done
    if [ -z "$_id_path" ]; then
        printf 'ok=0\nerror=not-found\n'
        return 1
    fi
    if ! rm -f "$_id_path" 2>/dev/null; then
        printf 'ok=0\nerror=io-error\n'
        return 1
    fi
    log "image-delete: $_id_name"
    printf 'ok=1\n'
    return 0
}

# ---------------------------------------------------------------------------
# flash helpers / worker
# ---------------------------------------------------------------------------
_f_state="idle"; _f_pct=0; _f_written=0; _f_total=0; _f_speed=0
_f_phase=""; _f_vmd5=""; _f_err=""; _f_msg=""; _f_opid=""; _f_owner=""
_f_sim=0; _f_snap=""; _f_err_token=""; _f_image=""; _f_target=""
_f_dryrun=0; _f_md5=""

flash_state_emit() {
    {
        printf 'state=%s\n' "$_f_state"
        printf 'percent=%s\n' "$_f_pct"
        printf 'written=%s\n' "$_f_written"
        printf 'total=%s\n' "$_f_total"
        printf 'speed=%s\n' "$_f_speed"
        printf 'image=%s\n' "$_f_image"
        printf 'target=%s\n' "$_f_target"
        printf 'dryrun=%s\n' "$_f_dryrun"
        printf 'phase=%s\n' "$_f_phase"
        printf 'verify_md5=%s\n' "$_f_vmd5"
        printf 'image_md5=%s\n' "$_f_md5"
        if [ -n "$_f_err" ]; then
            printf 'error=%s\n' "$_f_err"
        fi
        if [ -n "$_f_err_token" ]; then
            printf 'error_token=%s\n' "$_f_err_token"
        fi
        printf 'message=%s\n' "$_f_msg"
        printf 'opid=%s\n' "$_f_opid"
        printf 'owner=%s\n' "$_f_owner"
        printf 'simulated=%s\n' "$_f_sim"
        if [ -n "$_f_snap" ]; then
            printf 'snapshot=%s\n' "$_f_snap"
        fi
    } | write_state_atomic "$FLASH_STATE"
}

flash_fail_precheck() { # $1=error token, $2=error message
    _f_state="error"
    _f_phase="precheck"
    _f_err=$1
    _f_err_token=$1
    _f_msg=$2
    flash_state_emit
    printf 'state=error\nerror=%s\n' "$2"
    log "flash-start: error $1: $2"
}

snapshot_preflash() { # $1 part, $2 dev, $3 size; sets SNAP_NAME; 0 ok/skip, 1 fail
    SNAP_NAME=""
    _sp_part=$1; _sp_dev=$2; _sp_size=$3
    [ "${PREFLASH_SNAPSHOT:-1}" = "0" ] && return 0
    case "$_sp_part" in
        boot|recovery) ;;
        *) return 0 ;;
    esac
    _sp_free=$(cache_free_bytes)
    _sp_need=$((_sp_size + 16777216))
    if [ "$_sp_free" -lt "$_sp_need" ]; then
        log "flash: preflash snapshot skipped: free=$_sp_free need=$_sp_need"
        return 0
    fi
    _sp_dir=$(rpath "$BACKUP_DIR")
    mkdir -p "$_sp_dir" 2>/dev/null || { log "flash: snapshot mkdir failed"; return 1; }
    _sp_ts=$(date +%Y%m%d-%H%M%S 2>/dev/null || echo 0)
    _sp_name="preflash-${_sp_part}-${_sp_ts}.img"
    _sp_dst="$_sp_dir/$_sp_name"
    if [ -e "$_sp_dst" ]; then
        _sp_name="preflash-${_sp_part}-${_sp_ts}-$$.img"
        _sp_dst="$_sp_dir/$_sp_name"
    fi
    _sp_tmp="$_sp_dir/.$_sp_name.part.$$"
    if ! head -c "$_sp_size" "$_sp_dev" >"$_sp_tmp" 2>/dev/null; then
        rm -f "$_sp_tmp" 2>/dev/null
        log "flash: snapshot read failed dev=$_sp_dev"
        return 1
    fi
    _sp_got=$(file_size_bytes "$_sp_tmp")
    if [ "$_sp_got" != "$_sp_size" ]; then
        rm -f "$_sp_tmp" 2>/dev/null
        log "flash: snapshot size mismatch got=$_sp_got want=$_sp_size"
        return 1
    fi
    sync 2>/dev/null || true
    if ! mv -f "$_sp_tmp" "$_sp_dst" 2>/dev/null; then
        rm -f "$_sp_tmp" 2>/dev/null
        return 1
    fi
    SNAP_NAME="$_sp_name"
    log "flash: preflash snapshot $_sp_name ($_sp_size bytes)"
    return 0
}

cmd_flash_start() {
    _fs_arg_img=${1:-}
    [ "$#" -gt 0 ] && shift
    _fs_target=""
    _fs_dry=$FLASH_DRYRUN
    _fs_confirm=0
    _fs_danger=0
    _fs_owner="$OWNER_DEFAULT"
    while [ "$#" -gt 0 ]; do
        _fs_a=$1
        shift
        case "$_fs_a" in
            *=*)
                _fs_k=${_fs_a%%=*}
                _fs_v=${_fs_a#*=}
                case "$_fs_k" in
                    dryrun) _fs_dry=$_fs_v ;;
                    confirm) _fs_confirm=$_fs_v ;;
                    danger_ack) _fs_danger=$_fs_v ;;
                    owner) _fs_owner=$_fs_v ;;
                    target) _fs_target=$_fs_v ;;
                    *) ;;
                esac
                ;;
            *)
                if [ -z "$_fs_target" ]; then
                    _fs_target=$_fs_a
                fi
                ;;
        esac
    done
    [ -n "$_fs_target" ] || _fs_target="$TARGET_PART"
    case "$_fs_owner" in gui|web) ;; *) _fs_owner="gui" ;; esac
    _fs_sim=0
    [ "$_fs_dry" = "1" ] && _fs_sim=1

    _f_image=$(basename "${_fs_arg_img:-?}")
    _f_target="$_fs_target"
    _f_dryrun="$_fs_dry"
    _f_owner="$_fs_owner"
    _f_opid=""
    _f_phase="precheck"
    _f_vmd5=""; _f_md5=""; _f_snap=""; _f_err=""; _f_err_token=""
    _f_pct=0; _f_written=0; _f_total=0; _f_speed=0; _f_sim="$_fs_sim"
    _f_msg=""

    case "$_fs_dry" in
        0|1) ;;
        *)
            _f_state="error"; _f_err="bad-mode"; _f_err_token="bad-mode"
            _f_msg="非法 dryrun 模式"
            flash_state_emit
            printf 'state=error\nerror=bad-mode\n'
            return 1
            ;;
    esac

    if ! part_valid "$_fs_target"; then
        _f_state="error"; _f_err="bad-target"; _f_err_token="bad-target"
        _f_msg="目标分区不在白名单: $_fs_target"
        flash_state_emit
        printf 'state=error\nerror=bad-target\n'
        log "flash-start: bad target $_fs_target"
        return 1
    fi

    if ! resolve_image_arg "$_fs_arg_img"; then
        _f_state="error"; _f_err="$_ri_msg"; _f_err_token="$_ri_err"
        _f_msg="$_ri_msg"
        flash_state_emit
        printf 'state=error\nerror=%s\n' "$_ri_msg"
        log "flash-start: $_ri_msg"
        return 1
    fi
    _fs_path=$_ri_path
    _fs_img_name=$_ri_name
    _f_image="$_fs_img_name"
    _f_total=$(file_size_bytes "$_fs_path")
    is_uint "$_f_total" || _f_total=0
    if [ "$_f_total" -le 0 ]; then
        _f_state="error"; _f_err="镜像为空: $_fs_path"; _f_err_token="empty"
        _f_msg="$_f_err"
        flash_state_emit
        printf 'state=error\nerror=%s\n' "$_f_err"
        log "flash-start: $_f_err"
        return 1
    fi
    _fs_md5=$(md5_cached "$_fs_path")
    [ "$_fs_md5" = "-" ] && _fs_md5=""
    _f_md5="$_fs_md5"

    if [ "$_fs_dry" != "1" ]; then
        if [ "$_fs_confirm" != "1" ]; then
            _f_state="error"; _f_err="confirm-required"; _f_err_token="confirm-required"
            _f_msg="正式刷写需要 confirm=1"
            flash_state_emit
            printf 'state=error\nerror=confirm-required\nmessage=%s\n' "$_f_msg"
            log "flash-start: confirm-required"
            return 1
        fi
        if [ "$_fs_target" = "system" ] && [ "$_fs_danger" != "1" ]; then
            _f_state="error"; _f_err="danger-ack-required"; _f_err_token="danger-ack-required"
            _f_msg="写入 system 分区需要 danger_ack=1"
            flash_state_emit
            printf 'state=error\nerror=danger-ack-required\nmessage=%s\n' "$_f_msg"
            log "flash-start: danger-ack-required"
            return 1
        fi
    fi

    _f_opid="op-$(rand_hex 8)"
    _f_phase="precheck"
    _f_state="precheck"
    _f_msg="写入前检查"
    if ! lock_acquire "$_fs_owner" "flash" "$_f_opid" "$_fs_img_name" "$_fs_target" "正在刷写 $_fs_target"; then
        print_lock_busy
        return 1
    fi

    _fs_dev=$(part_dev_resolve "$_fs_target" 2>/dev/null) || _fs_dev=""
    _fs_psz=""
    if [ -n "$_fs_dev" ]; then
        _fs_psz=$(part_size_for "$_fs_target")
    fi
    if [ -z "$_fs_dev" ] || ! is_uint "$_fs_psz" || [ "$_fs_psz" -le 0 ]; then
        flash_fail_precheck "no-partition" "目标分区设备不存在或容量未知: $_fs_target"
        lock_release "$_f_opid"
        return 1
    fi
    if [ "$_f_total" -gt "$_fs_psz" ]; then
        flash_fail_precheck "too-large" "镜像大小超过目标分区容量"
        lock_release "$_f_opid"
        return 1
    fi
    if [ "$_fs_target" != "system" ]; then
        _fs_bi=$(bootimg_status "$_fs_path")
        if [ "$_fs_bi" = "0" ]; then
            flash_fail_precheck "bad-bootimg" "bootimg 头校验失败"
            lock_release "$_f_opid"
            return 1
        fi
    fi
    if [ -z "$_fs_md5" ]; then
        flash_fail_precheck "md5-failed" "无法计算镜像 md5"
        lock_release "$_f_opid"
        return 1
    fi

    if [ "$_fs_dry" != "1" ] && [ "$_fs_target" != "system" ]; then
        if ! snapshot_preflash "$_fs_target" "$_fs_dev" "$_fs_psz"; then
            flash_fail_precheck "snapshot-failed" "写前快照失败"
            lock_release "$_f_opid"
            return 1
        fi
        _f_snap="$SNAP_NAME"
    fi

    _f_phase="write"
    _f_state="running"
    _f_pct=0; _f_written=0; _f_speed=0; _f_err=""; _f_err_token=""
    _f_msg="写入中 dd bs=4M conv=fsync"
    flash_state_emit

    rm -f "$FLASH_PID" 2>/dev/null
    if [ "$_fs_dry" = "1" ]; then
        (
            _f_state="running"; _f_phase="write"; _f_sim="1"
            _w=0; _speed=$((40 * 1024 * 1024))
            while [ "$_w" -lt "$_f_total" ]; do
                _w=$((_w + 4 * 1024 * 1024))
                [ "$_w" -gt "$_f_total" ] && _w=$_f_total
                _f_written=$_w
                _f_pct=$((_w * 100 / _f_total))
                _f_speed=$_speed
                flash_state_emit
                sleep 0.1 2>/dev/null || sleep 1
            done
            _f_state="verifying"; _f_phase="verify"; _f_pct=100
            _f_msg="回读校验（模拟）"
            flash_state_emit
            _f_vmd5="$_f_md5"
            _f_state="done"; _f_phase="done"
            _f_pct=100; _f_written=$_f_total; _f_speed=$_speed
            _f_err=""; _f_err_token=""
            _f_msg="试运行完成（未写入设备）"
            flash_state_emit
            lock_release "$_f_opid"
        ) >/dev/null 2>&1 &
        _f_pid=$!
        echo "$_f_pid" >"$FLASH_PID"
        lock_update_pid "$_f_pid"
    else
        (
            _f_state="running"; _f_phase="write"; _f_sim="0"
            _off=0; _start=$(now_s); _speed=0
            while [ "$_off" -lt "$_f_total" ]; do
                if ! dd if="$_fs_path" of="$_fs_dev" bs=4194304 \
                        skip=$((_off / 4194304)) seek=$((_off / 4194304)) \
                        count=1 conv=fsync 2>/dev/null; then
                    _f_state="error"; _f_phase="write"
                    _f_pct=$((_off * 100 / _f_total)); _f_written=$_off
                    _f_err="dd 写入失败（offset $_off）"
                    _f_err_token="io-error"
                    _f_msg="$_f_err"
                    flash_state_emit
                    lock_release "$_f_opid"
                    exit 1
                fi
                _off=$((_off + 4194304))
                [ "$_off" -gt "$_f_total" ] && _off=$_f_total
                _now=$(now_s); _el=$((_now - _start))
                [ "$_el" -lt 1 ] && _el=1
                _speed=$((_off / _el))
                _f_written=$_off; _f_speed=$_speed
                _f_pct=$((_off * 100 / _f_total))
                flash_state_emit
            done
            sync 2>/dev/null || true
            _f_state="verifying"; _f_phase="verify"; _f_pct=100
            _f_msg="回读校验中"
            flash_state_emit
            _f_vmd5=$(md5_prefix_raw "$_fs_dev" "$_f_total")
            if [ -z "$_f_vmd5" ] || [ "$_f_vmd5" != "$_f_md5" ]; then
                _f_state="error"; _f_phase="verify"
                _f_pct=100; _f_written=$_f_total
                _f_err="verify-failed"; _f_err_token="verify-failed"
                _f_msg="回读校验失败（md5 不一致）"
                flash_state_emit
                log "flash: verify-failed target=$_fs_target readback=$_f_vmd5 want=$_f_md5"
                lock_release "$_f_opid"
                exit 1
            fi
            _f_state="done"; _f_phase="done"; _f_pct=100; _f_written=$_f_total
            _f_err=""; _f_err_token=""
            _f_msg="写入完成（已回读校验）"
            flash_state_emit
            lock_release "$_f_opid"
        ) >/dev/null 2>&1 &
        _f_pid=$!
        echo "$_f_pid" >"$FLASH_PID"
        lock_update_pid "$_f_pid"
    fi
    log "flash-start: img=$_fs_path total=$_f_total target=$_fs_target dev=$_fs_dev dryrun=$_fs_dry md5=$_fs_md5 opid=$_f_opid owner=$_fs_owner"
    return 0
}

cmd_flash_status() {
    if [ -f "$FLASH_STATE" ]; then
        cat "$FLASH_STATE"
    else
        printf 'state=idle\npercent=0\nwritten=0\ntotal=0\nspeed=0\ndryrun=%s\nphase=\nverify_md5=\nerror=\nmessage=\n' "$FLASH_DRYRUN"
    fi
}

cmd_flash_cancel() {
    _fc_img=""; _fc_total=0; _fc_written=0; _fc_pct=0; _fc_opid=""
    _fc_owner=""; _fc_target=""; _fc_dry=$FLASH_DRYRUN; _fc_snap=""; _fc_md5=""
    if [ -f "$FLASH_STATE" ]; then
        _fc_img=$(state_get "$FLASH_STATE" image)
        _fc_total=$(state_get "$FLASH_STATE" total)
        _fc_written=$(state_get "$FLASH_STATE" written)
        _fc_pct=$(state_get "$FLASH_STATE" percent)
        _fc_opid=$(state_get "$FLASH_STATE" opid)
        _fc_owner=$(state_get "$FLASH_STATE" owner)
        _fc_target=$(state_get "$FLASH_STATE" target)
        _fc_snap=$(state_get "$FLASH_STATE" snapshot)
        _fc_md5=$(state_get "$FLASH_STATE" image_md5)
        _fc_dry2=$(state_get "$FLASH_STATE" dryrun)
        [ -n "$_fc_dry2" ] && _fc_dry=$_fc_dry2
    fi
    is_uint "$_fc_total" || _fc_total=0
    is_uint "$_fc_written" || _fc_written=0
    is_uint "$_fc_pct" || _fc_pct=0
    if [ -f "$FLASH_PID" ]; then
        _pid=$(cat "$FLASH_PID" 2>/dev/null)
        if is_uint "$_pid" && [ "$_pid" -gt 0 ]; then
            kill "$_pid" 2>/dev/null
            _n=0
            while [ "$_n" -lt 10 ] && kill -0 "$_pid" 2>/dev/null; do
                sleep 0.05 2>/dev/null || break
                _n=$((_n + 1))
            done
            kill -9 "$_pid" 2>/dev/null
        fi
        rm -f "$FLASH_PID" 2>/dev/null
    fi
    _f_state="cancelled"; _f_phase="cancelled"
    _f_pct=$_fc_pct; _f_written=$_fc_written; _f_total=$_fc_total
    _f_image=$_fc_img; _f_target=$_fc_target; _f_dryrun=$_fc_dry
    _f_opid=$_fc_opid; _f_owner=$_fc_owner; _f_snap=$_fc_snap; _f_md5=$_fc_md5
    _f_speed=0; _f_vmd5=""; _f_err=""; _f_err_token=""
    _f_msg="已中止（未完成）"
    _f_sim=0; [ "$_fc_dry" = "1" ] && _f_sim=1
    flash_state_emit
    if [ -z "$_fc_opid" ]; then _fc_opid=$(lk_get opid); fi
    lock_release "$_fc_opid"
    log "flash-cancel: cancelled (percent=${_fc_pct}% written=${_fc_written}/${_fc_total})"
    cat "$FLASH_STATE" 2>/dev/null
    return 0
}

cmd_flash_clear() {
    if [ -d "$LOCK_DIR" ] && ! lock_cleanup_stale; then
        lock_read_vars
        if [ "${LK_OP:-}" = "flash" ]; then
            printf 'ok=0\nerror=busy\nmessage=刷写进行中，无法清除状态\n'
            return 1
        fi
    fi
    if [ -f "$FLASH_STATE" ]; then
        _fcs=$(state_get "$FLASH_STATE" state)
        case "$_fcs" in
            running|verifying|precheck)
                if [ -f "$FLASH_PID" ]; then
                    _pid=$(cat "$FLASH_PID" 2>/dev/null)
                    if is_uint "$_pid" && kill -0 "$_pid" 2>/dev/null; then
                        printf 'ok=0\nerror=busy\nmessage=刷写进行中，无法清除状态\n'
                        return 1
                    fi
                fi
                ;;
        esac
    fi
    if [ -f "$FLASH_PID" ]; then
        _pid=$(cat "$FLASH_PID" 2>/dev/null)
        is_uint "$_pid" && kill "$_pid" 2>/dev/null
    fi
    rm -f "$FLASH_STATE" "$FLASH_PID" 2>/dev/null
    return 0
}

# ---------------------------------------------------------------------------
# backup
# ---------------------------------------------------------------------------
backup_partition_of() {
    case "$1" in
        recovery-orig.img) printf 'recovery' ;;
        preflash-boot-*.img|boot-*.img) printf 'boot' ;;
        preflash-recovery-*.img|recovery-*.img) printf 'recovery' ;;
        preflash-system-*.img|system-*.img) printf 'system' ;;
        *) printf 'unknown' ;;
    esac
}

# find_backup_path <name> sets _bk_path, _bk_legacy (0/1), _bk_stock (0/1), _bk_source
find_backup_path() {
    _fb_name=$1
    _bk_path=""; _bk_legacy=0; _bk_stock=0; _bk_source=""
    _fb_p="$(rpath "$BACKUP_DIR")/$_fb_name"
    if [ -f "$_fb_p" ]; then
        _bk_path="$_fb_p"
        _bk_source="cache"
        [ "$_fb_name" = "recovery-orig.img" ] && _bk_stock=1
        return 0
    fi
    if [ "$_fb_name" = "recovery-orig.img" ]; then
        for _fb_c in "$(rpath "$ROLLBACK_IMG")" "$(rpath /images/recovery-orig.img)"; do
            if [ -f "$_fb_c" ]; then
                _bk_path="$_fb_c"
                _bk_legacy=1
                _bk_stock=1
                case "$_fb_c" in
                    "$(rpath /cache)"/*) _bk_source="cache" ;;
                    *) _bk_source="ram" ;;
                esac
                return 0
            fi
        done
    fi
    return 1
}

backup_state_emit() {
    {
        printf 'state=%s\n' "$_b_state"
        printf 'percent=%s\n' "$_b_pct"
        printf 'written=%s\n' "$_b_written"
        printf 'total=%s\n' "$_b_total"
        printf 'speed=%s\n' "$_b_speed"
        printf 'partition=%s\n' "$_b_partition"
        printf 'name=%s\n' "$_b_name"
        printf 'dest=%s\n' "$_b_dest"
        printf 'md5=%s\n' "$_b_md5"
        printf 'error=%s\n' "$_b_err"
        printf 'message=%s\n' "$_b_msg"
        printf 'opid=%s\n' "$_b_opid"
        printf 'owner=%s\n' "$_b_owner"
        printf 'phase=%s\n' "$_b_phase"
        printf 'token=%s\n' "${_b_token:-}"
        printf 'expires_at=%s\n' "${_b_expires_at:-}"
        printf 'expires_in=%s\n' "${_b_expires_in:-}"
        printf 'url=%s\n' "${_b_url:-}"
    } | write_state_atomic "$BACKUP_STATE"
}

# offer_cleanup_expired: read-path lazy cleanup of expired stream offers
offer_cleanup_expired() {
    [ -f "$STREAM_OFFER" ] || return 0
    _oce_exp=$(state_get "$STREAM_OFFER" expires)
    _oce_now=$(now_s)
    if is_uint "$_oce_exp" && [ "$_oce_now" -lt "$_oce_exp" ]; then
        return 0
    fi
    _oce_part=$(state_get "$STREAM_OFFER" partition)
    _oce_name=$(state_get "$STREAM_OFFER" name)
    _oce_opid=$(state_get "$STREAM_OFFER" opid)
    _oce_owner=$(state_get "$STREAM_OFFER" owner)
    if [ -f "$STREAM_PIDFILE" ]; then
        _oce_pid=$(cat "$STREAM_PIDFILE" 2>/dev/null)
        if is_uint "$_oce_pid" && [ "$_oce_pid" -gt 0 ] && [ "$_oce_pid" != "$$" ] &&
           kill -0 "$_oce_pid" 2>/dev/null; then
            kill "$_oce_pid" 2>/dev/null
        fi
        rm -f "$STREAM_PIDFILE" 2>/dev/null
    fi
    rm -f "$STREAM_OFFER" 2>/dev/null
    _b_state="cancelled"; _b_phase="cancelled"; _b_pct=0; _b_written=0
    _b_total=0; _b_speed=0; _b_partition=$_oce_part; _b_name=$_oce_name
    _b_dest="stream"; _b_md5=""; _b_err="token-expired"
    _b_msg="流式令牌已过期"; _b_opid=$_oce_opid; _b_owner=$_oce_owner
    _b_token=""; _b_expires_at=""; _b_expires_in=0; _b_url=""
    backup_state_emit
    lock_release "$_oce_opid"
    log "backup-stream: offer expired token opid=$_oce_opid"
    return 0
}

cmd_backup_list() {
    _bl_dir=$(rpath "$BACKUP_DIR")
    if [ -d "$_bl_dir" ]; then
        for _bl_f in "$_bl_dir"/*.img; do
            [ -f "$_bl_f" ] || continue
            _bl_name=$(basename "$_bl_f")
            _bl_part=$(backup_partition_of "$_bl_name")
            _bl_size=$(file_size_bytes "$_bl_f")
            _bl_mtime=$(stat -c %Y "$_bl_f" 2>/dev/null || echo 0)
            _bl_md5=$(md5_cached "$_bl_f")
            [ "$_bl_md5" = "-" ] && _bl_md5=""
            _bl_stock=0
            [ "$_bl_name" = "recovery-orig.img" ] && _bl_stock=1
            printf 'backup|%s|%s|%s|%s|%s|stock=%s|source=%s\n' \
                "$_bl_name" "$_bl_part" "$_bl_size" "$_bl_md5" "$_bl_mtime" \
                "$_bl_stock" "$BACKUP_DIR/$_bl_name"
        done
    fi
    return 0
}

cmd_backup_start() {
    _bs_part=""
    _bs_dest="cache"
    _bs_name=""
    _bs_overwrite=0
    _bs_owner="$OWNER_DEFAULT"
    while [ "$#" -gt 0 ]; do
        _bs_a=$1
        shift
        case "$_bs_a" in
            *=*)
                _bs_k=${_bs_a%%=*}
                _bs_v=${_bs_a#*=}
                case "$_bs_k" in
                    dest) _bs_dest=$_bs_v ;;
                    name) _bs_name=$_bs_v ;;
                    overwrite) _bs_overwrite=$_bs_v ;;
                    owner) _bs_owner=$_bs_v ;;
                    *) ;;
                esac
                ;;
            *)
                if [ -z "$_bs_part" ]; then
                    _bs_part=$_bs_a
                elif [ "$_bs_dest" = "cache" ] && { [ "$_bs_a" = "cache" ] || [ "$_bs_a" = "stream" ]; }; then
                    _bs_dest=$_bs_a
                fi
                ;;
        esac
    done
    case "$_bs_owner" in gui|web) ;; *) _bs_owner="gui" ;; esac
    if ! part_valid "$_bs_part"; then
        printf 'ok=0\nerror=bad-target\n'
        return 1
    fi
    case "$_bs_dest" in cache|stream) ;; *)
        printf 'ok=0\nerror=bad-dest\n'
        return 1
        ;;
    esac
    if [ "$_bs_dest" = "cache" ] && [ "$_bs_part" = "system" ]; then
        printf 'ok=0\nerror=stream-only\nmessage=system 分区较大，只能直接保存到电脑\n'
        return 1
    fi
    if [ -z "$_bs_name" ]; then
        _bs_name="${_bs_part}-$(date +%Y%m%d-%H%M%S 2>/dev/null || echo 0).img"
    fi
    if ! name_valid "$_bs_name"; then
        printf 'ok=0\nerror=bad-name\n'
        return 1
    fi
    _bs_dev=$(part_dev_resolve "$_bs_part" 2>/dev/null) || _bs_dev=""
    _bs_psz=""
    if [ -n "$_bs_dev" ]; then
        _bs_psz=$(part_size_for "$_bs_part")
    fi
    if [ -z "$_bs_dev" ] || ! is_uint "$_bs_psz" || [ "$_bs_psz" -le 0 ]; then
        printf 'ok=0\nerror=no-partition\n'
        return 1
    fi
    if [ "$_bs_dest" = "cache" ]; then
        _bs_free=$(cache_free_bytes)
        _bs_need=$((_bs_psz + 16777216))
        if [ "$_bs_free" -lt "$_bs_need" ]; then
            printf 'ok=0\nerror=no-space\nmessage=/cache 空间不足\n'
            return 1
        fi
    fi
    _bs_op="backup"
    [ "$_bs_dest" = "stream" ] && _bs_op="backup-stream"
    _bs_opid="op-$(rand_hex 8)"
    if ! lock_acquire "$_bs_owner" "$_bs_op" "$_bs_opid" "$_bs_name" "$_bs_part" "正在备份 $_bs_part"; then
        print_lock_busy
        return 1
    fi
    if [ "$_bs_dest" = "cache" ]; then
        _bs_dir=$(rpath "$BACKUP_DIR")
        if [ -f "$_bs_dir/$_bs_name" ] && [ "$_bs_overwrite" != "1" ]; then
            lock_release "$_bs_opid"
            printf 'ok=0\nerror=exists\nmessage=备份已存在\n'
            return 1
        fi
        mkdir -p "$_bs_dir" 2>/dev/null || {
            lock_release "$_bs_opid"
            printf 'ok=0\nerror=io-error\n'
            return 1
        }
        _b_state="running"; _b_pct=0; _b_written=0; _b_total=$_bs_psz
        _b_speed=0; _b_partition=$_bs_part; _b_name=$_bs_name; _b_dest="cache"
        _b_md5=""; _b_err=""; _b_msg="备份中"; _b_opid=$_bs_opid
        _b_owner=$_bs_owner; _b_phase="write"
        _b_token=""; _b_expires_at=""; _b_expires_in=0; _b_url=""
        backup_state_emit
        rm -f "$BACKUP_PID" 2>/dev/null
        _bs_tmp="$_bs_dir/.$_bs_name.part.$$"
        (
            _b_state="running"; _b_phase="write"
            _off=0; _blk=0; _start=$(now_s); _speed=0
            : >"$_bs_tmp" 2>/dev/null || {
                _b_state="error"; _b_err="io-error"; _b_msg="无法创建备份临时文件"
                backup_state_emit
                lock_release "$_bs_opid"
                exit 1
            }
            while [ "$_off" -lt "$_bs_psz" ]; do
                _rem=$((_bs_psz - _off))
                _chunk="$_bs_tmp.chunk"
                if ! dd if="$_bs_dev" bs=4194304 skip=$_blk count=1 of="$_chunk" 2>/dev/null; then
                    _b_state="error"; _b_phase="write"; _b_pct=$((_off * 100 / _bs_psz))
                    _b_written=$_off; _b_err="io-error"; _b_msg="dd 读取失败"
                    backup_state_emit
                    rm -f "$_chunk" "$_bs_tmp" 2>/dev/null
                    lock_release "$_bs_opid"
                    exit 1
                fi
                _got=$(file_size_bytes "$_chunk")
                is_uint "$_got" || _got=0
                if [ "$_got" -gt "$_rem" ]; then _got=$_rem; fi
                if [ "$_got" -le 0 ]; then
                    _b_state="error"; _b_phase="write"; _b_err="io-error"
                    _b_msg="备份读取不足"
                    backup_state_emit
                    rm -f "$_chunk" "$_bs_tmp" 2>/dev/null
                    lock_release "$_bs_opid"
                    exit 1
                fi
                head -c "$_got" "$_chunk" >>"$_bs_tmp" 2>/dev/null
                rm -f "$_chunk" 2>/dev/null
                _off=$((_off + _got)); _blk=$((_blk + 1))
                _now=$(now_s); _el=$((_now - _start)); [ "$_el" -lt 1 ] && _el=1
                _speed=$((_off / _el))
                _b_written=$_off; _b_speed=$_speed; _b_pct=$((_off * 100 / _bs_psz))
                backup_state_emit
            done
            _b_state="verifying"; _b_phase="verify"; _b_pct=100; _b_written=$_bs_psz
            _b_msg="计算 md5"
            backup_state_emit
            _b_md5=$(md5_file_raw "$_bs_tmp")
            if [ -z "$_b_md5" ]; then
                _b_state="error"; _b_phase="verify"; _b_err="md5-failed"
                _b_msg="md5 计算失败"
                backup_state_emit
                rm -f "$_bs_tmp" 2>/dev/null
                lock_release "$_bs_opid"
                exit 1
            fi
            sync 2>/dev/null || true
            if ! mv -f "$_bs_tmp" "$_bs_dir/$_bs_name" 2>/dev/null; then
                _b_state="error"; _b_phase="verify"; _b_err="io-error"
                _b_msg="无法写入备份文件"
                backup_state_emit
                rm -f "$_bs_tmp" 2>/dev/null
                lock_release "$_bs_opid"
                exit 1
            fi
            _b_state="done"; _b_phase="done"; _b_pct=100; _b_written=$_bs_psz
            _b_speed=$_speed; _b_err=""; _b_msg="备份完成"
            backup_state_emit
            lock_release "$_bs_opid"
        ) >/dev/null 2>&1 &
        _b_pid=$!
        echo "$_b_pid" >"$BACKUP_PID"
        lock_update_pid "$_b_pid"
        log "backup-start: part=$_bs_part dest=cache name=$_bs_name size=$_bs_psz opid=$_bs_opid owner=$_bs_owner"
        printf 'ok=1\nstate=running\nopid=%s\npartition=%s\ndest=cache\nname=%s\ntotal=%s\nowner=%s\n' \
            "$_bs_opid" "$_bs_part" "$_bs_name" "$_bs_psz" "$_bs_owner"
        return 0
    fi

    # stream offer; waiter holds the lock until the token is consumed/expires
    _bs_tok=$(rand_hex 16)
    _bs_exp=$(( $(now_s) + STREAM_TTL ))
    _bs_ip=$(iface_ip "$IFACE")
    [ -z "$_bs_ip" ] && _bs_ip="$STATIC_IP"
    [ -z "$_bs_ip" ] && _bs_ip="127.0.0.1"
    _bs_url="http://${_bs_ip}:${WEB_PORT}/api/backups/stream?token=${_bs_tok}"
    {
        printf 'token=%s\n' "$_bs_tok"
        printf 'partition=%s\n' "$_bs_part"
        printf 'name=%s\n' "$_bs_name"
        printf 'opid=%s\n' "$_bs_opid"
        printf 'owner=%s\n' "$_bs_owner"
        printf 'expires=%s\n' "$_bs_exp"
        printf 'state=offer\n'
    } >"$STREAM_OFFER.tmp.$$" 2>/dev/null
    mv -f "$STREAM_OFFER.tmp.$$" "$STREAM_OFFER" 2>/dev/null
    if [ "$_bs_owner" = "gui" ]; then
        _bs_msg="请在电脑网页端接收"
    else
        _bs_msg="等待网页端接收"
    fi
    _b_state="offer"; _b_pct=0; _b_written=0; _b_total=$_bs_psz
    _b_speed=0; _b_partition=$_bs_part; _b_name=$_bs_name; _b_dest="stream"
    _b_md5=""; _b_err=""; _b_msg="$_bs_msg"; _b_opid=$_bs_opid
    _b_owner=$_bs_owner; _b_phase="offer"
    _b_token=$_bs_tok; _b_expires_at=$_bs_exp; _b_expires_in=$STREAM_TTL
    _b_url=$_bs_url
    lock_update_stream "$_bs_tok" "$_bs_exp"
    backup_state_emit
    (
        _deadline=$_bs_exp; _tok=$_bs_tok; _opid=$_bs_opid
        while :; do
            [ -f "$STREAM_OFFER" ] || break
            _otok=$(state_get "$STREAM_OFFER" token)
            [ "$_otok" = "$_tok" ] || break
            _now=$(now_s)
            if [ "$_now" -ge "$_deadline" ]; then
                rm -f "$STREAM_OFFER" 2>/dev/null
                _b_state="cancelled"; _b_phase="cancelled"
                _b_pct=0; _b_written=0; _b_total=$_bs_psz
                _b_speed=0; _b_partition=$_bs_part; _b_name=$_bs_name
                _b_dest="stream"; _b_md5=""; _b_err="token-expired"
                _b_msg="流式令牌已过期"; _b_opid=$_opid; _b_owner=$_bs_owner
                _b_token=""; _b_expires_at=""; _b_expires_in=0; _b_url=""
                backup_state_emit
                lock_release "$_opid"
                log "backup-stream: offer expired token opid=$_opid"
                break
            fi
            sleep 0.2 2>/dev/null || sleep 1
        done
    ) >/dev/null 2>&1 &
    _bs_wpid=$!
    echo "$_bs_wpid" >"$STREAM_PIDFILE"
    lock_update_pid "$_bs_wpid"
    log "backup-start: part=$_bs_part dest=stream name=$_bs_name opid=$_bs_opid mode=offer ttl=$STREAM_TTL"
    printf 'ok=1\nstate=offer\nopid=%s\npartition=%s\ndest=stream\nname=%s\ntoken=%s\nurl=%s\nexpires=%s\nexpires_in=%s\ntotal=%s\nowner=%s\nmessage=%s\n' \
        "$_bs_opid" "$_bs_part" "$_bs_name" "$_bs_tok" "$_bs_url" "$_bs_exp" "$STREAM_TTL" "$_bs_psz" "$_bs_owner" "$_bs_msg"
    return 0
}

cmd_backup_status() {
    offer_cleanup_expired
    if [ -f "$BACKUP_STATE" ]; then
        cat "$BACKUP_STATE"
    else
        printf 'state=idle\npercent=0\nwritten=0\ntotal=0\nspeed=0\npartition=\nname=\ndest=\nmd5=\nphase=\nerror=\nmessage=\nopid=\nowner=\ntoken=\nexpires_at=\nexpires_in=0\nurl=\n'
    fi
}

cmd_backup_cancel() {
    _bc_opid=$(state_get "$BACKUP_STATE" opid)
    _bc_name=$(state_get "$BACKUP_STATE" name)
    _bc_part=$(state_get "$BACKUP_STATE" partition)
    _bc_dest=$(state_get "$BACKUP_STATE" dest)
    _bc_total=$(state_get "$BACKUP_STATE" total)
    _bc_written=$(state_get "$BACKUP_STATE" written)
    _bc_pct=$(state_get "$BACKUP_STATE" percent)
    _bc_owner=$(state_get "$BACKUP_STATE" owner)
    is_uint "$_bc_total" || _bc_total=0
    is_uint "$_bc_written" || _bc_written=0
    is_uint "$_bc_pct" || _bc_pct=0
    _bc_lockop=$(lk_get op)
    _bc_lockpid=$(lk_get pid)
    for _pf in "$BACKUP_PID" "$STREAM_PIDFILE"; do
        if [ -f "$_pf" ]; then
            _pid=$(cat "$_pf" 2>/dev/null)
            if is_uint "$_pid" && [ "$_pid" -gt 0 ]; then
                kill "$_pid" 2>/dev/null
                _n=0
                while [ "$_n" -lt 10 ] && kill -0 "$_pid" 2>/dev/null; do
                    sleep 0.05 2>/dev/null || break
                    _n=$((_n + 1))
                done
                kill -9 "$_pid" 2>/dev/null
            fi
            rm -f "$_pf" 2>/dev/null
        fi
    done
    # an active stream reader holds the lock with its own pid; stop it too
    if is_uint "$_bc_lockpid" && [ "$_bc_lockpid" -gt 0 ] && [ "$_bc_lockpid" != "$$" ]; then
        case "$_bc_lockop" in
            backup|backup-stream)
                kill "$_bc_lockpid" 2>/dev/null
                _n=0
                while [ "$_n" -lt 10 ] && kill -0 "$_bc_lockpid" 2>/dev/null; do
                    sleep 0.05 2>/dev/null || break
                    _n=$((_n + 1))
                done
                kill -9 "$_bc_lockpid" 2>/dev/null
                ;;
        esac
    fi
    rm -f "$STREAM_OFFER" "$STREAM_ACTIVE" 2>/dev/null
    if [ -n "$_bc_name" ]; then
        _bc_dir=$(rpath "$BACKUP_DIR")
        rm -f "$_bc_dir/.$_bc_name.part."* 2>/dev/null
        rm -f "$_bc_dir/.$_bc_name.part."*.chunk 2>/dev/null
    fi
    if [ -z "$_bc_opid" ]; then _bc_opid=$(lk_get opid); fi
    _b_state="cancelled"; _b_phase="cancelled"
    _b_pct=$_bc_pct; _b_written=$_bc_written; _b_total=$_bc_total
    _b_speed=0; _b_partition=$_bc_part; _b_name=$_bc_name; _b_dest=$_bc_dest
    _b_md5=""; _b_err=""; _b_msg="已取消（未完成）"
    _b_opid=$_bc_opid; _b_owner=$_bc_owner
    _b_token=""; _b_expires_at=""; _b_expires_in=0; _b_url=""
    backup_state_emit
    lock_release "$_bc_opid"
    log "backup-cancel: cancelled name=$_bc_name"
    cat "$BACKUP_STATE" 2>/dev/null
    return 0
}

# backup-stream-read <partition> [token] — raw bytes on stdout, status on stderr
cmd_backup_stream_read() {
    _sr_part=${1:-}
    _sr_tok=${2:-}
    _sr_err_out() {
        log "backup-stream-read: $1"
        printf 'backup-stream-read: error=%s\n' "$1" >&2
    }
    part_valid "$_sr_part" || { _sr_err_out bad-target; return 1; }
    if [ -z "$_sr_tok" ]; then
        _sr_err_out bad-token
        return 1
    fi
    if [ ! -f "$STREAM_OFFER" ]; then
        _sr_err_out bad-token
        return 1
    fi
    _sr_otok=$(state_get "$STREAM_OFFER" token)
    _sr_opart=$(state_get "$STREAM_OFFER" partition)
    _sr_oexp=$(state_get "$STREAM_OFFER" expires)
    _sr_oopid=$(state_get "$STREAM_OFFER" opid)
    _sr_oname=$(state_get "$STREAM_OFFER" name)
    _sr_oowner=$(state_get "$STREAM_OFFER" owner)
    if [ "$_sr_otok" != "$_sr_tok" ] || [ "$_sr_opart" != "$_sr_part" ]; then
        _sr_err_out bad-token
        return 1
    fi
    _sr_now=$(now_s)
    if ! is_uint "$_sr_oexp" || [ "$_sr_now" -ge "$_sr_oexp" ]; then
        rm -f "$STREAM_OFFER" 2>/dev/null
        _b_state="cancelled"; _b_phase="cancelled"; _b_pct=0; _b_written=0
        _b_total=0; _b_speed=0; _b_partition=$_sr_part; _b_name=$_sr_oname
        _b_dest="stream"; _b_md5=""; _b_err="token-expired"
        _b_msg="流式令牌已过期"; _b_opid=$_sr_oopid; _b_owner=$_sr_oowner
        _b_token=""; _b_expires_at=""; _b_expires_in=0; _b_url=""
        backup_state_emit
        lock_release "$_sr_oopid"
        _sr_err_out token-expired
        return 1
    fi
    if [ ! -d "$LOCK_DIR" ]; then
        _sr_err_out lock-busy
        return 1
    fi
    _sr_lock_op=$(lk_get op)
    _sr_lock_opid=$(lk_get opid)
    if [ "$_sr_lock_op" != "backup-stream" ] || [ "$_sr_lock_opid" != "$_sr_oopid" ]; then
        _sr_err_out lock-mismatch
        return 1
    fi
    if ! mv -f "$STREAM_OFFER" "$STREAM_ACTIVE" 2>/dev/null; then
        _sr_err_out bad-token
        return 1
    fi
    _sr_wpid=$(cat "$STREAM_PIDFILE" 2>/dev/null)
    if is_uint "$_sr_wpid" && [ "$_sr_wpid" -gt 0 ] && [ "$_sr_wpid" != "$$" ]; then
        kill "$_sr_wpid" 2>/dev/null
    fi
    rm -f "$STREAM_PIDFILE" 2>/dev/null
    lock_update_pid "$$"

    _sr_dev=$(part_dev_resolve "$_sr_part" 2>/dev/null) || _sr_dev=""
    _sr_psz=""
    if [ -n "$_sr_dev" ]; then
        _sr_psz=$(part_size_for "$_sr_part")
    fi
    if [ -z "$_sr_dev" ] || ! is_uint "$_sr_psz" || [ "$_sr_psz" -le 0 ]; then
        rm -f "$STREAM_ACTIVE" 2>/dev/null
        _b_state="error"; _b_phase="precheck"; _b_pct=0; _b_written=0
        _b_total=0; _b_speed=0; _b_partition=$_sr_part; _b_name=$_sr_oname
        _b_dest="stream"; _b_md5=""; _b_err="no-partition"; _b_msg="分区设备不存在"
        _b_opid=$_sr_oopid; _b_owner=$_sr_oowner
        _b_token=""; _b_expires_at=""; _b_expires_in=0; _b_url=""
        backup_state_emit
        lock_release "$_sr_oopid"
        _sr_err_out no-partition
        return 1
    fi

    _sr_fifo="$RUN/.stream.fifo.$$"
    _sr_chunk="$RUN/.stream.chunk.$$"
    _sr_md5out="$RUN/.stream.md5.$$"
    _sr_fifo_ok=0
    _sr_md5pid=""
    _sr_active=1
    _sr_done=0
    _sr_cleanup() {
        [ "${_sr_done:-0}" = "1" ] && return 0
        _sr_done=1
        if [ -n "${_sr_md5pid:-}" ]; then
            kill "$_sr_md5pid" 2>/dev/null
            rm -f "${_sr_md5out:-}" 2>/dev/null
        fi
        if [ "${_sr_fifo_ok:-0}" = "1" ]; then
            exec 3>&- 2>/dev/null
        fi
        rm -f "${_sr_fifo:-}" "${_sr_chunk:-}" "${_sr_md5out:-}" "$STREAM_ACTIVE" 2>/dev/null
        if [ "${_sr_active:-0}" = "1" ]; then
            _b_state="cancelled"; _b_phase="cancelled"
            _b_pct=0; _b_written=${_sr_off:-0}; _b_total=${_sr_psz:-0}
            _b_speed=0; _b_partition=${_sr_part:-}; _b_name=${_sr_oname:-}
            _b_dest="stream"; _b_md5=""; _b_err="client-abort"
            _b_msg="客户端已断开"; _b_opid=${_sr_oopid:-}; _b_owner=${_sr_oowner:-}
            _b_token=""; _b_expires_at=""; _b_expires_in=0; _b_url=""
            backup_state_emit
            lock_release "${_sr_oopid:-}"
            log "backup-stream-read: client-abort"
        fi
    }
    _sr_on_signal() { _sr_cleanup; exit 1; }
    trap '_sr_on_signal' INT TERM HUP
    rm -f "$_sr_fifo" "$_sr_chunk" "$_sr_md5out" 2>/dev/null
    if mkfifo "$_sr_fifo" 2>/dev/null; then
        _sr_fifo_ok=1
    fi
    _sr_md5pid=""
    if [ "$_sr_fifo_ok" = "1" ]; then
        _sr_mt=$(md5_tool)
        if [ "$_sr_mt" = "sum" ]; then
            ( md5sum <"$_sr_fifo" >"$_sr_md5out" 2>/dev/null ) &
        else
            ( busybox md5sum <"$_sr_fifo" >"$_sr_md5out" 2>/dev/null ) &
        fi
        _sr_md5pid=$!
        exec 3>"$_sr_fifo"
    fi

    _b_state="running"; _b_phase="write"; _b_pct=0; _b_written=0
    _b_total=$_sr_psz; _b_speed=0; _b_partition=$_sr_part
    _b_name=$_sr_oname; _b_dest="stream"; _b_md5=""
    _b_err=""; _b_msg="流式备份中"; _b_opid=$_sr_oopid; _b_owner=$_sr_oowner
    _b_token=""; _b_expires_at=""; _b_expires_in=0; _b_url=""
    backup_state_emit

    _sr_off=0; _sr_blk=0; _sr_start=$(now_s); _sr_speed=0
    _sr_rc=0
    while [ "$_sr_off" -lt "$_sr_psz" ]; do
        _rem=$((_sr_psz - _sr_off))
        if ! dd if="$_sr_dev" bs=4194304 skip=$_sr_blk count=1 of="$_sr_chunk" 2>/dev/null; then
            _sr_rc=2; break
        fi
        _got=$(file_size_bytes "$_sr_chunk")
        is_uint "$_got" || _got=0
        if [ "$_got" -gt "$_rem" ]; then _got=$_rem; fi
        if [ "$_got" -le 0 ]; then
            _sr_rc=2; break
        fi
        if ! head -c "$_got" "$_sr_chunk" 2>/dev/null; then
            _sr_rc=3; break
        fi
        if [ "$_sr_fifo_ok" = "1" ]; then
            if ! head -c "$_got" "$_sr_chunk" >&3 2>/dev/null; then
                :
            fi
        fi
        _sr_off=$((_sr_off + _got)); _sr_blk=$((_sr_blk + 1))
        _now=$(now_s); _el=$((_now - _sr_start)); [ "$_el" -lt 1 ] && _el=1
        _sr_speed=$((_sr_off / _el))
        _b_written=$_sr_off; _b_speed=$_sr_speed; _b_pct=$((_sr_off * 100 / _sr_psz))
        backup_state_emit
    done

    if [ "$_sr_fifo_ok" = "1" ]; then
        exec 3>&-
    fi
    if [ -n "$_sr_md5pid" ]; then
        wait "$_sr_md5pid" 2>/dev/null
    fi
    _sr_md5=""
    if [ "$_sr_fifo_ok" = "1" ] && [ -r "$_sr_md5out" ]; then
        _sr_md5=$(cut -d' ' -f1 <"$_sr_md5out" 2>/dev/null)
    fi
    rm -f "$_sr_fifo" "$_sr_chunk" "$_sr_md5out" "$STREAM_ACTIVE" 2>/dev/null

    if [ "$_sr_rc" = "3" ]; then
        _b_state="cancelled"; _b_phase="cancelled"
        _b_written=$_sr_off; _b_total=$_sr_psz
        _b_speed=$_sr_speed; _b_md5=""; _b_err="client-abort"
        _b_msg="客户端已断开"; _b_opid=$_sr_oopid; _b_owner=$_sr_oowner
        _b_token=""; _b_expires_at=""; _b_expires_in=0; _b_url=""
        _sr_done=1; _sr_active=0
        backup_state_emit
        lock_release "$_sr_oopid"
        log "backup-stream-read: client-abort written=$_sr_off/$_sr_psz"
        return 1
    fi
    if [ "$_sr_rc" != "0" ]; then
        _b_state="error"; _b_phase="write"; _b_pct=$((_sr_off * 100 / _sr_psz))
        _b_written=$_sr_off; _b_total=$_sr_psz; _b_speed=$_sr_speed
        _b_err="io-error"; _b_msg="流式读取失败"
        _b_opid=$_sr_oopid; _b_owner=$_sr_oowner
        _b_token=""; _b_expires_at=""; _b_expires_in=0; _b_url=""
        _sr_done=1; _sr_active=0
        backup_state_emit
        lock_release "$_sr_oopid"
        log "backup-stream-read: io-error off=$_sr_off"
        return 1
    fi
    if [ -z "$_sr_md5" ]; then
        _b_state="error"; _b_phase="verify"; _b_pct=100; _b_written=$_sr_off
        _b_total=$_sr_psz; _b_speed=$_sr_speed; _b_err="md5-failed"
        _b_msg="md5 计算失败"; _b_opid=$_sr_oopid; _b_owner=$_sr_oowner
        _b_token=""; _b_expires_at=""; _b_expires_in=0; _b_url=""
        _sr_done=1; _sr_active=0
        backup_state_emit
        lock_release "$_sr_oopid"
        return 1
    fi
    _b_state="done"; _b_phase="done"; _b_pct=100; _b_written=$_sr_psz
    _b_total=$_sr_psz; _b_speed=$_sr_speed; _b_md5=$_sr_md5
    _b_err=""; _b_msg="流式备份完成"
    _b_opid=$_sr_oopid; _b_owner=$_sr_oowner
    _b_token=""; _b_expires_at=""; _b_expires_in=0; _b_url=""
    _sr_done=1; _sr_active=0
    backup_state_emit
    lock_release "$_sr_oopid"
    log "backup-stream-read: done part=$_sr_part bytes=$_sr_psz md5=$_sr_md5"
    return 0
}

cmd_backup_verify() {
    _bv_name=${1:-}
    printf 'name=%s\n' "$_bv_name"
    if ! name_valid "$_bv_name"; then
        printf 'ok=0\nerror=bad-name\n'
        return 1
    fi
    _bv_path="$(rpath "$BACKUP_DIR")/$_bv_name"
    if [ ! -f "$_bv_path" ]; then
        printf 'ok=0\nerror=not-found\n'
        return 1
    fi
    _bv_size=$(file_size_bytes "$_bv_path")
    _bv_mtime=$(stat -c %Y "$_bv_path" 2>/dev/null || echo 0)
    _bv_key="$_bv_path|$_bv_size|$_bv_mtime"
    _bv_cached=""
    if [ -f "$MD5_CACHE" ]; then
        _bv_cached=$(grep -F "$_bv_key|" "$MD5_CACHE" 2>/dev/null | head -1 | cut -d'|' -f4)
    fi
    _bv_md5=$(md5_file_raw "$_bv_path")
    printf 'size=%s\n' "$_bv_size"
    printf 'md5=%s\n' "$_bv_md5"
    if [ -z "$_bv_md5" ]; then
        printf 'ok=0\nerror=md5-failed\n'
        return 1
    fi
    if [ -n "$_bv_cached" ] && [ "$_bv_cached" != "$_bv_md5" ]; then
        printf 'ok=0\nerror=md5-mismatch\n'
        return 1
    fi
    printf 'ok=1\n'
    return 0
}

cmd_backup_delete() {
    _bd_name=${1:-}
    if ! ensure_lock_free; then
        print_lock_busy
        return 1
    fi
    printf 'name=%s\n' "$_bd_name"
    if ! name_valid "$_bd_name"; then
        printf 'ok=0\nerror=bad-name\n'
        return 1
    fi
    _bd_path="$(rpath "$BACKUP_DIR")/$_bd_name"
    if [ ! -f "$_bd_path" ]; then
        printf 'ok=0\nerror=not-found\n'
        return 1
    fi
    if ! rm -f "$_bd_path" 2>/dev/null; then
        printf 'ok=0\nerror=io-error\n'
        return 1
    fi
    log "backup-delete: $_bd_name"
    printf 'ok=1\n'
    return 0
}

# ---------------------------------------------------------------------------
# restore
# ---------------------------------------------------------------------------
restore_state_emit() {
    {
        printf 'state=%s\n' "$_r_state"
        printf 'percent=%s\n' "$_r_pct"
        printf 'written=%s\n' "$_r_written"
        printf 'total=%s\n' "$_r_total"
        printf 'speed=%s\n' "$_r_speed"
        printf 'name=%s\n' "$_r_name"
        printf 'partition=%s\n' "$_r_partition"
        printf 'phase=%s\n' "$_r_phase"
        printf 'verify_md5=%s\n' "$_r_vmd5"
        printf 'md5=%s\n' "$_r_md5"
        printf 'error=%s\n' "$_r_err"
        printf 'message=%s\n' "$_r_msg"
        printf 'opid=%s\n' "$_r_opid"
        printf 'owner=%s\n' "$_r_owner"
    } | write_state_atomic "$RESTORE_STATE"
}

restore_check_common() { # $1 name $2 partition
    RC_ERR=""
    RC_STOCK=0; RC_SOURCE=""; RC_DANGER=0
    _rc_name=$1; _rc_part=$2
    [ "$_rc_part" = "system" ] && RC_DANGER=1
    if ! part_valid "$_rc_part"; then RC_ERR="bad-target"; return 1; fi
    if ! name_valid "$_rc_name"; then RC_ERR="bad-name"; return 1; fi
    if ! find_backup_path "$_rc_name"; then RC_ERR="not-found"; return 1; fi
    _rc_path=$_bk_path
    RC_STOCK=$_bk_stock; RC_SOURCE=$_bk_source
    _rc_size=$(file_size_bytes "$_rc_path")
    is_uint "$_rc_size" || _rc_size=0
    if [ "$_rc_size" -le 0 ]; then RC_ERR="empty"; return 1; fi
    _rc_md5=$(md5_cached "$_rc_path")
    [ "$_rc_md5" = "-" ] && _rc_md5=""
    _rc_dev=$(part_dev_resolve "$_rc_part" 2>/dev/null) || _rc_dev=""
    _rc_psz=""
    if [ -n "$_rc_dev" ]; then _rc_psz=$(part_size_for "$_rc_part"); fi
    if [ -z "$_rc_dev" ] || ! is_uint "$_rc_psz" || [ "$_rc_psz" -le 0 ]; then
        RC_ERR="no-partition"; return 1
    fi
    if [ "$_rc_size" -gt "$_rc_psz" ]; then RC_ERR="too-large"; return 1; fi
    if [ -z "$_rc_md5" ]; then RC_ERR="md5-failed"; return 1; fi
    return 0
}

cmd_restore_check() {
    _rck_name=${1:-}
    _rck_part=${2:-}
    if restore_check_common "$_rck_name" "$_rck_part"; then
        printf 'ok=1\nname=%s\nsize=%s\nmd5=%s\npartition=%s\npart_size=%s\npart_dev=%s\nstock=%s\nsource=%s\nrisk=%s\ndanger_required=%s\nerror=\n' \
            "$_rck_name" "$_rc_size" "$_rc_md5" "$_rck_part" "$_rc_psz" \
            "$_rc_dev" "$RC_STOCK" "$RC_SOURCE" "$(part_risk "$_rck_part")" "$RC_DANGER"
        return 0
    fi
    printf 'ok=0\nname=%s\nsize=\nmd5=\npartition=%s\npart_size=\npart_dev=\nstock=0\nsource=\nrisk=%s\ndanger_required=%s\nerror=%s\n' \
        "$_rck_name" "$_rck_part" "$(part_risk "$_rck_part")" "$RC_DANGER" "$RC_ERR"
    return 1
}

cmd_restore_start() {
    _rs_name=${1:-}
    [ "$#" -gt 0 ] && shift
    _rs_part=${1:-}
    [ "$#" -gt 0 ] && shift
    _rs_confirm=0
    _rs_danger=0
    _rs_owner="$OWNER_DEFAULT"
    while [ "$#" -gt 0 ]; do
        _rs_a=$1
        shift
        case "$_rs_a" in
            *=*)
                _rs_k=${_rs_a%%=*}
                _rs_v=${_rs_a#*=}
                case "$_rs_k" in
                    confirm) _rs_confirm=$_rs_v ;;
                    danger_ack) _rs_danger=$_rs_v ;;
                    owner) _rs_owner=$_rs_v ;;
                    *) ;;
                esac
                ;;
            *) ;;
        esac
    done
    case "$_rs_owner" in gui|web) ;; *) _rs_owner="gui" ;; esac
    if ! part_valid "$_rs_part"; then
        printf 'ok=0\nerror=bad-target\n'
        return 1
    fi
    if ! name_valid "$_rs_name"; then
        printf 'ok=0\nerror=bad-name\n'
        return 1
    fi
    if [ "$_rs_confirm" != "1" ]; then
        printf 'ok=0\nerror=confirm-required\nmessage=恢复需要 confirm=1\n'
        return 1
    fi
    if [ "$_rs_part" = "system" ] && [ "$_rs_danger" != "1" ]; then
        printf 'ok=0\nerror=danger-ack-required\nmessage=恢复 system 分区需要 danger_ack=1\n'
        return 1
    fi
    if ! restore_check_common "$_rs_name" "$_rs_part"; then
        printf 'ok=0\nerror=%s\n' "$RC_ERR"
        return 1
    fi
    _rs_path=$_rc_path; _rs_size=$_rc_size; _rs_md5=$_rc_md5
    _rs_dev=$_rc_dev; _rs_psz=$_rc_psz
    _rs_opid="op-$(rand_hex 8)"
    if ! lock_acquire "$_rs_owner" "restore" "$_rs_opid" "$_rs_name" "$_rs_part" "正在恢复 $_rs_part"; then
        print_lock_busy
        return 1
    fi
    _r_state="running"; _r_pct=0; _r_written=0; _r_total=$_rs_size
    _r_speed=0; _r_name=$_rs_name; _r_partition=$_rs_part; _r_phase="write"
    _r_vmd5=""; _r_md5=$_rs_md5; _r_err=""; _r_msg="恢复中"
    _r_opid=$_rs_opid; _r_owner=$_rs_owner
    restore_state_emit
    rm -f "$RESTORE_PID" 2>/dev/null
    (
        _r_state="running"; _r_phase="write"
        _off=0; _start=$(now_s); _speed=0
        while [ "$_off" -lt "$_rs_size" ]; do
            if ! dd if="$_rs_path" of="$_rs_dev" bs=4194304 \
                    skip=$((_off / 4194304)) seek=$((_off / 4194304)) \
                    count=1 conv=fsync 2>/dev/null; then
                _r_state="error"; _r_phase="write"
                _r_pct=$((_off * 100 / _rs_size)); _r_written=$_off
                _r_err="io-error"; _r_msg="dd 写入失败（offset $_off）"
                restore_state_emit
                lock_release "$_rs_opid"
                exit 1
            fi
            _off=$((_off + 4194304))
            [ "$_off" -gt "$_rs_size" ] && _off=$_rs_size
            _now=$(now_s); _el=$((_now - _start)); [ "$_el" -lt 1 ] && _el=1
            _speed=$((_off / _el))
            _r_written=$_off; _r_speed=$_speed
            _r_pct=$((_off * 100 / _rs_size))
            restore_state_emit
        done
        sync 2>/dev/null || true
        _r_state="verifying"; _r_phase="verify"; _r_pct=100
        _r_msg="回读校验中"
        restore_state_emit
        _r_vmd5=$(md5_prefix_raw "$_rs_dev" "$_rs_size")
        if [ -z "$_r_vmd5" ] || [ "$_r_vmd5" != "$_rs_md5" ]; then
            _r_state="error"; _r_phase="verify"
            _r_pct=100; _r_written=$_rs_size
            _r_err="verify-failed"; _r_msg="回读校验失败（md5 不一致）"
            restore_state_emit
            log "restore: verify-failed part=$_rs_part readback=$_r_vmd5 want=$_rs_md5"
            lock_release "$_rs_opid"
            exit 1
        fi
        _r_state="done"; _r_phase="done"; _r_pct=100; _r_written=$_rs_size
        _r_err=""; _r_msg="恢复完成（已回读校验）"
        restore_state_emit
        lock_release "$_rs_opid"
    ) >/dev/null 2>&1 &
    _r_pid=$!
    echo "$_r_pid" >"$RESTORE_PID"
    lock_update_pid "$_r_pid"
    log "restore-start: name=$_rs_name part=$_rs_part size=$_rs_size md5=$_rs_md5 opid=$_rs_opid owner=$_rs_owner"
    printf 'ok=1\nstate=running\nopid=%s\nname=%s\npartition=%s\ntotal=%s\nowner=%s\n' \
        "$_rs_opid" "$_rs_name" "$_rs_part" "$_rs_size" "$_rs_owner"
    return 0
}

cmd_restore_status() {
    if [ -f "$RESTORE_STATE" ]; then
        cat "$RESTORE_STATE"
    else
        printf 'state=idle\npercent=0\nwritten=0\ntotal=0\nspeed=0\nname=\npartition=\nphase=\nverify_md5=\nerror=\nmessage=\n'
    fi
}

cmd_restore_cancel() {
    _rc_name=""; _rc_part=""; _rc_total=0; _rc_written=0; _rc_pct=0
    _rc_opid=""; _rc_owner=""; _rc_md5=""
    if [ -f "$RESTORE_STATE" ]; then
        _rc_name=$(state_get "$RESTORE_STATE" name)
        _rc_part=$(state_get "$RESTORE_STATE" partition)
        _rc_total=$(state_get "$RESTORE_STATE" total)
        _rc_written=$(state_get "$RESTORE_STATE" written)
        _rc_pct=$(state_get "$RESTORE_STATE" percent)
        _rc_opid=$(state_get "$RESTORE_STATE" opid)
        _rc_owner=$(state_get "$RESTORE_STATE" owner)
        _rc_md5=$(state_get "$RESTORE_STATE" md5)
    fi
    is_uint "$_rc_total" || _rc_total=0
    is_uint "$_rc_written" || _rc_written=0
    is_uint "$_rc_pct" || _rc_pct=0
    if [ -f "$RESTORE_PID" ]; then
        _pid=$(cat "$RESTORE_PID" 2>/dev/null)
        if is_uint "$_pid" && [ "$_pid" -gt 0 ]; then
            kill "$_pid" 2>/dev/null
            _n=0
            while [ "$_n" -lt 10 ] && kill -0 "$_pid" 2>/dev/null; do
                sleep 0.05 2>/dev/null || break
                _n=$((_n + 1))
            done
            kill -9 "$_pid" 2>/dev/null
        fi
        rm -f "$RESTORE_PID" 2>/dev/null
    fi
    if [ -z "$_rc_opid" ]; then _rc_opid=$(lk_get opid); fi
    _r_state="cancelled"; _r_phase="cancelled"
    _r_pct=$_rc_pct; _r_written=$_rc_written; _r_total=$_rc_total
    _r_speed=0; _r_name=$_rc_name; _r_partition=$_rc_part
    _r_vmd5=""; _r_md5=$_rc_md5; _r_err=""
    _r_msg="已取消（未完成）"; _r_opid=$_rc_opid; _r_owner=$_rc_owner
    restore_state_emit
    lock_release "$_rc_opid"
    log "restore-cancel: cancelled name=$_rc_name"
    cat "$RESTORE_STATE" 2>/dev/null
    return 0
}

# ---------------------------------------------------------------------------
# rollback / reboot
# ---------------------------------------------------------------------------
cmd_rollback_start() {
    if ! ensure_lock_free; then
        print_lock_busy
        return 1
    fi
    _rbs_path=""
    if [ -f "$(rpath "$ROLLBACK_IMG")" ]; then
        _rbs_path="$(rpath "$ROLLBACK_IMG")"
    elif [ -f "$ROLLBACK_IMG" ]; then
        _rbs_path="$ROLLBACK_IMG"
    elif find_backup_path recovery-orig.img; then
        _rbs_path="$_bk_path"
    fi
    if [ -z "$_rbs_path" ]; then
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
        "$HOOK_ROLLBACK" "$_rbs_path" "$(part_dev_resolve recovery 2>/dev/null || resolve_target_dev)" \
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
# misc partition (BCB) — R22 P1-14 (unchanged)
# ---------------------------------------------------------------------------
dev_disk_of() {
    case "${1##*/}" in
    sd[a-z][0-9])    printf '%s' "${1##*/}" | sed 's/[0-9]$//' ;;
    sd[a-z][0-9][0-9]) printf '%s' "${1##*/}" | sed 's/[0-9][0-9]$//' ;;
    *)               printf '' ;;
    esac
}

devs_get() {
    [ -r "$2" ] || return 0
    sed -n "s/^$1=//p" "$2" 2>/dev/null | head -n 1 | tr -d ' \r'
}

misc_sysfs_size() {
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

misc_candidate_ok() {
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

bcb_probe() { dd if="$1" bs=512 count=1 of=/dev/null 2>/dev/null; }
bcb_read() { dd if="$1" bs=1 count=32 2>/dev/null | tr -d '\000'; }

bcb_write() {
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
    if ! ensure_lock_free; then
        _rbo_msg=$(lock_busy_message)
        printf 'ok=0\nerror=lock-busy\nlock=%s\nowner=%s\nop=%s\nopid=%s\nmessage=%s\n' \
            "${LK_OP:-}" "${LK_OWNER:-}" "${LK_OP:-}" "${LK_OPID:-}" "$_rbo_msg"
        return 1
    fi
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

run_hook() {
    if [ -x "$1" ]; then
        log "hook: $1"
        "$1" >>"$CTL_LOG" 2>&1 &
        printf 'ok=1\nmessage=%s 已触发\n' "$2"
    else
        log "hook missing: $1"
        printf 'ok=0\nmessage=%s 脚本未配置: %s\n' "$2" "$1"
    fi
}

# ---------------------------------------------------------------------------
# logs / dmesg
# ---------------------------------------------------------------------------
sanitize_text() {
    LC_ALL=C tr -d '\000-\010\013-\037\177' 2>/dev/null | \
        sed -E 's/([Tt][Oo][Kk][Ee][Nn]|[Pp][Ss][Kk]|[Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd]|[Pp][Aa][Ss][Ss][Ww][Dd]|[Pp][Ii][Nn]|[Ss][Ee][Cc][Rr][Ee][Tt]|[Kk][Ee][Yy])=[^[:space:]]+/\1=<redacted>/g' 2>/dev/null
}

log_source_path() { # $1 = source id / logical path -> LS_ID LS_LOGICAL LS_ACTUAL
    LS_ID=""; LS_LOGICAL=""; LS_ACTUAL=""
    case "${1:-}" in
        netrec|/tmp/netrec.log)
            LS_ID="netrec"; LS_LOGICAL="/tmp/netrec.log"
            if [ -n "$ROOT" ]; then
                LS_ACTUAL=$(rpath "$LOG_FILE")
            elif [ "$LOG_FILE" != "/tmp/netrec.log" ]; then
                LS_LOGICAL="$LOG_FILE"; LS_ACTUAL="$LOG_FILE"
            else
                LS_ACTUAL="/tmp/netrec.log"
            fi
            return 0
            ;;
        gui|/cache/nura-gui.log)
            LS_ID="gui"; LS_LOGICAL="/cache/nura-gui.log"
            LS_ACTUAL=$(rpath "/cache/nura-gui.log")
            return 0
            ;;
        ctl|/tmp/netrec/netrec-ctl.log|netrec-ctl.log)
            LS_ID="ctl"; LS_LOGICAL="/tmp/netrec/netrec-ctl.log"
            LS_ACTUAL="$CTL_LOG"
            return 0
            ;;
        web|/tmp/netrec-web.log)
            LS_ID="web"; LS_LOGICAL="/tmp/netrec-web.log"
            LS_ACTUAL=$(rpath "/tmp/netrec-web.log")
            return 0
            ;;
    esac
    return 1
}

cmd_log_list() {
    for _ll_id in netrec gui ctl web; do
        log_source_path "$_ll_id" || continue
        _ll_exists=0; _ll_size=0; _ll_lines=0
        if [ -r "$LS_ACTUAL" ]; then
            _ll_exists=1
            _ll_size=$(file_size_bytes "$LS_ACTUAL")
            _ll_lines=$(wc -l <"$LS_ACTUAL" 2>/dev/null | tr -d ' ')
            is_uint "$_ll_size" || _ll_size=0
            is_uint "$_ll_lines" || _ll_lines=0
        fi
        printf 'log|%s|%s|%s|%s\n' \
            "$LS_ID" "$LS_LOGICAL" "$_ll_size" "$_ll_lines"
    done
    return 0
}

cmd_log_read() {
    _lr_source=${1:-}
    _lr_lines=${2:-200}
    if ! log_source_path "$_lr_source"; then
        log "log-read: bad source $_lr_source"
        return 1
    fi
    [ -r "$LS_ACTUAL" ] || return 1
    if is_uint "$_lr_lines" && [ "$_lr_lines" -gt 0 ]; then
        tail -n "$_lr_lines" "$LS_ACTUAL" 2>/dev/null | sanitize_text
    else
        sanitize_text <"$LS_ACTUAL" 2>/dev/null
    fi
    return 0
}

cmd_log_tail() {
    _n="${1:-16}"
    if [ -r "$(rpath "$LOG_FILE")" ]; then
        tail -n "$_n" "$(rpath "$LOG_FILE")" | sanitize_text
    elif [ -r "$LOG_FILE" ]; then
        tail -n "$_n" "$LOG_FILE" | sanitize_text
    else
        printf '[gui] 日志文件不存在: %s\n' "$LOG_FILE"
    fi
}

cmd_dmesg_summary() {
    _ds_n=${1:-20}
    is_uint "$_ds_n" || _ds_n=20
    [ "$_ds_n" -gt 0 ] || _ds_n=20
    if ! have dmesg; then
        return 0
    fi
    dmesg 2>/dev/null | awk -v n="$_ds_n" '
        BEGIN { count = 0 }
        {
            lc = tolower($0)
            if (lc ~ /error|fail|warn|panic|oops|crash|timeout|ath10k|wlan|msm|mmc|ext4|usb|thermal|oom|firmware/) {
                line = $0
                gsub(/([0-9a-fA-F][0-9a-fA-F]:){5}[0-9a-fA-F][0-9a-fA-F]/, "<mac>", line)
                gsub(/(token|psk|password|passwd|key)=[^ ]+/, "cred=<redacted>", line)
                print line
                count++
                if (count >= n) exit
            }
        }' | sanitize_text
    return 0
}

# ---------------------------------------------------------------------------
# ui prefs
# ---------------------------------------------------------------------------
ui_conf_path() { rpath "$UI_CONF"; }

ui_prefs_read() {
    UI_THEME="dark"; UI_LANG="zh"
    _upf=$(ui_conf_path)
    if [ -r "$_upf" ]; then
        _upt=$(state_get "$_upf" theme)
        case "$_upt" in dark|light) UI_THEME=$_upt ;; esac
        _upl=$(state_get "$_upf" lang)
        case "$_upl" in zh|en) UI_LANG=$_upl ;; esac
    fi
}

cmd_ui_prefs() {
    ui_prefs_read
    printf 'theme=%s\nlang=%s\n' "$UI_THEME" "$UI_LANG"
}

cmd_ui_prefs_set() {
    ui_prefs_read
    _ups_t=$UI_THEME; _ups_l=$UI_LANG
    for _ups_kv in "$@"; do
        case "$_ups_kv" in
            theme=*)
                _ups_v=${_ups_kv#*=}
                case "$_ups_v" in dark|light) _ups_t=$_ups_v ;; *)
                    printf 'ok=0\nerror=bad-value\n'; return 1 ;;
                esac
                ;;
            lang=*)
                _ups_v=${_ups_kv#*=}
                case "$_ups_v" in zh|en) _ups_l=$_ups_v ;; *)
                    printf 'ok=0\nerror=bad-value\n'; return 1 ;;
                esac
                ;;
            *)
                printf 'ok=0\nerror=bad-request\n'
                return 1
                ;;
        esac
    done
    _upf=$(ui_conf_path)
    _updir=${_upf%/*}
    [ "$_updir" = "$_upf" ] || mkdir -p "$_updir" 2>/dev/null || true
    _uptmp="$_upf.tmp.$$"
    {
        printf 'theme=%s\n' "$_ups_t"
        printf 'lang=%s\n' "$_ups_l"
    } >"$_uptmp" 2>/dev/null || {
        rm -f "$_uptmp" 2>/dev/null
        printf 'ok=0\nerror=io-error\n'; return 1
    }
    mv -f "$_uptmp" "$_upf" 2>/dev/null || {
        cat "$_uptmp" >"$_upf" 2>/dev/null
        rm -f "$_uptmp" 2>/dev/null
    }
    printf 'ok=1\ntheme=%s\nlang=%s\n' "$_ups_t" "$_ups_l"
    return 0
}

# ---------------------------------------------------------------------------
# lock-info / op-status
# ---------------------------------------------------------------------------
cmd_lock_info() {
    if ensure_lock_free; then
        printf 'lock=idle\nowner=\nop=\nopid=\npid=\nstart=\npercent=0\nmessage=\n'
        return 0
    fi
    _li_op=${LK_OP:-}
    _li_pct=$(lock_state_percent "$_li_op")
    is_uint "$_li_pct" || _li_pct=0
    _li_msg=$(lock_state_message "$_li_op")
    [ -z "$_li_msg" ] && _li_msg="${LK_MESSAGE:-}"
    printf 'lock=%s\nowner=%s\nop=%s\nopid=%s\npid=%s\nstart=%s\npercent=%s\nmessage=%s\n' \
        "$_li_op" "${LK_OWNER:-}" "$_li_op" "${LK_OPID:-}" "${LK_PID:-}" \
        "${LK_START:-}" "$_li_pct" "$_li_msg"
    return 0
}

cmd_lock_release() {
    _lrl_opid=${1:-}
    if ensure_lock_free; then
        printf 'ok=1\nlock=idle\nreleased=0\n'
        return 0
    fi
    _lrl_cur=${LK_OPID:-}
    if [ -z "$_lrl_opid" ] || [ "$_lrl_opid" = "$_lrl_cur" ]; then
        lock_release "$_lrl_cur"
        printf 'ok=1\nlock=idle\nreleased=1\n'
        return 0
    fi
    print_lock_busy
    return 1
}

cmd_op_status() {
    if ensure_lock_free; then
        printf 'op=none\nlock=idle\nowner=\nopid=\nstate=idle\npercent=0\nerror=\n'
        return 0
    fi
    _os_lop=${LK_OP:-}
    case "$_os_lop" in
        flash)
            printf 'op=flash\nlock=%s\nowner=%s\nopid=%s\n' \
                "$_os_lop" "${LK_OWNER:-}" "${LK_OPID:-}"
            if [ -f "$FLASH_STATE" ]; then cat "$FLASH_STATE"; fi
            ;;
        backup|backup-stream)
            printf 'op=backup\nlock=%s\nowner=%s\nopid=%s\n' \
                "$_os_lop" "${LK_OWNER:-}" "${LK_OPID:-}"
            if [ -f "$BACKUP_STATE" ]; then cat "$BACKUP_STATE"; fi
            ;;
        restore)
            printf 'op=restore\nlock=%s\nowner=%s\nopid=%s\n' \
                "$_os_lop" "${LK_OWNER:-}" "${LK_OPID:-}"
            if [ -f "$RESTORE_STATE" ]; then cat "$RESTORE_STATE"; fi
            ;;
        *)
            printf 'op=none\nlock=%s\nowner=%s\nopid=%s\nstate=idle\npercent=0\nerror=\n' \
                "$_os_lop" "${LK_OWNER:-}" "${LK_OPID:-}"
            ;;
    esac
    return 0
}

# ---------------------------------------------------------------------------
# Wi-Fi scan/connect (R17/R28) — lock-busy checks added for connect/disconnect
# ---------------------------------------------------------------------------
wifi_backend_missing() {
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

cmd_wifi_connect() {
    _ssid="${1:-}"
    _sec="${2:-OPEN}"
    _psk="${3:-}"
    if ! ensure_lock_free; then
        _wcm=$(lock_busy_message)
        printf 'state=failed\nssid=%s\nerror=lock-busy\nip=\n' "$_ssid" \
            >"$RUN/wifi.state" 2>/dev/null
        printf 'wifi-connect|fail|error=lock-busy|owner=%s|op=%s|message=%s\n' \
            "${LK_OWNER:-}" "${LK_OP:-}" "$_wcm"
        return 1
    fi
    if [ "$WIFI_BACKEND" != "1" ]; then
        printf 'state=failed\nssid=%s\nerror=wifi-backend-missing\nip=\n' \
            "$_ssid" >"$RUN/wifi.state" 2>/dev/null
        printf 'wifi-connect|fail|error=wifi-backend-missing\n'
        return 1
    fi
    wifi_connect "$_ssid" "$_sec" "$_psk"
}

cmd_wifi_disconnect() {
    if ! ensure_lock_free; then
        _wdm=$(lock_busy_message)
        printf 'state=failed\nssid=\nerror=lock-busy\n' \
            >"$RUN/wifi.state" 2>/dev/null
        printf 'wifi-disconnect|fail|error=lock-busy|owner=%s|op=%s|message=%s\n' \
            "${LK_OWNER:-}" "${LK_OP:-}" "$_wdm"
        return 1
    fi
    if [ "$WIFI_BACKEND" != "1" ]; then
        wifi_backend_missing disconnect
        return 1
    fi
    wifi_disconnect
}

# ---------------------------------------------------------------------------
# dispatch
# ---------------------------------------------------------------------------
case "${1:-}" in
    status)        cmd_status ;;
    version)       cmd_version ;;
    images)        cmd_images ;;
    scan-images)   cmd_scan_images ;;
    image-check)   shift; cmd_image_check "${1:-}" "${2:-}" ;;
    image-delete)  shift; cmd_image_delete "${1:-}" ;;
    flash-start)   shift; cmd_flash_start "$@" ;;
    flash-status)  cmd_flash_status ;;
    flash-cancel)  cmd_flash_cancel ;;
    flash-clear)   cmd_flash_clear ;;
    backup-list)   cmd_backup_list ;;
    backup-start)  shift; cmd_backup_start "$@" ;;
    backup-stream-read) shift; cmd_backup_stream_read "${1:-}" "${2:-}" ;;
    backup-status) cmd_backup_status ;;
    backup-cancel) cmd_backup_cancel ;;
    backup-verify) shift; cmd_backup_verify "${1:-}" ;;
    backup-delete) shift; cmd_backup_delete "${1:-}" ;;
    restore-check) shift; cmd_restore_check "${1:-}" "${2:-}" ;;
    restore-start) shift; cmd_restore_start "$@" ;;
    restore-status) cmd_restore_status ;;
    restore-cancel) cmd_restore_cancel ;;
    rollback-start) cmd_rollback_start ;;
    op-status)     cmd_op_status ;;
    lock-info)     cmd_lock_info ;;
    lock-release)  shift; cmd_lock_release "${1:-}" ;;
    log-list)      cmd_log_list ;;
    log-read)      shift; cmd_log_read "${1:-}" "${2:-200}" ;;
    log-tail)      shift; cmd_log_tail "${1:-16}" ;;
    dmesg-summary) shift; cmd_dmesg_summary "${1:-20}" ;;
    ui-prefs)      cmd_ui_prefs ;;
    ui-prefs-set)  shift; cmd_ui_prefs_set "$@" ;;
    reboot)        shift; cmd_reboot "${1:-system}" ;;
    wifi-reconnect) run_hook "$HOOK_WIFI" "Wi-Fi 重连" ;;
    wifi-scan)     cmd_wifi_scan ;;
    wifi-status)   cmd_wifi_status ;;
    wifi-connect)  shift; cmd_wifi_connect "${1:-}" "${2:-OPEN}" "${3:-}" ;;
    wifi-disconnect) cmd_wifi_disconnect ;;
    ssh-start)     run_hook "$HOOK_SSH" "SSH" ;;
    adb-start)     run_hook "$HOOK_ADB" "ADB" ;;
    *)
        echo "netrec-ctl.sh: unknown command '${1:-}'" >&2
        echo "commands: status version images scan-images image-check image-delete flash-start flash-status flash-cancel flash-clear backup-list backup-start backup-stream-read backup-status backup-cancel backup-verify backup-delete restore-check restore-start restore-status restore-cancel rollback-start op-status lock-info lock-release log-list log-read log-tail dmesg-summary ui-prefs ui-prefs-set reboot wifi-reconnect wifi-scan wifi-status wifi-connect wifi-disconnect ssh-start adb-start" >&2
        exit 2
        ;;
esac
