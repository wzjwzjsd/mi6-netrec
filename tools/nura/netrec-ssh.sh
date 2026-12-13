#!/bin/sh
# netrec-ssh.sh — per-boot SSH login key + dropbear startup (R19).
#
# The Nura netrec recovery image ships one static root account.  Historically
# /etc/shadow got a fixed hash at image build time (openssl passwd -6 -salt
# nura13 changeme), i.e. every image ever built had the same root password.
# R19 replaces this at boot: every startup generates a fresh 6-digit code,
# writes a sha512-crypt hash of it to /etc/shadow (the initramfs is a writable
# ramfs) and publishes the code so the operator can log in with it:
#
#   * /cache/nura-ssh-code.txt            0644, survives a fallback to Android
#   * SSH_CODE=<code> in /run/netrec.status (netrec-ctl status / GUI)
#   * "sshd: 6-digit login code: <code>" in the netrec log (/cache/...),
#     which is also printed on the boot console and shown by the GUI log card
#
# The existing ed25519 authorized_keys keep working (dropbear supports public
# key and password authentication at the same time); the 6-digit code is the
# fallback when the host key file is not available.
#
# Details:
#   * the code is exactly 6 decimal digits, generated from /dev/urandom;
#     leading zeros are preserved (chars are taken from the stream, the value
#     is never parsed as an integer);
#   * the hash is produced with the image's own busybox `cryptpw -m sha512`
#     (verified present: /bin/cryptpw -> busybox.static), with mkpasswd and
#     openssl fallbacks; a '*' hash disables password auth but is logged;
#   * the password is piped on stdin (not on the command line) so it does not
#     show up in `ps`;
#   * /etc/shadow is rewritten only for the root line (all other fields and
#     entries are preserved), mode 0600;
#   * the code is generated once per boot: the /run/netrec.ssh.done marker
#     (+ the /cache code file) make repeated calls (supervision loop restart,
#     `netrec-net.sh sshd`, `netrec-ctl ssh-start`) reuse the same code, so a
#     code printed at boot stays valid until the next reboot;
#   * dropbear is started with the stock flags only (-R -E -p 22 -p 2222).
#     No -s/-g/-w/-B: password logins stay enabled for root (dropbear default)
#     and there is no session/concurrency limit (fork-per-connection).
#
# Library use (preferred on device): netrec-net.sh sources this file and calls
#   netrec_ssh_start        # setup code/shadow + launch + wait for listeners
# and /init calls
#   netrec_ssh_setup        # early: generate code, set shadow, publish
#   netrec_ssh_publish      # late: re-publish SSH_CODE after status truncation
#
# Standalone use:
#   /etc/netrec/netrec-ssh.sh setup     # code + shadow + status (no dropbear)
#   /etc/netrec/netrec-ssh.sh start     # setup + start dropbear + wait
#   /etc/netrec/netrec-ssh.sh code      # print this boot's code
#   /etc/netrec/netrec-ssh.sh publish   # re-write status/code file only
#   /etc/netrec/netrec-ssh.sh status    # key=value diagnostics
#   /etc/netrec/netrec-ssh.sh hash CODE [SALT]   # print a sha512-crypt hash
#
# Host test hooks (tools/nura/tests/test-ssh.sh; do not set on device):
#   NETREC_ROOT=<dir>    prefix for system paths (/etc/shadow, /etc/passwd,
#                        /etc/dropbear, /root/.ssh)
#   NETREC_RUN / CACHE_DIR / STATUS / NETREC_LOG
#                        runtime dir / cache dir / status file / log file
#   NETREC_SSH_DROPBEAR=<path>   dropbear binary (fake in tests)
#   NETREC_SSH_WAIT=<sec>        listener wait budget (default 10)
#   NETREC_SSH_URANDOM=<path>    randomness source (default /dev/urandom; a
#                        fixture file makes the 6-digit/leading-zero tests
#                        deterministic)
#   NETREC_SSH_CODE_FILE / NETREC_SSH_MARK / NETREC_SSH_PIDFILE
#                        file overrides
#
# POSIX sh / busybox ash only.  All paths below are absolute on device.

NETREC_SSH_VERSION="r19-1"

# ---------------------------------------------------------------------------
# execution mode: executed (CLI) vs sourced as a library
# ---------------------------------------------------------------------------
_nec_ssh_sourced=1
case "${0##*/}" in
    netrec-ssh.sh) _nec_ssh_sourced=0 ;;
esac

# standalone CLI: load the recovery common library for config/log/status_set
if [ "$_nec_ssh_sourced" = 0 ] && [ -r "${NETREC_ETC:-/etc/netrec}/netrec-common.sh" ]; then
    # shellcheck disable=SC1091
    . "${NETREC_ETC:-/etc/netrec}/netrec-common.sh"
fi

# ---------------------------------------------------------------------------
# configuration (all overridable, see header)
# ---------------------------------------------------------------------------
_nec_ssh_root=${NETREC_ROOT:-}
_nec_ssh_run=${NETREC_RUN:-/run}
_nec_ssh_cache=${CACHE_DIR:-/cache}
_nec_ssh_log=${NETREC_LOG:-${LOG:-/tmp/nura-netrec.log}}
_nec_ssh_status=${STATUS:-$_nec_ssh_run/netrec.status}
_nec_ssh_code_file=${NETREC_SSH_CODE_FILE:-$_nec_ssh_cache/nura-ssh-code.txt}
_nec_ssh_mark=${NETREC_SSH_MARK:-$_nec_ssh_run/netrec.ssh.done}
_nec_ssh_ports=${NETREC_SSH_PORTS:-"22 2222"}
_nec_ssh_dropbear=${NETREC_SSH_DROPBEAR:-dropbear}
_nec_ssh_pidfile=${NETREC_SSH_PIDFILE:-$_nec_ssh_run/dropbear.pid}
_nec_ssh_wait=${NETREC_SSH_WAIT:-10}
_nec_ssh_urandom=${NETREC_SSH_URANDOM:-/dev/urandom}
_nec_ssh_code_len=6
_nec_ssh_hash_impl=""

# root-prefixed system path (NETREC_ROOT is empty on device)
_nec_ssh_rp() {
    printf '%s%s' "$_nec_ssh_root" "$1"
}

# ---------------------------------------------------------------------------
# logging / status helpers (use the recovery common helpers when available)
# ---------------------------------------------------------------------------
_nec_ssh_log() {
    if command -v log >/dev/null 2>&1; then
        log "$@"
        return 0
    fi
    _nl_dir=${_nec_ssh_log%/*}
    [ -n "$_nl_dir" ] && [ ! -d "$_nl_dir" ] && mkdir -p "$_nl_dir" 2>/dev/null
    printf '[%s] %s\n' "$(date '+%H:%M:%S' 2>/dev/null)" "$*" >>"$_nec_ssh_log" 2>/dev/null
    return 0
}

# status_set KEY VALUE with the same append/overwrite semantics as
# netrec-common.sh (status file is small; keep one line per key)
_nec_ssh_status_set() {
    if command -v status_set >/dev/null 2>&1; then
        status_set "$@"
        return 0
    fi
    _ns_key=$1
    shift
    _ns_dir=${_nec_ssh_status%/*}
    [ -n "$_ns_dir" ] && [ ! -d "$_ns_dir" ] && mkdir -p "$_ns_dir" 2>/dev/null
    if [ -f "$_nec_ssh_status" ] &&
       grep -q "^${_ns_key}=" "$_nec_ssh_status" 2>/dev/null; then
        sed -i "s|^${_ns_key}=.*|${_ns_key}=$*|" "$_nec_ssh_status" 2>/dev/null
    else
        printf '%s=%s\n' "$_ns_key" "$*" >>"$_nec_ssh_status" 2>/dev/null
    fi
    return 0
}

# ---------------------------------------------------------------------------
# code generation: exactly 6 decimal digits, leading zeros preserved
# ---------------------------------------------------------------------------
_nec_ssh_gen_code() {
    # Taking characters from the stream (instead of an integer modulo) keeps
    # leading zeros: "012345" is a valid code.  head -c 6 closes the pipe, so
    # the tr SIGPIPE is expected and harmless.
    _ng_code=$(LC_ALL=C tr -dc '0-9' <"$_nec_ssh_urandom" 2>/dev/null | head -c 6)
    case "$_ng_code" in
        [0-9][0-9][0-9][0-9][0-9][0-9])
            printf '%s' "$_ng_code"
            return 0
            ;;
    esac
    # fallback (no tr/head): unsigned int from urandom, zero-padded to 6
    _ng_u=$(od -An -N4 -tu4 "$_nec_ssh_urandom" 2>/dev/null | tr -d ' \n')
    case "$_ng_u" in
        ''|*[!0-9]*) _ng_u=$(( $(date '+%s' 2>/dev/null || echo 0) + $$ )) ;;
    esac
    printf '%06d' $(( _ng_u % 1000000 ))
    return 0
}

# random 12-char salt for sha512-crypt (max 16 for $6$)
_nec_ssh_gen_salt() {
    _ngs_salt=$(LC_ALL=C tr -dc 'A-Za-z0-9' <"$_nec_ssh_urandom" 2>/dev/null | head -c 12)
    case "$_ngs_salt" in
        ????????????) printf '%s' "$_ngs_salt" ;;
        *) printf 'r19%s' "$$" ;;
    esac
    return 0
}

# sha512-crypt hash of $1 with salt $2.
# Result: _nec_ssh_hash_out (hash or '*'), _nec_ssh_hash_impl (generator name).
# Return: 0 when a real $6$ hash was produced, 1 when no generator exists.
_nec_ssh_make_hash() {
    _nh_code=$1
    _nh_salt=${2:-$(_nec_ssh_gen_salt)}
    _nec_ssh_hash_out="*"
    _nec_ssh_hash_impl=""
    # 1) busybox cryptpw (present in the image: /bin/cryptpw -> busybox.static)
    if command -v cryptpw >/dev/null 2>&1; then
        _nh_hash=$(printf '%s\n' "$_nh_code" | cryptpw -m sha512 -S "$_nh_salt" 2>/dev/null)
        case "$_nh_hash" in
            \$6\$*)
                _nec_ssh_hash_impl="busybox-cryptpw"
                _nec_ssh_hash_out=$_nh_hash
                return 0
                ;;
        esac
    fi
    # 2) busybox mkpasswd
    if command -v mkpasswd >/dev/null 2>&1; then
        _nh_hash=$(printf '%s\n' "$_nh_code" | mkpasswd -m sha512 -S "$_nh_salt" 2>/dev/null)
        case "$_nh_hash" in
            \$6\$*)
                _nec_ssh_hash_impl="busybox-mkpasswd"
                _nec_ssh_hash_out=$_nh_hash
                return 0
                ;;
        esac
    fi
    # 3) openssl (host fallback; not in the image)
    if command -v openssl >/dev/null 2>&1; then
        _nh_hash=$(printf '%s\n' "$_nh_code" | openssl passwd -6 -salt "$_nh_salt" -stdin 2>/dev/null)
        case "$_nh_hash" in
            \$6\$*)
                _nec_ssh_hash_impl="openssl"
                _nec_ssh_hash_out=$_nh_hash
                return 0
                ;;
        esac
    fi
    _nec_ssh_hash_impl="none"
    return 1
}

# ---------------------------------------------------------------------------
# /etc/passwd + /etc/shadow
# ---------------------------------------------------------------------------
_nec_ssh_ensure_passwd() {
    _np_passwd=$(_nec_ssh_rp /etc/passwd)
    _np_dir=${_np_passwd%/*}
    [ -n "$_np_dir" ] && [ ! -d "$_np_dir" ] && mkdir -p "$_np_dir" 2>/dev/null
    if [ ! -s "$_np_passwd" ]; then
        printf 'root:x:0:0:root:/root:/bin/sh\n' >"$_np_passwd" 2>/dev/null
        return 0
    fi
    grep -q '^root:' "$_np_passwd" 2>/dev/null && return 0
    printf 'root:x:0:0:root:/root:/bin/sh\n' >>"$_np_passwd" 2>/dev/null
    return 0
}

# hash field of the root line in /etc/shadow (empty when missing)
_nec_ssh_shadow_root_hash() {
    _nsh_shadow=$(_nec_ssh_rp /etc/shadow)
    [ -r "$_nsh_shadow" ] || return 0
    sed -n 's/^root:\([^:]*\):.*/\1/p' "$_nsh_shadow" 2>/dev/null | head -n 1
    return 0
}

_nec_ssh_shadow_valid() {
    case "$(_nec_ssh_shadow_root_hash)" in
        \$6\$*|\$5\$*) return 0 ;;
    esac
    return 1
}

# rewrite only the root password field, keep all other fields/entries
_nec_ssh_set_shadow() {
    _nss_hash=$1
    _nss_shadow=$(_nec_ssh_rp /etc/shadow)
    _nss_dir=${_nss_shadow%/*}
    [ -n "$_nss_dir" ] && [ ! -d "$_nss_dir" ] && mkdir -p "$_nss_dir" 2>/dev/null
    _nss_tmp="${_nss_shadow}.r19.$$"
    if [ -r "$_nss_shadow" ]; then
        sed "s|^root:[^:]*:|root:${_nss_hash}:|" "$_nss_shadow" >"$_nss_tmp" 2>/dev/null || return 1
        grep -q '^root:' "$_nss_tmp" 2>/dev/null ||
            printf 'root:%s:0:0:99999:7:::\n' "$_nss_hash" >>"$_nss_tmp" 2>/dev/null
    else
        printf 'root:%s:0:0:99999:7:::\n' "$_nss_hash" >"$_nss_tmp" 2>/dev/null
    fi
    chmod 0600 "$_nss_tmp" 2>/dev/null
    mv -f "$_nss_tmp" "$_nss_shadow" 2>/dev/null || {
        cp -f "$_nss_tmp" "$_nss_shadow" 2>/dev/null && rm -f "$_nss_tmp" 2>/dev/null
    }
    chmod 0600 "$_nss_shadow" 2>/dev/null
    return 0
}

# ---------------------------------------------------------------------------
# code publication: /cache file + SSH_CODE status line + log line
# ---------------------------------------------------------------------------
_nec_ssh_write_code_file() {
    _nw_dir=${_nec_ssh_code_file%/*}
    [ -n "$_nw_dir" ] && [ ! -d "$_nw_dir" ] && mkdir -p "$_nw_dir" 2>/dev/null
    printf '%s\n' "$1" >"$_nec_ssh_code_file" 2>/dev/null || return 1
    chmod 0644 "$_nec_ssh_code_file" 2>/dev/null
    return 0
}

_nec_ssh_read_code_file() {
    [ -r "$_nec_ssh_code_file" ] || return 1
    _nr_code=$(tr -d ' \t\r\n' <"$_nec_ssh_code_file" 2>/dev/null)
    case "$_nr_code" in
        [0-9][0-9][0-9][0-9][0-9][0-9]) printf '%s' "$_nr_code"; return 0 ;;
    esac
    return 1
}

# this boot's code: /cache file first, then the /run marker
_nec_ssh_cached_code() {
    [ -f "$_nec_ssh_mark" ] || return 1
    if _nc_code=$(_nec_ssh_read_code_file); then
        printf '%s' "$_nc_code"
        return 0
    fi
    _nc_code=$(sed -n 's/^SSH_CODE=//p' "$_nec_ssh_mark" 2>/dev/null | head -n 1 | tr -d ' \r\n')
    case "$_nc_code" in
        [0-9][0-9][0-9][0-9][0-9][0-9]) printf '%s' "$_nc_code"; return 0 ;;
    esac
    return 1
}

_nec_ssh_write_mark() {
    _nm_dir=${_nec_ssh_mark%/*}
    [ -n "$_nm_dir" ] && [ ! -d "$_nm_dir" ] && mkdir -p "$_nm_dir" 2>/dev/null
    {
        printf 'SSH_CODE=%s\n' "$1"
        printf 'SSH_HASH_IMPL=%s\n' "$2"
    } >"$_nec_ssh_mark" 2>/dev/null
    return 0
}

# publish the cached code (file + status line); never generates a new one
# unless this boot has no code at all yet
netrec_ssh_publish() {
    _npub_code=""
    if _npub_code=$(_nec_ssh_cached_code); then
        _nec_ssh_write_code_file "$_npub_code"
        _nec_ssh_status_set SSH_CODE "$_npub_code"
        return 0
    fi
    netrec_ssh_setup
    return $?
}

# ---------------------------------------------------------------------------
# main entry: generate (once per boot) + apply + publish
# ---------------------------------------------------------------------------
netrec_ssh_setup() {
    _nset_dir=$(_nec_ssh_rp /etc)
    [ -n "$_nset_dir" ] && [ ! -d "$_nset_dir" ] && mkdir -p "$_nset_dir" 2>/dev/null
    mkdir -p "$_nec_ssh_run" 2>/dev/null
    _nec_ssh_ensure_passwd

    _nec_ssh_hash_impl=""
    if _nset_code=$(_nec_ssh_cached_code); then
        # same boot (or retry): keep the code, only repair a missing/broken hash
        if ! _nec_ssh_shadow_valid; then
            _nset_salt=$(_nec_ssh_gen_salt)
            if _nec_ssh_make_hash "$_nset_code" "$_nset_salt"; then
                if _nec_ssh_set_shadow "$_nec_ssh_hash_out"; then
                    _nec_ssh_log "sshd: root password hash repaired ($_nec_ssh_hash_impl sha512)"
                else
                    _nec_ssh_log "sshd: WARN cannot rewrite /etc/shadow (pw login may fail)"
                fi
            else
                _nec_ssh_log "sshd: WARN no sha512-crypt generator, password login disabled"
                _nec_ssh_set_shadow '*' >/dev/null 2>&1
            fi
        else
            _nec_ssh_hash_impl="reused"
        fi
    else
        # first setup in this boot: fresh 6-digit code + fresh sha512 hash
        _nset_code=$(_nec_ssh_gen_code)
        _nset_salt=$(_nec_ssh_gen_salt)
        if _nec_ssh_make_hash "$_nset_code" "$_nset_salt"; then
            if _nec_ssh_set_shadow "$_nec_ssh_hash_out"; then
                _nec_ssh_log "sshd: root password hash set ($_nec_ssh_hash_impl sha512, random salt)"
            else
                _nec_ssh_log "sshd: WARN cannot rewrite /etc/shadow (pw login may fail)"
            fi
        else
            _nec_ssh_log "sshd: WARN no sha512-crypt generator, password login disabled"
            _nec_ssh_set_shadow '*' >/dev/null 2>&1
        fi
        _nec_ssh_write_mark "$_nset_code" "${_nec_ssh_hash_impl:-none}"
        _nec_ssh_write_code_file "$_nset_code"
        _nec_ssh_status_set SSH_CODE "$_nset_code"
        _nec_ssh_log "sshd: 6-digit login code: $_nset_code"
        return 0
    fi

    _nec_ssh_write_mark "$_nset_code" "${_nec_ssh_hash_impl:-reused}"
    _nec_ssh_write_code_file "$_nset_code"
    _nec_ssh_status_set SSH_CODE "$_nset_code"
    return 0
}

# ---------------------------------------------------------------------------
# dropbear start
# ---------------------------------------------------------------------------
_nec_ssh_prepare_dirs() {
    for _npd_dir in "$(_nec_ssh_rp /etc/dropbear)" "$(_nec_ssh_rp /root/.ssh)" "$_nec_ssh_run"; do
        [ -d "$_npd_dir" ] || mkdir -p "$_npd_dir" 2>/dev/null
        chmod 0700 "$_npd_dir" 2>/dev/null
    done
    _npd_keys=$(_nec_ssh_rp /root/.ssh/authorized_keys)
    [ -f "$_npd_keys" ] && chmod 0600 "$_npd_keys" 2>/dev/null
    return 0
}

# any of the dropbear ports is listening (busybox netstat)
netrec_ssh_listening() {
    command -v netstat >/dev/null 2>&1 || return 1
    _nls_out=$(netstat -lnt 2>/dev/null) || return 1
    for _nls_p in $_nec_ssh_ports; do
        if printf '%s\n' "$_nls_out" | grep -Eq ":${_nls_p}[[:space:]]"; then
            return 0
        fi
    done
    return 1
}

# wait up to $1 seconds for the command; returns 0 on success
_nec_ssh_wait_for() {
    _nwf_limit=$1
    shift
    _nwf_i=0
    while [ "$_nwf_i" -lt "$_nwf_limit" ]; do
        if "$@" >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
        _nwf_i=$((_nwf_i + 1))
    done
    return 1
}

netrec_ssh_start() {
    if command -v stage >/dev/null 2>&1; then
        stage 7 "dropbear sshd"
    else
        _nec_ssh_log "sshd: starting dropbear"
    fi
    # 1) per-boot login code + shadow hash (idempotent within the boot)
    if ! netrec_ssh_setup; then
        _nec_ssh_log "sshd: WARN per-boot password setup failed (pubkey login still works)"
    fi
    _nec_ssh_prepare_dirs

    # 2) dropbear with the stock flags.  Deliberately no -s/-g/-w (-s disables
    #    password logins, -g disables them for root, -w blocks root entirely)
    #    and no -T/MaxAuthTries clamping; fork-per-connection concurrency is
    #    the dropbear default.
    set -- -R -E
    for _nst_p in $_nec_ssh_ports; do
        set -- "$@" -p "$_nst_p"
    done
    set -- "$@" -P "$_nec_ssh_pidfile"
    "$_nec_ssh_dropbear" "$@" >>"$_nec_ssh_log" 2>&1
    _nst_rc=$?
    if [ "$_nst_rc" -ne 0 ]; then
        _nec_ssh_log "sshd: dropbear launch returned rc=$_nst_rc (see log)"
    fi
    sleep 1
    if _nec_ssh_wait_for "$_nec_ssh_wait" netrec_ssh_listening; then
        _nec_ssh_log "sshd: dropbear listening on $_nec_ssh_ports (root 6-digit code + authorized_keys)"
        return 0
    fi
    _nec_ssh_log "sshd: dropbear did not listen (rc=$_nst_rc, see log)"
    return 1
}

# ---------------------------------------------------------------------------
# diagnostics
# ---------------------------------------------------------------------------
netrec_ssh_status() {
    _nstt_code=""
    _nstt_code=$(_nec_ssh_cached_code) || _nstt_code=""
    if _nec_ssh_shadow_valid; then
        _nstt_shadow="ok"
    elif [ -r "$(_nec_ssh_rp /etc/shadow)" ]; then
        _nstt_shadow="invalid"
    else
        _nstt_shadow="missing"
    fi
    if netrec_ssh_listening; then _nstt_listen="yes"; else _nstt_listen="no"; fi
    printf 'SSH_CODE=%s\n' "$_nstt_code"
    printf 'SSH_CODE_FILE=%s\n' "$_nec_ssh_code_file"
    printf 'SSH_CODE_MARK=%s\n' "$_nec_ssh_mark"
    printf 'SSH_SHADOW=%s\n' "$_nstt_shadow"
    printf 'SSH_PORTS=%s\n' "$_nec_ssh_ports"
    printf 'SSH_LISTENING=%s\n' "$_nstt_listen"
    printf 'SSH_DROPBEAR=%s\n' "$_nec_ssh_dropbear"
    return 0
}

# ---------------------------------------------------------------------------
# standalone CLI (never runs when sourced by netrec-net.sh / init)
# ---------------------------------------------------------------------------
_nec_ssh_usage() {
    cat >&2 <<'EOF'
usage: netrec-ssh.sh {setup|start|code|publish|status|hash CODE [SALT]}

  setup     generate this boot's 6-digit code, set /etc/shadow, publish
  start     setup + start dropbear + wait for the listener
  code      print this boot's cached 6-digit code (empty if none)
  publish   re-write /cache/nura-ssh-code.txt + SSH_CODE= status line only
  status    key=value diagnostics
  hash      print a sha512-crypt hash for CODE (host debugging)
EOF
    return 2
}

if [ "$_nec_ssh_sourced" = 0 ]; then
    case "${1:-}" in
        setup)
            netrec_ssh_setup
            exit $?
            ;;
        start)
            shift
            netrec_ssh_start
            exit $?
            ;;
        code)
            _nec_ssh_cached_code || true
            printf '\n'
            exit 0
            ;;
        publish)
            netrec_ssh_publish
            exit $?
            ;;
        status)
            netrec_ssh_status
            exit 0
            ;;
        hash)
            shift
            _nec_ssh_make_hash "${1:-}" "${2:-$(_nec_ssh_gen_salt)}"
            _nec_ssh_hash_rc=$?
            printf '%s\n' "$_nec_ssh_hash_out"
            printf 'impl=%s\n' "${_nec_ssh_hash_impl:-none}" >&2
            [ "$_nec_ssh_hash_rc" -eq 0 ] || exit 1
            exit 0
            ;;
        help|-h|--help)
            _nec_ssh_usage
            exit 0
            ;;
        *)
            _nec_ssh_usage
            exit 2
            ;;
    esac
fi
