# mi6-netrec — 小米6（sagit）无 USB 网络 recovery

> 给 **USB 数据口彻底损坏**的小米6 做一套「不接电脑 USB 也能刷机/救援」的 recovery：
> 开机自建 Wi-Fi + SSH + 触屏 GUI，用户态完全跑在内存里，从 recovery 里就能收日志、
> 传镜像、dd 写分区、回滚分区。

本仓库是 R20 的 **sanitized 公开导出**，分两个 commit、无旧历史：
initial `2849c68` = 源仓库 `bb7aa6e`（R18 状态）；第二个 commit 叠加源仓库 `af3a85a`
（**R19：每次启动随机 6 位 SSH 登录码 + 并行会话 + `ssh-parallel.sh`**）。
仓库**不含** recovery 镜像成品、设备备份/分区表/dump、第三方二进制、密钥、日志与本地路径；
移除清单与复查方法见 [AUDIT.md](AUDIT.md)。

**English abstract.** A network-enabled recovery for the Xiaomi Mi 6 (sagit, MSM8998)
whose USB data port is completely dead (no fastboot/adb, no SD slot). The recovery
image is a mainline-kernel boot image carrying a minimal Alpine initramfs with
Wi-Fi, dropbear SSH (authorized key + a per-boot 6-digit login code) and an LVGL
touch GUI, so the phone can be reflashed and rescued over the local network only. This is a sanitized public snapshot (no binaries, no
device dumps, no keys); build inputs such as the distribution kernel/firmware APKs
and the Alpine packages must be supplied by the user. See [docs/](docs/) for the
engineering notes and [AUDIT.md](AUDIT.md) for the public-release audit.

---

## 1. 背景

- 设备：Xiaomi Mi 6（`sagit` / MSM8998 / Snapdragon 835），MIUI 10.3.1.0 / Android 8.0，
  内核 `4.4.78-perf-g075c3f9`，BL 已解锁；recovery 分区 64 MiB。
- **USB 数据口硬件损坏**：Android 和 recovery 下 adb/fastboot 都无法枚举（实测），
  也没有 SD 卡槽。常规的「fastboot flash / recovery adb push」路线全部不可用。
- 可用的救命通道只有两条：Android 系统内的 **Wi-Fi adb**（`persist.adb.tcp.port=5555`，
  配合 CVE-2019-2215 临时 root 做只读/写分区操作），以及本文这套
  **自带网络能力的 recovery**。
- 项目的目标：把 recovery 变成一台「能自己上网的维护机」——开机后连 Wi-Fi、起 SSH、
  显示触屏 GUI，然后远程完成传文件、校验、刷写、回滚。

> CVE-2019-2215 仅用于**自有设备**的现场调试；仓库不包含 exploit 二进制或可直接
> 复用的利用代码，只保留流程文档与脚本中的调用接口。请遵守所在地法律与授权边界。

## 2. 两条技术路线

| 路线 | 做法 | 状态 |
|---|---|---|
| **Hybrid**（已归档） | stock 4.4.78 内核 + TWRP 3.7.0 ramdisk，把 WLAN 驱动/固件/wpa_supplicant 注入 ramdisk | 能启动到 recovery、modem/PIL 能拉起，但 recovery 内 WLFW 链路未跑通，最终被 Nura 路线替代（过程见 [docs/recovery-integration.md](docs/recovery-integration.md)、[docs/diagnosis-v6.md](docs/diagnosis-v6.md)） |
| **Nura mainline recovery**（当前） | pmOS/Nura 6.0 mainline 内核 + 自建最小 Alpine initramfs：busybox + 269 个内核模块 + wpa_supplicant/iw + dropbear + qrtr/rmtfs/tqftpserv/pd-mapper + 触屏 GUI；modem 固件运行时从 stock `modem` 分区就地加载，不进镜像 | ✅ 构建可复现、结构静态校验通过、**真机已启动并联网/SSH/GUI**（详见下文与 [docs/nura-recovery.md](docs/nura-recovery.md)） |

Nura 路线镜像约 17 MiB（firmware-free），远小于 64 MiB 的 recovery 槽；启动后：
modem 6.4 s running → ath10k 8.2 s probe → 13 s 关联 Wi-Fi → 14 s 网络在线
（静态 IP + 默认路由）→ dropbear 监听 22/2222（root 公钥登录 + 每次启动随机 6 位码）→ 触屏 GUI
（1080×1920，自动解绑 fbcon）→ 150 s 内未联网则看门狗自动清 BCB 回 Android。

## 3. 当前状态（R20 导出：R18 `bb7aa6e` + R19 `af3a85a`，2026-12-13）

| 项 | 状态 |
|---|---|
| recovery 镜像构建 | ✅ `tools/build-nura-recovery.sh` 可复现（固定 mtime + `gzip -9n`，连续两次构建 md5 一致） |
| 静态自检 | ✅ bootimg 重解析、kernel/DTB round-trip、ramdisk gzip+cpio 重解、ELF 依赖 0 缺失、镜像 < 分区且余量 > 2 MiB、主机单测（`tools/nura/selftest-host.sh` 46/46） |
| 真机启动 | ✅ Nura recovery 在 recovery 槽真实启动；fbcon 自动解绑、触屏（Synaptics S3330）可用 |
| 网络 | ✅ Wi-Fi 连接成功（开放网络示例配置）、静态 IP 在线、默认路由/DNS 正常 |
| SSH | ✅ dropbear 22/2222，root 公钥免密；可远程收日志、截图、传文件（真机验证） |
| SSH 6 位码 / 并行会话（R19） | ✅ 每次启动随机 6 位登录码（随机 salt 写 `/etc/shadow`，仅本次启动有效），公钥/密码双通道；dropbear fork-per-connection 支持并行会话，`tools/remote/ssh-parallel.sh` 多目标并发；host 单测 `test-ssh.sh` 17/17、`test-ssh-parallel.sh` 13/13，qemu 内镜像 dropbear 密码认证 E2E 通过 |
| GUI | ✅ Android 10 / Material Design 2 风格触屏 GUI（诊断/镜像/刷写/回滚/设置等屏，host 截图 + qemu 一致性校验） |
| 回滚安全网 | ✅ 镜像内看门狗 150 s 未联网自动清 misc BCB → `reboot -f` 回 Android；刷写工具默认 dry-run、写前要求原分区备份 + 回读校验 |
| 远程刷机端到端 | 🟡 `tools/remote/**` 已就绪（传文件/校验/分区发现/回读/自动回滚，离线自测 54 用例），真实 ROM 全流程刷写在快照时尚未执行 |
| GUI 刷写页真机联调 | 🟡 部分页面为 host mock/截图验证，真机端到端待继续 |

> 说明：R19 的 6 位码是**临时便利凭据**（仅局域网、空间 1e6、无速率限制、每次启动即换）；
> 公钥仍是强通道。镜像构建时写死的兜底密码（示例脚本里为 `changeme`）在 R19 启动时
> 会被随机码 hash 覆盖。设计细节与主机侧登录用法见 [docs/ssh-auth.md](docs/ssh-auth.md)。

## 4. 构建前置（全部自备，仓库不附带任何第三方二进制/镜像）

### 4.1 Nura recovery 镜像

`tools/build-nura-recovery.sh` 需要用户自备以下构建输入（缓存在 `--src` 目录，
例如 `$HOME/mi6-src`，不入 git）：

| 输入 | 说明 |
|---|---|
| `linux-postmarketos-qcom-msm8998-6.0-r3.apk` | Nura（原 postmarketOS）v26.06 aarch64，含 sagit 内核/DTB/模块 |
| `firmware-xiaomi-sagit-1-r2.apk` | Nura 固件包，取 `mba.mbn`、`wlanmdsp.mbn`、`modemuw.jsn`、ath10k board/api 小文件 |
| `pd-mapper-1.1-r0.apk`、`qcom-diag-0_git20250324-r1.apk`、`apk.static` | 用户态 modem/QRTR 工具链与 apk 静态解析器 |
| Alpine v3.24 仓库（main/community） | busybox-static、kmod、e2fsprogs、dosfstools、wpa_supplicant、iw、dropbear、qrtr、rmtfs、tqftpserv 等 |
| **（推荐）设备原始备份** | stock `recovery.img` / `boot.img` 用于刷前基线校验与回滚；stock `modem.img` 用于 split 固件审计（可选 `--modem-img`）与运行时固件 staging |

宿主工具：`python3`、`tar/gzip/cpio`、`kmod`（`depmod`）、`qemu-aarch64-static`、
`openssl`、`ssh-keygen`（可选），`7z`（可选）。**不需要 root、不需要 pmbootstrap、
不需要联网以外的特权**。

用法（纯主机，不碰手机）：

```sh
./tools/build-nura-recovery.sh --src ~/mi6-src          # 默认 $SRC=$HOME/mi6-src
# 常用选项：
#   --out DIR            输出目录（默认 artifacts/nura/）
#   --pubkey FILE        写入镜像 authorized_keys 的 SSH 公钥
#   --modem-img FILE     额外跑 stock modem split 固件审计
#   --rebuild-rootfs     丢弃缓存重装 Alpine 用户态
#   --no-reproducible    关闭逐字节可复现
```

输出 `artifacts/nura/netrec-nura.img` 与 `.md5/.sha256/.info.txt/.build.json/...`；
这些产物都不入 git（`.gitignore` 已排除）。

### 4.2 触屏 GUI（host / aarch64 交叉编译）

```sh
cd gui
./tools/fetch-vendor.sh      # 首次：拉 LVGL 8.3.11、lv_font_conv、Noto CJK 字体、
                             # Material Icons、Alpine aarch64 sysroot、lld（不入 git）
./build.sh host              # -> bin/netrec-gui-host（gcc + SDL2）
./build.sh shots             # 14 屏截图（可选，需要 ffmpeg 拼 contact sheet）
./build.sh aarch64           # -> bin/netrec-gui-aarch64（clang + 静态 musl）
./build.sh test              # launcher 触摸检测测试
./build.sh probe             # UI 点击链路冒烟测试
./build.sh shell-probe       # backend_shell Wi-Fi 协议/非阻塞测试
```

- host 依赖：`gcc`、`pkg-config`、SDL2 开发包。
- aarch64 依赖：`clang` + Alpine v3.24 musl sysroot（`fetch-vendor.sh` 下载）。
- 字体：`gui/src/font/*.c` 是由 `gui/tools/gen-fonts.sh` 从 Noto Sans CJK / Material Icons
  生成的 C 数组（约 5 MB，已提交，许可证见 [gui/src/font/README.md](gui/src/font/README.md)）；
  UI 文案变更后用 `gen-fonts.sh` 重新生成即可。

### 4.3 刷写前置

- 手机在 Android、Wi-Fi adb 在线，且已有**全分区备份**（至少 `recovery`/`boot`）；
- 或用已启动的 Nura recovery 的 SSH 通道；
- `tools/flash-recovery.sh` / `tools/verify-recovery.sh` **默认 dry-run**，只有显式
  `--execute`（+ 确认）才写 `recovery` 分区；`tools/remote/flash-partition.sh` 同理。

## 5. 快速开始（纯主机，不触碰手机）

```sh
# 0) 概览
git ls-files | wc -l

# 1) 构建 recovery 镜像（需自备 4.1 的输入；先跑静态自检，不刷机）
./tools/build-nura-recovery.sh --src ~/mi6-src
VERIFY_PROFILE=nura ./tools/verify-recovery.sh --skip-device --image artifacts/nura/netrec-nura.img

# 2) GUI host 演示与截图
cd gui && ./tools/fetch-vendor.sh && ./build.sh host && ./build.sh shots

# 3) 主机侧单元测试（不连手机）
./tools/nura/selftest-host.sh                 # 需要已构建镜像
./tools/nura/tests/test-wifi.sh               # Wi-Fi 后端/ctl 协议
./tools/remote/selftest.sh                    # 远程刷写工具离线自测（fake 设备）
./tools/nura/tests/test-ssh.sh                # R19 6 位码/sshd/shadow/status 单测
./tools/remote/test-ssh-parallel.sh           # R19 并行会话工具单测
```

## 6. 刷写与回滚（高风险，先读文档再动手）

```sh
# 只读校验（默认 dry-run）
./tools/verify-recovery.sh --image artifacts/nura/netrec-nura.img
./tools/flash-recovery.sh --image artifacts/nura/netrec-nura.img

# 确认无误后再真正写入（会先 staging 原分区备份、写后回读 md5）
./tools/flash-recovery.sh --image artifacts/nura/netrec-nura.img --execute --yes

# 远程（手机已在 Nura recovery、SSH 可达）：
./tools/remote/put-file.sh --file artifacts/nura/netrec-nura.img
./tools/remote/flash-partition.sh --partition recovery \
    --image /cache/images/netrec-nura.img --dry-run
```

回滚与刷写安全红线见 [docs/flash-rollback.md](docs/flash-rollback.md)；
远程工具链设计见 [docs/recovery-workflow.md](docs/recovery-workflow.md)。

```sh
# recovery 已联网后的 SSH 用法（公钥，或 R19 每次启动的 6 位登录码）
ssh -i ~/.ssh/id_ed25519 root@192.168.2.240 'netrec-ctl status | grep -E "ssh_up|SSH_CODE"'
./tools/remote/ssh-parallel.sh --cmd 'netrec-ctl status | head -3'   # 多目标并发
# 6 位码密码登录（主机需 sshpass；码从手机屏幕/日志或 /cache/nura-ssh-code.txt 获取）：
#   SSHPASS=<code> sshpass -e ssh -o PubkeyAuthentication=no root@192.168.2.240
```

## 7. 目录结构

```
.
├── README.md                  # 本文件
├── AUDIT.md                   # R20 公开导出审计（移除清单/敏感信息复查/构建前置）
├── LICENSE                    # MIT
├── docs/                      # 设计与工程笔记（已 sanitized）
│   ├── nura-recovery.md       #   Nura recovery 镜像：组成/构建/真机验证
│   ├── ssh-auth.md            #   SSH 认证：R19 6 位码/公钥/并行会话
│   ├── recovery-integration.md#   hybrid 路线与 recovery 集成
│   ├── recovery-workflow.md   #   远程工具链与端到端流程
│   ├── flash-rollback.md      #   刷写/回滚安全
│   ├── wifi-*.md              #   Wi-Fi 栈、加载、GUI 协议
│   ├── gui-design.md          #   触屏 GUI 设计与构建
│   ├── build-pipeline.md      #   bootimg/cpio/注入流水线
│   ├── mainline-*.md          #   主线内核/发行版路线调研
│   └── ...
├── gui/                       # LVGL 8.3 触屏 GUI（C）
│   ├── build.sh, Makefile, lv_conf.h
│   ├── include/, src/         #   UI / backend(shell/mock) / platform(fbdev/SDL/dummy)
│   ├── src/font/              #   生成的 CJK/图标字体 C 数组（OFL/Apache 派生）
│   ├── scripts/               #   netrec-ctl.sh（GUI↔系统的唯一命令接口）、netrec-gui.sh
│   ├── tests/                 #   host 测试
│   └── tools/                 #   fetch-vendor.sh / gen-fonts.sh / 图标与字符提取
└── tools/
    ├── build-nura-recovery.sh # Nura recovery 镜像构建
    ├── bootimg.py, cpio_newc.py, inject-netrec.py, prepare-payload.py
    ├── flash-recovery.sh, verify-recovery.sh, recover-orig.sh, nura-test.sh
    ├── nura/                  #   镜像内 init 与 netrec-* 脚本（含 netrec-ssh.sh）、ctl、host 自测
    └── remote/                #   SSH/HTTP 传输、分区刷写、日志收集、dev loop、ssh-parallel
```

## 8. 文档索引

- 设备与路线： [docs/recon-device.md](docs/recon-device.md)、[docs/decisions.md](docs/decisions.md)、
  [docs/distro-recovery.md](docs/distro-recovery.md)、[docs/mainline-linux.md](docs/mainline-linux.md)
- Nura recovery： [docs/nura-recovery.md](docs/nura-recovery.md)、[docs/nura-boot-audit.md](docs/nura-boot-audit.md)、
  [docs/nura-preaudit.md](docs/nura-preaudit.md)
- 网络栈： [docs/wifi-stack.md](docs/wifi-stack.md)、[docs/wifi-loading.md](docs/wifi-loading.md)、
  [docs/modem-chain.md](docs/modem-chain.md)（modem/PIL 启动）
- GUI： [docs/gui-design.md](docs/gui-design.md)、[docs/wifi-gui.md](docs/wifi-gui.md)、
  [gui/README.md](gui/README.md)
- SSH： [docs/ssh-auth.md](docs/ssh-auth.md)（R19 6 位随机登录码/公钥/并行会话）
- 安全与事故： [docs/flash-rollback.md](docs/flash-rollback.md)、
  [docs/incident-wlan-wedge.md](docs/incident-wlan-wedge.md)、[docs/rescue-channel.md](docs/rescue-channel.md)

> `docs/` 是开发过程中的工程笔记（R1–R19），仍会引用未公开的 `recon/` 证据簿和
> 本地 `artifacts/` 产物；这些内部材料**不在本仓库发布**，相应引用仅作历史溯源。

## 9. 已知限制与免责声明

- **只用于自有设备**：本项目针对作者本人的小米6 开发，刷 recovery/分区属于高风险操作，
  可能变砖、丢数据；请先完成整机备份并确认可回滚，风险自负。
- CVE-2019-2215 等公开漏洞信息仅用于自有设备现场调试与合规安全研究；仓库不提供
  exploit 二进制、不鼓励用于未授权设备。
- 镜像/工具在「stock 固件 + 特定分区布局」下验证，换 ROM、换内核或换机型不保证可用。
- 开放网络/固定兜底密码等配置仅适合可信局域网；请按自己的网络环境修改
  `tools/nura/etc/netrec/*.conf` 并在构建时提供自己的公钥。
- 早期 panic 无自动恢复通道（需人工长按电源回 Android）；GUI 部分页面仍以 host
  mock 验证为主；Wi-Fi 大流量稳定性有已知社区报告，首次使用建议小文件。
- R19 的 6 位登录码强度有限（1e6、dropbear 无速率限制），仅限可信局域网使用；
  公钥优先，用完回 Android（下次启动码即更换）。

## 10. 许可证

- 本仓库原创代码与文档：**MIT License**，见 [LICENSE](LICENSE)。
- `gui/src/font/*.c` 为脚本从 **Noto Sans CJK**（SIL OFL 1.1）与 **Material Icons**
  （Apache License 2.0）生成的字体数据，派生作品保留上游许可证，详见
  [gui/src/font/README.md](gui/src/font/README.md)。
- 构建时下载的第三方组件（LVGL、Alpine 包、Nura/pmOS 内核与固件等）不随仓库分发，
  各自遵循其上游许可证；`docs/` 中引用的外部资料均给出链接。
