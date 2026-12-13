#!/usr/bin/env bash
# =============================================================================
# rssh.sh — 快捷 ssh 到 Nura recovery（主机侧，R15c）
#
# 免去每次手写一堆 -o：
#   ./tools/remote/rssh.sh 'netrec-ctl status'
#   ./tools/remote/rssh.sh 'tail -n 50 /cache/nura-netrec.log'
#   ./tools/remote/rssh.sh          # 无参数 = 交互 shell
#
# 环境变量：REMOTE_HOST / REMOTE_PORT / REMOTE_USER / SSH_KEY / SSH_STRICT
# （与 tools/remote 其它脚本一致；会自动尝试 22 与 2222 端口）
# =============================================================================
set -uo pipefail
RC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=remote-common.sh
. "$RC_DIR/remote-common.sh"

# 轻量连接探测（不打印 PASS/WARN 噪音时可加 -q）
QUIET=0
if [ "${1:-}" = "-q" ]; then QUIET=1; shift; fi

rc_ssh_setup
for port in "$REMOTE_PORT" "$REMOTE_PORT_ALT"; do
    REMOTE_PORT="$port"
    if "$REMOTE_SSH_BIN" "${RC_SSH_OPTS[@]}" -p "$REMOTE_PORT" "$RC_SSH_TARGET" true 2>/dev/null; then
        break
    fi
done

if [ "$#" -eq 0 ]; then
    exec "$REMOTE_SSH_BIN" "${RC_SSH_OPTS[@]}" -t -p "$REMOTE_PORT" "$RC_SSH_TARGET"
fi
exec "$REMOTE_SSH_BIN" "${RC_SSH_OPTS[@]}" -p "$REMOTE_PORT" "$RC_SSH_TARGET" "$@"
