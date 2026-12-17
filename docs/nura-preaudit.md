# Nura recovery 镜像刷前独立审计（2026-12-13 02:xx，R13 交付后）

> 对象：`artifacts/nura/netrec-nura.img`（19,271,680 B / 18.38 MiB，含触屏 GUI，md5 `<nura-image-md5>`）
> 结论：**结构合法、可以刷入**（用户要求先不刷，等确认）。发现 1 个工具链问题已修（verify profile），其余为首次真机待验证风险。

## 1. 已独立复核（用本项目工具/源码，不只看 R13 报告）

| # | 检查项 | 结果 |
|---|---|---|
| 1 | bootimg v0 头（ANDROID!、page=4096、kernel/ramdisk 尺寸、load addr 0x8000/0x1000000、tags 0x100） | ✅ 与 stock recovery 布局一致 |
| 2 | 内核段布局 = Image.gz + append-dtb | ✅ 解压 gzip 得 14.27MB，尾部 74,714B 是 FDT（0xd00dfeed，totalsize 一致）；**与 stock recovery 同款布局**（stock：Image.gz + 413KB FDT） |
| 3 | 内核版本串 | ✅ `6.0.0`（pmOS v26.06，非 TWRP 4.4.78） |
| 4 | initramfs cpio 往返 | ✅ ramdisk.cpio 与 verify-ramdisk.cpio md5 相同；gzip 可解（24.3MB） |
| 5 | UFS/ext4/vfat/fat 驱动 | ✅ 均为 builtin（`modules.builtin` 有 ufs_qcom/ext4/vfat/fat），不依赖模块加载顺序 |
| 6 | 关键模块 | ✅ qcom_q6v5_mss / mdt_loader / ath10k_snoc / qrtr-smd / qcom_smd / rmtfs_mem 都在 initramfs（269 个 .ko.xz，MODULE_COMPRESS_XZ=y 符合） |
| 7 | kmod 解压 xz | ✅ /usr/lib/liblzma.so.5 存在，kmod 动态链接 musl |
| 8 | modem split 固件 | ✅ 内核源码 `q6v5_mpss_load` 的 split 分支 + stock `modem.mdt` 8,412 = ehdr 1,012 + hash 7,400 条件成立；DTB 里固件名 `qcom/msm8998/xiaomi/{mba,modem}.mbn` 与 /init 软链路径一致 |
| 9 | QRTR 传输 | ✅ msm8998 用 GLINK：modem 侧主动 open `IPCRTR` 通道时 `qcom_glink_rx_open()` 会创建 rpmsg device（remote-initiated channel），qrtr-smd 匹配；GLINK/SMEM 驱动为 builtin（CONFIG_RPMSG_QCOM_GLINK_SMEM=y） |
| 10 | rmtfs 分区发现 | ✅ rmtfs `-P` 直接读 `/dev/disk/by-partlabel`（storage.c 源码确认，不依赖 udev）；/init 按尺寸建 fsg/fsc/modemst1/modemst2 软链 |
| 11 | sshd 免密 | ✅ authorized_keys = 主机 `~/.ssh/id_ed25519.pub`（ed25519）；root passwd 存在、shell /bin/sh 有效 |
| 12 | wpa 配置 | ✅ 开放 SSID MyRouter-2.4G/5G，静态 192.168.2.240/24 |
| 13 | 安全网 | ✅ 240s（`NETREC_TIMEOUT=240`）无 wlan0+IP+sshd → 清 misc(sda9) 前 4KB → reboot -f；成功联网后也清 BCB |
| 14 | 日志回收 | ✅ /cache(sda16) ext4 落 nura-netrec.log + nura-dmesg.log（失败自动回 Android 后可 root 读取） |
| 16 | 触屏 GUI（R14 合入） | ✅ `/usr/bin/netrec-gui` 静态 aarch64 + `netrec-gui.sh`（fbcon 解绑、fb0/触摸等待）+ `netrec-ctl.sh` 桥均在 image 内；static gates 校验通过 |
| 15 | 显示 console | ✅ CONFIG_FRAMEBUFFER_CONSOLE=y、DRM_FBDEV_EMULATION=y；但 **DRM_MSM=m**，console=tty1 要等 /init 加载 msm 模块后才有画面 |

## 2. 已发现并修复的问题

- **`tools/verify-recovery.sh` 会误拦 Nura 镜像**（硬编码 stock 4.4.78 内核 16,682,232B / 版本串）→ 已加 `VERIFY_PROFILE=nura`：
  - 跳过 stock 内核精确尺寸/版本；改为校验 mainline 6.x 版本串 + **append-dtb FDT magic**；
  - `tools/flash-recovery.sh` 按镜像路径自动选 profile（含 `nura` 即用 nura profile），备份/回读/自动回滚逻辑不变；
  - 复跑：`VERIFY_PROFILE=nura tools/verify-recovery.sh --skip-device --image artifacts/nura/netrec-nura.img` → **PASS=14 WARN=0 FAIL=0**。

## 3. 首次真机待验证风险（按优先级）

1. **modem TZ 认证 + split 固件加载**：主线 q6v5_mss 用原厂 split 固件（modem.mdt+b02..b28）过 TZ；理论证据充分但从未真机跑过。
2. **ath10k `firmware-5.bin` 仅 60B**（QCA-ATH10K IE stub，来自 Nura 固件包）：WCN3990 的实际固件由 modem 经 tqftpserv 提供，这个文件是驱动 API/board 参数；若 ath10k probe 报 -EINVAL/固件错误，第一嫌疑就是它（备选：换 linux-firmware 的 WCN3990 版本或从原厂 modem 分区取）。
3. **tqftpserv / pd-mapper 的固件根路径解析**：二者从 `/sys/module/firmware_class/parameters/path` 或 `/lib/firmware/` + remoteproc 固件目录名推导；我们 staged 在 `qcom/msm8998/xiaomi/`（= modem 固件所在目录），预期匹配；首启用 dmesg/日志确认。
4. **rmtfs 以 `-r`（只读）运行**：若 modem 需要写 EFS 才能启动，可能失败；失败时可在 ssh/串口下改 `rmtfs -s -P`（去 -r）重试。
5. **早期崩溃无自动恢复**：若内核在 /init 前 panic（无 fbcon/pstore 通道），手机将黑屏停留，需人工长按电源 10–15s 回 Android。这是唯一需要人在场的环节。
6. fbcon 显示要等 msm 模块加载（/init 后台加载），开机前几秒屏幕无输出属正常。

## 4. 刷前 checklist（与 docs/nura-recovery.md §5 一致）

1. 手机在 Android、Wi-Fi 正常、adb `192.168.2.100:5555` 在线；
2. `bash tools/flash-recovery.sh --image artifacts/nura/netrec-nura.img`（dry-run，确认 14 项 PASS）；
3. 用户确认后 `--execute --yes`：只写 sda15，写后 md5 回读；
4. root 写 misc=boot-recovery + sysrq 重启 → 等 240s：
   - 成功：`ssh -i ~/.ssh/id_ed25519 root@192.168.2.240`；
   - 失败：看门狗清 misc 自动回 Android → root 读 `/cache/nura-netrec.log`、`/cache/nura-dmesg.log`；
   - 黑屏不回来：长按电源 10–15s。
5. 回滚：`dd` 回 `/cache/recovery-orig.img`（stock recovery md5 `<stock-recovery-md5>`），boot 分区全程不动。
