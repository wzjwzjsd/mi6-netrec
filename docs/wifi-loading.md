# sagit（小米 6）WLAN 加载链与 recovery 联网方案（R3，v2 对齐 R1）

> 更新：2026-12-12 22:20（R3 v2，合并 R1 `docs/wifi-stack.md` 结论与 lead 22:09/22:15 数据）
> 作者：r3-wifi-loading（task-4）· 交付：`docs/wifi-loading.md`、`recon/r3-notes.md`、`tools/wifi-load-recovery.sh`
> 结论先行：**芯片 WCN3990**；recovery 联网的硬前提 = ①**stock 内核**（官方 TWRP 内核是自编 `4.4.78-perf+`，不能用）②**modem/MSS 在线**（它提供 TFTP 客户端与 QMI WLFW 服务）③用户态 `tftp_server` + `cnss-daemon` ④stock 模块 `qca_cld3_wlan.ko`。内核 icnss **不读**任何 WLAN 固件文件。

---

## 1. 方案变更（相对 v1 的修正）

| # | v1 的写法/推断 | v2 修正（依据） |
|---|---|---|
| 1 | 「内核未强制模块签名」（因 Image 里没有 `Loading of unsigned module is rejected`） | **错**。R1 从 Xiaomi `sagit_user_defconfig` 读到 **`CONFIG_MODULE_SIG=y` + `CONFIG_MODULE_SIG_FORCE=y` + `CONFIG_MODVERSIONS=y`**；stock 模块带 stock build key 的 PKCS#7 签名，所以**只有 stock 内核 + stock 模块**这一组合能过。v1 的「字符串缺失」推断不可靠，以 defconfig 为准。 |
| 2 | recovery 需要自建 `/vendor/firmware/wlan/qca_cld/{ini,mac}` 才能起驱动 | **降级为可选兜底**。stock 运行态 `fwpath` 为空、`firmware_class.path` 为空、无 `/lib/firmware`，Wi-Fi 仍工作 → stock 缺省模式**不依赖** ini/mac 文件；MAC 正常由 cnss-daemon 经 QMI 提供。R1 结论一致。 |
| 3 | `wlanmdsp.mbn` 由 modem 经 TFTP 取（未闭环） | **已闭环（R1）**：`modem.b17` 内有 TFTP 协议代码 + 字面路径 **`/readonly/firmware/image/wlanmdsp.mbn`**、`/readonly/vendor/firmware/wlanmdsp.mbn`；host 必须起 `/vendor/bin/tftp_server`。 |
| 4 | TWRP 镜像可用（设备树 prebuilt 是 stock 内核） | **不能用**。本轮实测 `artifacts/twrp-3.7.0_9-0-sagit.img`（33,452,032 B，md5 `808d7a9d1d992460ca1079ec91738c32`）解出的内核是 `Linux version 4.4.78-perf+ (mich@michbox) ... Wed Sep 19 2018`，**与 stock `4.4.78-perf-g075c3f9` 不同构建**（vermagic 不同、签名 key/CRC 全不匹配）。方案改为：**stock 内核（备份 boot/recovery 内核区，md5 `d9643201651166361e8b4acb8d82c9cf`）+ TWRP 3.7.0 ramdisk 重打包**。 |
| 5 | modem 启动由脚本兜底 | modem 启动链是独立未知项，**R6 专查**，本任务不重复调研；脚本只做**状态检测 + 明确提示/可调外部 hook**。 |

---

## 2. 芯片判定：WCN3990（不是 QCA6174A/Rome）

证据（本机静态 + 公开资料，详见 R1 文档 §1 与 `recon/r3-notes.md`）：

| # | 证据 | 内容 |
|---|---|---|
| 1 | stock 内核追加 DTB | `/soc/qcom,icnss@18800000`（`compatible="qcom,icnss"`，`qcom,wlan-msa-memory=<0x100000>`）；`/vendor/bt_wcn3990`（`qca,wcn3990`）；`/soc/qcom,msm_ath10k_wlan`（`qcom,wcn3990-wifi`，status=disabled）；`/soc/qcom,mss@4080000`（`qcom,pil-q6v55-mss`，`qcom,firmware-name="modem"`） |
| 2 | 内核内置符号 | `icnss_*` + `__ksymtab_icnss_*`、`cnss_utils_*`、`icnss_qmi_wlfw_clnt_*`、`wlfw_msa/ini/mode/cfg_*`；无 icnss.ko（编进内核） |
| 3 | 驱动 ko | `hif_snoc_*`、`WCN3990_V1/V2/V2.1`、`host_ce_cfg_wcn3990`；dmesg 运行期 `hif_snoc_setup_wakeup_sources` |
| 4 | WLAN 固件 | `/firmware/image/wlanmdsp.mbn`（3,384,508 B，ELF32 QUALCOMM DSP6）内：`QC_IMAGE_VERSION_STRING=WLAN.HL.1.0.c5-00351-QCAHLSWMTPLZ-4`、`IMAGE_VARIANT_STRING=QCAHLAWPDLQ` |
| 5 | 固件命名对应 | `WLAN.HL.*` + `QCAHLSWMTPLZ` = WCN3990 家族；QCA6174 是 `WLAN.RM.*` + `QCARMSWPZ`（见 [linux-firmware WCN3990](https://git.ti.com/cgit/processor-firmware/ti-linux-firmware/log/ath10k/WCN3990)、[WCN3990 实机版本串](https://www.mail-archive.com/ath10k@lists.infradead.org/msg18388.html)、[QCA6174 对照](https://lists.openwall.net/linux-kernel/2026/06/10/376)） |
| 6 | 属性 | `ro.wlan.chip=39xx` = WCN39xx 家族标签（旁证：[NIST CAVP: WCN39xx family, SDM8xx 835+](https://csrc.nist.gov/projects/cryptographic-algorithm-validation-program/details?product=8370)） |
| 7 | 拆解 | TechInsights 对 Xiaomi Mi 6 的拆解：WCN3990（R1 引） |

> ko 里同时有 `QCA6174_REV*`/`athwlan.bin`/`bdwlan30.bin`/`epping*.bin` 是 qcacld-3.0 **多 target 同二进制**的固有现象，不构成反证。

---

## 3. 谁加载什么（三件事，别混）

| # | 动作 | 发起方 | 数据提供方 | 需要的条件 | 证据 |
|---|---|---|---|---|---|
| A | **modem/MSS 启动**（含 QMI WLFW 服务） | 未知（bootloader 预加载 or 用户态 `pm-service` 链；**R6 专查**） | — | modem 在线，才有后续 | DT `qcom,pil-q6v55-mss`；stock 有 `pm-service/pm-proxy/rmt_storage/pd-mapper` 服务定义；mainline 亦要求 MSS remoteproc 先跑（[postmarketOS](https://wiki.postmarketos.org/wiki/Qualcomm_Snapdragon_835_(MSM8998)#WLAN)） |
| B | **WLAN 固件 `wlanmdsp.mbn`** | **modem 固件内部的 TFTP 客户端** | host 用户态 **`/vendor/bin/tftp_server`** 读 `/firmware/image/wlanmdsp.mbn` | modem 在线 + tftp_server 在跑；RRQ 路径为 `/readonly/firmware/image/wlanmdsp.mbn`（modem.b17 字面证据，R1） | 内核 Image **无** `wlanmdsp`；icnss 无 request_firmware；模块无该串；`tftp_server` 是 stock `class core` 服务 |
| C | **BDF（`bdwlan.bin` 等）+ MAC/cal** | **`cnss-daemon -n -l`**（QMI WLFW 客户端） | cnss-daemon 读 `/firmware/image/bdwlan.bin`、`bdwlan.<变体>`、`bdf_*.bin`；MAC 经 QMI DMS | modem/WLFW 服务就绪 | cnss-daemon 字符串：`/firmware/image/`、`/vendor/firmware/`、`Failed to Download the BDF File`、`Wait for CNSS_BDF_DOWNLOAD_DONE`、`wlfw_send_bdf_download_req`、`bdwlan.bin`、`bdwlan.%03x`、`bdwlan.b%02x`、`Sending DMS get mac address`；**无** wlanmdsp（lead 复核一致） |
| D | **驱动 + wlan0** | **`qca_cld3_wlan.ko`**（stock 模块） | 内核内置 icnss/SNOC/cfg80211 | B/C 完成 + stock 内核 + 手动 kickstart | `/proc/modules: wlan`；模块 `hif_snoc`、依赖 `icnss_*`/`cfg80211_*`；HAL 经 `/sys/module/wlan/parameters/fwpath`、`/dev/wlan` kickstart（`libwifi-hal.so` 字符串 + qcacld `fwpath_changed_handler`/`kickstart_driver`） |
| E | **联网** | `wpa_supplicant -Dnl80211 -iwlan0 -c /tmp/wpa.conf` → 静态 IP → `adbd` TCP | — | 见 §5 | TWRP 自带 toybox `ifconfig/route/nc`、adbd 字符串含 `service.adb.tcp.port`/`restarting in TCP mode port: %d` |

**mermaid 式流程**：
```
[modem/MSS 在线?(R6)]──是──>[tftp_server]──RRQ /readonly/firmware/image/wlanmdsp.mbn──>WLAN FW 起
        │                        [cnss-daemon -n -l]──QMI WLFW: BDF/MAC/cal──┘
        └─否─> 停在第 0 步（日志回传后交 R6 流程）
                                    ▼
            stock 内核 + insmod stock qca_cld3_wlan.ko → kickstart(con_mode/fwpath//dev/wlan)
                                    ▼
                           wlan0 → wpa_supplicant → 静态 IP → adbd tcp 5555
```

---

## 4. 文件清单与位置（recovery 里从原分区挂载，尽量不塞 ramdisk）

| 文件 | 大小/md5 | stock 位置 | recovery 用法 |
|---|---|---|---|
| `qca_cld3_wlan.ko` | 6,980,286 B / `d02b082fce637c652c97d151aefe721e` | `/system/lib/modules/`（与 `/vendor/lib/modules/` 同一文件） | 挂 `/system` 后 `insmod /system/lib/modules/qca_cld3_wlan.ko`；或放进 ramdisk `/sbin/netrec/` |
| `wlanmdsp.mbn` | 3,384,508 B / `8b662a0045e8f9616f75168a8285df9c` | `/firmware/image/`（modem 分区 vfat） | **只挂载**，给 tftp_server 供 modem 读取 |
| `bdwlan.bin` + 10 变体 | 各 19,152 B | `/firmware/image/` | 同上，cnss-daemon 读 |
| `bdf_c2.bin`/`bdf_c2.b09`/`bdf_d5.bin`/`bdf_d5s.bin` | 各 19,152 B | `/firmware/image/` | 同上 |
| `modem.mdt`/`modem.b00..b12`/`mba.mbn`/`adsp.*` | — | `/firmware/image/` | modem 启动链（R6）；`firmware_class.path` 可指 `/firmware/image` |
| `WCNSS_qcom_cfg.ini` | 13,877 B（`artifacts/wifi-etc/`） | `/vendor/etc/wifi/`；`/vendor/firmware/wlan/qca_cld/WCNSS_qcom_cfg.ini` 是 symlink | **可选兜底**：ramdisk 预置到 `/vendor/firmware/wlan/qca_cld/`（stock 缺省不需要） |
| `wlan_mac.bin` | 18 B：`wlan0=<device-mac>` | `/persist/wlan_mac.bin`（ext4 sda14）；`/vendor/firmware/wlan/qca_cld/wlan_mac.bin` symlink | 挂 `/persist` 只读后 symlink/拷贝；不可挂时用 ini 默认 MAC（`000AF58989FF`）或 env 指定 |
| `tftp_server` | 91,352 B | `/vendor/bin/` | 必须启动（挂 `/system` 后 `/system/vendor/bin/tftp_server`，或 ramdisk 预置） |
| `cnss-daemon` | 65,720 B（已拉 `artifacts/bin/`） | `/vendor/bin/` | 必须启动（`-n -l`） |
| `wpa_supplicant` | 2,482,304 B（已拉 `artifacts/bin/`） | `/vendor/bin/hw/` | `-Dnl80211 -iwlan0 -c /tmp/wpa.conf` |
| `iw` | 259,392 B（已拉） | `/system/bin/` | 可选（scan/link 诊断） |
| （可选）`rmt_storage`/`pm-service`/`pd-mapper` | 32,856/58,496/… | `/vendor/bin/` | modem 未在线时由 R6 流程使用；脚本只检测/提示 |

依赖库（若要放进 ramdisk，按需取；**挂 `/system` 则全部现成**）：
- `/vendor/lib64`：`libqmi_cci.so`(48496)、`libqmi_common_so.so`(6576)、`libqmiservices.so`(141104)、`libqmi_csi.so`、`libcld80211.so`(14976)、`libperipheral_client.so`(69376)、`libmdmdetect.so`(14992)、`libcert_parse.wpa_s.so`(155368)、`libkeystore-*wifi-hidl*.so`(27KB)、`vendor.qti.hardware.wifi.supplicant@1.0_vendor.so`(763000)
- `/system/lib64`：`libnl.so`(135904)、`libc++.so`(917704)、`libcutils.so`、`liblog.so`、`libcrypto.so`(1095944)、`libssl.so`(281776)、`libhidlbase.so`(56368)、`libhidltransport.so`(368976)、`libhwbinder.so`(159792)、`libutils.so`(126328)、`libc.so`/`libm.so`/`libdl.so`
- 这些二进制的 ELF interpreter 都是 **`/system/bin/linker64`** → 要么挂 `/system` 让原生解释器/`ld.config` 生效，要么把 `linker64`+依赖 `.so` 一起放到 ramdisk 并用**显式 linker 调用**（`$LIBDIR/linker64 <bin> ...`，同时清空 TWRP 的 `LD_CONFIG_FILE=/sbin/ld.config.txt`）——后者未实测，优先挂 `/system`。

---

## 5. recovery 内最小加载序列（脚本实现见 `tools/wifi-load-recovery.sh`）

环境：**stock 内核 + TWRP 3.7.0 ramdisk 重打包**（cmdline 由 R4 决定；建议保留 `androidboot.selinux=permissive`，并加 `firmware_class.path=/vendor/firmware_mnt/image`）。
日志：`/cache/netrec.log`（recovery 里 `/cache` ext4 rw；失败后重启回 Android 读取，见 §7）。每一步都附 verify 与失败关键串。

```sh
# 0) 基础环境
mkdir -p /cache /tmp
mount -t ext4 -o rw /dev/block/bootdevice/by-name/cache /cache 2>/dev/null   # /cache 未挂时
exec >>/cache/netrec.log 2>&1

# 1) modem 是否在线（★ 第一前置条件；启动链未知，交 R6）
for f in /sys/bus/msm_subsys/devices/modem*/state; do echo "$f: $(cat "$f" 2>/dev/null)"; done
dmesg | grep -iE 'pil|subsys|modem|mba' | head -50
# ONLINE 才继续；否则记录日志、尝试（可选）modem-up hook、结束并提示
# 失败关键串：icnss QMI timeout / "Failed to get wlfw service" / 无 wlfw 服务

# 2) 挂分区（二进制/固件全部从原分区读）
mount -t vfat -o ro /dev/block/bootdevice/by-name/modem  /vendor/firmware_mnt   # TWRP cmdline 路径
mkdir -p /firmware && mount -t vfat -o ro /dev/block/bootdevice/by-name/modem /firmware
ln -sfn /firmware /readonly-firmware 2>/dev/null    # 兼容 modem TFTP RRQ 的 "/readonly/..." 前缀（见注1）
mount -t ext4 -o ro /dev/block/bootdevice/by-name/system  /system              # 取模块/daemon/库
mount -t ext4 -o ro /dev/block/bootdevice/by-name/persist /persist             # 取 MAC
verify: ls /vendor/firmware_mnt/image/wlanmdsp.mbn /vendor/firmware_mnt/image/bdwlan.bin /system/lib/modules/qca_cld3_wlan.ko

# 3) 启动 WLAN 用户态两件套（顺序：tftp 先，cnss-daemon 后）
/cnss 运行前准备 LD_LIBRARY_PATH（挂 /system 时）：
export LD_LIBRARY_PATH=/system/lib64:/system/vendor/lib64
/system/vendor/bin/tftp_server &
/system/vendor/bin/cnss-daemon -n -l &
sleep 2
verify: ps | grep -E 'tftp_server|cnss-daemon'; dmesg | grep -iE 'cnss|wlfw|bdf|tftp' | tail -20

# 4) insmod（stock 模块 + stock 内核；MODULE_SIG_FORCE=y 也放行，因为同一 build 签名）
insmod /system/lib/modules/qca_cld3_wlan.ko
verify: grep -w wlan /proc/modules; dmesg | grep -iE 'wlan|icnss|hif_snoc'
# 失败串：Exec format error / version magic ... should be / disagrees about version of symbol /
#         Loading of unsigned module is rejected / PKCS#7 ... → 内核不是 stock

# 5) kickstart（stock 是 HAL 做的，recovery 手动补；三选一或全做）
echo 0                    > /sys/module/wlan/parameters/con_mode
[ -w /sys/module/wlan/parameters/fwpath ] && echo /vendor/firmware > /sys/module/wlan/parameters/fwpath
[ -c /dev/wlan ] && echo ON > /dev/wlan
verify: 等 ≤25s `ls /sys/class/net/`；dmesg | grep -iE 'wlan|icnss|wlfw|firmware' | tail -40

# 6) 关联 + IP（TWRP 无 dhcpcd/udhcpc → 静态 IP）
cat > /tmp/wpa.conf <<EOF
ctrl_interface=/tmp/wpa_sockets
update_config=1
network={ ssid="<SSID>" psk="<PSK>" }
EOF
mkdir -p /tmp/wpa_sockets
/system/vendor/bin/hw/wpa_supplicant -B -Dnl80211 -iwlan0 -c /tmp/wpa.conf -O /tmp/wpa_sockets -f /tmp/wpa.log
verify: 等 ≤45s grep CTRL-EVENT-CONNECTED /tmp/wpa.log；iw dev wlan0 link
ifconfig wlan0 <ip> netmask 255.255.255.0 up
route add default gw <gw> dev wlan0
verify: ifconfig wlan0; nc -z <gw> 53 （或 ping）

# 7) adbd TCP 5555
setprop service.adb.tcp.port 5555
stop adbd; start adbd            # TWRP init.rc 的 adbd service（disabled，可显式 start）
verify: netstat -ln | grep 5555；dmesg | grep -i adb
# host: adb connect <ip>:5555
```

> 注 1：modem 的 TFTP RRQ 路径是 `/readonly/firmware/image/wlanmdsp.mbn`。Android 上 tftp_server 用 RFS 映射，本地 strings 未见 `/readonly` 前缀（R1 复核）。若 tftp 日志显示 RRQ 失败/路径不存在，用 `mkdir -p /readonly && ln -sfn /firmware /readonly/firmware`（或 `ln -sfn /vendor/firmware_mnt /readonly/firmware`）兜底。**未证实**哪种映射成立，两条都准备。
> 注 2：kickstart 三个触发点（`con_mode`/`fwpath`/`/dev/wlan`）都是**未在 recovery 实测**的；按「先 con_mode，再 fwpath，最后 /dev/wlan，每步等 5–10s」的脚本实现。

---

## 6. 失败排查（症状 → 关键串 → 处理）

### 6.1 模块加载
| 现象 | 关键串 | 含义/处理 |
|---|---|---|
| `insmod: init_module failed (Exec format error)` | dmesg `version magic '4.4.78-perf+' should be '4.4.78-perf-g075c3f9 ...'` 或 `invalid module format` | 内核不是 stock（如官方 TWRP 的自编内核）→ 换 stock 内核重打包（本方案硬前提） |
| dmesg / insmod | `disagrees about version of symbol module_layout`、`Unknown symbol ...` | modversions CRC 不匹配 = 内核/config 不同 → 必须 stock 内核 |
| 拒绝加载 | `Loading of unsigned module is rejected`、`PKCS#7 signature not signed with a trusted key` | `MODULE_SIG_FORCE=y` 且签名 key 不匹配 → 必须 stock 内核 + 原模块（勿改模块字节） |
| 正常 | `module verification failed: signature and/or required key missing - tainting kernel` | 仅 taint，不代表失败 |

### 6.2 固件/daemon
| 现象 | 关键串 | 处理 |
|---|---|---|
| modem 不在线 | `/sys/bus/msm_subsys/devices/modem*/state` 无/非 ONLINE；`dmesg` 无 PIL/modem 日志 | 停在此步，交 R6 的 modem-up 流程；日志回传 |
| tftp 没服务到 | tftp_server stdout 有 RRQ 失败；modem 侧 `dmesg`/`icnss` 报 FW 下载失败 | 确认 `/firmware/image/wlanmdsp.mbn` 可见；补 `/readonly/firmware` 映射（注 1） |
| BDF 失败 | cnss-daemon：`Failed to Download the BDF File`、`Wait for CNSS_BDF_DOWNLOAD_DONE` | 确认 `/firmware/image/bdwlan.bin` 可见、WLFW 服务就绪（modem online） |
| 库缺失 | `CANNOT LINK EXECUTABLE ... library "libqmi_cci.so" not found` | 挂 `/system` 后用 `LD_LIBRARY_PATH=/system/lib64:/system/vendor/lib64`；或按 §4 补库到 ramdisk |
| icnss 侧 | `icnss: ... QMI ... timeout`、`Failed to get wlfw service` | modem/WLFW 未就绪 |

### 6.3 wlan0 不出现
| 检查 | 命令 | 处理 |
|---|---|---|
| 模块在 | `grep -w wlan /proc/modules` | 不在→insmod 失败（§6.1） |
| 参数/触发 | `cat /sys/module/wlan/parameters/{con_mode,fwpath}`；`[ -c /dev/wlan ]` | 重试 kickstart（§5 step5） |
| 内核/firmware 日志 | `dmesg \| grep -iE 'icnss|hif_snoc|wlfw|wlan|firmware' \| tail -80` | 看卡在 icnss 还是 FW ready |
| 固件可见性 | `ls -l /firmware/image/wlanmdsp.mbn /firmware/image/bdwlan.bin` | 挂载问题 |

### 6.4 联网/adb
| 现象 | 处理 |
|---|---|
| wpa 连不上 | `wpa_supplicant -dd` 日志 `/tmp/wpa.log`；确认 wlan0 存在、SSID/PSK 正确、`iw dev wlan0 link` |
| 无 IP | TWRP **无 dhcpcd/udhcpc** → 必须静态 `ifconfig`+`route`；确认网关正确、`nc -z <gw> 53` |
| adbd 不监听 | `setprop service.adb.tcp.port 5555; stop adbd; start adbd`；TWRP adbd 字符串含 `restarting in TCP mode port: %d`；`netstat -ln \| grep 5555` |
| host connect 失败 | `adb disconnect` 重试；确认手机 `ifconfig wlan0` 与 host 同网段、无防火墙 |

---

## 7. 风险 / 未证实项

1. **stock 内核重打包**：R1 已确认官方 TWRP 内核是自编 `4.4.78-perf+`；必须「stock 内核 + TWRP ramdisk」重打包（R4 流水线），并保留 `selinux=permissive`。**此为方案硬前提。**
2. **modem 启动链（★最大未知）**：R6 专查；本脚本只做检测与提示，不实现。
3. **tftp_server 的 `/readonly` 路径映射**：modem RRQ 路径已知，host 侧映射未证实；脚本准备 `/readonly/firmware` symlink 两条路线。
4. **kickstart 触发点**：`con_mode`/`fwpath`/`/dev/wlan` 在 recovery 下的实际效果未实测；按顺序尝试。
5. **cnss-daemon 运行环境**：需要 WLFW 服务（modem）+ `/data/misc/wifi` 可写（recovery 里 `/data` 未挂时是 ramdisk 可写目录，脚本会 `mkdir -p`）+ 依赖库；挂 `/system` 最稳，纯 ramdisk 方案（linker64+so 全带）未证实。
6. **wpa_supplicant**：stock 二进制是 HIDL/binder 重度链接构建，recovery 里以 `-Dnl80211 -i wlan0 -c conf` 独立跑**未实测**（可能因 `/data`、socket、binder 服务缺失失败）；备选换通用 supplicant。TWRP 镜像内无 wpa_supplicant（仅 toybox/toolbox）。
7. **日志回传**：recovery 无 USB 时唯一可观测通道是 `/cache/netrec.log`（重启回 Android 读）；pstore（`ramoops_memreserve=4M`）可补内核 dmesg。**每次上机实验前先确保脚本把日志落到 /cache 并 sync。**
8. **体积**：仅加脚本/配置（<200KB）+ 视方案决定是否塞 wpa_supplicant/库；64MB recovery 分区：stock 内核 16.7MB + TWRP ramdisk ~57MB?（未压缩 cpio 57MB，压缩后 18.9MB）→ 需 R4 核算；固件/模块从分区读不占镜像。

---

## 8. 本机 TWRP 3.7.0 ramdisk 实测要点（供 R4/R2）

`artifacts/twrp-3.7.0_9-0-sagit.img` 解包（`artifacts/unpack_twrp/`）：
- 内核：`kernel.bin` 14,558,571 B（gz）→ `Image` 39,501,648 B；版本 **`4.4.78-perf+ (mich@michbox) #1 SMP PREEMPT Wed Sep 19 17:20:20 CEST 2018`**（≠ stock）
- ramdisk：`ramdisk.cpio` 57,466,112 B（未压缩），`rd/` 已解
- 工具（`/sbin`）：**toybox**（`ifconfig/insmod/lsmod/route/nc/dmesg/mount/umount/mkdir/ln/chmod/getprop/...` 符号链接）+ **toolbox**（`135088 B`，含 getprop/setprop/start/stop/insmod 等 init 命令类）+ `adbd`(1,760,744)、`linker64`、`sh`、`bash`、`mount` 等
- **无** `busybox`，**无** `wpa_supplicant`，**无** `dhcpcd/udhcpc`
- `adbd` 字符串：`service.adb.tcp.port`、`persist.adb.tcp.port`、`restarting in TCP mode port: %d`、`tcpip:` → **TCP 方案可行**
- `init.rc`：`adbd` service 为 `disabled`（可 `start adbd`）；`mkdir /cache`、`mount tmpfs /tmp`；`LD_LIBRARY_PATH=/sbin`；`init.recovery.ldconfig.rc` 设 `LD_CONFIG_FILE=/sbin/ld.config.txt`
- `etc/recovery.fstab`：**有 `/firmware vfat /dev/block/bootdevice/by-name/modem`**（TWRP 可挂）、`/system ext4`、`/persist ext4`、`/cache ext4`；`/vendor` 被映射到 **cust** 分区（不是 system/vendor！）→ 不要依赖 TWRP 的 `/vendor` 路径，stock vendor 文件走 `/system/vendor/...`
- ramdisk 内 `/vendor/lib64` + `/vendor/manifest.xml` 属 TWRP 自身 HIDL 库，不是 stock vendor；`/system` 在 ramdisk 里是空目录（挂载点）

---

## 9. 参考链接

- [R1 调研：docs/wifi-stack.md（本仓库）](wifi-stack.md) — 芯片/签名/module forces/固件/最小栈的权威结论
- [LineageOS msm8998 `icnss.c`（内核 icnss + QMI WLFW 实现，无 request_firmware）](https://github.com/LineageOS/android_kernel_xiaomi_msm8998/blob/lineage-16.0/drivers/soc/qcom/icnss.c)
- [qcacld-3.0 `wlan_hdd_main.c`（`hdd_get_fwpath`/`kickstart_driver`）](https://android.googlesource.com/kernel/msm-modules/qcacld/+/666bf8591bef38e2930236766b5e0042bb2f82a5/core/hdd/src/wlan_hdd_main.c)
- [AOSP 8.1 `init/firmware_handler.cpp`（固件搜索目录 /etc/firmware,/vendor/firmware,/firmware/image）](https://coral.googlesource.com/android-core/+/62696908ff840aeb3663b7510c0ae8ff208604f5/init/firmware_handler.cpp)
- [postmarketOS MSM8998 WLAN（MSS 先起、wlanmdsp.mbn 与 modem 同目录）](https://wiki.postmarketos.org/wiki/Qualcomm_Snapdragon_835_(MSM8998)#WLAN)
- [linux-firmware WCN3990 固件（wlanmdsp.mbn, WLAN.HL.2.0-01387-QCAHLSWMTPLZ-1）](https://git.ti.com/cgit/processor-firmware/ti-linux-firmware/log/ath10k/WCN3990)
- [WCN3990 实机固件版本串（小米9SE/modem 分区）](https://www.mail-archive.com/ath10k@lists.infradead.org/msg18388.html)
- [QCA6174 固件版本串对照（WLAN.RM.*）](https://lists.openwall.net/linux-kernel/2026/06/10/376)
- [dt-bindings：wlanmdsp 经 TQFTPserv 送到 modem DSP](https://android.git.googlesource.com/kernel/common/+/158fff51b4c326d053e42c146e7798ae5748087f)
- [tqftpserv/wlanmdsp 与 modem 同目录（linux-wireless 讨论）](https://lore-kernel.gnuweeb.org/linux-wireless/49bcc88d-2562-40c9-81f6-64a48deb2066@freebox.fr/t.atom)
- [专利 CN108770042B：启动 WLAN 最小子系统（tftp_server + cnss-daemon + insmod qca_cld3_wlan.ko + wpa_supplicant）](https://patents.google.com/patent/CN108770042B/zh)
- [postmarketOS pmaports #494：wcn399x/ICNSS 起 cnss-daemon 后 Wi-Fi 可用](https://gitlab.com/postmarketOS/pmaports/-/work_items/494)
- [NIST CAVP：WCN39xx 家族](https://csrc.nist.gov/projects/cryptographic-algorithm-validation-program/details?product=8370)
- [TWRP toolbox applet 表（旧版参考）](https://github.com/mdmower/twrp/blob/b53fcaa35f2f4785cda16382973434657f3e34fc/toolbox/Android.mk)
- 本机材料：`docs/wifi-stack.md`（R1）、`recon/r3-notes.md`（R3 原始证据）、`artifacts/twrp-3.7.0_9-0-sagit.img`、`artifacts/unpack_twrp/`、`artifacts/bin/`、`artifacts/firmware/`、`artifacts/wifi-etc/`
