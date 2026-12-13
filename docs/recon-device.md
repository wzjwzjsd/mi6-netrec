# 设备侦察记录（2026-12-12 更新）

采集通道：`adb -s 192.168.2.100:5555 shell`（shell 用户；root 操作走 CVE-2019-2215 临时 root）。

## 基本信息

| 项 | 值 |
|---|---|
| 设备 | Xiaomi Mi 6 (sagit), msm8998 / SD835 |
| 系统 | MIUI 10.3.1.0.OCACNXM / OPR1.170623.027 / Android 8.0 |
| 内核 | `4.4.78-perf-g075c3f9 #1 SMP PREEMPT Thu Mar 28 00:30:15 CST 2019 aarch64`，gcc 4.9.x |
| BL | 已解锁（orange, flash.locked=0） |
| USB | 枚举坏；fastboot 也不通（实测）；无 SD 槽 |
| root | CVE-2019-2215 临时 root，`/data/local/tmp/exploit1 0 "cmd"`（per-process，SELinux permissive 期间） |
| 无线 adb | 已持久化（`persist.adb.tcp.port=5555`），host 用 `adb -s 192.168.2.100:5555` |

## 分区表（by-name，74 项，全表见 `artifacts/fw2b.txt` 第 200-273 行）

```
recovery  /dev/block/sda15   67108864 B (64MB)
boot      /dev/block/sde40   67108864 B
modem     /dev/block/sde41  201326592 B (192MB, vfat -> /firmware)
system    /dev/block/sde43
userdata  /dev/block/sda17
cache     /dev/block/sda16
bluetooth /dev/block/sde32   (vfat -> /bt_firmware)
persist   /dev/block/sda14
```
注意：**没有独立 firmware 分区**，Wi-Fi/BT 固件都在 modem 分区的 vfat 里。

## Wi-Fi 栈

```
ro.wlan.chip   = 39xx
ro.wlan.vendor = qcom
ro.wlan.mimo   = 1
wifi.interface = wlan0
wlan.driver.status = ok
```

模块：
```
/system/lib/modules/qca_cld3_wlan.ko         6980286 B (root:root)
/system/vendor/lib/modules/qca_cld3_wlan.ko  同上
文件系统里已加载：/proc/modules -> "wlan 7077888 0 - Live ... (O)"
/sys/module/wlan/parameters/{con_mode,country_code,fwpath,prealloc_disabled,...}
```
modinfo（host 解析）：
```
description: WLAN HOST DEVICE DRIVER
author:      Qualcomm Atheros, Inc.
license:     Dual BSD/GPL
vermagic:    4.4.78-perf-g075c3f9 SMP preempt mod_unload modversions aarch64
sig_id:      PKCS#7, sig_hashalgo sha512（模块已签名）
```
驱动字符串显示源码路径 `vendor/qcom/opensource/wlan/qcacld-3.0/...`（qcacld-3.0，开源）；dmesg 有 `hif_snoc_...`（SNOC 总线）、`/sys/module/icnss` 存在 → 走 icnss/SNOC 集成连接子系统路径，不是 PCIe。

### 固件（modem 分区 vfat，stock 挂载点 /firmware）

```
/firmware/image/wlanmdsp.mbn   3384508 B  (ELF32 QUALCOMM DSP6)
   QC_IMAGE_VERSION_STRING=WLAN.HL.1.0.c5-00351-QCAHLSWMTPLZ-4
   IMAGE_VARIANT_STRING=QCAHLAWPDLQ
/firmware/image/bdwlan.bin       19152 B  (BDF 板级数据)
/firmware/image/bdwlan.{102,104,105,106,108,b04,b07,b09,b0a,b0b}  各 19152 B
```
已拉到 `artifacts/firmware/`（`listing.txt` 为全量清单）。

### 配置与用户态

```
/system/vendor/etc/wifi/WCNSS_qcom_cfg.ini       13877 B  (已拉到 artifacts/wifi-etc/)
/system/vendor/etc/wifi/wpa_supplicant.conf         81 B
/system/vendor/etc/wifi/wpa_supplicant_overlay.conf 62 B
/system/vendor/bin/hw/wpa_supplicant            2482304 B  (root:shell)
/system/bin/iw                                   259392 B
无 /system/bin/wpa_supplicant；无 dhcpcd/udhcpc
```

## stock 内核/镜像分析

- boot.img / recovery.img：Android bootimg v0，page=4096，`kernel_size=16682232`（gzip 压缩的 Image.gz，解压后 31600432 B），ramdisk `recovery=7226374` / `boot=2468448`（gzip cpio）；cmdline 在偏移 64，含 `androidboot.selinux=permissive`（recovery）。
- 内核版本串：`Linux version 4.4.78-perf-g075c3f9 (builder@c3-miui-ota-bd112.bj) (gcc 4.9.x ...) #1 SMP PREEMPT Thu Mar 28 00:30:15 CST 2019`。
- **模块签名**：内核里有 `module verification failed: signature and/or required key missing - tainting kernel`，但**没有** `Loading of unsigned module is rejected` → 判断 `CONFIG_MODULE_SIG_FORCE` 未开启（模块本身也已签名，双重保险）。待 R1 从源码确认。
- stock recovery ramdisk 已解包（`artifacts/unpack/recovery_rd/`）：`init`, `init.rc`, `init.recovery.qcom.rc`, `init.recovery.hardware.rc`, `etc/recovery.fstab`, `sbin/{adbd,recovery,charger,e2fsdroid_static,mke2fs_static,setlockstate}`, `res/`（MIUI recovery 资源）等；stock recovery 是 MIUI recovery（sbin/recovery 2.1MB），非 TWRP。
- TWRP 设备树（`recresearch/android_device_xiaomi_sagit-android-9.0/`）使用 stock 预编译内核 `prebuilt/Image.gz-dtb`（2.2MB gzip），TWRP 自己的 cmdline 含 `firmware_class.path=/vendor/firmware_mnt/image`（stock 内核 cmdline 里没有该参数）。

## 临时 root 使用注意（实测）

- 普通模式（无第三参数）：`adb shell "/data/local/tmp/exploit1 0 'cmd'"` → 输出完整、命令执行成功；执行后 SELinux 变 permissive（`/sys/fs/selinux/enforce=0`）。
- **恢复 enforcing 最可靠的方法**：在普通 root 命令里执行 `echo 1 > /sys/fs/selinux/enforce`（kernel domain root 有权限），实测立即生效。
- `enforce1` 模式（`./exploit1 0 'cmd' enforce1`）偶尔有效但不稳定（命令可能不执行/进程异常退出），不要依赖。
- root 下可读 `/firmware`、`/system` 等；`/cache` 默认 `system:cache 0770` shell 不可读，脚本里 root `chmod 755 /cache` 后 shell 可访问。
- 注意每次普通模式执行后 SELinux 变 permissive，操作完成后记得 `echo 1 > /sys/fs/selinux/enforce` 恢复。

## 校验值（刷写/回滚用，2026-12-12 实测设备与备份一致）

```
recovery 分区(sda15) md5 = <stock-recovery-md5>
  = $HOME/mi6-backup/partitions/recovery.img
boot     分区(sde40) md5 = b8129c8349e82de720b948dc241b88bb
  = $HOME/mi6-backup/partitions/boot.img
```
（用 root 直接 `md5sum /dev/block/bootdevice/by-name/recovery` 回读得到，无需 dd。）

## stock recovery init 观察（已解包 ramdisk）

- `init.rc`：`import /init.recovery.${ro.hardware}.rc`（→ init.recovery.qcom.rc）→ `import /init.recovery.hardware.rc`、`/miui.factoryreset.rc`；USB 走 configfs gadget（ffs.adb + mtp.gs0），`on boot: ifup lo`。
- 无任何 Wi-Fi/网络初始化。
- `sbin/adbd` 字符串含 `service.adb.tcp.port` / `persist.adb.tcp.port`（AOSP adbd 支持 TCP 监听）；版本串 `Android Debug Bridge Daemon version %d.%d.%d`。
- `etc/recovery.fstab`：mount system/cache/cust/userdata/boot/recovery/misc，**没有 modem/firmware**；userdata 带 `encryptable=footer`（FBE）。
- 手机侧：`/cache` 232M（free 221M），`/data` 60G free；recovery 里 `/tmp` 是 tmpfs（`mount tmpfs tmpfs /tmp`，init.rc）。

## 待补

- [ ] 芯片型号最终判定（WLAN.HL.1.0.c5-00351 / QCAHLSWMTPLZ 对应家族）— R3
- [ ] TWRP sagit 镜像来源与校验 — R2
- [ ] TWRP 内核是否与 stock 完全一致（vermagic/签名策略）— 拿到镜像后比对
- [ ] adbd 在 recovery 中是否支持 TCP 5555 — R2/R3
