#!/usr/bin/env bash
# =============================================================================
# collect-logs.sh — 从 Nura recovery 收日志/状态（主机侧，R15c）
#
# 两条通道：
#   1) ssh（正常）：recovery 联网后直接抓 /cache/nura-*.log、dmesg、GUI 日志、
#      分区/网络/模块状态，存到 artifacts/remote-logs-<ts>/；
#   2) adb（兜底，**必须显式 --via adb**）：recovery 没起来/看门狗已回 Android
#      时，用 Android 侧无线 adb + CVE-2019-2215 临时 root 读 /cache/nura-*.log
#      （/cache 是两系统共用的 ext4 分区，日志会留在里面）。`--via auto` 只尝试
#      ssh，不会自动调用 adb（防止误操作真机）；确认要读 Android 侧时再显式指定。
#
# 用法：
#   ./tools/remote/collect-logs.sh                    # ssh 抓一轮（推荐）
#   ./tools/remote/collect-logs.sh --fb               # 另存一张屏幕 PNG
#   ./tools/remote/collect-logs.sh --via adb          # 强制 Android adb 兜底
#   ./tools/remote/collect-logs.sh --out artifacts/mylog
#
# 退出码：0 至少一个通道成功；1 全部失败；2 用法
# =============================================================================
set -uo pipefail

RC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=remote-common.sh
. "$RC_DIR/remote-common.sh"

usage() { sed -n '2,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 2; }

VIA="auto"
OUT=""
DO_FB=0
DMESG=1
ADB_SERIAL="${ADB_SERIAL:-192.168.2.100:5555}"
ADB_ROOT="${ADB_ROOT:-/data/local/tmp/exploit1}"
ADB_BIN="${ADB_BIN:-}"   # 测试可注入 fake adb；空则从 PATH 找
ADB_WAIT_SECS="${ADB_WAIT_SECS:-10}"

while [ $# -gt 0 ]; do
    case "$1" in
        --via)        VIA="${2:?}"; shift 2 ;;
        --out)        OUT="${2:?}"; shift 2 ;;
        --fb)         DO_FB=1; shift ;;
        --no-dmesg)   DMESG=0; shift ;;
        --adb-serial) ADB_SERIAL="${2:?}"; shift 2 ;;
        --host)       REMOTE_HOST="${2:?}"; shift 2 ;;
        --port)       REMOTE_PORT="${2:?}"; shift 2 ;;
        --key)        SSH_KEY="${2:?}"; shift 2 ;;
        -h|--help)    usage ;;
        *) rc_say "未知参数: $1"; usage ;;
    esac
done
case "$VIA" in auto|ssh|adb) ;; *) rc_say "--via 只能是 auto|ssh|adb"; exit 2 ;; esac

TS="$(date +%Y%m%d-%H%M%S)"
[ -n "$OUT" ] || OUT="$ARTIFACTS_DIR/remote-logs-$TS"
mkdir -p "$OUT" || rc_die "无法创建输出目录: $OUT" 1

rc_init_log collect-logs run
rc_info "输出目录: $OUT"

COLLECTED=0
MISSING=""

# 把一段「设备脚本模板」（stdin）在设备上执行，输出存本地 $OUT/<name>。
# 注意：不用管道调用，保证计数/变量在本 shell 里更新。
collect_to() { # $1 = 本地文件名
    local f="$OUT/$1"
    if rc_send_script >"$f" 2>/dev/null; then :; else rc_warn "$1 采集命令返回非 0（内容仍保留）"; fi
    if [ -s "$f" ]; then
        rc_ok "$1（$(rc_hsize "$(stat -c %s -- "$f")")）"
    else
        rc_warn "$1 为空/未取到"
        MISSING="$MISSING $1"
    fi
}

# ---------------------------------------------------------------------------
# ssh 通道
# ---------------------------------------------------------------------------
collect_ssh() {
    rc_step "ssh 通道：连接 recovery"
    rc_connect || return 1
    rc_print_remote_info

    collect_to meta.txt <<'EOS'
#NETREC_RC=collect-meta v1
PATH=/bin:/sbin:/usr/bin:/usr/sbin; export PATH
echo "== date =="; date -u '+%F %T UTC' 2>/dev/null
echo "== uname =="; uname -a
echo "== cmdline =="; cat /proc/cmdline 2>/dev/null
echo "== id =="; id 2>/dev/null
echo "== uptime =="; cat /proc/uptime 2>/dev/null
echo "== hostname =="; cat /etc/hostname 2>/dev/null
echo "== os-release =="; cat /etc/os-release 2>/dev/null
EOS

    collect_to status.txt <<'EOS'
#NETREC_RC=collect-status v1
PATH=/bin:/sbin:/usr/bin:/usr/sbin; export PATH
echo "== netrec-ctl status =="
/sbin/netrec-ctl status 2>&1 || netrec-ctl status 2>&1
echo
echo "== /run/netrec.status =="
cat /run/netrec.status 2>/dev/null
echo "== /run/netrec.devs =="
cat /run/netrec.devs 2>/dev/null
echo "== online flag =="
ls -l /run/netrec.online 2>/dev/null
EOS

    collect_to net.txt <<'EOS'
#NETREC_RC=collect-net v1
PATH=/bin:/sbin:/usr/bin:/usr/sbin; export PATH
echo "== ip addr =="; ip addr 2>&1
echo "== ip route =="; ip route 2>&1
echo "== iw wlan0 link =="; iw dev wlan0 link 2>&1
echo "== iw dev =="; iw dev 2>&1
echo "== listeners =="; netstat -lnt 2>&1
echo "== /proc/net/dev =="; cat /proc/net/dev 2>&1
EOS

    if [ "$DMESG" = "1" ]; then
        collect_to dmesg.txt <<'EOS'
#NETREC_RC=collect-dmesg v1
PATH=/bin:/sbin:/usr/bin:/usr/sbin; export PATH
dmesg 2>&1
EOS
    fi

    collect_to system.txt <<'EOS'
#NETREC_RC=collect-system v1
PATH=/bin:/sbin:/usr/bin:/usr/sbin; export PATH
echo "== mounts =="; cat /proc/mounts 2>&1
echo "== df -k =="; df -k 2>&1
echo "== block devices =="; ls -l /dev/sd* 2>&1
echo "== /cache =="; ls -la /cache 2>&1
echo "== /cache/images =="; ls -la /cache/images 2>&1
echo "== flash history =="; tail -n 20 /cache/images/flash-history.log 2>&1
echo "== /run =="; ls -la /run 2>&1
echo "== modules =="; head -n 60 /proc/modules 2>&1
echo "== remoteproc =="
for r in /sys/class/remoteproc/*; do
    [ -e "$r" ] || continue
    echo "$r name=$(cat "$r/name" 2>/dev/null) state=$(cat "$r/state" 2>/dev/null)"
done
echo "== fb =="; ls -l /dev/fb* 2>&1; cat /sys/class/graphics/fb0/virtual_size 2>&1
echo "== gui proc =="; pidof netrec-gui 2>&1; ps 2>&1 | head -n 40
EOS

    # 持久日志（可能较大，单独文件）
    collect_file() { # $1=设备路径 $2=本地名
        local dev="$1" name="$2" out
        out="$(rc_send_script P="$(rc_sq "$dev")" <<'EOS' 2>/dev/null
#NETREC_RC=catfile v1
PATH=/bin:/sbin:/usr/bin:/usr/sbin; export PATH
if [ -f "$P" ]; then cat "$P"; else echo "[missing] $P"; fi
EOS
)"
        if [ -n "$out" ]; then
            printf '%s\n' "$out" >"$OUT/$name"
            rc_ok "$name（$(rc_hsize "$(stat -c %s -- "$OUT/$name")")）"
        else
            rc_warn "$name 未取到（$dev）"
            MISSING="$MISSING $name"
        fi
    }
    collect_file "$R_CACHE/nura-netrec.log" "cache-nura-netrec.log"
    collect_file "$R_CACHE/nura-dmesg.log"  "cache-nura-dmesg.log"
    collect_file "$R_CACHE/nura-gui.log"    "cache-nura-gui.log"

    if [ "$DO_FB" = "1" ]; then
        if bash "$RTOOLS/fb-screenshot.sh" --out "$OUT/fb-$TS.png" >/dev/null 2>&1; then
            rc_ok "屏幕截图 fb-$TS.png"
        else
            rc_warn "屏幕截图失败（可能 GUI/fbdev 未就绪）"
        fi
    fi
    COLLECTED=1
    return 0
}

# ---------------------------------------------------------------------------
# Android adb 兜底通道（recovery 没起来 / 看门狗已回落 Android）
# 注意：这条通道会通过 adb 对**真实手机**执行临时 root 命令，所以只允许显式
# --via adb 触发；--via auto 只尝试 ssh，避免误碰手机。
# ---------------------------------------------------------------------------
adb_root_exec() { # $1=远端 shell 命令（不含外层引号）→ stdout
    local cmd="$1"
    "$ADB_BIN" -s "$ADB_SERIAL" shell "cd /data/local/tmp && ./exploit1 0 \"$cmd\"" 2>/dev/null | tr -d '\r'
}

collect_adb() {
    rc_step "adb 兜底通道：Android 侧读 /cache（CVE-2019-2215 临时 root）"
    if [ -z "$ADB_BIN" ]; then ADB_BIN="$(command -v adb || true)"; fi
    if [ -z "$ADB_BIN" ] || [ ! -x "$ADB_BIN" ]; then
        rc_bad "主机没有可用的 adb（${ADB_BIN:-未找到}），无法走 Android 兜底通道"
        return 1
    fi
    rc_info "adb connect $ADB_SERIAL"
    "$ADB_BIN" connect "$ADB_SERIAL" >/dev/null 2>&1 || true
    local i ok=0
    for i in $(seq 1 "$ADB_WAIT_SECS"); do
        if "$ADB_BIN" -s "$ADB_SERIAL" shell true >/dev/null 2>&1; then ok=1; break; fi
        sleep 1
    done
    if [ "$ok" != "1" ]; then
        rc_bad "Android adb 也不在线（$ADB_SERIAL）"
        rc_info "确认手机已回 Android、无线 adb 开着；或等 recovery 联网后重试 ssh 通道"
        return 1
    fi
    rc_ok "Android adb 已连接 $ADB_SERIAL"

    local probe
    probe="$(adb_root_exec 'ls /data/local/tmp/exploit1 >/dev/null 2>&1 && echo EXPLOIT_OK; cat /cache/nura-netrec.log 2>/dev/null | head -n 1')"
    if ! printf '%s\n' "$probe" | grep -q 'EXPLOIT_OK'; then
        rc_bad "Android 侧没有 $ADB_ROOT（CVE 临时 root 工具），无法读 /cache"
        rc_info "需要用户授权把 exploit1 重新推到 /data/local/tmp/（见 docs/recovery-workflow.md §6.3）"
        return 1
    fi
    rc_ok "临时 root 工具在位（$ADB_ROOT）"

    adb_save() { # $1=设备 shell 命令 $2=本地名
        local out="$OUT/$2"
        adb_root_exec "$1" >"$out" 2>/dev/null
        if [ -s "$out" ]; then
            rc_ok "$2（$(rc_hsize "$(stat -c %s -- "$out")")）"
        else
            rc_warn "$2 未取到"
            MISSING="$MISSING $2"
        fi
    }
    adb_save 'cat /cache/nura-netrec.log 2>/dev/null' "cache-nura-netrec.log"
    adb_save 'cat /cache/nura-dmesg.log 2>/dev/null'  "cache-nura-dmesg.log"
    adb_save 'cat /cache/nura-gui.log 2>/dev/null'    "cache-nura-gui.log"
    adb_save 'ls -la /cache; echo ===; cat /proc/version' "android-cache-ls.txt"
    adb_save 'dmesg 2>/dev/null | tail -n 400'        "android-dmesg-tail.txt"
    adb_save 'cat /cache/nura-netrec.log 2>/dev/null | tail -n 80' "cache-nura-netrec-tail.txt"
    COLLECTED=1
    return 0
}

# ---------------------------------------------------------------------------
# 主流程
# ---------------------------------------------------------------------------
case "$VIA" in
    ssh) collect_ssh || true ;;
    adb) collect_adb || true ;;
    auto)
        # auto = 只走 ssh；adb 会操作真机，必须由用户/lead 显式 --via adb 指定
        collect_ssh || {
            rc_warn "ssh 通道失败"
            rc_info "如果手机已回 Android 且要读 /cache 日志，显式执行："
            rc_info "  $0 --via adb"
        }
        ;;
esac

# MANIFEST
{
    printf '# remote log collection %s\n' "$(date '+%F %T %z')"
    printf '# via=%s host=%s port=%s out=%s\n' "$VIA" "$REMOTE_HOST" "$REMOTE_PORT" "$OUT"
    printf '# ssh-login: ssh -i %s -p %s %s@%s\n' "$SSH_KEY" "$REMOTE_PORT" "$REMOTE_USER" "$REMOTE_HOST"
    [ -n "$MISSING" ] && printf '# missing:%s\n' "$MISSING"
    echo
    ( cd "$OUT" && for f in *; do [ -f "$f" ] && printf '%-32s %10s B\n' "$f" "$(stat -c %s "$f")"; done )
} >"$OUT/MANIFEST.txt"

# SUMMARY：抽取关键行
{
    echo "== collected $(date '+%F %T %z') via=$VIA =="
    [ -f "$OUT/status.txt" ] && grep -E 'STAGE=|STAGE_TEXT=|CHECK=|MODEM=|WLAN=|IP=|SSH=|CACHE=|FW=' "$OUT/status.txt" | head -n 20
    [ -f "$OUT/net.txt" ] && grep -E 'inet |state (UP|DOWN)|:22 |:2222 ' "$OUT/net.txt" | head -n 10
    [ -f "$OUT/system.txt" ] && grep -E '^/dev/|netrec-gui' "$OUT/system.txt" | head -n 10
    [ -f "$OUT/cache-nura-netrec.log" ] && tail -n 25 "$OUT/cache-nura-netrec.log"
} >"$OUT/SUMMARY.txt" 2>&1

if [ "$COLLECTED" = "1" ]; then
    rc_say ""
    rc_ok "日志已收集: $OUT"
    rc_info "关键行（$OUT/SUMMARY.txt）："
    sed -n '1,40p' "$OUT/SUMMARY.txt" | sed 's/^/        /'
    rc_info "下次抓取: ./tools/remote/collect-logs.sh --fb"
    rc_summary
    exit 0
fi
rc_bad "两条通道都没收集到日志"
rc_info "recovery 没联网时排障顺序："
rc_info "  1) 等 150-240s 看门狗自动回 Android（boot 分区未动，设备可救）"
rc_info "  2) Android 回来后: ./tools/remote/collect-logs.sh --via adb"
rc_info "  3) 仍无 /cache 日志 → 用 tools/nura-test.sh 的失败分支再采一轮 pstore"
rc_summary
exit 1
