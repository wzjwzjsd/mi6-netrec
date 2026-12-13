# 方案决策记录（2026-12-12 晚）

## 目标

在 USB 数据完全不可用（fastboot 也不通）的小米6 sagit 上，获得一个能通过 Wi-Fi + adb 传文件的 recovery，用于后续刷入新 ROM。

## 已确认的硬约束（实测/调研）

1. **芯片**：WCN3990（不是 QCA6174）；`ro.wlan.chip=39xx`；DT 有 `qcom,icnss@18800000`（active）与 `qcom,msm_ath10k_wlan`（disabled, compatible `qcom,wcn3990-wifi`）。
2. **驱动**：stock `qca_cld3_wlan.ko`（qcacld-3.0，vermagic `4.4.78-perf-g075c3f9`，已 PKCS#7 签名）。
3. **模块签名强制**：Xiaomi 公开 `sagit_user_defconfig` 含 `CONFIG_MODULE_SIG_FORCE=y`；自编模块（非 Xiaomi 签名）会被 stock 内核拒绝。→ **只有 stock 内核能加载 stock 模块**。
4. **TWRP 官方镜像内核**是自编 `4.4.78-perf+`（mich@michbox，2018-09-19），vermagic 与 stock 不同，**不能用 stock 模块**。
5. **固件**：在 modem 分区 `sde41`（192MB vfat，stock 挂 `/firmware`），`/firmware/image/wlanmdsp.mbn`(3384508B) + `bdwlan.bin`(19152B) 等。
6. **固件加载链**（R1）：内核 icnss 不读固件文件；**BDF 由 cnss-daemon 经 QMI WLFW 下发**；**wlanmdsp.mbn 由 modem 固件内 TFTP 客户端向 host `/vendor/bin/tftp_server` 请求**（modem.b17 中有 `/readonly/firmware/image/wlanmdsp.mbn` 字面证据）→ recovery 内 Wi-Fi 需要 **modem 子系统先运行**。
7. 备份完整：73 分区 6.74GiB + GPT + md5；设备当前 recovery/boot 与备份一致（recovery md5 `<stock-recovery-md5>`，boot `b8129c8349e82de720b948dc241b88bb`）。
8. TWRP 官方镜像已下载并校验：`artifacts/twrp-3.7.0_9-0-sagit.img`，sha256 `d9e0432688f2bc2d81783c51bb3567d0ed29834d62533878444a3c8e24ef60cc`（= 官方值），33452032 B。

## 决策：hybrid 网络 recovery

**netrec.img = stock 内核（备份 recovery.img 内核区，原样 gzip，md5 `d9643201651166361e8b4acb8d82c9cf`）+ TWRP 3.7.0 ramdisk（注入后重打包）**

理由：
- stock 内核保证 stock `qca_cld3_wlan.ko` 的 vermagic/modversions/签名全部通过（这是唯一低风险路径）。
- TWRP 3.7.0 ramdisk 提供完整用户态（bash/toybox/adbd、TWRP UI、/sbin 工具），比 stock MIUI recovery ramdisk 强得多。
- 两者均为 Android bootimg v0（page=4096, kernel_addr=0x8000, ramdisk_addr=0x1000000, tags=0x100），可直接拼装（R4 已验证 round-trip）。
- 64MB recovery 分区：stock kernel 16.68MB + 注入后 ramdisk（TWRP 原 18.86MB gz + 约 10MB 注入）≈ 45MB，放得下。

## 注入内容（netrec payload）

| 文件 | 大小 | 用途 |
|---|---|---|
| `qca_cld3_wlan.ko` | 6.98MB | WLAN 驱动（stock 签名模块） |
| `wpa_supplicant` | 2.48MB | 连接 WPA2 AP（stock 二进制） |
| `iw` | 0.26MB | 调试（可选） |
| `cnss-daemon` + 依赖 so | ~0.3MB | BDF 下发（QMI WLFW） |
| `tftp_server` | 待确认 | 给 modem 提供 wlanmdsp.mbn |
| `WCNSS_qcom_cfg.ini` | 13.9KB | 驱动配置 |
| `init` 脚本 + `wifi-load-recovery.sh` | 小 | 挂载固件分区/persist、insmod、起 daemon、wpa_supplicant、静态 IP、adbd TCP 5555 |
| `/cache/netrec.log` | 运行时 | 日志（recovery 里 /cache 可写，ext4 未加密） |

启动流程（ramdisk 内 init 注入）：mount modem(vfat)→/firmware、persist(ext4)→/persist → 起 modem 链（待 R6 确认，可能需 pm-service/pd-mapper/rmt_storage/tftp_server）→ insmod wlan → cnss-daemon → wpa_supplicant → 静态 IP → `setprop service.adb.tcp.port 5555; stop adbd; start adbd` → host `adb connect <ip>:5555`。

## 风险与回退

- **最大风险**：recovery 内 modem 起不来 → Wi-Fi 无固件可用（需 R6 确认可启动性；退路见下）。
- TWRP ramdisk + stock 内核起不来（黑屏/循环）→ 长按电源 10 秒回系统，再从 Android root 用备份 `recovery.img` dd 回滚（boot 分区不动，系统始终可启动）。
- 备份与设备当前状态 md5 已核验一致，回滚有保证。
- 退路 Plan C：不依赖 recovery 网络，用 Android 内临时 root 直接 `dd` 流式刷写分区（`adb shell` stdin 管道 → root dd），风险高但可行；需要先有匹配 ROM 的 boot/system/vendor 镜像。

## 待决

1. **Wi-Fi 凭据**：recovery 的 wpa_supplicant 需要 SSID/PSK（Android 侧 `/data/misc/wifi` 是 FBE 加密，root 读不到；需用户提供，或建专用 AP）。
2. modem 链可行性（R6）。
3. netrec.img 首次真机测试（lead 执行；用户需在手机旁观察/必要时强制重启）。

## 补充（2026-12-12 22:16）：Wi-Fi 是开放网络，无需密码

路由器（192.168.2.1，ImmortalWrt）的 AP 均为开放式（`encryption='none'`）：
- `MyRouter-2.4G`（MT7981 2.4G，HE40）
- `MyRouter-5G`（MT7981 5G，HE160）——手机当前即连这个（192.168.2.100）
→ recovery 的 wpa_supplicant 只需 open network 配置，无 PSK/隐私问题：
```
network={
    ssid="MyRouter-2.4G"
    key_mgmt=NONE
    priority=2
}
network={
    ssid="MyRouter-5G"
    key_mgmt=NONE
    priority=1
}
```
静态 IP 用 `192.168.2.240/24`（已 ping 确认空闲），网关/DNS `192.168.2.1`。

## 更新（2026-12-12 22:35）：R2 集成结论 + 最终注入方案

- R2 完成 `docs/recovery-integration.md`（839 行）：确认 TWRP 官方镜像校验、hybrid 构建（stock kernel + TWRP ramdisk = 35,573,760 B）、TWRP 自带 fstab 已有 `/firmware -> modem` 映射、adbd 为 AOSP9 静态二进制支持 `service.adb.tcp.port`（可 `on init` 里设 5555）；体积预算：薄版 ≈35.6MB、厚版 ≈40.4MB，64MB 分区余量充足。
- R6 用 pstore 早期日志确认：**modem PIL 在内核 boot 阶段（~2s probe、~7.7s ueventd 读 /firmware/image 的 modem.mdt/mba.mbn）自动触发**，`firmware_mounts_complete` 在 ~6.97s；因此 modem 分区必须在 init 的 **`on fs`** 阶段挂到 `/firmware`，不能只靠 late-init 脚本。
- 最终 netrec 注入（薄版，payload 仅 ~20KB + 脚本）：
  - ramdisk `/init.recovery.qcom.rc` 追加 `artifacts/netrec-init.rc`：`on fs` 挂载 system/modem/persist/cache；定义并启动 `rmt_storage`、`tftp_server`、`cnss-daemon`、netrec 启动服务；`/vendor/firmware/wlan/qca_cld/wlan_mac.bin -> /persist/wlan_mac.bin`。
  - `/vendor/firmware/wlan/qca_cld/WCNSS_qcom_cfg.ini`（13.9KB）+ `/sbin/netrec/start.sh`。
  - 运行时从挂载后的 stock MIUI system 分区取 `qca_cld3_wlan.ko`、`iw`、daemons 与库（无需把 7MB 模块塞进 ramdisk）。
  - 内核 = stock（`d9643201651166361e8b4acb8d82c9cf`），保证 stock 模块签名/vermagic 通过。
- 联网配置：开放 SSID `MyRouter-2.4G`（优先）/`MyRouter-5G`，静态 IP 192.168.2.240/24，gw 192.168.2.1；adbd TCP 5555。
- 构建：`tools/bootimg.py repack --base twrp.img --kernel-from recovery.img -o hybrid.img` → `tools/inject-netrec.py --base hybrid.img --inject artifacts/netrec-payload --append artifacts/netrec-init.rc:/init.recovery.qcom.rc -o artifacts/netrec.img`。
