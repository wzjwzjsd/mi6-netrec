#!/bin/sh
# test-ctl-misc.sh — host tests for R22 P1-14 (reboot-to-recovery BCB).
#
# Runs the real scripts/netrec-ctl.sh in a sandbox with fake reboot/sync and
# exercises the misc-device resolution chain + BCB write/verify:
#
#   DEV_MISC (/run/netrec.devs) -> MISC_PART_DEV -> MISC_PART
#   -> by-name/by-partlabel links -> 4 MiB sysfs scan -> $NETREC_MISC_FALLBACK
#
# and the failure paths: no misc, wrong partition size, unverifiable readback
# (all of which must refuse to reboot instead of silently booting Android).
#
#   sh tests/test-ctl-misc.sh
set -u

TESTS_DIR=$(cd "$(dirname "$0")" && pwd)
GUI_DIR=$(cd "$TESTS_DIR/.." && pwd)
CTL="$GUI_DIR/scripts/netrec-ctl.sh"
[ -f "$CTL" ] || { echo "test-ctl-misc: missing $CTL" >&2; exit 2; }

WORK=$(mktemp -d) || exit 1
trap 'rm -rf "$WORK"' EXIT INT TERM
FAKEBIN="$WORK/bin"
mkdir -p "$FAKEBIN"

cat >"$FAKEBIN/reboot" <<'EOF'
#!/bin/sh
printf 'reboot %s\n' "$*" >>"$FAKE_REBOOT_LOG"
exit 0
EOF
cat >"$FAKEBIN/sync" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod +x "$FAKEBIN/reboot" "$FAKEBIN/sync"

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; [ -n "${2:-}" ] && printf '     %s\n' "$2"; return 0; }
contains() { case "$1" in *"$2"*) ok "$3" ;; *) bad "$3" "missing: $2" ;; esac; }
not_contains() { case "$1" in *"$2"*) bad "$3" "unexpected: $2" ;; *) ok "$3" ;; esac; }

C_ROOT=""; C_RUN=""; C_CONF=""
T_DEVS=""; T_SYSBLOCK=""; T_FALLBACK=""; T_FALLBACK_SET=0; T_REBOOT_LOG=""

mk_case() { # mk_case <name>
    _n=$1
    C_ROOT="$WORK/$_n/root"
    C_RUN="$WORK/$_n/run"
    C_CONF="$C_ROOT/etc/netrec/netrec.conf"
    rm -rf "$WORK/$_n"
    mkdir -p "$C_ROOT/etc/netrec" "$C_ROOT/dev" "$C_ROOT/run" "$C_RUN"
    cat >"$C_CONF" <<EOF
MODE=recovery
TARGET_PART=recovery
TARGET_PART_DEV=$C_ROOT/dev/sda15
FLASH_DRYRUN=1
EOF
}

# run the real ctl with the current sandbox
ctl() {
    (
        export NETREC_ROOT="$C_ROOT" NETREC_RUN="$C_RUN" NETREC_CONF="$C_CONF"
        export NETREC_DEVS_FILE="${T_DEVS:-$C_ROOT/no-devs}"
        export NETREC_SYS_BLOCK="${T_SYSBLOCK:-$C_ROOT/no-sys}"
        export FAKE_REBOOT_LOG="${T_REBOOT_LOG:-$C_RUN/reboot.log}"
        export PATH="$FAKEBIN:/usr/bin:/bin"
        [ "$T_FALLBACK_SET" = "1" ] && export NETREC_MISC_FALLBACK="$T_FALLBACK"
        exec sh "$CTL" "$@"
    )
}

misc_file() { # misc_file <path> : 4 MiB zero file (8192 * 512 B)
    head -c 4194304 /dev/zero >"$1"
}

bcb_of() { # bcb_of <path> -> first 32 bytes with NULs stripped
    dd if="$1" bs=1 count=32 2>/dev/null | tr -d '\000'
}

reboot_log() { # reboot_log -> current case's reboot log (may not exist)
    cat "${T_REBOOT_LOG:-$C_RUN/reboot.log}" 2>/dev/null
}

# ---------------------------------------------------------------------------
# 1) DEV_MISC from /run/netrec.devs wins over MISC_PART_DEV
# ---------------------------------------------------------------------------
mk_case devs
misc_file "$C_ROOT/dev/sdb9"
misc_file "$C_ROOT/dev/sda9"
printf 'MISC_PART_DEV=%s\n' "$C_ROOT/dev/sda9" >>"$C_CONF"
printf 'DEV_CACHE=%s\nDEV_MISC=%s\n' "$C_ROOT/dev/sda16" "$C_ROOT/dev/sdb9" \
    >"$C_ROOT/run.devs"
T_DEVS="$C_ROOT/run.devs"
out=$(ctl reboot recovery 2>&1); rc=$?
[ "$rc" -eq 0 ] && ok "DEV_MISC: reboot recovery rc=0" || bad "DEV_MISC: rc=$rc" "$out"
[ "$(bcb_of "$C_ROOT/dev/sdb9")" = "boot-recovery" ] \
    && ok "DEV_MISC: BCB written+verified on DEV_MISC device" \
    || bad "DEV_MISC: BCB missing on DEV_MISC device"
[ -z "$(bcb_of "$C_ROOT/dev/sda9")" ] \
    && ok "DEV_MISC: MISC_PART_DEV left untouched (priority respected)" \
    || bad "DEV_MISC: MISC_PART_DEV also written"
# 4 KiB BCB: command at offset 0, rest of the first 4 KiB zero
[ "$(dd if="$C_ROOT/dev/sdb9" bs=1 skip=13 count=1 2>/dev/null | tr -d '\000')" = "" ] \
    && ok "DEV_MISC: BCB zero-padded after the command" \
    || bad "DEV_MISC: garbage after boot-recovery"
[ "$(dd if="$C_ROOT/dev/sdb9" bs=1 skip=4095 count=1 2>/dev/null | tr -d '\000')" = "" ] \
    && ok "DEV_MISC: first 4 KiB written" || bad "DEV_MISC: short BCB write"
contains "$(reboot_log)" "reboot -f" "DEV_MISC: reboot -f executed after verified BCB"
contains "$(cat "$C_RUN/netrec-ctl.log" 2>/dev/null)" "verified" "DEV_MISC: log records BCB verification"
before=$(dd if="$C_ROOT/dev/sdb9" bs=1 count=13 2>/dev/null)
[ "$before" = "boot-recovery" ] && ok "DEV_MISC: readback matches boot-recovery" \
    || bad "DEV_MISC: readback mismatch ($before)"
T_DEVS=""

# ---------------------------------------------------------------------------
# 2) DEV_MISC pointing at a missing node falls through to MISC_PART_DEV
# ---------------------------------------------------------------------------
mk_case devs-invalid
misc_file "$C_ROOT/dev/sda9"
printf 'MISC_PART_DEV=%s\n' "$C_ROOT/dev/sda9" >>"$C_CONF"
printf 'DEV_MISC=%s\n' "$C_ROOT/dev/missing" >"$C_ROOT/run.devs"
T_DEVS="$C_ROOT/run.devs"
out=$(ctl reboot recovery 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ "$(bcb_of "$C_ROOT/dev/sda9")" = "boot-recovery" ] \
    && ok "fallback: invalid DEV_MISC -> MISC_PART_DEV used" \
    || bad "fallback: invalid DEV_MISC -> rc=$rc out=$out"
T_DEVS=""

# ---------------------------------------------------------------------------
# 3) MISC_PART_DEV (the key netrec.conf actually ships)
# ---------------------------------------------------------------------------
mk_case partdev
misc_file "$C_ROOT/dev/sda9"
printf 'MISC_PART_DEV=%s\n' "$C_ROOT/dev/sda9" >>"$C_CONF"
out=$(ctl reboot recovery 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ "$(bcb_of "$C_ROOT/dev/sda9")" = "boot-recovery" ] \
    && ok "MISC_PART_DEV: BCB written + rebooted" \
    || bad "MISC_PART_DEV: rc=$rc out=$out"

# ---------------------------------------------------------------------------
# 4) legacy MISC_PART key still works
# ---------------------------------------------------------------------------
mk_case legacy
misc_file "$C_ROOT/dev/sda9"
printf 'MISC_PART=%s\n' "$C_ROOT/dev/sda9" >>"$C_CONF"
out=$(ctl reboot recovery 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ "$(bcb_of "$C_ROOT/dev/sda9")" = "boot-recovery" ] \
    && ok "legacy MISC_PART: BCB written + rebooted" \
    || bad "legacy MISC_PART: rc=$rc out=$out"

# ---------------------------------------------------------------------------
# 5) by-name symlink (legacy recovery layout)
# ---------------------------------------------------------------------------
mk_case byname
misc_file "$C_ROOT/dev/sda9"
mkdir -p "$C_ROOT/dev/block/by-name"
ln -s ../../sda9 "$C_ROOT/dev/block/by-name/misc"
out=$(ctl reboot recovery 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ "$(bcb_of "$C_ROOT/dev/sda9")" = "boot-recovery" ] \
    && ok "by-name symlink: misc resolved and BCB written" \
    || bad "by-name symlink: rc=$rc out=$out"

# ---------------------------------------------------------------------------
# 6) sysfs size scan prefers the cache/target LUN and ignores other LUNs
# ---------------------------------------------------------------------------
mk_case scan
misc_file "$C_ROOT/dev/sda9"
misc_file "$C_ROOT/dev/sdb9"
mkdir -p "$WORK/scan-sys/sda9" "$WORK/scan-sys/sda15" "$WORK/scan-sys/sda16" \
         "$WORK/scan-sys/sdb9"
printf '8192\n'   >"$WORK/scan-sys/sda9/size"
printf '131072\n' >"$WORK/scan-sys/sda15/size"
printf '524288\n' >"$WORK/scan-sys/sda16/size"
printf '8192\n'   >"$WORK/scan-sys/sdb9/size"
head -c 67108864 /dev/zero >"$C_ROOT/dev/sda15" # target (recovery LUN)
T_SYSBLOCK="$WORK/scan-sys"
out=$(ctl reboot recovery 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ "$(bcb_of "$C_ROOT/dev/sda9")" = "boot-recovery" ] && \
    [ -z "$(bcb_of "$C_ROOT/dev/sdb9")" ] \
    && ok "sysfs scan: unique 4 MiB partition on the target LUN chosen (sda9)" \
    || bad "sysfs scan: rc=$rc out=$out"
T_SYSBLOCK=""

# ---------------------------------------------------------------------------
# 7) sysfs scan: single 4 MiB partition on another LUN is still picked
# ---------------------------------------------------------------------------
mk_case scan-other
misc_file "$C_ROOT/dev/sdb9"
mkdir -p "$WORK/scan2-sys/sda15" "$WORK/scan2-sys/sdb9"
printf '131072\n' >"$WORK/scan2-sys/sda15/size"
printf '8192\n'   >"$WORK/scan2-sys/sdb9/size"
head -c 67108864 /dev/zero >"$C_ROOT/dev/sda15"
T_SYSBLOCK="$WORK/scan2-sys"
out=$(ctl reboot recovery 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ "$(bcb_of "$C_ROOT/dev/sdb9")" = "boot-recovery" ] \
    && ok "sysfs scan: unique 4 MiB partition chosen when no LUN match" \
    || bad "sysfs scan (other LUN): rc=$rc out=$out"
T_SYSBLOCK=""

# ---------------------------------------------------------------------------
# 8) static fallback /dev/sda9 (under NETREC_ROOT)
# ---------------------------------------------------------------------------
mk_case static
misc_file "$C_ROOT/dev/sda9"
T_FALLBACK_SET=0
out=$(ctl reboot recovery 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ "$(bcb_of "$C_ROOT/dev/sda9")" = "boot-recovery" ] \
    && ok "static fallback: \$NETREC_MISC_FALLBACK (/dev/sda9) used" \
    || bad "static fallback: rc=$rc out=$out"

# ---------------------------------------------------------------------------
# 9) no misc partition -> error, NO reboot
# ---------------------------------------------------------------------------
mk_case nomisc
T_FALLBACK="/nonexistent/misc"; T_FALLBACK_SET=1
out=$(ctl reboot recovery 2>&1); rc=$?
[ "$rc" -ne 0 ] && ok "no misc: reboot recovery exits non-zero (rc=$rc)" \
    || bad "no misc: expected failure, got rc=0"
contains "$out" "未找到 misc 分区" "no misc: error text printed for the GUI"
[ ! -e "$C_RUN/reboot.log" ] && ok "no misc: reboot was NOT executed" \
    || bad "no misc: reboot ran anyway"
contains "$(cat "$C_RUN/netrec-ctl.log" 2>/dev/null)" "ERROR no misc" \
    "no misc: logged as ERROR"
T_FALLBACK=""; T_FALLBACK_SET=0

# ---------------------------------------------------------------------------
# 10) wrong partition size (e.g. boot/recovery 64 MiB) is rejected -> no reboot
# ---------------------------------------------------------------------------
mk_case wrongsize
head -c 4194304 /dev/zero >"$C_ROOT/dev/sda9" # wrong size: 4 MiB
misc_file "$C_ROOT/dev/sda9"
printf 'MISC_PART_DEV=%s\n' "$C_ROOT/dev/sda9" >>"$C_CONF"
mkdir -p "$WORK/wrong-sys/sda9"
printf '131072\n' >"$WORK/wrong-sys/sda9/size" # 64 MiB like recovery/boot
T_SYSBLOCK="$WORK/wrong-sys"
T_FALLBACK="/nonexistent/misc"; T_FALLBACK_SET=1
out=$(ctl reboot recovery 2>&1); rc=$?
[ "$rc" -ne 0 ] && ok "wrong size: oversized MISC_PART_DEV rejected (rc=$rc)" \
    || bad "wrong size: accepted a 64 MiB device as misc"
[ -z "$(bcb_of "$C_ROOT/dev/sda9")" ] && [ ! -e "$C_RUN/reboot.log" ] \
    && ok "wrong size: device untouched and no reboot" \
    || bad "wrong size: device written or rebooted"
T_SYSBLOCK=""; T_FALLBACK=""; T_FALLBACK_SET=0

# ---------------------------------------------------------------------------
# 11) BCB readback mismatch -> error, NO reboot (/dev/null discards writes)
# ---------------------------------------------------------------------------
mk_case mismatch
printf 'MISC_PART_DEV=/dev/null\n' >>"$C_CONF"
T_FALLBACK="/nonexistent/misc"; T_FALLBACK_SET=1
out=$(ctl reboot recovery 2>&1); rc=$?
[ "$rc" -ne 0 ] && ok "readback mismatch: exits non-zero (rc=$rc)" \
    || bad "readback mismatch: expected failure, got rc=0"
contains "$out" "BCB 回读校验失败" "readback mismatch: error text printed"
[ ! -e "$C_RUN/reboot.log" ] && ok "readback mismatch: reboot was NOT executed" \
    || bad "readback mismatch: reboot ran anyway"
T_FALLBACK=""; T_FALLBACK_SET=0

# ---------------------------------------------------------------------------
# 12) reboot system ignores misc entirely
# ---------------------------------------------------------------------------
mk_case system
misc_file "$C_ROOT/dev/sda9"
printf 'MISC_PART_DEV=%s\n' "$C_ROOT/dev/sda9" >>"$C_CONF"
out=$(ctl reboot system 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ -z "$(bcb_of "$C_ROOT/dev/sda9")" ] && \
    [ "$(reboot_log)" = "reboot -f" ] \
    && ok "reboot system: misc untouched, reboot -f executed" \
    || bad "reboot system: rc=$rc out=$out"

# ---------------------------------------------------------------------------
# 13) pre-existing BCB is overwritten atomically with the 4 KiB record
# ---------------------------------------------------------------------------
mk_case overwrite
misc_file "$C_ROOT/dev/sda9"
printf 'old-junk-here' >"$C_ROOT/dev/sda9"
printf 'MISC_PART_DEV=%s\n' "$C_ROOT/dev/sda9" >>"$C_CONF"
out=$(ctl reboot recovery 2>&1); rc=$?
[ "$rc" -eq 0 ] && [ "$(bcb_of "$C_ROOT/dev/sda9")" = "boot-recovery" ] && \
    [ "$(dd if="$C_ROOT/dev/sda9" bs=1 skip=13 count=4 2>/dev/null | tr -d '\000')" = "" ] \
    && ok "overwrite: old BCB content replaced by 'boot-recovery' + zeros" \
    || bad "overwrite: rc=$rc bcb=$(bcb_of "$C_ROOT/dev/sda9")"

printf '\n%s (%d passed, %d failed)\n' \
    "$([ "$FAIL" -eq 0 ] && echo 'CTL MISC TESTS OK' || echo 'CTL MISC TESTS FAILED')" \
    "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
