# mi6-netrec — USB-less network recovery for the Xiaomi Mi 6 (sagit)

**English** | [简体中文](README.zh-CN.md)

> A recovery solution for a Xiaomi Mi 6 whose **USB data port is completely dead**, so the
> phone can be flashed and rescued without a USB connection to a PC: on boot it brings up
> its own Wi-Fi + SSH + touch GUI, runs entirely in user space in RAM, and can collect
> logs, transfer images, `dd` partitions and roll back partitions from within recovery.

This repository is the **sanitized public export** of R20, delivered as two commits with
no old history (a later docs-only commit adds the bilingual README): initial `2849c68` =
source repo `bb7aa6e` (R18 state); the second commit adds source repo `af3a85a`
(**R19: a random 6-digit SSH login code per boot + parallel sessions + `ssh-parallel.sh`**).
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
auto-unbound) → if not online within 150 s, the watchdog clears the misc BCB and returns
to Android.

## 3. Current status (R20 export: R18 `bb7aa6e` + R19 `af3a85a`, 2026-12-13)

| Item | Status |
|---|---|
| recovery image build | ✅ `tools/build-nura-recovery.sh` reproducible (fixed mtime + `gzip -9n`; two consecutive builds give the same md5) |
| static self-checks | ✅ bootimg re-parse, kernel/DTB round-trip, ramdisk gzip+cpio re-unpack, 0 missing ELF dependencies, image < partition with > 2 MiB headroom, host unit tests (`tools/nura/selftest-host.sh` 46/46) |
| real-device boot | ✅ Nura recovery really boots from the recovery slot; fbcon auto-unbound, touch (Synaptics S3330) works |
| network | ✅ Wi-Fi association succeeds (example open-network config), static IP online, default route/DNS work |
| SSH | ✅ dropbear on 22/2222, passwordless root public-key login; logs, screenshots and file transfers work remotely (verified on device) |
| SSH 6-digit code / parallel sessions (R19) | ✅ random 6-digit login code per boot (random salt written to `/etc/shadow`, valid for this boot only), both public-key and password channels; dropbear fork-per-connection supports parallel sessions, `tools/remote/ssh-parallel.sh` runs commands on multiple targets concurrently; host unit tests `test-ssh.sh` 17/17, `test-ssh-parallel.sh` 13/13, dropbear password-auth E2E passes inside the qemu image |
| GUI | ✅ Android 10 / Material Design 2 style touch GUI (diagnostics/image/flash/rollback/settings screens, host screenshots + qemu consistency checks) |
| rollback safety net | ✅ in-image watchdog clears the misc BCB and `reboot -f`s back to Android if not online within 150 s; flash tools default to dry-run and require a partition backup + read-back verification before writing |
| remote flashing end-to-end | 🟡 `tools/remote/**` is ready (file transfer/verification/partition discovery/read-back/auto rollback, 54 offline test cases); a full real-ROM flash flow had not been executed at snapshot time |
| GUI flash-page on-device integration | 🟡 some screens are verified with host mocks/screenshots only; on-device end-to-end is still to be done |

> Note: the R19 6-digit code is a **temporary convenience credential** (LAN only, 1e6
> space, no rate limit, rotates every boot); the public key remains the strong channel.
> The fallback password hard-coded at image build time (`changeme` in the example scripts)
> is overwritten by the random code hash when R19 boots. Design details and host-side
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

Host tools: `python3`, `tar/gzip/cpio`, `kmod` (`depmod`), `qemu-aarch64-static`,
`openssl`, `ssh-keygen` (optional), `7z` (optional). **No root, no pmbootstrap, no
privileges beyond network access are needed.**

Usage (pure host, no phone involved):

```sh
./tools/build-nura-recovery.sh --src ~/mi6-src          # default $SRC=$HOME/mi6-src
# common options:
#   --out DIR            output directory (default artifacts/nura/)
#   --pubkey FILE        SSH public key written to authorized_keys in the image
#   --modem-img FILE     additionally run the stock modem split-firmware audit
#   --rebuild-rootfs     drop the cache and reinstall the Alpine user space
#   --no-reproducible    disable byte-for-byte reproducibility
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
./build.sh test              # launcher touch-detection test
./build.sh probe             # UI click-path smoke test
./build.sh shell-probe       # backend_shell Wi-Fi protocol/non-blocking test
```

- host dependencies: `gcc`, `pkg-config`, SDL2 development package.
- aarch64 dependencies: `clang` + Alpine v3.24 musl sysroot (downloaded by `fetch-vendor.sh`).
- fonts: `gui/src/font/*.c` are C arrays generated by `gui/tools/gen-fonts.sh` from
  Noto Sans CJK / Material Icons (~5 MB, committed; license in
  [gui/src/font/README.md](gui/src/font/README.md)); re-run `gen-fonts.sh` after changing
  the UI strings.

### 4.3 Flashing prerequisites

- the phone is in Android, Wi-Fi adb is online, and a **full partition backup** has been
  taken (at least `recovery`/`boot`);
- or the SSH channel of an already-booted Nura recovery is available;
- `tools/flash-recovery.sh` / `tools/verify-recovery.sh` **default to dry-run**; only an
  explicit `--execute` (plus confirmation) writes the `recovery` partition;
  `tools/remote/flash-partition.sh` behaves the same.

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
./tools/nura/selftest-host.sh                 # needs a built image
./tools/nura/tests/test-wifi.sh               # Wi-Fi backend/ctl protocol
./tools/remote/selftest.sh                    # remote flashing tools offline self-test (fake device)
./tools/nura/tests/test-ssh.sh                # R19 6-digit code/sshd/shadow/status unit tests
./tools/remote/test-ssh-parallel.sh           # R19 parallel-session tool unit tests
```

## 6. Flashing and rollback (high risk — read the docs before acting)

```sh
# read-only verification (dry-run by default)
./tools/verify-recovery.sh --image artifacts/nura/netrec-nura.img
./tools/flash-recovery.sh --image artifacts/nura/netrec-nura.img

# only after confirming, actually write (the original partition is staged as a backup first, md5 read back afterwards)
./tools/flash-recovery.sh --image artifacts/nura/netrec-nura.img --execute --yes

# remote (phone already in Nura recovery, SSH reachable):
./tools/remote/put-file.sh --file artifacts/nura/netrec-nura.img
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
├── AUDIT.md                   # R20 public-export audit (removal list/sensitive-item re-check/build prerequisites)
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
- Configurations such as the open network and the fixed fallback password are only
  suitable for a trusted LAN; adapt `tools/nura/etc/netrec/*.conf` to your own network and
  provide your own public key at build time.
- Early panics have no automatic recovery channel (a manual long-press of the power
  button is needed to return to Android); some GUI screens are still verified mainly with
  host mocks; Wi-Fi stability under heavy traffic has known community reports, so start
  with small files on first use.
- The R19 6-digit login code has limited strength (1e6 space, dropbear has no rate
  limiting); use it on a trusted LAN only. Prefer the public key and return to Android
  when done (the code changes on the next boot).

## 10. License

- Original code and documents in this repository: **MIT License**, see [LICENSE](LICENSE).
- `gui/src/font/*.c` are font data generated by scripts from **Noto Sans CJK**
  (SIL OFL 1.1) and **Material Icons** (Apache License 2.0); the derivative works retain
  the upstream licenses, see [gui/src/font/README.md](gui/src/font/README.md).
- Third-party components downloaded at build time (LVGL, Alpine packages, the Nura/pmOS
  kernel and firmware, etc.) are not distributed with the repository and follow their own
  upstream licenses; external materials referenced in `docs/` are linked.
