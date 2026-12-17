# mi6-netrec — USB-less network recovery for the Xiaomi Mi 6 (sagit)

**English** | [简体中文](README.zh-CN.md)

> A recovery solution for a Xiaomi Mi 6 whose **USB data port is completely dead**, so the
> phone can be flashed and rescued without a USB connection to a PC: on boot it brings up
> its own Wi-Fi + SSH + touch GUI, runs entirely in user space in RAM, and can collect
> logs, transfer images, `dd` partitions and roll back partitions from within recovery.

This repository is the **sanitized public export** of R20, delivered as three commits with
no old history: initial `2849c68` = source repo `bb7aa6e` (R18 state); the second commit
`2318c55` adds source repo `af3a85a` (**R19: a random 6-digit SSH login code per boot +
parallel sessions + `ssh-parallel.sh`**); the third commit adds this bilingual README (and
`DESCRIPTION.txt`). The **2026-12-17 review fixes** follow as three `docs:` commits
(`9472dfd`, `0d2feb4`, `08747f6`), the source-sync commit `7db0159` and the hash-record
commit `ef37f59`. **R27/R28 Wi-Fi recovery hardening and GUI fixes** from source commits
`30de8bf` and `74ee457` are synced in **`8e01c2b`** (25 files: 21 modified + 4 new
fixtures). **R30** (source `d587983` R30 fixes + `cc56846` GUI binary/docs metadata) adds
firmware-safe supervision/profile/reboot hardening and tests in **`422291b`**, followed
by the R29/R30 docs/README/AUDIT update in the docs commit (HEAD). Current state:
**11 commits / 190 files** — see [§10](#10-2026-12-17-review-fixes) and
[AUDIT.md](AUDIT.md) for exact commit/file counts.
The export is source-only: it **does not contain** recovery image builds, device
backups/partition tables/dumps, third-party binaries, keys, logs or local paths, and build
inputs (Nura/pmOS APKs, Alpine packages) must be supplied by the user. See
[AUDIT.md](AUDIT.md) for the removal list and re-check method.

---

## 1. Background

- Device: Xiaomi Mi 6 (`sagit` / MSM8998 / Snapdragon 835), MIUI 10.3.1.0 / Android 8.0,
  kernel `4.4.78-perf-g075c3f9`, bootloader unlocked; recovery partition 64 MiB.
- **The USB data port is physically broken**: adb/fastboot cannot enumerate under Android
  or under recovery (verified on device), and there is no SD card slot. The usual
  "fastboot flash / recovery adb push" routes are all unavailable.
- Only two rescue channels remain: **Wi-Fi adb** inside Android
  (`persist.adb.tcp.port=5555`, combined with the CVE-2019-2215 temporary root for
  read/write partition operations), and this **network-enabled recovery**.
- Project goal: turn recovery into a self-contained maintenance machine — join Wi-Fi,
  start SSH and show a touch GUI on boot, then transfer files, verify, flash and roll
  back remotely.

> CVE-2019-2215 is used only for **on-site debugging of the author's own device**; the
> repository contains no exploit binary or directly reusable exploit code, only process
> documentation and the call interfaces in the scripts. Follow local law and authorization
> boundaries.

## 2. Two technical routes

| Route | Approach | Status |
|---|---|---|
| **Hybrid** (archived) | stock 4.4.78 kernel + TWRP 3.7.0 ramdisk, injecting the WLAN driver/firmware/wpa_supplicant into the ramdisk | Boots into recovery and modem/PIL comes up, but the WLFW path inside recovery never worked; superseded by the Nura route (process in [docs/recovery-integration.md](docs/recovery-integration.md), [docs/diagnosis-v6.md](docs/diagnosis-v6.md)) |
| **Nura mainline recovery** (current) | pmOS/Nura 6.0 mainline kernel + custom minimal Alpine initramfs: busybox + 269 kernel modules + wpa_supplicant/iw + dropbear + qrtr/rmtfs/tqftpserv/pd-mapper + touch GUI; modem firmware is loaded in place from the stock `modem` partition at runtime, not shipped in the image | ✅ build reproducible, structure passes static checks, **really booted on hardware with Wi-Fi/SSH/GUI** (details below and in [docs/nura-recovery.md](docs/nura-recovery.md)) |

The Nura route image is about 17 MiB (firmware-free), far below the 64 MiB recovery slot.
Once booted: modem running at 6.4 s → ath10k probe at 8.2 s → Wi-Fi association at 13 s →
network online at 14 s (static IP + default route) → dropbear listening on 22/2222 (root
public-key login + a random 6-digit code per boot) → touch GUI (1080×1920, fbcon
auto-unbound) → if not online within 240 s (`NETREC_TIMEOUT=240`), the watchdog clears the
misc BCB and returns to Android.

**Wi-Fi connection model (R27/R28/R30, 2026-12-17).** On-device tests showed that the
ath10k/WCN3990 firmware **crashes when Wi-Fi is switched at runtime**: restarting
`wpa_supplicant`, dynamic `wpa_cli add_network/select_network`, or
`ip link set wlan0 down` produce `ath10k_snoc: firmware crashed!` plus WMI `-108`, after
which networking is unrecoverable. R28/R30 therefore never switch networks or restart a
live supplicant at runtime: `wifi-connect` returns immediately for the **same SSID**; a
**different SSID** validates input (CR/LF/control characters rejected as
`bad-ssid`/`bad-psk`), stages a 0600 profile, writes `boot-recovery` to the misc BCB, and
only then commits `/cache/nura-wifi.conf` and runs `sync`/`reboot -f`, returning
`wifi-connect|ok|reboot=1` (a failed BCB write keeps the old profile; a failed
`reboot -f` returns `error=reboot-failed` with `state=failed`). `wifi-disconnect` writes
the BCB first, then deletes the profile and flushes IPv4, and reboots back to the built-in
config. The next recovery boot associates **once** from the saved profile. The `/init`
supervision loop uses a real online check (`wlan0 associated + usable IPv4 + sshd
listening`, or the `ONLINE` marker), flushes stale IPv4, and at 60 s (wall-clock elapsed)
only `reassociate`s a live supplicant (or starts it once if absent; **never**
enable/select/terminate/kill/restart), then falls back to Android at 180 s (boot watchdog
at 240 s stays the second safety net). A bad saved profile is quarantined as `.bad`,
writes the boot-recovery BCB and reboots; if that fails, the supplicant stays untouched
and the 180 s fallback continues. `netrec_misc_dev()` parses `/run/netrec.devs` with
sed/whitelist (never `source`) and validates every candidate as 4 MiB. The latest built
image artifact (source `cc56846`, 2026-12-17) is **17,960,960 B, md5
`8d84dabb7c0789837a1e0135907b5e08`**, sha256
`6d096bddd0271216fc96e1ca69120f61be2f59c517850a384b4f5f2b78018c68`; it embeds the R28/R30
GUI binary (**2,022,560 B, md5 `af1c4591b7f5141ee3d2b894c7c58f19`**, with `reboot=1` +
`state=connecting` handling). Neither the image nor the GUI binary is committed. See
[docs/wifi-gui.md](docs/wifi-gui.md) §10 for the protocol, evidence and remaining limits.

## 3. Current status (R20 export: R18 `bb7aa6e` + R19 `af3a85a`; review fixes and R27/R28/R30 sync 2026-12-17)

| Item | Status |
|---|---|
| recovery image build | ✅ `tools/build-nura-recovery.sh` reproducible (fixed mtime + `gzip -9n`; two consecutive builds give the same md5) |
| static self-checks | ✅ bootimg re-parse, kernel/DTB round-trip, ramdisk gzip+cpio re-unpack, 0 missing ELF dependencies, image < partition with > 2 MiB headroom; host suites: `test-wifi.sh` **33/33**, `test-runtime.sh` **23/23**, `test-ssh.sh` 17/17 (SKIP-aware), `test-build-script.sh` 6/6, `build-nura-recovery.sh --selftest` 12/12, `remote/selftest.sh` 72/72; `selftest-host.sh` passes 49/49 on the current firmware-free image (the two former stale assertions — misc `<dev>/sda9` path and in-ramdisk `mba.mbn` — were fixed in the 2026-12-17 review); `VERIFY_PROFILE=nura verify-recovery.sh --skip-device --image <image>` = **PASS=14 WARN=0 FAIL=0 SKIP=1** (requires the original backup for `backup-exists`) |
| real-device boot | ✅ Nura recovery really boots from the recovery slot; fbcon auto-unbound, touch (Synaptics S3330) works |
| network | ✅ boot-time Wi-Fi association succeeds (built-in open SSIDs or a saved profile), static IP online, default route/DNS work; **R28/R30 connect model**: same SSID → immediate ok (no scan/supplicant change/reboot); different SSID → validate (reject control chars) + stage profile + misc `boot-recovery` + commit profile + `reboot -f`, next boot associates once (home SSIDs static `.240`, other APs DHCP→static). **New image `8d84dabb…` (source `cc56846`) verified on device**: same-SSID immediate success, 2.4G↔5G saved profile + reboot (`.240`/ONLINE, no firmware crash), `wifi-disconnect`, bad-profile `.bad` + BCB + reboot → default config once; old image `7a468df2…` and new image 180 s fallback to Android |
| Wi-Fi supervision (R27/R28/R30) | ✅ real online check (`wlan0 associated + usable IPv4 + sshd`, or `ONLINE` marker); stale IPv4 on an unassociated interface is flushed; 60 s retry uses wall-clock elapsed and only `reassociate`s a live supplicant (or starts it once if absent; **never** enable/select/terminate/kill/restart); bad saved profile → `.bad` quarantine + BCB + reboot → next boot associates once with the default config (no in-place supplicant restart); 180 s clears BCB + `reboot -f` to Android (measured ~237 s on the new image); 240 s boot watchdog remains as fallback; host tests `test-runtime.sh` 23/23 |
| SSH | ✅ dropbear on 22/2222, passwordless root public-key login; logs, screenshots and file transfers work remotely (verified on device) |
| SSH 6-digit code / parallel sessions (R19) | ✅ random 6-digit login code per boot (random salt written to `/etc/shadow`, valid for this boot only), both public-key and password channels; dropbear fork-per-connection supports parallel sessions, `tools/remote/ssh-parallel.sh` runs commands on multiple targets concurrently; host unit tests `test-ssh.sh` (17 cases; dependency-gated cases report `SKIP`, not `PASS` — 17/17 with image busybox + openssl, 16 PASS + 1 SKIP without qemu), `test-ssh-parallel.sh` 13/13, dropbear password-auth E2E passes inside the qemu image |
| GUI | ✅ Android 10 / Material Design 2 style touch GUI (diagnostics/image/flash/rollback/settings/Wi-Fi screens, host screenshots + qemu consistency checks); R22 review fixes: unified flash-status keys, non-blocking ctl polling (worst poll 1718 ms → 1 ms), flash-cancel state, reboot-to-Recovery misc resolution, touch-fd cleanup; **R28/R30**: `wifi-connect|ok|reboot=1` keeps the connecting spinner until the reboot (no status poll), the new GUI then shows the actual network; `wifi-disconnect` also reboots; launcher resolves `NETREC_TOUCH=/dev/input/...` under `NETREC_DEV_ROOT` (`gui/scripts/netrec-gui.sh` = `tools/nura/netrec-gui.sh`); host tests launcher **37/37**, `probe` **30 PASS**, `shell-probe` **226 checks**, `ctl-test` 11+26+71; R28/R30 GUI binary = 2,022,560 B, md5 `af1c4591b7f5141ee3d2b894c7c58f19`, embedded in the new image and running on device (R30 changed no GUI C source); remaining P2-1 (`state=rebooting`/no host C unit test) and P2-7 (`|` escaping needs symmetric GUI parsing) |
| rollback safety net | ✅ `/init` supervision clears the misc BCB and `reboot -f`s back to Android if not online within 180 s (R27/R28; verified on old image `7a468df2…` and on the new image, measured ~237 s), with the in-image boot watchdog at 240 s (`NETREC_TIMEOUT=240`) as fallback; online = `ONLINE` marker or wlan0 associated + usable IPv4 + sshd; `tools/flash-recovery.sh` and `tools/remote/flash-partition.sh` default to dry-run and require `--execute` plus a partition backup + read-back verification before writing; `tools/verify-recovery.sh` is read-only verification (no `--execute`) and supports `VERIFY_PROFILE=nura` (R27; host-only PASS=14 WARN=0 FAIL=0 SKIP=1) |
| remote flashing end-to-end | 🟡 `tools/remote/**` is ready (file transfer/verification/partition discovery/read-back/auto rollback, 72 offline test cases after the R24 review fixes: `--dry-run` exclusivity, backup truncation checks, streamed dd failure propagation, dd-output fixtures, override-conflict rejection); a full real-ROM flash flow had not been executed at snapshot time |
| GUI flash-page on-device integration | 🟡 some screens are verified with host mocks/screenshots only; on-device end-to-end is still to be done |

> Note: the R19 6-digit code is a **temporary convenience credential** (LAN only, 1e6
> space, no rate limit, rotates every boot); the public key remains the strong channel.
> Since R23 the build writes **no fixed fallback password** (`/etc/shadow` gets `root:*`),
> and `netrec-ssh.sh` writes the random code's hash at boot; a build without `--pubkey`
> is still usable via the per-boot code only. Design details and host-side
> login usage: [docs/ssh-auth.md](docs/ssh-auth.md).

## 4. Build prerequisites (all user-supplied; the repository ships no third-party binaries/images)

### 4.1 Nura recovery image

`tools/build-nura-recovery.sh` needs the following build inputs, supplied by the user
(cached in the `--src` directory, e.g. `$HOME/mi6-src`, not in git):

| Input | Description |
|---|---|
| `linux-postmarketos-qcom-msm8998-6.0-r3.apk` | Nura (formerly postmarketOS) v26.06 aarch64, with the sagit kernel/DTB/modules |
| `firmware-xiaomi-sagit-1-r2.apk` | Nura firmware package: `mba.mbn`, `wlanmdsp.mbn`, `modemuw.jsn`, ath10k board/api small files |
| `pd-mapper-1.1-r0.apk`, `qcom-diag-0_git20250324-r1.apk`, `apk.static` | userspace modem/QRTR toolchain and the static apk parser |
| Alpine v3.24 repositories (main/community) | busybox-static, kmod, e2fsprogs, dosfstools, wpa_supplicant, iw, dropbear, qrtr, rmtfs, tqftpserv, etc. |
| **(recommended) original device backup** | stock `recovery.img` / `boot.img` for pre-flash baseline verification and rollback; stock `modem.img` for the split-firmware audit (optional `--modem-img`) and runtime firmware staging |

Host tools: required by the build's preflight — `python3`, `tar`, `gzip`, `cpio`, `find`,
`sort`, `xz`, `kmod` (`depmod`), `qemu-aarch64-static`; `curl` is used automatically only
when build inputs are not cached and must be downloaded; `git` (version/dirty metadata in
the build report — optional, the build also works without it), `ssh-keygen` (key
fingerprint) and `7z` (only with `--modem-img`) are optional. There is no build-time
password hash to compute (R23: `/etc/shadow` is written as `root:*`). Standard coreutils
(`md5sum`, `sha256sum`, `stat`, `awk`, `sed`) are assumed.
**No root, no pmbootstrap, no privileges beyond network access are needed.**

Usage (pure host, no phone involved):

```sh
./tools/build-nura-recovery.sh --src ~/mi6-src          # default $SRC=$HOME/mi6-src
# common options:
#   --out DIR            output directory (default artifacts/nura/)
#   --work DIR           work dir (default <src>/r13/build; derived after --src)
#   --cache DIR          cache dir (default <src>/r13/cache; derived after --src)
#   --pubkey FILE        SSH public key written to authorized_keys in the image (optional)
#   --modem-img FILE     additionally run the stock modem split-firmware audit
#   --rebuild-rootfs     drop the cache and reinstall the Alpine user space
#   --no-reproducible    disable byte-for-byte reproducibility
#   --selftest           run build-script host self-checks only (no image build)
# environment:
#   NETREC_GUI_BIN=FILE  use this aarch64 netrec-gui binary (default tools/nura/netrec-gui;
#                        a clean public clone has no binary, so build it via gui/build.sh
#                        aarch64 and copy it there, or point NETREC_GUI_BIN at it)
```

The build outputs `artifacts/nura/netrec-nura.img` plus `.md5/.sha256/.info.txt/.build.json/...`;
none of these artifacts are committed (already excluded by `.gitignore`).

### 4.2 Touch GUI (host / aarch64 cross build)

```sh
cd gui
./tools/fetch-vendor.sh      # first run: fetch LVGL 8.3.11, lv_font_conv, Noto CJK fonts,
                             # Material Icons, Alpine aarch64 sysroot, lld (not in git)
./build.sh host              # -> bin/netrec-gui-host (gcc + SDL2)
./build.sh shots             # 14 screen screenshots (optional, needs ffmpeg for the contact sheet)
./build.sh aarch64           # -> bin/netrec-gui-aarch64 (clang + static musl)
./build.sh test              # launcher touch-detection test (37 cases)
./build.sh probe             # UI click-path smoke test (30 PASS)
./build.sh shell-probe       # backend_shell Wi-Fi/flash protocol + non-blocking tests (226 checks)
./build.sh ctl-test          # R22: flash/ctl fixtures + two ctl host tests only
```

- host dependencies: `gcc`, `pkg-config`, SDL2 development package.
- aarch64 dependencies: `clang` + Alpine v3.24 musl sysroot (downloaded by `fetch-vendor.sh`).
- The aarch64 binary is ~2.02 MB: **R28/R30 build = 2,022,560 B, md5
  `af1c4591b7f5141ee3d2b894c7c58f19`** (R22 was 2,022,496 B / md5
  `30fe73d514b33bca7ccd7c75f18b34a6`); copy it to `tools/nura/netrec-gui` or point
  `NETREC_GUI_BIN` at it. The public repo does not ship the binary; the latest image
  artifact (`8d84dabb…`, source `cc56846`) already embeds this R28/R30 binary (see
  [docs/wifi-gui.md](docs/wifi-gui.md) §10.4).
- fonts: `gui/src/font/*.c` are C arrays generated by `gui/tools/gen-fonts.sh` from
  Noto Sans CJK / Material Icons (~5.8 MB, committed; R22 subset 286 CJK chars; license in
  [gui/src/font/README.md](gui/src/font/README.md)); re-run `gen-fonts.sh` after changing
  the UI strings.

### 4.3 Flashing prerequisites

- the phone is in Android, Wi-Fi adb is online, and a **full partition backup** has been
  taken (at least `recovery`/`boot`);
- or the SSH channel of an already-booted Nura recovery is available;
- `tools/flash-recovery.sh`, `tools/recover-orig.sh` and `tools/remote/flash-partition.sh`
  **default to dry-run**; only an explicit `--execute` (plus confirmation / `--yes`) writes
  the `recovery` partition. `tools/remote/flash-partition.sh` also accepts an explicit
  `--dry-run` (equivalent to the default); combining `--dry-run` with `--execute` is
  rejected as a usage error (exit 2).
- `tools/verify-recovery.sh` is a **read-only** verification tool: it has no `--execute`
  switch and never writes to any partition.

## 5. Quick start (pure host, no phone touched)

```sh
# 0) overview
git ls-files | wc -l

# 1) build the recovery image (needs the inputs from 4.1; run static checks first, no flashing)
./tools/build-nura-recovery.sh --src ~/mi6-src
VERIFY_PROFILE=nura ./tools/verify-recovery.sh --skip-device --image artifacts/nura/netrec-nura.img

# 2) GUI host demo and screenshots
cd gui && ./tools/fetch-vendor.sh && ./build.sh host && ./build.sh shots

# 3) host-side unit tests (no phone attached)
./tools/nura/selftest-host.sh                 # needs a built image (49/49 on the current firmware-free image)
./tools/nura/tests/test-wifi.sh               # R17/R28/R30 Wi-Fi backend/ctl protocol (33 cases)
./tools/nura/tests/test-ssh.sh                # R19 6-digit code/sshd/shadow/status unit tests (SKIP ≠ PASS)
./tools/nura/tests/test-runtime.sh            # R27/R28/R30: online check/supervision/fallback/saved-profile (23 cases)
./tools/nura/tests/test-build-script.sh       # R23: cold-cache fixture build, preflight, git-safe metadata (6 cases)
./tools/build-nura-recovery.sh --selftest     # R23: build-script host self-checks only (12 checks, no build)
./tools/remote/selftest.sh                    # remote flashing tools offline self-test (fake device, 72 cases)
./tools/remote/test-ssh-parallel.sh           # R19 parallel-session tool unit tests (13 cases)
# GUI: from gui/ (after fetch-vendor.sh): ./build.sh test (37), probe (30 PASS), shell-probe (226)
# verify nura image structure host-only: VERIFY_PROFILE=nura ./tools/verify-recovery.sh --skip-device --image <image>
#   -> PASS=14 WARN=0 FAIL=0 SKIP=1 (needs the original backup for backup-exists)
```

## 6. Flashing and rollback (high risk — read the docs before acting)

```sh
# read-only verification (never writes; no --execute switch)
./tools/verify-recovery.sh --image artifacts/nura/netrec-nura.img
# flash-recovery dry-run (default; only --execute writes, after staging a backup)
./tools/flash-recovery.sh --image artifacts/nura/netrec-nura.img

# only after confirming, actually write (the original partition is staged as a backup first, md5 read back afterwards)
./tools/flash-recovery.sh --image artifacts/nura/netrec-nura.img --execute --yes

# remote (phone already in Nura recovery, SSH reachable):
./tools/remote/put-file.sh --file artifacts/nura/netrec-nura.img
# flash-partition.sh: default dry-run; explicit --dry-run is equivalent;
# combining --dry-run and --execute is rejected (exit 2)
./tools/remote/flash-partition.sh --partition recovery \
    --image /cache/images/netrec-nura.img --dry-run
```

Rollback and flashing safety rules: [docs/flash-rollback.md](docs/flash-rollback.md);
remote toolchain design: [docs/recovery-workflow.md](docs/recovery-workflow.md).

```sh
# SSH usage once recovery is online (public key, or the R19 per-boot 6-digit login code)
ssh -i ~/.ssh/id_ed25519 root@192.168.2.240 'netrec-ctl status | grep -E "ssh_up|SSH_CODE"'
./tools/remote/ssh-parallel.sh --cmd 'netrec-ctl status | head -3'   # parallel fan-out
# 6-digit-code password login (the host needs sshpass; get the code from the phone
# screen/log or from /cache/nura-ssh-code.txt):
#   SSHPASS=<code> sshpass -e ssh -o PubkeyAuthentication=no root@192.168.2.240
```

## 7. Directory structure

```
.
├── README.md                  # this file (English, default)
├── README.zh-CN.md            # Chinese translation
├── DESCRIPTION.txt            # one-line GitHub repository description
├── AUDIT.md                   # R20 public-export audit (removal list/sensitive-item re-check/build prerequisites; review-fix counts)
├── LICENSE                    # MIT
├── docs/                      # design and engineering notes (sanitized)
│   ├── nura-recovery.md       #   Nura recovery image: composition/build/device verification
│   ├── ssh-auth.md            #   SSH auth: R19 6-digit code/public key/parallel sessions
│   ├── recovery-integration.md#   hybrid route and recovery integration
│   ├── recovery-workflow.md   #   remote toolchain and end-to-end flow
│   ├── flash-rollback.md      #   flash/rollback safety
│   ├── wifi-*.md              #   Wi-Fi stack, loading, GUI protocol
│   ├── gui-design.md          #   touch GUI design and build
│   ├── build-pipeline.md      #   bootimg/cpio/injection pipeline
│   ├── mainline-*.md          #   mainline kernel/distro route research
│   └── ...
├── gui/                       # LVGL 8.3 touch GUI (C)
│   ├── build.sh, Makefile, lv_conf.h
│   ├── include/, src/         #   UI / backend(shell/mock) / platform(fbdev/SDL/dummy)
│   ├── src/font/              #   generated CJK/icon font C arrays (OFL/Apache-derived)
│   ├── scripts/               #   netrec-ctl.sh (the GUI's only command interface to the system), netrec-gui.sh
│   ├── tests/                 #   host tests
│   └── tools/                 #   fetch-vendor.sh / gen-fonts.sh / icon and glyph extraction
└── tools/
    ├── build-nura-recovery.sh # Nura recovery image build
    ├── bootimg.py, cpio_newc.py, inject-netrec.py, prepare-payload.py
    ├── flash-recovery.sh, verify-recovery.sh, recover-orig.sh, nura-test.sh
    ├── nura/                  #   in-image init and netrec-* scripts (incl. netrec-ssh.sh), ctl, host self-tests
    └── remote/                #   SSH/HTTP transfer, partition flashing, log collection, dev loop, ssh-parallel
```

## 8. Documentation index

- Device and routes: [docs/recon-device.md](docs/recon-device.md), [docs/decisions.md](docs/decisions.md),
  [docs/distro-recovery.md](docs/distro-recovery.md), [docs/mainline-linux.md](docs/mainline-linux.md)
- Nura recovery: [docs/nura-recovery.md](docs/nura-recovery.md), [docs/nura-boot-audit.md](docs/nura-boot-audit.md),
  [docs/nura-preaudit.md](docs/nura-preaudit.md)
- Network stack: [docs/wifi-stack.md](docs/wifi-stack.md), [docs/wifi-loading.md](docs/wifi-loading.md),
  [docs/modem-chain.md](docs/modem-chain.md) (modem/PIL boot)
- GUI: [docs/gui-design.md](docs/gui-design.md), [docs/wifi-gui.md](docs/wifi-gui.md),
  [gui/README.md](gui/README.md)
- SSH: [docs/ssh-auth.md](docs/ssh-auth.md) (R19 6-digit random login code/public key/parallel sessions)
- Safety and incidents: [docs/flash-rollback.md](docs/flash-rollback.md),
  [docs/incident-wlan-wedge.md](docs/incident-wlan-wedge.md), [docs/rescue-channel.md](docs/rescue-channel.md)
- Review fixes: [§10 2026-12-17 review fixes](#10-2026-12-17-review-fixes), [AUDIT.md](AUDIT.md)

> `docs/` are engineering notes from development (R1–R19) and still reference the
> unpublished `recon/` evidence book and local `artifacts/` outputs; those internal
> materials are **not published** in this repository and the references are kept for
> historical traceability only.

## 9. Known limitations and disclaimer

- **Own devices only**: this project was developed for the author's own Mi 6; flashing a
  recovery/partition is a high-risk operation that can brick the phone or lose data.
  Take a full-device backup first, confirm that you can roll back, and proceed at your own
  risk.
- Public vulnerability information such as CVE-2019-2215 is used only for on-site
  debugging of owned devices and compliant security research; the repository provides no
  exploit binary and does not encourage use against unauthorized devices.
- The image/tools are verified under the "stock firmware + specific partition layout"
  combination; switching ROM, kernel or device model is not guaranteed to work.
- Configurations such as the open network are only suitable for a trusted LAN; adapt
  `tools/nura/etc/netrec/*.conf` to your own network and provide your own public key at
  build time (without a public key, access relies on the per-boot 6-digit code).
- Early panics have no automatic recovery channel (a manual long-press of the power
  button is needed to return to Android); some GUI screens are still verified mainly with
  host mocks; Wi-Fi stability under heavy traffic has known community reports, so start
  with small files on first use.
- **Runtime Wi-Fi switching crashes the WCN3990/ath10k firmware (verified on device,
  2026-12-17)**: killing/restarting `wpa_supplicant`, dynamic `wpa_cli
  add_network/select_network`, or `ip link set wlan0 down` produce `ath10k_snoc:
  firmware crashed!` and WMI `-108`. R28/R30 therefore never switch networks or restart a
  live supplicant at runtime: same-SSID `wifi-connect` returns immediately; a different
  SSID stages a profile, sets the misc `boot-recovery` BCB and reboots recovery
  (`ok|reboot=1`); `wifi-disconnect` writes the BCB, deletes the profile and reboots. The
  60 s supervision retry on a live supplicant only sends `reassociate` (never
  enable/select/terminate/kill/restart; a missing supplicant is started once). Expect
  ~1 minute of SSH downtime per network change; the GUI keeps its “connecting” state
  across the reboot and shows the actual network afterwards. A wrong PSK or unreachable
  SSID is **not** rejected synchronously: the next boot's saved profile times out
  (~20 s), is quarantined as `.bad`, writes the boot-recovery BCB and reboots; the
  following boot associates once with the built-in open SSID, and if that also fails the
  60 s non-destructive retry / 180 s Android fallback apply. WPA3 is written as
  `key_mgmt=SAE` + `ieee80211w=2` (WPA2/WPA3 as `WPA-PSK SAE` + `ieee80211w=1`) but is
  **experimental / not verified against a real AP**; WEP remains best-effort.
  `netrec_misc_dev()` last-resort fallback is only size-checked (4 MiB); uniqueness
  semantics cover the standard paths and cache-LUN/sysfs scan. See
  [docs/wifi-gui.md](docs/wifi-gui.md) §8 and §10.
- The public repository ships **no recovery image, no GUI binary and no `recon/`**. The
  latest image artifact (source `cc56846`, **17,960,960 B**, md5
  `8d84dabb7c0789837a1e0135907b5e08`) embeds the R28/R30 GUI binary (`af1c4591…`,
  2,022,560 B) and was device-verified on 2026-12-17; neither artifact is committed.
- GUI/backend follow-ups (P2-1/P2-7): the GUI keeps `state=connecting` + `reboot=1`
  (no `state=rebooting` field and no host C unit test; R30 did not rebuild the GUI), and
  the `|` line protocol still requires symmetric GUI-side parsing/escaping if an SSID
  contains `|`.
- The R19 6-digit login code has limited strength (1e6 space, dropbear has no rate
  limiting); use it on a trusted LAN only. Prefer the public key and return to Android
  when done (the code changes on the next boot).
- The Wi-Fi control line protocol (`netrec-ctl.sh wifi-scan` / `wifi-status` / `wifi-connect`)
  is `|`-delimited **without escaping**: an SSID containing `|` (or a tab) misaligns the
  fields and is unsupported (rare in practice). State files remain `key=value`. See
  [docs/wifi-gui.md](docs/wifi-gui.md) §8.7.

## 10. 2026-12-17 review fixes and R27/R28/R30 follow-up

Fixes for the external code review (`netrec-review.md`, 2026-12-17). Code/script fixes were
implemented in the private source repo by R22 (GUI/ctl), R23 (runtime/build) and R24
(remote/flash), committed there as `90cf654`, and are synced into this public repo by the
source-sync commit; documentation and tool fixes are in the three `docs:` commits (R25).
The later **R27/R28 Wi-Fi recovery work** (source commits `30de8bf` and `74ee457`) is synced
in R29 (`8e01c2b`), and **R30** (source `d587983` R30 fixes + `cc56846` GUI binary/docs
metadata) is synced in the R30 sync commit **`422291b`**, with docs/README/AUDIT updated in
the docs commit (HEAD). See §10.1 for the consolidated R27/R28/R30 summary.

> Commit references: R25 docs/README commits = the three `docs:` commits after `0176249`
> (`9472dfd`, `0d2feb4`, `08747f6`); source-sync / review-fix commit = **`7db0159`**
> (source repo R22–R25 fixes = `90cf654`; the final commit only records this SHA so it stays
> reachable in history). R29 source-sync commit = **`8e01c2b`** (source `30de8bf` +
> `74ee457`; 25 files: 21 modified + 4 new test fixtures). R30 source-sync commit =
> **`422291b`** (6 modified files + new `tests/fixtures/bin/sync`; R30 source
> `d587983`/`cc56846`); R29/R30 docs commit = HEAD. File lists below identify every touched
> path; file counts in [AUDIT.md](AUDIT.md) are current for this commit (`190` files /
> `11` commits).

### P0

| # | Issue | Fix | Main files |
|---|---|---|---|
| P0-1 | GUI flash page parsed `flash_*` keys while `flash-status` emitted `state=/percent=/...` (zero intersection) | keys unified on the ctl names (`state/percent/written/total/speed/image/dryrun/message/error`; C keeps `flash_*` aliases); fixture tests built from real ctl output; `shell-probe` now runs 226 checks (incl. shell+flash ctl host tests), new `./build.sh ctl-test` | `gui/src/backend_shell.c`, `gui/src/*`, `tools/nura/gui-netrec-ctl.sh`, `gui/scripts/netrec-ctl.sh`, `gui/tests/**` |
| P0-2 | GUI Wi-Fi connect never wrote `ONLINE` → watchdog `reboot -f` killed SSH | connect worker calls `mark_online`; watchdog treats online as `ONLINE` file **or** (`ip_any_assigned && ssh_listening`) | `tools/nura/netrec-wifi.sh`, `tools/nura/netrec-watchdog.sh`, `tools/nura/tests/**` |
| P0-3 | `flash-partition.sh` "abort" used `rc_bad` (did not stop); FAIL still exit 0; `NETREC_DEV_*` overrides could alias partitions | abort branch uses `rc_die` (which no longer appends the exit code to the ERROR text); FAIL makes the script exit non-zero; conflicting/overlapping device overrides are rejected | `tools/remote/flash-partition.sh`, `tools/remote/remote-common.sh`, `tools/remote/selftest.sh` |

### P1

| # | Issue | Fix | Main files |
|---|---|---|---|
| P1-4 | `msg()` wrote to stdout and polluted `$(find_or_fetch ...)` capture | build/download messages go to stderr | `tools/build-nura-recovery.sh` |
| P1-5 | deleted `tools/nura/netrec-gui` was a hard dependency but not in preflight | preflight checks the GUI binary with an actionable message (build via `gui/build.sh aarch64` or set `NETREC_GUI_BIN`); `NETREC_GUI_BIN` override | `tools/build-nura-recovery.sh` |
| P1-6 | no pubkey → `authorized_keys` not created but listed as required | always create `authorized_keys` (0600, may be empty); warn text matches per-boot code + optional pubkey; fixed build-time password removed (`/etc/shadow` = `root:*`; random code hash written at boot) | `tools/build-nura-recovery.sh`, `tools/nura/netrec-ssh.sh` |
| P1-7 | `GIT_DIRTY=$(... \| wc -l \|\| echo "?")` gave `"0\n?"` under `pipefail` when git is missing | explicit if/else numeric fallback for `GIT_REV`/`GIT_DIRTY`; no git still builds | `tools/build-nura-recovery.sh` |
| P1-8 | `FLASH_CANCEL` did not update `st->flash` | cancel updates state (idle/cancelled), clears error, refreshes UI; flash page shows a 「已中止」 (cancelled) state | `gui/src/backend_shell.c`, `gui/tests/**` |
| P1-9 | streaming remote write ended with `; sync`, hiding dd failure | command chain propagates dd failure (`&& sync && flush`) | `tools/remote/remote-common.sh` |
| P1-10 | `flash-recovery.sh` only accepted BSD dd `N bytes transferred`; Android toybox prints `N bytes (…) copied` | both formats accepted (plus records fallback); md5 remains the primary verdict | `tools/flash-recovery.sh` |
| P1-11 | rollback read-back compared only `DEV_BACKUP_SIZE`, not partition size | backup size/md5 must equal the target partition before write-back; read-back compared to partition size | `tools/remote/flash-partition.sh` |
| P1-12 | `netrec_cmd_capture` ignored child exit code; overflow SIGKILL returned success | returns real exit status / explicit timeout-overflow errors; callers display failures | `gui/src/backend_util.c`, `gui/src/backend_shell.c` |
| P1-13 | GUI main thread ran ctl calls synchronously (up to ~18 s freeze) | ctl calls made non-blocking/polled with bounded timeouts; measured worst single poll 1718 ms → 1 ms with slow fixture | `gui/src/backend_shell.c`, `gui/src/*` |
| P1-14 | "Reboot to Recovery" read `MISC_PART` while config defines `MISC_PART_DEV`; no by-name misc | resolves `DEV_MISC` → `MISC_PART_DEV` → `MISC_PART` → scan fallback; validates BCB write/read-back | `tools/nura/gui-netrec-ctl.sh`, `gui/scripts/netrec-ctl.sh`, tests |
| P1-15 | bad saved Wi-Fi profile never fell back, permanently breaking boot networking | saved-profile failure falls back to built-in `wpa_supplicant.conf`; failures logged, no loop | `tools/nura/netrec-net.sh`, `tools/nura/tests/**` |
| P1-16 | touch-probe failure leaked fd and logged "running without touch" | failure path closes fd, sets `ts_fd=-1`, accurate warning | `gui/src/platform/platform_fbdev.c` |
| P1-17 | docs/examples used `--dry-run` but `flash-partition.sh` rejected it | script accepts explicit `--dry-run` (default is dry-run; `--dry-run` + `--execute` = usage error, exit 2); docs updated | `tools/remote/flash-partition.sh`, `docs/recovery-workflow.md`, `README*.md` |
| P1-18 | README/AUDIT described `verify-recovery.sh` as dry-run + `--execute` | corrected: `verify-recovery.sh` is read-only with no `--execute`; `flash-recovery.sh` / `recover-orig.sh` / `flash-partition.sh` are dry-run by default and write only with `--execute` | `README.md`, `README.zh-CN.md`, `AUDIT.md`, `docs/recovery-workflow.md`, `docs/flash-rollback.md` |
| P1-19 | AUDIT claimed 2 commits / 143 files | updated to the current real counts (3 commits / 145 files before the review-fix commit) + live verification commands; counts grow with review-fix commits | `AUDIT.md` |
| P1-20 | host tool list omitted `xz` | `xz` added and the full `need_cmd` set + optional `curl`/`git`/`openssl`/`ssh-keygen`/`7z` documented | `README.md`, `README.zh-CN.md`, `AUDIT.md`, `docs/nura-recovery.md`, source `README.md` |

### P2

| # | Issue | Fix | Main files |
|---|---|---|---|
| P2-1 | `inject-netrec.py --pad` always failed verification; `--no-verify` was dead | `--pad`: verification requires image == partition size and an all-zero tail; `--verify` accepts zero-padded images; `--no-verify` really skips verification (report records `verify.skipped`); docs updated | `tools/inject-netrec.py`, `docs/build-pipeline.md` |
| P2-2 | `test-ssh.sh` counted SKIP as PASS | `SKIP` tracked separately (not PASS); exit code determined only by FAIL; docs updated | `tools/nura/tests/test-ssh.sh`, `docs/ssh-auth.md` |
| P2-3 | `gui/README.md` aarch64 size stale (1.79 MB) | updated to ~2.02 MB (R22 rebuild: 2,022,496 B, md5 `30fe73d514b33bca7ccd7c75f18b34a6`; verify with `ls -l`) | `gui/README.md`, `docs/nura-recovery.md` |
| P2-4 | Wi-Fi `\|` line protocol unescaped | documented as a known limitation (protocol unchanged); README + wifi-gui docs | `README.md`, `README.zh-CN.md`, `docs/wifi-gui.md`, `gui/README.md` |
| P2-5 | `NETREC_TIMEOUT` inconsistent (conf 240 / common 150 / docs 150) | unified to **240** (conf, common default, watchdog comment/log, build report) and docs updated | `tools/nura/etc/netrec/netrec.conf`, `tools/nura/netrec-common.sh`, `tools/nura/netrec-watchdog.sh`, `tools/build-nura-recovery.sh`, README/docs |
| P2-6 | `--src` did not move `WORK`/`CACHE` | `WORK`/`CACHE` derived after argument parsing (`--work`/`--cache`/`$WORK`/`$CACHE` still take precedence); `--selftest` added for host-only build-script checks; usage/`--help` now prints the header only | `tools/build-nura-recovery.sh` |
| P2-7 | bashism `${NETREC_SSH_PORTS// / or }` in a POSIX-claimed script | replaced with POSIX shell | `tools/nura/netrec-net.sh` |
| P2-8 | self-copy `memcpy(dst, src, n)` when SSID empty | self-copy guarded | `gui/src/backend_shell.c` |
| P2-9 | capture buffer overflow SIGKILLed children and returned success | explicit overflow error returned to callers | `gui/src/backend_util.c` |
| P2-10 | `selftest-host.sh` `sh -n` list incomplete; no build-time syntax gate | selftest syntax list completed; build-time `sh -n` gate added; new host suites `test-runtime.sh` (15) and `test-build-script.sh` (6) cover the R23 runtime/build fixes; the two stale `selftest-host.sh` assertions were also fixed (now 49/49) | `tools/remote/selftest.sh`, `tools/build-nura-recovery.sh`, `tools/nura/tests/test-runtime.sh`, `tools/nura/tests/test-build-script.sh` |

Not changed by design: the Wi-Fi line protocol itself (documented limitation), and the
external behaviour of the `--execute`-guarded flashing flows.

### 10.1 R27/R28/R30 follow-up: Wi-Fi recovery hardening and reboot-based connect (2026-12-17)

Synced from source `30de8bf` (R27), `74ee457` (R28) and `d587983`/`cc56846` (R30);
device-verified facts and remaining limits are listed in
[docs/wifi-gui.md](docs/wifi-gui.md) §10 and [docs/nura-recovery.md](docs/nura-recovery.md) §13.

| Area | Change | Main files |
|---|---|---|
| Real online check + `/init` supervision (R27/R28/R30) | online = `wlan0 associated + usable IPv4 + sshd` (or `ONLINE` marker); stale IPv4 on an unassociated interface is flushed; 60 s retry uses wall-clock elapsed and a live supplicant only gets `reassociate` (R30: never `enable_network`/`select_network`/terminate/kill/restart); absent supplicant is started once; 180 s clears misc BCB + `reboot -f`; 240 s boot watchdog remains | `tools/nura/netrec-common.sh`, `tools/nura/init`, `tools/nura/netrec-watchdog.sh`, `tools/nura/netrec-net.sh`, `tools/nura/tests/test-runtime.sh` |
| Reboot-based `wifi-connect` (R28/R30) | same SSID → immediate `ok|ssid=...|ip=...` (no scan/supplicant change/reboot); different SSID → validate input (CR/LF/control chars → `bad-ssid`/`bad-psk`), stage 0600 profile, write misc `boot-recovery` BCB, then commit `/cache/nura-wifi.conf`, `sync`, `reboot -f` → `ok|reboot=1`; BCB failure keeps old profile (`misc-write-failed`); reboot failure → `error=reboot-failed` + `state=failed`; WPA3=`SAE`+`ieee80211w=2`, WPA2/WPA3=`WPA-PSK SAE`+`ieee80211w=1`; comments never interpolate raw SSID; no runtime worker/add_network/select_network | `tools/nura/netrec-wifi.sh`, `tools/nura/gui-netrec-ctl.sh`, `gui/scripts/netrec-ctl.sh`, `tools/nura/tests/test-wifi.sh`, fixtures |
| Boot association once + saved-profile policy (R28/R30) | `netrec-net.sh` uses saved profile once; `NETREC_STATIC_SSIDS` home SSIDs get static `.240`; other APs DHCP→static; bad saved profile is quarantined `.bad`, writes `boot-recovery` BCB and reboots (no terminate/restart of a live supplicant); next boot has no saved profile and associates once with the built-in config; if BCB/reboot fails, supplicant stays untouched and 180 s fallback continues; `wifi default` skips saved profile (60 s retry) | `tools/nura/netrec-net.sh`, `tools/nura/netrec-common.sh`, fixtures/tests |
| `wifi-disconnect` (R28/R30) | writes/validates misc `boot-recovery` BCB first, then removes saved profile (+ `.bad`) and flushes IPv4/routes, `reboot -f`, prints `wifi-disconnect|ok|reboot=1`; `misc-write-failed` keeps profile/IP; `reboot-failed` → `state=failed` | `tools/nura/netrec-wifi.sh`, ctl scripts, tests |
| Safe misc/profile parsing (R30) | `netrec_misc_dev()` no longer sources `/run/netrec.devs`: sed/whitelist parsing, path validation, 4 MiB (8192-sector) check for every candidate including fallback; watchdog/net scripts stop sourcing devs file; profile staging order and disconnect BCB-first ordering | `tools/nura/netrec-common.sh`, `tools/nura/netrec-net.sh`, `tools/nura/netrec-watchdog.sh`, `tools/nura/netrec-wifi.sh`, `tools/nura/tests/test-wifi.sh` |
| GUI + launcher (R28; R30 unchanged) | `backend_shell.c` keeps `NETREC_WIFI_CONNECTING` on `reboot=1` (no status poll), new GUI shows actual network after reboot; launcher resolves `NETREC_TOUCH=/dev/input/...` under `NETREC_DEV_ROOT`; both launcher copies stay byte-identical; ctl `wifi-connect`/`wifi-disconnect` are pass-through; R28/R30 binary (`af1c4591…`, 2,022,560 B) is embedded in the new image and runs on device; P2-1 (`state=rebooting`/no C unit test) and P2-7 (`|` escaping GUI parser) remain pending | `gui/src/backend_shell.c`, `gui/scripts/netrec-gui.sh`, `tools/nura/netrec-gui.sh`, `gui/scripts/netrec-ctl.sh`, `tools/nura/gui-netrec-ctl.sh`, `docs/wifi-gui.md`, `docs/gui-design.md` |
| `verify-recovery` nura profile (R27) | `VERIFY_PROFILE=nura`: mainline 6.0 kernel checks; pre-write state / header differing from stock backup is WARN, not FAIL, and the device header is compared with the candidate image header; `flash-recovery.sh` auto-selects `nura` for `*nura*` images | `tools/verify-recovery.sh`, `tools/flash-recovery.sh` |
| Build report online definition (R27) | `runtime.online` now says `ONLINE marker ... or (wlan0 associated + usable IPv4 + sshd listening)` | `tools/build-nura-recovery.sh` |

**Verification (host, public tree):** `test-wifi.sh` **33/33**, `test-runtime.sh` **23/23**,
`test-ssh.sh` 17/17 (16 PASS + 1 SKIP without the image busybox), `test-build-script.sh`
6/6, build `--selftest` 12/12, `selftest-host.sh` 49/49, `remote/selftest.sh` 72/72,
`test-ssh-parallel.sh` 13/13, flash dd parse 9/9; GUI launcher 37/37, `probe` 30 PASS,
`shell-probe` 226 PASS; `VERIFY_PROFILE=nura verify-recovery.sh --skip-device --image
<image>` = **PASS=14 WARN=0 FAIL=0 SKIP=1** (with the original backup present).

**Device status (2026-12-17, new image source `cc56846`, 17,960,960 B, md5
`8d84dabb7c0789837a1e0135907b5e08`, GUI `af1c4591…`):** flashed and verified on device —
same-SSID 2.4G connect returned immediately (no reboot); 2.4G→5G and 5G→2.4G succeeded via
saved profile + BCB + reboot (static `.240`, `ONLINE`, no firmware crash); `wifi-disconnect`
deleted the profile and rebooted to the default 2.4G config; a bad saved profile was
quarantined `.bad`, wrote BCB + rebooted, and the next boot associated once with the
default config (no firmware crash); 60 s supervision with a missing supplicant only started
it once / reassociated (logs show no `select`/`enable`); 180 s fallback (measured ~237 s)
cleared the BCB and `reboot -f` back to Android. Only an artificial `killall` test
triggered the expected firmware crash (used to validate the fallback). The GUI binary
running on device is `af1c4591…` (2,022,560 B). Remaining limits: GUI P2-1 (`reboot=1`
transient state / no host C unit test) and P2-7 (`|` protocol escaping needs symmetric GUI
parsing); `netrec_misc_dev` last-resort fallback is only 4 MiB size-checked; WPA3-SAE is
experimental and not verified against a real AP.

---

## 11. License

- Original code and documents in this repository: **MIT License**, see [LICENSE](LICENSE).
- `gui/src/font/*.c` are font data generated by scripts from **Noto Sans CJK**
  (SIL OFL 1.1) and **Material Icons** (Apache License 2.0); the derivative works retain
  the upstream licenses, see [gui/src/font/README.md](gui/src/font/README.md).
- Third-party components downloaded at build time (LVGL, Alpine packages, the Nura/pmOS
  kernel and firmware, etc.) are not distributed with the repository and follow their own
  upstream licenses; external materials referenced in `docs/` are linked.
