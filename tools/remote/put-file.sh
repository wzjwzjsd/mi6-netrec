#!/usr/bin/env bash
# =============================================================================
# put-file.sh — 主机 → Nura recovery 传文件（R15c）
#
# 传输通道（--transport auto 时的优先级）：
#   1) scp    —— 设备侧必须有 scp 二进制（当前 R13 initramfs 只有 dropbear，
#                **没有 openssh-client/scp/sftp-server**，所以默认会跳过）；
#   2) http   —— 主机起临时 HTTP 服务（tools/remote/http-serve.py）+ 设备侧
#                busybox wget 下载（curl 作为次选）。这是当前镜像的**实际主力通道**；
#   3) stream —— 最后兜底：`cat file | ssh 'cat > dest'`，只要 ssh+cat 即可，
#                但无法显示进度；HTTP 被防火墙拦时用这个。
#
# 安全/一致性：
#   * 只允许写设备上的 /cache /tmp /images /root（--allow-any-dest 才放开）；
#   * 主机先算 md5(+sha256)，设备下载完再算一遍比对，不一致自动重试/失败并清理
#     .part 临时文件；
#   * 目标文件已存在且 md5 相同 → 直接判定成功（幂等，不重复传）；
#   * 传成功后写 `<目标>.md5` 边车文件（含 size/sha256/时间），供
#     flash-partition.sh 直接读取 expected-md5，形成「传→校验→刷」闭环；
#   * 默认**真正传输**（--dry-run 只打印计划）。本脚本不写任何分区。
#
# 用法：
#   ./tools/remote/put-file.sh --file ROM.zip
#   ./tools/remote/put-file.sh --file boot.img --dest /cache/images
#   ./tools/remote/put-file.sh --file gui/bin/netrec-gui --dest /tmp --name netrec-gui
#   ./tools/remote/put-file.sh --file big.img --dest /cache/images --transport http --dry-run
#
# 退出码：0 成功/幂等；1 前置检查失败（未传输）；2 用法；3 传输/校验失败
# =============================================================================
set -uo pipefail

RC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=remote-common.sh
. "$RC_DIR/remote-common.sh"

usage() { sed -n '2,30p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 2; }

FILE=""
DEST="$R_IMAGES"
NAME=""
TRANSPORT="auto"
DRY_RUN=0
FORCE=0
ALLOW_ANY_DEST=0
DO_SHA256=1
HTTP_ADDR=""
HTTP_PORT="0"
RETRIES="${RETRIES:-1}"

while [ $# -gt 0 ]; do
    case "$1" in
        --file)       FILE="${2:?--file 需要路径}"; shift 2 ;;
        --dest)       DEST="${2:?--dest 需要目录}"; shift 2 ;;
        --name)       NAME="${2:?--name 需要文件名}"; shift 2 ;;
        --transport)  TRANSPORT="${2:?}"; shift 2 ;;
        --host)       REMOTE_HOST="${2:?}"; shift 2 ;;
        --port)       REMOTE_PORT="${2:?}"; shift 2 ;;
        --user)       REMOTE_USER="${2:?}"; shift 2 ;;
        --key)        SSH_KEY="${2:?}"; shift 2 ;;
        --http-addr)  HTTP_ADDR="${2:?}"; shift 2 ;;
        --http-port)  HTTP_PORT="${2:?}"; shift 2 ;;
        --retries)    RETRIES="${2:?}"; shift 2 ;;
        --dry-run)    DRY_RUN=1; shift ;;
        --force)      FORCE=1; shift ;;
        --allow-any-dest) ALLOW_ANY_DEST=1; shift ;;
        --no-sha256)  DO_SHA256=0; shift ;;
        -h|--help)    usage ;;
        *) rc_say "未知参数: $1"; usage ;;
    esac
done

case "$TRANSPORT" in auto|scp|http|stream) ;; *) rc_say "--transport 只能是 auto|scp|http|stream"; exit 2 ;; esac

rc_init_log put-file "$([ "$DRY_RUN" = "1" ] && echo dryrun || echo run)"

# ---------------------------------------------------------------------------
# 1. 主机侧文件 + 参数校验
# ---------------------------------------------------------------------------
rc_step "1/6 主机文件与参数"
[ -n "$FILE" ] || rc_die "缺少 --file" 2
[ -f "$FILE" ] || rc_die "主机文件不存在: $FILE" 1
FILE="$(realpath -- "$FILE")"
H_SIZE="$(rc_host_size "$FILE")"
[ "${H_SIZE:-0}" -gt 0 ] || rc_die "主机文件为空: $FILE" 1
if [ -z "$NAME" ]; then NAME="$(basename -- "$FILE")"; fi
case "$NAME" in
    [A-Za-z0-9]* ) ;;
    *) rc_die "文件名必须以字母/数字开头: $NAME" 2 ;;
esac
case "$NAME" in
    *[!A-Za-z0-9._+-]*) rc_die "文件名含非法字符（只允许 A-Za-z0-9._+-）: $NAME" 2 ;;
esac
[ "${#NAME}" -le 128 ] || rc_die "文件名过长: $NAME" 2
case "$DEST" in
    /*) ;;
    *) rc_die "--dest 必须是设备绝对路径: $DEST" 2 ;;
esac
case "$DEST" in
    *..*) rc_die "--dest 不允许包含 ..: $DEST" 2 ;;
    *[\'\"\ \	]*) rc_die "--dest 含空白/引号: $DEST" 2 ;;
esac
DEST="${DEST%/}"
case "$DEST" in ""|"/") rc_die "--dest 不能是 /" 2 ;; esac
if [ "$ALLOW_ANY_DEST" != "1" ]; then
    case "$DEST" in
        /cache|/cache/*|/tmp|/tmp/*|/images|/images/*|/root|/root/*) ;;
        *) rc_die "拒绝写设备目录 $DEST（白名单 /cache /tmp /images /root；如确需请加 --allow-any-dest）" 2 ;;
    esac
fi
TARGET="$DEST/$NAME"

rc_ok "源文件 $FILE"
rc_info "大小 $(rc_hsize "$H_SIZE") ($H_SIZE B)"
rc_info "设备目标 $TARGET"
[ "$DRY_RUN" = "1" ] && rc_warn "DRY-RUN：只打印计划，不传输、不写设备"

H_MD5="$(rc_host_md5 "$FILE")"
[ -n "$H_MD5" ] || rc_die "主机 md5sum 失败" 1
rc_ok "主机 md5 $H_MD5"
if [ "$DO_SHA256" = "1" ]; then
    H_SHA256="$(rc_host_sha256 "$FILE")"
    rc_info "主机 sha256 $H_SHA256"
else
    H_SHA256=""
fi

# ---------------------------------------------------------------------------
# 2. SSH + 能力探测
# ---------------------------------------------------------------------------
rc_step "2/6 连接 recovery"
rc_connect || exit 1
rc_print_remote_info
rc_feat md5sum || rc_die "设备侧缺少 md5sum，无法保证传输完整性" 1
RC_TRANSPORT=""
rc_pick_transport() {
    case "$TRANSPORT" in
        scp|http|stream) RC_TRANSPORT="$TRANSPORT"; return 0 ;;
    esac
    if rc_feat scp; then RC_TRANSPORT="scp"
    elif rc_feat wget || rc_feat curl; then RC_TRANSPORT="http"
    else RC_TRANSPORT="stream"; fi
}
rc_pick_transport

rc_info "设备侧能力: md5sum=$(rc_feat md5sum && echo y || echo n) sha256sum=$(rc_feat sha256sum && echo y || echo n) wget=$(rc_feat wget && echo y || echo n) curl=$(rc_feat curl && echo y || echo n) scp=$(rc_feat scp && echo y || echo n)"
rc_ok "传输通道: $RC_TRANSPORT（--transport $TRANSPORT）"
if [ "$RC_TRANSPORT" = "http" ]; then
    if [ -z "$HTTP_ADDR" ]; then
        HTTP_ADDR="$(ip route get "$REMOTE_HOST" 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n1)"
    fi
    [ -n "$HTTP_ADDR" ] || rc_die "无法确定主机对 $REMOTE_HOST 的出口 IP（可用 --http-addr 指定）" 1
    case "$HTTP_ADDR" in
        127.*) rc_die "主机出口 IP 是 127.0.0.1，手机不可达（检查网络）" 1 ;;
    esac
    rc_ok "主机 HTTP 出口 $HTTP_ADDR（端口由 http-serve.py 分配，可用 --http-port 固定）"
fi

write_sidecar() {
    local final="$1" transport="$2" md5="$3" size="$4" sha="$5"
    local side="$final.md5"
    local payload
    payload="$(
        printf '%s  %s\n' "$md5" "$NAME"
        printf '# size=%s sha256=%s ts=%s transport=%s src=%s\n' \
            "$size" "${sha:-none}" "$(date '+%F %T %z')" "$transport" "$(basename -- "$FILE")"
    )"
    printf '%s\n' "$payload" | rc_remote_write_file "$side" || {
        rc_warn "边车文件写入失败: $side（不影响文件本身）"
        return 1
    }
    rc_ok "边车 manifest: $side"
}

# ---------------------------------------------------------------------------
# 3. 目标目录 / 空间 / 幂等
# ---------------------------------------------------------------------------
rc_step "3/6 目标目录与空间"
if rc_remote_stat "$DEST"; then
    if [ "$RC_ST_ISREG" = "1" ]; then rc_die "设备目标 $DEST 是普通文件，不是目录" 1; fi
    rc_ok "设备目录存在 $DEST"
else
    if [ "$DRY_RUN" = "1" ]; then
        rc_warn "设备目录不存在，execute 时将 mkdir -p $DEST"
    else
        rc_remote_mkdir "$DEST" || rc_die "无法创建设备目录 $DEST" 1
        rc_ok "已创建设备目录 $DEST"
    fi
fi

# 空间探测：目标目录不存在时退到其父目录
DF_PROBE="$DEST"
if ! rc_remote_df "$DF_PROBE"; then
    DF_PROBE="$DEST"
    while [ "$DF_PROBE" != "/" ] && ! rc_remote_df "$DF_PROBE"; do
        DF_PROBE="$(dirname -- "$DF_PROBE")"
    done
fi
FREE_KB="${RC_DF_FREE_KB:-0}"
NEED_KB=$(( (H_SIZE + 1048575) / 1024 + 4096 ))
rc_info "设备可用空间 ${FREE_KB} KiB，需要约 ${NEED_KB} KiB（含 4 MiB 余量）"
if [ "$FREE_KB" -gt 0 ] && [ "$FREE_KB" -lt "$NEED_KB" ]; then
    rc_bad "设备空间不足（可用 ${FREE_KB} KiB < 需要 ${NEED_KB} KiB）"
    rc_info "大文件（如 5 GiB system.img）请用 flash-partition.sh --stream 直接流式写分区，不要放 /cache"
    exit 1
fi
[ "$FREE_KB" -gt 0 ] && rc_ok "空间检查通过" || rc_warn "未能读取设备可用空间（继续，传输后由校验兜底）"

EXIST_MD5=""
if rc_remote_stat "$TARGET"; then
    if [ "$RC_ST_ISREG" != "1" ]; then rc_die "设备目标 $TARGET 已存在且不是普通文件" 1; fi
    if rc_remote_md5 "$TARGET"; then EXIST_MD5="$RC_MD5"; fi
    if [ "$EXIST_MD5" = "$H_MD5" ]; then
        if [ "$DRY_RUN" = "1" ]; then
            rc_ok "设备已有同一文件（md5 一致），execute 时会直接跳过传"
        else
            rc_ok "设备已有同一文件（md5 一致），跳过传输（幂等）"
        fi
        if [ "$DRY_RUN" != "1" ]; then
            write_sidecar "$TARGET" "already-present" "$H_MD5" "$H_SIZE" "$H_SHA256" || true
        fi
        rc_summary
        exit 0
    fi
    if [ "$FORCE" != "1" ]; then
        rc_bad "设备目标已存在且内容不同（设备 md5=${EXIST_MD5:-未知}，主机 md5=$H_MD5）"
        rc_info "确认要覆盖请加 --force（会先传 .part，校验通过后才原子替换）"
        exit 1
    fi
    rc_warn "设备目标已存在且内容不同，--force 将在校验通过后覆盖"
fi

# ---------------------------------------------------------------------------
# 4. dry-run
# ---------------------------------------------------------------------------
rc_step "4/6 计划"
if [ "$RC_TRANSPORT" = "http" ]; then
    rc_info "http : 主机 $HTTP_ADDR:<port> 提供 $NAME → 设备 wget 下载到 $TARGET.part → md5 校验 → mv"
elif [ "$RC_TRANSPORT" = "scp" ]; then
    rc_info "scp  : $REMOTE_SCP_BIN → $RC_SSH_TARGET:$TARGET.part → md5 校验 → mv"
else
    rc_info "stream: cat $FILE | ssh 'cat > $TARGET.part' → md5 校验 → mv"
fi
rc_info "校验 : md5=$H_MD5$( [ -n "$H_SHA256" ] && echo " sha256=$H_SHA256" )"
if [ "$DRY_RUN" = "1" ]; then
    rc_ok "dry-run 通过（未传输）"
    rc_summary
    exit 0
fi

# ---------------------------------------------------------------------------
# 5. 传输
# ---------------------------------------------------------------------------
rc_step "5/6 传输"
TMP="$DEST/.$NAME.part.$$"
RC_SERVE_PID=""
RC_SERVE_DIR=""
cleanup_transport() {
    if [ -n "$RC_SERVE_PID" ]; then kill "$RC_SERVE_PID" 2>/dev/null || true; wait "$RC_SERVE_PID" 2>/dev/null || true; fi
    [ -n "$RC_SERVE_DIR" ] && rm -rf "$RC_SERVE_DIR"
    RC_SERVE_PID=""; RC_SERVE_DIR=""
}
trap cleanup_transport EXIT

do_scp() {
    rc_info "scp 传输：$FILE → $RC_SSH_TARGET:$TMP"
    local scp_args=()
    [ -n "${SSH_KEY:-}" ] && [ -f "$SSH_KEY" ] && scp_args+=(-i "$SSH_KEY")
    scp_args+=(-P "$REMOTE_PORT")
    scp_args+=(-o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
               -o "ConnectTimeout=$CONNECT_TIMEOUT")
    local ok=1
    # OpenSSH>=9 默认 SFTP 协议；dropbear 无 sftp-server，故先试 legacy -O。
    "$REMOTE_SCP_BIN" -O -q "${scp_args[@]}" "$FILE" "$RC_SSH_TARGET:$TMP" && ok=0
    if [ "$ok" != "0" ]; then
        rc_warn "scp -O 失败，尝试默认协议（需设备侧 scp/sftp-server）"
        "$REMOTE_SCP_BIN" -q "${scp_args[@]}" "$FILE" "$RC_SSH_TARGET:$TMP" && ok=0
    fi
    [ "$ok" = "0" ]
}

do_http() {
    local serve_log port i url
    RC_SERVE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/netrec-put.XXXXXX")" || return 1
    ln -s -- "$FILE" "$RC_SERVE_DIR/$NAME" || return 1
    serve_log="$RC_SERVE_DIR/serve.log"
    python3 "$RTOOLS/http-serve.py" --dir "$RC_SERVE_DIR" --bind "$HTTP_ADDR" --port "$HTTP_PORT" \
        >"$serve_log" 2>&1 &
    RC_SERVE_PID=$!
    port=""
    for i in $(seq 1 50); do
        [ -s "$serve_log" ] && port="$(sed -n 's/^NETREC_HTTP port=\([0-9]*\).*/\1/p' "$serve_log" | head -n1)"
        [ -n "$port" ] && break
        kill -0 "$RC_SERVE_PID" 2>/dev/null || break
        sleep 0.1
    done
    if [ -z "$port" ]; then
        rc_warn "主机 HTTP 服务启动失败：$(tail -n 3 "$serve_log" 2>/dev/null | tr '\n' ' ')"
        cleanup_transport
        return 1
    fi
    rc_info "HTTP 服务 $HTTP_ADDR:$port（$RC_SERVE_DIR）"
    url="http://$HTTP_ADDR:$port/$NAME"
    local dl=""
    if rc_feat wget; then
        dl="wget -O"
        rc_send_script U="$(rc_sq "$url")" T="$(rc_sq "$TMP")" D="$(rc_sq "$DEST")" <<'EOS'
#NETREC_RC=httpget v1
PATH=/bin:/sbin:/usr/bin:/usr/sbin; export PATH
U=@U@
T=@T@
D=@D@
cd "$D" 2>/dev/null || exit 3
rm -f "$T" 2>/dev/null
wget -q -O "$T" "$U" || exit 4
EOS
    elif rc_feat curl; then
        dl="curl -o"
        rc_send_script U="$(rc_sq "$url")" T="$(rc_sq "$TMP")" D="$(rc_sq "$DEST")" <<'EOS'
#NETREC_RC=httpget v1
PATH=/bin:/sbin:/usr/bin:/usr/sbin; export PATH
U=@U@
T=@T@
D=@D@
cd "$D" 2>/dev/null || exit 3
rm -f "$T" 2>/dev/null
curl -sS -f -o "$T" "$U" || exit 4
EOS
    else
        rc_warn "设备既无 wget 也无 curl，HTTP 通道不可用"
        cleanup_transport
        return 1
    fi
    local rc=$?
    cleanup_transport
    if [ "$rc" != "0" ]; then
        rc_warn "设备侧 $dl 下载失败（rc=$rc）；可能主机防火墙拦入站/不同网段"
        return 1
    fi
    return 0
}

do_stream() {
    rc_info "stream 传输：cat $FILE | ssh 'cat > $TMP'"
    local rc
    set -o pipefail
    cat -- "$FILE" | rsh_raw "cat > $(rc_sq "$TMP")"
    rc=$?
    [ "$rc" = "0" ]
}

verify_tmp() {
    local got
    if ! rc_remote_stat "$TMP"; then rc_warn "设备侧找不到临时文件 $TMP"; return 1; fi
    if [ "$RC_ST_SIZE" != "$H_SIZE" ]; then
        rc_warn "大小不一致：设备 $RC_ST_SIZE B / 主机 $H_SIZE B"
        return 1
    fi
    if ! rc_remote_md5 "$TMP"; then rc_warn "设备侧 md5sum 失败"; return 1; fi
    got="$RC_MD5"
    if [ "$got" != "$H_MD5" ]; then
        rc_warn "md5 不一致：设备 $got / 主机 $H_MD5"
        return 1
    fi
    rc_ok "md5 校验通过 $got"
    if [ "$DO_SHA256" = "1" ] && rc_feat sha256sum; then
        if rc_remote_sha256 "$TMP"; then
            if [ "$RC_SHA256" = "$H_SHA256" ]; then
                rc_ok "sha256 校验通过 $RC_SHA256"
            else
                rc_warn "sha256 不一致：设备 $RC_SHA256 / 主机 $H_SHA256"
                return 1
            fi
        else
            rc_warn "设备 sha256sum 执行失败（md5 已通过，继续）"
        fi
    fi
    return 0
}

ATTEMPT_OK=0
TRY=0
while [ "$TRY" -le "$RETRIES" ]; do
    TRY=$((TRY + 1))
    [ "$TRY" -gt 1 ] && rc_warn "第 $TRY 次尝试（共 $((RETRIES + 1)) 次）"
    rc_remote_rm "$TMP" >/dev/null 2>&1 || true
    case "$RC_TRANSPORT" in
        scp)    do_scp    || rc_warn "scp 通道失败" ;;
        http)   do_http   || rc_warn "HTTP 通道失败" ;;
        stream) do_stream || rc_warn "stream 通道失败" ;;
    esac
    if verify_tmp; then ATTEMPT_OK=1; break; fi
    rc_remote_rm "$TMP" >/dev/null 2>&1 || true
    # auto 模式按 scp → http → stream 逐级降级
    if [ "$TRANSPORT" = "auto" ]; then
        case "$RC_TRANSPORT" in
            scp)
                if rc_feat wget || rc_feat curl; then
                    rc_warn "scp 不可用/失败，自动降级 HTTP"
                    RC_TRANSPORT="http"
                else
                    rc_warn "scp 失败且无 wget/curl，降级 stream"
                    RC_TRANSPORT="stream"
                fi
                ;;
            http) rc_warn "HTTP 失败，自动降级 stream"; RC_TRANSPORT="stream" ;;
        esac
    fi
done

if [ "$ATTEMPT_OK" != "1" ]; then
    rc_remote_rm "$TMP" >/dev/null 2>&1 || true
    rc_bad "传输失败（已清理设备侧临时文件）"
    rc_info "排查：ssh 能通但传不过去 → 试 --transport stream；HTTP 被拦 → 检查主机防火墙入站端口"
    rc_summary
    exit 3
fi

# ---------------------------------------------------------------------------
# 6. 原子替换 + 收尾
# ---------------------------------------------------------------------------
rc_step "6/6 落地"
if ! rc_remote_mv "$TMP" "$TARGET"; then
    rc_remote_rm "$TMP" >/dev/null 2>&1 || true
    rc_bad "设备侧 mv 失败：$TMP → $TARGET"
    rc_summary
    exit 3
fi
rc_ok "已落地 $TARGET（$(rc_hsize "$H_SIZE")，transport=$RC_TRANSPORT，md5=$H_MD5）"
write_sidecar "$TARGET" "$RC_TRANSPORT" "$H_MD5" "$H_SIZE" "$H_SHA256" || true

rc_say ""
rc_ok "传输完成：$TARGET"
rc_info "下一步（dry-run 先看计划）："
rc_info "  ./tools/remote/flash-partition.sh --image $TARGET --partition recovery --dry-run"
rc_info "边车 md5：$TARGET.md5（flash-partition.sh 会自动读取）"
rc_summary
exit 0
