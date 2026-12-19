# Nura v26.06 精简网络 recovery 镜像（R13 交付）— sagit / MSM8998

> 任务 task-14 · 作者 r13-nura-image · 2026-12-13 · 证据簿：`recon/r13-notes.md`
> 方法：**纯主机侧**（下载/解包 apk、读内核源码、装配 initramfs、拼 bootimg、静态校验）；**未操作手机**。
> 标记：✅ 已证实（有源码/命令输出）· 🟡 待真机 · ❌ 证伪/否定
> 快照说明：本文主体是 R13 镜像（19,271,680 B，含触屏 GUI）的记录；后续 R14/R18 更新了 GUI，R20 起为 firmware-free 构建（约 17.1 MiB）。**最新构建（R32，2026-12-19）为 18,817,024 B，md5 `c5a5e36a0a942758188445a78ce13dbc`，version `r32-gui-v3`**（见 §0、§14）；R30 构建为 17,960,960 B，md5 `8d84dabb7c0789837a1e0135907b5e08`（见 §13）。看门狗超时已于 R23/R25 统一为 `NETREC_TIMEOUT=240`，R27/R28/R30 另加 `/init` 非破坏性监督（60 s 只 reassociate / 180 s 回 Android）与坏 profile `.bad` + BCB 重启恢复；R32 新增 GUI v3 / Web 控制台、`/images` 4 GiB tmpfs 与 NTP 时间同步。

---

## 0. 一页结论（先看这里）

| 项 | 值 |
|---|---|
| **镜像** | `mi6-netrec/artifacts/nura/netrec-nura.img` |
| **大小** | **19,271,680 B（18.38 MiB，含触屏 GUI）**；recovery 分区 67,108,864 B（64 MiB）→ **余量 47,837,184 B（45.62 MiB）** ✅ |
| **md5 / sha256** | `<nura-image-md5>` / `<nura-image-sha256>` |
| **形态** | Android bootimg v0（recovery 布局）：kernel = pmOS 6.0 `vmlinuz`(5,839,042 B) + sagit DTB(74,714 B, append-dtb)；ramdisk = 自建最小 initramfs（gzip cpio，24,320,512 B → 12,792,395 B，855 条目） |
| **启动后提供** | Wi-Fi（wpa_supplicant + ath10k_snoc，开放 SSID `MyRouter-2.4G`/`5G`）→ 静态 IP `192.168.2.240/24` → dropbear sshd（root，端口 22 与 2222，免密公钥 `~/.ssh/id_ed25519`）→ 日志落 `/cache/nura-netrec.log` + `/cache/nura-dmesg.log` |
| **modem 固件结论** | ✅ **内核 6.0 的 `q6v5_mss` 原生支持 split 固件**：运行时把 stock modem 分区里的 `modem.mdt`(8,412 B) 软链为 `modem.mbn`，内核会自动请求 `modem.b02..b28` 段文件。**56.4 MB 单文件 `modem.mbn` 不需要进镜像**（既不用 pil-squasher，也不用 unbind/rebind） |
| **安全网** | 240 s 内没有真实在线（`NETREC_TIMEOUT=240`）→ 清 misc 分区（sda9）前 4 KiB 的 Android BCB → `sync` → `reboot -f` 自动回 Android；联网成功后也主动清 BCB（普通 reboot 即回 Android）。R27/R28/R30：`/init` 另在 60 s 做非破坏重试（活 supplicant 只 `reassociate`；R30 不再 enable/select/terminate/kill/restart）、180 s 清 BCB 回 Android；在线判定为 wlan0 associated + 可用 IPv4 + sshd（或 `ONLINE` 标记）；坏 saved profile 先 `.bad` 隔离再写 BCB + 重启，下次开机默认配置只关联一次 |
| **静态校验** | 重解析 bootimg ✅、kernel/dt b round-trip ✅、ramdisk gzip+cpio 重解 ✅、ELF 依赖 0 缺失 ✅、镜像 < 分区且余量 > 2 MiB ✅、主机单测 49/49 ✅、重建 **md5 可复现** ✅；R27/R28/R30 后 host 套件：`test-wifi` **33/33**、`test-runtime` **23/23**、`test-ssh` 17、`test-build-script` 6/6、build `--selftest` 12/12、`verify-recovery` nura host-only `PASS=14 WARN=0 FAIL=0 SKIP=1` |
| **构建** | `mi6-netrec/tools/build-nura-recovery.sh`（输入 r12-src 缓存；热缓存 ~25 s，冷启动 ~2 min 需网络装 Alpine 包） |
| **真机首测** | 见 §5 检查单（刷入命令由 lead 用现有 `tools/flash-recovery.sh`） |
| **最新构建（R30）** | **17,960,960 B（17.13 MiB）**，md5 **`8d84dabb7c0789837a1e0135907b5e08`**，sha256 `6d096bddd0271216fc96e1ca69120f61be2f59c517850a384b4f5f2b78018c68`；2026-12-17 由源仓库 `cc56846` 构建并已真机刷入（recovery）。内嵌 R28/R30 GUI 二进制（**2,022,560 B，md5 `af1c4591b7f5141ee3d2b894c7c58f19`**，含 `reboot=1`/`state=connecting` 处理；R22 历史二进制 2,022,496 B / md5 `30fe73d514b33bca7ccd7c75f18b34a6`）。公开仓库不发布镜像（详见 §13） |
| **最新构建（R32，2026-12-19）** | **18,817,024 B（17.95 MiB）**，version **`r32-gui-v3`**，md5 **`c5a5e36a0a942758188445a78ce13dbc`**，sha256 `fa737144d1c7a094bf7f06015105fd798c18d7865e8c17d660121e1a349210ec`；内嵌 GUI `2,891,432 B`（md5 `66370ae7e3b42f32d8d0750329ad0d1e`）、`netrec-web` `1,046,112 B`（md5 `9f9d22bc489cf8f0ba66910984f6e415`）、静态资源 20 文件 `415,692 B`、`netrec-ctl.sh` md5 `4f0aee86ccf58a0d168e402a94419546`；host `selftest-host.sh` **53/53**、`verify-recovery.sh --skip-device` **PASS=14 WARN=0 FAIL=0 SKIP=1**；已真机验收。公开仓库不发布镜像/二进制（详见 §14） |

---

## 1. 目标与硬约束

| 约束 | 事实/来源 |
|---|---|
| recovery 分区 64 MiB | GPT 备份解析：`sda` entry15 = recover 32,768–49,151（4 KiB sector）= **67,108,864 B**；lead 在 Android 侧确认 `/dev/block/sda15` 65536 KB |
| boot 槽不能动 | 项目决策（唯一保命槽）；只写 recovery，boot/system/modem 一律不碰 |
| USB 完全不可用 | 现有通道：Android 内 `adb -s 192.168.2.100:5555`；recovery 里只能靠 Wi-Fi |
| 设备可回滚 | 已有全分区备份 `$HOME/mi6-backup/`，stock recovery.img md5 `<stock-recovery-md5>` |
| 发行版产物可用 | Nura（原 postmarketOS）v26.06：kernel 6.0-r3（fork commit `90169e6e`，含 sagit DTS/panel/modem/wifi + ath10k fake-MSA HACK）、firmware-xiaomi-sagit 1-r2；无 sagit 官方整机镜像 → 必须自拼 |

**结论**：`recovery.img = [pmOS 6.0 Image.gz + sagit DTB] + [自建最小 initramfs]`；用户态只装网络/recovery 必需的最小集。

---

## 2. 镜像组成与体积核算

| 区块 | 内容 | 体积 |
|---|---|---|
| bootimg header | v0，page 4096；**load addr 与 stock recovery 逐项一致**：kernel `0x8000`、ramdisk `0x1000000`、tags `0x100`、second `0xf00000`；os_version `0x10000133` | 4,096 B |
| kernel 区 | `vmlinuz`（gzip，5,839,042 B，md5 `<kernel-md5>`）+ `msm8998-xiaomi-sagit.dtb`（74,714 B，md5 `<dtb-md5>`），append-dtb；`bootimg.py info` 实测 `trailing=74714` ✅ | 5,913,756 B |
| ramdisk 区 | gzip(cpio newc)：24,320,512 B → **12,792,395 B**，855 条目 | 12,792,395 B |
| **合计** | `4096 + 5,913,756 + 13,350,922 = 19,268,774` → 页对齐 **19,271,680 B**（含 GUI） | **18.38 MiB / 64 MiB** |

### 2.1 initramfs 内容（均来自 `build/root`，逐项核对）

| 类别 | 内容 | 体积（解压） |
|---|---|---|
| 基础 | `busybox.static` 1.11 MB（/bin + 302 个 applet 软链，`sh`/`mount`/`ip`/`dd`/`od`/`netstat`/`reboot`…），musl libc | ~3.3 MB bin |
| 内核模块 | **全部 269 个 `.ko.xz`**（4,143,836 B）+ 主机端 `depmod` 生成的 modules.dep/alias/builtin（269 条依赖）| 8.3 MB（lib/ 含 firmware） |
| 固件（小件） | `mba.mbn` 230,056 B、`wlanmdsp.mbn` 2,744,992 B、`modemuw.jsn` 713 B、`ath10k/WCN3990/hw1.0/{board-2.bin 230,440, firmware-5.bin 60}` | 3,206,261 B |
| 存储/网络工具 | kmod（modprobe/insmod）、e2fsprogs、dosfstools、`wpa_supplicant` 2.11、`iw`、`dropbear`（sshd） | ~3.0 MB sbin + 11 MB usr |
| modem/Wi-Fi 链 | `qrtr`/`qrtr-libs`（内核自带名字服务，无用户态 qrtr-ns）、`rmtfs 1.3`、`tqftpserv 1.1.1`、`pd-mapper 1.1`、`qcom-diag`（diag-router） | < 1 MB |
| 我们的脚本 | `/init`、`/etc/netrec/{netrec-common,devs,fw,net,watchdog}.sh`、`/sbin/netrec-ctl`、wpa 配置、authorized_keys | < 100 KB |

> ✅ `check-rootfs.py`：389 个 ELF（40 动态 / 349 静态）、**0 个缺失依赖**（DT_NEEDED/interpreter 全部在镜像内可解析）。

---

## 3. modem 固件策略（本任务的关键难点）

### 3.1 问题

发行版固件包 `firmware-xiaomi-sagit-1-r2.apk` 里的 `modem.mbn` 是 **56,381,664 B（53.8 MiB）** 的 pil-squasher 单文件；kernel+ramdisk 已占 17.9 MiB，64 MiB recovery 槽放不下（53.8+17.9 = 71.7 MiB > 64 MiB），更别说余量。

### 3.2 内核源码证据（commit `90169e6e`，**已抓原始文件逐行核对**）

sagit DTS（`msm8998-xiaomi-sagit.dts` L510-517，DTB `strings` 亦可见）：

```
&remoteproc_mss {
    status = "okay";
    firmware-name = "qcom/msm8998/xiaomi/mba.mbn",
                    "qcom/msm8998/xiaomi/modem.mbn";
};
```

`drivers/remoteproc/qcom_q6v5_mss.c`：

- `q6v5_probe`：`firmware-name` index0 → MBA 名（`rproc_alloc`，L1905-1908）；**index1 → `qproc->hexagon_mdt_image`**（L1925-1929，缺省 `"modem.mdt"`）。
- `q6v5_mpss_load`（L1285+）：`request_firmware(fw_name)` 拿到 `modem.mbn` 这个文件；
  - `q6v5_mpss_init_image`（L950）→ `qcom_mdt_read_metadata(fw, …)`：**若 `ehdr_size + hash_size == fw->size`，哈希段就“打包在 ELF 头后面”**（即 split `.mdt`）；否则哈希段按 `p_offset` 从同一文件取。
  - 段循环（L1396-1420）：
    ```c
    if (phdr->p_filesz && phdr->p_offset < fw->size) {
        /* Firmware is large enough to be non-split —— 从单文件 memcpy */
    } else if (phdr->p_filesz) {
        /* Replace "xxx.xxx" with "xxx.bxx" */
        sprintf(fw_name + fw_name_len - 3, "b%02d", i);
        ret = request_firmware_into_buf(&seg_fw, fw_name, …);
    }
    ```
  - `drivers/soc/qcom/mdt_loader.c` L50 同一套 `"b%02d"` 命名；L335/345 单文件 vs split-out segments；L171「split and hash is packed following the ELF header」。
- `msm8998_mss` 描述符：`.need_mem_protection = true`（L2173/2194）→ 需要 PAS 元数据认证，而 `.mdt` 的 packed hash 正好提供。

### 3.3 stock 固件实测（`fw-mdt-audit.py` + 7z 从备份 `modem.img` 抽取）

`/run/media/…/partitions/modem.img`（FAT16，192 MiB）`image/` 下实测：

| 事实 | 值 |
|---|---|
| `modem.mdt` | **8,412 B**，ELF32 (e_machine=0xA4 Hexagon)，phnum=30 |
| phdr[0] | filesz **1,012 B**（ELF 头+phdr 表块） |
| phdr[1] | flags `0x02200000` = **HASH 类型段**，filesz **7,400 B** |
| 1,012 + 7,400 | **= 8,412 = 文件大小** → `qcom_mdt_read_metadata()` 的 split-packed-hash 分支 ✅ |
| 有效加载段 | 28（i=2..29），其中非空 25 段（i=15/19/29 filesz=0），最小 `p_offset=12,288` **全部 ≥ 8,412** → 内核必然走 split 分支 ✅ |
| FAT 里的段文件 | `modem.b00..b28`（b00/b01 是头部段，内核不会请求；**b15/b19 不存在，与源码 filesz=0 段完全对应**）；audit：**25 个非空段逐一比对尺寸，mismatch=0** |
| 内核将请求的名字 | `modem.b02 … modem.b28`（`fw-mdt-audit.py --stock-dir` 实测输出） |
| 固件包单文件 `modem.mbn` | 56,381,664 B，audit 显示 25 段都“fit in file”→ single-file 模式；**phdr 表与 stock 有 4 处差异（i=17/21/22/23，尺寸/偏移不同）→ 是另一个 modem 构建**，不是 stock 的 squashed 版 |

### 3.4 采用的方案（已在镜像里实现）

运行时（`/init` 的 stage 2，`tools/nura/netrec-fw.sh`）：

1. 挂载 stock modem 分区（vfat ro，按 GPT 尺寸 192 MiB 唯一签名发现，静态兜底 `/dev/sde41`）到 `/firmware`；
2. 在 `/lib/firmware/qcom/msm8998/xiaomi/` 里：
   - `modem.mbn` → 软链到 `/firmware/image/modem.mdt`（8.4 KiB）；
   - `modem.b00..b28` → 逐个软链到 `/firmware/image/modem.b*`；
3. 小固件用镜像内（pmOS 固件包）的 `mba.mbn`/`wlanmdsp.mbn` + `ath10k` board/firmware；
4. 若 `/cache/nura-fw/modem.mbn` 存在（用户从 Android 推入 56.4 MB 单文件），则优先用它（single-file 回退路径）；
5. modem 起不来时自动 **换 stock mba/wlanmdsp 重试一次**（`fw_prefer_stock`）。

**否决/不需要的方案**：
- ❌ 把 56.4 MB 塞进镜像：即使 gzip/xz 也远超余量（且解压耗内存/时间），不划算；
- ✅ 单文件 / split 二选一 **不需要 pil-squasher**：内核 split 分支直接吃 stock `.mdt`+`.bNN`（这也是文件命名必须为 `modem.mbn` 却有 `.mdt` 内容的原因）；
- 🟡 `unbind/rebind` 也不需要：`echo start > /sys/class/remoteproc/*/state` 即可触发加载，失败再重试。

> 体积核算：镜像 18.38 MiB（含 GUI）≪ 64 MiB；若塞单文件 modem.mbn 则需 18.38+53.8=72.2 MiB ❌。

---

## 4. 运行时启动流程（`/init`，PID 1）

| stage | 动作 | 超时/失败处理 |
|---|---|---|
| 0 | 挂 proc/sys/devtmpfs/devpts/tmpfs/pstore；**先启动 240 s 看门狗**（`NETREC_TIMEOUT=240`）；打印 banner | — |
| 1 | 挂 `/cache`（ext4，尺寸 256 MiB 唯一签名发现，兜底 `/dev/sda16`）→ 日志切换为 `/cache/nura-netrec.log`；之后所有 `dmesg` 转存 `/cache/nura-dmesg.log` | 15 s 内挂不上则只写 tmpfs/console，继续 |
| 2 | 设备发现（不依赖 udev：按 sysfs 扇区数签名，见 `netrec-devs.sh`）：modem=192 MiB 唯一、misc=与 cache 同 LUN 的 4 MiB 唯一、rmtfs `by-partlabel` 由尺寸签名推导（fsg/fsc/modemst1/modemst2）；固件布置（§3.4） | 缺失则记录并降级继续 |
| 3 | modprobe `qcom_q6v5_mss`（仅注册 rproc，不自动启动）/`qrtr`/`qrtr-smd`/`rmtfs_mem`；后台加载 `msm`（DRM 显示）+ `i2c-qup`/`rmi_i2c`（触摸）；起 `tqftpserv` → `rmtfs -s -P -r` → `pd-mapper` → `diag-router` | daemon 失败仅记录 |
| 4 | `echo start > /sys/class/remoteproc/*/state`，轮询 40 s 到 `running` | 失败→换 stock mba/wlanmdsp 再试 40 s；仍失败进入降级（但继续） |
| 5 | `modprobe ath10k_snoc`，等 `wlan0` 40 s | 失败记录 ath10k/qmi dmesg |
| 6 | **R28/R30**：启动时只关联一次。优先 `/cache/nura-wifi.conf`（GUI 保存的 profile，关联 ≤20 s、10 s 时 reassociate 一次）；home SSID（`NETREC_STATIC_SSIDS`）直接配等静态 `192.168.2.240/24` + 默认路由 + DNS；其它 AP 先 DHCP、失败回退静态；坏 profile 隔离为 `.bad`，写 `boot-recovery` BCB + `reboot -f`，下次开机无 saved profile 时按内置开放 SSID（2.4G 优先/5G）只关联一次。**绝不 kill/terminate/restart 活着的 supplicant** | 失败记录后由监督（60 s 只 reassociate / 180 s 回退）与看门狗（240 s）兜底；BCB/reboot 失败时不碰 supplicant 继续 180 s fallback |
| 7 | `dropbear -R -B -p 22 -p 2222`，10 s 内确认监听 | 失败记录 |
| OK | 置 `/run/netrec.online`；**清 misc BCB**（普通 reboot 回 Android）；`dmesg` 落盘；进入 30 s 监督循环（刷新日志/dmesg、dropbear 掉了重启；**R27/R28/R30**：真实在线判定、未关联残留 IPv4 flush、60 s 非破坏重试默认配置（活 supplicant 只 reassociate）、180 s 清 BCB 回 Android） | — |
| watchdog | 240 s 内无 online → 清 `misc`（sda9）前 4 KiB BCB → `sync` → `reboot -f` | 无 USB 情况下的自动回 Android 安全网；R27 起 online = `ONLINE` 标记 **或** wlan0 associated + 可用 IPv4 + sshd；R30 解析 `/run/netrec.devs` 不再 source |

设备侧排障：tty1（console=tty1，DRM fbdev）显示日志；`netrec-ctl status|log [N]|dmesg [N]|retry-net|retry-wifi|reboot-android|reboot-recovery|bcb|fw|iface`。

> **R27/R28/R30 监督细节见 §13**：`netrec_supervision_tick()` 每 30 s 执行，离线计时用
> 墙钟 elapsed；在线为 `wlan0 associated + 可用 IPv4 + sshd`（`ONLINE` 标记仍可作为 online
> 信号解除 watchdog）。60 s 重试是非破坏性的（活着的 supplicant 只 `reassociate`；R30 已
> 移除 enable/select/terminate/kill/restart；仅当 supplicant 不存在时按默认配置启动一次）；
> 180 s 清 misc BCB 后 `reboot -f` 回 Android。坏 saved profile 隔离 `.bad` 后写 BCB + 重启，
> 下次开机按默认配置只关联一次。

> **没有 adbd**：主线内核 recovery 里没有 aarch64 adbd，故用 dropbear（22/2222）作为文件/命令通道；`scp` 即可传文件。

---

## 5. 真机首测 checklist（给 lead）

### 5.1 刷入（boot 不动）—— R27 起 `verify-recovery.sh` 已支持 nura profile

> **R27 更新（2026-12-17）**：`tools/verify-recovery.sh` 新增 `VERIFY_PROFILE=nura`：
> 镜像按主线 6.0 校验（`kernel_size=5,913,756`、内核串 `6.0.0`、append-dtb 等）；
> 写前状态/前 64B 头与 stock 备份不同时仅 WARN、不算 FAIL，并与待刷镜像头比较。
> `tools/flash-recovery.sh` 对 `*nura*` 镜像自动使用 `nura` profile 调 host-only 校验。
> 2026-12-17 host-only 结果：**PASS=14 WARN=0 FAIL=0 SKIP=1**（`--skip-device`；需要
> 原始备份存在，缺备份时 `backup-exists` FAIL）。因此 **A 的“chmod -x 绕过”不再需要**，
> 直接用 `flash-recovery.sh --execute --yes` 即可（仍默认 dry-run、写前 staging 备份、写后回读）。
> 下面的 A/B 保留为 R13 首次刷入时的历史记录。

**A. 历史记录：绕过 verify-recovery.sh**（R27 之前的变通，现已被 `VERIFY_PROFILE=nura` 取代）：
```bash
cd $HOME/mi6-netrec
# A1) 先 dry-run 跑通
./tools/flash-recovery.sh --image artifacts/nura/netrec-nura.img
# A2) 旧变通（R27 前）：临时把 verify-recovery.sh 置为不可执行
chmod -x tools/verify-recovery.sh
./tools/flash-recovery.sh --image artifacts/nura/netrec-nura.img --execute --yes --auto-rollback
chmod +x tools/verify-recovery.sh
```

**B. 手动 dd 流水线**（最直接，只写 recovery；历史记录，校验值以实际产出为准）：
```bash
cd $HOME/mi6-netrec
adb -s 192.168.2.100:5555 push artifacts/nura/netrec-nura.img /data/local/tmp/netrec-nura.img
adb -s 192.168.2.100:5555 shell
# --- 以下在设备 Android shell（root 用 exploit1）---
# 1) 先备份当前 recovery 到 /cache（回滚源，期望 md5 <stock-recovery-md5>）
/data/local/tmp/exploit1 0 "mkdir -p /cache && dd if=/dev/block/bootdevice/by-name/recovery of=/cache/recovery-orig.img bs=4096 && sync"
/data/local/tmp/exploit1 0 "md5sum /cache/recovery-orig.img"
# 2) 写入（sagit toybox dd 不支持 conv=fsync → bs=4096 + sync + blockdev --flushbufs）
/data/local/tmp/exploit1 0 "dd if=/data/local/tmp/netrec-nura.img of=/dev/block/bootdevice/by-name/recovery bs=4096 && sync && blockdev --flushbufs /dev/block/bootdevice/by-name/recovery && sync"
# 3) 回读校验（镜像正好 4705 个 4096B 块；期望 md5 <nura-image-md5>）
/data/local/tmp/exploit1 0 "dd if=/dev/block/bootdevice/by-name/recovery bs=4096 count=4705 | md5sum"
# 4) 进 recovery
/sbin/reboot recovery   # 或 adb -s 192.168.2.100:5555 shell "reboot recovery"
```
校验值：镜像 md5 `<nura-image-md5>`（19,271,680 B = 4705×4096）；stock recovery 备份 md5 `<stock-recovery-md5>`。

### 5.2 首启 0–180 s 观察点

| 时间 | 预期 | 失败时看什么 |
|---|---|---|
| 0–10 s | 内核启动；有 DRM 后 tty1 出字（若显示不工作也不影响后续，一切以 `/cache` 日志为准） | 最长 2–3 min 无任何反应 → 长按电源 10 s 回 Android |
| 10–20 s | `/cache` 挂载成功 → `/cache/nura-netrec.log` 开始写；`nura-dmesg.log` 落盘 | 回 Android 后 `cat /cache/nura-netrec.log` |
| 20–60 s | modem：`qcom_q6v5_mss` load → `remoteproc running`；hack：`ath10k` fake MSA | `grep -iE 'q6v5|mss|PAS|auth' nura-dmesg.log` |
| 40–90 s | `wlan0` 出现 → wpa_supplicant 关联 `MyRouter-2.4G/5G` | `grep -iE 'ath10k|wlfw|board|qmi' nura-dmesg.log` |
| 60–110 s | 静态 IP `192.168.2.240` + dropbear 监听 22/2222 → online 标志 + 清 BCB | log 里 `wifi: FAILED` / `sshd: dropbear did not listen` |
| >180 s | **R27/R28/R30 监督**：仍不在线 → 清 misc BCB → `sync` → `reboot -f` 回 Android（旧镜像 `7a468df2…` 与新镜像均实测生效；新镜像约 237 s） | 回 Android 后读 `/cache/nura-*.log`（这就是远程调试闭环） |
| >240 s | **watchdog**：若监督未触发，boot watchdog 到点同样清 misc BCB → `reboot -f` 回 Android | 同上 |

### 5.3 成功验证（主机侧）

```bash
ping -c2 192.168.2.240
ssh -i ~/.ssh/id_ed25519 -p 22 root@192.168.2.240 'netrec-ctl status'
# 或端口 2222；传文件：scp -i ~/.ssh/id_ed25519 <file> root@192.168.2.240:/cache/
```
（dropbear 允许密码登录 root；R23 起构建期不再写任何固定兜底密码——`/etc/shadow` 为 `root:*`，每次启动由 `netrec-ssh.sh` 写入随机 6 位码的 hash，公钥丢失时可用当次码兜底；`authorized_keys` 由构建时 `--pubkey` 指定（可空）。）

### 5.4 失败回滚（boot 从未改动，Android 始终可启动）

1. **自动**：R27/R28/R30 起由 `/init` 监督在 180 s 清 misc BCB → `reboot -f` → Android；240 s boot watchdog 仍为兜底。随后（Android 无线 adb/root）取日志：
   `/data/local/tmp/exploit1 0 "cat /cache/nura-netrec.log"`、`... "cat /cache/nura-dmesg.log"`。
2. **手动**：长按电源 10 s 强制重启；若 bootloader 仍进 recovery（BCB 未清成功），在 Android root shell 里：
   ```sh
   dd if=/cache/recovery-orig.img of=/dev/block/bootdevice/by-name/recovery bs=4096; sync
   ```
   或重跑 `./tools/flash-recovery.sh --auto-rollback`（读 `--help` 对应回滚参数），回滚源 md5 见 §5.1。
3. **永久恢复源**：host 备份 `$HOME/mi6-backup/partitions/recovery.img`（md5 `8679a2…`）。

### 5.5 首测建议顺序（每轮只改一个变量）

1. 先只刷、看能否进 init + `/cache` 日志（`stage 1` 是否出现）→ 验证内核/initramfs/分区发现；
2. 看 modem 是否 running（stage 4）→ 验证 split 固件方案；
3. 看 wlan0/关联/IP/sshd（stage 5-7）→ 验证 Wi-Fi 栈；
4. 成功后再谈大流量稳定性（R12 issue #44 的 5G 崩溃）与 GUI。

---

## 6. 风险与未证实项

| 项 | 等级 | 说明/缓解 |
|---|---|---|
| 镜像从未真机启动 | 🟡 必须由 M1 验证 | 静态校验齐全，但 recovery 槽里跑主线 6.0 内核是首次；失败有看门狗兜底 |
| TZ/PAS 认证 stock 拆分 modem 固件 | 🟡 中低 | 用的就是 stock 分区原始分段（stock PIL 能过 TZ 的文件）；同 SoC 主线有大量成功先例 |
| 固件组合：stock modem 分段 + 包内 `wlanmdsp`(-00462)/board-2 | 🟡 中低 | 包内 `modem.mbn` 与 stock 是不同构建（audit 4 处 phdr 差异）；若 WLFW 失败可推 `/cache/nura-fw/{mba,wlanmdsp}.mbn` 覆盖或 `netrec-ctl retry-net`（自动换 stock 重试） |
| 设备发现依赖 `/dev/sd*` 命名+LUN 顺序 | 🟡 低 | 按尺寸签名发现（modem 192 MiB/misc 4 MiB 唯一），不依赖 GPT 标签；兜底 `/dev/sda9`/`sda16`/`sde41`（lead 已确认） |
| `/cache` ext4 挂载 rw | 🟡 低 | 内核 `CONFIG_EXT4_FS=y`（**内建**，已核对 config）；挂不上则日志只到 tty1/tmpfs（看门狗仍工作） |
| 平台差异导致 msm DRM/tty1 不亮 | 🟡 中低 | 不影响网络/recovery；日志以 `/cache` 为准；后续再做 GUI |
| Wi-Fi 大流量稳定性（5GHz 崩溃） | 🟡 中 | R12 issue #44；首测先小文件，后续加固 |
| **运行中切换 Wi-Fi 导致 WCN3990/ath10k 固件崩溃** | 🔴 高（已真机确认） | kill/重启 supplicant、动态 `add_network/select_network`、`ip link set wlan0 down` 均会 `firmware crashed!` + WMI `-108`，网络不可恢复。**R28 起换网必须保存 profile + 重启 recovery**；`/init` 重试非破坏（不 kill 活 supplicant）；运行中禁止手动 down 接口/杀 supplicant |
| 看门狗误杀（modem 慢于 240 s） | 🟡 低 | 超时可改 `/etc/netrec/netrec.conf` 的 `NETREC_TIMEOUT` 后重建；首测日志会显示卡在哪个 stage |
| 坏 saved profile（`.bad` + BCB + 重启） | ✅ | 启动时 saved profile 关联失败 → `.bad` 隔离 → 写 `boot-recovery` BCB + `reboot -f`（不 terminate/restart supplicant）→ 下次开机按默认开放 SSID 只关联一次；新镜像真机验证成功（无固件崩溃） |
| 未验证：pstore/ramoops 跨系统读取 | — | 不依赖；全部以 `/cache` 日志为准 |

---

## 7. 复现构建（可复现）

```bash
cd $HOME/mi6-netrec
./tools/build-nura-recovery.sh            # 默认 --src $HOME/mi6-src
```

- 输入（缓存在 r12-src，**不入 git**）：
  | 文件 | md5 |
  |---|---|
  | `pmrepo/apk/fast/linux-postmarketos-qcom-msm8998-6.0-r3.apk` | `91cecc0a90fe3e3e19d1e9855143cb10` |
  | `pmrepo/apk/fast/firmware-xiaomi-sagit-1-r2.apk` | `8da71db03265d63b368e8fee71f7604c` |
  | `pmrepo/apk/v2606/pd-mapper-1.1-r0.apk` | `936b6660e654b6d113560514fc456111` |
  | `pmrepo/apk/v2606/qcom-diag-0_git20250324-r1.apk` | `b1f60e0980e9e5406cb7df25489fadf0` |
- 依赖主机工具：`python3`、`tar`/`gzip`/`cpio`、`find`/`sort`、`xz`、`depmod`（kmod）、`qemu-aarch64-static`；可选 `curl`（仅当输入未缓存、需要自动下载时）、`git`（构建报告的版本/dirty 元数据，缺失也可构建）、`7z`（仅 `--modem-img`）、`ssh-keygen`（公钥指纹）；构建期不再计算固定密码 hash（R23：`/etc/shadow` 写 `root:*`）；**不需要 root、不需要 pmbootstrap、不碰手机**。
- 首次构建：`apk.static`(aarch64 under qemu) 从阿里云 Alpine v3.24 装 31 个包并缓存成 `r12-src/r13/cache/rootfs-base-alpine324-aarch64.tar.gz`；之后热缓存 ~25 s。
- 可复现性：`--reproducible` cpio + 固定 mtime + `gzip -9n` → 连续两次构建 md5 相同（已实测）。
- 常用选项：`--pubkey FILE`（可选，替换 authorized_keys）、`--modem-img FILE`（额外跑 stock 固件 split audit 并写报告）、`--rebuild-rootfs`（丢弃缓存重装 Alpine）、`--no-reproducible`、`--selftest`（只跑构建脚本 host 自检，不构建，12 项）；`--work`/`--cache` 默认 `<src>/r13/{build,cache}`（解析 `--src` 后派生）；`NETREC_GUI_BIN=FILE` 可指定 GUI 二进制（默认 `tools/nura/netrec-gui`）。
- 输出：
  ```
  artifacts/nura/netrec-nura.img            # 交付镜像（R13 快照 19,271,680 B；最新 R32 构建 18,817,024 B，见 §0/§14）
  artifacts/nura/netrec-nura.img.md5/.sha256
  artifacts/nura/netrec-nura.info.txt       # bootimg 重解析
  artifacts/nura/netrec-nura.build.json     # 构建报告（含校验和/体积/策略）
  artifacts/nura/netrec-nura.mdt-audit.txt  # stock modem split 固件审计
  artifacts/nura/netrec-nura.contents.txt   # ramdisk 文件清单
  artifacts/nura/netrec-nura.ramdisk.cpio.gz
  ```
- 本地单测（不碰手机）：`./tools/nura/selftest-host.sh` → 对当前 firmware-free 镜像 **49/49**（脚本语法用镜像内 busybox 校验、分区发现用合成 sysfs、BCB 读写、镜像重解析/符号链/内容；stale 断言已在 2026-12-17 修复：misc 路径按 `NETREC_DEV_DIR` 断言、固件相关改为断言 mba/wlanmdsp/modemuw/ipa_fws 不在镜像内、authorized_keys 允许空文件）。R27/R28/R30 后 host 计数：`tools/nura/tests/test-runtime.sh` **23/23**、`test-wifi.sh` **33/33**、`test-ssh.sh` 17 用例（缺依赖时 16 PASS + 1 SKIP）、`test-build-script.sh` 6/6、`tools/build-nura-recovery.sh --selftest` 12/12、`tools/remote/selftest.sh` 72/72；GUI：launcher 37/37、probe 30 PASS、shell-probe 226 项全 PASS；`VERIFY_PROFILE=nura tools/verify-recovery.sh --skip-device --image <image>` = **PASS=14 WARN=0 FAIL=0 SKIP=1**。
- 源码文件：`tools/build-nura-recovery.sh`、`tools/nura/{init,netrec-*.sh,netrec-ctl,etc/*,check-rootfs.py,fw-mdt-audit.py,selftest-host.sh}`、`tools/nura/tests/{test-wifi,test-ssh,test-runtime,test-build-script}.sh` 及 `tools/nura/tests/fixtures/**`（fixtures 不随镜像发布）。

---

## 8. 与 R12 计划的差异（结论更新）

| R12 计划 | R13 实际结论 |
|---|---|
| 固件方案 A：把 56.4 MB 固件推到 `/cache/netrec-fw/` 再软链 | ✅ 不再需要（仅作为可选覆盖）；split 直接从 stock 分区加载 |
| 固件方案 B：软链 `modem.mbn→modem.mdt` 让 split 加载器工作 | ✅ **确认成立**（源码+stock mdt 头双证据），并已实现 |
| 可能需要 aarch64 static pil-squasher | ❌ 不需要（内核 split 路径可直接用 stock 分段） |
| initramfs 用 udev 建 `/dev/disk/by-partlabel` | ❌ 不需要 udev：按 sysfs 尺寸签名自建 partlabel 软链（更小更稳） |
| 预估 ramdisk gz 6–10 MB | 实测 **12.8 MB**（全量 269 模块 + 完整 busybox/wpa/dropbear 栈），仍远低于 64 MiB 上限 |

---

## 9. 未证实清单（首测要验证的）

| # | 项 | 验证方式 |
|---|---|---|
| 1 | 主线 6.0 内核 + 本 initramfs 在 recovery 槽启动到 `/init` | M1：`/cache/nura-netrec.log` 出现 `stage 0/1` |
| 2 | `/cache`、modem 分区、misc 的运行时设备发现正确 | log 中 `cache: mounted`、`modem: stock partition`、`misc: … bcb=…` |
| 3 | stock split modem 固件过 PAS/TZ 并到 `running` | `remoteproc state=running`；`qrtr-lookup` 出现 WLFW |
| 4 | ath10k WCN3990 → wlan0 → 关联开放 SSID | `wlan0`/`wifi: associated` |
| 5 | 静态 IP + dropbear 22/2222 从主机可达 | §5.3 |
| 6 | 看门狗 240 s 回 Android 路径（含 misc BCB 清零） | 故意断 Wi-Fi 或改错 SSID 做一次负向测试 |
| 7 | msm DRM/tty1 显示、触摸（GUI 后续） | 首测时看屏幕 |

---

## 9. 触屏 GUI 集成（r13-2-gui，2026-12-13）

R14 的触屏 GUI 已合入本镜像：

| 路径 | 内容 |
|---|---|
| `/usr/bin/netrec-gui` | aarch64 静态 ELF（R14 初版 1,255,952 B；R18 加入 Wi-Fi 扫描/连接页后约 2.0 MB；R22 重建 2,022,496 B / md5 `30fe73d514b33bca7ccd7c75f18b34a6`；**R28/R30 源码重建 2,022,560 B / md5 `af1c4591b7f5141ee3d2b894c7c58f19`**），以 `tools/nura/netrec-gui` 为准（公开仓库不跟踪二进制）；musl，LVGL fbdev 后端。最新 R30 镜像已内嵌 R28/R30 二进制并在真机运行，见 §13 |
| `/usr/share/netrec/netrec-gui.sh` | 启动器：解绑 fbcon、等 `/dev/fb0`（≤15s）、自动探测 rmi4 触摸（≤10s），再 exec GUI。R28：`NETREC_TOUCH=/dev/input/...` 在 `NETREC_DEV_ROOT` 沙箱下解析到 `$DEV_ROOT/input/...`（不误查宿主机 `/dev/input`）；`gui/scripts/netrec-gui.sh` 与 `tools/nura/netrec-gui.sh` 保持逐字节一致 |
| `/usr/share/netrec/netrec-ctl.sh` | GUI ↔ recovery 的唯一桥（status/images/flash/rollback/reboot 的 key=value 协议） |
| `/etc/netrec/netrec.conf` | 已加 GUI 段：`FLASH_DRYRUN=1`、`ROLLBACK_EXECUTE=0`、镜像目录 `/images /cache/images`、目标分区 `/dev/sda15`、日志 `/cache/nura-netrec.log` |

启动顺序（`/init`）：mount → 分区/固件 staging → 网络（qrtr/rmtfs/modem/ath10k/wpa/sshd）→ **stage 8 起 GUI** → supervision loop（30s 巡检，GUI/dropbear 死了自动重启）。
- GUI 在联网之后启动：开机前几秒仍由 VT console 显示内核日志（方便首测观察）；
- GUI 日志：`/cache/nura-gui.log`（持久化，失败回 Android 后可读）；
- 刷写默认**试运行**（`FLASH_DRYRUN=1`），真实写入需改配置；`netrec-ctl.sh` 的 reboot recovery 会先写 misc BCB；
- 镜像体积 18.38 MiB（R13 快照；GUI 约 +0.55 MiB gzip，余量 45.6 MiB；后续 firmware-free 构建约 17.1 MiB，以实际产物为准）。

---

## 10. 真机启动成功记录（2026-12-13 08:34，主线 recovery 首次联网）

### 根因：6.0 DTS 缺少 Xiaomi 下游 reserved-memory 地址覆盖

- 6.0 内核 sagit DTS 只启用了 `&remoteproc_mss`，但**没有**覆盖 msm8998.dtsi 的 MTP 默认 reserved-memory 地址。
- Xiaomi 签名固件要求 MPSS 加载在 `0x8d000000`（下游布局），而内核默认是 `0x8cc00000`；MPSS 被加载到错误物理地址 → MBA 能启动、mpss 也能写进去，但 **Q6 永远不报 ready**（`qcom-q6v5-mss: start timed out`，5s 超时，与固件版本无关）。
- 修复：`tools/nura/patch-dtb-reserved.py` 在打包前把 DTB 的 9 个 reserved-memory 区域改成 Xiaomi 下游布局（degdag 5.15 sagit dtsi 的值）：adsp 0x8b200000+0x1e00000、mpss 0x8d000000+0x7000000、venus 0x94000000、mba 0x94500000、slpi 0x94700000、ipa_fw 0x95600000、ipa_gsi 0x95610000、gpu 0x95615000、wlan_msa 0x95715000；构建时 FDT 重解析 + 无重叠校验。
- 社区对照：degdag/W.I.P_sagit_mainline（5.15，sagit Wi-Fi 曾工作）的 dtsi 正是这组覆盖；pmOS 6.0 的 sagit DTS 在重写时丢失了它们。

### 启动时间线（本次镜像 md5 `5564295b032558353b9b5bbedd33119c`）

| 时间 | 事件 |
|---|---|
| 5.0s | `Booting fw image .../mba.mbn` + `ipa: received modem starting event` |
| 6.4s | `ipa: received modem running event` + `remote processor 4080000.remoteproc is now up` |
| 8.2s | ath10k_snoc probe；`fw_version ... WLAN.HL.1.0.c5-00351-QCAHLSWMTPLZ-4` |
| 13.1s | wlan0 authenticate/associate `MyRouter-2.4G` |
| 14s | `network online`：wlan0 = 192.168.2.240/24，默认路由 192.168.2.1 |
| 14s | dropbear sshd 监听 22/2222；GUI 启动（fbdev 1080x1920 + rmi4 触摸） |
| — | ssh 免密 root 登录成功（`ssh -i ~/.ssh/id_ed25519 root@192.168.2.240`） |

### 已验证可用的能力

- recovery 内 Wi-Fi + SSH + 触屏 GUI 全部工作，主机可远程 `ssh` 进 recovery 操作；
- 触屏 GUI 诊断页显示：SSID/IP/网关/信号 52%、SSH 运行中、日志实时滚动；
- `/cache/nura-*.log` 持久日志；看门狗在线后自动解除，失败回 Android 机制仍有效；
- `tools/remote-probe.sh`、`tools/remote/fb-screenshot.sh`、`tools/remote/put-file.sh` 等远程工具可直接用。

### 已知小问题（不影响使用）

- ath10k 报 `invalid MAC address; choosing random`（未接入 stock `/persist/wlan_mac.bin`，MAC 随机；后续可挂 persist 后设置固定 MAC）；
- `tqftpserv: failed to open mcfg.tmp`（非致命，WLFW 正常）；
- `diag-router: cannot open /dev/ffs-diag`（主线无 diag FFS 设备；modem 运行稳定，暂不影响）。

---

## 11. 固件移出镜像（firmware-free recovery，2026-12-13 08:43）

按用户要求「把固件踢出 rec」，镜像内**不再包含任何 modem/IPA/Q6 固件**，全部运行时从 stock modem 分区（`/dev/sde41` vfat，192 MiB）staging：

| 固件 | 位置 | 说明 |
|---|---|---|
| `mba.mbn`、`wlanmdsp.mbn`、`modemuw.jsn` | stock `/firmware/image/*` | `/init` mount 后软链到 `/lib/firmware/qcom/msm8998/xiaomi/`；`/cache/nura-fw/` 可覆盖调试 |
| `modem.mdt` + `modem.bNN` | stock `/firmware/image/*` | split 加载，`modem.mbn -> modem.mdt` 软链 |
| `ipa_fws.mbn` | **不再需要** | IPA 重新列入 `modprobe.blacklist=ipa`（dtb/IPA 无固件时 probe 会 hypervisor fault；modem 不需要 IPA 也能启动） |
| `ath10k/WCN3990/hw1.0/{board-2.bin,firmware-5.bin}` | **仍在镜像内**（230,500 B） | mainline 专用格式，stock 只有 `bdwlan.bin`，无法替代；极小 |

效果：镜像从 19,279,872 B（md5 `5564295b…`）降到 **17,707,008 B（16.9 MiB，md5 `3036b28e10b5b2a44a75b1ee3ba9bb6a`）**，分区余量 46 MiB。

真机验证（固件全外置 + IPA 禁用）：modem 正常 running，wlan0 12.9s 关联 `MyRouter-2.4G`，ssh 免密登录正常，`/lib/firmware/qcom/msm8998/xiaomi/` 下是 stock 分区软链的 `modem.bNN/modemuw.jsn/wlanmdsp.mbn`。

---

## 12. 最终形态（2026-12-13 09:20）：firmware-free + Android 10 风格触屏 GUI

- 镜像：**17842176 B（17.02 MiB）**，md5 `55f98e0578ab2d4fa37ad1f80711fa88`（recovery 分区 64 MiB，余量 46 MiB）
- 固件全部外置（见 §11），镜像内仅保留 ath10k WCN3990 board/api 两个小文件。
- GUI v2（R16）：Android 10 / Material Design 2 风格 — 深色 #121212、16-20dp 圆角卡片、Large Top App Bar、Material Blue 主色/绿色状态胶囊、pill 按钮、5 项底部导航（选中胶囊）、Material Icons、圆形进度；8 屏（诊断/镜像/刷写确认/进度/完成/失败/回滚/设置）。
- 真机验证（本次镜像）：
  - 启动 launcher 自动解绑 fbcon（`vtcon1 bind 0`），GUI 干净全屏无 console 文字叠加；
  - 触屏自动选中 `/dev/input/event5 (Synaptics S3330)`；
  - Wi-Fi 已连接 192.168.2.240、SSH 运行中；`/run/netrec.devs` 三个设备路径正确（`/dev/sda16`、`/dev/sda9`、`/dev/sde41`，看门狗可正确清 BCB）；
  - ssh 远程截图见 `artifacts/fb-*.png`、GUI 全屏图 `artifacts/gui-screenshots-v2/`。
- 使用：手机在 recovery 时 `ssh -i ~/.ssh/id_ed25519 root@192.168.2.240`；回 Android 用 `reboot -f`（BCB 已清，普通重启也可）。

---

## 13. R27/R28/R30（2026-12-17）：真实在线判定、非破坏监督与重启式 Wi-Fi 连接

> 本节记录 R27（源仓库 `30de8bf`）、R28（源仓库 `74ee457`）与 R30（源仓库 `d587983` +
> `cc56846`）对 recovery 运行时/Wi-Fi 行为的更新；协议、错误码与测试矩阵的完整版本见
> [docs/wifi-gui.md](wifi-gui.md) §10。

### 13.1 真机证据（2026-12-17）

1. **运行中切换 Wi-Fi 会崩 WCN3990/ath10k 固件**：在 recovery 里 kill/重启
   `wpa_supplicant`、动态 `wpa_cli add_network/set_network/select_network`，或
   `ip link set wlan0 down` 后，dmesg 出现 `ath10k_snoc: firmware crashed!` + 大量 WMI
   `-108`，网络不可恢复；开机首次按配置关联（默认 2.4G 或 saved profile）正常。
2. **旧在线判定会被残留 IP 骗过**：旧实现只看 wlan0 是否有 IPv4；supplicant 死后旧静态
   `192.168.2.240` 仍在，`/init` 监督误判在线、不重试也不回退（旧镜像 `7a468df2…` 上出现）。
3. **180 s 回 Android 已实测有效**：旧镜像（含 R27 监督逻辑，`7a468df2…`）上两次断网
   180 s 清 misc BCB → `reboot -f` 回 Android 成功；boot watchdog 240 s 仍为兜底。
4. **新镜像全路径验证通过**（源 `cc56846`，17,960,960 B，md5
   `8d84dabb7c0789837a1e0135907b5e08`，内嵌 GUI `af1c4591…`）：
   - T1 同 SSID 2.4G 立即成功（无重启）；
   - 2.4G→5G 与 5G→2.4G：保存 profile + BCB + reboot 均成功（静态 `.240`、ONLINE、无固件
     崩溃）；
   - `wifi-disconnect` → 删档 + 重启默认 2.4G；
   - 坏 saved profile → `.bad` 隔离 + BCB + 重启 → 下次启动默认配置一次关联成功（无固件
     崩溃）；
   - 60 s 监督在 supplicant 缺失时只 start once/reassociate（日志无 select/enable）；
   - 180 s 回退（实测约 237 s）清 BCB + `reboot -f` 回 Android；
   - 仅人为 `killall` 测试时出现固件崩溃（预期，用于验证 fallback）。

### 13.2 行为变化

- **在线判定（R27）**：`netrec_online_now = wlan0 associated（iw link "Connected to"）+
  可用 IPv4（非 169.254）+ sshd 监听`；`netrec_is_online = ONLINE 标记 || online_now`。
  boot 确认、`/init` 监督、watchdog 全部改用真实在线；仅 IP 或仅 sshd 不再算在线。
- **`/init` 监督（R27/R28/R30）**：每 30 s tick，离线计时用墙钟 `date +%s` elapsed：
  - 未关联但残留 IPv4 → 记日志并 flush；
  - ≥60 s 且未重试 → **非破坏性**重试默认配置：活着的 supplicant **只** `reassociate`
    （R30 移除 `enable_network`/`select_network`，也不 terminate/kill/restart）；只有
    supplicant 不存在时才按默认配置启动一次；
  - ≥180 s → 清 misc BCB（R30 经 sed/白名单 + 4 MiB 校验）→ `sync` → `reboot -f` 回
    Android（返回则重试一次；新镜像实测约 237 s）；
  - 恢复在线时记 `online restored after Ns`。
- **`wifi-connect`（R28/R30）**：
  - 目标 SSID == 当前关联 SSID → 立即 `ok|ssid=...|ip=...`，写 ONLINE / `state=connected`；
    不扫描、不碰 supplicant、不重启。home SSID 仅重新应用静态地址；其它 AP 仅在缺 IP 时
    补 DHCP→静态。
  - 不同 SSID → 校验输入（R30 拒绝 CR/LF/控制字符：`bad-ssid`/`bad-psk`）→ 先把 profile
    写到 `.staged.$$`（0600，合法 wpa_supplicant 配置：OPEN=`key_mgmt NONE`；WPA2=`psk=`+
    `key_mgmt WPA-PSK`；WPA3=`key_mgmt SAE`+`ieee80211w=2`；WPA2/WPA3=`WPA-PSK SAE`+
    `ieee80211w=1`；WEP=`wep_key0`；转义正确）→ 写 misc 首 4 KiB `boot-recovery` → 成功后
    `mv` 覆盖 `/cache/nura-wifi.conf` → `state=connecting`（`message=正在重启恢复环境以连接…`）
    → `sync` → `reboot -f`；ctl 返回 `wifi-connect|ok|reboot=1`。BCB 失败保留旧 profile
    （`misc-write-failed`）；`reboot -f` 失败返回 `error=reboot-failed` + `state=failed`。
  - 失败码：`ssid-required` / `bad-ssid` / `bad-psk` / `bad-security` / `no-wlan0` /
    `psk-required` / `profile-write-failed` / `misc-write-failed` / `reboot-failed`（失败不重启）。
- **`wifi-disconnect`（R28/R30）**：先写/校验 misc `boot-recovery` BCB（失败返回
  `misc-write-failed`，profile/IP 保留），成功后删 `/cache/nura-wifi.conf`（及 `.bad`）+
  flush IPv4/默认路由 + `reboot -f` → `wifi-disconnect|ok|reboot=1`；`reboot -f` 失败返回
  `error=reboot-failed` + `state=failed`；重启后回默认开放 SSID 配置。
- **启动联网（R28/R30）**：`netrec-net.sh` 在启动时只关联一次：
  - saved profile（`/cache/nura-wifi.conf` 含 `network=`）优先；关联 ≤20 s（10 s 时
    reassociate 一次）；
  - saved SSID ∈ `NETREC_STATIC_SSIDS` → 静态 `192.168.2.240/24`；其它 AP → DHCP→静态回退；
  - saved profile 失败 → 改名 `.bad` → 写 `boot-recovery` BCB + `reboot -f`（不
    terminate/restart 活 supplicant）→ 下次开机无 saved profile，按默认配置只关联一次；
    BCB/reboot 失败则不碰 supplicant，返回失败继续 180 s fallback；
  - `wifi default` / `WIFI_FORCE_DEFAULT=1` 跳过 saved profile（60 s 重试使用）；
  - 两者都失败 → 无 ONLINE → 监督 60 s / 180 s（watchdog 240 s 兜底）。
- **安全解析（R30）**：`netrec_misc_dev()` 不再 `source /run/netrec.devs`，改 sed/白名单
  解析 + 路径白名单 + 4 MiB（8192 扇区）校验（所有候选含 fallback）；`netrec-watchdog.sh`
  与 `netrec-net.sh` 移除 source；fallback 作为最后手段仅做 4 MiB 校验（不做全局唯一性）。
- **GUI（R28；R30 未改）**：`backend_shell.c` 解析 `wifi-connect|ok|reboot=1` 后保持
  `NETREC_WIFI_CONNECTING` 与 connecting 遮罩、不启动 status 轮询；recovery 重启后新 GUI
  读取实际状态显示新 SSID/IP。`wifi-disconnect|ok|reboot=1` 也按重启处理。
- **launcher（R28）**：`netrec-gui.sh` 把 `NETREC_TOUCH=/dev/input/...` 的节点存在性检查
  解析到 `$NETREC_DEV_ROOT/input/...`，沙箱测试不再误查宿主机 `/dev/input`；两份 launcher
  （`gui/scripts/` 与 `tools/nura/`）保持逐字节一致。
- **构建报告 / 校验（R27）**：`tools/build-nura-recovery.sh` 的 `runtime.online` 改为
  `ONLINE marker (...) or (wlan0 associated + usable IPv4 + sshd listening)`；
  `tools/verify-recovery.sh` 新增 `VERIFY_PROFILE=nura`：写前状态/前 64B 头不同于 stock
  备份时仅 WARN（不算 FAIL），并与待刷镜像头比较；`flash-recovery.sh` 对 `*nura*` 镜像
  自动使用该 profile。

### 13.3 镜像、GUI 二进制与验证计数

- **最新镜像**：源仓库 `cc56846` 于 2026-12-17 构建，**17,960,960 B**，md5
  **`8d84dabb7c0789837a1e0135907b5e08`**，sha256
  `6d096bddd0271216fc96e1ca69120f61be2f59c517850a384b4f5f2b78018c68`；未提交、公开仓库
  不发布镜像。构建报告 `dirty_files=4` 仅为未跟踪 recon 报告。
- **镜像内嵌 R28/R30 GUI 二进制**（`backend_shell.c` 的 `reboot=1` 处理）：**2,022,560 B**，
  md5 **`af1c4591b7f5141ee3d2b894c7c58f19`**，真机运行中已核对（R22 历史二进制 2,022,496 B /
  md5 `30fe73d514b33bca7ccd7c75f18b34a6`）。
- **host 验证（公开仓库实跑）**：`test-wifi` **33/33**、`test-runtime` **23/23**、
  `test-ssh` **17/17**（缺依赖时 16 PASS + 1 SKIP）、`test-build-script` **6/6**、
  build `--selftest` **12/12**、`selftest-host` **49/49**、`remote/selftest` **72/72**、
  `test-ssh-parallel` **13/13**、flash dd parse **9/9**；GUI launcher **37/37**、
  `probe` **30 PASS / 0 FAIL**、`shell-probe` **226 项全 PASS**；`VERIFY_PROFILE=nura
  verify-recovery.sh --skip-device --image <image>` = **PASS=14 WARN=0 FAIL=0 SKIP=1**
  （需原始备份存在；缺备份时 `backup-exists` FAIL）。
- **剩余限制**：P2-1 GUI `reboot=1` 设备端短暂状态/无 host C 单测（R30 未改 GUI 源码/
  二进制）；P2-7 行协议 `|` 转义需 GUI 侧对称解析；`netrec_misc_dev` 末尾 fallback 仅
  4 MiB 校验（唯一性语义见 wifi-gui §4.5/§8.14）；WPA3 未经真机 AP 验证（experimental）；
  host fixtures 只验证命令序列，不等同真机固件验证。

### 13.4 恢复 / 回退指引

- **换网失败/回默认**：删 `/cache/nura-wifi.conf`（及 `.bad`）后重启，或
  `netrec-ctl.sh wifi-disconnect`（会写 BCB + 删 profile + 重启）；下次启动回
  `/etc/netrec/wpa_supplicant.conf` 的开放 SSID（2.4G 优先）。
- **saved profile 坏了**：启动流程自动隔离为 `.bad` 并写 `boot-recovery` BCB + 重启，下次
  开机按默认配置只关联一次；若 BCB/重启失败则继续 60 s 重试 / 180 s 回 Android。日志看
  `/cache/nura-netrec.log`（`wifi: saved profile FAILED`、`quarantined bad saved profile`、
  `boot-recovery BCB + reboot`）与 `/cache/nura-wifi.log`。
- **recovery 失联**：180 s 监督或 240 s watchdog 清 misc BCB → `reboot -f` 回 Android；
  也可长按电源 10 s。回到 Android 后从 `/cache/nura-*.log` 取日志。
- **刷回原 recovery**：`$HOME/mi6-backup/partitions/recovery.img`（stock 备份
  md5 `<stock-recovery-md5>`）经 `flash-recovery.sh`/手动 dd 回写；boot 分区始终不动。
- **不要在运行中** `killall wpa_supplicant`、`wpa_cli select_network`/`enable_network` 或
  `ip link set wlan0 down`（会崩 WCN3990 固件）；需要负向测试 180 s 回退时优先关闭 AP 或
  移出信号范围（仅人为 killall 测试会触发预期固件崩溃，用于验证 fallback）。

---

## 14. R32（2026-12-19）：GUI v3、Web 控制台与真机容量/时钟修正

R32 在 R30 基础上集成设备端 GUI v3 与 PC Web 控制台（规格见 [docs/gui-v3.md](gui-v3.md)）。镜像
新增/变更：

- **`/init`（`tools/nura/init`）**：
  - 联网确认后在后台 best-effort 同步时间（`ntp.aliyun.com` / `pool.ntp.org`，各 6 s 超时；不阻塞
    启动；离线/不可达只记日志）。主内核无 RTC，否则时钟停留在 1970，备份文件名/界面时间错误。
  - 在 `/images` 挂载独立 **4 GiB tmpfs**（`size=4G,mode=755`，重启清空；失败回退 rootfs 并记
    WARN）。`/cache` 仅 256 MiB、rootfs 约 2.75 GiB，均无法容纳 system 级别临时镜像。
  - `stage 9` 启动 `netrec-web --port 8080 --root /usr/share/netrec-web
    --ctl /usr/share/netrec/netrec-ctl.sh --log /tmp/netrec-web.log`；supervision 循环在进程消失时
    自动重启；与 R30 的 60 s / 180 s 网络监督和 240 s watchdog 并行，不阻塞启动。
- **`tools/build-nura-recovery.sh`**：新增必需输入 `tools/nura/netrec-web-aarch64`（或
  `NETREC_WEB_BIN`）、`tools/nura/netrec-web/static/`（或 `NETREC_WEB_STATIC_DIR`）、
  `tools/nura/netrec-gui`（或 `NETREC_GUI_BIN`）；安装 `/usr/bin/netrec-web`、
  `/usr/share/netrec-web/` 与 `/usr/bin/netrec-gui`；构建报告 JSON 增加
  `web` 区块（binary/sha256/source/static files/bytes/port）。
- **动态分区解析与真实容量（ctl）**：`/dev/disk/by-partlabel` 在真机上不含 boot/recovery/system，
  且重启后 LUN 字母会变化；`part_dev_resolve` 改为依次尝试覆盖/配置、by-partlabel、by-name、
  bootdevice/by-name，最后按 sysfs `/sys/class/block/sd*/uevent` 的 **`PARTNAME`** 查找并映射到
  `/dev/<name>`，无法解析时拒绝操作（`no-partition`）。`status` 输出
  `part_{boot,recovery,system}_{dev,size}`；真机实测 boot/recovery **64 MiB**、system **5 GiB**。
  `file_size_bytes()` 使用 `stat -c %s` 快路径 + `wc -c` 兜底，替代大文件 `wc -c` 慢路径；`df`
  4 GiB 计算改用浮点/`printf "%.0f"` 避免 32 位截断。
- **Web API `/api/status.partitions`**：提供 `{boot,recovery,system}` 的真实 `{size,dev}`，驱动 Web
  目标磁贴与备份行显示真机容量；`storage.ram_free = min(MemAvailable, /images 可用空间)`；
  `dest=ram` 上传同时校验可用内存与 `/images` tmpfs 容量并预留 256 MiB（不足 409 `no-memory`）。
  完整 5 GiB raw system 镜像不能经 Web/RAM 暂存后刷写（上传上限 4 GiB），system 流式备份直接写向
  PC、不受此限。
- **GUI v3（`gui/`）与 `netrec-web`（`tools/nura/netrec-web/`）**：设备端 1080×1920 扁平 Metro、
  首页 + 4 二级页、深/浅色、中/英、全部可点击控件 ≥88×88（probe 遍历 37 场景 575 目标 0 违规）；
  Web 端 1440×900（1024×768 可用）同源静态页 + HTTP API + HttpOnly PIN 会话；两端共享 ctl 操作锁；
  目标白名单 boot/recovery/system、正式刷写/恢复 `confirm=1`、system 另需 `danger_ack=1`（勾选 +
  长按 2 s）、写后回读 md5 校验、system 备份仅 stream-only；boot/recovery 写前默认快照；boot/recovery
  镜像校验 bootimg 头。GUI 顶栏状态胶囊在任意页面显示锁占用方；Web 在设备端锁定期间进入锁定视图。
  Wi-Fi 保持 R30 规则（不同 SSID/断开 = 保存 profile + BCB + 重启）；Web 端在发请求**之前**先显示
  “正在重启设备…”遮罩，设备回来后自动跳登录页。
- **镜像（构建产物，不随公开仓库发布）**：`18,817,024 B`（17.95 MiB），version `r32-gui-v3`，
  md5 `c5a5e36a0a942758188445a78ce13dbc`，sha256
  `fa737144d1c7a094bf7f06015105fd798c18d7865e8c17d660121e1a349210ec`；内嵌 GUI `2,891,432 B`、
  `netrec-web` `1,046,112 B`、静态资源 20 文件 `415,692 B`。
- **host 测试（R32 公开仓库实跑）**：`test-ctl-v3.sh` **433/433**、`test-ctl-flash.sh` **71/71**、
  `test-ctl-misc.sh` **26/26**、`test-wifi.sh` **33/33**、`test-ssh.sh` **16 passed + 1 skipped**
  （依赖齐全时 17/17）、`test-build-script.sh` **8/8**、`test-runtime.sh` **23/23**（隔离运行）、
  `netrec-web/tests/test-web.sh` **352/352**；GUI host（需 vendor/SDL2，未随公开仓库提供）：
  launcher **37/37**、probe **171 PASS / 0 FAIL（575 目标 0 违规）**、shell-probe **293 PASS/ok**、
  ctl-test **26 + 71**；`selftest-host.sh` 对 R32 镜像 **53/53**；`verify-recovery.sh --skip-device`
  **PASS=14 WARN=0 FAIL=0 SKIP=1**。
- **真机验收摘要**：最终镜像启动后 `/images` 4 GiB tmpfs 自动挂载、NTP 同步成功、GUI/Web/dropbear/wpa
  均启动；Web 全流程（上传/刷写/危险确认/试运行取消/备份/流式 system 5 GiB 与设备 md5 一致/恢复/
  日志/设置/锁/主题语言/1024 布局）通过；Wi-Fi 2.4G↔5G 双向切换（遮罩即时显示、新连接码、自动重登、
  无固件崩溃）、坏 profile 隔离、3 GiB RAM 上传、GUI 与 Web 锁状态同步；真实刷写仅执行 recovery，
  boot/system 只验证门控、试运行、取消与互斥，未写 userdata/Android。
- **限制**：仅 HTTP 局域网明文（无 TLS）、每响应 `Connection: close`、不支持 chunked 上传；流式
  备份 token 一次性 300 秒、不支持断点续传；离线启动时钟仍停留在内核默认值；`favicon.ico` 404；
  Web/GUI 实现截图与 aarch64 二进制不随公开仓库发布。
