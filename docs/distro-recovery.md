# 用现成发行版（pmOS→Nura）做网络 recovery + 自写 GUI：可行性与构建步骤（R12）

> 任务 task-13 · 作者 r12-distro-gui · 2026-12-13 · 证据簿：`recon/r12-notes.md`
> 方法：**纯主机侧取证**（上游/发行版源码、GitLab/GitHub API、wiki 修订历史、issue 原文、包索引与实际 apk 下载解包、本机 bootimg/7z/qemu 验证），**未操作手机**。
> 标记：✅ 已证实（引到源码/文档/包内容/命令输出）· 🟡 未证实/需真机 · ❌ 证伪/不可用

---

## 0. 结论速览（用户前提核实）

用户前提：「现成发行版（postmarketOS 等）已经适配了小米6 大多数硬件，所以我们最多写一个 GUI」。

**判定：一半成立，一半是高估。** 具体：

| 前提成分 | 判定 | 一句话依据 |
|---|---|---|
| 发行版有 sagit 主线内核、DTS 已接好 UFS/触摸/**显示 panel**/**modem**/**Wi-Fi** | ✅ **成立，且比 R7 估的好** | pmOS fork `msm8998-mainline/linux` 固定 commit `90169e6e` 的 `msm8998-xiaomi-sagit.dts` 里 `&remoteproc_mss{status=okay;firmware-name=...mba.mbn,...modem.mbn}`、`&mdss/&dsi0/panel jdi,fhd-r63452`、`&wifi{...status=okay}` 全部已启用；fork 的 `ath10k/qmi.c` 还带 msm8998 必需的 **`[HACK] Fake MSA ready`**（见 §1.4/§1.5） |
| 发行版有 sagit 可直接用的**安装镜像/recovery 镜像** | ❌ 不成立 | 官方镜像站（`images.nura.eco/bpo/{edge,v26.12,v26.06,v25.12}`）全部设备目录中**没有 xiaomi-sagit**；sagit 从未进官方镜像；且 pmOS 系统 = 数百 MB rootfs，装不进 64 MiB recovery 槽、也不能动 boot 槽 |
| 「所以最多写一个 GUI」 | ❌ 不成立 | 真正的一次性工作：① 用发行版产物（内核+DTB+模块+固件）**自组装 recovery 槽 boot 镜像**；② **自建最小 initramfs** 把 QRTR/rmtfs/tqftpserv/pd-mapper/diag-router + modem + ath10k 这条链跑起来（发行版 initramfs 是给挂 rootfs 用的，不能直接拿来联网）；③ 首次真机验证 modem→WLFW→wlan0 与稳定性。GUI 只占 1.5–2.5 人日 |
| sagit 主线 **Wi-Fi 有没有人真机跑通**（R7 的 P0 未证实项） | ✅ **有直接设备级证据** | ① 2021-11-25 wiki 修订（作者 Degdag，移植者）把 **Wi-Fi** 加入「Linux 5.15-rc5 known working」清单；② 2023-02-25 fork issue **#44**（Mi6/sagit）自述「Wi-Fi 大量 5GHz 下载时崩」，说明 wlan0 曾正常工作；③ fork 的 Wi-Fi HACK 就在 pmOS 内核里（§1.5） |
| 发行版 sagit **现在**开箱即用 | 🟡/❌ 不成立 | 2024-01-17 pmaports issue **#2536「Unable to use WiFi on sagit」仍 open**：no wlan0、`error: node with id 0 not found in QRTR bus`、`No modem avaliable`；wiki 功能表 `status_wifi` 仍为空（渲染 Untested）。2026-06 sagit 设备包因**无维护者被归档**（`device/archived/`），v26.06 是最后一个带 sagit 二进制包的发布 |

**给出可执行结论：**

1. **路线成立，且比 R7 `docs/mainline-linux.md` 的评估更省事**：不用自己编内核、不用改 DTS、不用写板级驱动——pmOS v26.06 的预编译内核/DTB/模块 + 固件包已经把 sagit 主线 bring-up 做完；R7 估的「自编 7.x 内核 + DTS patch + board-2.bin 制作」整段可删。
2. **但不是「只写 GUI」**：仍需自建 recovery 槽镜像与 initramfs（0.5–1.5 人日主机准备）+ 首次真机验证/联调（2–3 人日）+ GUI（1.5–2.5 人日）。合计 **4–7 人日（顺利 3–4 人日）**。
3. **推荐 GUI 落点：host 侧 GUI（本地 Web 面板）+ 设备侧 tty1 极简状态行**；不推荐设备端 phosh/LVGL/Wayland（依赖与风险不成比例，见 §3）。
4. **建议：值得切（至少立即并行）**。hybrid 路线已把「adbd/TWRP/文件传输工具链」做通，卡在 stock Android recovery 语义下的 modem→`wlan_pd` QMI 广告；而 distro 路线的 Wi-Fi 链在本设备上有 2021/2023 两次真机证据。推荐：**先做 0.5–1 人日零风险主机准备 + 单轮 recovery 真机测试**；hybrid v14 若仍无 `wlan_pd`，正式转 distro。GUI 一次性投资在 host 侧（两条路线通用，hybrid 后端换成 adb 即可）。

---

## 1. 发行版 sagit 现状取证（2026-12）

### 1.1 项目改名与仓库位置（重要，R7/R11 之后的变更）

- **2026-09-27**：postmarketOS 在会议上宣布改名 **Nura**；旧 `gitlab.com/postmarketOS/*` 只读归档，现仓库为 **`gitlab.nura.eco/nura/pmaports`**（默认分支 `main`）、`gitlab.nura.eco/nura/pmbootstrap`；wiki `wiki.nura.eco`（旧 `wiki.postmarketos.org` 内容同步）、镜像站 `mirrors.nura.eco`（含中国镜像：USTC/NJU/阿里云等，实测可用，见 §5.1）。
- 旧 GitLab 页面顶部明确：「This project is archived. Its data is read-only.」→ 所有旧链接可读但不可改。
- 官方镜像分支：`bpo/{edge,v26.12,v26.06,v25.12}`；edge 有 60 个设备目录，**没有 xiaomi-sagit**（v26.12/v26.06/v25.12 同样没有）。

### 1.2 sagit 包在各发布分支的可用性（✅ 逐一核对 APKINDEX）

| 包 | v24.12 | v25.06 | v25.12 | **v26.06（最新可用）** | v26.12 / main |
|---|---|---|---|---|---|
| `device-xiaomi-sagit` | 2-r4 | 2-r5 | 3-r0 | **6-r0** | ❌ 无（main 已移到 `device/archived/`） |
| `linux-postmarketos-qcom-msm8998` | 6.0-r2 | 6.0-r3 | 6.0-r3 | **6.0-r3** | ❌ |
| `firmware-xiaomi-sagit` | 1-r2 | 1-r2 | 1-r2 | **1-r2** | ❌ |
| `soc-qcom-msm8998` / `-nonfree-firmware` | 1-r3 | 1-r4 | 1-r5 | **1-r5** | ❌ |
| `pd-mapper` / `qcom-diag`（pmOS repo） | git20201110 / git20210330 | — | — | **1.1-r0 / 0_git20250324-r1** | 仅 qcom-diag 在 master |
| `qrtr`/`qrtr-libs`/`rmtfs`/`tqftpserv` | pmOS repo：1.1 / git20220718 / 1.1 | | | **已转入 Alpine v3.24 community**：qrtr 1.2-r1、rmtfs 1.3-r0、tqftpserv 1.1.1-r0（另有 `msm-modem 13-r1`、`q6voiced 0.2.1`）。⚠️ qrtr 包按 `-Dqrtr-ns=disabled` 构建（只有 qrtr-lookup/cfg）——name service 在内核 `net/qrtr/ns.c`，不需要用户态 qrtr-ns（见 §2.5） | — |

- 归档原因与语义（✅）：pmaports MR **!8883**「treewide: archive unmaintained packages under device/」2026-06-22 merged；官方博客 2026-03-24《Unmaintained devices to be archived after v26.06》：v26.06 后无 `maintainer=` 的 device/ 包移入 `device/archived/`（加 `# Archived: unmaintained` 头，可随时 unarchive）。sagit 设备包 APKBUILD `maintainer=""`，故被归档。
- 结论：**v26.06 是 sagit 的最后一个可下载二进制快照**；要「用发行版产物」就锁定 `v26.06`（或其 `device/testing/` 目录、kernel 6.0-r3）。

### 1.3 设备包关键参数（✅ 取自 v26.06 源码与 apk 内容）

`device-xiaomi-sagit` deviceinfo（v26.06，`gitlab.nura.eco/nura/pmaports` ref `v26.06`）：

```
deviceinfo_generate_bootimg="true"
deviceinfo_flash_offset_base="0x00000000"      deviceinfo_flash_pagesize="4096"
deviceinfo_flash_offset_kernel="0x00008000"    deviceinfo_flash_offset_ramdisk="0x01000000"
deviceinfo_flash_offset_second="0x00f00000"    deviceinfo_flash_offset_tags="0x00000100"
deviceinfo_dtb="qcom/msm8998-xiaomi-sagit"     deviceinfo_append_dtb="true"
deviceinfo_rootfs_image_sector_size="4096"     deviceinfo_drm="true"
```

- kernel cmdline（`kernel-cmdline.conf`，✅ 从 apk 内 `usr/lib/kernel-cmdline.d/50-device-xiaomi-sagit.conf` 解出）：
  `clk_ignore_unused` / `console=tty1` / `modprobe.blacklist=ipa`
- initramfs 模块清单（`modules-initfs`）：`panel-jdi-fhd-r63452`、`msm`、`i2c-qup`、`rmi_i2c`、`qcom_spmi_fg`、`qcom_spmi_haptics`
- 内核 fork：`gitlab.com/msm8998-mainline/linux`（项目描述列 **Xiaomi Mi 6** 为支持设备；2026-02-09 仍有活动；分支 `mainline/6.0`、`mainline/6.1`、`master`）。pmOS 包固定 **commit `90169e6e9fee29fae14aeac0a905246be5ce6304`**、版本 **6.0.0**。

### 1.4 fork sagit DTS 已经接好的硬件（✅ 源码逐行核对）

`msm8998-xiaomi-sagit.dts`（ref 90169e6e）里已启用，**不需要我们再写**：

| 硬件 | DTS 证据 |
|---|---|
| modem/MSS | `&remoteproc_mss { status="okay"; firmware-name="qcom/msm8998/xiaomi/mba.mbn","qcom/msm8998/xiaomi/modem.mbn"; }` |
| 显示 | `&mdss`/`&mdss_mdp`/`&dsi0` `status="okay"`；`panel: panel@0 { compatible="jdi,fhd-r63452"; backlight=<&pmi8998_wled>; ... }`；`&dsi0_phy`/`&dsi0_out` |
| 触摸 | `blsp1_i2c5` 上 `syna,rmi4-i2c`（含 F12/F1A 子节点） |
| Wi-Fi | `&wifi { status="okay"; 4 路 vdd; }`（dtsi 里 `qcom,snoc-host-cap-8bit-quirk`；1 MiB `wlan_msa_mem`） |
| simplefb | `framebuffer0@9d400000` 存在但 `status="disabled"`（XBL 平铺 fb；主线走 DRM panel + fbdev console） |
| 日志 | `ramoops@ac000000` 2 MiB（console 0x80000） |
| ADP/ADSP/SLPI | 都 `status=okay` 并给了 Xiaomi 固件名（对本项目非必需） |

内核关键 config（✅ 从 v26.06 内核 config 核对，双份 sha512 与 pmaports 一致）：

```
CONFIG_ATH10K_SNOC=m CONFIG_CFG80211=m CONFIG_MAC80211=m
CONFIG_QCOM_Q6V5_MSS=m CONFIG_QRTR=m CONFIG_QCOM_RMTFS_MEM=m
CONFIG_DRM_MSM=m CONFIG_DRM_PANEL_JDI_R63452=y
CONFIG_DRM_FBDEV_EMULATION=y CONFIG_FRAMEBUFFER_CONSOLE=y
CONFIG_FB_SIMPLE 未开；CONFIG_VFAT_FS=y CONFIG_EXT4_FS=y CONFIG_RMI4_I2C=m
```

→ **`console=tty1` 在 panel 上能出文字控制台**（DRM fbdev 模拟），这是设备侧「极简 GUI」的直接依据（§3.1）。

### 1.5 Wi-Fi 真机证据链（R7 的 P0 项，本次查实）

| 证据 | 时间 | 内容 | 判定 |
|---|---|---|---|
| pmOS wiki sagit 页修订 rev 23925（Degdag） | 2021-11-25 | 「Linux 5.15.0-rc5 known working」列表新增 **Wi-Fi**，Display 由 simplefb 改成 JDI R63452 panel | ✅ 移植者自述，但无独立验证 |
| `dsankouski/firmware-mainline-xiaomi-mi6` 仓库 | 2021-11-01 | README 明说为「mainline 5.6+ 的 **Wi-Fi** 与蓝牙」准备固件（即 pmOS `firmware-xiaomi-sagit` 来源） | ✅ 旁证 |
| fork issue **#44** | 2023-02-25 | 「Wifi often crashes when downloading a large amount of traffic on **Mi6(sagit)**, wlan0 will disappear」 | ✅ **sagit 上 wlan0 真机工作过的直接证据** |
| fork issue **#28** | 2022-06-05 | Wi-Fi 必须依赖 fork 提交 `927111b0f5bf`（`[HACK] ath10k: Fake MSA ready event after event server arrival`），且否则 modem 会崩、需 `diag-router` | ✅ 已在 pmOS 6.0 内核里核实（`ath10k/qmi.c:1007-1008` 有 `// HACK: Fake MSA being ready` + `ath10k_qmi_event_msa_ready(qmi)`） |
| fork issues #15/#26/#27/#34 | 2022 | modem 偶发崩溃、断 Wi-Fi 崩 modem、suspend 后 Wi-Fi/modem 坏 | 🟡 msm8998 主线通病，非 sagit 专属 |
| pmaports issue **#2536** | 2024-01-17（open） | 「Unable to use WiFi on sagit」：no wlan0；启动日志 `error: node with id 0 not found in QRTR bus`、`No modem avaliable`、`msm-modem-uim-selection failed` | ❌ 说明 pmOS 开箱不保证（大概率漏装 nonfree-firmware 或服务没起/崩溃），且无维护者跟进 |
| wiki 功能表 | 至今 | `status_wifi` 为空 | 🟡 官方未背书 |

**结论**：sagit 主线 Wi-Fi **可跑通**（有 2023 同设备使用报告，2021 自述佐证）；**HL1.0.c5 固件兼容风险从 R7 的「P0 未证实」下调为「中低」**（成功案例用的就是本机这一代 HL1.0 固件）。但「发行版开箱即用」不成立，仍要我们自己把**固件 + 用户态 daemon + 启动顺序**配齐并验证。

### 1.6 显示/触摸/GUI 可行性

- panel/DSI 在 fork DTS 里 `okay`，`DRM_PANEL_JDI_R63452=y`（内建），`msm` 模块在 `modules-initfs`；触摸 `rmi_i2c` 模块同样在列。
- wiki：`status_screen=Y`、`status_touch=Y`、`status_xwayland=Y`；正文「Xorg & Wayland（MATE/Weston）实测」；fork issue #46（2023-03）有 Mi 6 启动后截屏（显示 OK，触摸一度有问题，已关闭）。
- 判定：✅ 设备端「有画面 + 有触摸」在主线内核上有先例；🟡 但在 recovery 槽 + 自建 initramfs 下需首测（要确保 `msm.ko` 加载、panel 内建驱动 probe、CONFIG_DRM_FBDEV_EMULATION 生效）。

---

## 2. 用发行版产物做「网络 recovery」的具体方案

### 2.1 硬约束与事实（✅ 本机实测）

| 项 | 值 | 来源/命令 |
|---|---|---|
| recovery 分区 | **64 MiB** = 67,108,864 B | 备份分区镜像 |
| boot 槽 | 不动（唯一保命槽） | 项目决策 |
| 引导校验 | BL 已解锁，`ORANGE` 状态跳过 AVB 验证 | wiki 页 bootloader 日志「Device is unlocked! Skipping verification!」；TWRP/自拼 recovery 实机可启动 ✅ |
| recovery boot.img 布局 | **bootimg v0**：pagesize 4096；kernel@0x8000、ramdisk@0x1000000、second@0xF00000、tags@0x100 | `python3 tools/bootimg.py info 备份/recovery.img` 实测，与 pmOS deviceinfo **逐项一致** |
| append-dtb 机制在 recovery 槽成立 | stock recovery 的 kernel 区 = gzip 内核（解压 31.6 MB）+ **5,390,259 B appended DTB**（`trailing=5390259`） | `bootimg.py info` 的 sections 输出；TWRP recovery 同样如此 |
| 发行版镜像可用性 | 无 sagit 官方镜像；pmOS 完整系统 rootfs 数百 MB | 镜像站目录 + package 索引 |

**⇒ 唯一现实形态**：`recovery.img = [pmOS 6.0 内核 vmlinuz + sagit DTB 拼接] + [自建最小 initramfs]`，写入 recovery 槽。发行版产物只用它的**内核、DTB、内核模块、固件**；用户态由我们按最小集装配。

### 2.2 产物清单（✅ 已实际下载解包核对，md5 见 `recon/r12-notes.md`）

| 产物 | 来源（v26.06 aarch64 repo） | 大小 | 内容/用途 |
|---|---|---|---|
| `linux-postmarketos-qcom-msm8998-6.0-r3.apk` | `…/v26.06/aarch64/` | 12,364,877 B（解包 24.6 MB） | `boot/vmlinuz` **5,839,042 B**（gzip Image，解压 14.27 MB）；`boot/dtbs/qcom/msm8998-xiaomi-sagit.dtb` **74,714 B**（含 `xiaomi,sagit`/`modem.mbn`/`jdi,fhd-r63452` 字符串 ✅）；`lib/modules/6.0.0/` **279 个 .ko.xz，共 4,140,617 B**（含 `ath10k_snoc`/`qcom_q6v5_mss`/`qrtr`/`rmtfs_mem`/`msm`…）；`boot/config`（152 KB，可对照） |
| `firmware-xiaomi-sagit-1-r2.apk` | 同上 | 39,725,744 B（解包 75.2 MB） | `qcom/msm8998/xiaomi/{mba.mbn 230,056, modem.mbn 56,381,664, wlanmdsp.mbn 2,744,992(-00462, HL1.0.c5), modemuw.jsn 713, …}` + `ath10k/WCN3990/hw1.0/{board-2.bin 230,440, firmware-5.bin 60}` |
| `device-xiaomi-sagit-6-r0.apk` | 同上 | 2,783 B | deviceinfo/kernel-cmdline/modules-initfs（参数见 §1.3） |
| 可选：`device-xiaomi-sagit-nonfree-firmware-6-r0.apk` | 同上 | 1,235 B | 只是依赖元包（soc-qcom-msm8998-nonfree-firmware → soc-qcom-modem + qcom-diag） |
| 用户态 daemon | pmOS v26.06 repo：`pd-mapper 1.1-r0`(10,761 B)、`qcom-diag 0_git20250324-r1`(26,266 B，提供 diag-router/send_data)；Alpine v3.24：`qrtr 1.2-r1`(9,216)、`qrtr-libs`、`rmtfs 1.3-r0`(13,731)、`tqftpserv 1.1.1-r0`(9,776)、`msm-modem 13-r1`(元包)/`msm-modem-uim-selection`、`q6voiced 0.2.1` | 小 | QMI/EFS/PD/TFTP 四件套 + 诊断路由 |

**固件版本注意（✅ 实测差异）**：固件包里的 `wlanmdsp.mbn` 是 **HL1.0.c5-00462**（2,744,992 B，md5 `8453d49e…`），与 stock modem 分区的 **HL1.0.c5-00351**（3,384,508 B，md5 `8b662a00…`）**不是同一版本**；`mba.mbn` 也不同（包 md5 `3e27f068…` vs stock `0d69632a…`），`modemuw.jsn` 相同。2021/2023 跑通 Wi-Fi 的社区构成就是 pmOS 固件包 → **首选固件包版本**；stock 固件作为 fallback（§2.5 方案 B）。

### 2.3 最小 initramfs 组成（Alpine aarch64 musl；包大小取自 APKINDEX + 实包）

| 类别 | 包（版本） | 压缩/安装大小 | 用途 |
|---|---|---|---|
| init/基础 | `busybox-static 1.37.0-r32`、`musl 1.2.6-r3`、`kmod 34.2-r1`（+libcrypto） | 661 KB/1.1 MB、418/723 KB、65/133 KB | /init、sh、常用命令、modprobe（.ko.xz 需要 kmod+xz 支持） |
| 存储 | `e2fsprogs 1.47.4`、`dosfstools 4.2` | 184/483 KB、74/203 KB | 挂 cache(ext4)/modem(vfat)；busybox mount 也可 |
| 网络 | `wpa_supplicant 2.11-r4`（+`libnl3 3.11`+openssl-libs）、`iw 6.17`、`dropbear 2026.91`、可选 `iproute2 7.0` | 1.93 MB/4.2 MB + 333 KB/1.09 MB、104/278 KB、232/530 KB、198/844 KB | 开放 SSID 关联 + IP + SSH |
| modem/Wi-Fi 链 | `qrtr 1.2-r1`+`qrtr-libs`（**注意：内核 QRTR 模块自带 name service**，`net/qrtr/ns.c`，`af_qrtr.c:1304` 模块 init 调 `qrtr_ns_init()`；pmOS/Alpine 的 qrtr 包就是 `-Dqrtr-ns=disabled` 编译的，**不需要/也没有用户态 qrtr-ns**，包内只有 qrtr-lookup/qrtr-cfg 调试工具）；`rmtfs 1.3-r0`(+`eudev-libs`)、`tqftpserv 1.1.1-r0`(+`zstd-libs`)、`pd-mapper 1.1-r0`(+liblzma)、`qcom-diag`、`msm-modem-uim-selection 13-r1`(+`libqmi`，可选) | 全部 < 200 KB（libqmi 1.35 MB/5.5 MB 仅在要 qmicli 时） | WLFW QMI / EFS / protection-domain / wlanmdsp 侧载 / diag-router 稳 modem |
| 固件小件 | `board-2.bin`(230 KB 或 raw `board.bin` 19 KB)、`firmware-5.bin`(60 B)、`wlanmdsp.mbn`(2.7 MB，可选，也可从 modem 分区软链) | ~0.3–3 MB | ath10k 的 board/firmware 描述与 WLAN DSP 固件 |
| 内核模块 | 从内核 apk 全量或按需挑选（ath10k_*、qcom_q6v5_mss/q6v5/glink/smem、qrtr-smd、rmtfs_mem、pdr_interface、msm、rmi4_i2c、panel 内建、ufs/ext4/vfat 内建） | 全量 4.14 MB（.xz，解压约 12–15 MB） | 也可只挑 ~20 个 .ko 控制体积 |
| **估算** | 上述用户态 ≈ 8–12 MB（未压缩）+ 模块 ≈ 12–15 MB + 固件小件 | **cpio.gz ≈ 6–10 MB** | 与内核 5.84 MB + DTB 0.075 MB 合计 **≈12–16 MB ≪ 64 MiB** ✅ |

**大固件不进镜像**（关键）：`modem.mbn` 56.4 MB + `mba.mbn` 都放在 recovery 之外：
- 方案 A（首选，最贴合社区已验证组合）：把固件包的 `modem.mbn`、`mba.mbn`、`wlanmdsp.mbn`、`modemuw.jsn` 一次性放到 **`/cache/netrec-fw/`**（cache 256 MiB ext4 rw；从 Android root shell 经现有 SSH/文件通道传入 58 MB），initramfs 里软链到 `/lib/firmware/qcom/msm8998/xiaomi/`。
- 方案 B（零传输，用本机 stock 固件）：initramfs 直接 `mount /dev/disk/by-partlabel/modem`（FAT16, 192 MiB）到 `/firmware`，把 `/firmware/image/{mba.mbn,modem.mdt,modem.b00..b28,modemuw.jsn,wlanmdsp.mbn,bdwlan.bin}` 软链成 `/lib/firmware/qcom/msm8998/xiaomi/{mba.mbn,modem.mbn→modem.mdt,modem.bXX,…}`。**软链命名可行已在 v6.12 源码证实**：`mdt_loader.c:46-61` 用 `sprintf(seg_name+strlen(fw_name)-3,"b%02d",segment)` 由 `modem.mbn` 推出 `modem.b00..` → 把 `modem.mbn` 软链到 `modem.mdt` 即可让 split 加载器工作。
- board 文件：优先用固件包 `board-2.bin`（230,440 B，含 msm8998 专属条目）；fallback 用 `/firmware/image/bdwlan.bin` 复制为 `ath10k/WCN3990/hw1.0/board.bin`（raw BDF，ath10k API1 回落路径）。

### 2.4 固件 + TZ 认证（R7 的 P0 风险，本次降级）

- mainline `q6v5_mss` 对 msm8998 置 `need_mem_protection=true`，metadata 由 `qcom_mdt_read_metadata()` 从 **.mdt 文件本身的 hash 表**读出（v6.12 源码 `qcom_q6v5_mss.c:985-1056`），不需要额外 .jsn；PAS/TZ 校验用的是 **Xiaomi 签名固件本体**——stock 分区里的那份就是 stock PIL 启动时能过 TZ 的那份。
- BL 解锁只改 Android AVB 状态，**不改变 PAS/TZ 的固件 key**；TWRP/自拼 recovery 能启动已证明自定义 boot/recovery 不被拦。
- 正面证据：同 SoC（OnePlus 5/5T）主线 modem 大量实际运行日志（fork issues #15/#26/#34 都是「modem 崩」而不是「认证失败」）；sagit 2021/2023 社区 Wi-Fi 跑通需要 modem 先起 → **sagit 主线 modem + Xiaomi 签名固件 + TZ 认证有成功先例**。
- 剩余风险 🟡：**本机 recovery 槽 + 本机固件组合**未实测；`diag-router` 不跑时 modem 可能反复崩（issue #28 的结论）→ initramfs 里默认起 `qcom-diag`。

### 2.5 initramfs 启动顺序（脚本骨架，可直接照抄）

```
# 0) 基础挂载与日志（日志同时落 /cache 和 tty1）
mount -t proc proc /proc; mount -t sysfs sys /sys; mount -t devtmpfs dev /dev; mount -t tmpfs tmp /tmp
mount -t ext4 -o rw /dev/disk/by-partlabel/cache /cache 2>/dev/null && exec >/cache/netrec.log 2>&1
mkfifo /dev/console 2>/dev/null; (echo "[netrec] boot" >/dev/tty1) 2>/dev/null

# 1) 固件布置（方案 A：/cache/netrec-fw；方案 B：挂 modem 分区）
mkdir -p /lib/firmware/qcom/msm8998/xiaomi /lib/firmware/ath10k/WCN3990/hw1.0
mount -t vfat -o ro /dev/disk/by-partlabel/modem /firmware   # 方案 B 用
ln -s /cache/netrec-fw/mba.mbn      /lib/firmware/qcom/msm8998/xiaomi/mba.mbn
ln -s /cache/netrec-fw/modem.mbn    /lib/firmware/qcom/msm8998/xiaomi/modem.mbn
ln -s /cache/netrec-fw/wlanmdsp.mbn /lib/firmware/qcom/msm8998/xiaomi/wlanmdsp.mbn
ln -s /cache/netrec-fw/modemuw.jsn  /lib/firmware/qcom/msm8998/xiaomi/modemuw.jsn
cp /cache/netrec-fw/{board-2.bin,firmware-5.bin} /lib/firmware/ath10k/WCN3990/hw1.0/

# 2) 传输层与 daemon（顺序：内核 QRTR NS → tqftpserv → rmtfs → pd-mapper → diag-router）
#    注意：QRTR 的 name service 在内核里（net/qrtr/ns.c，qrtr 模块加载即 qrtr_ns_init），
#    pmOS/Alpine 的 qrtr 包是 -Dqrtr-ns=disabled 编译的，**没有也不需要一个用户态 qrtr-ns 进程**。
modprobe qrtr; modprobe qrtr-smd
tqftpserv &                   # 先起：Alpine 服务脚本里 tqftpserv 排在 rmtfs 前；给 modem 侧载 wlanmdsp.mbn
rmtfs -s -P &                 # -s：随 mss remoteproc 起停（服务脚本默认）；-P：Alpine 服务脚本默认参数
pd-mapper -d &                # 向 modem 广播 protection-domain 表
diag-router &                 # issue #28：不跑 modem 易崩

# 3) 启动 MPSS（DTS 里 &remoteproc_mss status=okay，remoteproc 默认 auto_boot=true → 加载模块即启动）
modprobe qcom_q6v5_mss
# 或手动：echo start > /sys/class/remoteproc/remoteproc0/state
# 轮询：/sys/class/remoteproc/*/state == running；qrtr-lookup 出现 WLFW(0x45) 服务

# 4) 等 WLFW → ath10k → wlan0
modprobe cfg80211 mac80211 ath10k_core ath10k_snoc
# 轮询 dmesg：ath10k_snoc ... qmi ... board_id / FW_READY；ip link show wlan0

# 5) 联网 + SSH（开放 SSID，无需密码；静态 IP 避免 DHCP 依赖）
wpa_supplicant -B -i wlan0 -c /etc/wpa_supplicant.conf   # key_mgmt=NONE
ip addr add 192.168.2.240/24 dev wlan0; ip link set wlan0 up
ip route add default via 192.168.2.1
echo 'nameserver 192.168.2.1' > /etc/resolv.conf
dropbear -R -p 22 &

# 6) 状态页（设备侧极简 GUI：DRM fbdev 上的 tty1 文本）
printf '\033[2J\033[HNetRec distro\nstage=wifi  ip=192.168.2.240\ndropbear:22\n' >/dev/tty1
```

失败路径：每一步超时（modem 30 s、WLFW 30 s、wlan0 30 s）→ 写 `/cache/netrec.log` + `sync` → 可选 `reboot`（cmdline `panic=10`）。所有 daemon/模块失败都在 tty1 上留一行状态，便于「手机在手上」时判断阶段。

---

## 3. GUI 落点方案（推荐 host 侧，设备侧只留状态行）

### 3.1 a) 设备上跑 GUI：评估

| 方案 | 依赖/体积 | 显示/触摸成熟度 | 工时 | 结论 |
|---|---|---|---|---|
| **tty1 文本控制台**（DRM fbdev console，`console=tty1`） | **0 额外依赖**（内核已 `FRAMEBUFFER_CONSOLE + DRM_FBDEV_EMULATION=y`，panel 驱动内建，msm.ko 在 initramfs） | ✅ 同 pmOS 主线；recovery 路径 🟡 首测 | 0.5 人日 | **推荐（仅状态页）** |
| `/dev/fb0` 自绘（C + 点阵字体，静态编译） | aarch64 工具链 + ~几十 KB | 同上，需 fbdev 可用 | 1–2 人日 | 可选增强 |
| LVGL / directfb | 工具链 + ~1–2 MB + evdev/tslib 输入栈 | 触摸驱动有，但联调成本高 | 3–5 人日 | ❌ 不值得（控制面板在电脑上） |
| phosh/Wayland | 完整 pmOS rootfs（>1 GB）+ systemd/seat/greetd | 最成熟但装不进 recovery | — | ❌ 不可行 |

理由：recovery 场景用户就在电脑旁；设备端 GUI 的输入/刷新/崩溃恢复都是纯成本，价值只有「看进度」。**一行 tty1 状态 + host 面板**已经覆盖全部需求。

### 3.2 b) host 侧 GUI（推荐主方案）

```
[host 浏览器] ⇄ [Python3 stdlib http.server :8765 + 静态 HTML/JS]
                   │  subprocess: ssh -M -S /tmp/netrec.sock  root@192.168.2.240
                   ▼
            [设备 dropbear:22] → /sbin/netrec-ctl（busybox sh）
                   动作：status|qmi|modem|wifi|set-ip|start-ssh|flash <part> <file>|rollback|log|pstore
```

- **零第三方依赖**：本机实测 `tkinter/PyQt5/paramiko/flask` 均未安装，`python3`(3.14)、`ssh/scp` 可用 → 用标准库 `http.server`+`subprocess` 最稳（前端一个 HTML+JS 轮询 /api/state）。
- 关键功能与实现：
  1. **状态面板**：`ssh netrec-ctl status` → JSON（modem state、qrtr 服务、wlan0/ip、dropbear、日志尾部）；
  2. **启动/重试**：分阶段按钮（modem→wifi→ssh），失败给日志；
  3. **刷分区**：host 侧先算 sha256 并显示，设备侧 `dd of=/dev/block/bootdevice/by-name/recovery` 前后校验；**默认禁止写 boot**，刷前二次确认 + 自动保存当前 recovery 的 md5/回滚入口；
  4. **回滚**：`dd if=/cache/netrec-backup/recovery.img`（首次布署时自动备份）；
  5. **日志/取证**：tail `/cache/netrec.log`、读 pstore、导出 dmesg；
  6. **镜像上传**：`scp` 到 `/cache/`（大文件断点续传用 `scp -C` 或分块），带进度/校验。
- **为什么不用 adb-over-Wi-Fi**：distro 路线没有 adbd（除非自己塞 aarch64 adbd）；ssh+dropbear 更通用。hybrid 路线已有 adbd tcp:5555，同一个 GUI 只需换 backend（`subprocess adb -s ip:5555`），所以 GUI 投资两条路线通用。
- **工时**：核心 1 人日（API+SSH 复用+状态/日志/刷写/回滚），打磨 0.5–1 人日 → **1.5–2.5 人日**。

### 3.3 c) 混合（推荐落地形态）

设备：tty1 一行/一屏状态（阶段、IP、dropbear 端口、最后错误）；
host：全部控制/日志/刷写/回滚。二者通过**共享的 `/cache/netrec.log` + dropbear** 关联；设备侧不需要输入设备。

---

## 4. 工作量/风险对比与建议

### 4.1 里程碑与工时（distro 路线，主机准备可并行、零设备风险）

| 里程碑 | 内容 | 设备风险 | 预估 |
|---|---|---|---|
| M0 主机准备 | 下载 v26.06 kernel/firmware（中国镜像，实测 0.3–1 MB/s，秒级~分钟级）；解包 vmlinuz/dtb/modules；7z 提取/整理固件；`apk.static`+qemu 装配最小 initramfs；写 `/init`；bootimg.py 拼 `distro-netrec.img` + 静态校验 | 无 | **0.5–1 人日** |
| M1 首启 | 写 recovery（不动 boot）；观察 tty1/`/cache/netrec.log`：内核→init→显示/控制台→UFS/cache/modem 分区挂载 | 低（可回滚） | 0.5–1 人日 |
| M2 modem/Wi-Fi 链 | qrtr-ns/rmtfs/pd-mapper/tqftpserv/diag-router 起；modem running；qrtr 见 WLFW；ath10k BDF/CAL/FW_READY；wlan0 | 低 | **1–2 人日（最大不确定）** |
| M3 联网/SSH | wpa_supplicant 开放网络→IP→dropbear；host `ssh` 验证；`/cache` 日志落盘 | 低 | 0.5 人日 |
| M4 GUI | host Web 面板（状态/日志/刷写/回滚/上传） | 无 | 1.5–2.5 人日 |
| **合计** | 顺利 **3–4 人日**；含 modem 稳定性调试 **4–7 人日**；若 HL1.0/固件组合翻车需换 stock 固件或改驱动，再 +2–5 人日 | | |

### 4.2 风险表

| 风险 | 等级 | 依据/缓解 |
|---|---|---|
| TZ/PAS 认证拒绝 Xiaomi 签名 modem 固件 | 🟡 中低 | 同 SoC 成功先例 + sagit 2021/2023 Wi-Fi 证据；缓解：首测看 dmesg `q6v5` PAS 错误码；fallback 用 stock 分区固件 |
| HL1.0.c5 与 ath10k 6.0 兼容 | 🟡 中低（R7 原 P0） | 2021 wiki/2023 issue #44 用的就是 HL1.0；固件包 wlanmdsp 与 stock 版本不同（-00462 vs -00351），首测后按 dmesg 切换 |
| 6.0 内核老旧（2022 fork，仅到 6.1 分支） | 🟡 中 | 无维护者；但 recovery 场景不需要新特性；风险=未知 bug，不是路线阻塞 |
| modem 稳定性（dog_hb/崩溃、需 diag-router） | 🟡 中 | issue #28 明确要 diag-router；initramfs 默认起 `qcom-diag`；失败重试/重启 modem |
| recovery 槽启动路径下显示/触摸 | 🟡 中低 | TWRP 已证明自定义 recovery 可启动；panel 驱动内建 + msm 模块；tty1 有 console |
| 无 fastboot/USB 回滚 | ✅ 低 | 只写 recovery，boot 不动；备份恢复镜像 md5 已知；长按电源 10 s 回 Android；每轮只改一个变量 |
| 下载/网络受限 | ✅ 低 | 中国镜像（USTC/NJU/阿里云）实测可用；kernel+firmware 共 52 MB，已实际下载成功 |
| pmbootstrap 依赖/root | ✅ 低 | **本文步骤不依赖 pmbootstrap**（只用 curl/tar/7z/qemu + 现有 `tools/bootimg.py`） |

### 4.3 与 vendor hybrid 对比、以及「值不值得切」

| 维度 | vendor hybrid（当前主线，M2–M6 完成） | distro-kernel（本报告） |
|---|---|---|
| 内核/驱动 | stock 4.4.78 + stock 签名 `qca_cld3_wlan.ko` | pmOS 6.0 fork（带 msm8998 Wi-Fi HACK）+ ath10k_snoc |
| modem 链 | stock PIL/`rmt_storage`/`tftp_server`/`cnss-daemon` | mainline `q6v5_mss` + qrtr/rmtfs/tqftpserv/pd-mapper/diag-router |
| 当前状态 | modem 已 ONLINE；**卡在 stock modem 不广告 `wlan_pd` QMI 服务**（recovery 缺 Android framework 语义） | 未打包未真机；但 Wi-Fi 链有 sagit 2021/2023 成功先例 |
| 剩余工作量 | 0.5–2 人日（但卡点性质未定，可能无限） | 3–7 人日（打包+联调+GUI） |
| 长期可维护性 | 低（绑 stock/A8 环境） | 中（锁 v26.06 归档包；可随时切 v24.12） |
| 回滚/变砖风险 | 低 | 低（同样只写 recovery） |

**建议（明确）**：
1. **立即并行做 M0**（0.5–1 人日、零设备风险、可复用 tools）：下载 v26.06 kernel+firmware、解包、装配 initramfs、拼 `distro-netrec.img` 并静态校验。
2. **hybrid v14 只再推一轮**（验证 `/persist` 修复后 `wlan_pd` 是否出现）。若仍无 → 转 distro M1 真机首测。
3. **GUI 全部投资在 host 侧**（1.5–2.5 人日），hybrid/distro 共用，仅是 backend 从 `adb` 换 `ssh`。
4. 若 distro 首测在 M2 卡住（modem 起不来/PAS 报错），先用 §2.3 方案 B（stock 固件）对照；两者都不行才回退 hybrid/其它。
5. **不要**把「现成发行版」当成「刷个镜像就完事」——sagit 没有官方镜像且已归档；这项目的正确形态是**发行版内核产物 + 自建 recovery initramfs + host GUI**。

---

## 5. host 侧可执行步骤（本机已验证的工具链）

> 本机环境：Arch，无 sudo；python3 3.14、ssh/scp、gcc/make、cpio/gzip/xz、**qemu-aarch64-static 8.2.2**、**7z 26.06**、`tools/bootimg.py`；无 dtc、无 tkinter/PyQt、无 pmbootstrap、无 apk。
> 网络：`mirror.nura.eco` 限速约 10–15 KB/s（不可用）；**中国镜像可用**：`https://mirrors.ustc.edu.cn/postmarketos/`、`https://mirror.nju.edu.cn/postmarketos/`（实测 200–280 KB/s），Alpine 用 `https://mirrors.aliyun.com/alpine/`、`https://mirrors.ustc.edu.cn/alpine/`（约 0.3–1 MB/s）。大文件放 `$HOME/mi6-src/`（已建，不入 git）。

### 5.1 下载（实测命令）

```bash
mkdir -p ~/r12-src/{pkg,fw} && cd ~/r12-src/pkg
PM=https://mirrors.ustc.edu.cn/postmarketos/v26.06/aarch64
curl -fsSLO $PM/linux-postmarketos-qcom-msm8998-6.0-r3.apk      # 12,364,877 B
curl -fsSLO $PM/firmware-xiaomi-sagit-1-r2.apk                  # 39,725,744 B
curl -fsSLO $PM/device-xiaomi-sagit-6-r0.apk                    # 2,783 B
curl -fsSLO $PM/pd-mapper-1.1-r0.apk
curl -fsSLO $PM/qcom-diag-0_git20250324-r1.apk
# Alpine 用户态（v3.24）：qrtr/qrtr-libs/rmtfs/tqftpserv/msm-modem*/wpa_supplicant/iw/dropbear/busybox-static/kmod/e2fsprogs/dosfstools/libnl3/zstd-libs/eudev-libs/liblzma/xz...
```

### 5.2 解包内核/DTB/模块（apk = gzip tar，✅ 已验证）

```bash
tar -xzf linux-postmarketos-qcom-msm8998-6.0-r3.apk \
    boot/vmlinuz boot/dtbs/qcom/msm8998-xiaomi-sagit.dtb lib/modules
# 校验：vmlinuz 是 gzip（解压 ≈14.27 MB）；dtb 74,714 B 含 "xiaomi,sagit"/"modem.mbn"
file boot/vmlinuz boot/dtbs/qcom/msm8998-xiaomi-sagit.dtb
```

### 5.3 固件准备（两条路，推荐 A）

```bash
# A) 固件包（= 社区已验证组合）：解出 modem.mbn/mba.mbn/wlanmdsp.mbn/modemuw.jsn/board-2.bin/firmware-5.bin
tar -xzf firmware-xiaomi-sagit-1-r2.apk lib/firmware
# 部署到设备 /cache/netrec-fw/（从 Android root shell / 现有 SSH 通道推 58 MB）：
#   adb/ssh push → /cache/netrec-fw/{modem.mbn,mba.mbn,wlanmdsp.mbn,modemuw.jsn,board-2.bin,firmware-5.bin}

# B) 零传输：从本机备份的 modem.img 抽 stock 固件（✅ 7z 实测可读 FAT16/4K sector）
7z x -o fw-stock $HOME/mi6-backup/partitions/modem.img \
   'image/mba.mbn' 'image/modem.mdt' 'image/modem.b??' 'image/modemuw.jsn' 'image/wlanmdsp.mbn' 'image/bdwlan.bin'
# initramfs 里挂 modem 分区 + 软链（见 §2.5 方案 B）
```

### 5.4 装配最小 initramfs（无 root；✅ 本机已跑通 apk.static 离线装配）

```bash
# 1) 取 apk.static（Alpine main aarch64，2.55 MB）并用 qemu 跑起来（已验证：apk-tools 3.0.12-r0 for aarch64）
tar -xzf apk-tools-static-3.0.12-r0.apk sbin/apk.static
qemu-aarch64-static sbin/apk.static --version

# 2) 本地仓（apk 3 的仓库布局是 <repo>/aarch64/APKINDEX.tar.gz + *.apk）
mkdir -p repo/aarch64 && cp *.apk repo/aarch64/ && tar -czf repo/aarch64/APKINDEX.tar.gz -C idxdir APKINDEX

# 3) 离线装到 initroot（--usermode 是关键，无需 root/无需 chroot）
qemu-aarch64-static sbin/apk.static --usermode --root "$PWD/initroot" --initdb \
  --arch aarch64 --allow-untrusted --repository "file://$PWD/repo" \
  add busybox-static musl kmod e2fsprogs dosfstools qrtr qrtr-libs rmtfs tqftpserv \
      pd-mapper qcom-diag wpa_supplicant iw dropbear libnl3 zstd-libs eudev-libs
# 实测：qrtr-lookup 可在 qemu 下运行（`qemu-aarch64-static -L initroot initroot/usr/bin/qrtr-lookup`）
# 备选（无 qemu）：apk 就是 gzip tar，tar -xzf 到 initroot 手工补齐依赖即可

# 4) 放入内核模块（可全量 4.1 MB .xz 或按需挑）与固件小件；写 /init（§2.5 骨架）；生成 cpio
( cd initroot && find . | cpio -o -H newc ) | gzip -9 > initramfs.cpio.gz
```

### 5.5 拼 recovery.img（bootimg v0，参数全部取自 pmOS deviceinfo；✅ 与 stock recovery 头逐项一致）

```bash
cat boot/vmlinuz boot/dtbs/qcom/msm8998-xiaomi-sagit.dtb > Image.gz-dtb
python3 $HOME/mi6-netrec/tools/bootimg.py repack \
  --kernel Image.gz-dtb --ramdisk initramfs.cpio.gz \
  --base-addr 0x0 --kernel-offset 0x8000 --ramdisk-offset 0x1000000 --tags-offset 0x100 \
  --pagesize 4096 --os-version 0x10000133 \
  --cmdline "clk_ignore_unused console=tty1 modprobe.blacklist=ipa" \
  --partition-size 67108864 -o distro-netrec.img

# 静态校验（全部不碰手机）
python3 tools/bootimg.py info distro-netrec.img        # magic/头/偏移/尺寸、kernel trailing=74,714
python3 tools/bootimg.py unpack distro-netrec.img -o chk && \
  tail -c 74714 chk/kernel | head -c4 | xxd            # 应为 d00d feed（dtb magic）
md5sum distro-netrec.img; ls -l distro-netrec.img      # 预计 ~12–20 MB ≤ 64 MiB
```

### 5.6 真机写入/回滚/日志（每轮只改一个变量）

```sh
# 写入（在 Android 内临时 root shell / 现有 SSH 通道；**只写 recovery**）
dd if=/sdcard/distro-netrec.img of=/dev/block/bootdevice/by-name/recovery bs=1M; sync
reboot recovery                      # 失败：长按电源 10 s 回 Android

# 回滚（boot 从未改动，Android 始终可启动）
dd if=/sdcard/recovery-stock.img of=/dev/block/bootdevice/by-name/recovery bs=1M; sync
# 备份 md5: <stock-recovery-md5>（artifacts 与设备当前一致，见 docs/decisions.md）

# 日志回收（主通道）
从 Android root shell: mount /cache 或直接 cat /cache/netrec.log
# 次通道：tty1 屏幕；pstore（ramoops@0xac000000 2 MiB，console 0x80000；注意 stock Android 读的是 0xb0000000/4 MiB，跨系统读取需改 DTS 🟡）
```

### 5.7 与 pmbootstrap 的关系

- 理论上可用：`pmbootstrap` 现由 `gitlab.nura.eco/nura/pmbootstrap` 维护（README 未列 root/sudo 要求；需要 python3.10+、openssl、git 2.46+、kpartx、losetup、ps、tar；`/tmp` 需 exec）。用 `pmbootstrap init` 选 `xiaomi-sagit`（archived 设备通常需手输 codename 🟡）+ v26.06 channel，可 `pmbootstrap build` / 生成 boot.img/initramfs。
- **但本报告不需要它**：我们对内核/固件只取预编译 apk，initramfs 用 `apk.static` 离线装配（已实测），boot.img 用仓库内 `tools/bootimg.py`（已实测）；避免 pmbootstrap 的磁盘（>10 GB）、网络与 loop 设备需求。

---

## 6. 未证实/待真机验证清单

| # | 项 | 目标 | 验证方法 |
|---|---|---|---|
| 1 | pmOS 6.0 内核 + 本机 recovery 槽能否启动到 initramfs | M1 | tty1 状态行 / /cache 日志 |
| 2 | 显示（DRM panel + fbdev console）在 recovery 路径下是否工作 | M1 | tty1 出字；`/sys/class/graphics/fb0` |
| 3 | Xiaomi 签名 modem 固件在 q6v5_mss 下过 PAS/TZ | M2 | dmesg `qcom-q6v5-mss`、`/sys/class/remoteproc/*/state` |
| 4 | 固件包 HL1.0.c5-00462 vs stock -00351 哪个能到 FW_READY | M2 | dmesg `qmi ... board_id`、`FW_READY`、`wlan0` |
| 5 | qrtr 链（rmtfs/pd-mapper/tqftpserv/diag-router）顺序与持久性 | M2 | qrtr-lookup 服务列表、modem 是否重复崩 |
| 6 | board-2.bin（固件包版）在 sagit board_id 下命中；raw board.bin 兜底 | M2 | dmesg BDF download / CAL |
| 7 | `/cache` 预放 58 MB 固件 + 软链 layout 的正确性 | M0/M2 | init 日志 |
| 8 | host GUI 与设备 dropbear/文件上传/刷写/回滚联调 | M4 | 端到端演练（先只读） |

---

## 7. 参考（本报告引用的主要来源；逐条证据与命令输出见 `recon/r12-notes.md`）

- Nura（原 postmarketOS）：改名公告 <https://nura.eco/blog/2026/09/27/nura-rename/>；pmaports 新仓 <https://gitlab.nura.eco/nura/pmaports>（v26.06 分支的 `device/testing/device-xiaomi-sagit/`、`device/testing/linux-postmarketos-qcom-msm8998/`、`device/testing/firmware-xiaomi-sagit/`）；归档 MR <https://gitlab.nura.eco/nura/pmaports/-/merge_requests/8883>；归档政策博客 <https://postmarketos.org/devel/2026/03/24/archiving-unmaintained-devices/>
- pmOS/Nura wiki：sagit 页 <https://wiki.nura.eco/wiki/Xiaomi_Mi_6_(xiaomi-sagit)>、MSM8998 页 <https://wiki.nura.eco/wiki/Qualcomm_Snapdragon_835_(MSM8998)>；sagit 页修订 rev 23925（2021-11-25，Wi-Fi 入列）
- 内核 fork：<https://gitlab.com/msm8998-mainline/linux>（commit `90169e6e…` 的 sagit DTS；`ath10k/qmi.c:1007` 的 fake-MSA-ready HACK；issue #44 Mi6 Wi-Fi、#28 HACK/diag-router、#46 Mi6 显示/触摸、#15/#26/#27/#34 modem 稳定性）
- pmaports issue #2536「Unable to use WiFi on sagit」<https://gitlab.com/postmarketOS/pmaports/-/work_items/2536>
- 包与索引：`https://mirrors.ustc.edu.cn/postmarketos/v26.06/aarch64/`（`APKINDEX.tar.gz`、kernel/firmware/device apk）；Alpine v3.24 `https://mirrors.aliyun.com/alpine/v3.24/{main,community}/aarch64/`；镜像列表 <https://mirrors.nura.eco/>
- 启动镜像事实：`tools/bootimg.py info` 对 stock `recovery.img` 的解析（header v0/4096/偏移/kernel trailing=5,390,259 = appended DTB）
- 本项目交叉引用：`docs/mainline-linux.md`（R7）、`docs/mainline-wifi-boot.md` + `recon/r11-notes.md`（R11 源码行级证据）、`docs/decisions.md`（hybrid 决策）、`recon/r10-notes.md`（hybrid v7 卡点：modem ONLINE 但无 `wlan_pd`）
