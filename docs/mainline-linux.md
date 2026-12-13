# 主线 Linux（mainline）+ ath10k_snoc 提供 Wi-Fi 的可行性（sagit / msm8998 / WCN3990）

> R7 调研产出 · 2026-12-12 · 作者：r7-mainline-linux（task-8）
> 交付：`docs/mainline-linux.md`（本文件）、`recon/r7-notes.md`（证据簿）
> 方法：**纯主机侧静态取证 + 上游源码/文档检索，未操作手机**。
> 标记：✅ 已证实（引到源码/文档/实测）· 🟡 未证实/需真机或补证 · ❌ 已证伪/不可用。

---

## 0. 结论速览

| 问题 | 结论 |
|---|---|
| 主线能不能在 sagit 上跑起来（内核/存储/触摸/显示基础） | ✅ **能，而且是上游原生支持**：`msm8998-xiaomi-sagit.dts` 自 6.2 起在主线，UFS/触摸/蓝牙/按键/regulator/ramoops 都有；上游还有 msm8998 mdss/dpu/DSI 与 `panel-jdi-fhd-r63452` 驱动（但 saga DTS 尚未接显示节点） |
| 主线 Wi-Fi（ath10k_snoc + WCN3990）能不能通 | 🟡 **技术路线成立、有同 SoC 先例，但 sagit 属首次 bring-up，成功率中等偏低**。硬前置是 **MPSS(modem) 必须先在 mainline 下启动**（WLAN DSP 在 modem 里，不在 WCN3990 上），而 saga DTS **没有启用 modem**、OEM 固件版本偏老（`WLAN.HL.1.0.c5`，而上游只提供 HL2.0/HL3.x 参考） |
| 最大障碍 | ① 主线 `q6v5_mss` 启动 **Xiaomi 签名的 modem 固件**（PIL/metadata/TZ 认证）能否过；② WLFW 用户态链 `rmtfs + tqftpserv + pd-mapper + qrtr` 四件套在无 systemd 的精简 initramfs 里自建；③ OEM `wlanmdsp.mbn`=HL1.0.c5 与 ath10k(WCN3990 HL2.0 代码) 的兼容性 **未证实** |
| 值不值得现在做 | **不推荐作为当前主力**。两条路线（hybrid-TWRP / mainline）**共同硬前置都是「modem 先起」**；hybrid 复用 stock 内核里已验证的 PIL 链（R6 已闭环），mainline 则要重写整条底层 + 多 4 个 daemon + 未验证固件版本。**建议：先完成 hybrid 到真机验证（M7–M10），mainline 作为 Plan B 并行做“零风险主机侧准备”** |
| 什么时候转 mainline | hybrid 在 recovery 内 modem 起不来且无法解决；或用户愿以 mainline 为长期目标（可维护、不依赖 Xiaomi 签名模块），并接受 3–6 人日（顺利）到 1–2 周（含固件兼容调试）与多次真机重启 |

---

## 1. 主线对 msm8998 / sagit 的支持现状

### 1.1 上游 DTS 存在且持续维护 ✅

主线上游文件：[`arch/arm64/boot/dts/qcom/msm8998-xiaomi-sagit.dts`](https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git/tree/arch/arm64/boot/dts/qcom/msm8998-xiaomi-sagit.dts)（初版 2022-11-12，作者 Dzmitry Sankouski，`compatible = "xiaomi,sagit"`、`qcom,board-id = <30 0>`）。

| 组件 | 上游 sagit DTS / msm8998.dtsi 状态 | 备注 |
|---|---|---|
| UFS（1da4000.ufshc） | ✅ `&ufshc`/`&ufsphy` `status="okay"` + 4 路 supply；2023-09-05 还有 “correct UFS pad supply” 修正 | pmOS 实测 storage 可用 |
| USB（qusb2phy/usb3） | ✅ peripheral high-speed（对本项目无意义——USB 数据坏） | — |
| 触摸（syna rmi4-i2c @ blsp1_i2c5） | ✅ 可见 pmOS `modules-initfs` 带 `rmi_i2c` | 触摸可用=可做交互 |
| 蓝牙（WCN3990-bt @ blsp1_uart3） | ✅ 节点完整（vddio/vddxo/vddrf/vddch0） | 与 wifi 同芯片，旁证供电/时钟链 |
| 按键/霍尔/regulator（PM8998/PMI8998/PM8005） | ✅ | — |
| **Wi-Fi 节点（wifi@18800000）** | ✅ **dtsi 里已有，sagit 已 enable 且 4 路 vdd 齐全**（见 §1.2） | 关键 |
| **modem/MSS（remoteproc@4080000）** | ❌ dtsi 里有 `qcom,msm8998-mss-pil` 节点但 `status="disabled"`；**sagit DTS 没有 `&remoteproc_mss` 覆盖** | **wifi 必须的硬前置（见 §2）** |
| 显示（mdss/dpu/dsi） | 🟡 上游 msm8998.dtsi 已有 `display-subsystem@c900000`（`qcom,msm8998-mdss` / `qcom,msm8998-dpu`）、DSI PHY 10nm；上游也有 `panel-jdi-fhd-r63452.c` 驱动；**但 sagit DTS 只留了 mdss_dsi 的 3 个 pinctrl 状态，没有 panel/DSI 节点** | 最小产物可用 simplefb 代替（§3.3） |
| ramoops/pstore | ✅ sagit DTS 预留 `ramoops@ac000000`（2 MB，console 0x80000） | 与 stock Android 的 ramoops 地址不同（§3.3） |
| bootloader 选板 | ✅ `qcom,board-id = <30 0>`（append-dtb 时 ABL 用它选 DTB） | pmOS deviceinfo `deviceinfo_append_dtb="true"` |

### 1.2 Wi-Fi 节点细节（mainline 侧已“就绪”）✅

来源：[`msm8998.dtsi`](https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git/tree/arch/arm64/boot/dts/qcom/msm8998.dtsi) `wifi@18800000` + sagit DTS `&wifi`：

```
wifi: wifi@18800000 {
        compatible = "qcom,wcn3990-wifi";
        reg = <0x18800000 0x800000>;  reg-names = "membase";
        memory-region = <&wlan_msa_mem>;          // sagit 覆盖为 0x95715000 / 1 MB
        clocks = <&rpmcc RPM_SMD_RF_CLK2_PIN>;    // cxo_ref_clk_pin
        12× GIC_SPI (413-418,420-425)；
        iommus = <&anoc2_smmu 0x1900>, <&anoc2_smmu 0x1901>;
        qcom,snoc-host-cap-8bit-quirk;
        qcom,no-msa-ready-indicator;              // 6.11 起 msm8998 全局设置（wiki 说明）
};
&wifi {            // sagit
        vdd-0.8-cx-mx-supply = <&vreg_l5a_0p8>;
        vdd-1.8-xo-supply    = <&vreg_l7a_1p8>;
        vdd-1.3-rfa-supply   = <&vreg_l17a_1p3>;
        vdd-3.3-ch0-supply   = <&vreg_l25a_3p3>;
        status = "okay";
};
```

对照 stock DT：stock 里同一硬件是 `qcom,icnss@18800000`（active，qcacld 用）+ `qcom,msm_ath10k_wlan`（compatible `qcom,wcn3990-wifi`，disabled）——主线用的正是后者语义，**DT 侧几乎不用发明新东西**。
⚠️ 注意：`qcom,msa-fixed-perm` **不要加**（ginkgo 实证会跳过 MSA hyp_assign → CAL 后 ~11 ms 整个 MPSS 挂）；sagit/msm8998 dtsi 当前也没有。

### 1.3 pmOS / 社区 port 现状（重要参考，但已归档）

| 资产 | 状态 | 内容 |
|---|---|---|
| `device-xiaomi-sagit`（pmaports `device/testing`） | ✅ 存在但 **archived**（pmbootstrap 默认列表已移除，仍可手输 codename 选到） | 依赖 `linux-postmarketos-qcom-msm8998`、`mkbootimg`；deviceinfo：`deviceinfo_append_dtb="true"`、`deviceinfo_kernel_cmdline="clk_ignore_unused console=tty1 modprobe.blacklist=ipa"`、flash offsets（kernel 0x8000/ramdisk 0x1000000/tags 0x100/pagesize 4096）、`rootfs_image_sector_size=4096`（UFS） |
| `firmware-xiaomi-sagit` | ✅ 存在 | 提供 `ath10k/WCN3990/hw1.0/{board-2.bin,firmware-5.bin}`、`qcom/msm8998/xiaomi/{wlanmdsp.mbn,modem.mbn,mba.mbn,modemuw.jsn,adsp.mbn,slpi_v2.mbn,…}`，来自 [dsankouski/firmware-mainline-xiaomi-mi6](https://github.com/dsankouski/firmware-mainline-xiaomi-mi6)（README 明说“mainline 5.6+ 的 Wi-Fi/蓝牙所需固件”） |
| `linux-postmarketos-qcom-msm8998` | ✅ 包存在，但内核停在 **6.0**（fork：gitlab.com/msm8998-mainline/linux） | config 含 `ATH10K_SNOC=m`、`QRTR=m`、`DRM_MSM=y`、`DRM_PANEL_JDI_R63452=y`、`PINCTRL_MSM8998=y`；`FB_SIMPLE` 未开 |
| pmOS wiki（SoC 页，[MSM8998](https://wiki.postmarketos.org/wiki/Qualcomm_Snapdragon_835_(MSM8998))） | ✅ 有价值 | 组件表 **Wi-Fi: Works**（SoC 级）；另有专门 WLAN 章节给出主线 wifi 的完整前置（modem + 固件 + pd-mapper/tqftpserv/qrtr/rmtfs + diag-router），见 §2 |
| pmOS wiki（[sagit 设备页](https://wiki.postmarketos.org/wiki/Xiaomi_Mi_6_(xiaomi-sagit))） | 🟡 自相矛盾 | 功能表 **Wi-Fi: Untested**；正文“5.15-rc5 已知可用”清单里却列了 Wi-Fi（该清单与 OnePlus 5 页面高度雷同，疑复制）。**sagit 上主线 wifi 是否有过真机验证，未证实** |

### 1.4 主线路线需要补的 DTS/驱动改动（相对现状）

1. **启用 modem**：`&remoteproc_mss { firmware-name = …; status = "okay"; }`（§4.3 给了片段）。
2. 观察通道：可加 `simple-framebuffer`（用已预留的 `cont_splash_mem@0x9d400000`）或改 ramoops 地址（§3.3）。
3. 可选：显示/触摸（上游 mdss + panel 驱动已具备，补 saga panel 节点即可做真 UI；对最小产物非必需）。

---

## 2. WCN3990 + ath10k_snoc 的固件/启动需求（为什么 Wi-Fi 必须先有 modem）

### 2.1 架构：WLAN DSP 在 MPSS 里，不在 WCN3990 上 ✅

多个独立来源一致：

- 上游 `ath10k/qmi.c` 里有 `qcom_register_ssr_notifier("mpss", …)` —— **WLFW QMI 服务与 modem 生命周期绑定**；
- ginkgo（SM6125，同为 WCN3990+ath10k_snoc，2026-08 打通）文档一句话结论：**“The WLAN DSP lives in MPSS”**，没有 `rmtfs` + `remoteproc_mpss` 启动，QRTR 里永远没有 WLFW，ath10k 永远停在 “waiting for firmware”；
- jhugo（msm8998 Lenovo C630）Wi-Fi README 与 pmOS MSM8998 wiki WLAN 章节：需要 MSS remoteproc + `wlanmdsp.mbn` 放进 modem 固件同目录 + `pd-mapper/rmtfs/tqftpserv/qrtr`；
- linux-firmware `WHENCE` 把 `qcom/sdm845/wlanmdsp.mbn` 等做成指向 `ath10k/WCN3990/hw1.0/wlanmdsp.mbn` 的软链，而 Baryshkov 的 DT 说明明确写：**“On WCN3990 platforms actual firmware, wlanmdsp.mbn, is sideloaded to the modem DSP via the TQFTPserv.”**

所以主线 Wi-Fi 的因果链是：

```
q6v5_mss 启动 MPSS（先 mba.mbn，再 modem 镜像；Xiaomi 签名 → TZ 认证）
   → modem 里 WLFW 服务上线（QRTR，AF_QIPCRTR）
   → ath10k_snoc probe（regulators/MSA/SMMU 就绪）
   → QMI handshake：MSA info → MSA ready → BDF download → 等 FW_READY
       ├─ modem 经 TQFTP 向 AP 取 wlanmdsp.mbn（AP 侧跑 tqftpserv）
       └─ BDF/board 文件由 AP 读出来经 QMI 下发（ath10k 自己的 board-2.bin/board.bin）
   → wlan0 → wpa_supplicant/iw
```

### 2.2 主线需要的用户态组件（4+1 件套）✅（pmaports 都有对应包）

pmaports 的 `modem/` 目录下确认存在这些包（可直接取用/移植）：

| 组件 | pmaports 包 | 作用 |
|---|---|---|
| `qrtr`（qrtr-ns + libqrtr） | `modem/qrtr` 1.1 | QMI（`AF_QIPCRTR`）传输命名服务 |
| `rmtfs` | `modem/rmtfs` | 把 modemst（EFS/NV）映射给 modem；**不跑 → modem ~40 s 后 fatal，WLFW 不出现**（ginkgo 实证） |
| `tqftpserv` | `modem/tqftpserv` 1.1 | 给 modem 提供 `wlanmdsp.mbn`（`/readonly/firmware/image/...` → AP `/lib/firmware`） |
| `pd-mapper` | `modem/pd-mapper` | 向远程子系统广播 protection-domain 服务表（servreg） |
| `qcom-diag`（diag-router） | `modem/qcom-diag` | “MSS 反复崩时”用的诊断路由（pmOS wiki 建议先起它再起上面服务，条件启用） |

> 对照 stock/Android：这 4+1 件套正是 `cnss-daemon + tftp_server + rmt_storage + pd-mapper` 的主线等价物；**hybrid 路线继续用 stock 二进制，mainline 路线必须换这套**（§2.5）。

### 2.3 sagit 需要的固件清单

| 文件 | 来源 | 主线放法 | 状态 |
|---|---|---|---|
| `mba.mbn`（230,056 B） | stock modem 分区 `/firmware/image/` | `/lib/firmware/qcom/msm8998/xiaomi/mba.mbn`，DTS `firmware-name` 指向 | ✅ 备份里有 |
| modem 主镜像 | stock 是 split 的 `modem.mdt`+`modem.bXX`；pmaports 用 **pil-squasher** 合成单文件 `modem.mbn` | 单文件 `modem.mbn` 或直接给 `modem.mdt`（split 也能被 `qcom_mdt_load` 加载） | ✅/🟡 squash 流程待跑 |
| `modemuw.jsn` | stock modem 分区 / pmaports 固件包 | 与 modem 固件同目录（jhugo/pmaports 都这么放） | 🟡 主线是否必需未验证 |
| **`wlanmdsp.mbn`（3,384,508 B，`WLAN.HL.1.0.c5-00351-QCAHLSWMTPLZ-4`）** | stock modem 分区（R1 md5 `8b662a00…`） | 与 modem 固件同目录，供 tqftpserv 供给；**不要用 linux-firmware 的 HL2.0 版** | ✅ 备份里有 |
| `firmware-5.bin`（60 B 特性描述文件） | linux-firmware `ath10k/WCN3990/hw1.0/`（当前与 OnePlus5 仓库同一 60 B，仅时间戳 u32 不同） | `/lib/firmware/ath10k/WCN3990/hw1.0/` | ✅ 可直接用 🟡（HL1.0 兼容性见 §2.4） |
| BDF：`board.bin`（raw）或 `board-2.bin`（IE 封装） | stock modem 分区 `bdwlan.bin`(19,152 B) + 10 个变体（`bdwlan.b04/.b07/.b09/.b0a/.b0b/.102/.104/.105/.106/.108`） | 用 [qca-swiss-army-knife](https://github.com/qca/qca-swiss-army-knife) 的 `ath10k-bdencoder` 把 10 个变体包成 `board-2.bin`（命名 `bus=snoc,qmi-board-id=<变体号>`，`bdwlan.bin`→`ff`；即 jhugo README 脚本），或先退回 raw `board.bin` | 🟡 待主机侧制作 |
| BT | `qca/crbtfw*.tlv`/`crnv*.bin` | 本任务不需要 | — |

### 2.4 版本匹配风险：**HL1.0.c5 vs ath10k 的 HL2.0 参考实现**（最大未证实项 🟡）

- 事实：sagit OEM WLAN FW = `WLAN.HL.1.0.c5-00351`（2017 年 MIUI 固件）；linux-firmware 只有 `WLAN.HL.2.0-01387`（sdm845）与 `HL.3.3`（shikra/qcm2290）；kvalo/ath10k-firmware 亦无 HL1.0 WCN3990 目录。
- 主线 ath10k 的 WCN3990 路径是按 **HL2.0** 写的（`firmware-5.bin` 只有 60 B，只是 WMI/HTT/feature 描述；真正 MAC/PHY 在 `wlanmdsp.mbn`，API 版本主要从 QMI cap 里读）。
- 但 ginkgo 血泪证明 **HL 版本语义差异会以 “vdev-start status=0xffffffff / 整个 modem watchdog” 形式爆发**（HL3.0.2 需要改 WMI_INIT chainmask、BSS peer 顺序、CAL_DOWNLOAD/CAL_REPORT、quiet mode 等）。**HL1.0.c5 比主线参考更老，兼容性未证实**——这可能表现为“QMI 全部成功，然后 MPSS 11 ms 后挂”或 `vdev-start -1`，也可能直接能用。
- 有利先例：同为 msm8998 的 OnePlus 5/5T（pmOS 主线 port，SoC 页标注 Wi-Fi Works）与 Lenovo Yoga C630（jhugo 的 msm8998 主线 Wi-Fi README）都有可用记录，它们大概率也是 HL1.0/HL2.0 代的 OEM 固件——**同一 SoC+芯片组合有成功先例，是这条路线最重要的定心丸**。🟡（OnePlus 5 的 OEM wlanmdsp 版本串未能取到，3.39 MB 文件因网络受限只下了 1.9 MB；建议后续补证）

### 2.5 与 stock（hybrid）链的对应关系

| 层 | hybrid-TWRP（stock 4.4.78） | mainline（7.3.x） |
|---|---|---|
| modem 启动 | stock 内核 PIL（`pil_boot`，R6 已闭环：按需触发 + `/firmware` 先挂） | 主线 `q6v5_mss`（`qcom,msm8998-mss-pil`，`hexagon_mba_image="mba.mbn"`，`metadata`/`mba` 子节点 dtsi 已有） |
| PIL 触发方 | icnss/QMI 栈按需（R6 实证 7.753 s），recovery 里需手工 `cat …/modem/state` 触发 | `remoteproc` 默认 `auto_boot=false`，initramfs 里 `echo start` |
| wlanmdsp 供给 | stock `tftp_server`（QMI-CSI 服务，路径映射见 R6） | `tqftpserv`（同协议主线实现） |
| EFS/NV | stock `rmt_storage` | `rmtfs` |
| BDF/WLFW | stock `cnss-daemon -n -l` | 主线 ath10k 驱动内建（QMI BDF download），无需 daemon |
| WLAN 驱动 | stock `qca_cld3_wlan.ko`（icnss，受 MODULE_SIG_FORCE 约束） | 主线 `ath10k_snoc`（可内建 =y） |
| 用户态联网 | stock wpa_supplicant/iw（Android linker64 依赖） | 任意 aarch64 musl/glibc 用户态（busybox+wpa_supplicant/iw） |

**关键认知：两条路线共享同一个硬前置「modem 必须先跑」，差别只在“用谁家的 PIL/服务实现”。** hybrid 复用 stock 已验证实现；mainline 要自己搭一套。

---

## 3. 启动 / 存储 / 可观测性

### 3.1 UFS 与分区 ✅

- 主线 UFS：`qcom,msm8998-ufshc`（`SCSI_UFS_QCOM` + `PHY_QCOM_UFS`），sagit DTS 已 enable；pmOS 实测“storage 可用”；UFS 逻辑扇区 4 KiB（deviceinfo 显式设置）。
- 本项目备份分区（只读核对）：`boot`/`recovery` 各 **64 MiB**、`modem` 192 MiB、`cache` 256 MiB、`misc` 4 MiB（`$HOME/mi6-backup/partitions/`）。
- initramfs 需要：`SCSI_UFS_QCOM`、`PHY_QCOM_UFS`、`EXT4`、`VFAT`、`EFI_PARTITION`、GPT 自动解析（`/dev/sdaX` 与 `/dev/disk/by-partlabel/*`）。

### 3.2 启动镜像与刷入策略（**只写 recovery 槽，boot 不动**）

- 主线 boot.img 用 Android bootimg v0：`mkbootimg --pagesize 4096`，kernel 传 `Image.gz + msm8998-xiaomi-sagit.dtb` 拼接（append-dtb；pmOS deviceinfo 同款），offsets 用 pmOS deviceinfo 值（kernel `0x00008000`、ramdisk `0x01000000`、tags `0x00000100`）。
- **刷入/回滚策略（风险等级最低）**：
  1. 维持现状：`boot` 分区永不动 → Android 始终可启动（这是恢复能力的根本）；
  2. mainline 只写 **recovery 槽**（64 MiB，够放 kernel+initramfs）；
  3. 从 Android 内临时 root（CVE-2019-2215，R1 已打通）`dd if=mainline.img of=/dev/block/bootdevice/by-name/recovery`；
  4. 测试失败 → 长按电源回 Android → 再 `dd` 回 `partitions/recovery.img`（备份 md5 `<stock-recovery-md5>`）。
- ⚠️ 不要像 pmOS wiki 那样 `fastboot flash boot`——本机 USB 数据不可用，且 boot 槽是唯一的“保命槽”。
- cmdline 建议：`console=ttyMSM0,115200n8 clk_ignore_unused modprobe.blacklist=ipa`（+ 若用 simplefb 再加 `console=tty0`）。“clk_ignore_unused” 是 msm8998 零售机主线启动的已知必需项（pmOS wiki 明确）。

### 3.3 无显示/无触摸下的观察通道（**本项目最关键工程点之一**）

| 通道 | 可行性 | 优点 | 局限/风险 |
|---|---|---|---|
| **A. simplefb 屏幕控制台** | ✅ 大概率可用（🟡 未真机验证） | 直接看 boot log/脚本输出；无需拆机；sagit DTS **已预留** `cont_splash_mem@0x9d400000`（24 MiB）正好是 XBL “Display Reserved” framebuffer；pmOS wiki 给过 framebuffer0 补丁模板；内核只需 `CONFIG_FB_SIMPLE` + `simple-framebuffer` 节点 + `stdout-path=display0` | 依赖 ABL/XBL 在 recovery 启动路径保留 framebuffer（🟡）；只能看不能输入 |
| **B. initramfs → /cache 日志 → 重启回 Android 读** | ✅ 最稳 | `/cache` 是未加密 ext4（256 MiB），主线 `mount -o rw` 写 `netrec.log`；失败/超时后脚本 `reboot`，Android root shell 直接 `cat` 读 | 需要 UFS+ext4 先工作；若在 initramfs 之前就挂则无日志 |
| **C. pstore/ramoops** | 🟡 需改 DTS | 内核 panic/oops 也能留；sagit DTS 已有 ramoops@ac000000(2 MiB) | **stock Android 的 ramoops 在 `0xb0000000`/4 MiB（pstore 日志实证）**，与主线地址不同 → 想“主线崩溃后回 Android 读”必须把主线 ramoops 改到 0xb0000000 且布局兼容，🟡 未验证 |
| **D. UART** | ✅ 但侵入 | TP707(TX)/TP708(RX) 0.5 mm 焊盘，115200 8n1（pmOS wiki 有位置图） | 需拆机/焊接；但一旦接上，所有 bring-up 都变简单（首推给“长期 bring-up”场景） |

**推荐组合**：**A + B 双通道**。initramfs 里先把“上一轮 pstore/上一轮日志”落盘到 /cache，再初始化网络；任何失败路径都写日志 + `sync` + 可选 `reboot`。这样即使 WiFi 起不来，也一定能在下一次 Android 启动后拿到原因，不会“黑屏干等”。

### 3.4 无输入/失败自动回退

- 主线下触摸可用（rmi4 上游驱动 + sagit DTS），但**最小产物不依赖输入**：所有决策自动化（超时 → 降级 → 落盘日志 → reboot）。
- 强制重启手段：长按电源 10 s（与 hybrid 方案相同，用户已熟悉）。
- 建议 initramfs 默认 `panic=10`（命令行）以免 panic 后卡死。

---

## 4. 最小可用产物设计与构建步骤

### 4.1 目标产物定义

`mainline-netrec.img`（写入 **recovery** 槽）：
- 内核：Linux stable `v7.3.8`（2026-12-12 时 kernel.org 最新 stable；[releases.json](https://www.kernel.org/releases.json)）＋ sagit DTB（含 §4.3 的 3 处 patch）＋ 内建 ath10k_snoc/QRTR/UFS/ext4/PSTORE/FB_SIMPLE；
- initramfs（Alpine aarch64 musl 用户态，见 §4.4）：`rmtfs/tqftpserv/pd-mapper/qrtr` + `ath10k firmware + BDF + modem 固件` + `wpa_supplicant/iw + dropbear(或 busybox telnetd)`；
- 启动后动作：挂 cache/加载固件 → 起 4 件套 → 启动 MPSS → 等 WLFW → 启 ath10k → 连开放式 `MyRouter-2.4G/5G` → 静态 IP `192.168.2.240/24` → 起 sshd（22 或 2222）→ 落盘日志并保持在线（用于 dd 传文件/刷分区）。

### 4.2 阶段与工作量（预估）

| 阶段 | 内容 | 掉电/变砖风险 | 预估 |
|---|---|---|---|
| A0 主机侧准备（零设备风险） | 源码/工具链/Bootlin 交叉编译器、defconfig、DTS patch、固件整理（pil-squasher、board-2.bin）、initramfs | 无 | 0.5–1 人日 |
| A1 boot.img 组装 + 静态校验 | `mkbootimg`、解包回读、header/board-id/size 校验（已有 R4 工具可复用） | 无 | 0.5 人日 |
| B **首次 recovery 槽试启动** | 只写 recovery；观察 simplefb/缓存日志；确认内核到 initramfs | 低（boot 不动，可回滚） | 0.5 人日 |
| C modem/PIL + WLFW 联调 | q6v5_mss 认证、rmtfs/tqftpserv/pd-mapper/qrtr、QMI handshake | 低（modem 崩不影响 boot 槽；但需多次重启） | **1–3 人日（最大不确定性）** |
| D wlan0 + 关联 + IP + ssh | 4 件套之后的“最后一公里” | 低 | 0.5–1 人日 |
| **合计** | 顺利 **3–6 人日**；若 HL1.0 兼容性要改 ath10k（对照 ginkgo 的 HL3 血泪史）→ **1–2 周** | | |

### 4.3 构建步骤（可执行骨架）

1) 源码与工具链（本机 **无 sudo**，必须用免安装 tarball 工具链）：

```bash
# 内核：最新 stable
git clone --depth=1 --branch=v7.3.8 https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git
# 工具链：Bootlin aarch64 glibc stable（解压即用，无需 root）
#   https://toolchains.bootlin.com/  -> aarch64--glibc--stable-2024.xx.tar.xz
export PATH=$PWD/aarch64--glibc--stable-2024.xx/bin:$PATH
# 备用：本机 clang 23 可交叉编译目标，但缺 lld/aarch64 binutils（需 sudo 装包，不可行）
```

2) `.config`：直接以 pmOS 已验证的 [config-postmarketos-qcom-msm8998.aarch64](https://gitlab.com/postmarketOS/pmaports/-/raw/master/device/testing/linux-postmarketos-qcom-msm8998/config-postmarketos-qcom-msm8998.aarch64)（6.0 配置）为基础，`make ARCH=arm64 olddefconfig` 后强制内建关键项：

```
CONFIG_ATH10K=y CONFIG_ATH10K_SNOC=y CONFIG_ATH10K_CE=y
CONFIG_CFG80211=y CONFIG_MAC80211=y CONFIG_RFKILL=y
CONFIG_QCOM_Q6V5_MSS=y CONFIG_QCOM_Q6V5_COMMON=y CONFIG_QCOM_Q6V5_PAS=y
CONFIG_QCOM_SCM=y CONFIG_QCOM_SMD_RPM=y CONFIG_QCOM_GLINK=y CONFIG_RPMSG=y
CONFIG_QRTR=y CONFIG_QRTR_SMD=y
CONFIG_SCSI_UFS_QCOM=y CONFIG_PHY_QCOM_UFS=y CONFIG_EXT4_FS=y CONFIG_VFAT_FS=y CONFIG_EFI_PARTITION=y
CONFIG_PSTORE=y CONFIG_PSTORE_RAM=y
CONFIG_FB=y CONFIG_FB_SIMPLE=y CONFIG_FRAMEBUFFER_CONSOLE=y
CONFIG_INPUT_RMI4_I2C=y CONFIG_PINCTRL_MSM8998=y
CONFIG_CFG80211_REQUIRE_SIGNED_REGDB=n  # 不塞 regulatory.db 也能起（或自备签名 regdb）
# 另可在 cmdline 加 cfg80211.ieee80211_regdom=CN 指定监管域
```

3) DTS patch（`arch/arm64/boot/dts/qcom/msm8998-xiaomi-sagit.dts`）：

```dts
/* ① 启用 modem：固件路径按 initramfs 里实际放置方式二选一 */
&remoteproc_mss {
        firmware-name = "qcom/msm8998/xiaomi/mba.mbn",
                        "qcom/msm8998/xiaomi/modem.mbn";   /* pil-squasher 合成单文件 */
        status = "okay";
};
/* 或 split 方式（直接挂 modem vfat）：firmware-name = "modem/image/mba.mbn","modem/image/modem.mdt"; */

/* ② simplefb 屏幕控制台（XBL 已初始化、region 已在 DTS 预留） */
/ {
        chosen { stdout-path = "display0"; };
        framebuffer0: framebuffer@9d400000 {
                compatible = "simple-framebuffer";
                reg = <0 0x9d400000 0 0x2400000>;
                width = <1080>; height = <1920>; stride = <(1080 * 4)>;
                format = "a8r8g8b8";
        };
};

/* ③ 可选：把 ramoops 改到 stock Android 同一物理区 0xb0000000/4MiB，
      以便 mainline 崩溃后回 Android 用 /sys/fs/pstore 读（布局兼容性🟡） */
```

4) 编译与打包：

```bash
make ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- -j$(nproc) Image.gz dtbs
cat arch/arm64/boot/Image.gz arch/arm64/boot/dts/qcom/msm8998-xiaomi-sagit.dtb > Image.gz-dtb
mkbootimg --kernel Image.gz-dtb --ramdisk initramfs.cpio.gz \
  --base 0x00000000 --kernel_offset 0x00008000 --ramdisk_offset 0x01000000 \
  --second_offset 0x00f00000 --tags_offset 0x00000100 --pagesize 4096 \
  --cmdline "console=ttyMSM0,115200n8 console=tty0 clk_ignore_unused panic=10" \
  -o mainline-netrec.img
```

5) 真机（只读/写入 recovery 槽，**boot 不动**）：

```sh
# Android root shell（CVE-2019-2215 临时 root）
dd if=/sdcard/mainline-netrec.img of=/dev/block/bootdevice/by-name/recovery
sync; reboot recovery
# 回滚：dd if=/sdcard/recovery-stock.img of=/dev/block/bootdevice/by-name/recovery
```

### 4.4 initramfs 内容（Alpine aarch64 musl 方案，无需 root/无需安装）

本机无 sudo、无 aarch64 gcc、**但有 clang 23 + `qemu-aarch64-static` 8.2 + python3**（🟡 Alpine 包“纯解包”需要脚本自行提取 `.apk`=tar.gz；也可用 Bootlin 工具链静态编译 busybox/dropbear/wpa_supplicant/libnl）。

必须包含（按用途）：

| 类别 | 内容 | 说明 |
|---|---|---|
| 基础 | busybox-static、musl loader/libs、`/init` 脚本 | 建议 busybox 静态，减少依赖 |
| 网络 | `wpa_supplicant`（或仅 `iw` + libnl 做 open 网络）、`ip`/`udhcpc`、`dropbear`（静态） 或 busybox `telnetd`/`httpd` | 开放 SSID 用 `iw dev wlan0 connect <SSID>` 即可，wpa_supplicant 可选 |
| 存储 | `e2fsprogs`（mount.ext4 可用内核 ext4 即可；e2fsck 可选）、`blkid` | 挂 `/cache`、读 modem 分区 |
| 固件 | `ath10k/WCN3990/hw1.0/{firmware-5.bin,board-2.bin}`、`qcom/msm8998/xiaomi/wlanmdsp.mbn`、`modemuw.jsn` | 小文件直接塞 initramfs |
| modem 大固件 | `mba.mbn`(230 KB)、`modem.mbn`（pil-squasher 输出，数十 MB） | **不塞 initramfs**：从 modem 分区挂载（vfat）或预先放 `/cache/mainline-fw/`，再 `mount --bind` 到 `/lib/firmware/qcom/msm8998/xiaomi` |
| 四件套 | `qrtr`(libqrtr+qrtr-ns)、`tqftpserv`、`rmtfs`、`pd-mapper`（+可选 `qcom-diag`） | 取 pmaports `modem/*` 源码自编（meson/make，依赖 libqrtr；rmtfs 另需 libudev），或解包 pmOS aarch64 二进制包 🟡 |
| 日志 | `/cache/netrec-mainline.log`、超时 reboot | 观察通道 B |

启动脚本顺序（伪码）：

```
挂 /proc /sys /dev /tmp → 挂 cache(ext4,rw) → 落盘上一轮 pstore/日志
挂 modem 分区(ro) → 布置 /lib/firmware（bind 或拷贝）
起 qrtr-ns → rmtfs → pd-mapper → tqftpserv →（可选 qcom-diag）
echo start > /sys/class/remoteproc/remoteprocX/state   # mss；等 WLFW 上线（qrtr-lookup 有 WLFW）
modprobe ath10k_snoc / 已内建则直接等 wlan0
iw dev wlan0 connect MyRouter-2.4G; ip addr add 192.168.2.240/24 dev wlan0
ip route add default via 192.168.2.1; echo 'nameserver 192.168.2.1' >/etc/resolv.conf
起 dropbear / telnetd；日志落盘并 sync
失败路径：写日志→sync→（可选）reboot
```

### 4.5 体积预算（recovery 槽 64 MiB）

| 项 | 估计 |
|---|---|
| Image.gz（msm8998 极简配置） | ~8–14 MiB 🟡 |
| sagit DTB（append 在 kernel 后） | ~100–200 KiB |
| initramfs.cpio.gz（busybox+dropbear+wpa+四件套+firmware，不含 modem 大固件） | ~8–15 MiB 🟡 |
| **合计** | **~20–30 MiB ≪ 64 MiB** ✅（modem 大固件放 /cache 或 modem 分区，不占 bootimg） |

### 4.6 主机环境限制（已实测）

- `sudo` 不可用（“no new privileges” + sudo.conf 属主异常）→ 不能装包/不能 loop mount/不能 pmbootstrap 的 install 步骤；
- 无 aarch64 gcc、无 `ld.lld`（clang 23 可编 aarch64 目标但缺 linker）→ **用 Bootlin tarball 工具链**（免 root）是正解；
- 磁盘：`/home` 仅 7 GiB 可用，`$HOME` 17 GiB，`/tmp` 是 7.8 GiB tmpfs → 内核编译放 `$HOME`；
- 有 `qemu-aarch64-static` 8.2（可用于校验 aarch64 用户态二进制/运行截取的包内脚本，但 chroot 仍需 root，故不推荐重型 chroot 方案）。

---

## 5. 风险对比与建议

### 5.1 mainline vs hybrid-TWRP

| 维度 | hybrid-TWRP（当前主线方案，M2–M6 已就绪） | mainline（本报告） |
|---|---|---|
| 内核 | stock 4.4.78（已验签；唯一能加载 stock 模块的内核） | 自编 7.3.x（无签名约束） |
| WLAN 驱动 | stock `qca_cld3_wlan.ko`（icnss，依赖 MODULE_SIG_FORCE 放行） | 上游 `ath10k_snoc` |
| modem 链 | **stock PIL 实现**（R6 已闭环：按需触发 + `/firmware` 先挂 + `rmt_storage/tftp_server/cnss-daemon`） | 主线 `q6v5_mss` + `rmtfs/tqftpserv/pd-mapper/qrtr`（全新，均未在 sagit 验证） |
| 用户态 | TWRP 3.7 ramdisk（完备，但 Android linker64/ld.config 依赖，需挂 /system） | 自建 initramfs（干净，但全部自研） |
| 新增未知数 | **1 个**：recovery 内 modem 能否 ONLINE（R6 已有可执行触发路径） | **≥5 个**：modem TZ 认证 / HL1.0 兼容 / 4 daemon / 显示观察 / BDF | 
| 回滚 | 恢复 recovery 备份（boot 不动） | **同左**（同样只写 recovery 槽，回滚等价）✅ |
| 变砖风险 | 低 | 低（若严格只写 recovery） |
| 无显示风险 | 中（TWRP UI 可用，但 recovery 内无 Android 服务时日志需 /cache） | 中（可上 simplefb + /cache 双通道，见 §3.3） |
| 工作量（剩余） | **0.5–2 人日**（到 M10 验证） | **3–6 人日（顺利）→ 1–2 周（含兼容调试）** |
| 长期价值 | 低（绑定旧 Android/签名模块，不可维护） | **高**（可维护、可脚本化、可复用为真 recovery/救援系统） |

### 5.2 共享的硬前置（决定一切）

**两条路线都必须让 MPSS(modem) 先跑起来**——这不仅因为 WCN3990 的 WLAN DSP 在 modem 里，也是花粉式“先做 mainline 也许就不需要 modem 了”的误解所在。sagit 上 modem 是 WLAN 的一级前置，没有绕路。
差别在于：stock PIL 是否能在 recovery 触发成功（R6 结论：能，但 `/firmware` 挂载必须早于触发）；而 mainline 还要额外解决 **Xiaomi 签名固件的 TZ 认证 + metadata(.jsn) + 4 个用户态 daemon**。

### 5.3 结论与建议

1. **先完成 hybrid**（M7/M8 → M9/M10 真机验证）。mainline **不推荐现在投入**。
2. **并行做“零设备风险”的主机侧准备**（不碰手机，1 人日以内），把 mainline 从“想法”变成“可试”：
   - 用 `pil-squasher` 从 stock modem 分区备份产出 `modem.mbn`，核对 pmaports firmware 包同名文件大小；
   - 用 `ath10k-bdencoder` 把 10 个 `bdwlan*` 变体包成 `board-2.bin`（`bus=snoc,qmi-board-id=` 命名），或准备 raw `board.bin` 兜底；
   - 编译一版 `Image.gz + sagit dtb + 最小 initramfs`，用现有 mkbootimg 工具做 **boot.img round-trip 静态校验**（R4 工具可复用）；
   - 起草 DTS patch（modem + simplefb）与 initramfs 启动脚本。
3. **触发转 mainline 的条件**（任一）：hybrid 在 recovery 内 modem 无法 ONLINE 且 R6 兜底失败；或 stock 模块/daemon 依赖在 recovery 无法满足；或用户明确要长期 mainline 化。
4. 若转 mainline，执行顺序：**先 B 阶段（能打日志的最小启动）再 C 阶段（modem）最后 D（Wi-Fi）**；每轮只改一个变量（ginkgo 教训：叠加改动会让你分不清是 MSA 还是 CAL 的问题）。

---

## 6. 未证实项与下一步验证

| # | 未证实项 | 优先级 | 验证方法 |
|---|---|---|---|
| 1 | sagit 上主线 Wi-Fi 是否曾被任何人真机验证（wiki 自相矛盾） | P0 | 搜 `msm8998-mainline` issues/MR、dsankouski/degdag 仓库、pmaports MR 3134 讨论；可直接问 OnePlus5 维护者同代固件经验 |
| 2 | OEM `wlanmdsp` = HL1.0.c5 与 ath10k(WCN3990 HL2.0 代码) 的兼容性 | **P0（成败关键）** | 取 OnePlus 5/C630 的 OEM `wlanmdsp.mbn` 版本串对比；主机侧先准备，真机首测看 dmesg（`qmi … BDF/CAL/FW_READY` + 是否 MPSS die） |
| 3 | Xiaomi 签名 modem 固件能否在 mainline `q6v5_mss` 下通过 TZ 认证（+metadata/.jsn 形式） | P0 | 静态：确认 modem 分区 split 文件与 pmaports `modem.mbn` 对应关系；真机：boot 后 `cat /sys/class/remoteproc/remoteproc*/state`、`dmesg | grep q6v5` |
| 4 | 是否需要 `qcom-diag`(diag-router) 才能让 msm8998 modem 稳定 | P1 | pmOS wiki：“MSS 反复崩时”才用；先不加，崩了再加 |
| 5 | simplefb 在 **recovery 槽启动**路径下 XBL 是否保留 framebuffer | P1 | 真机首测：黑屏则看 /cache 日志确认内核是否活 |
| 6 | pstore 跨系统读取（mainline `0xac000000` vs stock `0xb0000000`）布局兼容性 | P2 | 改 DTS 到 0xb0000000/4 MiB 后真机对照 |
| 7 | `firmware-5.bin`(60 B) 是否适用于 HL1.0（ginkgo 用同一 60 B 文件跑 HL3 成功，旁证“可用”） | P1 | 真机看 `qmi cap` 后是否 `FW_READY` |
| 8 | 主线 UFS 挂载 `/cache` ext4 不受 Android 侧影响（无 FBE/verity） | P2 | 静态：cache 未加密 ✅；真机 `mount` 测试 |
| 9 | msm8998 wifi 节点 SMMU SID `0x1900/0x1901` 在 sagit 上是否与 XBL 配置一致 | P1 | 真机看是否 IOMMU fault；对照 stock icnss DT 的 `iommus` |

**下一步（主机侧，零风险，建议 lead 派单）**：
1. 从 `$HOME/mi6-backup/partitions/modem.img` 提取 `image/` 目录，确认 `modem.mdt`+`modem.bXX`+`mba.mbn`+`modemuw.jsn`+`wlanmdsp.mbn` 均存在且 md5 与 pmaports 固件包一致；
2. 跑 `pil-squasher` 与 `ath10k-bdencoder`（两个小工具，可在本机用 Bootlin 工具链编）；
3. 下载 kernel `v7.3.8` tarball + Bootlin 工具链，先出 `Image.gz + dtb`（不含 modem patch，先验证编译链）；
4. 与 R4/R5 工具对接：用现有 mkbootimg round-trip 工具校验 `mainline-netrec.img` 能被正确解析（无需真机）。

---

## 7. 参考资料

- 主线 sagit DTS：[msm8998-xiaomi-sagit.dts](https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git/tree/arch/arm64/boot/dts/qcom/msm8998-xiaomi-sagit.dts)
- 主线 msm8998 dtsi（wifi/ufs/mss/rmtfs 节点）：[msm8998.dtsi](https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git/tree/arch/arm64/boot/dts/qcom/msm8998.dtsi)
- 主线 ath10k SNOC/QMI：[snoc.c](https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git/tree/drivers/net/wireless/ath/ath10k/snoc.c)、[qmi.c](https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git/tree/drivers/net/wireless/ath/ath10k/qmi.c)
- 主线 msm8998 modem remoteproc：[qcom_q6v5_mss.c](https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git/tree/drivers/remoteproc/qcom_q6v5_mss.c)
- linux-firmware WCN3990：[ath10k/WCN3990/hw1.0](https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git/tree/ath10k/WCN3990/hw1.0)（含 `firmware-5.bin`(60 B)、`board-2.bin`、`wlanmdsp.mbn`、`notice.txt_wlanmdsp`）
- pmOS wiki MSM8998（**WLAN 章节是主线 wifi 的权威步骤清单**）：[Qualcomm Snapdragon 835 (MSM8998)](https://wiki.postmarketos.org/wiki/Qualcomm_Snapdragon_835_(MSM8998))
- pmOS wiki sagit（已归档；含 UART 焊盘/启动方式）：[Xiaomi Mi 6 (xiaomi-sagit)](https://wiki.postmarketos.org/wiki/Xiaomi_Mi_6_(xiaomi-sagit))
- pmaports：[device-xiaomi-sagit](https://gitlab.com/postmarketOS/pmaports/-/tree/master/device/testing/device-xiaomi-sagit)、[firmware-xiaomi-sagit](https://gitlab.com/postmarketOS/pmaports/-/tree/master/device/testing/firmware-xiaomi-sagit)、[linux-postmarketos-qcom-msm8998](https://gitlab.com/postmarketOS/pmaports/-/tree/master/device/testing/linux-postmarketos-qcom-msm8998)、`modem/{qrtr,rmtfs,pd-mapper,tqftpserv,qcom-diag}`
- dsankouski（sagit mainline port 作者）固件包：[firmware-mainline-xiaomi-mi6](https://github.com/dsankouski/firmware-mainline-xiaomi-mi6)
- jhugo（msm8998 C630）主线 WCN3990 Wi-Fi README：[jhugo/linux 5.5rc2_wifi/README](https://github.com/jhugo/linux/blob/5.5rc2_wifi/README)
- OnePlus 5（msm8998）主线固件布局：[JamiKettunen/firmware-mainline-oneplus5](https://github.com/JamiKettunen/firmware-mainline-oneplus5)
- ginkgo（SM6125 + WCN3990 + ath10k_snoc，2026-08 打通，HL3 血泪史/分层调试法）：[ginkgo-wifi-complete-2026-08-18.md](https://github.com/Huabin1010/ginkgo-mainline-linux/blob/master/docs/ginkgo-wifi-complete-2026-08-18.md)
- Baryshkov 关于 WCN3990 `wlanmdsp.mbn` 经 TQFTPserv 侧载到 modem DSP 的说明（ath10k `firmware-name` DT 属性 patch 系列）：[linux-wireless RFC](https://marc.info/?l=linux-wireless&m=170663267802484&q=mbox)
- 用户态实现：[qrtr](https://github.com/linux-msm/qrtr)、[rmtfs](https://github.com/andersson/rmtfs)、[pd-mapper](https://github.com/andersson/pd-mapper)、[tqftpserv](https://github.com/linux-msm/tqftpserv)、[diag](https://github.com/andersson/diag)、[pil-squasher](https://github.com/andersson/pil-squasher)、[qca-swiss-army-knife](https://github.com/qca/qca-swiss-army-knife)
- 工具链：[Bootlin toolchains](https://toolchains.bootlin.com/)；内核版本：[kernel.org releases](https://www.kernel.org/releases.json)
- 本机材料：`docs/wifi-stack.md`（R1 芯片/固件链）、`docs/modem-chain.md`（R6 stock modem 链，本项目内交叉引用）、`docs/decisions.md`、`recon/r1-notes.md`、备份分区 `$HOME/mi6-backup/partitions/`
