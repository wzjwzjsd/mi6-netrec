# 主线 Linux 怎么拉起 WCN3990 Wi-Fi（sagit / msm8998）——能不能绕开 vendor 栈的 modem 卡点

> R11 溯源产出 · 2026-12-12 · 作者：r11-mainline-wcn3990（task-12）
> 方法：**纯主机侧源码/文档取证 + 联网检索，未操作手机**。源码按 **Linux v6.12 LTS** 逐行引用（master / 7.x 已抽查，状态相同）；行号均为 v6.12 tag。
> 标记：✅ 已证实（引到源码/文档）· 🟡 未证实（需真机或补证）· ❌ 已证伪
> 相关：`docs/mainline-linux.md`（R7 初版，本文件修正其 3 处结论）、`recon/r11-notes.md`（本文证据簿）

---

## 0. 结论速览

| # | 问题 | 结论 |
|---|---|---|
| 1 | mainline 的 WCN3990 启动链 | ✅ **QMI WLFW 客户端 + SNOC CE 数据面**。上电/regulator → QMI 找 WLFW 服务（QRTR）→ host_cap → MSA info/授权/ready → QMI cap 读 chip/board id → 读 `board-2.bin` 并 **QMI BDF download** → CAL report → 等 `FW_READY` → 才 `ath10k_core_register` → 开 regulator → QMI WLAN_CFG/WLAN_MODE → 读 60 B `firmware-5.bin` → HTC/WMI over CE → `wlan0`。**不用 BMI。** |
| 2 | 是否依赖 modem/MSS？ | ✅ **硬依赖**。WCN3990 的 WLAN DSP 在 **MPSS（modem）** 里，`wlanmdsp.mbn` 由 **modem 固件**经 TQFTP 从 AP 用户态 `tqftpserv` 拉取；主内核 ath10k **不读也不下载** `wlanmdsp.mbn`（源码里 0 处引用；`firmware-5.bin` 带 `NON_BMI` 位，注释就是 “Firmware load is done externally”）。同时**不能绕开 modem 本身**，mainline 只是把 vendor 用户态栈换成 `qrtr-ns + rmtfs + pd-mapper + tqftpserv` 四件套。 |
| 3 | 能否绕开“modem 一直 OFFLINING / 没人触发 subsystem_get”的卡点？ | 🟡 **能绕开“触发者不确定”这一层，但绕不开 modem**：mainline 用 `remoteproc` 显式 `echo start > state`（或 auto_boot），不依赖 Android 的 `subsystem_get()`/wificond/QMI 客户端。代价是新增 **q6v5_mss 的 TZ 签名认证 + 4 个 daemon + HL1.0 兼容性** 三个新风险。 |
| 4 | sagit 主线 DTS/支持 | ✅ 上游有 [`msm8998-xiaomi-sagit.dts`](https://github.com/torvalds/linux/blob/v6.12/arch/arm64/boot/dts/qcom/msm8998-xiaomi-sagit.dts)，`wifi@18800000` **已 enable**，1 MB MSA（0x95715000）、SMMU（0x1900/0x1901）、UFS、触摸、BT 齐全；**缺口**：① modem（`remoteproc@4080000`）默认 disabled、sagit 未 enable；② `&wifi` 只给 4 路 vdd（驱动要 5 路，第 5 路靠 dummy regulator 兜底，建议补 ch1）；③ 显示 panel 未接；④ 无 `firmware-name`/calibration-variant。 |
| 5 | 有无先例 | ✅ **有**：同 SoC 的 OnePlus 5/5T（pmOS/主线）与 Lenovo C630（jhugo）都跑通过；**sagit 自己**在 2021 年 degdag 的 5.15 port（`W.I.P_sagit_mainline`）里也已把 `&remoteproc_mss`+`&wifi` 打开并被 pmOS 设备页记为 “Wi-Fi working” 🟡（页面自相矛盾，但 DTS 动作明确）。 |
| 6 | 方案排序 | **a) mainline recovery：可行，3–6 人日起**（最大风险：modem TZ 认证 + HL1.0.c5 兼容 + 无显示）；**b) 把 ath10k_snoc backport 到 stock 4.4**：❌ 不可行（需连带 QRTR/remoteproc/mac80211 全套，月级）；**c) vendor recovery 里跑用户态“类 mainline 加载器”**：❌ 不可行（stock 内核**无 ath10k、无 AF_QIPCRTR**）；其现实等价物 = 当前 hybrid 路线（显式触发 modem + stock icnss/cnss-daemon）。 |

**一句话**：mainline 不是“不需要 modem 的 Wi-Fi”，而是“不依赖 Android/QMI 用户态来点火 modem 的 Wi-Fi”。对我们项目，它的价值是把 recovery 里的**不确定性**（谁触发 modem、`/firmware` 是否早挂）换成**确定性**（remoteproc 显式 start + 4 个自控 daemon），代价是自建整条 mainline 启动/固件链。

---

## 1. mainline `ath10k_snoc` 的 WCN3990 启动链（源码级）

### 1.1 固件文件：谁读、走什么总线/协议

| 文件（放 `/lib/firmware/...`） | 谁读 | 通道 | 作用 |
|---|---|---|---|
| `ath10k/WCN3990/hw1.0/firmware-5.bin`（**60 B**） | **host 内核 ath10k** | `request_firmware()`（普通固件加载） | 仅元数据：timestamp / feature bits / WMI、HTT op version。**不含 MAC/PHY 固件体**；`NON_BMI` 位 = 固件由外部（modem）加载 |
| `ath10k/WCN3990/hw1.0/board-2.bin`（或回落 `board.bin`） | **host 内核 ath10k** | `request_firmware()` → 再经 **QMI WLFW BDF_DOWNLOAD** 交给 WLAN 固件 | BDF/板级校准数据（每 board-id 一个 IE） |
| `qcom/msm8998/xiaomi/wlanmdsp.mbn`（3.38 MB） | **modem 固件（MPSS/Q6）**，不是内核 | **TQFTP over QRTR**（modem 是 client，AP 用户态 `tqftpserv` 是 server） | WCN3990 真正的 WLAN 固件本体（`WLAN.HL.*`） |
| `qcom/msm8998/xiaomi/{mba.mbn,modem.mdt|modem.mbn,modem.bXX}` | **host 内核 q6v5_mss**（remoteproc） | `request_firmware()` + SCM/PAS | 把 MPSS 拉起来（mba 先跑，再 modem 镜像） |
| （可选）`ath10k/cal-*.bin`、`pre-cal-*.bin` | host ath10k | `request_firmware()` 可选 | 有则下发；sagit 无，走 modemst NV（`rmtfs`） |

源码依据：

- 固件目录：`WCN3990_HW_1_0_FW_DIR = "ath10k/WCN3990/hw1.0"` — [`hw.h#L125`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/hw.h#L125)；SNOC 的固件名是 `firmware-N.bin` — [`core.c#L2183-L2200`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/core.c#L2183-L2200)。
- `firmware-5.bin` 由 `ath10k_core_fetch_firmware_api_n()` 读入并解析 TLV — [`core.c#L2006-L2044`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/core.c#L2006-L2044)（`request_firmware` 在 L2016）；`NON_BMI` 时允许没有 `FW_IMAGE` IE — [`core.c#L2168-L2174`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/core.c#L2168-L2174)。
- `NON_BMI` 的定义与注释 **“Firmware load is done externally, not by bmi”** — [`core.h#L827-L828`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/core.h#L827-L828)。
- BDF：`board-2.bin` 匹配名 `bus=snoc,qmi-board-id=<hex>[,qmi-chip-id=<hex>][,variant=...]` — [`core.c#L1558-L1602`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/core.c#L1558-L1602)、[`core.c#L1621-L1685`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/core.c#L1621-L1685)；失败回落 `board.bin` — [`core.c#L1297-L1333`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/core.c#L1297-L1333)。
- 内核源码里 **0 处** `wlanmdsp` 字符串（v6.12 `ath10k/*.c,h` 全 grep）；`wlanmdsp.mbn` 的文件归属/版本见 linux-firmware [`WHENCE`](https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git/tree/WHENCE)（`Version: WLAN.HL.2.0-01387-QCAHLSWMTPLZ-1`，且 `qcom/sdm845/wlanmdsp.mbn -> ath10k/WCN3990/hw1.0/wlanmdsp.mbn`）。

### 1.2 总线/协议分层

| 层 | 用什么 | 何时 |
|---|---|---|
| 供电/时钟 | `regulator_bulk`（5 路 vdd-*）+ `cxo_ref_clk_pin`/`qdss` 时钟 | probe 里 get，`hif_power_up` 里 enable；**不在 probe 时上电** |
| 控制面 | **QMI WLFW**（service id `0x45`）over **QRTR**（`AF_QIPCRTR`；msm8998 由 `glink-edge → rpmsg "IPCRTR" → net/qrtr` 承载） | 从头到尾 |
| 数据面 | **SNOC Copy Engine** CE0–CE11（12 个 GIC SPI）+ HTC/WMI/HTT | `FW_READY` 之后 |
| 固件体 | 不是 host：modem 经 **TQFTP/QRTR** 向 AP 要 `wlanmdsp.mbn` | BDF/CAL 后、`FW_READY` 前 |
| MSA 内存 | 1 MB reserved-memory，`ath10k_qmi_setup_msa_permissions()` 用 **SCM hyp_assign** 把 region 给 MSS/WLAN | MSA info 之后 |
| BMI | ❌ 不用（`NON_BMI`；`hif_get_target_info` 对 SNOC 直接返回 WCN3990，不发 BMI 命令） | — |

- QMI 服务查询：`qmi_add_lookup(&qmi->qmi_hdl, WLFW_SERVICE_ID_V01 /*0x45*/, WLFW_SERVICE_VERS_V01 /*1*/, 0)` — [`qmi.c#L1071-L1114`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/qmi.c#L1071-L1114)（`qmi_add_lookup` 在 L1108）；服务号常量见 [`qmi_wlfw_v01.h#L10-L11`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/qmi_wlfw_v01.h#L10-L11)。
- 服务端在 **MPSS**：ath10k 注册 `qcom_register_ssr_notifier("mpss", ...)`，modem 重启/崩溃会驱动 ath10k recovery — [`snoc.c#L1488-L1544`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/snoc.c#L1488-L1544)（R7 曾把这段记在 `qmi.c`，**修正**：实际在 `snoc.c`）。
- SNOC 不走 BMI：`ath10k_snoc_hif_get_target_info()` 直接返回 `ATH10K_HW_WCN3990` — [`snoc.c#L739-L746`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/snoc.c#L739-L746)。
- QRTR 传输（msm8998）：`glink-edge` → `qcom_glink_smem` 建 rpmsg 通道 → `net/qrtr/smd.c` 匹配 rpmsg 通道 `"IPCRTR"` — [`net/qrtr/smd.c#L92-L109`](https://github.com/torvalds/linux/blob/v6.12/net/qrtr/smd.c#L92-L109)；msm8998 的 modem `glink-edge` 节点见 [`msm8998.dtsi#L1473-L1478`](https://github.com/torvalds/linux/blob/v6.12/arch/arm64/boot/dts/qcom/msm8998.dtsi#L1473-L1478)。

### 1.3 逐步流程（probe → wlan0）

| 步 | 动作 | 源码（v6.12 行级） |
|---|---|---|
| 1 | **DT/probe**：取 membase 0x18800000、12×IRQ、5 路 regulator（get）、2 路 clock、解析 `memory-region`=MSA、解析 `qcom,snoc-host-cap-8bit-quirk`/`qcom,no-msa-ready-indicator`；`ath10k_core_create(bus=SNOC)` | [`snoc.c#L1713-L1825`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/snoc.c#L1713-L1825)（regulator get L1780；MSA L1801） |
| 2 | **MSA 资源**：reserved-memory 0x95715000/1 MB → `devm_memremap`；`wifi-firmware` 子节点缺失则 `use_tz=true`（用 SCM 授权） | [`snoc.c#L1556-L1677`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/snoc.c#L1556-L1677)、[`snoc.c#L1600-L1613`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/snoc.c#L1600-L1613) |
| 3 | **QMI 注册**：`qmi_add_lookup(WLFW)`（此时只是“等 WLFW 服务上线”，不碰硬件） | [`qmi.c#L1071-L1125`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/qmi.c#L1071-L1125) |
| 4 | **modem notifier**：`qcom_register_ssr_notifier("mpss")` | [`snoc.c#L1526-L1544`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/snoc.c#L1526-L1544) |
| 5 | **modem 启动后**：QRTR 上出现 WLFW 服务 → `new_server()` → 连接 → post `SERVER_ARRIVE` | [`qmi.c#L975-L1000`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/qmi.c#L975-L1000) |
| 6 | `IND_REGISTER`（client_id `0x4b4e454c`，使能 fw_ready/msa_ready indication；可选 XO cal） | [`qmi.c#L750-L806`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/qmi.c#L750-L806) |
| 7 | `HOST_CAP`（v6.12 只填 `daemon_support=0`；`snoc-host-cap-8bit-quirk` 时用 8bit 版 EI；老 FW 不支持不致命） | [`qmi.c#L653-L703`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/qmi.c#L653-L703) |
| 8 | `MSA_INFO`（把 `msa.paddr/size` 报给 WLFW）→ `msleep(20)`（SDM845 的 XPU hack）→ **SCM hyp_assign**（`qcom_scm_assign_mem`，除 `qcom,msa-fixed-perm`）→ `MSA_READY` | [`qmi.c#L121-L236`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/qmi.c#L121-L236)、[`qmi.c#L808-L853`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/qmi.c#L808-L853) |
| 9 | `CAP_REQ`：读回 `chip_id/board_id/fw_version/fw_build_id`（dmesg 里那行 `qmi chip_id ... board_id ...`） | [`qmi.c#L572-L651`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/qmi.c#L572-L651) |
| 10 | **MSA_READY 事件**（`qcom,no-msa-ready-indicator` 则 server_arrive 后直接做）：读 BDF（`board-2.bin`→`board.bin`，用 chip/board id 组名）→ **QMI BDF_DOWNLOAD**（分片，`QMI_WLFW_MAX_DATA_SIZE`）→ **CAL_REPORT**（v6.12 的 `cal_data` 恒空 = 报告“无 host cal 文件”，工厂 NV 在 modemst，由 rmtfs 提供） | [`qmi.c#L911-L927`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/qmi.c#L911-L927)、[`qmi.c#L238-L378`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/qmi.c#L238-L378)、[`qmi.c#L1026-L1060`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/qmi.c#L1026-L1060) |
| 11 | **modem 取固件**（black-box，发生在 9–10 之后）：modem 经 TQFTP 请求 `/readonly/firmware/image/wlanmdsp.mbn`；AP 侧 `tqftpserv` 按 `/sys/class/remoteproc/*/firmware` 的目录名映射到 `/lib/firmware/<目录>/wlanmdsp.mbn`；modem 把固件放进 MSA 并启动 WLAN DSP | 🟡 机制见 `tqftpserv` [`translate.c#L56-L160`](https://github.com/linux-msm/tqftpserv/blob/master/translate.c#L56-L160)（READONLY_PATH/FIRMWARE_BASE 常量 L23-L32；扫描 rproc firmware dirname 的循环 L69-L150）；版本依据 pmOS wiki / ginkgo / jhugo |
| 12 | **FW_READY indication** → `ath10k_snoc_fw_indication()` → `ath10k_core_register()`（此时才真正开始 core probe） | [`qmi.c#L929-L946`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/qmi.c#L929-L946)、[`snoc.c#L1348-L1384`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/snoc.c#L1348-L1384) |
| 13 | `ath10k_core_probe_fw()`：**hif_power_up**（enable 5 路 regulator+clock；`WLAN_CFG` 下发 CE 管道/服务映射/shadow reg；`WLAN_MODE=MISSION`）→ CE 分配/初始化 → `hif_get_target_info`（假 BMI）→ `hw_params` → **读 `firmware-5.bin`** →（NON_BMI 跳过 pre-cal/OTP/BDF）→ `ath10k_core_start()`（HTC/WMI over CE） | [`core.c#L3310-L3459`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/core.c#L3310-L3459)、[`snoc.c#L1073-L1113`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/snoc.c#L1073-L1113)、[`snoc.c#L966-L1014`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/snoc.c#L966-L1014)、[`qmi.c#L380-L538`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/qmi.c#L380-L538) |
| 14 | HTC/WMI init → WMI service ready → `ath10k_mac_register()` → **`wlan0`**；之后 wpa_supplicant/iw 正常用 | [`core.c#L3461-L3480`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/core.c#L3461-L3480) |
| 15 | 异常：WLFW 服务消失（modem 崩）→ `SERVER_EXIT` → crash dump + `FW_DOWN` → `ath10k_core_start_recovery` | [`qmi.c#L896-L909`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/qmi.c#L896-L909)、[`snoc.c#L1374-L1377`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/snoc.c#L1374-L1377) |

### 1.4 时序图

```
DT &wifi (msm8998 dtsi + sagit 4 supplies)
  │  probe: 只 get regulator/clock/irq/MSA，不上电
  ├─→ qmi_add_lookup(WLFW 0x45)          ← 等 QRTR 上出现服务（需要 MPSS≈modem 已跑）
  ├─→ register_ssr_notifier("mpss")
  │
modem(MPSS) online ──→ WLFW server ──→ IND_REGISTER ──→ HOST_CAP
  → MSA_INFO → SCM hyp_assign → MSA_READY → CAP(chip/board id)
  → [MSA_READY ind] → 读 board-2.bin → QMI BDF_DOWNLOAD → QMI CAL_REPORT
  → modem 经 TQFTP 从 AP tqftpserv 取 wlanmdsp.mbn → 启动 WLAN DSP
  → FW_READY ind
  → ath10k_core_register → probe_fw:
       regulator ON → QMI WLAN_CFG + WLAN_MODE(mission) → CE init
       → 读 firmware-5.bin(60B) → core_start → HTC/WMI (CE)
       → mac80211 register → wlan0
```

### 1.5 字节级证据：`firmware-5.bin` 只有 60 B

linux-firmware 当前 `ath10k/WCN3990/hw1.0/firmware-5.bin` = 60 B（md5 `d16e3444f68ee48c548a891b9f9279e1`，本文下载于 2026-12-12），解析（magic `QCA-ATH10K\0` 后 4 字节对齐）：

| IE | 值 | 含义 |
|---|---|---|
| 1 TIMESTAMP | `0x5bbee4a4`（2018-10） | 构建时间戳 |
| 2 FEATURES（3 B: `40 00 0c`） | bits {6, 18, 19} = `WOWLAN_SUPPORT`、`MGMT_TX_BY_REF`、**`NON_BMI`** | 说明“固件体不由 host 下载” |
| 5 WMI_OP_VERSION | 4 | WMI TLV |
| 6 HTT_OP_VERSION | 3 | HTT TLV（SNOC=LL） |

即：**host 侧 ath10k 从头到尾只拿到一张“特性说明书”，真正的 WLAN 固件体在 modem 那边**。🟡（该文件由 msm8998 社区用法生成：jhugo README 的 `ath10k-fwencoder --features=wowlan,mgmt-tx-by-ref,non-bmi`，与 linux-firmware 现值一致）

---

## 2. 到底依不依赖 modem / MSS？需要哪些用户态？

### 2.1 结论：✅ 硬依赖 MPSS，mainline 不能“无 modem 跑 WLAN”

证据链（互相独立，5 条）：

1. **WLAN DSP 在 MPSS 里**：`ath10k` 只对 `"mpss"` 注册 SSR notifier（[`snoc.c#L1534`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/snoc.c#L1534)）；ginkgo（SM6125+WCN3990，2026-08 打通）文档原话：“**The WLAN DSP lives in MPSS. Without `rmtfs` + `remoteproc_mpss` starting, QRTR never has WLFW, and ath10k stays forever at ‘waiting for firmware’**” — [ginkgo-wifi-complete](https://github.com/Huabin1010/ginkgo-mainline-linux/blob/main/docs/ginkgo-wifi-complete-2026-08-18.md)。
2. **固件体在外部加载**：`NON_BMI` 注释 “Firmware load is done externally, not by bmi”（[`core.h#L827-L828`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/core.h#L827-L828)）；NON_BMI 时 `ath10k_core_fetch_firmware_api_n` 明确允许没有 FW_IMAGE IE（[`core.c#L2168-L2174`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/core.c#L2168-L2174)）。
3. **内核无 `wlanmdsp` 引用、无 WLFW 服务端**：v6.12 ath10k 全目录 0 处 `wlanmdsp`；WLFW 只有 client 侧 `qmi_add_lookup`，内核里没有任何代码注册 service `0x45` 的 server。
4. **pmOS msm8998 WLAN 章节**（主线在 msm8998 上的权威步骤）：“MSS (modem) remoteproc needs to be running with firmware extracted from the device partitions … Make sure your OEM `wlanmdsp.mbn` is in the same directory with `modem.mdt` (or `modem.mbn`)! … Install `pd-mapper`, `tqftpserv`, `qrtr` & `rmtfs`” — [wiki](https://wiki.postmarketos.org/wiki/Qualcomm_Snapdragon_835_(MSM8998)#WLAN)。
5. **jhugo（msm8998 C630 主线 Wi-Fi README）**：qrtr/rmtfs/pd-mapper/tqftpserv 四件套 + 把 OEM `WLANMDSP.MBN` 放到 modem fw 同目录 — [README](https://github.com/jhugo/linux/blob/5.5rc2_wifi/README)。

### 2.2 mainline 需要的用户态 + 内核配置 + 设备节点

| 组件 | 角色 | 内核配置（v6.12 Kconfig） | 用户态设备节点 |
|---|---|---|---|
| **qrtr-ns**（qrtr 包） | QRTR 名字服务（QMI 服务发现） | `CONFIG_QRTR=y`（传输 `CONFIG_QRTR_SMD=y`，msm8998 走 glink/rpmsg `IPCRTR`） | AF_QIPCRTR socket |
| **rmtfs** | 把 modemst (EFS/NV/cal) 以共享内存暴露给 modem；不跑 → modem 约 40 s 后 fatal（ginkgo 实证） | `CONFIG_QCOM_RMTFS_MEM=y`（[Kconfig L140-L148](https://github.com/torvalds/linux/blob/v6.12/drivers/soc/qcom/Kconfig#L140-L148)） | `/dev/qcom_rmtfs_mem*` + `rmtfs_mem` DT 节点 |
| **pd-mapper** | 把保护的 PD 服务表（servreg）发布给远端子系统 | `CONFIG_QCOM_PD_MAPPER=y`（[Kconfig L75-L83](https://github.com/torvalds/linux/blob/v6.12/drivers/soc/qcom/Kconfig#L75-L83)） | `/dev/pd_mapper`（内核驱动） |
| **tqftpserv** | modem 的 TFTP server：把 `/readonly/firmware/image/wlanmdsp.mbn` 翻译成 `/lib/firmware/<modem fw 同目录>/wlanmdsp.mbn` | 无（纯用户态；需 QRTR） | `/lib/firmware/...` |
| （可选）diag-router | MSS 反复崩时抓诊断（pmOS wiki 建议先起它再起上面服务） | `CONFIG_QCOM_DIAG?`（不在必需列表） | — |
| modem 本体 | `QCOM_Q6V5_MSS` + `QCOM_MDT_LOADER` + `QCOM_SCM` + `QCOM_SMEM` + `ARM_SMMU` + `RPMSG_QCOM_GLINK_SMEM` | [`remoteproc/Kconfig L196-L212`](https://github.com/torvalds/linux/blob/v6.12/drivers/remoteproc/Kconfig#L196-L212) | `/sys/class/remoteproc/remoteprocN/state` |

`tqftpserv` 的文件定位机制（决定了 `wlanmdsp.mbn` 必须和 modem 固件同目录）：

- 虚拟路径前缀 `/readonly/firmware/image/`，映射基准 `/lib/firmware/`（[`translate.c#L23-L36`](https://github.com/linux-msm/tqftpserv/blob/master/translate.c#L23-L36)）。
- `translate_readonly()` 扫描 `/sys/class/remoteproc/*/firmware`，取每个 remoteproc 固件路径的 `dirname`，拼成 `/lib/firmware/<dirname>/<请求文件>`（[`translate.c#L56-L160`](https://github.com/linux-msm/tqftpserv/blob/master/translate.c#L56-L160)）。
- 所以 sagit 若 `&remoteproc_mss { firmware-name = "qcom/msm8998/xiaomi/mba.mbn", "qcom/msm8998/xiaomi/modem.mbn"; }`，则 modem 请求的 `wlanmdsp.mbn` → `/lib/firmware/qcom/msm8998/xiaomi/wlanmdsp.mbn`。

### 2.3 与 vendor（stock 4.4）栈的对照

| 层 | vendor（stock 4.4 + qcacld） | mainline（6.x + ath10k_snoc） |
|---|---|---|
| WLAN 内核驱动 | `qca_cld3_wlan.ko`（qcacld-3.0，**依赖 icnss**；stock 内核 `MODULE_SIG_FORCE`） | `ath10k_snoc`（可 `=y`，无签名约束） |
| modem 启动 | stock `pil-q6v5-mss` + **`subsystem_get("modem")` 按需触发**（触发者是 WLAN/QMI 栈，pstore 实测 ~7.75 s） | `qcom_q6v5_mss` remoteproc，**显式 `echo start`**（或 auto_boot），不依赖 Android 客户端 |
| 固件体 | modem 经 **`tftp_server`**（stock）取 `/firmware/image/wlanmdsp.mbn` | modem 经 **`tqftpserv`** 取 `/lib/firmware/qcom/msm8998/xiaomi/wlanmdsp.mbn` |
| EFS/NV | `rmt_storage` | `rmtfs` |
| BDF | **`cnss-daemon -n -l`** 读 `/firmware/image/bdwlan*` 经 QMI WLFW 下发 | **ath10k 驱动内建**（读 `board-2.bin`/`board.bin` 后 QMI BDF_DOWNLOAD），无需 daemon |
| QMI 传输 | `msm_ipc_router`（私有 IPC Router）+ GLINK | `QRTR`（`AF_QIPCRTR`）over glink/rpmsg |
| 用户态联网 | Android wpa_supplicant / wificond / HAL（依赖 linker64、/system、SELinux 策略） | 任意 aarch64 用户态：busybox + `iw`/`wpa_supplicant`（静态或 musl） |
| 触发不确定性 | 高（recovery 里没人开 QMI 通道 → modem 永远 OFFLINING，即当前卡点） | **低**（remoteproc sysfs 显式 start；WLFW 服务是否上线可 `cat state`/dmesg 观察） |

**关键判断**：✅ 当前 hybrid recovery 卡在“modem 不触发”，而 mainline 把这件事从「等某个用户态客户端打开 QMI 通道」变成「initramfs 脚本 `echo start`」——这是 mainline 相对 vendor recovery 的**真正优势**，而不是“不需要 modem”。🟡 但 mainline 的 modem 启动要过 **Xiaomi 签名固件的 TZ 认证**（q6v5_mss 的 PAS/scm 认证路径），这是新风险（stock PIL 已验证能过，mainline 用同一份签名固件理论应能过）。

---

## 3. sagit 主线 DTS / 支持现状（v6.12）

### 3.1 已有（✅ 上游原生）

| 组件 | 位置 |
|---|---|
| 设备 DTS | [`msm8998-xiaomi-sagit.dts`](https://github.com/torvalds/linux/blob/v6.12/arch/arm64/boot/dts/qcom/msm8998-xiaomi-sagit.dts)（`compatible = "xiaomi,sagit"`, `qcom,board-id = <30 0>`） |
| WCN3990 Wi-Fi 节点 | SoC dtsi `wifi@18800000`：membase 0x18800000/8 MiB、12×IRQ GIC 413–418,420–425、`iommus = <&anoc2_smmu 0x1900>, <&anoc2_smmu 0x1901>`、`qcom,snoc-host-cap-8bit-quirk`、`qcom,no-msa-ready-indicator` — [`msm8998.dtsi#L3230-L3255`](https://github.com/torvalds/linux/blob/v6.12/arch/arm64/boot/dts/qcom/msm8998.dtsi#L3230-L3255)（`no-msa-ready-indicator` 自 6.11 全局设置，正好覆盖 msm8998 老固件不发 MSA_READY 的行为） |
| MSA 1 MB | sagit 覆盖 `wlan_msa_mem = 0x95715000 / 0x100000`（delete 上游节点后重建，与其他 Xiaomi 固件地址对齐） — [`sagit.dts#L24-L32`](https://github.com/torvalds/linux/blob/v6.12/arch/arm64/boot/dts/qcom/msm8998-xiaomi-sagit.dts#L24-L32)、[`#L87-L90`](https://github.com/torvalds/linux/blob/v6.12/arch/arm64/boot/dts/qcom/msm8998-xiaomi-sagit.dts#L87-L90) |
| `&wifi` enable + 4 路 vdd | `vdd-0.8-cx-mx/vdd-1.8-xo/vdd-1.3-rfa/vdd-3.3-ch0` + `status="okay"` — [`sagit.dts#L701-L707`](https://github.com/torvalds/linux/blob/v6.12/arch/arm64/boot/dts/qcom/msm8998-xiaomi-sagit.dts#L701-L707) |
| UFS | `&ufshc`/`&ufsphy` 4 路 supply + okay — [`sagit.dts#L666-L687`](https://github.com/torvalds/linux/blob/v6.12/arch/arm64/boot/dts/qcom/msm8998-xiaomi-sagit.dts#L666-L687) |
| 触摸 | `syna,rmi4-i2c` @ blsp1_i2c5 — [`sagit.dts#L178-L215`](https://github.com/torvalds/linux/blob/v6.12/arch/arm64/boot/dts/qcom/msm8998-xiaomi-sagit.dts#L178-L215) |
| BT（同芯片） | `&blsp1_uart3` + `qcom,wcn3990-bt` — [`sagit.dts#L225-L240`](https://github.com/torvalds/linux/blob/v6.12/arch/arm64/boot/dts/qcom/msm8998-xiaomi-sagit.dts#L225-L240) |
| modem 节点（SoC 级） | `remoteproc@4080000` `qcom,msm8998-mss-pil`，含 mba/mpss/metadata 子节点、glink-edge、halt-regs、cx/mx power-domain — [`msm8998.dtsi#L1420-L1479`](https://github.com/torvalds/linux/blob/v6.12/arch/arm64/boot/dts/qcom/msm8998.dtsi#L1420-L1479) |
| 观察通道素材 | ramoops@ac000000（2 MB，console 0x80000）、cont_splash_mem@9d400000（24 MiB，XBL 帧缓冲） — [`sagit.dts#L93-L106`](https://github.com/torvalds/linux/blob/v6.12/arch/arm64/boot/dts/qcom/msm8998-xiaomi-sagit.dts#L93-L106) |

### 3.2 缺口（⚠️ 上真机前必须补）

| 缺口 | 证据 | 处理 |
|---|---|---|
| **modem 未启用** | SoC 节点 `status="disabled"`（`msm8998.dtsi#L1459`）；sagit DTS 无 `&remoteproc_mss` 覆盖 | DTS patch：`firmware-name = "qcom/msm8998/xiaomi/mba.mbn","qcom/msm8998/xiaomi/modem.mbn"; status="okay";`（degdag 5.15 同款，见 §4.3） |
| **`&wifi` 缺第 5 路 vdd（ch1）** | 驱动固定 bulk-get 5 路（[`snoc.c#L45-L51`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/snoc.c#L45-L51)）；binding 示例含 `vdd-3.3-ch1-supply`（[binding#L302-L307](https://github.com/torvalds/linux/blob/v6.12/Documentation/devicetree/bindings/net/wireless/qcom,ath10k.yaml#L302-L307)）；sagit 只有 4 路 | 不致命：DT 有 supply 缺失时 `NORMAL_GET` 走 **dummy regulator**（“supply %s not found, using dummy regulator” — [`regulator/core.c#L2162-L2180`](https://github.com/torvalds/linux/blob/v6.12/drivers/regulator/core.c#L2162-L2180)，`have_full_constraints()` 在 DT 系统恒真 L114-L117）。但严谨做法是补 `vdd-3.3-ch1-supply = <&vreg_l25a_3p3>;`（ch1=ch0，ginkgo 同款做法）。**结论修正 R7“4 路齐全”**：上游 sagit 只有 4 路，靠 dummy 兜底，未真机验证。 |
| **无显示** | sagit DTS 只有 DSI pinctrl 状态，**没有 panel/DSI 节点**（`mdss` 只有 SoC 级 `display-subsystem@c900000`）；pmOS sagit 页明说 “Display (via Panel JDI FHD R63452 (not on upstream yet))” | 最小方案不依赖显示：`simple-framebuffer`@0x9d400000 + `/cache` 日志 + pstore 三通道（见 §5.1） |
| **固件名/变体** | 无 `qcom,ath10k-calibration-variant`（[`core.c#L1157-L1178`](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/core.c#L1157-L1178) 用的属性名是 `qcom,ath10k-calibration-variant`） | 用 OEM `bdwlan.*` 自建 `board-2.bin`（§5.1），无需 variant 属性；或先放 raw `board.bin` 兜底 |
| **ramoops 地址与 stock 不同** | mainline 0xac000000/2 MB vs stock 0xb0000000/4 MB（pstore 实证） | 🟡 想“崩溃后回 Android 读”需改主线 ramoops 地址；不必需（可用 /cache 日志） |
| modem 固件形态 | stock 是 split `modem.mdt + modem.b00..b28` | mainline mdt_loader 原生支持 split（`sprintf(seg_name+strlen(fw_name)-3,"b%02d")` — [`mdt_loader.c#L35-L51`](https://github.com/torvalds/linux/blob/v6.12/drivers/soc/qcom/mdt_loader.c#L35-L51)），或 pil-squasher 合成 `modem.mbn`（degdag 用法） |

### 3.3 sagit 已有社区先例（🟡 重要）

- **degdag 的 `W.I.P_sagit_mainline`（5.15-rc5，pmOS 用树）**：sagit 的 `&remoteproc_mss` 明确 enable 并指定 `firmware-name = "qcom/msm8998/xiaomi/mba.mbn", "qcom/msm8998/xiaomi/modem.mbn";`（[sagit.dtsi#L576-L580](https://github.com/degdag/W.I.P_sagit_mainline/blob/master/arch/arm64/boot/dts/qcom/msm8998-xiaomi-sagit.dtsi#L576-L580)）；`&wifi { status="okay"; 4 supplies }`（[#L1154-L1160](https://github.com/degdag/W.I.P_sagit_mainline/blob/master/arch/arm64/boot/dts/qcom/msm8998-xiaomi-sagit.dtsi#L1154-L1160)）；`&wlan_msa_mem 0x95715000/1MB`（[#L169-L171](https://github.com/degdag/W.I.P_sagit_mainline/blob/master/arch/arm64/boot/dts/qcom/msm8998-xiaomi-sagit.dtsi#L169-L171)）；defconfig 里 `CONFIG_ATH10K=m/ATH10K_SNOC=m/QRTR=m/QRTR_SMD=m/QCOM_Q6V5_MSS=m/QCOM_RMTFS_MEM=m`。
- pmOS sagit 设备页把 **Wi-Fi** 列在 “known to be working” 清单（虽与功能表 “Untested” 自相矛盾），且该树确实做了 sagit 的 wifi+modem bring-up。⇒ **“sagit 主线 Wi-Fi 从未有人跑通” 的 R7 判断应修正为“有 2021 年社区先例、但无公开验收记录”** 🟡。对我们最重要的含义：**msm8998 + sagit OEM `HL1.0.c5` wlanmdsp 与主线 ath10k 的兼容性大概率不是拦路虎**（同代 OnePlus 5/C630 与 degdag sagit 都用 OEM 固件）。

---

## 4. ginkgo（SM6125 + WCN3990）经验：哪些适用 sagit

> 来源：[ginkgo-wifi-complete-2026-08-18.md](https://github.com/Huabin1010/ginkgo-mainline-linux/blob/main/docs/ginkgo-wifi-complete-2026-08-18.md)（508 行），另有 chronicle/bootimg/initramfs 脚本已取证。

### 4.1 适用（直接抄）

| 经验 | 对 sagit 的用法 |
|---|---|
| **WLAN DSP 在 MPSS**；没 MPSS 就没有 QRTR WLFW、ath10k 永远停在等固件 | sagit 同样：先起 modem，再谈 WLAN（和当前 hybrid 结论一致） |
| **rmtfs 必须跑**（否则 modem ~40 s fatal，WLFW 不出现） | initramfs 里 `rmtfs` 先于 modem start |
| **MSA 只给 1 MB**，且必须 SCM hyp_assign；**不要加 `qcom,msa-fixed-perm`**（跳过后 CAL 后 ~11 ms 整个 MPSS die） | sagit dtsi 无此属性、保留 1 MB ✅；DTS patch 时**别抄**该属性 |
| **BDF 用本机 raw BDF 作 `board.bin`，不要把 raw BDF 当 `board-2.bin`** | sagit 有 11 个 OEM `bdwlan*`（19,152 B，raw BDF），可作 raw `board.bin` 兜底，或按 jhugo 脚本封装成带 `bus=snoc,qmi-board-id=` 的 board-2.bin |
| **`firmware-5.bin` 是 60 B 特性描述，不是固件体；可用 linux-firmware 同款** | sagit 直接复用 linux-firmware 的 60 B（其内容正是 msm8998 社区生成的那份） |
| 分层排障（L0 电气/DT → L1 MPSS → L2 QMI BDF/CAL/FW_READY → L3 wlan0 → …） | 直接套用，每步只改一个变量 |
| **改一个变量、一次 `fastboot boot`** | 我们只能 recovery 槽 + reboot；回滚用备份 recovery.img |

### 4.2 不适用（HL3.x / SM6125 专属，别照抄）

| ginkgo 的修复 | 为什么 sagit 不需要 |
|---|---|
| HL.3.0.2 专用 WMI_INIT chainmask 按 `num_rf_chains`、vdev_create/vdev_start 补 TLV、CAL_DOWNLOAD 空回包 + CAL_REPORT、跳过 quiet mode、延迟 vdev-start 到 BSS peer、STA self-peer 禁令 | 这些是 **HL.3.x 语义差异**（ginkgo 固件 `WLAN.HL.3.0.2-00656`）。sagit 是 **HL.1.0.c5**，主线 v6.12 的 QMI 流程（无 CAL_DOWNLOAD 处理、host_cap 只 daemon_support）本来就是 HL1/HL2 行为；🟡 是否也踩某些坑未知，但 ginkgo 的补丁集**不应**预先搬。 |
| `qcom,msa-fixed-perm` 的坑 | 同一坑对 MSM8998 也成立（别加），这条算“通用” |
| SM6125 的 PAS（`qcom_q6v5_pas`）MPSS | msm8998 是 **PIL**（`qcom,msm8998-mss-pil`/`qcom_q6v5_mss`），`CONFIG_QCOM_Q6V5_MSS` 而非 PAS |
| CE IRQ 358–369、SMMU SID 0x1a0 | msm8998 是 **GIC 413–418,420–425、SID 0x1900/0x1901**（dtsi 已对） |
| systemd 服务/Ubuntu rootfs | 我们用 busybox initramfs，不需要 systemd；四件套可手写 init 脚本启动 |

**“MPSS died 11 ms” 的实质**：不是固件没找到，而是 **host CAL/MSA 语义与 downstream 不一致**（`msa-fixed-perm` 或空 CAL 不答 CAL_DOWNLOAD）。对 sagit 的启示：**主线 QMI 的 host_cap/bdf/cal 行为要与 HL1.0 实际需要对齐**；如果首测出现 “QMI 全成功 → FW_READY 前/后 modem die”，优先怀疑 CAL/MSA 语义，其次才是固件版本。

---

## 5. 可借用方案排序（结论明确）

### 5.0 排序

| 排序 | 方案 | 可行性 | 结论 |
|---|---|---|---|
| **①** | **a) mainline 内核（Image.gz + sagit dtb + 小 initramfs）从 recovery 槽 boot，ath10k_snoc 直连 WCN3990** | ✅ 技术路线成立、有 msm8998/sagit 先例；工作量 3–6 人日（顺利）～1–2 周（HL/固件不順） | **唯一能去掉 vendor 用户态栈（icnss/cnss-daemon/wificond/Android QMI）的路线**；但**仍要 modem**，且要自建 4 daemon。作为 Plan B / 长期方案，建议现在做“零风险主机侧准备”（编内核+dtb+initramfs+固件打包+静态校验） |
| **②** | **c') 当前 hybrid + 显式触发 modem**（vendor recovery 里 `cat /sys/bus/msm_subsys/devices/modem/state` 触发 PIL，然后 stock tftp_server/cnss-daemon/rmt_storage + qca_cld3） | ✅ 已有 R6 反汇编+实证路径，团队正在做 | **短期唯一现实**：等价于“借 mainline 的确定性触发思路”而保留 vendor 驱动。注意 `/firmware` 必须在 init `on fs` 就挂好（R6 结论） |
| ③ | **b) 把 ath10k_snoc 固件加载思路 backport 到 stock 4.4 内核** | ❌ 不可行 | 见 §5.2 |
| ④ | **c) 在 vendor recovery 起用户态“类 mainline” WCN3990 加载器** | ❌ 不可行（作为 ath10k 替代）；其现实形态就是 ② | 见 §5.3 |

### 5.1 方案 a：mainline 网络 recovery（推荐 Plan B，可并行准备）

**产物定义**：`mainline-netrec.img`（只写 **recovery** 槽 64 MiB；boot 槽永不动）：
- 内核：**Linux v6.12 LTS 或最新 stable（2026-12-12 为 7.3.8；6.12.121 / 6.18.67 LTS）**，`Image.gz + msm8998-xiaomi-sagit.dtb` append；
- initramfs（Alpine aarch64 / busybox）：`qrtr-ns`、`rmtfs`、`pd-mapper`、`tqftpserv`（+可选 diag-router）、`iw`/`wpa_supplicant`、dropbear/telnetd、`/lib/firmware` 最小集；
- 大固件（modem.mbn 或 modem.mdt+modem.bXX、A 约 60 MB）**不塞 initramfs**：从 modem 分区（vfat）或 `/cache/mainline-fw/` bind-mount 到 `/lib/firmware/qcom/msm8998/xiaomi/`。

**DTS patch（3 处，基于上游 sagit.dts）**：

```dts
/* ① 启用 modem（split 或单文件二选一；推荐 pil-squasher 单文件，degdag 同款） */
&remoteproc_mss {
        firmware-name = "qcom/msm8998/xiaomi/mba.mbn",
                        "qcom/msm8998/xiaomi/modem.mbn";
        status = "okay";
};

/* ② 补齐第 5 路 vdd（可选，消除 dummy 警告；ch1=ch0） */
&wifi {
        vdd-3.3-ch1-supply = <&vreg_l25a_3p3>;
};

/* ③ 观察通道（可选）：simplefb 直接用 XBL 帧缓冲；ramoops 若要与 stock 对齐再改地址 */
/ {
        chosen { stdout-path = "display0"; };
        framebuffer0: framebuffer@9d400000 {
                compatible = "simple-framebuffer";
                reg = <0 0x9d400000 0 0x2400000>;
                width = <1080>; height = <1920>; stride = <(1080 * 4)>;
                format = "a8r8g8b8";
        };
};
```

**内核关键 config（内建 =y，方便 initramfs 无模块）**：

```
CONFIG_ARCH_QCOM=y CONFIG_ARM_SMMU=y
CONFIG_QCOM_SCM=y CONFIG_QCOM_SMEM=y CONFIG_QCOM_SMD_RPM=y
CONFIG_RPMSG=y CONFIG_RPMSG_QCOM_GLINK_SMEM=y
CONFIG_QCOM_Q6V5_MSS=y CONFIG_QCOM_Q6V5_COMMON=y CONFIG_QCOM_MDT_LOADER=y CONFIG_QCOM_PIL_INFO=y
CONFIG_QRTR=y CONFIG_QRTR_SMD=y
CONFIG_QCOM_RMTFS_MEM=y CONFIG_QCOM_PD_MAPPER=y
CONFIG_ATH10K=y CONFIG_ATH10K_SNOC=y CONFIG_ATH10K_CE=y
CONFIG_CFG80211=y CONFIG_MAC80211=y CONFIG_RFKILL=y
CONFIG_SCSI_UFS_QCOM=y CONFIG_PHY_QCOM_UFS=y CONFIG_EXT4_FS=y CONFIG_VFAT_FS=y CONFIG_EFI_PARTITION=y
CONFIG_PSTORE=y CONFIG_PSTORE_RAM=y
CONFIG_FB=y CONFIG_FB_SIMPLE=y CONFIG_FRAMEBUFFER_CONSOLE=y
CONFIG_INPUT_RMI4_I2C=y CONFIG_PINCTRL_MSM8998=y
CONFIG_CFG80211_REQUIRE_SIGNED_REGDB=n
```

**构建/打包（主机侧，零设备风险）**：

```bash
# 0) 工具链：Bootlin aarch64 glibc stable tarball（本机无 sudo）
export PATH=$PWD/aarch64--glibc--stable-2024.xx/bin:$PATH
# 1) 源码
git clone --depth=1 --branch=v6.12.121 https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git
cd linux   # 或直接用 torvalds v6.12 tag + 最新 mainline stable
# 2) 打 §5.1 的 DTS patch 后编译
make ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- <config> olddefconfig
make ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- -j$(nproc) Image.gz dtbs
cat arch/arm64/boot/Image.gz arch/arm64/boot/dts/qcom/msm8998-xiaomi-sagit.dtb > Image.gz-dtb
# 3) initramfs（示例：Alpine aarch64 解包 or busybox-static 自制）
(cd initramfs-root && find . | cpio -o -H newc | gzip -9) > initramfs.cpio.gz
# 4) bootimg v0（pmOS deviceinfo offsets）
mkbootimg --kernel Image.gz-dtb --ramdisk initramfs.cpio.gz \
  --base 0x00000000 --kernel_offset 0x00008000 --ramdisk_offset 0x01000000 \
  --second_offset 0x00f00000 --tags_offset 0x00000100 --pagesize 4096 \
  --cmdline "console=ttyMSM0,115200n8 clk_ignore_unused modprobe.blacklist=ipa panic=10" \
  -o mainline-netrec.img
```

**initramfs 启动顺序（必须严格）**：

```
mount proc/sys/dev/tmp → 挂 /cache(ext4,rw) → 先落上一轮 pstore/日志到 /cache
挂 modem 分区(vfat,ro) → 把 image/* 拷/绑到 /lib/firmware/qcom/msm8998/xiaomi/
  + /lib/firmware/ath10k/WCN3990/hw1.0/{firmware-5.bin,board-2.bin或board.bin}
起 qrtr-ns → rmtfs → pd-mapper → tqftpserv        # 顺序：qrtr 先，其余在 modem start 前
echo start > /sys/class/remoteproc/remoteprocX/state   # mss；等 state=running
等 WLFW：dmesg | grep -i wlFW / qrtr-lookup 可见 0x45；等 /sys/class/net/wlan0
iw dev wlan0 connect <SSID> ; udhcpc/静态 IP ; 起 dropbear/telnetd
全程 tee -a /cache/netrec-mainline.log；失败 → sync → (可选) reboot
```

**固件打包（sagit 专用，主机侧步骤）**：

```bash
# 从备份 modem 分区取（R1 已确认存在：modem.mdt+modem.b00..b28、mba.mbn、wlanmdsp.mbn、modemuw.jsn、bdwlan*）
cp -a modem/image/*  fw/qcom/msm8998/xiaomi/
cp artifacts/firmware/wlanmdsp.mbn fw/qcom/msm8998/xiaomi/   # HL1.0.c5，md5 8b662a00…
cp modem/image/bdwlan.bin fw/qcom/msm8998/xiaomi/            # raw BDF 兜底
# 推荐：用 OEM 11 个 bdwlan* 生成 board-2.bin（jhugo 脚本 + qca-swiss-army-knife）
#   名字规则：bdwlan.bin→bus=snoc,qmi-board-id=ff；bdwlan.bXX→…=XX；bdwlan.102→…=102
mkdir -p fw/ath10k/WCN3990/hw1.0 && cp fw/board-2.bin fw/ath10k/WCN3990/hw1.0/
# firmware-5.bin 直接用 linux-firmware 的 60 B 文件（已解析：NON_BMI/WMI4/HTT3）
curl -O https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git/plain/ath10k/WCN3990/hw1.0/firmware-5.bin
```

**写入/回滚（boot 分区不动）**：Android 内临时 root →
`dd if=mainline-netrec.img of=/dev/block/bootdevice/by-name/recovery; sync; reboot recovery`；
回滚：`dd if=recovery-stock.img of=…/recovery`（备份 md5 `<stock-recovery-md5>`，见 `docs/mainline-linux.md §3.2`）。

**最大风险（按概率/杀伤排序）**：
1. 🟡 **modem 起不来**：q6v5_mss 的 TZ/PAS 认证对 Xiaomi 签名固件是否通过（stock PIL 能过，mainline 用同一份固件+metadata，理论应能过）；mba/modem 的加载地址、`modemuw.jsn`、`mdata_mem` 是否匹配。可先只验 “modem online + QRTR 有 WLFW” 再谈 Wi-Fi。
2. 🟡 **HL1.0.c5 与主线 ath10k 的 QMI/WMI 语义**（ginkgo 的 HL3 血泪史说明差异会以 “modem watchdog/die” 出现；但同代 OnePlus 5/C630/degdag-sagit 先例偏乐观）。
3. 🟡 **板级 BDF**：sagit 的 qmi board_id 未知（运行时 dmesg 会打印 `qmi chip_id … board_id …`）；linux-firmware 的 board-2.bin 只有 36 项、以 sdm845 世代为主（0x67/0xff 等），**无 msm8998/sagit 专属项**。若 board_id 恰好是 0x67/0xff，会命中“不带 chip-id”的通用条目（`core.c` 第三级 fallback），但那不是 sagit 的校准数据——所以**必须自带** OEM `bdwlan*` 生成的 board-2.bin 或 raw `board.bin`。
4. 🟡 **无显示/无输入**：simplefb 是否在 recovery 槽启动路径保留帧缓冲未知；靠 `/cache` 日志 + pstore 兜底。
5. 🟡 **initramfs 工具链**：四件套 + wpa_supplicant 的 aarch64 静态构建（本机无 sudo，用 Bootlin 工具链或解包 Alpine aarch64 包）。
6. 体积：kernel+zdtb ~8–14 MB + initramfs ~8–15 MB ≪ 64 MiB ✅。

### 5.2 方案 b：把 ath10k_snoc 的固件加载思路 backport 到 vendor 4.4 —— ❌ 不可行

- 事实：stock 4.4.78 内核 **没有编进 ath10k**（`artifacts/kernel.strings` 里 `ath10k` 命中 0 次），也**没有 QRTR/AF_QIPCRTR**（`qrtr` 命中 0 次）；厂商栈是 `icnss` + `msm_ipc_router`（私有 IPC Router）+ `pil-q6v5-mss`，与 mainline 的 `qcom_q6v5_mss`/remoteproc 框架、`net/qrtr`、`qmi_helpers` 都不兼容。
- 要搬的不是“一个驱动”，而是：整份 ath10k（依赖现代 mac80211/cfg80211 API）+ net/qrtr（+glink/rpmsg 的 `IPCRTR` 通道）+ qmi helpers + remoteproc/q6v5_mss（或改造 vendor PIL 去暴露 WLFW 服务）+ regulator/SCM hyp_assign 接口 + 固件加载时序；且 vendor 内核同时还要保留 qcacld 驱动（两套驱动抢同一硬件，必须二选一）。
- 量级：**2–6 人月**、且结果是“在 4.4 上重造一份 mainline”，不如直接走方案 a。⚠️ 若只借“固定触发时机/固定固件目录”这类**思路**（不搬代码），那正是方案 ②（hybrid）在做的事。

### 5.3 方案 c：vendor recovery 里起用户态“类 mainline” WCN3990 加载器 —— ❌ 不可行

- mainline 的 WCN3990 加载器不是用户态程序：是 **内核 ath10k_snoc + QMI/QRTR 内核 socket**。stock 内核既无 ath10k_snoc，也无 `AF_QIPCRTR` 协议族（见 §5.2 实证），用户态无法用 mainline 的 QMI 语义和 WLAN DSP 对话；`msm_ipc_router` 的私有 QMI 协议只有 qcacld/icnss 能讲。
- 唯一“用户态可做”的部分是：**触发 modem**（`cat /sys/bus/msm_subsys/devices/<modem>/state`，R6 已反汇编证实会走 `__subsystem_get → powerup → pil_boot`）+ 保证 `/firmware` 早挂载 + 起 stock `tftp_server/cnss-daemon/rmt_storage`。**这就是当前 hybrid 路线（排序 ②）**——所以 c 没有独立方案价值。

---

## 6. 未证实项与后续验证

### 6.1 未证实（🟡）

| # | 项 | 影响 | 验证方法 |
|---|---|---|---|
| 1 | sagit OEM `wlanmdsp.mbn`(HL1.0.c5) 与主线 ath10k 的 WMI/QMI 兼容性 | 成败关键 | 真机首测 dmesg：`qmi chip_id…`、`qmi bdf download`、`FW_READY`，然后看 MPSS 是否 die / wlan0 是否出现 |
| 2 | q6v5_mss 能否通过 Xiaomi 签名 modem 固件的 TZ 认证 | 成败关键 | 先单测 modem：`echo start > /sys/class/remoteproc/remoteprocN/state`，看 `dmesg | grep -E "q6v5|mba|modem"` 与 `state` |
| 3 | sagit qmi board_id 具体值、linux-firmware board-2.bin 是否够用 | 影响校准/能否起 | 运行时 dmesg `qmi chip_id 0x… board_id 0x…`；不够就自带 board-2.bin（OEM bdwlan*） |
| 4 | degdag 5.15 树的 sagit Wi-Fi 是否真跑通（pmOS 页面自相矛盾） | 信心/工作量 | 读 degdag 仓库 commit log/issue；或直接问 msm8998-mainline 社区 |
| 5 | simplefb 在 recovery 槽启动路径是否保留 XBL 帧缓冲 | 观察通道 | 真机首测：黑屏则看 /cache 日志确认内核是否活 |
| 6 | `firmware-5.bin` 60 B 是否对 HL1.0 完全够用 | 低风险 | 真机最终看 `FW_READY` 后 WMI service ready 是否正常 |
| 7 | `modemuw.jsn` 在 mainline 是否必需 | 低 | 先放（jhugo/pmOS 都放），崩了再排查 |
| 8 | stock 4.4 recovery 里显式 `cat state` 触发 modem 是否 100% 成功（R6 为反汇编推断 + 部分实测） | 影响方案 ② | R9/R10 正在验证 |

### 6.2 后续命令

```bash
# A. 主机侧（零风险）
#   A1 拉源码/工具链（本机无 sudo）：见 §5.1
#   A2 生成 board-2.bin（临时的 bdf/ 目录，别进仓库）
#      git clone https://github.com/qca/qca-swiss-army-knife.git
#      （脚本见 jhugo README [1]：bdwlan.* → board-2.json → ath10k-bdencoder）
#   A3 校验 60B firmware-5.bin：python3 - <<'PY' …（见 recon/r11-notes.md §5）
#   A4 编 Image.gz + dtb；用 tools/bootimg.py 做 header/大小 round-trip 静态校验
# B. 真机首测（只写 recovery 槽，boot 不动）
#   B0 先只验内核能起：cmdline 加 console=ttyMSM0 + /cache 日志；不带 modem patch 也能起
#   B1 验 modem：cat /sys/class/remoteproc/remoteproc*/state; echo start > …; dmesg | grep -E "q6v5|mba|modem|scm"
#   B2 验 WLFW：dmesg | grep -i wlfw; qrtr-lookup（若镜像里有）; ls /sys/bus/qrtr/devices
#   B3 验 Wi-Fi：ip link; iw dev; dmesg | grep -E "ath10k|qmi|wlan0"
# C. 回滚
#   dd if=…/recovery-stock.img of=/dev/block/bootdevice/by-name/recovery; sync; reboot
```

---

## 7. 参考链接

- 源码（行号基准 Linux v6.12）：[snoc.c](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/snoc.c) · [qmi.c](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/qmi.c) · [core.c](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/core.c) · [core.h](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/core.h) · [hw.h](https://github.com/torvalds/linux/blob/v6.12/drivers/net/wireless/ath/ath10k/hw.h)
- DTS：[msm8998-xiaomi-sagit.dts](https://github.com/torvalds/linux/blob/v6.12/arch/arm64/boot/dts/qcom/msm8998-xiaomi-sagit.dts) · [msm8998.dtsi](https://github.com/torvalds/linux/blob/v6.12/arch/arm64/boot/dts/qcom/msm8998.dtsi)
- 驱动：[qcom_q6v5_mss.c](https://github.com/torvalds/linux/blob/v6.12/drivers/remoteproc/qcom_q6v5_mss.c) · [mdt_loader.c](https://github.com/torvalds/linux/blob/v6.12/drivers/soc/qcom/mdt_loader.c) · [net/qrtr/smd.c](https://github.com/torvalds/linux/blob/v6.12/net/qrtr/smd.c) · [regulator/core.c](https://github.com/torvalds/linux/blob/v6.12/drivers/regulator/core.c)
- binding：[qcom,ath10k.yaml](https://github.com/torvalds/linux/blob/v6.12/Documentation/devicetree/bindings/net/wireless/qcom,ath10k.yaml)
- linux-firmware：[ath10k/WCN3990/hw1.0](https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git/tree/ath10k/WCN3990/hw1.0) · [WHENCE](https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git/tree/WHENCE)
- pmOS：[MSM8998 WLAN 章节](https://wiki.postmarketos.org/wiki/Qualcomm_Snapdragon_835_(MSM8998)#WLAN) · [sagit 设备页](https://wiki.postmarketos.org/wiki/Xiaomi_Mi_6_(xiaomi-sagit))
- 社区先例：[jhugo C630 README（msm8998 主线 Wi-Fi 步骤）](https://github.com/jhugo/linux/blob/5.5rc2_wifi/README) · [degdag W.I.P_sagit_mainline（sagit 5.15 port）](https://github.com/degdag/W.I.P_sagit_mainline) · [ginkgo WCN3990 完整记录](https://github.com/Huabin1010/ginkgo-mainline-linux/blob/main/docs/ginkgo-wifi-complete-2026-08-18.md)
- userspace：[qrtr](https://github.com/linux-msm/qrtr) · [rmtfs](https://github.com/andersson/rmtfs) · [pd-mapper](https://github.com/andersson/pd-mapper) · [tqftpserv](https://github.com/linux-msm/tqftpserv)（[translate.c](https://github.com/linux-msm/tqftpserv/blob/master/translate.c)）· [diag](https://github.com/andersson/diag) · [pil-squasher](https://github.com/andersson/pil-squasher) · [qca-swiss-army-knife](https://github.com/qca/qca-swiss-army-knife)
- 本项目：[mainline-linux.md](./mainline-linux.md)（R7）· [wifi-stack.md](./wifi-stack.md) · [modem-chain.md](./modem-chain.md)（R6）· [recon/r11-notes.md](../recon/r11-notes.md)（本文证据簿）
