#!/bin/sh
# test-ssh.sh — host-side unit tests for tools/nura/netrec-ssh.sh (R19 per-boot
# SSH login code) and its integration points (/etc/shadow rewrite, /cache code
# file, SSH_CODE status line, dropbear start flags, netrec-ctl status line).
#
# Everything runs on the host, without touching the real /etc:
#   * NETREC_ROOT prefixes the system paths (/etc/shadow, /etc/passwd,
#     /etc/dropbear, /root/.ssh);
#   * a fake dropbear + fake netstat are put first in PATH (they record argv /
#     simulate listeners), so no daemon is really started;
#   * the sha512 hash is produced by the real image busybox `cryptpw` under
#     qemu-aarch64-static when available ($HOME/mi6-src/...), and by
#     the host openssl fallback otherwise; both must match `openssl passwd -6`.
#
#   tools/nura/tests/test-ssh.sh              # full run
#   NETREC_SSH_TEST_BUSYBOX=/path/busybox.static tools/nura/tests/test-ssh.sh
#
# Exit 0 = no test failed (PASS + SKIP + FAIL = total case count).  Cases whose
# optional dependency is missing (e.g. the image busybox `cryptpw` under qemu)
# report SKIP and are NOT counted as PASS; only FAIL makes the run exit 1.
# No root, no network, no device, no /tmp writes beyond a self-removed mktemp dir.
set -u

TESTS_DIR=$(cd "$(dirname "$0")" && pwd)
NURA_DIR=$(cd "$TESTS_DIR/.." && pwd)
LIB="$NURA_DIR/netrec-ssh.sh"
NETREC_NET="$NURA_DIR/netrec-net.sh"
INIT="$NURA_DIR/init"
CTL="$NURA_DIR/gui-netrec-ctl.sh"

TMPBASE=$(mktemp -d "${TMPDIR:-/tmp}/netrec-ssh-test.XXXXXX") || {
    echo "cannot create a temp dir under ${TMPDIR:-/tmp}" >&2
    exit 2
}
trap 'rm -rf "$TMPBASE"' EXIT INT TERM HUP

PASS=0
SKIP=0
FAIL=0
FAILED=""
SKIPPED=""

ok() { PASS=$((PASS + 1)); printf 'PASS  %s\n' "$1"; }
sk() {
    SKIP=$((SKIP + 1))
    SKIPPED="${SKIPPED}${1}, "
    if [ -n "${2:-}" ]; then
        printf 'SKIP  %s  (%s)\n' "$1" "$2"
    else
        printf 'SKIP  %s\n' "$1"
    fi
}
bad() {
    FAIL=$((FAIL + 1))
    FAILED="${FAILED}${1}, "
    printf 'FAIL  %s\n' "$1"
}
t() {
    _tn=$1
    _tf=$2
    CASE="$TMPBASE/$(printf '%s' "$_tn" | tr -c 'A-Za-z0-9' '_')"
    export CASE
    rm -rf "$CASE"
    mkdir -p "$CASE"
    ( "$_tf" ) >"$TMPBASE/.out" 2>"$TMPBASE/.err"
    _trc=$?
    if [ "$_trc" -eq 0 ]; then
        ok "$_tn"
    elif [ "$_trc" -eq 77 ]; then
        # test case signalled "dependency missing": SKIP, never PASS
        _treason=$(sed -n 's/^SKIP //p' "$TMPBASE/.out" "$TMPBASE/.err" 2>/dev/null | head -n 1)
        sk "$_tn" "$_treason"
    else
        bad "$_tn"
        sed 's/^/      /' "$TMPBASE/.out" "$TMPBASE/.err" 2>/dev/null | head -n 40
    fi
}

assert_eq() {
    [ "$2" = "$3" ] && return 0
    printf 'ASSERT-EQ   [%s]: got [%s] want [%s]\n' "$1" "$2" "$3"
    return 1
}
assert_has() {
    case "$2" in *"$3"*) return 0 ;; esac
    printf 'ASSERT-HAS  [%s]: needle [%s] not found in:\n%s\n' "$1" "$3" "$2"
    return 1
}
assert_not() {
    case "$2" in *"$3"*) ;; *) return 0 ;; esac
    printf 'ASSERT-NOT  [%s]: unexpected [%s] in:\n%s\n' "$1" "$3" "$2"
    return 1
}
assert_file() { [ -e "$1" ] && return 0; printf 'ASSERT-FILE missing: %s\n' "$1"; return 1; }
assert_file_has() {
    [ -r "$2" ] || { printf 'ASSERT-FILE missing: %s\n' "$2"; return 1; }
    grep -qF -- "$3" "$2" 2>/dev/null && return 0
    printf 'ASSERT-FILE [%s]: [%s] not in %s\n' "$1" "$3" "$2"
    return 1
}
assert_mode() {
    _am=$(stat -c %a "$2" 2>/dev/null)
    [ "$_am" = "$3" ] && return 0
    printf 'ASSERT-MODE [%s]: %s is %s want %s\n' "$1" "$2" "$_am" "$3"
    return 1
}
assert_code6() {
    case "$2" in
        [0-9][0-9][0-9][0-9][0-9][0-9]) return 0 ;;
    esac
    printf 'ASSERT-CODE [%s]: not 6 digits: [%s]\n' "$1" "$2"
    return 1
}

BASEPATH=$PATH
QEMU=$(command -v qemu-aarch64-static || true)
HAVE_OPENSSL=0
command -v openssl >/dev/null 2>&1 && HAVE_OPENSSL=1
BB_PATH=""
for _cand in "${NETREC_SSH_TEST_BUSYBOX:-}" \
             "$NURA_DIR/../../../mi6-src/r13/build/root/bin/busybox.static" \
             "$HOME/mi6-src/r13/build/root/bin/busybox.static"; do
    [ -n "$_cand" ] && [ -x "$_cand" ] && { BB_PATH=$_cand; break; }
done
HAVE_BB=0
[ -n "$QEMU" ] && [ -n "$BB_PATH" ] && HAVE_BB=1
echo "== netrec-ssh host tests =="
echo "   busybox cryptpw: $([ "$HAVE_BB" = 1 ] && echo "yes ($BB_PATH via $QEMU)" || echo "no (openssl fallback only)")"
echo "   openssl        : $([ "$HAVE_OPENSSL" = 1 ] && echo yes || echo no)"
echo

# ---------------------------------------------------------------------------
# test environment: fake PATH, temp roots, fake /etc/shadow
# ---------------------------------------------------------------------------
setup_env() {
    mkdir -p "$CASE/bin" "$CASE/run" "$CASE/cache" "$CASE/fake" \
        "$CASE/root/etc" "$CASE/root/root/.ssh" "$CASE/root/etc/dropbear"
    export NETREC_ROOT="$CASE/root"
    export NETREC_RUN="$CASE/run"
    export CACHE_DIR="$CASE/cache"
    export STATUS="$CASE/run/netrec.status"
    export NETREC_LOG="$CASE/cache/nura-netrec.log"
    export NETREC_SSH_CODE_FILE="$CASE/cache/nura-ssh-code.txt"
    export NETREC_SSH_MARK="$CASE/run/netrec.ssh.done"
    export NETREC_SSH_DROPBEAR="$CASE/bin/dropbear"
    export NETREC_SSH_WAIT=1
    export FAKE_DROPBEAR_ARGS="$CASE/fake/dropbear.args"
    export FAKE_DROPBEAR_RC=0
    export FAKE_LISTEN=1
    export PATH="$CASE/bin:$BASEPATH"

    cat >"$CASE/bin/dropbear" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >"$FAKE_DROPBEAR_ARGS"
echo "fake dropbear: $*"
exit "${FAKE_DROPBEAR_RC:-0}"
EOF
    cat >"$CASE/bin/netstat" <<'EOF'
#!/bin/sh
if [ "${FAKE_LISTEN:-1}" = "1" ]; then
    printf 'tcp        0      0 0.0.0.0:22              0.0.0.0:*               LISTEN\n'
    printf 'tcp        0      0 :::2222                 :::*                    LISTEN\n'
fi
exit 0
EOF
    chmod +x "$CASE/bin/dropbear" "$CASE/bin/netstat"

    # image-like starting state: fixed R13 hash from the build script
    printf 'root:$6$nura13$PLACEHOLDER_FIXED_R13_HASH:0:0:99999:7:::\n' \
        >"$CASE/root/etc/shadow"
    chmod 600 "$CASE/root/etc/shadow"
    printf 'root:x:0:0:root:/root:/bin/sh\n' >"$CASE/root/etc/passwd"
    printf 'STAGE=3\nSTAGE_TEXT=network bring-up\n' >"$STATUS"

    # busybox cryptpw via qemu when available (tests the exact device path)
    if [ "$HAVE_BB" = 1 ]; then
        cat >"$CASE/bin/cryptpw" <<EOF
#!/bin/sh
exec "$QEMU" "$BB_PATH" cryptpw "\$@"
EOF
        chmod +x "$CASE/bin/cryptpw"
    fi
    export CASE
}

# run the library as a standalone CLI (executed, not sourced)
run_lib() { sh "$LIB" "$@"; }

run_setup() { run_lib setup >/dev/null 2>&1; return $?; }

code_of() { tr -d ' \r\n' <"$NETREC_SSH_CODE_FILE" 2>/dev/null; }

root_hash() {
    sed -n 's/^root:\([^:]*\):.*/\1/p' "$CASE/root/etc/shadow" 2>/dev/null | head -n 1
}

# verify a $6$ hash against a code using the host openssl implementation
hash_matches() { # $1 hash, $2 code
    _hm_salt=$(printf '%s' "$1" | cut -d'$' -f3)
    [ -n "$_hm_salt" ] || return 1
    _hm_want=$(printf '%s\n' "$2" | openssl passwd -6 -salt "$_hm_salt" -stdin 2>/dev/null)
    [ "$_hm_want" = "$1" ]
}

# ---------------------------------------------------------------------------
# 1. code generator: always exactly 6 digits (leading-zero safe), per boot new
# ---------------------------------------------------------------------------
case_code_format() {
    setup_env
    _i=0
    while [ "$_i" -lt 10 ]; do
        rm -rf "$CASE/run" "$CASE/cache"
        mkdir -p "$CASE/run" "$CASE/cache"
        run_setup || return 1
        assert_code6 "code #$_i" "$(code_of)" || return 1
        _i=$((_i + 1))
    done
    return 0
}

# deterministic: a stream that starts with 00 must yield the literal code
# "001357" (an integer-modulo implementation would drop the leading zeros)
case_code_leading_zero() {
    setup_env
    printf '001357924680' >"$CASE/fake.urandom"
    export NETREC_SSH_URANDOM="$CASE/fake.urandom"
    run_setup || return 1
    assert_eq "leading-zero code" "$(code_of)" "001357" || return 1
    assert_file_has "leading-zero in log" "$NETREC_LOG" "sshd: 6-digit login code: 001357" || return 1
    assert_file_has "leading-zero in status" "$STATUS" "SSH_CODE=001357" || return 1
    return 0
}

# ---------------------------------------------------------------------------
# 2/3. sha512 hash: image busybox cryptpw (and openssl fallback) must verify
# ---------------------------------------------------------------------------
case_busybox_hash() {
    [ "$HAVE_BB" = 1 ] || { echo "SKIP busybox cryptpw not available"; return 77; }
    [ "$HAVE_OPENSSL" = 1 ] || { echo "SKIP openssl not available"; return 77; }
    setup_env
    run_setup || return 1
    _code=$(code_of)
    _hash=$(root_hash)
    assert_has "shadow uses sha512-crypt" "$_hash" '$6$' || return 1
    hash_matches "$_hash" "$_code" || { printf 'hash does not verify for code %s\n' "$_code"; return 1; }
    assert_file_has "marker impl" "$NETREC_SSH_MARK" "SSH_HASH_IMPL=busybox-cryptpw" || return 1
    assert_file_has "log impl" "$NETREC_LOG" "root password hash set (busybox-cryptpw sha512" || return 1
    return 0
}

case_openssl_fallback() {
    [ "$HAVE_OPENSSL" = 1 ] || { echo "SKIP openssl not available"; return 77; }
    setup_env
    rm -f "$CASE/bin/cryptpw"   # force the openssl path
    run_setup || return 1
    _code=$(code_of)
    _hash=$(root_hash)
    assert_has "shadow uses sha512-crypt" "$_hash" '$6$' || return 1
    hash_matches "$_hash" "$_code" || return 1
    assert_file_has "marker impl" "$NETREC_SSH_MARK" "SSH_HASH_IMPL=openssl" || return 1
    return 0
}

case_no_hash_generator() {
    setup_env
    # minimal PATH: only tr/head exist (salt passed explicitly, so the hash
    # generator probes all fail -> '*')
    mkdir -p "$CASE/minbin"
    for _cmd in tr head; do
        _p=$(command -v "$_cmd" 2>/dev/null) && ln -sf "$_p" "$CASE/minbin/$_cmd"
    done
    _out=$(PATH="$CASE/minbin" "$(command -v sh)" "$LIB" hash 314159 abcdefgh 2>/dev/null)
    _rc=$?
    assert_eq "no-hasher rc" "$_rc" 1 || return 1
    assert_eq "no-hasher output" "$_out" "*" || return 1
    return 0
}

# ---------------------------------------------------------------------------
# 4. publication: /cache code file (0644), status line, log line
# ---------------------------------------------------------------------------
case_publish_files() {
    setup_env
    printf 'CACHE=/dev/sda16\nUPTIME=12s\n' >>"$STATUS"
    run_setup || return 1
    _code=$(code_of)
    assert_code6 "code file content" "$_code" || return 1
    assert_mode "code file mode" "$NETREC_SSH_CODE_FILE" 644 || return 1
    assert_file_has "status SSH_CODE" "$STATUS" "SSH_CODE=$_code" || return 1
    assert_file_has "status keeps old keys" "$STATUS" "CACHE=/dev/sda16" || return 1
    assert_eq "one SSH_CODE line" "$(grep -c '^SSH_CODE=' "$STATUS" 2>/dev/null)" 1 || return 1
    assert_file_has "log code line" "$NETREC_LOG" "sshd: 6-digit login code: $_code" || return 1
    assert_file_has "marker code" "$NETREC_SSH_MARK" "SSH_CODE=$_code" || return 1
    return 0
}

# ---------------------------------------------------------------------------
# 5. /etc/shadow rewrite: only root line, mode 0600, other entries preserved
# ---------------------------------------------------------------------------
case_shadow_rewrite() {
    setup_env
    printf 'nobody:!:19000:0:99999:7:::\n' >>"$CASE/root/etc/shadow"
    run_setup || return 1
    _code=$(code_of)
    _hash=$(root_hash)
    assert_has "root sha512" "$_hash" '$6$' || return 1
    hash_matches "$_hash" "$_code" || return 1
    assert_file_has "other shadow entry preserved" "$CASE/root/etc/shadow" "nobody:!:19000:0:99999:7:::" || return 1
    assert_mode "shadow mode" "$CASE/root/etc/shadow" 600 || return 1
    assert_file_has "passwd root preserved" "$CASE/root/etc/passwd" "root:x:0:0:root:/root:/bin/sh" || return 1
    return 0
}

case_missing_shadow_created() {
    setup_env
    rm -f "$CASE/root/etc/shadow"
    run_setup || return 1
    _hash=$(root_hash)
    assert_has "created shadow root sha512" "$_hash" '$6$' || return 1
    assert_mode "created shadow mode" "$CASE/root/etc/shadow" 600 || return 1
    return 0
}

# ---------------------------------------------------------------------------
# 6. idempotent within one boot; new code after a "reboot" (/run gone)
# ---------------------------------------------------------------------------
case_idempotent_same_boot() {
    setup_env
    run_setup || return 1
    _c1=$(code_of)
    _h1=$(root_hash)
    cp "$NETREC_SSH_CODE_FILE" "$CASE/first.code"
    cp "$CASE/root/etc/shadow" "$CASE/first.shadow"
    run_setup || return 1
    run_lib start >/dev/null 2>&1   # supervision retry path also calls setup
    _c2=$(code_of)
    _h2=$(root_hash)
    assert_eq "same boot code reused" "$_c2" "$_c1" || return 1
    assert_eq "same boot hash untouched" "$_h2" "$_h1" || return 1
    assert_eq "marker still one entry" "$(grep -c '^SSH_CODE=' "$NETREC_SSH_MARK" 2>/dev/null)" 1 || return 1
    assert_eq "code log line not duplicated" "$(grep -c 'sshd: 6-digit login code:' "$NETREC_LOG" 2>/dev/null)" 1 || return 1
    return 0
}

case_new_code_next_boot() {
    setup_env
    run_setup || return 1
    _c1=$(code_of)
    _h1=$(root_hash)
    cp "$CASE/root/etc/shadow" "$CASE/first.shadow"
    rm -rf "$CASE/run"   # /run is a tmpfs mounted fresh on every boot
    mkdir -p "$CASE/run"
    run_setup || return 1
    _c2=$(code_of)
    _h2=$(root_hash)
    assert_code6 "new boot code" "$_c2" || return 1
    assert_has "new boot hash" "$_h2" '$6$' || return 1
    hash_matches "$_h2" "$_c2" || return 1
    if [ "$_h2" = "$_h1" ]; then printf 'hash did not change across boots\n'; return 1; fi
    assert_file_has "status updated" "$STATUS" "SSH_CODE=$_c2" || return 1
    assert_eq "two boot code lines in log" "$(grep -c 'sshd: 6-digit login code:' "$NETREC_LOG" 2>/dev/null)" 2 || return 1
    return 0
}

case_publish_after_status_truncation() {
    setup_env
    run_setup || return 1
    _code=$(code_of)
    # every common.sh stage() truncates the status file
    printf 'STAGE=8\nSTAGE_TEXT=touch GUI\n' >"$STATUS"
    run_lib publish || return 1
    assert_file_has "SSH_CODE re-published" "$STATUS" "SSH_CODE=$_code" || return 1
    assert_file_has "stage line preserved" "$STATUS" "STAGE=8" || return 1
    assert_eq "no new code generated" "$(code_of)" "$_code" || return 1
    assert_eq "no extra code log line" "$(grep -c 'sshd: 6-digit login code:' "$NETREC_LOG" 2>/dev/null)" 1 || return 1
    return 0
}

# ---------------------------------------------------------------------------
# 7. dropbear start: flags (password + pubkey, no concurrency clamps)
# ---------------------------------------------------------------------------
case_dropbear_flags() {
    setup_env
    printf 'test-authorized-key-fixture\n' \
        >"$CASE/root/root/.ssh/authorized_keys"
    chmod 644 "$CASE/root/root/.ssh/authorized_keys"
    run_lib start >/dev/null 2>&1 || return 1
    [ -r "$FAKE_DROPBEAR_ARGS" ] || { printf 'fake dropbear not called\n'; return 1; }
    _args=" $(cat "$FAKE_DROPBEAR_ARGS") "
    assert_has "argv -R" "$_args" " -R " || return 1
    assert_has "argv -E" "$_args" " -E " || return 1
    assert_has "argv port 22" "$_args" " -p 22 " || return 1
    assert_has "argv port 2222" "$_args" " -p 2222 " || return 1
    assert_has "argv pidfile" "$_args" " -P $NETREC_RUN/dropbear.pid " || return 1
    assert_not "no -s (disable password auth)" "$_args" " -s " || return 1
    assert_not "no -g (disable root password auth)" "$_args" " -g " || return 1
    assert_not "no -w (disable root login)" "$_args" " -w " || return 1
    assert_not "no -B (blank passwords)" "$_args" " -B " || return 1
    assert_not "no -T (auth tries clamp)" "$_args" " -T " || return 1
    assert_file_has "listening log" "$NETREC_LOG" "sshd: dropbear listening on 22 2222 (root 6-digit code + authorized_keys)" || return 1
    # authorized_keys kept + perms fixed (pubkey fallback stays available)
    assert_file_has "authorized_keys preserved" "$CASE/root/root/.ssh/authorized_keys" "test-authorized-key-fixture" || return 1
    assert_mode "authorized_keys mode" "$CASE/root/root/.ssh/authorized_keys" 600 || return 1
    assert_mode "dropbear dir mode" "$CASE/root/etc/dropbear" 700 || return 1
    return 0
}

case_dropbear_not_listening() {
    setup_env
    export FAKE_LISTEN=0
    run_lib start >/dev/null 2>&1
    _rc=$?
    assert_eq "start rc when not listening" "$_rc" 1
    assert_file_has "failure logged" "$NETREC_LOG" "dropbear did not listen" || return 1
    return 0
}

# ---------------------------------------------------------------------------
# 8. netrec-ctl.sh status SSH_CODE line
# ---------------------------------------------------------------------------
case_ctl_status_line() {
    _r="$CASE/root2"
    mkdir -p "$_r/cache" "$CASE/ctlrun"
    printf '314159\n' >"$_r/cache/nura-ssh-code.txt"
    _out=$(NETREC_ROOT="$_r" NETREC_RUN="$CASE/ctlrun" \
           NETREC_CONF="$CASE/nonexistent.conf" sh "$CTL" status 2>/dev/null)
    assert_has "ctl status SSH_CODE" "$_out" "SSH_CODE=314159" || return 1
    # fallback: no cache file but /run marker present
    rm -f "$_r/cache/nura-ssh-code.txt"
    printf 'SSH_CODE=654321\nSSH_HASH_IMPL=busybox-cryptpw\n' \
        >"$CASE/ctlrun/netrec.ssh.done"
    _out2=$(NETREC_ROOT="$_r" NETREC_RUN="$CASE/ctlrun" \
            NETREC_CONF="$CASE/nonexistent.conf" sh "$CTL" status 2>/dev/null)
    assert_has "ctl status SSH_CODE from marker" "$_out2" "SSH_CODE=654321" || return 1
    return 0
}

case_ctl_status_no_code() {
    mkdir -p "$CASE/root3/cache" "$CASE/ctlrun3"
    _out=$(NETREC_ROOT="$CASE/root3" NETREC_RUN="$CASE/ctlrun3" \
           NETREC_CONF="$CASE/nonexistent.conf" sh "$CTL" status 2>/dev/null)
    assert_has "ctl status empty SSH_CODE line" "$_out" "SSH_CODE=" || return 1
    assert_not "no stray digits" "$_out" "SSH_CODE=1" || return 1
    return 0
}

# ---------------------------------------------------------------------------
# 8b. library mode: sourcing the file must not run the CLI, but exposes the
#     functions used by /init and netrec-net.sh
# ---------------------------------------------------------------------------
case_library_mode() {
    setup_env
    _out=$(sh -c '
        . "$1" || exit 1
        type netrec_ssh_setup  >/dev/null 2>&1 || exit 2
        type netrec_ssh_publish >/dev/null 2>&1 || exit 3
        type netrec_ssh_start  >/dev/null 2>&1 || exit 4
        netrec_ssh_setup   || exit 5
        netrec_ssh_publish || exit 6
        netrec_ssh_status
    ' sh "$LIB" 2>/dev/null)
    _rc=$?
    assert_eq "library mode rc" "$_rc" 0 || return 1
    _code=$(code_of)
    assert_code6 "library code file" "$_code" || return 1
    assert_has "library status has code" "$_out" "SSH_CODE=$_code" || return 1
    assert_file_has "library wrote shadow hash" "$CASE/root/etc/shadow" '$6$' || return 1
    return 0
}

# ---------------------------------------------------------------------------
# 9. static integration checks (/init + netrec-net.sh wiring)
# ---------------------------------------------------------------------------
case_integration_wiring() {
    assert_file_has "init sources helper" "$INIT" "netrec-ssh.sh" || return 1
    assert_file_has "init calls setup" "$INIT" "netrec_ssh_setup" || return 1
    assert_file_has "init re-publishes" "$INIT" "netrec_ssh_publish" || return 1
    assert_file_has "netrec-net sources helper" "$NETREC_NET" "netrec-ssh.sh" || return 1
    assert_file_has "netrec-net delegates start" "$NETREC_NET" "netrec_ssh_start" || return 1
    _drop=$(grep -F 'dropbear -R -E' "$NETREC_NET" 2>/dev/null)
    assert_has "netrec-net fallback flags" "$_drop" "-R -E -p 22 -p 2222" || return 1
    assert_not "netrec-net fallback no -g" "$_drop" " -g " || return 1
    assert_not "netrec-net fallback no -s" "$_drop" " -s " || return 1
    return 0
}

# ---------------------------------------------------------------------------
# run
# ---------------------------------------------------------------------------
t "code generator: 6 digits x10" case_code_format
t "code generator: leading zeros preserved (00 fixture)" case_code_leading_zero
t "hash: image busybox cryptpw verifies (sha512)" case_busybox_hash
t "hash: openssl fallback verifies" case_openssl_fallback
t "hash: no generator -> '*' rc=1" case_no_hash_generator
t "publish: cache file 0644 + status + log + marker" case_publish_files
t "shadow: root rewritten, other entries preserved" case_shadow_rewrite
t "shadow: created when missing" case_missing_shadow_created
t "same boot: code/hash reused, log not duplicated" case_idempotent_same_boot
t "next boot: new code/hash published" case_new_code_next_boot
t "publish: restores SSH_CODE after stage() truncation" case_publish_after_status_truncation
t "dropbear: stock flags, password-friendly, no concurrency clamp" case_dropbear_flags
t "dropbear: start failure path" case_dropbear_not_listening
t "ctl status: SSH_CODE from cache + /run marker" case_ctl_status_line
t "ctl status: empty SSH_CODE when unknown" case_ctl_status_no_code
t "library mode: sourced functions work, CLI does not run" case_library_mode
t "integration: init/netrec-net wiring" case_integration_wiring

printf '\n== %d passed, %d skipped, %d failed (total %d) ==\n' \
    "$PASS" "$SKIP" "$FAIL" "$((PASS + SKIP + FAIL))"
if [ "$SKIP" -ne 0 ]; then
    printf 'SKIPPED: %s\n' "${SKIPPED%, }"
fi
if [ "$FAIL" -ne 0 ]; then
    printf 'FAILED: %s\n' "${FAILED%, }"
    exit 1
fi
exit 0
