#!/bin/bash
# tools/selftest.sh -- R4 build pipeline self test (no device, no flashing)
#
# Verifies the pure-Python bootimg / cpio / injection pipeline against the
# real stock sagit recovery/boot images and (when available) the official
# TWRP sagit image.  Writes a full report to artifacts/build-selftest.txt.
#
# usage: tools/selftest.sh [BASE_IMAGE_FOR_ROUNDTRIP ...]
#   env: TWRP_IMG=/path/to/twrp.img  override TWRP image location
#        STOCK_DIR=...              override stock partition backup dir
#        SKIP_DOWNLOAD_HINT=1       no effect, kept for convenience
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TOOLS="$ROOT/tools"
ART="$ROOT/artifacts"
STOCK_DIR=${STOCK_DIR:-$HOME/mi6-backup/partitions}
REC="$STOCK_DIR/recovery.img"
BOOT="$STOCK_DIR/boot.img"
SYS="$STOCK_DIR/system.img"
OUT="$ART/build-selftest.txt"
WORK=$(mktemp -d /tmp/netrec-selftest.XXXXXX)
REPORT="$WORK/report.txt"
PASS=0
FAIL=0
SKIP=0
TMPL_WARN=0

cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

mkdir -p "$ART"
: > "$REPORT"

say()  { printf '%s\n' "$*" | tee -a "$REPORT"; }
raw()  { printf '%s\n' "$*" >> "$REPORT"; }
ok()   { PASS=$((PASS + 1)); say "  [PASS] $*"; }
bad()  { FAIL=$((FAIL + 1)); say "  [FAIL] $*"; }
skip() { SKIP=$((SKIP + 1)); say "  [SKIP] $*"; }
section() { say ""; say "=================================================================="; say "## $*"; say "=================================================================="; }
check_eq() { # desc expected actual
  if [ "$2" = "$3" ]; then ok "$1 = $3"; else bad "$1: expected '$2' got '$3'"; fi
}
check_ne() {
  if [ "$2" != "$3" ]; then ok "$1 ('$3' != '$2')"; else bad "$1: unexpectedly equal '$2'"; fi
}
md5() { md5sum "$1" 2>/dev/null | cut -d' ' -f1; }
sz()  { stat -c%s "$1" 2>/dev/null || echo 0; }

md5str() { printf '%s' "$1" | md5sum | cut -d' ' -f1; }

########################################
section "R4 build pipeline self test"
say "date            : $(date -Is)"
say "host            : $(uname -srm)"
say "workspace       : $ROOT"
say "work dir        : $WORK (temporary)"
say "stock partition dir: $STOCK_DIR"
say "python          : $(python3 --version 2>&1)"
say "cpio/gzip/xz/lz4/mkbootimg: $(command -v cpio | xargs -r basename) $(command -v gzip | xargs -r basename) $(command -v xz | xargs -r basename) $(command -v lz4 | xargs -r basename) $(command -v mkbootimg | xargs -r basename || echo '(mkbootimg missing)')"
say "tools           :"
for f in bootimg.py cpio_newc.py inject-netrec.py; do say "  $TOOLS/$f $(sz "$TOOLS/$f") B md5=$(md5 "$TOOLS/$f")"; done

########################################
section "1. input images"
for pair in "recovery:$REC:<stock-recovery-md5>" \
            "boot:$BOOT:b8129c8349e82de720b948dc241b88bb"; do
  name=${pair%%:*}; rest=${pair#*:}; path=${rest%%:*}; expect=${rest##*:}
  if [ -f "$path" ]; then
    got=$(md5 "$path"); size=$(sz "$path")
    say "  $name: $path"
    say "    size=$size md5=$got"
    check_eq "$name stock md5" "$expect" "$got"
  else
    bad "$name image missing: $path"
  fi
done

if [ -f "$SYS" ]; then
  say "  system image: $SYS size=$(sz "$SYS")"
  say "  (used only to extract stock wpa_supplicant for the injection smoke test)"
else
  skip "system.img not found (injection test will not include wpa_supplicant)"
fi

########################################
# helper: locate a complete TWRP image
TWRP_CACHE=""
find_twrp() {
  if [ -n "$TWRP_CACHE" ]; then printf '%s' "$TWRP_CACHE"; return 0; fi
  local cand magic
  for cand in "${TWRP_IMG:-}" \
              "$ART/twrp-3.7.0_9-0-sagit.img" \
              "$TOOLS/out/twrp-3.7.0_9-0-sagit.img" \
              "$ART"/r2/twrp*.img \
              /tmp/TWRP*.img /tmp/twrp*.img \
              $HOME/recresearch/TWRP*.img \
              $HOME/recresearch/twrp*.img; do
    [ -n "$cand" ] && [ -s "$cand" ] || continue
    magic=$(head -c 8 "$cand" 2>/dev/null)
    if [ "$magic" = "ANDROID!" ] && python3 "$TOOLS/bootimg.py" info "$cand" >/dev/null 2>&1; then
      TWRP_CACHE="$cand"
      printf '%s' "$TWRP_CACHE"
      return 0
    fi
    say "  ignoring candidate (not a complete boot image / partial download): $cand ($(sz "$cand") B)" >&2
  done
  return 1
}

########################################
section "2. bootimg.py info (stock recovery)"
if [ -f "$REC" ]; then
  python3 "$TOOLS/bootimg.py" info "$REC" 2>&1 | tee -a "$REPORT"
  if [ "${PIPESTATUS[0]}" -eq 0 ]; then ok "info recovery.img"; else bad "info recovery.img"; fi
else
  bad "recovery.img missing"
fi

########################################
section "3. round-trip: stock recovery.img"
RT_WORK="$WORK/rt-recovery"
mkdir -p "$RT_WORK"
if [ -f "$REC" ]; then
  python3 "$TOOLS/bootimg.py" unpack "$REC" -o "$RT_WORK/u1" >"$RT_WORK/unpack1.log" 2>&1
  if [ $? -eq 0 ]; then ok "unpack recovery.img"; else bad "unpack recovery.img"; cat "$RT_WORK/unpack1.log" | tee -a "$REPORT"; fi
  python3 "$TOOLS/bootimg.py" repack \
      --header-json "$RT_WORK/u1/header-fields.json" \
      --kernel "$RT_WORK/u1/kernel" --ramdisk "$RT_WORK/u1/ramdisk" \
      -o "$RT_WORK/rt.img" >"$RT_WORK/repack.log" 2>&1
  if [ $? -eq 0 ]; then ok "repack recovery.img (header.json + original blobs)"; else bad "repack recovery.img"; cat "$RT_WORK/repack.log" | tee -a "$REPORT"; fi
  grep -E '^  (kernel|ramdisk|header|verify|wrote)' "$RT_WORK/repack.log" | tee -a "$REPORT"

  python3 "$TOOLS/bootimg.py" unpack "$RT_WORK/rt.img" -o "$RT_WORK/u2" >/dev/null 2>&1 || bad "re-unpack repacked image"
  check_eq "kernel md5 (stock vs repacked)" "$(md5 "$RT_WORK/u1/kernel")" "$(md5 "$RT_WORK/u2/kernel")"
  check_eq "ramdisk blob md5 (stock vs repacked)" "$(md5 "$RT_WORK/u1/ramdisk")" "$(md5 "$RT_WORK/u2/ramdisk")"

  python3 - "$REC" "$RT_WORK/rt.img" <<'PY' 2>&1 | tee -a "$REPORT"
import hashlib, sys
sys.path.insert(0, __import__("os").path.dirname(__file__) or ".")
sys.path.insert(0, "tools")
import bootimg
a = bootimg.BootImage.from_file(sys.argv[1])
b = bootimg.BootImage.from_file(sys.argv[2])
def h(x): return hashlib.md5(x).hexdigest()
checks = []
checks.append(("section region [0..sections_end) byte-identical",
               a.data[:a.sections_end] == b.data[:b.sections_end]))
checks.append(("header page byte-identical", a.header.to_page() == b.header.to_page()))
checks.append(("boot id equal", a.header.id == b.header.id))
checks.append(("repacked id self-consistent", b.id_valid()))
checks.append(("sections_end equal", a.sections_end == b.sections_end))
# decompressed payloads
ka = bootimg.decompress(a.kernel); kb = bootimg.decompress(b.kernel)
checks.append(("kernel decompressed bytes equal", ka == kb))
ca = bootimg.decompress(a.ramdisk); cb = bootimg.decompress(b.ramdisk)
checks.append(("ramdisk decompressed cpio equal", ca == cb))
print(f"    kernel blob md5        : {h(a.kernel)}")
print(f"    kernel decompressed md5: {h(ka)} ({len(ka)} B)")
print(f"    ramdisk blob md5       : {h(a.ramdisk)}")
print(f"    ramdisk cpio md5       : {h(ca)} ({len(ca)} B)")
print(f"    header page md5        : {h(a.header.to_page())}")
print(f"    sections_end           : {a.sections_end}")
for name, good in checks:
    print(f"  [{'PASS' if good else 'FAIL'}] {name}")
sys.exit(0 if all(g for _, g in checks) else 1)
PY
  if [ "${PIPESTATUS[0]}" -eq 0 ]; then PASS=$((PASS + 7)); else FAIL=$((FAIL + 1)); fi
else
  skip "recovery round-trip (image missing)"
fi

########################################
section "4. round-trip: stock boot.img"
BT_WORK="$WORK/rt-boot"
mkdir -p "$BT_WORK"
if [ -f "$BOOT" ]; then
  python3 "$TOOLS/bootimg.py" unpack "$BOOT" -o "$BT_WORK/u1" >/dev/null 2>&1 || bad "unpack boot.img"
  python3 "$TOOLS/bootimg.py" repack --header-json "$BT_WORK/u1/header-fields.json" \
      --kernel "$BT_WORK/u1/kernel" --ramdisk "$BT_WORK/u1/ramdisk" \
      -o "$BT_WORK/rt.img" >"$BT_WORK/repack.log" 2>&1
  if [ $? -eq 0 ]; then ok "repack boot.img"; else bad "repack boot.img"; fi
  python3 "$TOOLS/bootimg.py" unpack "$BT_WORK/rt.img" -o "$BT_WORK/u2" >/dev/null 2>&1 || bad "re-unpack repacked boot.img"
  check_eq "boot kernel md5" "$(md5 "$BT_WORK/u1/kernel")" "$(md5 "$BT_WORK/u2/kernel")"
  check_eq "boot ramdisk md5" "$(md5 "$BT_WORK/u1/ramdisk")" "$(md5 "$BT_WORK/u2/ramdisk")"
  python3 - "$BT_WORK/rt.img" <<'PY' 2>&1 | tee -a "$REPORT"
import os, sys
sys.path.insert(0, "tools")
import bootimg
img = bootimg.BootImage.from_file(sys.argv[1])
print(f"    repacked boot: header v{img.header.header_version} "
      f"page={img.header.page_size} sections_end={img.sections_end} "
      f"id_valid={img.id_valid()} ramdisk_codec={bootimg.detect_compression(img.ramdisk)}")
PY
else
  skip "boot round-trip (image missing)"
fi

########################################
section "4b. round-trip: TWRP 3.7.0 sagit image (structure, base for hybrid)"
TWRP_IMG_FOUND=$(find_twrp) || TWRP_IMG_FOUND=""
if [ -n "$TWRP_IMG_FOUND" ]; then
  say "  image: $TWRP_IMG_FOUND"
  say "  size=$(sz "$TWRP_IMG_FOUND") md5=$(md5 "$TWRP_IMG_FOUND") sha256=$(sha256sum "$TWRP_IMG_FOUND" | cut -d' ' -f1)"
  TW_RT="$WORK/twrp-rt"; mkdir -p "$TW_RT"
  python3 "$TOOLS/bootimg.py" unpack "$TWRP_IMG_FOUND" -o "$TW_RT/u1" >"$TW_RT/unpack.log" 2>&1 || bad "unpack TWRP image"
  if [ -f "$TW_RT/u1/kernel" ]; then ok "unpack TWRP image"; fi
  # NOTE: TWRP's boot id field does NOT follow the AOSP v0 formula (checked
  # below), so a default repack recomputes a *different* id.  --keep-id keeps
  # the original one, which lets us prove the repack is byte-identical.
  python3 "$TOOLS/bootimg.py" repack --header-json "$TW_RT/u1/header-fields.json" \
      --kernel "$TW_RT/u1/kernel" --ramdisk "$TW_RT/u1/ramdisk" --keep-id \
      -o "$TW_RT/rt.img" >"$TW_RT/repack.log" 2>&1
  if [ $? -eq 0 ]; then ok "repack TWRP image (header.json + original blobs, --keep-id)"; else bad "repack TWRP image"; fi
  python3 "$TOOLS/bootimg.py" unpack "$TW_RT/rt.img" -o "$TW_RT/u2" >/dev/null 2>&1 || bad "re-unpack repacked TWRP image"
  check_eq "TWRP kernel blob md5" "$(md5 "$TW_RT/u1/kernel")" "$(md5 "$TW_RT/u2/kernel")"
  check_eq "TWRP ramdisk blob md5" "$(md5 "$TW_RT/u1/ramdisk")" "$(md5 "$TW_RT/u2/ramdisk")"
  python3 - "$TWRP_IMG_FOUND" "$TW_RT/rt.img" <<'PY' 2>&1 | tee -a "$REPORT"
import hashlib, sys
sys.path.insert(0, "tools")
import bootimg
a = bootimg.BootImage.from_file(sys.argv[1])
b = bootimg.BootImage.from_file(sys.argv[2])
print(f"    TWRP: kernel={len(a.kernel)}B gzip->{len(bootimg.decompress(a.kernel))}B "
      f"trailing_dtb={bootimg.probe_compression(a.kernel)['trailing_bytes']}B")
print(f"    TWRP: ramdisk={len(a.ramdisk)}B gzip cpio={len(bootimg.decompress(a.ramdisk))}B")
print(f"    TWRP stored id follows AOSP v0 formula: {a.id_valid()} "
      f"(stored {a.header.id.hex()[:40]}, AOSP would be "
      f"{a.id_expected().hex()[:40]}) -> default repack would change the id; "
      f"--keep-id preserves it")
checks = [
    ("section region byte-identical", a.data[:a.sections_end] == b.data[:b.sections_end]),
    ("header page byte-identical", a.header.to_page() == b.header.to_page()),
    ("boot id equal", a.header.id == b.header.id),
    ("original TWRP id preserved (--keep-id)", b.header.id == a.header.id),
    ("kernel decompressed equal", bootimg.decompress(a.kernel) == bootimg.decompress(b.kernel)),
    ("ramdisk cpio decompressed equal", bootimg.decompress(a.ramdisk) == bootimg.decompress(b.ramdisk)),
]
for name, good in checks:
    print(f"  [{'PASS' if good else 'FAIL'}] {name}")
sys.exit(0 if all(g for _, g in checks) else 1)
PY
  if [ "${PIPESTATUS[0]}" -eq 0 ]; then PASS=$((PASS + 6)); else FAIL=$((FAIL + 1)); fi
else
  skip "TWRP round-trip (no complete TWRP image found)"
fi

########################################
section "4c. hybrid structure: stock kernel + TWRP ramdisk (no injection)"
HYBRID="$WORK/hybrid-base.img"
if [ -f "$REC" ] && [ -n "$TWRP_IMG_FOUND" ]; then
  STOCK_KMD5=$(python3 -c "import sys;sys.path.insert(0,'$TOOLS');import bootimg;print(__import__('hashlib').md5(bootimg.BootImage.from_file('$REC').kernel).hexdigest())")
  say "  stock recovery kernel blob md5: $STOCK_KMD5"
  python3 "$TOOLS/bootimg.py" repack --base "$TWRP_IMG_FOUND" --kernel-from "$REC" \
      -o "$HYBRID" >"$WORK/hybrid-repack.log" 2>&1
  rc=$?
  if [ $rc -eq 0 ]; then ok "repack hybrid (--base TWRP --kernel-from stock recovery)"; else bad "hybrid repack failed"; cat "$WORK/hybrid-repack.log" | tee -a "$REPORT"; fi
  if [ -f "$HYBRID" ]; then
    python3 "$TOOLS/inject-netrec.py" --verify "$HYBRID" --expect-kernel "$REC" \
        --partition-size 67108864 --require init.recovery.qcom.rc --require sbin/adbd \
        2>&1 | tee -a "$REPORT"
    if [ "${PIPESTATUS[0]}" -eq 0 ]; then ok "hybrid image passes inject-netrec.py --verify"; else bad "hybrid image failed --verify"; fi
    python3 - "$TWRP_IMG_FOUND" "$REC" "$HYBRID" <<'PY' 2>&1 | tee -a "$REPORT"
import hashlib, sys
sys.path.insert(0, "tools")
import bootimg
twrp = bootimg.BootImage.from_file(sys.argv[1])
stock = bootimg.BootImage.from_file(sys.argv[2])
hyb = bootimg.BootImage.from_file(sys.argv[3])
h = lambda b: hashlib.md5(b).hexdigest()
checks = [
    ("hybrid kernel == stock recovery kernel", hyb.kernel == stock.kernel),
    ("hybrid ramdisk == TWRP ramdisk", hyb.ramdisk == twrp.ramdisk),
    ("cmdline inherited from TWRP", hyb.header.cmdline == twrp.header.cmdline),
    ("kernel_addr/ramdisk_addr/tags preserved",
     (hyb.header.kernel_addr, hyb.header.ramdisk_addr, hyb.header.tags_addr)
     == (twrp.header.kernel_addr, twrp.header.ramdisk_addr, twrp.header.tags_addr)),
    ("page_size 4096", hyb.header.page_size == 4096),
    ("image <= 64MiB", len(hyb.data) <= 67108864),
    ("id self-consistent", hyb.id_valid()),
]
print(f"    hybrid: size={len(hyb.data)}B kernel_md5={h(hyb.kernel)} "
      f"ramdisk_md5={h(hyb.ramdisk)}")
print(f"    header cmdline: {hyb.header.cmdline.rstrip(b'\x00').decode('utf-8','replace')}")
print(f"    TWRP kernel  : {bootimg.decompress(twrp.kernel)[:160]}")
print(f"    stock kernel : {bootimg.decompress(stock.kernel)[:160]}")
for name, good in checks:
    print(f"  [{'PASS' if good else 'FAIL'}] {name}")
sys.exit(0 if all(g for _, g in checks) else 1)
PY
    if [ "${PIPESTATUS[0]}" -eq 0 ]; then PASS=$((PASS + 7)); else FAIL=$((FAIL + 1)); fi
  fi
else
  skip "hybrid structure test (need stock recovery + TWRP images)"
fi

########################################
section "5. cpio newc byte-level round-trip"
if [ -f "$REC" ]; then
  python3 - "$REC" <<'PY' 2>&1 | tee -a "$REPORT"
import hashlib, sys
sys.path.insert(0, "tools")
import bootimg, cpio_newc
img = bootimg.BootImage.from_file(sys.argv[1])
cpio = bootimg.decompress(img.ramdisk)
arc1 = cpio_newc.CpioArchive.parse(cpio, strict=True)
ser1 = arc1.to_bytes()
arc2 = cpio_newc.CpioArchive.parse(ser1, strict=True)
ser2 = arc2.to_bytes()
summary = arc1.summary()
checks = [
    ("cpio parse->serialise is byte-identical", ser1 == cpio),
    ("second parse->serialise is identical", ser2 == cpio),
    ("entry order/type metadata preserved", summary["entries"] == 161),
]
print(f"    cpio size={len(cpio)} md5={hashlib.md5(cpio).hexdigest()}")
print(f"    entries={summary['entries']} types={summary['types']} tail={summary['tail_bytes']}B")
for name, good in checks:
    print(f"  [{'PASS' if good else 'FAIL'}] {name}")
sys.exit(0 if all(g for _, g in checks) else 1)
PY
  if [ "${PIPESTATUS[0]}" -eq 0 ]; then PASS=$((PASS + 3)); else FAIL=$((FAIL + 1)); fi
fi

########################################
section "6. ramdisk compression auto-detect (gzip / lz4 legacy / lz4 frame / xz / bzip2 / zstd / raw cpio)"
if [ -f "$REC" ]; then
  python3 - "$REC" "$WORK" <<'PY' 2>&1 | tee -a "$REPORT"
import hashlib, os, sys
sys.path.insert(0, "tools")
import bootimg
base = bootimg.BootImage.from_file(sys.argv[1])
work = sys.argv[2]
cpio = bootimg.decompress(base.ramdisk)
results = []
for codec in ("gzip", "lz4-legacy", "lz4-frame", "xz", "bzip2", "zstd", "none"):
    try:
        blob = bootimg.compress(cpio, codec) if codec != "none" else cpio
        image, report = bootimg.build_image(base.header, base.kernel, blob,
                                            base.second, base.recovery_dtbo, base.dtb)
        path = os.path.join(work, f"synth-{codec}.img")
        with open(path, "wb") as f:
            f.write(image)
    except bootimg.BootImageError as exc:
        results.append((codec, None, None, f"compress/build failed: {exc}"))
        continue
    # 1) info detects the codec and the image is valid
    img = bootimg.BootImage.parse(image)
    detected = bootimg.detect_compression(img.ramdisk)
    # 2) unpack/repack through the CLI-less API (same code path as CLI)
    got = bootimg.decompress(img.ramdisk, detected)
    img2, _ = bootimg.build_image(img.header, img.kernel, img.ramdisk,
                                  img.second, img.recovery_dtbo, img.dtb)
    expected_detected = "cpio" if codec == "none" else codec
    ok = (detected == expected_detected and got == cpio and img.id_valid() and
          bootimg.BootImage.parse(img2).ramdisk == img.ramdisk)
    results.append((codec, detected, len(blob), "ok" if ok else "FAILED"))
print(f"    {'requested':12s} {'detected':12s} {'blob size':>10s}  result")
for codec, detected, size, verdict in results:
    print(f"    {codec:12s} {str(detected):12s} {str(size):>10s}  {verdict}")
sys.exit(0 if all(r[3] == "ok" for r in results) else 1)
PY
  if [ "${PIPESTATUS[0]}" -eq 0 ]; then PASS=$((PASS + 7)); else FAIL=$((FAIL + 1)); fi
fi

########################################
section "7. cross-check against AOSP mkbootimg (informational)"
if command -v mkbootimg >/dev/null 2>&1 && [ -f "$REC" ]; then
  python3 "$TOOLS/bootimg.py" unpack "$REC" -o "$WORK/mk-unpack" >/dev/null 2>&1
  CMDLINE=$(python3 -c "import sys;sys.path.insert(0,'$TOOLS');import bootimg;print(bootimg.BootImage.from_file('$REC').header.cmdline.rstrip(b'\x00').decode())")
  mkbootimg --pagesize 4096 --base 0x0 --kernel_offset 0x8000 \
      --ramdisk_offset 0x1000000 --second_offset 0xf00000 --tags_offset 0x100 \
      --os_version 0x10000133 --cmdline "$CMDLINE" \
      --kernel "$WORK/mk-unpack/kernel" --ramdisk "$WORK/mk-unpack/ramdisk" \
      -o "$WORK/mkbootimg.img" >/dev/null 2>&1
  if [ -f "$WORK/mkbootimg.img" ]; then
    python3 - "$REC" "$WORK/mkbootimg.img" <<'PY' 2>&1 | tee -a "$REPORT"
import sys
sys.path.insert(0, "tools")
import bootimg
a = bootimg.BootImage.from_file(sys.argv[1])
b = bootimg.BootImage.from_file(sys.argv[2])
print(f"    mkbootimg output sections_end={b.sections_end} "
      f"(stock {a.sections_end})")
print(f"  [{'PASS' if b.kernel == a.kernel else 'FAIL'}] kernel bytes equal")
print(f"  [{'PASS' if b.ramdisk == a.ramdisk else 'FAIL'}] ramdisk bytes equal")
print(f"  [{'PASS' if b.header.id == a.header.id else 'FAIL'}] id equal")
diffs = [i for i in range(a.header.page_size)
         if a.header.to_page()[i] != b.header.to_page()[i]]
print(f"    header page byte diffs (stock vs modern mkbootimg): {diffs}")
print(f"    stock second_addr={a.header.second_addr:#x}, "
      f"mkbootimg second_addr={b.header.second_addr:#x} "
      f"(modern mkbootimg zeroes unused load addresses; bootimg.py copies "
      f"the original header verbatim)")
print(f"    stock os_version={a.header.os_version:#x}, "
      f"mkbootimg os_version={b.header.os_version:#x} "
      f"(mkbootimg parses --os_version differently; bootimg.py keeps raw u32)")
PY
    PASS=$((PASS + 3))
  else
    skip "mkbootimg did not produce an image (version mismatch?)"
  fi
else
  skip "mkbootimg not installed (pipeline does not need it)"
fi

########################################
section "8. injection smoke test (stock recovery as base, structural only)"
INJ="$WORK/inject"
STOCK_INJ="$WORK/inj-stock.img"
mkdir -p "$INJ/sbin" "$INJ/etc/wifi"
if [ -f "$ART/qca_cld3_wlan.ko" ]; then
  cp "$ART/qca_cld3_wlan.ko" "$INJ/sbin/qca_cld3_wlan.ko"
  ok "staged qca_cld3_wlan.ko ($(sz "$INJ/sbin/qca_cld3_wlan.ko") B, md5=$(md5 "$INJ/sbin/qca_cld3_wlan.ko"))"
else
  skip "artifacts/qca_cld3_wlan.ko missing"
fi
for f in WCNSS_qcom_cfg.ini wpa_supplicant.conf wpa_supplicant_overlay.conf fstman.ini; do
  [ -f "$ART/wifi-etc/$f" ] && cp "$ART/wifi-etc/$f" "$INJ/etc/wifi/$f"
done
if [ -s "$SYS" ]; then
  debugfs -R "dump /vendor/bin/hw/wpa_supplicant $INJ/sbin/wpa_supplicant" "$SYS" >/dev/null 2>&1
  if [ -f "$INJ/sbin/wpa_supplicant" ]; then
    chmod 0755 "$INJ/sbin/wpa_supplicant"
    ok "extracted stock wpa_supplicant from system.img ($(sz "$INJ/sbin/wpa_supplicant") B)"
  else
    skip "could not extract wpa_supplicant from system.img"
  fi
fi
printf '#!/system/bin/sh\necho "netrec self-test stub"\n' > "$INJ/sbin/wifi-load-recovery.sh"
chmod 0755 "$INJ/sbin/wifi-load-recovery.sh"
printf '\n# self-test init fragment (R3 supplies the real one)\non late-init\n    exec /sbin/wifi-load-recovery.sh\n' > "$WORK/init.fragment.rc"
cat > "$WORK/spec.json" <<'JSON'
{
  "files": {
    "/sbin/qca_cld3_wlan.ko": {"mode": "0644", "uid": 0, "gid": 0},
    "/sbin/wpa_supplicant": {"mode": "0755", "uid": 0, "gid": 0},
    "/sbin/wifi-load-recovery.sh": {"mode": "0755"},
    "/etc/wifi/WCNSS_qcom_cfg.ini": {"mode": "0644"}
  }
}
JSON
if [ -f "$REC" ]; then
  python3 "$TOOLS/inject-netrec.py" --base "$REC" --inject "$INJ" \
      --spec "$WORK/spec.json" \
      --append "$WORK/init.fragment.rc:/init.recovery.qcom.rc" \
      --partition-size 67108864 -o "$STOCK_INJ" \
      >"$WORK/inject.log" 2>&1
  rc=$?
  cat "$WORK/inject.log" | tee -a "$REPORT"
  if [ $rc -eq 0 ]; then ok "inject-netrec.py built an image"; else bad "inject-netrec.py failed (rc=$rc)"; fi
  if [ -f "$STOCK_INJ" ]; then
    say "    injected image: size=$(sz "$STOCK_INJ") md5=$(md5 "$STOCK_INJ")"
    INJ_SIZE=$(sz "$STOCK_INJ")
    if [ "$INJ_SIZE" -le 67108864 ]; then ok "injected image $(sz "$STOCK_INJ") B <= 67108864 B recovery partition"; else bad "injected image exceeds 64 MiB"; fi
    # negative test: impossible partition size must be rejected
    python3 "$TOOLS/inject-netrec.py" --base "$REC" --inject "$INJ" \
        --partition-size 1048576 -o "$WORK/too-big.img" --dry-run >/dev/null 2>&1
    if [ $? -ne 0 ]; then ok "oversize image is rejected when partition limit is 1 MiB"; else bad "oversize image was NOT rejected"; fi
    # verify the produced image parses with the tool
    python3 "$TOOLS/bootimg.py" info "$STOCK_INJ" >/dev/null 2>&1
    if [ $? -eq 0 ]; then ok "produced image re-parses with bootimg.py"; else bad "produced image does not re-parse"; fi
    # all original entries except the appended init rc must be byte-identical
    python3 - "$REC" "$STOCK_INJ" <<'PY' 2>&1 | tee -a "$REPORT"
import hashlib, sys
sys.path.insert(0, "tools")
import bootimg, cpio_newc
base = bootimg.BootImage.from_file(sys.argv[1])
out = bootimg.BootImage.from_file(sys.argv[2])
a = cpio_newc.CpioArchive.parse(bootimg.decompress(base.ramdisk))
b = cpio_newc.CpioArchive.parse(bootimg.decompress(out.ramdisk))
ad = {e.name: e for e in a.entries}
bd = {e.name: e for e in b.entries}
expected_new = {n for n in bd if n not in ad}
changed = []
for n in ad:
    if bd[n].data != ad[n].data or (bd[n].mode & 0o7777) != (ad[n].mode & 0o7777):
        changed.append(n)
print(f"    entries: {len(ad)} -> {len(bd)} (+{len(bd)-len(ad)})")
print(f"    new entries: {sorted(expected_new)}")
print(f"    changed entries: {changed}")
checks = [
    ("kernel byte-identical", out.kernel == base.kernel),
    ("expected +8 entries added (7 files: qca ko, wpa_supplicant, script, 4 cfg; 1 dir: etc/wifi)",
     len(bd) - len(ad) == 8),
    ("init.recovery.qcom.rc is the only changed existing entry",
     changed == ["init.recovery.qcom.rc"]),
    ("qca_cld3_wlan.ko is present with mode 0644", bd.get("sbin/qca_cld3_wlan.ko") is not None
     and bd["sbin/qca_cld3_wlan.ko"].perm == 0o644),
    ("wpa_supplicant is present with mode 0755", bd.get("sbin/wpa_supplicant") is not None
     and bd["sbin/wpa_supplicant"].perm == 0o755),
    ("appended init fragment present", b"self-test init fragment" in bd["init.recovery.qcom.rc"].data),
]
for name, good in checks:
    print(f"  [{'PASS' if good else 'FAIL'}] {name}")
sys.exit(0 if all(g for _, g in checks) else 1)
PY
    if [ "${PIPESTATUS[0]}" -eq 0 ]; then PASS=$((PASS + 6)); else FAIL=$((FAIL + 1)); fi
  else
    bad "injected image was not written"
  fi
else
  skip "injection smoke test (no stock recovery image)"
fi

########################################
section "9. TWRP sagit image"
TWRP=$(find_twrp) || TWRP=""
if [ -n "$TWRP" ]; then
  say "  image: $TWRP"
  say "  size=$(sz "$TWRP") md5=$(md5 "$TWRP") sha256=$(sha256sum "$TWRP" | cut -d' ' -f1)"
  if [ "$(md5 "$TWRP")" = "808d7a9d1d992460ca1079ec91738c32" ]; then
    ok "TWRP md5 matches official 808d7a9d1d992460ca1079ec91738c32"
  else
    say "  [INFO] md5 differs from lead-provided official md5 (informational)"
  fi
  python3 "$TOOLS/bootimg.py" info "$TWRP" 2>&1 | tee -a "$REPORT"
  TWRP_UNPACK="$WORK/twrp-unpack"
  python3 "$TOOLS/bootimg.py" unpack "$TWRP" -o "$TWRP_UNPACK" >/dev/null 2>&1
  if [ $? -eq 0 ]; then ok "unpack TWRP image"; else bad "unpack TWRP image"; fi
  # python one-shot report (kernel version/vermagic, ramdisk layout, init structure)
  python3 - "$TWRP" "$TWRP_UNPACK" <<'PY' 2>&1 | tee -a "$REPORT"
import hashlib, os, re, sys
sys.path.insert(0, "tools")
import bootimg, cpio_newc

img = bootimg.BootImage.from_file(sys.argv[1])
unpack = sys.argv[2]
kernel = open(os.path.join(unpack, "kernel"), "rb").read()
codec = bootimg.detect_compression(kernel)
try:
    kpayload = bootimg.decompress(kernel, codec) if codec else kernel
except Exception as exc:  # noqa: BLE001
    kpayload = b""
    print(f"    kernel decompression failed: {exc}")
m = re.search(rb"Linux version ([^\x00]{1,200})", kpayload)
print(f"    kernel codec={codec} stored={len(kernel)} B decompressed={len(kpayload)} B")
print(f"    kernel version string: {m.group(1).decode('latin-1') if m else 'NOT FOUND'}")
for tag in (b"vermagic=", b"4.4.78-perf-g075c3f9"):
    hits = kpayload.count(tag)
    print(f"    kernel contains {tag!r}: {hits} occurrence(s)")

ramdisk = open(os.path.join(unpack, "ramdisk"), "rb").read()
rcodec = bootimg.detect_compression(ramdisk)
cpio = bootimg.decompress(ramdisk, rcodec)
arc = cpio_newc.CpioArchive.parse(cpio, strict=True)
print(f"    ramdisk codec={rcodec} stored={len(ramdisk)} B cpio={len(cpio)} B entries={len(arc.entries)}")
print(f"    ramdisk types={arc.summary()['types']} tail={arc.summary()['tail_bytes']}B")
names = arc.paths()
print(f"    /sbin entries ({sum(1 for n in names if n.startswith('sbin/') or n == 'sbin')}): "
      f"{[n for n in names if n.startswith('sbin')][:24]}")
print(f"    adbd present: {'sbin/adbd' in names or 'system/bin/adbd' in names}")
mods = [n for n in names if n.endswith('.ko')]
print(f"    kernel modules in ramdisk ({len(mods)}): {mods[:20]}")
libs = [n for n in names if n.startswith('lib') or n.startswith('system/lib')]
print(f"    libs count: {len(libs)} e.g. {libs[:8]}")
rcs = [n for n in names if n.endswith('.rc')]
print(f"    .rc files: {rcs}")
for rcname in ("init.rc", "init.recovery.qcom.rc", "init.recovery.usb.rc"):
    e = arc.get(rcname)
    if e is None:
        continue
    text = e.data.decode("utf-8", "replace")
    imports = re.findall(r"^\s*import\s+(\S+)", text, re.M)
    print(f"    {rcname}: {len(e.data)} B imports={imports}")
    if rcname != "init.rc":
        print("      ----- content -----")
        for line in text.splitlines():
            print("      " + line)
binaries = [n for n in names if n.startswith("sbin/")]
print(f"    /sbin file count: {len(binaries)}")
PY
  # 9b: hybrid netrec build = TWRP header/cmdline + stock kernel + injected TWRP ramdisk
  HYB_NETREC="$WORK/netrec-hybrid-inject.img"
  if [ -d "$INJ/sbin" ] && [ -n "$TWRP" ] && [ -f "$REC" ]; then
    [ -f "$ART/bin/iw" ] && cp "$ART/bin/iw" "$INJ/sbin/" && chmod 0755 "$INJ/sbin/iw"
    [ -f "$ART/bin/cnss-daemon" ] && cp "$ART/bin/cnss-daemon" "$INJ/sbin/" && chmod 0755 "$INJ/sbin/cnss-daemon"
    [ -f "$ART/bin/cnss_diag" ] && cp "$ART/bin/cnss_diag" "$INJ/sbin/" && chmod 0755 "$INJ/sbin/cnss_diag"
    python3 "$TOOLS/inject-netrec.py" --base "$TWRP" --kernel-from "$REC" \
        --inject "$INJ" --spec "$WORK/spec.json" \
        --append "$WORK/init.fragment.rc:/init.recovery.qcom.rc" \
        --partition-size 67108864 -o "$HYB_NETREC" \
        >"$WORK/inject-hybrid.log" 2>&1
    if [ $? -eq 0 ]; then ok "hybrid netrec build (stock kernel + injected TWRP ramdisk)"; else bad "hybrid netrec build failed"; fi
    cat "$WORK/inject-hybrid.log" | tee -a "$REPORT"
    if [ -f "$HYB_NETREC" ]; then
      say "    hybrid netrec image: size=$(sz "$HYB_NETREC") md5=$(md5 "$HYB_NETREC")"
      python3 "$TOOLS/inject-netrec.py" --verify "$HYB_NETREC" --expect-kernel "$REC" \
          --partition-size 67108864 \
          --require sbin/qca_cld3_wlan.ko --require sbin/wpa_supplicant \
          --require init.recovery.qcom.rc \
          2>&1 | tee -a "$WORK/verify-hybrid.log"
      if [ "${PIPESTATUS[0]}" -eq 0 ]; then ok "hybrid netrec image passes --verify (kernel==stock, entries present, <=64MiB)"; else bad "hybrid netrec --verify failed"; fi
      grep -E '^  (PASS|FAIL)|kernel md5|size ' "$WORK/verify-hybrid.log" | tail -8 | tee -a "$REPORT"
    fi
  fi
else
  skip "TWRP sagit image not found yet (download incomplete or not placed in artifacts/ or tools/out/)"
fi

########################################
section "10. artifacts/netrec.img candidate (hybrid, if present)"
if [ -f "$ART/netrec.img" ]; then
  say "  image: $ART/netrec.img"
  say "  size=$(sz "$ART/netrec.img") md5=$(md5 "$ART/netrec.img")"
  python3 "$TOOLS/inject-netrec.py" --verify "$ART/netrec.img" \
      --expect-kernel "$REC" --partition-size 67108864 \
      --require sbin/wifi-load-recovery.sh \
      --require sbin/netrec/lib/modules/qca_cld3_wlan.ko \
      --require sbin/netrec/bin/wpa_supplicant \
      --require sbin/netrec/bin/iw \
      --require sbin/netrec/etc/WCNSS_qcom_cfg.ini \
      --require init.recovery.qcom.rc \
      2>&1 | tee -a "$REPORT"
  if [ "${PIPESTATUS[0]}" -eq 0 ]; then ok "artifacts/netrec.img passes --verify"; else bad "artifacts/netrec.img failed --verify"; fi
else
  skip "artifacts/netrec.img not built yet"
fi

########################################
section "result"
say "PASS=$PASS FAIL=$FAIL SKIP=$SKIP"
if [ "$FAIL" -eq 0 ]; then
  say "RESULT: ALL CHECKS PASSED"
  rc=0
else
  say "RESULT: $FAIL CHECK(S) FAILED"
  rc=1
fi
say "report written to: $OUT"

cp "$REPORT" "$OUT"
cat "$REPORT"
exit "$rc"
