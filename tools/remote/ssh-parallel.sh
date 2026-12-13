#!/usr/bin/env bash
# =============================================================================
# ssh-parallel.sh — 对多个 SSH 目标并发执行同一条命令/脚本（主机侧，R19）
#
# 典型用途：recovery 的 dropbear 是 fork-per-connection（无会话数限制），
# 可以同时开多个 ssh 采集日志/并行刷写/压测；这个脚本把「对 N 个目标跑同
# 一条命令」封装成一条命令，逐目标打印输出和退出码，最后汇总。
#
# 目标写法 host[:port]，也接受 user@host[:port]；别名 recovery =
# 192.168.2.240（recovery 的默认静态 IP，22/2222 都监听）。
#
# 用法（默认目标就是 recovery 192.168.2.240:22）：
#   ./tools/remote/ssh-parallel.sh --cmd 'netrec-ctl status | head -3'
#   ./tools/remote/ssh-parallel.sh --cmd 'uname -a' \
#       --targets 'recovery recovery:2222 root@10.0.0.9:22'
#   ./tools/remote/ssh-parallel.sh --file ./tools/remote/collect.sh --key ~/.ssh/id_ed25519
#   ./tools/remote/ssh-parallel.sh --dry-run --targets 'recovery 192.168.2.240:2222' \
#       --cmd 'sleep 3; echo hello'
#
# 密码登录（recovery 每次启动的 6 位码）：
#   ./tools/remote/ssh-parallel.sh --password "$CODE" --cmd 'id'
#   需要主机装 sshpass（Arch: pacman -S sshpass）；密码经 SSHPASS 环境变量
#   传给 sshpass -e，不出现在进程 argv 里。没有 sshpass 时脚本会明确报错。
#
# 选项：
#   --targets LIST   目标列表，空格或逗号分隔，默认 "recovery"（=192.168.2.240:22）
#   --cmd CMD        在远端执行的命令（作为一条 sh 命令传给 ssh）
#   --file PATH      本地脚本，内容通过 stdin 交给远端 `sh -s` 执行（与 --cmd 二选一）
#   --key PATH       ssh 私钥（默认：$SSH_KEY，否则 ~/.ssh/id_ed25519 若存在）
#   --password PASS  密码认证（需要 sshpass，见上）
#   --user NAME      远端用户名，默认 root
#   --jobs N, -j N   最大并发数，0（默认）= 全部同时跑
#   --timeout SEC    连接超时 ConnectTimeout，默认 8
#   --dry-run        只打印将要执行的 ssh 命令，不连任何目标
#   --strict-host-key 校验 host key（默认关闭：recovery 的 dropbear -R 每次
#                    启动都重新生成 host key，严格校验会直接失败）
#   --ssh-bin PATH   ssh 可执行文件（测试钩子，也可用环境变量 SSH_PARALLEL_SSH）
#   --quiet, -q      只打印失败目标，最后仍打印汇总
#   -h, --help       帮助
#
# 退出码：0 全部目标退出码为 0；1 至少一个目标失败；2 参数错误。
# 输出：每个目标一段 "=== target (rc=N, Xms) ===" + stdout/stderr，最后
#       "ssh-parallel: N targets, X ok, Y failed" 汇总。
# =============================================================================
set -uo pipefail

SELF="$(basename "$0")"
SSH_BIN="${SSH_PARALLEL_SSH:-ssh}"
DEFAULT_TARGETS="recovery"
RECOVERY_ALIAS_HOST="192.168.2.240"
DEFAULT_USER="root"

TARGETS_SPEC=""
REMOTE_USER=""
KEY=""
PASSWORD=""
CMD=""
SCRIPT_FILE=""
DRY_RUN=0
JOBS=0
TIMEOUT=8
STRICT=0
QUIET=0
HAVE_CMD=0
HAVE_FILE=0

die() {
    printf '%s: %s\n' "$SELF" "$*" >&2
    exit 2
}

usage() {
    cat >&2 <<'EOF'
用法: ssh-parallel.sh [选项] (--cmd 'CMD' | --file SCRIPT)

  --targets LIST    目标列表，空格/逗号分隔，默认 "recovery"
                    （recovery = 192.168.2.240，默认端口 22）
                    写法: host[:port] 或 user@host[:port]
  --cmd CMD         远端执行一条 sh 命令
  --file PATH       本地脚本 -> 远端 `sh -s`（与 --cmd 二选一）
  --key PATH        ssh 私钥（默认 $SSH_KEY 或 ~/.ssh/id_ed25519）
  --password PASS   密码认证（需要 sshpass；经 SSHPASS 环境变量传递）
  --user NAME       远端用户，默认 root
  --jobs N, -j N    最大并发数，0（默认）= 全部同时
  --timeout SEC     连接超时，默认 8
  --dry-run, -n     只打印 ssh 命令，不连接
  --strict-host-key 校验 host key（默认关闭，recovery 每次重启换 host key）
  --ssh-bin PATH    ssh 可执行文件（测试钩子，或环境变量 SSH_PARALLEL_SSH）
  --quiet, -q       只打印失败目标
  -h, --help        本帮助

示例:
  ssh-parallel.sh --cmd 'uname -a'
  ssh-parallel.sh --targets 'recovery recovery:2222 root@10.0.0.9:22' --cmd 'id'
  ssh-parallel.sh --file ./collect.sh --key ~/.ssh/id_ed25519
  ssh-parallel.sh --dry-run --cmd 'sleep 3; echo hi'

退出码: 0 全部成功；1 至少一个目标失败；2 参数错误。
EOF
    return 0
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --targets)      [ "$#" -ge 2 ] || die "--targets 需要参数"; TARGETS_SPEC=$2; shift 2 ;;
        --targets=*)    TARGETS_SPEC=${1#*=}; shift ;;
        --cmd)          [ "$#" -ge 2 ] || die "--cmd 需要参数"; CMD=$2; HAVE_CMD=1; shift 2 ;;
        --cmd=*)        CMD=${1#*=}; HAVE_CMD=1; shift ;;
        --file)         [ "$#" -ge 2 ] || die "--file 需要参数"; SCRIPT_FILE=$2; HAVE_FILE=1; shift 2 ;;
        --file=*)       SCRIPT_FILE=${1#*=}; HAVE_FILE=1; shift ;;
        --key)          [ "$#" -ge 2 ] || die "--key 需要参数"; KEY=$2; shift 2 ;;
        --key=*)        KEY=${1#*=}; shift ;;
        --password)     [ "$#" -ge 2 ] || die "--password 需要参数"; PASSWORD=$2; shift 2 ;;
        --password=*)   PASSWORD=${1#*=}; shift ;;
        --user)         [ "$#" -ge 2 ] || die "--user 需要参数"; REMOTE_USER=$2; shift 2 ;;
        --user=*)       REMOTE_USER=${1#*=}; shift ;;
        --jobs|-j)      [ "$#" -ge 2 ] || die "$1 需要参数"; JOBS=$2; shift 2 ;;
        --jobs=*)       JOBS=${1#*=}; shift ;;
        --timeout)      [ "$#" -ge 2 ] || die "--timeout 需要参数"; TIMEOUT=$2; shift 2 ;;
        --timeout=*)    TIMEOUT=${1#*=}; shift ;;
        --ssh-bin)      [ "$#" -ge 2 ] || die "--ssh-bin 需要参数"; SSH_BIN=$2; shift 2 ;;
        --ssh-bin=*)    SSH_BIN=${1#*=}; shift ;;
        --dry-run|-n)   DRY_RUN=1; shift ;;
        --strict-host-key) STRICT=1; shift ;;
        --quiet|-q)     QUIET=1; shift ;;
        -h|--help)      usage; exit 0 ;;
        --)             shift; break ;;
        -*)             die "未知选项: $1（--help 查看用法）" ;;
        *)              die "多余的参数: $1（命令请用 --cmd/--file）" ;;
    esac
done

# ---------------------------------------------------------------------------
# 参数校验
# ---------------------------------------------------------------------------
[ "$HAVE_CMD" -eq 1 ] || [ "$HAVE_FILE" -eq 1 ] || die "必须给 --cmd '...' 或 --file PATH（--help）"
[ "$HAVE_CMD" -eq 1 ] && [ "$HAVE_FILE" -eq 1 ] && die "--cmd 与 --file 只能二选一"
if [ "$HAVE_FILE" -eq 1 ] && [ ! -r "$SCRIPT_FILE" ]; then
    die "--file 不可读: $SCRIPT_FILE"
fi
case "$JOBS" in
    ''|*[!0-9]*) die "--jobs 需要非负整数: $JOBS" ;;
esac
case "$TIMEOUT" in
    ''|*[!0-9]*) die "--timeout 需要正整数: $TIMEOUT" ;;
esac
case "$TIMEOUT" in 0) die "--timeout 必须 > 0" ;; esac
[ -n "$TARGETS_SPEC" ] || TARGETS_SPEC="$DEFAULT_TARGETS"

# 默认私钥：与 tools/remote 其它脚本一致（~/.ssh 是只读也不影响读取）
if [ -z "$KEY" ] && [ -n "${SSH_KEY:-}" ]; then
    KEY=$SSH_KEY
fi
if [ -z "$KEY" ] && [ -r "$HOME/.ssh/id_ed25519" ]; then
    KEY="$HOME/.ssh/id_ed25519"
fi
[ -n "$KEY" ] && [ ! -r "$KEY" ] && die "--key 不可读: $KEY"

[ -n "$REMOTE_USER" ] || REMOTE_USER="$DEFAULT_USER"

# ---------------------------------------------------------------------------
# 目标解析：host[:port] / user@host[:port] / recovery 别名
# ---------------------------------------------------------------------------
TARGETS=()
resolve_target() { # $1 = token -> 设置 R_USER R_HOST R_PORT
    local tok=$1 tuser rest host port
    tuser=$REMOTE_USER
    case "$tok" in
        *@*)
            tuser=${tok%@*}
            rest=${tok#*@}
            ;;
        *) rest=$tok ;;
    esac
    case "$rest" in
        *:*)
            host=${rest%:*}
            port=${rest##*:}
            ;;
        *)
            host=$rest
            port=22
            ;;
    esac
    [ -n "$host" ] || die "目标缺少主机: '$tok'"
    case "$port" in
        ''|*[!0-9]*) die "目标端口非法: '$tok'" ;;
    esac
    if [ "$host" = "recovery" ]; then
        host=$RECOVERY_ALIAS_HOST
    fi
    R_USER=$tuser
    R_HOST=$host
    R_PORT=$port
}

# 空格或逗号分隔（兼容 "a b" / "a,b" / "a, b"）
TARGET_TOKENS=()
_norm=${TARGETS_SPEC//,/ }
read -r -a TARGET_TOKENS <<<"$_norm" || true
[ "${#TARGET_TOKENS[@]}" -gt 0 ] || die "目标列表为空: '$TARGETS_SPEC'"
for _tok in "${TARGET_TOKENS[@]}"; do
    [ -n "$_tok" ] || continue
    resolve_target "$_tok"
    TARGETS+=("$R_USER@$R_HOST:$R_PORT")
done
[ "${#TARGETS[@]}" -gt 0 ] || die "没有有效目标: '$TARGETS_SPEC'"

# ---------------------------------------------------------------------------
# ssh 参数
# ---------------------------------------------------------------------------
SSHOPTS=(
    -o ConnectTimeout="$TIMEOUT"
    -o LogLevel=ERROR
)
if [ "$STRICT" -eq 1 ]; then
    SSHOPTS+=(-o StrictHostKeyChecking=accept-new)
    SSHOPTS+=(-o "UserKnownHostsFile=${HOME}/.ssh/known_hosts_ssh_parallel")
else
    # recovery 的 dropbear -R 每次启动生成新 host key -> 默认不校验
    SSHOPTS+=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null)
fi
[ -n "$KEY" ] && SSHOPTS+=(-i "$KEY")
[ -n "$KEY" ] && SSHOPTS+=(-o IdentitiesOnly=yes)

SSHPASS_CMD=()
if [ -n "$PASSWORD" ]; then
    if command -v sshpass >/dev/null 2>&1; then
        SSHPASS_CMD=(sshpass -e)
        SSHOPTS+=(-o PreferredAuthentications=password -o PubkeyAuthentication=no)
        SSHOPTS+=(-o BatchMode=no -o NumberOfPasswordPrompts=1)
    else
        if [ "$DRY_RUN" -eq 1 ]; then
            printf '%s: WARN 密码认证需要 sshpass，但主机未安装（Arch: pacman -S sshpass）；' "$SELF" >&2
            printf 'dry-run 继续，真实执行会失败\n' >&2
        else
            die "密码认证需要 sshpass，但主机未安装（Arch: pacman -S sshpass）；或改用 --key 公钥登录"
        fi
    fi
else
    SSHOPTS+=(-o BatchMode=yes)
fi

remote_cmd=()
if [ "$HAVE_CMD" -eq 1 ]; then
    remote_cmd=("$CMD")
else
    remote_cmd=(sh -s)
fi

# ---------------------------------------------------------------------------
# dry-run：只打印
# ---------------------------------------------------------------------------
if [ "$DRY_RUN" -eq 1 ]; then
    printf '%s: dry-run, %d target(s), jobs=%s, timeout=%ss%s\n' \
        "$SELF" "${#TARGETS[@]}" "$([ "$JOBS" -gt 0 ] && echo "$JOBS" || echo unlimited)" \
        "$TIMEOUT" "$([ -n "$KEY" ] && echo ", key=$KEY" || echo "")"
    for _i in "${!TARGETS[@]}"; do
        _t=${TARGETS[$_i]}
        _h=${_t##*@}
        _port=${_h##*:}
        _hostuser=${_t%:*}
        printf -- '[dry-run]'
        if [ -n "$PASSWORD" ]; then
            if command -v sshpass >/dev/null 2>&1; then
                printf ' sshpass -p %q' '***'
            else
                printf ' sshpass(未安装) -p %q' '***'
            fi
        fi
        printf ' %q' "$SSH_BIN"
        for _o in "${SSHOPTS[@]}"; do
            printf ' %q' "$_o"
        done
        printf ' -p %q %q' "$_port" "$_hostuser"
        if [ "$HAVE_CMD" -eq 1 ]; then
            printf ' %q\n' "$CMD"
        else
            printf ' sh -s < %q\n' "$SCRIPT_FILE"
        fi
    done
    exit 0
fi

# ---------------------------------------------------------------------------
# 真实执行
# ---------------------------------------------------------------------------
command -v "$SSH_BIN" >/dev/null 2>&1 || die "找不到 ssh 可执行文件: $SSH_BIN"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ssh-parallel.XXXXXX") || die "无法创建临时目录（TMPDIR=${TMPDIR:-/tmp}）"
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT INT TERM HUP

now_ms() {
    local n
    n=$(date +%s%N 2>/dev/null) || n=""
    case "$n" in
        ''|*[!0-9]*) date +%s000000000 ;;
        *) printf '%s' "$((n / 1000000))" ;;
    esac
}

run_one() { # $1 idx, $2 user, $3 host, $4 port
    local idx=$1 user=$2 host=$3 port=$4 out err rc t0 t1
    out="$TMP/$idx.out"
    err="$TMP/$idx.err"
    t0=$(now_ms)
    if [ "$HAVE_CMD" -eq 1 ]; then
        if [ "${#SSHPASS_CMD[@]}" -gt 0 ]; then
            SSHPASS="$PASSWORD" "${SSHPASS_CMD[@]}" "$SSH_BIN" "${SSHOPTS[@]}" \
                -p "$port" "$user@$host" "$CMD" >"$out" 2>"$err"
        else
            "$SSH_BIN" "${SSHOPTS[@]}" -p "$port" "$user@$host" "$CMD" >"$out" 2>"$err"
        fi
    else
        if [ "${#SSHPASS_CMD[@]}" -gt 0 ]; then
            SSHPASS="$PASSWORD" "${SSHPASS_CMD[@]}" "$SSH_BIN" "${SSHOPTS[@]}" \
                -p "$port" "$user@$host" "${remote_cmd[@]}" <"$SCRIPT_FILE" >"$out" 2>"$err"
        else
            "$SSH_BIN" "${SSHOPTS[@]}" -p "$port" "$user@$host" "${remote_cmd[@]}" \
                <"$SCRIPT_FILE" >"$out" 2>"$err"
        fi
    fi
    rc=$?
    t1=$(now_ms)
    printf '%s\n' "$rc" >"$TMP/$idx.rc"
    printf '%s\n' "$((t1 - t0))" >"$TMP/$idx.ms"
}

START_TS=$(now_ms)
running=0
launched=0
for _i in "${!TARGETS[@]}"; do
    _t=${TARGETS[$_i]}
    _user=${_t%@*}
    _hp=${_t##*@}
    _host=${_hp%:*}
    _port=${_hp##*:}
    if [ "$JOBS" -gt 0 ]; then
        while [ "$running" -ge "$JOBS" ]; do
            wait -n 2>/dev/null || true
            running=$((running - 1))
        done
    fi
    run_one "$_i" "$_user" "$_host" "$_port" &
    running=$((running + 1))
    launched=$((launched + 1))
done
wait

# ---------------------------------------------------------------------------
# 输出 + 汇总
# ---------------------------------------------------------------------------
ok=0
failed=0
ok_list=""
fail_list=""
for _i in "${!TARGETS[@]}"; do
    _t=${TARGETS[$_i]}
    _rc=$(cat "$TMP/$_i.rc" 2>/dev/null)
    case "$_rc" in ''|*[!0-9]*) _rc=255 ;; esac
    _ms=$(cat "$TMP/$_i.ms" 2>/dev/null)
    case "$_ms" in ''|*[!0-9]*) _ms=0 ;; esac
    if [ "$_rc" -eq 0 ]; then
        ok=$((ok + 1))
        ok_list="${ok_list}  OK    rc=0    $_t (${_ms}ms)\n"
    else
        failed=$((failed + 1))
        fail_list="${fail_list}  FAIL  rc=$_rc  $_t (${_ms}ms)\n"
    fi
    if [ "$QUIET" -eq 1 ] && [ "$_rc" -eq 0 ]; then
        continue
    fi
    printf '=== [%d/%d] %s  rc=%s  %sms ===\n' "$((_i + 1))" "${#TARGETS[@]}" "$_t" "$_rc" "$_ms"
    [ -s "$TMP/$_i.out" ] && sed 's/^/  /' "$TMP/$_i.out"
    if [ -s "$TMP/$_i.err" ]; then
        printf -- '--- stderr ---\n'
        sed 's/^/  ! /' "$TMP/$_i.err"
    fi
done

total_ms=$(( $(now_ms) - START_TS ))
printf '\n%s: %d target(s), %d ok, %d failed, %sms, jobs=%s, timeout=%ss\n' \
    "$SELF" "${#TARGETS[@]}" "$ok" "$failed" "$total_ms" \
    "$([ "$JOBS" -gt 0 ] && echo "$JOBS" || echo unlimited)" "$TIMEOUT"
[ -n "$ok_list" ] && printf '%b' "$ok_list"
[ -n "$fail_list" ] && printf '%b' "$fail_list"
[ "$failed" -eq 0 ] && exit 0
exit 1
