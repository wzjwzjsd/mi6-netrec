# 小米6（sagit）recovery 内 Wi-Fi 驱动栈调研（R1）

- 日期：2026-12-12（R1，调研员 r1-wifi-driver）
- 设备：Xiaomi Mi 6 / sagit / msm8998（SD835），MIUI 10.3.1.0 Android 8.0，内核 `4.4.78-perf-g075c3f9 #1 SMP PREEMPT`，BL 已解锁
- 目标：在 **TWRP recovery（使用 stock 内核）** 内 bring-up Wi-Fi → `adbd` TCP 5555
- 证据分级：✅ 本地实测/实测文件解析；🟡 公开资料 + 本地交叉印证；⚠️ 未证实（需上机验证）

---

## 0. 一页结论（先看这里）

| 问题 | 结论 | 关键证据 |
|---|---|---|
| 芯片是 QCA6174 还是 WCN3990 | **WCN3990**（Qualcomm WLAN/BT combo，固件家族 `WLAN.HL.*`）。**不是 QCA6174** | `/firmware/image/wlanmdsp.mbn` 内串 `QC_IMAGE_VERSION_STRING=WLAN.HL.1.0.c5-00351-QCAHLSWMTPLZ-4`、`ro.wlan.chip=39xx`、DT 节点 `qcom,icnss@18800000` + `qcom,wcn3990-wifi` + `bt_wcn3990`、内核/模块 SNOC 路径 ✅ |
| stock `qca_cld3_wlan.ko` 能否在 TWRP（stock 内核）直接 insmod | **能，但唯一硬性前提是 recovery 必须用 stock 内核二进制**（不能换自编内核）。stock 模块与 stock 内核是同一 build：vermagic 完全一致、modversions CRC 匹配、PKCS#7 签名由该内核内建公钥验证通过 | 内核 config：`CONFIG_MODULES=y`、`CONFIG_MODVERSIONS=y`、`CONFIG_MODULE_SIG=y`、**`CONFIG_MODULE_SIG_FORCE=y`**；备份 boot 与 recovery 的内核区 **逐字节相同**（md5 `d9643201651166361e8b4acb8d82c9cf`，16,682,232 B）✅ |
| 重编模块塞进 stock 内核 | **基本不可行**：`MODULE_SIG_FORCE=y` 会拒绝非 Xiaomi 私钥签名的模块；即使签名绕过，modversions 也要求 CRC 与 stock 内核完全一致（需同一 commit + 同一 config） | 同上 defconfig + 内核 strings 中 `PKCS#7`/`module verification failed` 代码 ✅ |
| 只 insmod 就能出 wlan0 吗 | **不能**。WCN3990 固件下载链路依赖 **modem DSP（MSS）先起来 + 用户态 daemon**（`tftp_server`、`cnss-daemon` 等），这也是同平台 mainline 需要 `pd-mapper/rmtfs/tqftpserv` 的原因 | ① `modem.b17` 固件里有 `/readonly/firmware/image/wlanmdsp.mbn` TFTP 路径串；② stock 用户态有 `/vendor/bin/tftp_server`、`/vendor/bin/cnss-daemon`、`/vendor/bin/pm-service`、`/vendor/bin/rmt_storage`、`/vendor/bin/pd-mapper`；③ 专利 CN108770042B 描述的正是「系统起不来时启动 WLAN 最小子系统」：`hwservicemanager + tftp_server + cnss-daemon + insmod qca_cld3_wlan.ko + wpa_supplicant` 🟡 |
| 固件在哪 | **modem 分区**（`/dev/block/bootdevice/by-name/modem`，FAT16，192 MB，stock 挂 `/firmware`）的 `/firmware/image/`；配置在 system 分区 `/vendor/etc/wifi/`；MAC 在 `/persist/wlan_mac.bin` | 本地解包 modem 备份 + stock init/fstab ✅ |
| 最小风险路线 | **A：stock 内核 + stock 模块 + TWRP ramdisk + 最小 Qualcomm WLAN 用户态栈**；B（重编内核+模块）仅当 A 在 ABI/签名上被证伪 | 见 §6 决策树 |

> 一句话：**驱动/签名/vermagic 这关是通的（只要内核用备份里的 stock 内核）；真正的难点在「recovery 里把 modem DSP 和 Qualcomm WLAN 用户态栈拉起来」。**

### 0.1 运行态补充实测（lead，2026-12-12 22:09，stock 系统 root 通道）

| 项 | 实测值 | 对方案的含义 |
|---|---|---|
| `/sys/module/wlan/parameters/fwpath` | **空** | qcacld 启动时不依赖外部 ini/mac 路径（缺省内建配置）；recovery 不需要造 `/vendor/firmware/wlan/qca_cld/`（仍可作可选兜底） |
| `/sys/module/firmware_class/parameters/path` | **空** | stock 内核**没有**靠 firmware_class.path 加载 WLAN 固件；也说明 WLAN 固件不是走内核 request_firmware 的 |
| `/lib/firmware` | **不存在** | 同上，排除「内核直接从 /lib/firmware 取固件」这条 |
| `/proc/modules` | `wlan 7077888 0 - Live` | stock 模块已加载、运行中 |
| 进程 | `cnss-daemon(system)`、`cnss_diag(system)`、`wpa_supplicant(wifi)`、`wificond(wifi)` | 运行态确有 cnss-daemon；与「BDF 由 cnss-daemon 下发」一致 |
| 挂载 | `/firmware` = `/dev/block/sde41` vfat ro（192 MB，modem 分区）；`/bt_firmware` = sde32 vfat；`/vendor -> /system/vendor`；**无** `/vendor/firmware_mnt`、无 `/system/vendor/firmware_mnt` | 固件路径就是 `/firmware/image/`；TWRP BoardConfig 里的 `firmware_class.path=/vendor/firmware_mnt/image` 是**模板遗留、不可用** |
| 其它模块参数 | `con_mode=0`、`country_code=(null)`、`enable_11d=-1`、`prealloc_disabled=1`、`qdf_dbg_mask=0`；`icnss` 的 `dynamic_feature_mask=1`、`quirks=384` | 缺省模式即可工作；debug 时可调 |
| DT | `/proc/device-tree/soc` 同时有 `qcom,icnss@18800000` 和 `qcom,msm_ath10k_wlan`；icnss 节点**无** `firmware-name` 属性 | 再次证明内核不按名字取 WLAN 固件 |
| 内核 Image strings | 有 `icnss_qmi_wlfw_clnt_*`，**无** `wlanmdsp`/`bdwlan` 字样；cnss-daemon strings 有 `/firmware/image/`、`bdwlan.bin`、`bdwlan.%03x`、`bdwlan.b%02x`，**无** `wlanmdsp` | 见 §4.2 的「谁下载什么」结论 |

---

## 1. 芯片判定：WCN3990（证据链）

### 1.1 结论与影响

sagit 的 Wi-Fi 是 **WCN3990**（Qualcomm 2017 年 WLAN/BT combo，SD835 平台配套），通过 **SNOC** 总线和 **ICNSS**（Integrated Connectivity SubSystem）驱动接入，WLAN 固件家族版本串为 `WLAN.HL.*`。
因此：**不要找 QCA6174/Rome 的固件（`WLAN.RM.*`、`bdwlan30.bin`+`athwlan.bin` 的 Rome 组合），也不要使用 ath10k/QCA6174 的 board-2.bin。**

### 1.2 证据

1. **固件版本串（最硬）** ✅
   ```bash
   strings -a firmware/wlanmdsp.mbn | grep QC_IMAGE_VERSION_STRING
   # QC_IMAGE_VERSION_STRING=WLAN.HL.1.0.c5-00351-QCAHLSWMTPLZ-4
   ```
   `WLAN.HL.*`/`QCAHLSWMTPLZ` 是 WCN3990 家族固件命名；QCA6174 是 `WLAN.RM.*`/`QCARMSWPZ`。
   交叉证据（公开固件库/社区）：WCN3990 固件即 `WLAN.HL.*-QCAHLSWMTPLZ-*`（[ginkgo(WCN3990) 文档](https://raw.githubusercontent.com/Huabin1010/ginkgo-mainline-linux/c070fbf7ef08f15647063953e30404eb1a0ee1fd/docs/ginkgo-wifi-complete-2026-08-18.md)、[linux-firmware ath10k WCN3990 目录](https://git.ti.com/cgit/processor-firmware/ti-linux-firmware/log/ath10k/WCN3990)）。

2. **系统属性** ✅ `ro.wlan.chip=39xx`（`prop.default`，`/system/etc/prop.default` 第 428 行）。

3. **内核/设备树** ✅（备份 boot.img 解出的 stock 内核 + appended DTB）
   - 内核符号：`icnss_*`、`wlfw_*`（QMI WLAN Firmware 服务）、`msm_ipc_router*`、`hif_snoc`（qca_cld 模块内），内核 config `CONFIG_ICNSS=y`；
   - DTB 节点：
     - `/soc/qcom,icnss@18800000`（`compatible = "qcom,icnss"`，含 `qcom,wlan-msa-memory`、4 路 vdd regulator）→ **实际使用**
     - `/soc/qcom,msm_ath10k_wlan`（`compatible = "qcom,wcn3990-wifi"`，**status = "disabled"**）→ mainline 风格 ath10k 节点，stock 未启用
     - `/vendor/bt_wcn3990`（`compatible = "qca,wcn3990"`）、`/soc/slim@17240000/wcn3990`
   - 模块内字符串（模块本身是 qcacld-3.0 多 target 统一编译）：`hif_snoc_*`、`host_ce_cfg_wcn3990`、`WCN3990_V1/V2/V2.1`；同时存在 `qca6174`/`bdwlan30.bin`/`athwlan.bin`/`epping*` 等 Rome 字符串（**这正是"以为是 QCA6174"的分歧来源**，它们只是编译进去的其它 target 支持表，运行时按 icnss 探测到的 target 选择）。

4. **外部资料** 🟡
   - TechInsights 拆解报告：WCN3990 die 取自 **Xiaomi Mi 6**（[技服报告](https://techinsights.com/products/far-1706-801)）。
   - mainline Linux sagit 设备树：Bluetooth 节点 `compatible = "qcom,wcn3990-bt"`（[LKML patch v11](https://lkml.iu.edu/hypermail/linux/kernel/2211.0/07851.html)、[patchew](https://patchew.org/linux/20221005181528.1038629-1-dsankouski@gmail.com/20221005181528.1038629-3-dsankouski@gmail.com/)）。
   - postmarketOS msm8998 页面 WLAN 章节：需要 WCN3990 的 `wlanmdsp.mbn` + ath10k snoc（[wiki](https://wiki.postmarketos.org/wiki/Qualcomm_Snapdragon_835_(MSM8998)#WLAN)）。

### 1.3 分歧说明（QCA6174 一说的来源）

- stock 模块 strings 里同时有 `athwlan.bin`、`bdwlan11/13/20/30.bin`、`epping*.bin`、`otp*.bin`——这些都是 qcacld-3.0 里 **Rome/QCA6174（含 epping 工厂测试）target 的固件名表**；高通把多 target 支持编译进同一个 `qca_cld3_wlan.ko`，不能据此判定硬件。
- 真正决定硬件的是：DT 的 `qcom,icnss@18800000`（WCN3990/SNOC）+ 实际固件 `wlanmdsp.mbn`（`WLAN.HL.*`）+ `ro.wlan.chip=39xx`。

---

## 2. 开源代码获取情况

### 2.1 Xiaomi 开源内核（MiCode）

- 仓库：[MiCode/Xiaomi_Kernel_OpenSource](https://github.com/MiCode/Xiaomi_Kernel_OpenSource)
- sagit 相关分支（README）：`sagit-n-oss`（N）、**`sagit-o-oss`（Android O，base tag `LA.UM.6.4.r1-04900-8x98.0`）**、`sagit-p-oss`（P）。
  - 分支头：`sagit-o-oss` = commit `8da5dc504f4f4cdc929dad60b5e6d3f37e7f5f52`
  - 仓库**只含内核树**（顶层无 `vendor/` 目录）→ **qcacld-3.0 驱动源码不在此仓库**。
- **stock 用户版 defconfig 存在**：`arch/arm64/configs/sagit_user_defconfig`（17,148 B）
  - 本地拉取（经 web）关键项 ✅：
    ```
    CONFIG_LOCALVERSION="-perf"
    CONFIG_MODULES=y
    CONFIG_MODULE_UNLOAD=y
    CONFIG_MODULE_FORCE_UNLOAD=y
    CONFIG_MODVERSIONS=y
    CONFIG_MODULE_SIG=y
    CONFIG_MODULE_SIG_FORCE=y
    CONFIG_MODULE_SIG_SHA512=y
    CONFIG_ICNSS=y
    CONFIG_CFG80211=y
    CONFIG_FW_LOADER_USER_HELPER_FALLBACK=y
    # CONFIG_IKCONFIG is not set
    CONFIG_IPC_ROUTER=y
    CONFIG_MSM_QMI_INTERFACE=y
    CONFIG_MSM_PIL=y 及 CONFIG_MSM_PIL_MSS_QDSP6V5=y
    CONFIG_VFAT_FS=y / CONFIG_EXT4_FS=y
    CONFIG_WIL6210=m
    # 无 CONFIG_ATH10K*（stock 内核没有 mainline ath10k）
    ```
  - 与实测内核一致：内核 Image 内 vermagic 串 = `4.4.78-perf-g075c3f9 SMP preempt mod_unload modversions aarch64`，且无 `IKCFG_ST`（`CONFIG_IKCONFIG is not set` 一致）✅

### 2.2 qcacld-3.0（模块源码）从哪来

- stock 模块内编译路径证据 ✅：
  ```
  /home/work/sagit-o-stable-build/kernel/msm-4.4/../../vendor/qcom/opensource/wlan/qcacld-3.0/core/hdd/src/wlan_hdd_assoc.c
  /home/work/sagit-o-stable-build/kernel/msm-4.4/../../vendor/qcom/opensource/wlan/qcacld-3.0/../qca-wifi-host-cmn/hif/src/snoc/if_snoc.c
  ```
  → Xiaomi 在 Android 树里用 `vendor/qcom/opensource/wlan/{qcacld-3.0,qca-wifi-host-cmn}`，对应 **CAF 分支 `LA.UM.6.4.r1-04900-8x98.0` 时代的 qcacld-3.0**。
- 获取途径（未在本次下载验证，属"若需重编"才用）⚠️：
  - CodeAurora/CAF 发布包（`vendor/qcom/opensource/wlan`，版本需匹配 LA.UM.6.4.r1）；
  - GitHub 上各 msm8998 机型（OnePlus 5/5T、Nokia 8 等）的 `vendor/qcom/opensource/wlan` 镜像仓库（同一 CAF 基线，注意先 `diff` 版本）。
  - **注意**：Xiaomi 未公开 `vendor/qcom/opensource/wlan`，只有内核部分开源 → 重编模块要自己找同版本 CAF 源码。

### 2.3 上游 mainline 支持情况

| 驱动 | 是否支持 WCN3990 | 结论 |
|---|---|---|
| `ath10k` | **支持**（`ath10k_snoc`，自 Linux 4.17/5.x 起，需 WCN3990 hw1.0 的 `firmware-5.bin`+`board-2.bin` 及 `wlanmdsp.mbn`） | 但 stock 4.4 内核**没有** ath10k（defconfig 无 `CONFIG_ATH10K*`，DT 的 `qcom,msm_ath10k_wlan` 是 `disabled`）→ **stock 内核上不可用** |
| `wil6210` | **不支持**（60GHz 11ad，仅 802.11ad 芯片） | 无关（stock 里 `CONFIG_WIL6210=m` 是为 Mi 6 的 11ad? 实际不对应 WLAN 主链路，忽略） |

---

## 3. 「stock 模块能否在 TWRP（stock 内核）直接 insmod」——完整条件与验证

### 3.1 硬性条件清单

| 条件 | stock 内核实际情况 | 结论 |
|---|---|---|
| `CONFIG_MODULES=y` | defconfig `CONFIG_MODULES=y`；stock 系统 `/proc/modules` 有 `wlan`（lead 实测） | ✅ |
| vermagic 完全一致 | 模块 `.modinfo`: `4.4.78-perf-g075c3f9 SMP preempt mod_unload modversions aarch64`；内核 Image 内同串 | ✅（同一内核） |
| `CONFIG_MODVERSIONS` CRC 匹配 | defconfig `CONFIG_MODVERSIONS=y`；模块有 `__kcrctab`/`__versions`（`readelf -S` 见 `__kcrctab`） | ✅ **仅当 recovery 内核 = stock 内核** |
| 模块签名可被内核验证 | defconfig **`CONFIG_MODULE_SIG=y` + `CONFIG_MODULE_SIG_FORCE=y`**；模块签名 `PKCS#7 sha512`，signer = `Build time autogenerated kernel key`（key `E6:5D:65:F2:69:1A:4D:A6`）——即该内核构建时生成的密钥，公钥内建在 stock 内核中 | ✅ stock 模块 + stock 内核通过；**其它内核/自编模块会被拒** |
| SELinux | recovery cmdline `androidboot.selinux=permissive`（TWRP BoardConfig 也如此）；stock recovery 备份 cmdline 也带 permissive | ✅ |
| 内核里 icnss / SNOC / cfg80211 支持 | `CONFIG_ICNSS=y`、`CONFIG_CFG80211=y`、`CONFIG_CNSS_GENL=y`；模块 `depends:` 为空（cfg80211 是内建的） | ✅ |

### 3.2 为什么 **必须用 stock 内核**

1. **签名**：`MODULE_SIG_FORCE=y` 只信任 stock 内核内建的构建密钥。若 recovery 换成自编内核（自己的密钥），stock 模块签名验证会失败 → 被拒（若自编内核也 FORCE=y）；即使自编内核 FORCE=n 放行（被 taint），还有第 2 条。
2. **modversions ABI**：模块导入的每个内核符号都带 CRC；stock 模块的 CRC 由 stock build 的 config + 源码决定。自编内核即使版本串相同，只要 config/源码有差异，CRC 就可能不同 → `disagrees about version of symbol module_layout` / `Unknown symbol`。
3. **实测**：备份里的 **stock boot 与 stock recovery 内核区逐字节相同** ✅：
   ```
   boot.img / recovery.img: kernel_size = 16,682,232 (Image.gz + appended DTB)
   md5(boot kernel region)     = d9643201651166361e8b4acb8d82c9cf
   md5(recovery kernel region) = d9643201651166361e8b4acb8d82c9cf
   ```
   另：stock Image 头 `image_size=0x2353000`，`_head` 基址 `0xffffff8008080000`（与 ailookme 一致）。

4. **⚠️ 警告：本地 TWRP 设备树里的 `prebuilt/Image.gz-dtb` 不能当作 stock 内核直接用**
   - 文件 `recresearch/android_device_xiaomi_sagit-android-9.0/prebuilt/Image.gz-dtb` 只有 **2,221,056 B**，gzip 流**不完整**（`zlib` 解压只得到 4,192,141 B 就 EOF，`eof=False`）→ 本地副本被截断（下载/打包不完整）。
   - 更关键：解出的 ARM64 Image 头 `image_size=0x2a06000`（44,040,192 B），与 stock Image 的 `0x2353000`（37,076,992 B）**不同** → 该 prebuilt 很可能不是 stock 内核，而是别人按 `Miccia94/kernel_xiaomi_msm8998 twrp` 分支自编的内核。**若 TWRP 用它，stock 模块的签名/CRC 风险极大。**
   - 因此 R2 取官方 TWRP 镜像时必须做「recovery 内核 md5 比对」（见 §3.3），不一致就改为「stock 内核 + TWRP ramdisk」重新打包。

### 3.3 验证命令

**A. host 侧（已实测）**
```bash
cd $HOME/mi6-netrec/artifacts
modinfo ./qca_cld3_wlan.ko | head -12        # vermagic / sig_id / signer / sig_key
readelf -p .modinfo ./qca_cld3_wlan.ko        # depends= 为空, vermagic 字符串
readelf -S ./qca_cld3_wlan.ko | grep -E 'kcrctab|versions'   # 有 __kcrctab → CONFIG_MODVERSIONS

# 提取 stock 内核并比对（boot.img = 官方 stock boot）
python3 - <<'EOF'
import struct, hashlib
d = open('$HOME/mi6/boot.img','rb').read()
ks = struct.unpack('<I', d[8:12])[0]          # header v0: kernel_size
print(ks, hashlib.md5(d[4096:4096+ks]).hexdigest())
EOF
# 期望 16682232 d9643201651166361e8b4acb8d82c9cf
```

**B. 手机 stock 系统（root shell，验证"签名强制"与模块/固件运行态；lead 执行）**
```bash
cat /proc/modules | grep -E 'wlan|icnss'
ls /sys/module/wlan/parameters/            # 有 con_mode/country_code/fwpath...
cat /sys/module/wlan/parameters/fwpath
dmesg | grep -iE 'icnss|wlan|qca_cld|hif_snoc|qmi|fw' | tail -80
# 验证未签名模块会被拒（把某个未加载的 stock 模块的 PKCS#7 签名截掉再 insmod）：
#   host 侧：python3 - <<'EOF'  读 exfat.ko，rfind(b'~Module signature appended~\n')，截断写 unsigned.ko
#   adb push unsigned.ko /data/local/tmp/ ; /data/local/tmp/exploit1 0 "insmod /data/local/tmp/unsigned.ko"
#   期望：insmod 失败 + dmesg 出现 "module verification failed: signature and/or required key missing - tainting kernel"
#   （stock defconfig 是 MODULE_SIG_FORCE=y，应直接拒绝；若居然成功加载，说明实际 kernel 与公开 defconfig 不符 → 需重新评估）
```

**C. recovery 侧（boot 进自编 recovery 后，通过 /cache 日志回传，见 §4.4）**
```bash
dmesg | grep -iE 'icnss|hif_snoc|wlan|qca|firmware'
cat /proc/modules | grep wlan
ip link ; ls /sys/class/net/
cat /sys/module/wlan/parameters/fwpath
```

---

## 4. 固件与 recovery 加载方案

### 4.1 固件文件清单（都在 modem 分区 `/firmware/image/`）✅

本地解包备份 `partitions/modem.img`（`/dev/block/sde41`，201,326,592 B，FAT16，stock fstab 挂 `/firmware`）得到：

| 文件 | 大小 | md5 | 说明 |
|---|---|---|---|
| `wlanmdsp.mbn` | 3,384,508 | `8b662a0045e8f9616f75168a8285df9c` | **WLAN 固件镜像**；`WLAN.HL.1.0.c5-00351-QCAHLSWMTPLZ-4` / `QCAHLAWPDLQ` |
| `bdwlan.bin` | 19,152 | `84b36e8fa1b7394454a1c8a48e4f233f` | BDF 默认（board_id=0xff 时用） |
| `bdwlan.{102,104,105,106,108,b04,b07,b09,b0a,b0b}` | 各 19,152 | 见 §8 | 按 board id 选择的 BDF 变体（bootloader/驱动会报 board_id，如 `bdwlan.bXX`） |
| `bdf_c2.bin`,`bdf_c2.b09`,`bdf_d5.bin`,`bdf_d5s.bin` | 各 19,152 | — | 其它项目板 BDF（同目录附带） |
| `mba.mbn`, `modem.mdt/modem.b00..b28`, `adsp.*` … | — | — | modem/adsp PIL 镜像（bring-up modem 需要） |

非固件分区的配套文件：

| 文件（stock 路径） | 内容/来源 |
|---|---|
| `/vendor/etc/wifi/WCNSS_qcom_cfg.ini`（system 分区） | WLAN 配置 ini（md5 `0ea2ee7e3efd106754f3ff944fc8dc07`），`/vendor/firmware/wlan/qca_cld/WCNSS_qcom_cfg.ini` 是指向它的 **symlink** |
| `/persist/wlan_mac.bin`（persist 分区 sda14, ext4） | 18 B：`wlan0=<device-mac>`；`/vendor/firmware/wlan/qca_cld/wlan_mac.bin` 指向它（symlink） |
| `/vendor/lib/modules/qca_cld3_wlan.ko`（system） | stock 模块 6,980,286 B，md5 `d02b082fce637c652c97d151aefe721e`；同时存在 `/system/lib/modules/qca_cld3_wlan.ko` |
| `/vendor/bin/tftp_server` | QMI 版 TFTP/RFS 服务（91,352 B） |
| `/vendor/bin/cnss-daemon` | WLFW QMI 客户端（BDF/校准/MAC），65,720 B；读 `/firmware/image/`、写 `/data/misc/wifi/wlfw_cal_%02d.bin` |
| `/vendor/bin/pm-service` / `pm-proxy` | 外设管理器（启动 modem/MSS 等 PIL 子系统） |
| `/vendor/bin/rmt_storage` | 远端存储（modem EFS，modemst1/2） |
| `/vendor/bin/pd-mapper` | protection-domain mapper（USR/QRTR 服务发现） |
| `/vendor/bin/hw/wpa_supplicant`、`/system/bin/iw` | 用户态 supplicant / 工具 |
| `/vendor/bin/hw/android.hardware.wifi@1.0-service` | Android WiFi HAL（TWRP 里可不用，`wpa_supplicant` 直连 nl80211 即可） |

### 4.2 加载链路：谁下载什么（回答 lead 22:09 的关键问题）

**问题**：WLAN 固件下载到底是 `cnss-daemon` 走 QMI WLFW，还是内核 `icnss` 走 `request_firmware`？

**结论（按证据分三件事，别再混为一谈）：**

| 文件 | 谁发起 | 谁提供数据 | 证据 |
|---|---|---|---|
| `wlanmdsp.mbn`（WLAN 固件镜像 3.38 MB） | **modem DSP（MSS）固件里的 TFTP 客户端** | 用户态 **`/vendor/bin/tftp_server`**（读 `/firmware/image/` 或经 RFS 映射） | ✅ `modem.b17` 内有 TFTP 协议代码 + 字面路径 `/readonly/firmware/image/wlanmdsp.mbn`、`/readonly/vendor/firmware/wlanmdsp.mbn`；⚠️ 内核 Image 无 `wlanmdsp` 字样、模块无 `wlanmdsp` 字样、host system.img 全盘 raw grep 也无该字符串 → **不可能是内核 request_firmware，也不是 cnss-daemon** |
| `bdwlan.bin` / `bdwlan.bXX`（BDF/board data） | **用户态 `cnss-daemon -n -l`**（QMI WLFW 客户端） | cnss-daemon 从 `/firmware/image/` 读文件，经 QMI WLFW 下发 | ✅ cnss-daemon strings：`bdwlan.bin`、`bdwlan.%03x`、`bdwlan.b%02x`、`/firmware/image/`、`/vendor/firmware/`、`WLFW service connected`、`Failed to Download the BDF File`、`Wait for CNSS_BDF_DOWNLOAD_DONE` |
| `WCNSS_qcom_cfg.ini` / `wlan_mac.bin` | qcacld 驱动自身（可选/兜底） | 文件系统（`fwpath` 参数目录） | ⚠️ 运行态 `fwpath` 为空、`/lib/firmware` 不存在、模块内无绝对路径字面量 → stock 缺省模式**不依赖**这两个文件；MAC 正常由 cnss-daemon 经 QMI（DMS→WLFW）写入，`wlan_mac.bin` 只是回退（模块 strings：`MAC is not programmed in platform driver ..., use wlan_mac.bin`） |

**整体链路（现已基本闭合）：**

```
[modem DSP (MSS)]  ← 必须有它：它同时提供 (a) TFTP 客户端（要 wlanmdsp.mbn）(b) QMI WLFW 服务端
   ▲ 启动方式【未证实：bootloader 预加载 or recovery 内用户态 pm-service 拉起，见 §4.2.1】
   │
   ├─ TFTP RRQ "/readonly/firmware/image/wlanmdsp.mbn" ──> host 用户态 tftp_server ──> 读 /firmware/image/wlanmdsp.mbn
   │                                                                  └─> WLAN 固件镜像送达 WCN3990 / FW boot 完成
   ├─ QMI WLFW（BDF download）<── cnss-daemon ── 读 /firmware/image/bdwlan.*
   └─ QMI WLFW（MAC/cal/模式）<── cnss-daemon
                 │
内核 icnss（内建，SNOC/CE，QMI WLFW 客户端）──> 探测/加载 qca_cld3_wlan.ko ──> wlan0 (cfg80211)
                 └─ wpa_supplicant/iw（nl80211）──> 连 Wi-Fi ──> adbd TCP
```

交叉证据：
- mainline msm8998 WLAN 页：**MSS(modem) remoteproc 必须先运行**；`wlanmdsp.mbn` 要和 `modem.mdt` 放同一目录；用户态需要 `pd-mapper/tqftpserv/rmtfs`（[postmarketOS](https://wiki.postmarketos.org/wiki/Qualcomm_Snapdragon_835_(MSM8998)#WLAN)；[LKML 讨论](https://lore-kernel.gnuweeb.org/linux-wireless/49bcc88d-2562-40c9-81f6-64a48deb2066@freebox.fr/t.atom)）。Android 侧的 `tqftpserv/tqftpserv` ≈ `/vendor/bin/tftp_server`，`rmtfs` ≈ `rmt_storage`，`pd-mapper` 同名。
- 同 ICNSS 平台（Redmi Note 7，wcn399x）：拉起 `cnss-daemon` 后 Wi-Fi 可用，说明 BDF/固件链路的用户态另一半就是 cnss-daemon（[pmaports issue #494](https://gitlab.nura.eco/nura/pmaports/-/work_items/494)）🟡
- stock 用户态对应物齐全：`tftp_server`、`cnss-daemon`、`pm-service/pm-proxy`、`rmt_storage`、`pd_mapper`（stock init.rc/init.target.rc 服务定义）✅
- 专利 **CN108770042B**（"启动 WLAN 最小子系统"）给出的 recovery 级步骤：挂载 system/vendor/persist 分区 → 启动 `hwservicemanager`、`tftp_server&`、`cnss-daemon -n -l&`、`startnet&` 等基础服务 → `insmod /sbin/qca_cld3_wlan.ko` → `wpa_supplicant`/`wpa_cli` 扫描连接（[Google Patents](https://patents.google.com/patent/CN108770042B/zh)）🟡 —— 注意：该列表里**没有** pm-service/rmt_storage/pd-mapper，暗示其场景下 modem/MSS 已由 bootloader 或系统启动，recovery 只需补 WLAN 用户态两件套 + 驱动。

> 源码级确认说明：Xiaomi 开源仓库只有内核（无 `vendor/qcom/opensource/wlan`、无 cnss-daemon 源码），`qcacld-3.0`/`cnss-daemon` 闭源，**无法从 Xiaomi 源码直接确认**；上述结论来自 stock 二进制字符串 + 内核/模块符号 + mainline/专利交叉验证，一致性很高。

#### 4.2.1 ★关键未知：modem(MSS) 是否在 recovery 启动时已经跑着？

- 若 **bootloader（XBL/ABL）在每次 boot 前已加载 modem**（Android 和 recovery 都一样），那么 recovery 里 modem 的 TFTP/WLFW 服务天然可用 → 只需 `tftp_server + cnss-daemon + insmod + wpa_supplicant`（与专利列表吻合）。
- 若 **modem 是由 Android 用户态拉起的**（`pm-service` + `pm-proxy` + `rmt_storage` + `pd_mapper`），recovery 里就必须先拉这套（复杂度和失败点大增）。
- 目前**没有决定性本地证据**（bootloader 镜像里的 modem 加载逻辑被签名/加密段遮住：XBL 有 `boot_elf_loader`/EfsLib/Sahara 痕迹但字符串里无 modem；stock 内核 `firmware_class.path` 为空、`/lib/firmware` 不存在，说明 modem 固件大概率**不是** Linux 用 request_firmware 拉的）。**上机第一步就能判定**（见 §4.3 的 `MODEM_STATE` 检查），务必把它作为第一个实验点。
```bash
# 进 recovery 后先看（不启动任何东西）：
ls /sys/bus/msm_subsys/devices/ 2>/dev/null; for f in /sys/bus/msm_subsys/devices/*/state; do echo "$f: $(cat $f)"; done
dmesg | grep -iE 'pil|subsys|modem|mba|icnss' | head -50
# 也可看 QMI 服务是否可达（若有 qrtr/lookup 工具）：
#   qrtr-lookup | grep -i -E 'wlfw|tftp|wlan'   （TWRP 里可能没有该工具）
```

### 4.3 recovery 侧方案（最小改动）

前提：recovery 内核 = stock 内核（§3.2）。ramdisk 只加**脚本**，二进制/固件全部从原分区挂载读取，避开 64 MB recovery 分区体积限制。
分区依据：`system=sde43(ext4 5GiB)`、`modem=sde41(vfat 192MiB)`、`persist=sda14(ext4 64MiB)`、`cache=sda16(ext4 256MiB)`（备份 meta 实测）。

固件路径 / kernel fw path（**stock 运行态两项都是空，别照 TWRP 模板走**）：
```bash
# stock 运行态（lead 22:09 实测）：firmware_class.path 为空、/lib/firmware 不存在、fwpath 为空，
# 但 Wi-Fi 仍工作 → WLAN 固件/BDF 不是走内核 firmware_class，/firmware/image 只给用户态 daemon 读。
# recovery 里必须做的是把 modem 分区挂到 /firmware（cnss-daemon 读 bdwlan.*；tftp_server 供 modem 取 wlanmdsp.mbn）。
# firmware_class.path 只有在"需要内核 PIL 加载 modem 镜像"时才需要（可选、无害）：
[ -w /sys/module/firmware_class/parameters/path ] && \
    echo -n /firmware/image > /sys/module/firmware_class/parameters/path
# 注意：TWRP BoardConfig 的 cmdline firmware_class.path=/vendor/firmware_mnt/image 是模板遗留
#       （stock /vendor 下没有 firmware_mnt），不要依赖；如需兼容可建 /vendor/firmware_mnt -> /firmware 符号链接。
```

ini/mac（可选兜底；stock 缺省模式不依赖）：
```bash
# stock 运行态 fwpath=空 + 模块内无绝对路径字面量 → 缺省配置即可工作（MAC 由 cnss-daemon 经 QMI 下发）。
# 仅当出现 MAC 异常/需要强制 ini 时再用：
#   mkdir -p /vendor/firmware/wlan/qca_cld
#   ln -sf /system/vendor/etc/wifi/WCNSS_qcom_cfg.ini /vendor/firmware/wlan/qca_cld/WCNSS_qcom_cfg.ini
#   ln -sf /persist/wlan_mac.bin                    /vendor/firmware/wlan/qca_cld/wlan_mac.bin
#   echo -n /vendor/firmware > /sys/module/wlan/parameters/fwpath
```

最小用户态栈（先判 modem 状态，再补 WLAN 用户态两件套 + 驱动）：
```bash
# ---- Step 0: 挂载（二进制/固件全部从原分区读，ramdisk 零增重）----
mount -t ext4 -o ro,nosuid,nodev /dev/block/bootdevice/by-name/system  /system
mount -t vfat -o ro,shortname=lower /dev/block/bootdevice/by-name/modem /firmware
mount -t ext4 -o rw,nosuid,nodev /dev/block/bootdevice/by-name/persist /persist
mount -t ext4 -o rw /dev/block/bootdevice/by-name/cache /cache

# ---- Step 1: 判定 modem(MSS) 是否已由 bootloader 加载（§4.2.1 的关键实验点）----
MODEM_STATE=$(cat /sys/bus/msm_subsys/devices/modem*/state 2>/dev/null | head -1)
dmesg | grep -iE 'pil|subsys|modem|mba' > /cache/netrec.dmesg-pil.txt
if [ "$MODEM_STATE" != "ONLINE" ]; then
  # 分支 A：modem 未起 → 拉 peripheral 链（复杂、失败点多；服务定义见 stock init.target.rc）
  #   注意 TWRP 内若没有 vndservicemanager，可从 /system/bin 拷贝后运行；
  #   hwservicemanager 只有 HIDL HAL 才需要，wpa_supplicant 直连 nl80211 不需要。
  /system/bin/vndservicemanager &
  /vendor/bin/pm-service & sleep 1; /vendor/bin/pm-proxy &
  /vendor/bin/rmt_storage &
  /vendor/bin/pd-mapper &
  # 轮询 ≤20s 等 modem ONLINE；超时则记录 dmesg 并停在此步骤（日志回传后再决定）
fi

# ---- Step 2: WLAN 用户态必备两件套 ----
/vendor/bin/tftp_server &                       # 供 modem 用 TFTP 取 /readonly/firmware/image/wlanmdsp.mbn
/vendor/bin/cnss-daemon -n -l &                 # 读 /firmware/image/bdwlan.*，经 QMI WLFW 下发 BDF/MAC/cal
sleep 2

# ---- Step 3: 驱动 ----
insmod /system/lib/modules/qca_cld3_wlan.ko
sleep 2; dmesg | grep -iE 'icnss|wlan|qca|hif_snoc' >> /cache/netrec.log

# ---- Step 4: 连网 ----
wpa_supplicant -B -Dnl80211 -i wlan0 -c /tmp/wpa_supplicant.conf
# 可选：iw dev wlan0 scan；静态 IP 或 busybox udhcpc -i wlan0
setprop service.adb.tcp.port 5555; stop adbd; start adbd     # TWRP 内置 adbd
```

### 4.4 ⚠️ 运维关键：无 USB 时如何调试 recovery

一旦 recovery 起来 Wi-Fi 不通，就**没有任何入口**。必须让 recovery 把日志写回可被 Android 读到的分区，然后重启回 Android 抓取：

```bash
LOG=/cache/netrec.log          # /cache 未加密、ext4；也可用 /persist（更小但稳）
exec >"$LOG" 2>&1
dmesg > "$LOG.dmesg.txt"        # 定期：dmesg | tail -300 >> ...
echo "exit $?" >> "$LOG"
sync; mount -o remount,ro /cache 2>/dev/null
```
回到 Android 后用临时 root + adb 读取：`/data/local/tmp/exploit1 0 "cat /cache/netrec.log"`（或先 `chmod 644`）。
另外内核 `CONFIG_PSTORE_RAM=y` + cmdline `ramoops_memreserve=4M`：panic 时 dmesg 会留在 pstore，重启后可看 `/sys/fs/pstore/`。

---

## 5. 若必须重编（plan B）的完整方案

> **前提结论**：在 `MODULE_SIG_FORCE=y` 且 Xiaomi 私钥不可得的情况下，**只重编模块没用**，必须连内核一起重编（自己的签名密钥，或关闭 FORCE）。这会失去「stock 内核 + stock 模块」的 ABI 保证，风险/工作量显著上升。仅当 plan A 被证伪（例如官方 TWRP 内核不是 stock 且无法换回）才走。

### 5.1 源码与分支

- 内核：`https://github.com/MiCode/Xiaomi_Kernel_OpenSource`，分支 `sagit-o-oss`（base `LA.UM.6.4.r1-04900-8x98.0`）；注意 stock 实际构建 commit 为 `075c3f9`（版本串里），MiCode 分支头是 `8da5dc50`，**可能不是同一 commit**。
- qcacld-3.0 + qca-wifi-host-cmn：CAF `LA.UM.6.4.r1` 对应版本（`vendor/qcom/opensource/wlan`），需从 CAF 发布包或同基线机型仓库找；基线不同会引入 ABI/行为差异。

### 5.2 工具链

- Android 8 时代 aarch64 交叉编译器：**gcc 4.9**（`prebuilts/gcc/linux-x86/aarch64/aarch64-linux-android-4.9`；32 位 `arm-linux-androideabi-4.9`）
- 也可用 AOSP 提供的 `aarch64-linux-android-4.9` binutils+gcc tarball（standalone）。

### 5.3 编译命令（内核）

```bash
export ARCH=arm64
export CROSS_COMPILE=aarch64-linux-android-
export CROSS_COMPILE_ARM32=arm-linux-androideabi-
make O=out sagit_user_defconfig
make O=out -j$(nproc)                 # 产物 out/arch/arm64/boot/Image.gz-dtb
```
内核签名关键改动（二选一）：
1. **推荐**：`CONFIG_MODULE_SIG=y` + `CONFIG_MODULE_SIG_FORCE=n`（放行自编模块，taint 无所谓）+ `CONFIG_MODULE_SIG_ALL=y`（自动签模块）；恢复 `CONFIG_MODULE_SIG_SHA512=y` 保持默认。
2. 或保留 FORCE=y，但内核/模块都用本次构建自动生成的密钥签（`scripts/sign-file` 同 key；自编内核内建的就是该公钥）——同样可行，只是要保证模块与内核同一次构建。

### 5.4 vermagic 对齐（如果坚持给 stock 内核配自编模块）

`vermagic = UTS_RELEASE + " SMP preempt mod_unload modversions " + arch`。stock 为：
```
4.4.78-perf-g075c3f9 SMP preempt mod_unload modversions aarch64
```
- `CONFIG_LOCALVERSION="-perf"`；
- `scripts/setlocalversion` 的 git 后缀要固定：不用 git 树构建，在源码根放 `.scmversion`（内容 `-g075c3f9`），或构建前 `export LOCALVERSION="-perf-g075c3f9"` 并确保 setlocalversion 不加东西；
- 校验：`scripts/extract-vmlinux` 后 `strings` 或 `modinfo` 比对；模块侧 `modinfo xxx.ko | grep vermagic`。
- **即便如此，modversions CRC 仍可能不一致**（源码 commit/config 不同）→ 模块加载报 `disagrees about version of symbol`。这是「只重编模块」不可行的根本原因。

### 5.5 外部模块（qcacld）编译

```bash
# 假设内核树在 ~/sagit-o-oss，qcacld 源码在 ~/wlan/{qcacld-3.0,qca-wifi-host-cmn}
cd ~/sagit-o-oss
make O=out ARCH=arm64 CROSS_COMPILE=$CROSS_COMPILE M=$HOME/wlan modules \
     CONFIG_QCA_CLD_WLAN=m WLAN_ROOT=$HOME/wlan
# 产物：qcacld-3.0/qca_cld3_wlan.ko（路径以 Kbuild 为准）
```
- 需要 `CONFIG_CFG80211=y`（内建）与 `CONFIG_ICNSS=y`（内建）与内核头文件一致；
- 签名：`MODULE_SIG_ALL=y` 时 modules_install/编译流程自动签；否则 `scripts/sign-file sha512 privkey.der cert.der qca_cld3_wlan.ko`。

### 5.6 ABI/风险/工作量

| 风险 | 说明 |
|---|---|
| 签名 | 自编模块放进 stock 内核 → 必被拒；必须同批重编内核 |
| modversions ABI | 不同 config/commit 的 CRC 不一致；内核结构体变动（如 `struct device` 布局）会直接崩 |
| 内核可启动性 | MiCode 源码 + stock defconfig 应可启动，但 TWRP ramdisk/分区表/verity 需一并适配；可能需 `clk_ignore_unused`、删 CoreSight 节点（mainline 经验，[msm8998 wiki](https://wiki.postmarketos.org/wiki/Qualcomm_Snapdragon_835_(MSM8998)#Booting)） |
| 回滚 | 只刷 recovery 分区，失败可回 Android；但**没有 USB/fastboot**，刷写只能靠 Android root dd，务必先备份/dd 回读校验 |
| 工作量估计 | 内核构建与跑通 2–5 人日；qcacld 同基线源码获取+编译 1–3 人日；WLAN bring-up 调试 3–10 人日；总 1–3 周量级（首次） |

---

## 6. 最小风险推荐路线 + 决策树

### 6.1 推荐：Plan A（stock 内核复用）

1. **内核必须用备份里的 stock 内核**（`mi6/boot.img` 的 kernel 区，或 stock `recovery.img` 同区，二者 md5 相同）：`d9643201651166361e8b4acb8d82c9cf`。不要用 TWRP 设备树里被疑自编的 prebuilt。
2. 镜像组织：`stock Image.gz-dtb + TWRP ramdisk` 用 mkbootimg 重打包（cmdline 至少保留 `androidboot.selinux=permissive`；可加 `firmware_class.path=/firmware/image`，但运行时 sysfs 也要设一次兜底）。
3. ramdisk 内只加一个 bring-up 脚本 + 日志回传逻辑；模块/固件/daemon 全部从 `/system`、`/firmware`、`/persist` 挂载后执行，体积增量 < 100 KB。
4. 首次验证目标拆成三级（避免一次改太多）：
   - L1：recovery 能起、日志能回传（`/cache/netrec.log`）；
   - L2：`insmod` 成功、`/proc/modules` 有 wlan、dmesg 有 icnss/SNOC 日志（无论 wlan0 是否出现）；
   - L3：`wlan0` 出现 → scan 成功 → 连上 AP → `adb connect <ip>:5555` 成功。
5. 若 L2 失败：看日志判定是签名/CRC 问题（→ 检查内核是否真 stock）还是 icnss/modem 问题（→ 补 daemon/固件路径）；若 L3 失败：优先怀疑 MSS 未起来或 tftp_server/cnss-daemon 未生效。

### 6.2 决策树

```
recovery 内核 md5 == stock(d96432...)? ──否──> 重打包用 stock 内核（本路线唯一硬前提）
        │是
insmod qca_cld3_wlan.ko 返回 0? ──否──> dmesg: "vermagic"/"disagrees about version"/"no symbol" → 内核不是 stock（回到上一步）
        │是                      └─ dmesg: "PKCS#7"/"module verification" → 签名问题（内核非 stock 或模块被改）
        │
icnss/SNOC 有 log、/proc/modules 有 wlan? ──否──> 检查 icnss 是否内建（CONFIG_ICNSS=y）、DT 是否被改
        │是
wlan0 出现? ──否──> 1) modem/MSS 是否起来（/sys/bus/msm_subsys/devices/modem*/state、dmesg）
        │              2) firmware_class.path=/firmware/image 是否设对；/firmware 是否挂上
        │              3) tftp_server/cnss-daemon 是否在跑（ps、dmesg）
        │              4) cnss_diag 可临时拉起来看 WLFW QMI 日志
        │是
scan/关联成功? ──否──> wpa_supplicant -dd 日志；检查 WCNSS_qcom_cfg.ini / wlan_mac.bin 是否可读
        │是
adb tcp 5555 可达 → 完成
```

### 6.3 兜底方案（Plan C，不走 recovery Wi-Fi）

如果 recovery 内 modem 栈实在拉不起来，可临时改为「Android 内完成刷机」：
- stock Android 已有临时 root + 无线 adb → 用 `dd` 直接写 boot/recovery/system/vendor/boot 等**原始镜像**（基于备份先回读校验）；
- 需要 TWRP 场景时：把要刷的文件放 `/cache`（ext4 未加密，TWRP 可读；`/data` 是 FBE，TWRP 可能解不开），进 TWRP 从 `/cache` 安装；
- 代价：不能像网络 recovery 那样随时传大文件 / 不方便；但完全绕开 WCN3990 驱动栈。

---

## 7. 未证实 / 待上机验证清单

1. ⚠️ stock 内核运行时确实 `MODULE_SIG_FORCE=1`：公开 `sagit_user_defconfig` 与内核 Image 均支持该结论，但**实际 kernel 是否与公开 defconfig 完全一致**（Xiaomi 内部 `sagit-o-stable` build）需用 §3.3B 的未签名模块测试确认。
2. ⚠️ **★ modem(MSS) 启动来源未定**：是 bootloader 预加载（则 recovery 天然可用）还是 Android 用户态 `pm-service` 拉起（则 recovery 必须补拉）。进 recovery 第一条命令就判：`/sys/bus/msm_subsys/devices/modem*/state` + `dmesg | grep -iE 'pil|subsys|modem'`。见 §4.2.1。
3. ⚠️ `tftp_server` 对 `/readonly/firmware/image/wlanmdsp.mbn` 的路径映射：本地 strings 里没看到 `/readonly`/`/firmware` 前缀（只有 `/persist`、`/vendor/rfs` 等 RFS 目录），推测其把请求路径映射到已挂载的 `/firmware`（或需要 `/readonly` 前缀符号链接）。**上机验证方法**：启动 tftp_server 后看它的 stdout/dmesg；若 modem RRQ 失败，尝试 `mkdir -p /readonly && ln -s /firmware /readonly/firmware`。
4. ✅ 已由运行态实测澄清：`fwpath` 为空、`firmware_class.path` 为空、`/lib/firmware` 不存在、无 `/vendor/firmware_mnt` → stock 的 WLAN 配置/固件不走这些路径；recovery 不需要造 ini/mac 目录（仅作可选兜底）。
5. ⚠️ `/data` 不可用时 cnss-daemon 的 cal 存储（`/data/misc/wifi/wlfw_cal_%02d.bin`）是否导致 FW 初始化失败；必要时在 recovery 里把 `/data/misc/wifi` 建成 tmpfs 空目录（cnss-daemon 的 cal 也可能只在特定模式才用）。
6. ⚠️ TWRP 官方镜像的 recovery 内核是否就是 stock 内核：R2 正在下载 `twrp-3.7.0_9-0`（33,452,032 B，md5 `808d7a9d1d992460ca1079ec91738c32`）。判断方法：从镜像头取 kernel_size，计算内核区 md5，与 stock `d9643201651166361e8b4acb8d82c9cf`（16,682,232 B）比较；**不一致就用备份 stock 内核 + TWRP ramdisk 重打包**。
7. ⚠️ 本地 TWRP 设备树 prebuilt/Image.gz-dtb 是截断+疑似自编内核（`image_size=0x2a06000` ≠ stock `0x2353000`），不能当作 stock 内核用（R2）。
8. ⚠️ 无 USB 下的 recovery 交互：TWRP 的 adbd 能否在无 USB gadget 的情况下只走 TCP（`service.adb.tcp.port`），需 R2 检查 TWRP ramdisk 的 init.usb.rc/adbd 行为。
9. ⚠️ `/vendor/bin/pm-service` 依赖 `vendor.qcom.PeripheralManager` binder 服务与 `vndservicemanager`；TWRP 若没有该 binder 服务，peripheral 链（分支 A）需从 system 分区临时拷运行时 + 启动 vndservicemanager，可行性未知。

---

## 8. 参考与证据附件

- 本地证据与命令原始输出：`mi6-netrec/recon/r1-notes.md`
- 备份介质：`$HOME/mi6-backup/`（partitions/modem.img、persist.img、recovery.img、system.img、boot.img 等）
- lead 抓取的固件副本：`mi6-netrec/artifacts/firmware/`（listing.txt 有全量 `/firmware/image` 清单）
- 外部链接：
  - [MiCode/Xiaomi_Kernel_OpenSource](https://github.com/MiCode/Xiaomi_Kernel_OpenSource)（sagit-o-oss，[sagit_user_defconfig](https://github.com/MiCode/Xiaomi_Kernel_OpenSource/blob/sagit-o-oss/arch/arm64/configs/sagit_user_defconfig)）
  - [postmarketOS MSM8998 — WLAN](https://wiki.postmarketos.org/wiki/Qualcomm_Snapdragon_835_(MSM8998)#WLAN)
  - [LKML: tqftpserv / `wlanmdsp.mbn` 需与 modem.mbn 同目录](https://lore-kernel.gnuweeb.org/linux-wireless/49bcc88d-2562-40c9-81f6-64a48deb2066@freebox.fr/t.atom)
  - [TechInsights WCN3990 (Xiaomi Mi 6) 拆解分析](https://techinsights.com/products/far-1706-801)
  - [mainline sagit DT（wcn3990-bt）patch](https://lkml.iu.edu/hypermail/linux/kernel/2211.0/07851.html)
  - 专利 [CN108770042B（启动 WLAN 最小子系统）](https://patents.google.com/patent/CN108770042B/zh)
  - [Linux 4.4 module-signing 文档](https://docs.kernel.org/translations/zh_CN/admin-guide/module-signing.html)
  - [DB845c Android.mk 中 WCN3990 固件清单（bdwlan.* + wlanmdsp.mbn）](https://android.googlesource.com/device/linaro/dragonboard/+/3b147e968f2198c27c357b2e8ce2c6c7fa44bf3b/db845c/firmware/Android.mk)
