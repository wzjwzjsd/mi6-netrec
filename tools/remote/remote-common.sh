#!/usr/bin/env bash
# =============================================================================
# remote-common.sh — Nura recovery 远程工具链公共库（主机侧，R15c）
#
# 被 tools/remote/*.sh source。职责：
#   * 统一的 ssh/scp 通道（dropbear root 免密，端口 22/2222 自动探测）；
#   * 设备侧探针（hello / 分区表 / stat / md5 / sha256 / df / dd / readback），
#     全部通过 `ssh root@IP sh -s` 走 stdin 脚本，避免多层引号地狱；
#   * **不假设 UFS LUN 字母**：主线内核下 sda..sdf 的字母顺序可能变，分区号
#     (= GPT entry index) 稳定。用「锚点分区」定位 LUN：
#        cache  = 524288 sectors 且 分区号 16  → 其 LUN 上 recovery=15、misc=9、
#                 persist=14、userdata=17
#        modem  = 393216 sectors 且 分区号 41  → 其 LUN 上 boot=40、system=43
#     （数据来自主机全分区备份 meta/partition_list.tsv + 真机 by-name 实测）
#   * 写分区安全等级：safe(recovery) / critical(boot,system) / forbidden(其它)；
#   * 主机侧日志与 PASS/WARN/FAIL 统计。
#
# 测试钩子（tools/remote/test/ 用，正常使用不要设）：
#   REMOTE_SSH_BIN / REMOTE_SCP_BIN  —— 可指向 fake ssh/scp，完全离线自测；
#   NETREC_DEV_<NAME>                —— 强制指定某分区设备（仍校验尺寸，并校验
#                                       与其它已知分区的冲突/区间重叠；如
#                                       NETREC_DEV_RECOVERY=/dev/sdb15）。
# =============================================================================

# shellcheck shell=bash

[ -n "${NETREC_REMOTE_COMMON_LOADED:-}" ] && return 0
NETREC_REMOTE_COMMON_LOADED=1

RC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$RC_DIR/../.." && pwd)"
RTOOLS="$RC_DIR"

# ---------------------------------------------------------------------------
# 远端目标（dropbear root，免密公钥）
# ---------------------------------------------------------------------------
REMOTE_HOST="${REMOTE_HOST:-192.168.2.240}"
REMOTE_PORT="${REMOTE_PORT:-22}"
REMOTE_PORT_ALT="${REMOTE_PORT_ALT:-2222}"
REMOTE_USER="${REMOTE_USER:-root}"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/id_ed25519}"
KNOWN_HOSTS="${KNOWN_HOSTS:-$HOME/.ssh/known_hosts_mi6}"
# 镜像重建后 dropbear 每次启动都会生成新的 host key（-R），所以默认关闭
# known_hosts 校验；SSH_STRICT=1 时启用 accept-new + 持久 known_hosts。
SSH_STRICT="${SSH_STRICT:-0}"
REMOTE_SSH_BIN="${REMOTE_SSH_BIN:-ssh}"
REMOTE_SCP_BIN="${REMOTE_SCP_BIN:-scp}"
CONNECT_TIMEOUT="${CONNECT_TIMEOUT:-8}"

# 设备侧路径
R_CACHE="${R_CACHE:-/cache}"
R_IMAGES="${R_IMAGES:-/cache/images}"
R_TMP="${R_TMP:-/tmp}"
R_DEV_BACKUP="${R_DEV_BACKUP:-/cache/recovery-orig.img}"
R_FLASH_HISTORY="${R_FLASH_HISTORY:-/cache/images/flash-history.log}"

# 主机备份（全分区备份，2026-12-12）
MI6_BACKUP_DIR="${MI6_BACKUP_DIR:-$HOME/mi6-backup}"
HOST_BACKUP_DIR="${HOST_BACKUP_DIR:-$MI6_BACKUP_DIR/partitions}"
BACKUP_MANIFEST="${BACKUP_MANIFEST:-$MI6_BACKUP_DIR/manifest_partitions.md5}"

# 产物/日志目录（artifacts/ 已被 .gitignore 忽略）
ARTIFACTS_DIR="${ARTIFACTS_DIR:-$ROOT_DIR/artifacts}"
LOG_DIR="${LOG_DIR:-$ARTIFACTS_DIR}"

# 写分区安全等级
RC_SAFE_PARTS="recovery"
RC_CRITICAL_PARTS="boot system"
RC_FORBIDDEN_PARTS="cache misc persist userdata modem cust fsg fsc modemst1 modemst2 xbl abl tz hyp keymaster rpm pmic devcfg dsp mdtp logo splash"

# 分区元数据：name -> "anchor_lun index sectors tier"
#   sectors 为 512B 扇区数，来自 2026-12-12 主机全分区备份（meta/partition_list.tsv，
#   与 Android by-name 实测一致）。LUN 内分区号 = GPT entry index，主线内核下稳定。
rc_part_meta() {
    case "$1" in
        recovery) echo "cache_lun 15 131072 safe" ;;      # 64 MiB
        boot)     echo "modem_lun 40 131072 critical" ;;  # 64 MiB
        system)   echo "modem_lun 43 10485760 critical" ;; # 5 GiB
        cache)    echo "cache_lun 16 524288 forbidden" ;; # 256 MiB（recovery 内已挂载）
        misc)     echo "cache_lun 9 8192 forbidden" ;;    # 4 MiB（BCB，绝不能写）
        persist)  echo "cache_lun 14 131072 forbidden" ;; # 64 MiB
        userdata) echo "cache_lun 17 0 forbidden" ;;      # ~112 GiB
        modem)    echo "modem_lun 41 393216 forbidden" ;; # 192 MiB（固件，不能写）
        cust)     echo "modem_lun 42 1703936 forbidden" ;; # 832 MiB
        *) return 1 ;;
    esac
}

# 允许 --partition 的取值（按等级；forbidden 仅用于识别/拒绝）
RC_KNOWN_PARTS="recovery boot system cache misc persist userdata modem cust"

# ---------------------------------------------------------------------------
# 颜色 / 输出 / 统计
# ---------------------------------------------------------------------------
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'
    C_CYA=$'\033[36m'; C_DIM=$'\033[2m'; C_RST=$'\033[0m'
else
    C_RED=""; C_GRN=""; C_YEL=""; C_CYA=""; C_DIM=""; C_RST=""
fi

RC_PASS=0; RC_WARN=0; RC_FAIL=0
RC_LOG_FILE=""

rc_log_ts() { date '+%F %T %z'; }

rc_say()  { printf '%s\n' "$*"; }
rc_info() { printf '        %s\n' "$*"; }
rc_step() { printf '\n%s==== %s ====%s\n' "$C_CYA" "$*" "$C_RST"; }
rc_ok()   { RC_PASS=$((RC_PASS+1)); printf '  %sPASS%s  %s\n' "$C_GRN" "$C_RST" "$*"; }
rc_warn() { RC_WARN=$((RC_WARN+1)); printf '  %sWARN%s  %s\n' "$C_YEL" "$C_RST" "$*"; }
rc_bad()  { RC_FAIL=$((RC_FAIL+1)); printf '  %sFAIL%s  %s\n' "$C_RED" "$C_RST" "$*"; }
# rc_die <message> [exit_code]：只把 $1 当消息，$2 是退出码（不要把退出码打进 ERROR 行）
rc_die()  { printf '\n%sERROR: %s%s\n' "$C_RED" "$1" "$C_RST" >&2; exit "${2:-2}"; }
rc_cmd()  { printf '        %s$ %s%s\n' "$C_CYA" "$*" "$C_RST"; }
rc_dim()  { printf '%s        %s%s\n' "$C_DIM" "$*" "$C_RST"; }

# rc_init_log <tool> ：在 artifacts/ 下建 remote-<tool>-<ts>.log 并 tee 全部输出
rc_init_log() {
    local tool="$1" mode="${2:-run}"
    mkdir -p "$LOG_DIR" 2>/dev/null || rc_die "无法创建日志目录: $LOG_DIR"
    RC_LOG_FILE="$LOG_DIR/remote-$tool-$(date +%Y%m%d-%H%M%S)-$mode.log"
    # 进程替换 tee：保留终端输出 + 落盘
    exec > >(tee -a "$RC_LOG_FILE") 2>&1
    {
        printf '################################################################\n'
        printf '# Nura remote tool: %s  mode=%s  %s\n' "$tool" "$mode" "$(rc_log_ts)"
        printf '# argv: %s\n' "$*"
        printf '# log : %s\n' "$RC_LOG_FILE"
        printf '################################################################\n'
    }
}

rc_summary() {
    printf '\n==== summary: %d PASS / %d WARN / %d FAIL ====\n' "$RC_PASS" "$RC_WARN" "$RC_FAIL"
    [ -n "$RC_LOG_FILE" ] && printf 'log: %s\n' "$RC_LOG_FILE"
    [ "$RC_FAIL" -eq 0 ]
}

# 人类可读大小
rc_hsize() {
    local b="${1:-0}"
    if   [ "$b" -ge 1073741824 ]; then awk -v b="$b" 'BEGIN{printf "%.2f GiB", b/1073741824}'
    elif [ "$b" -ge 1048576 ];    then awk -v b="$b" 'BEGIN{printf "%.2f MiB", b/1048576}'
    elif [ "$b" -ge 1024 ];       then awk -v b="$b" 'BEGIN{printf "%.1f KiB", b/1024}'
    else echo "$b B"; fi
}

# 远程 shell 安全的单引号包装（路径来自本脚本生成/已校验，拒绝内嵌引号）
rc_sq() {
    case "$1" in
        *"'"*) rc_die "路径包含单引号，拒绝使用: $1" ;;
    esac
    printf "'%s'" "$1"
}

rc_have() { command -v "$1" >/dev/null 2>&1; }

rc_require_host_cmds() {
    local c
    for c in "$@"; do
        rc_have "$c" || rc_die "主机缺少命令: $c" 2
    done
}

# ---------------------------------------------------------------------------
# ssh 通道
# ---------------------------------------------------------------------------
rc_ssh_setup() {
    rc_have "$REMOTE_SSH_BIN" || rc_die "找不到 ssh 客户端: $REMOTE_SSH_BIN" 2
    if [ "$SSH_STRICT" = "1" ]; then
        RC_SSH_OPTS=(-F /dev/null -o BatchMode=yes -o "ConnectTimeout=$CONNECT_TIMEOUT"
                     -o ServerAliveInterval=15 -o LogLevel=ERROR
                     -o StrictHostKeyChecking=accept-new -o "UserKnownHostsFile=$KNOWN_HOSTS")
    else
        RC_SSH_OPTS=(-F /dev/null -o BatchMode=yes -o "ConnectTimeout=$CONNECT_TIMEOUT"
                     -o ServerAliveInterval=15 -o LogLevel=ERROR
                     -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null)
    fi
    if [ -n "${SSH_KEY:-}" ] && [ -f "$SSH_KEY" ]; then
        RC_SSH_OPTS+=(-i "$SSH_KEY")
    else
        rc_warn "SSH_KEY 不存在: ${SSH_KEY:-<unset>}（将尝试默认密钥/agent）"
    fi
    RC_SSH_TARGET="$REMOTE_USER@$REMOTE_HOST"
}

# rsh_raw <args...>：透传 ssh 参数（命令必须作为**单个**参数传入）
rsh_raw() {
    "$REMOTE_SSH_BIN" "${RC_SSH_OPTS[@]}" -p "$REMOTE_PORT" "$RC_SSH_TARGET" "$@"
}

# rsh "<单条命令>" ：在设备上执行一条命令
rsh() {
    [ "$#" -eq 1 ] || rc_die "rsh 需要恰好一个命令参数" 2
    rsh_raw "$1"
}

# rsh_script：脚本从 stdin 送入设备 `sh -s`（多行、无需转义）
rsh_script() {
    rsh_raw "sh -s"
}

# rc_send_script KEY=VAL... <<'EOS' ... @KEY@ ... EOS
# 渲染模板里的 @KEY@ 占位符后送到设备执行，返回设备侧 sh 的退出码。
rc_send_script() {
    local body kv k v
    body="$(cat)"
    for kv in "$@"; do
        k="${kv%%=*}"; v="${kv#*=}"
        body="${body//@${k}@/$v}"
    done
    rsh_script <<<"$body"
}

# 设备侧单条命令的 stdout（去掉 \r）
rc_rsh_out() {
    local out
    out="$(rsh "$1" 2>/dev/null)" || return 1
    printf '%s\n' "$out" | tr -d '\r'
}

# ---------------------------------------------------------------------------
# 连通性 + 能力探测（hello 探针）
# ---------------------------------------------------------------------------
declare -gA RC_FEAT=() RC_DVINFO=()

rc_probe_hello() {
    local out line k v
    out="$(rc_send_script <<'EOS' 2>/dev/null
#NETREC_RC=hello v1
PATH=/bin:/sbin:/usr/bin:/usr/sbin; export PATH
echo "KERNEL=$(uname -r 2>/dev/null)"
echo "UNAME=$(uname -a 2>/dev/null | tr -d '|')"
echo "HOSTNAME=$(cat /etc/hostname 2>/dev/null | tr -d '|')"
echo "UID=$(id -u 2>/dev/null)"
echo "UPTIME=$(cut -d. -f1 /proc/uptime 2>/dev/null)"
echo "CACHE_MOUNTED=$(mountpoint -q /cache 2>/dev/null && echo 1 || echo 0)"
echo "IMAGES_DIR=$([ -d /cache/images ] && echo 1 || echo 0)"
for c in md5sum sha256sum wget curl scp cat dd sync blockdev df stat head od mkdir mv rm chmod killall mountpoint netstat awk; do
    if command -v "$c" >/dev/null 2>&1; then echo "CAP_$c=1"; else echo "CAP_$c=0"; fi
done
echo "PROBE_DONE=1"
EOS
)" || return 1
    RC_FEAT=(); RC_DVINFO=()
    [ -n "$out" ] || return 1
    while IFS= read -r line; do
        line="${line%$'\r'}"
        case "$line" in
            PROBE_DONE=*) continue ;;
            *=*)
                k="${line%%=*}"; v="${line#*=}"
                case "$k" in
                    CAP_*) RC_FEAT["${k#CAP_}"]="$v" ;;
                    KERNEL|UNAME|HOSTNAME|UID|UPTIME|CACHE_MOUNTED|IMAGES_DIR) RC_DVINFO["$k"]="$v" ;;
                esac
                ;;
        esac
    done <<<"$out"
    [ "${RC_DVINFO[UID]:-}" = "0" ] || return 1
    return 0
}

# rc_connect [port]：探测 ssh（先指定端口，再 2222 回退），成功后设置 REMOTE_PORT
rc_connect() {
    local p first="${1:-$REMOTE_PORT}"
    rc_ssh_setup
    local ports=("$first")
    [ "$first" != "$REMOTE_PORT_ALT" ] && ports+=("$REMOTE_PORT_ALT")
    for p in "${ports[@]}"; do
        REMOTE_PORT="$p"
        if rc_probe_hello; then
            rc_ok "ssh 已连接 $RC_SSH_TARGET:$REMOTE_PORT（kernel ${RC_DVINFO[KERNEL]:-?}, uid 0）"
            return 0
        fi
    done
    REMOTE_PORT="$first"
    rc_bad "ssh 不可达 $RC_SSH_TARGET:$REMOTE_PORT（也试过 $REMOTE_PORT_ALT）"
    rc_info "排查：recovery 是否联网？看门狗是否已回 Android？命令："
    rc_info "  ssh -i $SSH_KEY -p 22 root@$REMOTE_HOST 'netrec-ctl status'"
    rc_info "  失败后回 Android 用 adb 回收 /cache/nura-*.log（见 docs/recovery-workflow.md §6）"
    return 1
}

rc_print_remote_info() {
    rc_info "远端 kernel=${RC_DVINFO[KERNEL]:-?} host=${RC_DVINFO[HOSTNAME]:-?} uptime=${RC_DVINFO[UPTIME]:-?}s cache=${RC_DVINFO[CACHE_MOUNTED]:-?}"
}

rc_feat() { [ "${RC_FEAT[$1]:-0}" = "1" ]; }

# ---------------------------------------------------------------------------
# 主机侧文件工具
# ---------------------------------------------------------------------------
rc_host_size()  { stat -c %s -- "$1" 2>/dev/null; }
rc_host_md5()   { md5sum -- "$1" 2>/dev/null | cut -d' ' -f1; }
rc_host_sha256(){ sha256sum -- "$1" 2>/dev/null | cut -d' ' -f1; }

# ---------------------------------------------------------------------------
# 设备侧文件/工具探针（每个函数设置对应 RC_* 变量）
# ---------------------------------------------------------------------------
RC_ST_EXISTS=0; RC_ST_ISREG=0; RC_ST_SIZE=0
rc_remote_stat() {
    local out
    out="$(rc_send_script P="$(rc_sq "$1")" <<'EOS' 2>/dev/null
#NETREC_RC=stat v1
PATH=/bin:/sbin:/usr/bin:/usr/sbin; export PATH
P=@P@
if [ -e "$P" ]; then
    echo "EXISTS=1"
    if [ -f "$P" ]; then echo "ISREG=1"; else echo "ISREG=0"; fi
    echo "SIZE=$(wc -c <"$P" 2>/dev/null)"
else
    echo "EXISTS=0"; echo "ISREG=0"; echo "SIZE=0"
fi
EOS
)" || return 1
    RC_ST_EXISTS=0; RC_ST_ISREG=0; RC_ST_SIZE=0
    while IFS='=' read -r k v; do
        case "$k" in
            EXISTS) RC_ST_EXISTS="$v" ;;
            ISREG)  RC_ST_ISREG="$v" ;;
            SIZE)   RC_ST_SIZE="${v//[!0-9]/}" ;;
        esac
    done <<<"$out"
    [ "$RC_ST_EXISTS" = "1" ]
}

RC_MD5=""
rc_remote_md5() {
    local out
    out="$(rc_send_script P="$(rc_sq "$1")" <<'EOS' 2>/dev/null
#NETREC_RC=md5 v1
PATH=/bin:/sbin:/usr/bin:/usr/sbin; export PATH
P=@P@
H=$(md5sum "$P" 2>/dev/null | cut -d' ' -f1)
if [ -n "$H" ]; then echo "MD5=$H"; else echo "MD5_ERR=1"; fi
EOS
)" || return 1
    RC_MD5=""
    while IFS='=' read -r k v; do
        [ "$k" = "MD5" ] && RC_MD5="$v"
    done <<<"$out"
    [ -n "$RC_MD5" ]
}

RC_SHA256=""
rc_remote_sha256() {
    local out
    out="$(rc_send_script P="$(rc_sq "$1")" <<'EOS' 2>/dev/null
#NETREC_RC=sha256 v1
PATH=/bin:/sbin:/usr/bin:/usr/sbin; export PATH
P=@P@
H=$(sha256sum "$P" 2>/dev/null | cut -d' ' -f1)
if [ -n "$H" ]; then echo "SHA256=$H"; else echo "SHA256_ERR=1"; fi
EOS
)" || return 1
    RC_SHA256=""
    while IFS='=' read -r k v; do
        [ "$k" = "SHA256" ] && RC_SHA256="$v"
    done <<<"$out"
    [ -n "$RC_SHA256" ]
}

RC_DF_FREE_KB=0
rc_remote_df() {
    local out
    out="$(rc_send_script P="$(rc_sq "$1")" <<'EOS' 2>/dev/null
#NETREC_RC=df v1
PATH=/bin:/sbin:/usr/bin:/usr/sbin; export PATH
P=@P@
L=$(df -k "$P" 2>/dev/null | tail -n 1)
set -- $L
echo "FREE_KB=$4"
echo "MP=$6"
EOS
)" || return 1
    RC_DF_FREE_KB=0
    while IFS='=' read -r k v; do
        [ "$k" = "FREE_KB" ] && RC_DF_FREE_KB="${v//[!0-9]/}"
    done <<<"$out"
    [ -n "$out" ]
}

rc_remote_mkdir() {
    rc_send_script P="$(rc_sq "$1")" <<'EOS' >/dev/null 2>&1
#NETREC_RC=mkdir v1
PATH=/bin:/sbin:/usr/bin:/usr/sbin; export PATH
mkdir -p "$P"
EOS
}

rc_remote_rm() {
    rc_send_script P="$(rc_sq "$1")" <<'EOS' >/dev/null 2>&1
#NETREC_RC=rm v1
PATH=/bin:/sbin:/usr/bin:/usr/sbin; export PATH
rm -f "$P"
EOS
}

rc_remote_mv() {
    rc_send_script A="$(rc_sq "$1")" B="$(rc_sq "$2")" <<'EOS' >/dev/null 2>&1
#NETREC_RC=mv v1
PATH=/bin:/sbin:/usr/bin:/usr/sbin; export PATH
A=@A@
B=@B@
mv -f "$A" "$B"
EOS
}

# 设备侧写小文件（stdin 内容；sidecar/manifest/history 用）
rc_remote_write_file() {
    local path="$1"
    rsh_raw "cat > $(rc_sq "$path")"
}

rc_remote_append_file() {
    local path="$1"
    rsh_raw "cat >> $(rc_sq "$path")"
}

# 回读分区（或文件）前 size 字节的 md5；结果在 RC_RB_MD5。
# 用 dd 读块设备 + head -c 截断到镜像大小（Alpine busybox 支持 head -c）。
RC_RB_MD5=""
rc_remote_readback_md5() {
    local dev="$1" size="$2" out
    out="$(rc_send_script D="$(rc_sq "$dev")" S="$size" <<'EOS' 2>/dev/null
#NETREC_RC=readback v1
PATH=/bin:/sbin:/usr/bin:/usr/sbin; export PATH
D=@D@
S=@S@
if [ "$S" -le 0 ] 2>/dev/null; then echo "RB_ERR=1"; exit 1; fi
if [ $((S % 4096)) -eq 0 ]; then
    H=$(dd if="$D" bs=4096 count=$((S / 4096)) 2>/dev/null | md5sum | cut -d' ' -f1)
else
    H=$(dd if="$D" bs=4096 count=$((S / 4096 + 1)) 2>/dev/null | head -c "$S" | md5sum | cut -d' ' -f1)
fi
if [ -n "$H" ]; then echo "RB_MD5=$H"; else echo "RB_ERR=1"; fi
EOS
)" || return 1
    RC_RB_MD5=""
    while IFS='=' read -r k v; do
        [ "$k" = "RB_MD5" ] && RC_RB_MD5="$v"
    done <<<"$out"
    [ -n "$RC_RB_MD5" ]
}

# 设备内 dd if=IMG of=DEV bs=4M；结果 RC_FLASH_RC（0 成功）。不写 conv=（busybox dd
# 与 Android toybox 都兼容），落盘用 sync + blockdev --flushbufs。
RC_FLASH_RC=1; RC_FLASH_OUT=""
rc_remote_flash_file() {
    local img="$1" dev="$2" out
    out="$(rc_send_script I="$(rc_sq "$img")" D="$(rc_sq "$dev")" <<'EOS' 2>/dev/null
#NETREC_RC=flashfile v1
PATH=/bin:/sbin:/usr/bin:/usr/sbin; export PATH
I=@I@
D=@D@
sync
if dd if="$I" of="$D" bs=4194304 2>&1; then RC=0; else RC=$?; fi
sync
blockdev --flushbufs "$D" >/dev/null 2>&1
sync
echo "FLASH_RC=$RC"
EOS
)"
    RC_FLASH_RC=1; RC_FLASH_OUT="$out"
    while IFS='=' read -r k v; do
        [ "$k" = "FLASH_RC" ] && RC_FLASH_RC="${v//[!0-9]/}"
    done <<<"$out"
    [ "$RC_FLASH_RC" = "0" ]
}

# 主机文件流式写设备分区：cat FILE | ssh 'dd of=DEV bs=...'（不经 /cache）。
# 适合 5 GiB system.img（/cache 只有 256 MiB）。
# 注意：dd 失败必须让 ssh 返回非零——命令链用 && 串联，绝不能以无条件 `; sync`
# 结尾（否则设备端 dd 失败会被末尾 sync 的 0 退出码掩盖，拖到回读才暴露）。
RC_STREAM_RC=1; RC_STREAM_OUT=""
rc_remote_stream_to_dev() {
    local img="$1" dev="$2" out rc
    local cmd
    # dd 成功后 sync + blockdev --flushbufs 落盘（与设备驻留路径一致）；
    # 整条链用 && 连接，dd 失败立即短路并返回 dd 的非零退出码。
    cmd="dd of=$(rc_sq "$dev") bs=4194304 2>&1 && sync && { blockdev --flushbufs $(rc_sq "$dev") >/dev/null 2>&1 || true; } && sync"
    out="$(
        set -o pipefail
        cat -- "$img" | rsh_raw "$cmd" 2>&1
    )"
    rc=$?
    # busybox/pipeline 两边：ssh 退出码反映设备 dd 结果
    RC_STREAM_RC="$rc"; RC_STREAM_OUT="$out"
    [ "$rc" = "0" ]
}

# ---------------------------------------------------------------------------
# 分区发现（不假设 LUN 字母）
# ---------------------------------------------------------------------------
declare -gA RC_PART_SECTORS=() RC_PART_NUM=() RC_PART_DISK=() RC_PART_START=()
declare -gA RC_PARTLINK=()        # /dev/disk/by-partlabel 等链接 -> sdXN
declare -gA RC_MOUNTS=()          # /dev/sdXN -> mountpoint
declare -gA RC_TGT_DEV=() RC_TGT_SECTORS=()

RC_PARTS_PROBED=0
rc_probe_parts() {
    local out line a b c d
    out="$(rc_send_script <<'EOS' 2>/dev/null
#NETREC_RC=parts v1
PATH=/bin:/sbin:/usr/bin:/usr/sbin; export PATH
for p in /sys/class/block/sd*[0-9]*; do
    [ -e "$p" ] || continue
    n=${p##*/}
    case "$n" in
        sd[a-z][0-9]|sd[a-z][0-9][0-9]) ;;
        *) continue ;;
    esac
    [ -b "/dev/$n" ] || continue
    echo "PART|$n|$(cat "$p/size" 2>/dev/null)|$(cat "$p/start" 2>/dev/null)"
done
for d in /dev/disk/by-partlabel /dev/block/by-name /dev/block/bootdevice/by-name; do
    [ -d "$d" ] || continue
    for l in "$d"/*; do
        [ -L "$l" ] || continue
        tgt=$(readlink -f "$l" 2>/dev/null)
        [ -n "$tgt" ] && echo "LINK|$tgt|$l"
    done
done 2>/dev/null
awk '$1 ~ /^\/dev\// {print "MOUNT|" $1 "|" $2}' /proc/mounts 2>/dev/null
echo "PROBE_DONE=1"
EOS
)" || return 1
    RC_PART_SECTORS=(); RC_PART_NUM=(); RC_PART_DISK=(); RC_PART_START=()
    RC_PARTLINK=(); RC_MOUNTS=(); RC_TGT_DEV=(); RC_TGT_SECTORS=()
    [ -n "$out" ] || return 1
    while IFS='|' read -r a b c d; do
        a="${a%$'\r'}"
        case "$a" in
            PART)
                b="${b%$'\r'}"
                c="${c//[!0-9]/}"
                d="${d%$'\r'}"; d="${d//[!0-9]/}"
                [ -n "$b" ] && [ -n "$c" ] || continue
                RC_PART_SECTORS["$b"]="$c"
                RC_PART_NUM["$b"]="${b##*[!0-9]}"
                RC_PART_DISK["$b"]="${b%%[0-9]*}"
                [ -n "$d" ] && RC_PART_START["$b"]="$d"
                ;;
            LINK)
                [ -n "$b" ] && [ -n "$c" ] && RC_PARTLINK["$c"]="$b"
                ;;
            MOUNT)
                [ -n "$b" ] && RC_MOUNTS["$b"]="${c:-?}"
                ;;
        esac
    done <<<"$out"
    RC_PARTS_PROBED=1
    [ "${#RC_PART_SECTORS[@]}" -gt 0 ]
}

# 找锚点分区：第一参数=sectors，第二参数=期望的 LUN 内分区号
rc_find_anchor() {
    local want_sec="$1" want_num="$2" n found=""
    for n in "${!RC_PART_SECTORS[@]}"; do
        [ "${RC_PART_SECTORS[$n]}" = "$want_sec" ] || continue
        [ "${RC_PART_NUM[$n]}" = "$want_num" ] || continue
        found="$n"
    done
    [ -n "$found" ] || return 1
    printf '%s' "$found"
}

# 设备路径规范化：/dev/sda15 或 by-partlabel/by-name 链接 -> /dev/sda15
# （仅接受本次探测到的分区，其它路径返回 1）。
rc_canon_dev() {
    local p="$1" b t
    b="${p#/dev/}"
    if [ -n "${RC_PART_SECTORS[$b]:-}" ]; then printf '/dev/%s' "$b"; return 0; fi
    t="${RC_PARTLINK[$p]:-}"
    if [ -n "$t" ]; then
        b="${t#/dev/}"
        if [ -n "${RC_PART_SECTORS[$b]:-}" ]; then printf '/dev/%s' "$b"; return 0; fi
    fi
    b="${p##*/}"
    if [ -n "${RC_PART_SECTORS[$b]:-}" ]; then printf '/dev/%s' "$b"; return 0; fi
    return 1
}

# rc_ranges_overlap <start1> <sectors1> <start2> <sectors2>：两个区间
# [start, start+sectors) 是否重叠（调用方保证同盘）。任一侧缺失/为 0 时返回 1。
rc_ranges_overlap() {
    local a1="${1//[!0-9]/}" n1="${2//[!0-9]/}" a2="${3//[!0-9]/}" n2="${4//[!0-9]/}"
    [ -n "$a1" ] && [ -n "$n1" ] && [ -n "$a2" ] && [ -n "$n2" ] || return 1
    a1=$((10#$a1)); n1=$((10#$n1)); a2=$((10#$a2)); n2=$((10#$n2))
    [ "$n1" -gt 0 ] && [ "$n2" -gt 0 ] || return 1
    [ "$a1" -lt $((a2 + n2)) ] && [ "$a2" -lt $((a1 + n1)) ]
}

declare -gA RC_LUN_DISK=()       # cache_lun / modem_lun -> sda
RC_DISCOVER_ERR=""

# rc_discover：识别 cache_lun / modem_lun，再推导 recovery/boot/system 等设备。
# 结果：RC_LUN_DISK[cache_lun]=sda、RC_TGT_DEV[recovery]=/dev/sda15 等。
# 显式覆盖（NETREC_DEV_<NAME>）在原有尺寸校验之外，还校验与其它已知分区的
# 设备节点/区间冲突（boot 与 recovery 同为 131072 扇区，绝不能互相顶替）；
# 冲突/重叠直接 rc_die 拒绝，不进入写入流程。
rc_discover() {
    local cache_anchor modem_anchor name meta anchor idx sec disk dev b link raw canon
    local oname ometa oanchor oidx osec odev ob cdisk cstart extra
    local -A EXPECT_DEV=()
    local an bn ad bd ab bb astart bstart asec bsec adisk bdisk
    local -a tnames=()
    local i j var
    RC_DISCOVER_ERR=""
    RC_LUN_DISK=(); RC_TGT_DEV=(); RC_TGT_SECTORS=()
    rc_probe_parts || { RC_DISCOVER_ERR="分区探测失败（ssh 不通或设备无 /sys/class/block）"; return 1; }

    cache_anchor="$(rc_find_anchor 524288 16 || true)"
    modem_anchor="$(rc_find_anchor 393216 41 || true)"
    if [ -n "$cache_anchor" ]; then
        disk="${RC_PART_DISK[$cache_anchor]}"
        RC_LUN_DISK[cache_lun]="$disk"
        rc_ok "LUN 锚点 cache=$cache_anchor（${RC_PART_SECTORS[$cache_anchor]} sectors）-> 磁盘 $disk"
    else
        rc_warn "未找到 cache 锚点（524288 sectors / 分区16）"
    fi
    if [ -n "$modem_anchor" ]; then
        disk="${RC_PART_DISK[$modem_anchor]}"
        RC_LUN_DISK[modem_lun]="$disk"
        rc_ok "LUN 锚点 modem=$modem_anchor -> 磁盘 $disk"
    else
        rc_warn "未找到 modem 锚点（393216 sectors / 分区41）"
    fi

    # 推导所有已知目标（不依赖命令行要写的分区，便于打印全表/回滚）
    for name in $RC_KNOWN_PARTS; do
        meta="$(rc_part_meta "$name")" || continue
        set -- $meta
        anchor="$1"; idx="$2"; sec="$3"
        # sec=0 表示备份里没有该分区尺寸（如 userdata 未备份）：只报告不校验，避免噪音
        if [ -n "${RC_LUN_DISK[$anchor]:-}" ] && [ "$sec" != "0" ]; then
            disk="${RC_LUN_DISK[$anchor]}"
            dev="/dev/$disk$idx"
            EXPECT_DEV["$name"]="$dev"
            if [ "${RC_PART_SECTORS["$disk$idx"]:-}" = "$sec" ] && [ "$sec" != "0" ]; then
                RC_TGT_DEV["$name"]="$dev"
                RC_TGT_SECTORS["$name"]="$sec"
            elif [ -n "${RC_PART_SECTORS["$disk$idx"]:-}" ]; then
                rc_warn "$name 候选 $dev 尺寸不符（期望 ${sec}s，实际 ${RC_PART_SECTORS["$disk$idx"]}s）"
            fi
        fi
    done

    # 回退：/dev/disk/by-partlabel 或 /dev/block/by-name 链接（若 init/udev 建了）
    for name in $RC_KNOWN_PARTS; do
        [ -n "${RC_TGT_DEV[$name]:-}" ] && continue
        link="${RC_PARTLINK["/dev/disk/by-partlabel/$name"]:-}"
        [ -n "$link" ] || link="${RC_PARTLINK["/dev/block/by-name/$name"]:-}"
        [ -n "$link" ] || continue
        b="${link#/dev/}"
        meta="$(rc_part_meta "$name")" || continue
        set -- $meta
        if [ "${RC_PART_SECTORS["$b"]:-}" = "$3" ]; then
            RC_TGT_DEV["$name"]="$link"; RC_TGT_SECTORS["$name"]="$3"
        fi
    done

    # 显式覆盖（排障逃生口）：尺寸校验 + 与其它已知分区的冲突/重叠校验
    for name in $RC_KNOWN_PARTS; do
        var="NETREC_DEV_$(printf '%s' "$name" | tr 'a-z' 'A-Z')"
        [ -n "${!var:-}" ] || continue
        raw="${!var}"
        if ! canon="$(rc_canon_dev "$raw")"; then
            rc_warn "$var=$raw 不是探测到的 /dev/sdXN 分区，忽略覆盖"
            continue
        fi
        b="${canon#/dev/}"
        cdisk="${RC_PART_DISK[$b]:-}"
        cstart="${RC_PART_START[$b]:-}"
        meta="$(rc_part_meta "$name")" || continue
        set -- $meta
        anchor="$1"; idx="$2"; sec="$3"
        if [ "${RC_PART_SECTORS[$b]:-}" != "$sec" ]; then
            rc_warn "$var=$raw 尺寸不符（期望 ${sec}s，实际 ${RC_PART_SECTORS[$b]:-未知}s），忽略覆盖"
            continue
        fi

        # 与其它每个已知分区比对：期望设备节点（锚点发现/回退映射）、已映射目标、
        # 以及锚点未识别时的 (分区号, 尺寸) 身份；再比物理区间是否重叠。
        for oname in $RC_KNOWN_PARTS; do
            [ "$oname" = "$name" ] && continue
            ometa="$(rc_part_meta "$oname")" || continue
            set -- $ometa
            oanchor="$1"; oidx="$2"; osec="$3"
            # (1) 已知分区的期望设备节点 / 期望区间
            if [ -n "${EXPECT_DEV[$oname]:-}" ]; then
                odev="${EXPECT_DEV[$oname]}"
                ob="${odev#/dev/}"
                if [ "$canon" = "$odev" ]; then
                    rc_bad "设备覆盖冲突：$var=$raw 与已知分区 $oname 的期望设备 $odev 相同（疑似写错分区）"
                    rc_die "拒绝：覆盖设备与已知分区 $oname 冲突（未写任何分区）" 1
                fi
                if [ -n "$cstart" ] && [ -n "${RC_PART_START[$ob]:-}" ] \
                   && [ "$cdisk" = "${RC_PART_DISK[$ob]:-}" ] \
                   && rc_ranges_overlap "$cstart" "$sec" "${RC_PART_START[$ob]}" "${RC_PART_SECTORS[$ob]}"; then
                    rc_bad "设备覆盖区间冲突：$var=$raw ($b: start=$cstart, ${sec}s) 与已知分区 $oname ($ob: start=${RC_PART_START[$ob]}, ${RC_PART_SECTORS[$ob]}s) 重叠"
                    rc_die "拒绝：覆盖设备与已知分区 $oname 区间重叠（未写任何分区）" 1
                fi
            else
                # LUN 锚点未识别：退而用 (分区号, 尺寸) 判身份，命中即无法排除写错分区。
                if [ "${b##*[!0-9]}" = "$oidx" ] && [ "$sec" = "$osec" ]; then
                    rc_bad "设备覆盖冲突：$var=$raw ($b: 分区号 ${oidx}, ${sec}s) 与已知分区 $oname 的分区号/尺寸相同，且 $oname 的 LUN 锚点未识别，无法排除写错分区"
                    rc_die "拒绝：覆盖设备可能与已知分区 $oname 冲突（未写任何分区）" 1
                fi
            fi
            # (2) 已映射目标（链接回退 / 先前覆盖）
            if [ -n "${RC_TGT_DEV[$oname]:-}" ]; then
                odev="${RC_TGT_DEV[$oname]}"
                ob="${odev#/dev/}"
                if [ "$canon" = "$odev" ]; then
                    rc_bad "设备覆盖冲突：$var=$raw 与已映射分区 $oname（$odev）是同一设备"
                    rc_die "拒绝：覆盖设备与已映射分区 $oname 冲突（未写任何分区）" 1
                fi
                if [ -n "$cstart" ] && [ -n "${RC_PART_START[$ob]:-}" ] \
                   && [ "$cdisk" = "${RC_PART_DISK[$ob]:-}" ] \
                   && rc_ranges_overlap "$cstart" "$sec" "${RC_PART_START[$ob]}" "${RC_PART_SECTORS[$ob]}"; then
                    rc_bad "设备覆盖区间冲突：$var=$raw ($b: start=$cstart, ${sec}s) 与已映射分区 $oname ($ob: start=${RC_PART_START[$ob]}, ${RC_PART_SECTORS[$ob]}s) 重叠"
                    rc_die "拒绝：覆盖设备与已映射分区 $oname 区间重叠（未写任何分区）" 1
                fi
            fi
        done
        extra=""
        [ "$raw" = "$canon" ] || extra="（原值 $raw）"
        RC_TGT_DEV["$name"]="$canon"; RC_TGT_SECTORS["$name"]="$sec"
        rc_ok "使用显式覆盖 $name=$canon（尺寸校验通过、无冲突）$extra"
    done

    # 最终一致性校验：同一设备节点 / 同一 (disk,start,sectors) 绝不映射到多个分区
    for name in $RC_KNOWN_PARTS; do
        [ -n "${RC_TGT_DEV[$name]:-}" ] && tnames+=("$name")
    done
    for ((i=0; i<${#tnames[@]}; i++)); do
        an="${tnames[$i]}"; ad="${RC_TGT_DEV[$an]}"; ab="${ad#/dev/}"
        astart="${RC_PART_START[$ab]:-}"; asec="${RC_PART_SECTORS[$ab]:-}"; adisk="${RC_PART_DISK[$ab]:-}"
        for ((j=i+1; j<${#tnames[@]}; j++)); do
            bn="${tnames[$j]}"; bd="${RC_TGT_DEV[$bn]}"; bb="${bd#/dev/}"
            bstart="${RC_PART_START[$bb]:-}"; bsec="${RC_PART_SECTORS[$bb]:-}"; bdisk="${RC_PART_DISK[$bb]:-}"
            if [ "$ad" = "$bd" ]; then
                rc_bad "设备映射冲突：$an 与 $bn 都映射到同一设备 $ad"
                rc_die "拒绝：同一设备节点映射到多个分区（未写任何分区）" 1
            fi
            if [ -n "$astart" ] && [ -n "$bstart" ] && [ "$adisk" = "$bdisk" ]; then
                if [ "$astart" = "$bstart" ] && [ "$asec" = "$bsec" ]; then
                    rc_bad "区间映射冲突：$an（$ad）与 $bn（$bd）的 (disk,start,sectors) 相同：($adisk,$astart,$asec)"
                    rc_die "拒绝：同一物理区间映射到多个分区（未写任何分区）" 1
                fi
                if rc_ranges_overlap "$astart" "$asec" "$bstart" "$bsec"; then
                    rc_bad "区间映射重叠：$an（$ad: start=$astart, ${asec}s）与 $bn（$bd: start=$bstart, ${bsec}s）重叠"
                    rc_die "拒绝：目标分区物理区间重叠（未写任何分区）" 1
                fi
            fi
        done
    done

    [ "${#RC_TGT_DEV[@]}" -gt 0 ] && return 0
    RC_DISCOVER_ERR="一个目标分区都没识别出来（见上）"
    return 1
}

# 打印发现结果表
rc_print_targets() {
    local name dev sec state
    rc_info "分区发现结果（LUN 字母无关，按 GPT 分区号+尺寸校验）："
    for name in $RC_KNOWN_PARTS; do
        dev="${RC_TGT_DEV[$name]:-}"
        [ -n "$dev" ] || continue
        sec="${RC_TGT_SECTORS[$name]:-0}"
        state=""
        rc_part_mounted "$dev" && state=" [已挂载!]"
        meta="$(rc_part_meta "$name")"; set -- $meta
        printf '        %-10s %-14s %10s sectors (%s)%s\n' "$name" "$dev" "$sec" "$(rc_hsize $((sec*512)))" "$state"
    done
}

rc_part_mounted() {
    local dev="$1" n m
    n="${dev#/dev/}"
    for m in "${!RC_MOUNTS[@]}"; do
        if [ "$m" = "$dev" ] || [ "$m" = "/dev/$n" ]; then
            return 0
        fi
    done
    return 1
}

# 写入安全等级：safe / critical / forbidden / unknown
rc_part_tier() {
    case " $RC_SAFE_PARTS " in *" $1 "*) echo safe; return 0 ;; esac
    case " $RC_CRITICAL_PARTS " in *" $1 "*) echo critical; return 0 ;; esac
    return 1
}

rc_part_forbidden() {
    case " $RC_FORBIDDEN_PARTS " in *" $1 "*) return 0 ;; esac
    return 1
}

# 主机备份里该分区的 md5（读 manifest，不读 5 GiB 大文件）
rc_backup_md5() {
    local name="$1" f="$BACKUP_MANIFEST"
    [ -f "$f" ] || return 1
    awk -v n="$name.img" '$2 == n {print $1; exit}' "$f"
}

rc_backup_host_file() {
    local name="$1"
    [ -f "$HOST_BACKUP_DIR/$name.img" ] && printf '%s' "$HOST_BACKUP_DIR/$name.img"
}

# 设备分区当前内容的 64 位指纹（前 64 KiB md5），备份/回滚提示用；
# 不读全分区，1 GiB 以下也可用 rc_remote_readback_md5 做全量比对。
RC_HEAD_MD5=""
rc_remote_head_md5() {
    local dev="$1" out
    out="$(rc_send_script D="$(rc_sq "$dev")" <<'EOS' 2>/dev/null
#NETREC_RC=headmd5 v1
PATH=/bin:/sbin:/usr/bin:/usr/sbin; export PATH
D=@D@
H=$(dd if="$D" bs=64 count=1024 2>/dev/null | md5sum | cut -d' ' -f1)
echo "HEAD_MD5=$H"
EOS
)"
    RC_HEAD_MD5=""
    while IFS='=' read -r k v; do
        [ "$k" = "HEAD_MD5" ] && RC_HEAD_MD5="$v"
    done <<<"$out"
    [ -n "$RC_HEAD_MD5" ]
}
