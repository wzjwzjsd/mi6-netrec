# R2 调研：sagit 网络 Recovery 集成方案（镜像来源 / ramdisk 注入 / 体积核算 / 回滚）

- 日期：2026-12-12
- 设备：Xiaomi Mi 6（**sagit**，msm8998 / SD835），MIUI 10.3.1.0（Android 8.0），内核 `4.4.78-perf-g075c3f9`
- 状态：**调研结论 + 可执行流水线，尚未在设备上实测启动**（所有设备操作必须按 §10 的写入/回滚流程执行）
- 关联产物：`artifacts/unpack/`（stock recovery/boot 解包）、`artifacts/unpack_twrp/`（TWRP 3.7.0 解包）、`artifacts/bin/`、`artifacts/firmware/`、`artifacts/wifi-etc/`
- 原始记录（命令、输出、md5 全表）：`recon/r2-notes.md`

---

## 0. 结论摘要（TL;DR）

1. **主线方案 = hybrid**：**stock recovery 内核**（`4.4.78-perf-g075c3f9`，与厂商 `qca_cld3_wlan.ko` 的 vermagic 完全一致）+ **TWRP 3.7.0 官方 ramdisk**（注入 init 脚本）。
   - 实测构建结果：`35,573,760 B`，md5 `698ac4836bb140882d01fad84d0dfdef`，分区余量 **30.07 MiB**（分区 64 MiB）。
   - 原因：TWRP 官方 3.7.0 镜像里的内核是 `4.4.78-perf+`（`mich@michbox`），与 stock `wlan.ko` 的 vermagic `4.4.78-perf-g075c3f9` 不匹配，不能 insmod；换 stock 内核即可复用原厂签名模块（Xiaomi defconfig 里 `MODULE_SIG_FORCE=y`，只有 stock 内核能通过 stock 模块签名，见 §2.4）。
2. **注入策略两档**：
   - **A1 薄（首选先验证）**：ramdisk 只加 ` /sbin/netrec.sh ` + `init.recovery.qcom.rc` 几行 patch（<20 KB）；运行时 `mount` stock 的 `/system` 与 `/firmware`，直接调用原厂 `wpa_supplicant` / `iw` / `cnss-daemon` / `tftp_server`。最终镜像 ≈ **35.58 MB**。
   - **A2 厚（自包含兜底）**：把 `wlan.ko`(6.98 MB) + `wpa_supplicant`(2.48 MB) + `iw` + `cnss-daemon` + `tftp_server` + 14 个依赖库塞进 ramdisk，压缩后约 +4.8 MB（gzip），镜像 ≈ **40.4 MB**，仍远小于 64 MB。
3. **adbd TCP 可行**：TWRP 3.7.0 的 `/sbin/adbd`（静态 aarch64）字符串里含 `service.adb.tcp.port` / `persist.adb.tcp.port`；AOSP 9 的 `adbd` 在 USB 初始化之后无条件读取该属性并 `setup_port()`（源码见 §7.1）。init 里 `setprop service.adb.tcp.port 5555` 即可让 `adb connect <手机IP>:5555` 生效，**与 USB 是否损坏无关**。
4. **固件不塞 ramdisk**：modem 分区（`/dev/block/sde41`，vfat，192 MB，by-name `modem`）里就是 `/firmware/image/wlanmdsp.mbn`(3,384,508 B) + `bdwlan.*`(19,152 B×12)。TWRP 的 `recovery.fstab` **本来就有** `/firmware → modem` 的挂载条目；且 `cnss-daemon` 的字符串里写死了 `/firmware/image/`，直接对上了。
5. **最关键的未证实项**：① stock 内核能否带动 TWRP 3.7.0 的 ramdisk/`/sbin/init`（A9 用户态，SELinux policy ver 30）；② 原厂 A8 版 `wpa_supplicant` + HIDL 库在 A9 TWRP 环境里的加载顺序；③ 本机 `wpa_supplicant` 是否有 `wpa_cli` 伴生。三条都有明确回退路径（§10、§5 方案 B）。
6. **与团队其它文档的分工**（避免重复/冲突）：
   - 固件链与 modem/PIL 启动：**以 `recon/r6-notes.md` 为准**（R6）；本文件 §8 只保留与 recovery 集成相关的挂载/时序要点。
   - 构建流水线（`tools/inject-netrec.py`/`bootimg.py`/`selftest.sh`）：**以 `docs/build-pipeline.md` 为准**（R4）；本文件 §2.5/§4 给的是等价手工版与决策依据。
   - recovery 内 WLAN 加载脚本（`tools/wifi-load-recovery.sh`）：**以 `docs/wifi-loading.md` 为准**（R3）；本文件 §8 与之对齐。
   - 刷写/回滚脚本（`tools/flash-recovery.sh`、`recover-orig.sh`）：**以 `docs/flash-rollback.md` 为准**；本文件 §10 是等价手工命令与校验值。
7. **⚠ 对 R4 流水线的一个关键提醒（源自 R6）**：modem 的 PIL 固件（`modem.mdt`/`mba.mbn`/`msadp`）在**内核 boot 早期**就被请求，`/firmware` 必须在 `on fs` 阶段（`on late-init` 之前）挂好，且要补 `/vendor/firmware/msadp` 软链；当前流水线把 `start netrec-wifi` 放在 `on late-init`，**对 modem 链已经太晚**——init 注入片段必须再加早挂载段（见 §4.2 与 §8.2）。

---

## 1. 镜像来源与校验（sagit ≠ 其他代号）

**设备辨识**：Mi 6 的 TWRP **唯一代号是 `sagit`**（twrp.me 设备页 `Code Name: sagit`）。同代号混淆项：`chiron` = Mi Mix 2、`polaris` = Mi Mix 2S、`dipper` = Mi 8、`jason` = 红米 Note 3——都不是本机，**镜像文件名里必须带 `sagit`**；刷入后也可用 `getprop ro.product.device`（应回 `sagit`）二次确认。

### 1.1 官方 TWRP（主选，已实测下载+校验通过）

| 项 | 值 |
|---|---|
| 文件名 | `twrp-3.7.0_9-0-sagit.img` |
| 版本/构建 | TWRP 3.7.0（`_9` = Android 9 基线），2022-10-06，maintainer Parth Bhatia (TheStrix)/Mauronofrio |
| 大小 | **33,452,032 B**（31.90 MiB） |
| md5 | **`808d7a9d1d992460ca1079ec91738c32`** |
| sha256 | **`d9e0432688f2bc2d81783c51bb3567d0ed29834d62533878444a3c8e24ef60cc`** |
| 官方 md5 页 | <https://dl.twrp.me/sagit/twrp-3.7.0_9-0-sagit.img.md5> |
| 官方 sha256 页 | <https://dl.twrp.me/sagit/twrp-3.7.0_9-0-sagit.img.sha256> |
| 设备页 | <https://twrp.me/xiaomi/xiaomimi6.html> |
| 版本目录 | <https://dl.twrp.me/sagit/> |

**下载方法（关键，直链会返回 HTML）**：dl.twrp.me 的 `.img` 直链需要「先访问 `.html` 页面拿 cookie + 带 Referer」；不带会返回 6,800 B 的下载页 HTML（`file` 显示 `HTML document`，容易误判）。可复现命令：

```bash
cd /tmp
# 1) 先取页面，拿 cookie；2) 带 UA/Referer/cookie 下载
curl -sL -c cj.txt -A 'Mozilla/5.0 (X11; Linux x86_64) Chrome/131' \
  'https://dl.twrp.me/sagit/twrp-3.7.0_9-0-sagit.img.html' -o twrp.html
curl -L -b cj.txt -A 'Mozilla/5.0 (X11; Linux x86_64) Chrome/131' \
  -e 'https://dl.twrp.me/sagit/twrp-3.7.0_9-0-sagit.img.html' \
  -C - -o twrp-3.7.0_9-0-sagit.img \
  'https://dl.twrp.me/sagit/twrp-3.7.0_9-0-sagit.img'
# 校验（必须与官方值一致）
ls -l twrp-3.7.0_9-0-sagit.img            # 期望 33452032
md5sum    twrp-3.7.0_9-0-sagit.img        # 期望 808d7a9d1d992460ca1079ec91738c32
sha256sum twrp-3.7.0_9-0-sagit.img        # 期望 d9e0432688f2bc2d81783c51bb3567d0ed29834d62533878444a3c8e24ef60cc
```

> 实测备注：本机经 dl.twrp.me 下载被**限速到 ~6–10 KB/s**（260 s 只下到 1.5 MB），用 `-C -` 断点续传可续；lead 已成功下完并校验一致，产物在 `artifacts/twrp-3.7.0_9-0-sagit.img`。若官方站再被墙/限速：优先等官方源续传（镜像站 `https://eu.dl.twrp.me/sagit/...` 同文件 200/`text/plain`，但同样受速），**不要**改用来源不明的第三方包。
> 另：twrp.me 页面明确要求不要热链/镜像其文件（<https://twrp.me/terms/termsofservice.html>），文档只给官方页面 URL 与 md5，脚本下载请走上面的 `.html` 流程。

### 1.2 备选：其他 sagit 恢复镜像（全部核对过代号/大小，含 md5）

| 来源 | 文件名 | 大小 | md5 | 说明 |
|---|---|---|---|---|
| OrangeFox 官方 API（sagit，`archived`） | `OrangeFox-sagit-stable@R10.0.zip` | 44,324,453 | `582ed341b6d222e082be65aaee616075` | TWRP 3.3.1 基线；zip 内 `recovery.img` **33,333,248 B, md5 `945d4c14c7eba0bc889d5939450958a3`**（本地已解出并校验） |
| GitHub `xiaomi-msm8998/twrp_device_xiaomi_sagit` Releases | `twrp-3.3.1-sagit-20191204.img` | 31,809,536（asset 元数据） | 未校验（本机下载被限速，只拿到 2.5 MB） | 非官方构建；同一 repo 还有 `twrp-3.3.1-0-sagit-arian*.img`（30.9 MB） |
| （参考）LineageOS 官方 saga? 无 | — | — | — | lineage recovery 只有官方 lineage 构建可用，不作为 TWRP 替代 |

- OrangeFox 下载（实测 ~460 KB/s，比 twrp.me 快）：<https://dl.orangefox.download/5e5adb02581a884ee4375007>（release 页 <https://orangefox.download/release/5e5adb02581a884ee4375007>，设备页 <https://orangefox.download/device/5e5fd988b64ceb812d16a6b4>）。注意这个 URL 返回的是 **ZIP**，不是 img：

```bash
curl -L --max-time 240 -o OrangeFox-sagit-R10.0.zip \
  'https://dl.orangefox.download/5e5adb02581a884ee4375007'   # md5 应为 582ed341b6d222e082be65aaee616075
python3 - <<'PY'
import zipfile,hashlib
z=zipfile.ZipFile('OrangeFox-sagit-R10.0.zip'); d=z.read('recovery.img')
print(len(d), hashlib.md5(d).hexdigest())   # 33333248 945d4c14c7eba0bc889d5939450958a3
open('OrangeFox-R10.0-recovery.img','wb').write(d)
PY
```

- 备选镜像若要当 base：**必须先按 §2 复核内核 vermagic/版本**（R10.0 内核未核实，**未证实**其是否 `4.4.78-perf+`）；且 R10.0 基线是 TWRP 3.3.1，功能/加密支持弱于 3.7.0。
- 本地 stock 原始 recovery 备份：`$HOME/mi6-backup/partitions/recovery.img`，**整分区 67,108,864 B，md5 `<stock-recovery-md5>`**（lead 实测设备回读一致，可作回滚基准）。镜像本体（前 23,916,544 B）md5 `<stock-recovery-image-md5>`。

**切勿**：不要刷任何其它机型的 recovery（chiron/mi8/…）；不要只按文件名判断，务必比对 md5 与设备页代号。

---

## 2. bootimg 结构与解包/重打包（含 hybrid 构建与校验）

### 2.1 头格式（sagit 是 boot image v0，无 dtb/second）

两个镜像（stock recovery、TWRP 3.7.0）头部实测：

| 字段 | stock recovery（MIUI 10.3.1.0） | TWRP 3.7.0_9-0-sagit |
|---|---|---|
| magic | `ANDROID!`（v0，header 1632 B） | 同 |
| kernel_size | 16,682,232（gzip `Image.gz`） | 14,558,571（gzip） |
| kernel_addr | 0x00008000 | 0x00008000 |
| ramdisk_size | 7,226,374（gzip cpio） | 18,886,315（gzip cpio） |
| ramdisk_addr | 0x01000000 | 0x01000000 |
| tags_addr / pagesize | 0x00000100 / 4096 | 同 |
| second / dtb | 0 / 无 | 0 / 无 |
| **占用** | `4096 + ceil(k/4096)*4096 + ceil(r/4096)*4096` = **23,916,544** | **33,452,032** |

布局公式（本文所有体积计算都用它）：

```
image_size = 4096 + align4096(kernel_size) + align4096(ramdisk_size)
# stock recovery: 4096 + 16,683,008 + 7,229,440 = 23,916,544
# TWRP 3.7.0    : 4096 + 14,561,280 + 18,886,656 = 33,452,032（实测文件大小完全吻合）
```

### 2.2 解包（本机工具链，均已实测）

- 主机有 `/usr/bin/mkbootimg`（可直接用，功能足够重建 v0，见 §2.5 往返验证）；**没有** `unpackbootimg` / `magiskboot`。
- 项目内自带 py 工具：`tools/bootimg.py`（lead 写的，支持 `info / unpack / repack`，见 `$HOME/mi6-netrec/tools/bootimg.py`）；简单解包也可用一段 python：

```bash
# 方式 A：项目工具（推荐）
python3 tools/bootimg.py info   artifacts/twrp-3.7.0_9-0-sagit.img
python3 tools/bootimg.py unpack artifacts/twrp-3.7.0_9-0-sagit.img -o /tmp/twrp_unpack
# 方式 B：最小 python 解析（仅拆 kernel/ramdisk 两段）
python3 - <<'PY'
import struct, math, sys
p='artifacts/twrp-3.7.0_9-0-sagit.img'; out='/tmp/parts'
import os; os.makedirs(out, exist_ok=True)
d=open(p,'rb').read()
ks,ka,rs,ra,ss,sa,ta,ps,hv=struct.unpack('<9I', d[8:44])
koff=ps; roff=ps+math.ceil(ks/ps)*ps
open(f'{out}/kernel.bin','wb').write(d[koff:koff+ks])
open(f'{out}/ramdisk.bin','wb').write(d[roff:roff+rs])
print('ks',ks,'rs',rs,'pagesize',ps,'kernel_off',koff,'ramdisk_off',roff)
PY
```

- ramdisk 解开（gzip + cpio newc）：

```bash
mkdir -p /tmp/rd && cd /tmp/rd
gzip -dc /tmp/parts/ramdisk.bin | cpio -idmu --quiet     # TWRP ramdisk 解出 57.4 MB
# 反向打包（务必 root:root、保留符号链接；-R 0:0 需要 GNU cpio，本机有）
(cd /tmp/rd && find . -print0 | cpio --null -o -H newc -R 0:0 --quiet) | gzip -9 > /tmp/ramdisk-new.gz
```

- stock 侧同样命令（`artifacts/unpack/recovery_kernel.gz` / `recovery_ramdisk.bin` 已由 lead 拆好）。

### 2.3 内核身份校验（确认是 stock 4.4.78-perf-g075c3f9）

```bash
# stock recovery 内核
gzip -dc artifacts/unpack/recovery_kernel.gz > /tmp/sk.img
ls -l /tmp/sk.img                    # 31,600,432 B
md5sum /tmp/sk.img                   # b2d1ead663095ac33e9660cc6feb63cb
strings /tmp/sk.img | grep -m1 'Linux version 4.4.78'
# → Linux version 4.4.78-perf-g075c3f9 (builder@c3-miui-ota-bd112.bj) ... #1 SMP PREEMPT Thu Mar 28 00:30:15 CST 2019
strings /tmp/sk.img | grep -m1 '4.4.78-perf-g075c3f9 SMP'   # vermagic 行
# → 4.4.78-perf-g075c3f9 SMP preempt mod_unload modversions aarch64

# TWRP 3.7.0 内核（对照）
gzip -dc artifacts/unpack_twrp/kernel.bin > /tmp/tk.img
strings /tmp/tk.img | grep -m1 'Linux version 4.4.78'
# → Linux version 4.4.78-perf+ (mich@michbox) ... Wed Sep 19 17:20:20 CEST 2018
strings /tmp/tk.img | grep -m1 '^4.4.78'   # → 4.4.78-perf+ SMP preempt mod_unload modversions aarch64
```

| 校验对象 | 大小 | md5 |
|---|---|---|
| stock recovery kernel（gzip 体） | 16,682,232 | `d9643201651166361e8b4acb8d82c9cf` |
| stock recovery kernel 解压 `Image` | 31,600,432 | `b2d1ead663095ac33e9660cc6feb63cb` |
| stock recovery ramdisk（gzip 体） | 7,226,374 | `52356ee5930c4081d12d147e7ac840c1` |
| stock boot ramdisk（gzip 体） | 2,468,448 | `bda4e15efefff85040ab756d59d4556a` |
| TWRP kernel（gzip 体） | 14,558,571 | `c1c1298ba15105b638cacd6a83d14a74` |
| TWRP kernel 解压 `Image` | 39,501,648 | `f22e0cb6d08ea399197ad4c89c23a1c9` |
| TWRP ramdisk（gzip 体） | 18,886,315 | `e3119289e05e2f22f4b9d90745e06495` |

`wlan.ko` 期望 vermagic（`artifacts/qca_cld3_wlan.ko`，6,980,286 B，md5 `d02b082fce637c652c97d151aefe721e`）：

```
vermagic: 4.4.78-perf-g075c3f9 SMP preempt mod_unload modversions aarch64
```

### 2.4 为什么必须 hybrid（不能直接用 TWRP 内核加载 stock 模块）

- TWRP 内核 vermagic = **`4.4.78-perf+`**；stock `wlan.ko` = **`4.4.78-perf-g075c3f9`** → insmod 会因 vermagic 不符失败（除非内核开 `CONFIG_MODULE_FORCE_LOAD`；**未证实**其开启，按不兼容处理）。
- 模块签名：**R3 已从 Xiaomi 公开的 `sagit_user_defconfig` 读到 `CONFIG_MODULE_SIG=y` + `CONFIG_MODULE_SIG_FORCE=y` + `CONFIG_MODVERSIONS=y`**，stock 模块带 stock build key 的 PKCS#7 签名 → **只有「stock 内核 + 原样 stock 模块」这一组合能过**（自编模块/换个内核都过不了）。
  - 本机 `strings Image` 里只见 `module verification failed: ... tainting kernel`、未见 `Loading of unsigned module is rejected`，但这**不能反证** `SIG_FORCE` 关闭（字符串可能被裁掉/内联，R3 已纠正 v1 的该推断），**以 defconfig 为准**。
  - 结论不变：kernel 必须用 stock；module 必须原样（不要改字节/重签名）。
- 另一条路（Plan C）：按 TWRP 内核源码重编 `wlan.ko`（R1 的 M1 任务），成功后可直接用纯官方 TWRP 镜像，无需 hybrid——但会撞 `SIG_FORCE`（自编签名不被 stock 内核信任）；除非**改 TWRP 内核 config 关掉 `MODULE_SIG_FORCE`** 再自编模块，成本更高、风险更大。

### 2.5 hybrid 构建（已实测，产物确定可复现）

```bash
cd $HOME/mi6-netrec
mkbootimg \
  --kernel  artifacts/unpack/recovery_kernel.gz \
  --ramdisk artifacts/unpack_twrp/ramdisk.bin \
  --base 0x0 --kernel_offset 0x00008000 --ramdisk_offset 0x01000000 \
  --second_offset 0x0 --tags_offset 0x00000100 \
  --pagesize 4096 --header_version 0 \
  --cmdline 'androidboot.console=ttyMSM0 androidboot.hardware=qcom user_debug=31 msm_rtb.filter=0x37 ehci-hcd.park=3 service_locator.enable=1 swiotlb=2048 androidboot.usbcontroller=a800000.dwc3 androidboot.configfs=true firmware_class.path=/vendor/firmware_mnt/image loop.max_part=7 androidboot.selinux=permissive buildvariant=eng' \
  -o artifacts/stage/hybrid-base.img
```

实测结果（2026-12-12，本机）：
- 大小 **35,573,760 B** = 4096 + 16,683,008 + 18,886,656
- md5 **`698ac4836bb140882d01fad84d0dfdef`**
- 头部：`kernel_size=16682232 ramdisk_size=18886315 pagesize=4096 header_version=0`
- 区域校验（必须做）：
  ```bash
  python3 - <<'PY'
  import hashlib
  d=open('/tmp/hybrid-base.img','rb').read()
  print('size',len(d),'md5',hashlib.md5(d).hexdigest())
  print('kernel  md5',hashlib.md5(d[4096:4096+16682232]).hexdigest())          # 应=d9643201651166361e8b4acb8d82c9cf
  print('ramdisk md5',hashlib.md5(d[16687104:16687104+18886315]).hexdigest())  # 应=e3119289e05e2f22f4b9d90745e06495
  PY
  ```

**工具链等价性验证**（证明 mkbootimg 重建无损）：用 TWRP 自己的 kernel+ramdisk 重打包 → 大小逐字节一致 `33,452,032`，仅 25 字节差异（`name[16]`、`id[8]`、`second_addr`；启动无关，`id` 不参与校验）：

```bash
mkbootimg --kernel artifacts/unpack_twrp/kernel.bin --ramdisk artifacts/unpack_twrp/ramdisk.bin \
  --base 0x0 --kernel_offset 0x8000 --ramdisk_offset 0x1000000 --second_offset 0x0 \
  --tags_offset 0x100 --pagesize 4096 --header_version 0 --cmdline '<TWRP cmdline 原样>' \
  -o /tmp/repack_twrp.img
cmp -l /tmp/repack_twrp.img artifacts/twrp-3.7.0_9-0-sagit.img | wc -l   # → 25
```

> 说明：`mkbootimg` 不写 `name` 字段；若要求逐字节一致，可在重打包后把原镜像的 `name`/`id` 用 `dd` 回填，但**无必要**。

---

## 3. TWRP 3.7.0 ramdisk 结构与关键事实

解包目录：`artifacts/unpack_twrp/rd/`；总 cpio **57,466,112 B → gzip 18,886,315 B**（压缩比 3.04）。目录体积（`du -sb`）：

| 目录/文件 | 大小 (B) | 说明 |
|---|---|---|
| `sbin/` | 38,152,377 | 177 个 toybox applet 软链 + 库 + 主程序 |
| `twres/` + `res/` | 6,053,482 + 14,694 | 主题/字体/语言（`TW_THEME=portrait_hdpi`） |
| `vendor/lib64/` | 5,676,673 | TWRP 自带的 keystore/keymaster HIDL 库（**`/vendor` 是 ramdisk 里的真目录**） |
| `etc/` | 2,911,209 | `recovery.fstab`(1,352 B)、`mke2fs.conf`、`python/` 等 |
| `system/` | 504,182 | `system/usr/...` |
| `init` | 2,146,400 | AOSP init（A9） |
| `sepolicy` | 387,957 | A9 policy（ver 30） |
| `file_contexts.bin` | 674,825 | sepolicy 上下文 |
| `prop.default` | 3,192 | 见下 |
| 合计 | **57.4 MB** | |

关键二进制与工具（都在 `/sbin`，均可直接用）：
- `init` 2,146,400；`recovery` 935,208；`adbd` **1,760,744（statically linked aarch64, `adb service is not available. Falling back to TCP socket.`）**
- `toybox` 473,904（**软链 applet 176 个**，含 `ifconfig/insmod/lsmod/rmmod/setprop/getprop/start/stop/sleep/sync/dd/cpio/mount/umount/route/nc/awk/grep/md5sum/tail` 等）；另有 `toolbox` 135,088（`getprop` 指向它）
- `bash` 902,896、`sh` 335,640（mksh）、`hwservicemanager` 136,584、`servicemanager` 68,824、`keystore` 等
- **没有**：`ip`、`udhcpc`、`dhcpcd`、`wpa_supplicant`、`wpa_cli`、`iw`、`cnss-daemon`、`tftp_server`、`startnet`
- `nc`、`telnet`、`ftpput/ftpget`、`nano` 都在（网络调试方便）

`init.rc`（原文要点）：
```
import /init.recovery.logd.rc
import /init.recovery.ldconfig.rc
import /init.recovery.mksh.rc
import /init.recovery.nano.rc
import /init.recovery.usb.rc
import /init.recovery.service.rc
import /init.recovery.vold_decrypt.rc
import /init.recovery.${ro.hardware}.rc        # ← ro.hardware=qcom → init.recovery.qcom.rc
...
on init
    export PATH /sbin:/system/bin
    mount tmpfs tmpfs /tmp                     # ← /tmp 是 tmpfs
on fs
    mount functionfs adb /dev/usb-ffs/adb uid=2000,gid=2000
on boot
    ifup lo
    class_start default
service adbd /sbin/adbd --root_seclabel=u:r:su:s0 --device_banner=recovery
    disabled
    socket adbd stream 660 system system
    seclabel u:r:adbd:s0
on property:ro.debuggable=1
    setprop service.adb.root 1
on property:service.adb.root=1
    restart adbd
```

`init.recovery.qcom.rc`（原文要点）：
```
on early-init
    mkdir /firmware 0771 system system
on fs
    wait /dev/block/platform/soc/1da4000.ufshc
    symlink /dev/block/platform/soc/1da4000.ufshc /dev/block/bootdevice     # ← by-name 路径可用
on boot
    setprop sys.usb.config mtp,adb
    setprop sys.usb.config adb                 # ← 触发 init.recovery.usb.rc 的 `start adbd`
# 另有 sbinqseecomd/hwservicemanager/servicemanager/keystore/gatekeeper/keymaster 服务定义
```

`init.recovery.usb.rc`：`on property:sys.usb.config=adb → start adbd`；configfs gadget 全套（USB 坏也不影响，见 §7.1）。

`etc/recovery.fstab`（**关键：自带 `/firmware` → modem 分区**）：
```
/boot      emmc  /dev/block/bootdevice/by-name/boot
/cache     ext4  /dev/block/bootdevice/by-name/cache
/recovery  emmc  /dev/block/bootdevice/by-name/recovery      flags=backup=1
/system    ext4  /dev/block/bootdevice/by-name/system
/data      ext4  /dev/block/bootdevice/by-name/userdata
/firmware  vfat  /dev/block/bootdevice/by-name/modem         flags=display="Firmware";mounttodecrypt;fsflags=ro
/misc      emmc  /dev/block/bootdevice/by-name/misc
/efs1 /efs2 /efsc /efsg  ← modemst1/modemst2/fsc/fsg
/persist   ext4  /dev/block/bootdevice/by-name/persist
```
> 注意：`/system` 在 TWRP fstab 里存在，但 TWRP GUI 默认不主动挂；我们在脚本里手动 `mount -t ext4 -o ro`（§6）。

`prop.default`（原文要点）：
```
ro.secure=0
ro.debuggable=1
ro.build.type=eng
ro.build.tags=test-keys
ro.vndk.version=28
ro.vndk.lite=true
persist.sys.usb.config=adb
```
→ adbd 在 recovery 里默认以 root 运行（`--root_seclabel=u:r:su:s0`），无用户授权弹窗；`ro.adb.secure` 未设置（**未证实**首次 `adb connect` 是否要 key，recovery 一般免 key）。

---

## 4. 方案 A：hybrid（stock 内核 + TWRP 3.7.0 ramdisk）

### 4.1 注入点总览

> 规范布局以 `docs/build-pipeline.md` §3 为准（R4 流水线）：payload 放 `/sbin/netrec/{bin,lib/modules,etc}`，配置放 `/etc/netrec/wifi.conf`，脚本是 `/sbin/wifi-load-recovery.sh`，init 片段追加到 `/init.recovery.qcom.rc`。本节给等价的手工版（文件名换成 `netrec.sh` 只为叙述方便，落地时用 R4 的命名即可）。

| 注入点 | 路径 | 作用 |
|---|---|---|
| init 注入（早，`on fs`） | `/init.recovery.qcom.rc` 追加 | **R6 硬要求**：在 `on fs` 阶段挂 `/firmware`（modem vfat）并补 `/vendor/firmware/msadp` 软链，让内核 boot 早期 PIL 请求的 `modem.mdt/mba.mbn/msadp` 能被找到（`on late-init` 已太晚） |
| init 注入（属性） | 同文件 `on init` | `setprop service.adb.tcp.port 5555`（必须早于 adbd 首次启动） |
| init 注入（启动脚本） | 同文件追加 service | `service netrec /sbin/sh /sbin/netrec.sh` + `on late-init: start netrec`（与 R4 的 `netrec-wifi` 等价） |
| 启动脚本 | `/sbin/netrec.sh`（新增，`#!/sbin/sh`） | 挂分区、insmod、kickstart、起固件链守护进程、wpa_supplicant、静态 IP、兜底重启 adbd |
| 配置（A2 才需要打包） | `/etc/netrec/wifi.conf`（R4 约定）或 `/tmp/wpa.conf` 运行时生成 | SSID/PSK/IP；A1 可直接用 `/system/vendor/etc/wifi/` 原文件 |
| 模块（A1 运行时取 / A2 打包） | `/system/lib/modules/qca_cld3_wlan.ko`（A1）→ `/sbin/netrec/lib/modules/qca_cld3_wlan.ko`（A2/R4） | 驱动（vermagic 必须= stock 内核，字节不可改） |
| 固件 | **不打包**：`/firmware`（modem vfat）挂载即可 | `wlanmdsp.mbn` / `bdwlan.*` / `modem.mdt` / `mba.mbn` |

### 4.2 A1 薄方案（推荐先验证；镜像 ≈35.58 MB）

ramdisk 只增加 1 个脚本 + 改 1 个 rc 文件。**运行时依赖 `mount /system` 成功**（MIUI 10 的 /system 未损坏，正常可挂）。

`init.recovery.qcom.rc` patch（**早挂固件段是 R6 的硬要求，不能省**；`on init` 的属性段保证早于 adbd 启动）：

```diff
+# ---- netrec: modem 固件早挂载（PIL 在 kernel boot 早期就请求 modem.mdt/mba.mbn）----
+on fs
+    # 依赖 init.recovery.qcom.rc 既有 `symlink /dev/block/platform/soc/1da4000.ufshc /dev/block/bootdevice`
+    mount vfat /dev/block/bootdevice/by-name/modem /firmware ro
+    # stock 用法：msadp 段由 /vendor/firmware/msadp -> msadp 分区提供（TWRP 的 /vendor 是 ramdisk 真目录，可建）
+    mkdir /vendor/firmware 0755 root root
+    symlink /dev/block/bootdevice/by-name/msadp /vendor/firmware/msadp
+    # R6 提醒：TWRP fstab 把 /vendor 映射到 cust 分区；只要不让 TWRP 去挂 /vendor 就无影响
+
+# ---- netrec: Wi-Fi + adb over TCP ----
+on init
+    # adbd 在 sys.usb.config=adb 时启动；此属性必须先于它设置
+    setprop service.adb.tcp.port 5555
+
+service netrec /sbin/sh /sbin/netrec.sh
+    user root
+    group root
+    oneshot
+    seclabel u:r:recovery:s0
+
+on late-init
+    start netrec
```

> 关于 `on fs` 里 `mount vfat` 可能失败（ueventd 还没建好 by-name 节点）：R6 建议改用
> `mount vfat /dev/block/platform/soc/1da4000.ufshc/by-name/modem /firmware ro`，或先 `wait /dev/block/bootdevice/by-name/modem 5`。
> 若 `on fs` 里建 `/vendor` 子目录与 TWRP 冲突（TWRP 启动时若自动挂 cust 到 /vendor），退路是把挂载点换成
> 内核 cmdline 已带的 `firmware_class.path=/vendor/firmware_mnt/image`（在脚本里挂 modem 到该目录，见 §8.3）。


`/sbin/netrec.sh`（A1 版，可直接用；A2 只需改 `PAYLOAD_DIR` 与 insmod 路径）：

```sh
#!/sbin/sh
# netrec.sh — TWRP(sagit) 内拉起 WLAN 并开 adb TCP 5555
# 由 init.recovery.qcom.rc 的 `on late-init` 调起（见下）；日志 /cache/netrec.log
export PATH=/sbin:/system/bin:/system/xbin
mkdir -p /cache /tmp /tmp/wifi/sockets /tmp/wpa_sockets
mount -t ext4 -o rw /dev/block/bootdevice/by-name/cache /cache 2>/dev/null   # TWRP 可能已挂；日志要落盘
LOG=/cache/netrec.log; exec >>"$LOG" 2>&1
echo "=== netrec start $(date) ==="
set -x

# ======== 可改参数（本机路由器实测为开放网络，无 PSK，见 docs/decisions.md）========
STA_SSID='MyRouter-5G'        # 备用: MyRouter-2.4G
STATIC_IP='192.168.2.240'        # 已 ping 确认空闲；与 ROM 的 .183 区分开，便于辨认
NETMASK='255.255.255.0'
GATEWAY='192.168.2.1'
# ================================================================================

wait_for() { i=0; while [ ! -e "$1" ] && [ "$i" -lt "$2" ]; do sleep 1; i=$((i+1)); done; [ -e "$1" ]; }
logtail()  { echo "--- $1 ---"; dmesg | tail -n 40; }

# 1) modem 是否在线（第一前置条件；PIL 由内核 IPC Router SMD probe 触发，R6）
ls /sys/bus/msm_subsys/devices/ 2>/dev/null
for f in /sys/bus/msm_subsys/devices/modem*/state; do echo "$f: $(cat "$f" 2>/dev/null)"; done
dmesg | grep -iE 'pil|subsys|modem|mba|msadp' | tail -40

# 2) 分区（/firmware 理论上 init 的 on fs 已挂；这里兜底重复挂）
mkdir -p /system /firmware /vendor/firmware_mnt /persist
mount -t ext4 -o ro /dev/block/bootdevice/by-name/system  /system   || echo "WARN mount /system failed"
mount -t vfat -o ro /dev/block/bootdevice/by-name/modem   /firmware || echo "WARN mount /firmware failed"
mount -t vfat -o ro /dev/block/bootdevice/by-name/modem   /vendor/firmware_mnt 2>/dev/null
mount -t ext4 -o ro /dev/block/bootdevice/by-name/persist /persist 2>/dev/null   # tftp_server 的 server_info.txt / MAC
# tftp_server 期望的 RFS 树与 /readonly 前缀映射（R6）：/vendor/rfs -> /system/vendor/rfs
mkdir -p /vendor 2>/dev/null
ln -sfn /system/vendor/rfs /vendor/rfs 2>/dev/null
mkdir -p /readonly 2>/dev/null; ln -sfn /firmware /readonly/firmware 2>/dev/null
ln -sfn /dev/block/bootdevice/by-name/msadp /vendor/firmware/msadp 2>/dev/null
ls -l /firmware/image/wlanmdsp.mbn /firmware/image/bdwlan.bin 2>/dev/null
ls -l /system/lib/modules/qca_cld3_wlan.ko 2>/dev/null

# 3) stock 用户态依赖路径（A1 薄方案：挂 /system 后用原厂环境；ld.config 的 legacy 规则见 R6）
export LD_LIBRARY_PATH=/system/lib64:/system/vendor/lib64:/system/lib:/system/vendor/lib
mkdir -p /data/vendor/wifi /data/misc/wifi 2>/dev/null

# 4) WLAN 固件链守护进程（顺序/参数来自 stock /vendor/etc/init/hw/init.qcom.rc；
#    tftp_server 是 QMI-CSI 服务端，不是 UDP 69，服务名来自 /persist/rfs/shared/server_info.txt —— R6）
/system/vendor/bin/tftp_server &
sleep 1
/system/vendor/bin/cnss-daemon -n -l &
sleep 2
ps | grep -E 'tftp_server|cnss-daemon'

# 5) insmod（stock 模块 + stock 内核；MODULE_SIG_FORCE=y 也放行，因为同一 build 签名）
insmod /system/lib/modules/qca_cld3_wlan.ko
sleep 2
logtail insmod
grep -w wlan /proc/modules || echo "WARN wlan module not in /proc/modules"

# 6) kickstart（stock 由 HAL 做，recovery 手动补；三处都试，未在 recovery 实测）
echo 0 > /sys/module/wlan/parameters/con_mode 2>/dev/null
[ -w /sys/module/wlan/parameters/fwpath ] && echo /vendor/firmware > /sys/module/wlan/parameters/fwpath
[ -c /dev/wlan ] && echo ON > /dev/wlan
wait_for /sys/class/net/wlan0 25 || echo "WARN wlan0 not found"
ifconfig wlan0 up 2>/dev/null

# 7) wpa_supplicant：开放网络直接连（无 PSK；配置文件直连，不需要 wpa_cli）
cat > /tmp/wifi/wpa.conf <<EOF
ctrl_interface=/tmp/wifi/sockets
update_config=0
ap_scan=1
network={
    ssid="$STA_SSID"
    key_mgmt=NONE
    priority=1
}
EOF
/system/vendor/bin/hw/wpa_supplicant -iwlan0 -Dnl80211 \
    -c/tmp/wifi/wpa.conf -O/tmp/wifi/sockets -f /tmp/wpa.log &
sleep 1
# 最多等 45s 关联
i=0; while [ "$i" -lt 45 ]; do grep -q 'CTRL-EVENT-CONNECTED' /tmp/wpa.log 2>/dev/null && break; sleep 1; i=$((i+1)); done
tail -20 /tmp/wpa.log 2>/dev/null

# 8) 静态 IP（host 与手机同二层即可 adb connect；默认路由仅用于外网）
ifconfig wlan0 "$STATIC_IP" netmask "$NETMASK" up
route add default gw "$GATEWAY" dev wlan0 2>/dev/null || echo "WARN route add failed（不影响 host->adb，可用 toolbox route 兜底）"
ifconfig wlan0; route -n 2>/dev/null; iw dev wlan0 link 2>/dev/null

# 9) adbd 兜底（端口属性已在 init 设；这里确保 adbd 起来并监听）
setprop service.adb.tcp.port 5555
stop adbd 2>/dev/null; sleep 1; start adbd 2>/dev/null
netstat -ln 2>/dev/null | grep -E '5555' || echo "WARN 5555 not listening"
echo "=== netrec done $(date) ==="
```

> **落地实现以 `tools/wifi-load-recovery.sh`（R3）+ `docs/wifi-loading.md` §5 为准**；上面脚本是等价手工版，便于 review 每一步。
> A1 的备用连接法（若 stock `wpa_supplicant` 因 HIDL 依赖起不来）：用 `artifacts/bin/wpa_supplicant` 以显式 linker 方式跑（`/system/bin/linker64 /path/wpa_supplicant ...`，清掉 TWRP 的 `LD_CONFIG_FILE`），详见 `docs/wifi-loading.md` §4。
> `wpa_cli`：stock 的 `/system/bin` 与 `/vendor/bin` 均**未找到**（OPPO 专利里有；**未证实**是否藏在其它目录）→ 因此**用配置文件直连**，不依赖 wpa_cli。
> 另：本机路由器实测 Wi-Fi 是**开放网络**（`MyRouter-2.4G`/`5G`，`encryption=none`），无需 PSK，`key_mgmt=NONE` 即可（见 `docs/decisions.md` 补充）；静态 IP 用 `192.168.2.240`（已 ping 确认空闲），与 ROM 的 `.183` 区分。若要 DHCP 而非静态 IP：thin 方案可用 stock `/system/bin/ndc`，TWRP 无 `dhcpcd/udhcpc`；**推荐静态 IP**，少一个故障点。
> **⚠ 时序要点（R6）**：上面 init 片段的 `on fs` 段**必须存在**——modem 的 PIL 固件（`modem.mdt`/`mba.mbn`/`msadp`）在内核 boot 早期就被请求，只靠 `on late-init` 启动的脚本去挂 `/firmware` 已经太晚，会导致 modem 不在线、Wi-Fi 全链失败。

### 4.3 A2 厚方案（自包含；镜像 ≈40.4 MB）

> 正式布局按 R4 `docs/build-pipeline.md` §3 的约定：`/sbin/netrec/bin`（wpa_supplicant/iw）、`/sbin/netrec/lib/modules`（ko）、`/sbin/netrec/etc`（ini）、`/sbin/netrec/lib`（依赖 so）；下表是等价的逻辑文件清单（按需调整目标路径）。

ramdisk 增加（表内 md5 是 `artifacts/` 内已核对的源文件）：

| 目标路径（ramdisk 内） | 源 | 大小 (B) | md5 | gzip -9 后 (B) |
|---|---|---|---|---|
| `/lib/modules/qca_cld3_wlan.ko` | `artifacts/qca_cld3_wlan.ko` | 6,980,286 | `d02b082fce637c652c97d151aefe721e` | 1,879,584 |
| `/sbin/wpa_supplicant` | `artifacts/bin/wpa_supplicant` | 2,482,304 | `34654b60911d2a2897601ce508cd1ab6` | 1,082,295 |
| `/sbin/iw` | `artifacts/bin/iw` | 259,392 | `3570ab3f40c2bf7f06bf13e18826d063` | 105,319 |
| `/sbin/cnss-daemon` | `artifacts/bin/cnss-daemon` | 65,720 | `4f959487e2c1d910840fccec79b7d7e6` | 28,197 |
| `/sbin/tftp_server` | `/vendor/bin/tftp_server`（从 system.img 取） | 91,352 | `ce12b2f778def967493e95864e835232` | ~34,500 |
| `/etc/wifi/WCNSS_qcom_cfg.ini` | `artifacts/wifi-etc/` | 13,877 | `0ea2ee7e3efd106754f3ff944fc8dc07` | 5,536 |
| `/etc/wifi/wpa_supplicant_overlay.conf` 等 | `artifacts/wifi-etc/` | 62/394/43 | 见 recon | ~400 |
| 依赖库（`/sbin/` 或 `/vendor/lib64/`） | 见 §4.4 | 3,220,048（14 个） | 逐文件核对 | ≈1.6 MB |
| （可选）`wlanmdsp.mbn` | modem 分区 | 3,384,508 | `8b662a0045e8f9616f75168a8285df9c` | 1,681,391 |

**合计**：raw ≈ 9.9 MB（不含 wlanmdsp）→ gzip 增量 ≈ **4.8 MB**；A2 镜像 = 35,573,760 + align(4.8MB) ≈ **40.4 MB**，余量 ≈ 23.5 MiB。+wlanmdsp 也才 ≈ 42.1 MB。**完全放得下**（§5）。

A2 的 netrec.sh 与 A1 差异仅 3 处：`insmod /lib/modules/qca_cld3_wlan.ko`、二进制路径改 `/sbin/`、`LD_LIBRARY_PATH` 顺序按 §4.4。**不依赖 `mount /system` 成功**，是 /system 挂不上的主备方案。

### 4.4 A2 依赖库清单（stock wpa_supplicant / cnss-daemon 的 DT_NEEDED，逐库已定位）

`wpa_supplicant`（`readelf -d` 实测）需要 25 个库，其中 TWRP ramdisk **已自带**：`libc.so libcutils.so liblog.so libcrypto.so libssl.so libkeystore_binder.so libhidlbase.so libhidltransport.so libhwbinder.so libutils.so libc++.so libdl.so libm.so`。**需补的 12 个**（`/system/lib64` = VNDK，`/vendor/lib64` = QTI vendor）：

| 库 | 所在分区路径 | 大小 (B) |
|---|---|---|
| `android.hardware.wifi.supplicant@1.0.so` | `/system/lib64/`（VNDK） | 1,626,336 |
| `libnl.so` | `/system/lib64/` | 135,904 |
| `libqmi_cci.so` | `/vendor/lib64/` | 48,496 |
| `libqmiservices.so` | `/vendor/lib64/` | 141,104 |
| `libidl.so` | `/vendor/lib64/` | 19,008 |
| `libmdmdetect.so` | `/vendor/lib64/` | 14,992 |
| `libcert_parse.wpa_s.so` | `/vendor/lib64/` | 155,368 |
| `libkeystore-wifi-hidl.so` | `/vendor/lib64/` | 11,232 |
| `libkeystore-engine-wifi-hidl.so` | `/vendor/lib64/` | 15,584 |
| `vendor.qti.hardware.wifi.supplicant@1.0_vendor.so` | `/vendor/lib64/` | 763,000 |
| `libqmi_common_so.so` / `libcld80211.so` / `libperipheral_client.so`（cnss-daemon 用） | `/vendor/lib64/` | 6,576 / 14,976 / 69,376 |

> 抓取这些库最方便的方式：从备份 `system.img`（ext4，挂载为 `/system`）用 `debugfs -R 'dump <path> <out>'` 逐文件导出，或设备上临时 root 后 `adb pull /system/vendor/lib64/...`。
> **加载顺序/兼容性（先例支持，未在本机验证）**：A8 的 vendor 库放进 A9 TWRP ramdisk 时，有前人用「`LD_LIBRARY_PATH` 按 wifi-vndk → vendor → bundle → system 顺序 + 预载匹配的 `libc++`」解决——见 §8.2 Skyward-Galaxy 案例。若报 `cannot locate symbol`/`has text relocations`，优先调整该顺序。

---

## 5. 方案 B（回退）：stock recovery ramdisk + 注入

**适用**：方案 A 的 hybrid 起不来（黑屏/无限重启）→ 立刻 dd 回 stock recovery，然后改走 B。B 的 stock 内核 + stock ramdisk 是原厂组合，**启动成功率最高**。

stock recovery ramdisk（`artifacts/unpack/recovery_rd/`）现状：
- `sbin/`：`adbd` 1,748,808（**AOSP adbd，strings 含 `service.adb.tcp.port`/`persist.adb.tcp.port`**）、`recovery` 2,126,160、`charger` 1,385,376、`mke2fs_static`、`e2fsdroid_static`、`setlockstate`；`ueventd→init`、`watchdogd→init` 软链
- **没有 shell/toybox/busybox**（`/system` 是空目录、`vendor→/system/vendor` 软链）→ 需自备一个静态 shell 工具集
- `init.rc`：`import /init.recovery.${ro.hardware}.rc` + MIUI 追加 `init.recovery.hardware.rc`/`miui.factoryreset.rc`；定义 `service adbd ... disabled`；MIUI **注释掉了** `on property:ro.debuggable=1: start adbd`
- `init.recovery.qcom.rc` 只有 `write /sys/class/backlight/...`；`init.recovery.hardware.rc` 里注释着「调试时取消注释 start adbd」
- `etc/recovery.fstab`：只有 system/cache/cust/userdata/sdcard/boot/recovery/misc，**没有 modem/firmware**

B 方案注入：
1. 静态工具集：把 TWRP ramdisk 的 `sbin/toybox` + `sh` + `linker64` + `libc.so` 等（约 2 MB 压缩后 <1 MB）或一个 static busybox 放 `/sbin/`；
2. `init.rc`/`init.recovery.hardware.rc` 追加：
   ```
   on init
       setprop service.adb.tcp.port 5555
   on boot
       start adbd
       start netrec
   service netrec /sbin/sh /sbin/netrec.sh
       oneshot
   ```
   （stock 的 `service adbd` 是 `disabled`，需显式 `start adbd`；`--root_seclabel=u:r:su:s0` 已在）
3. `netrec.sh`：先挂 `/system`（ext4 ro）、`/cache`、modem→`/firmware`，其余命令同 A1（binary 全部走 `/system/...`，所以只需 shell/ifconfig/insmod 由静态工具提供）；
4. 体积：23,916,544 + ≈3 MB → **≈27 MB**，余量 37 MiB。

B 的代价：没有 TWRP 的 zip 刷机 UI/功能，只有 MIUI recovery；但「adb over Wi-Fi + root shell + dd/文件传输」的核心目标能达成（后续可再 adb push TWRP zip? 不行——MIUI recovery 无 TWRP 刷机；但可用 dd 直接写任意分区，或将来用 dd 刷回 A 的 hybrid 成品再验证）。**B 是保命通道，不是终点。**

---

## 6. 体积预算（64 MiB = 67,108,864 B 分区）

| 场景 | kernel | ramdisk(gz) | 镜像占用 | 占分区 | 余量 |
|---|---|---|---|---|---|
| stock recovery（现状，可回滚基线） | 16,682,232 | 7,226,374 | **23,916,544** | 35.6% | 43.1 MiB |
| TWRP 官方 3.7.0 | 14,558,571 | 18,886,315 | 33,452,032 | 49.8% | 32.1 MiB |
| **A：hybrid 基线（已验证构建）** | 16,682,232 | 18,886,315 | **35,573,760** | 53.0% | **30.07 MiB** |
| A1：hybrid + 薄脚本（脚本 <20 KB） | 16,682,232 | ≈18.90 MB | ≈35.59 MB | ≈53% | ≈30.0 MiB |
| A2：hybrid + 全 payload（gz 增量 ≈4.8 MB） | 16,682,232 | ≈23.7 MB | ≈40.4 MB | ≈60% | ≈23.5 MiB |
| A2 + wlanmdsp 也进 ramdisk（+1.68 MB gz） | 16,682,232 | ≈25.4 MB | ≈42.1 MB | ≈63% | ≈21.8 MiB |
| B：stock ramdisk + 静态工具 | 16,682,232 | ≈9.4 MB | ≈27 MB | ≈40% | ≈37 MiB |

**结论：体积不是风险**，任何组合都 <64 MiB，且现代 eMMC 写入几十 MB 无压力。真正风险在启动兼容性（§10）。

精简建议（若真的要省）：
- **固件不要进 ramdisk**（`wlanmdsp.mbn` 3.38 MB raw / 1.68 MB gz）——用 modem 分区挂载即可（TWRP 已支持）；
- `/system` 可挂时优先薄方案，省 4.8 MB；
- TWRP ramdisk 里可删的非必需项：`twres/languages` 其它语种、`me.twrp.twrpapp.apk`(12 KB)、`/vendor/lib64` 里不用的 keymaster/weaver 库（5.7 MB 区）——但**不建议**在首次验证时动，先跑通再加裁剪。
- 解压后 RAM 占用：TWRP cpio 57.4 MB + payload ≈ 67 MB，设备 6 GB RAM，无问题。

---

## 7. 网络与 adbd TCP

### 7.1 让 TWRP 的 adbd 监听 TCP 5555

证据链（三层）：
1. **二进制**：`strings artifacts/unpack_twrp/rd/sbin/adbd | grep -E 'service\.adb\.tcp\.port|persist\.adb\.tcp\.port'` → 两个属性都在；另有 `adb service is not available. Falling back to TCP socket.`、mDNS 相关串。adbd 为**静态链接**（`file` 显示 `statically linked`），不依赖 ramdisk 库。
2. **AOSP 源码**（Android 9 `system/core/adb/daemon/main.cpp` L206–225，<https://github.com/aosp-mirror/platform_system_core/blob/android-9.0.0_r1/adb/daemon/main.cpp#L206-L225>）：
   ```cpp
   // Listen on USB.
   usb_init();  ...
   std::string prop_port = android::base::GetProperty("service.adb.tcp.port", "");
   if (prop_port.empty()) prop_port = android::base::GetProperty("persist.adb.tcp.port", "");
   int port;
   if (sscanf(prop_port.c_str(), "%d", &port) == 1 && port > 0) {
       // Listen on TCP port specified by service.adb.tcp.port property.
       setup_port(port);
   }
   ```
   → **TCP 监听在 USB 初始化之后无条件执行**；USB 数据坏不影响 TCP 服务起监听。
3. **启动路径**：TWRP `init.rc` 定义 `service adbd ... disabled`；`init.recovery.qcom.rc` 的 `on boot` 里 `setprop sys.usb.config adb` → `init.recovery.usb.rc` 的 `on property:sys.usb.config=adb → start adbd`。所以「`service.adb.tcp.port` 必须在 adbd 首次启动前设置」→ 放在 `on init` 段。

可复现配置（二选一或都做）：
```
# /init.recovery.qcom.rc
on init
    setprop service.adb.tcp.port 5555
```
```sh
# 运行期（TWRP shell 里）
setprop service.adb.tcp.port 5555
stop adbd; sleep 1; start adbd
netstat -ln | grep 5555      # 应看到 0.0.0.0:5555 或 :::5555
```
host 侧：
```bash
adb connect 192.168.2.240:5555     # recovery 的静态 IP（§4.2）；ROM 里无线 adb 仍是 .183
adb devices -l                      # 应出现 192.168.2.240:5555  device
adb -s 192.168.2.240:5555 shell
```
> 注意：**recovery 阶段**用静态 IP `192.168.2.240`（与 ROM 的 `192.168.2.100` 区分，避免与系统里的 adb 抢同一地址）；两者同网段、host 都能连。若首次 `adb connect` 被 unauthorized（**未证实**在 TWRP 3.7.0 recovery 是否免 key），把 host 公钥 `~/.android/adbkey.pub` 内容放到 ramdisk 的 `/adb_keys`（或运行时 `adb push` 到 `/tmp` 后 `setprop` 指向；更简单是在方案 A 的 ramdisk 打一个 `/adb_keys`）。

### 7.2 IP 获取（recovery 内无 dhcp 客户端时的替代）

- **首选静态 IP**（§4.2 脚本第 7 步）：`ifconfig wlan0 192.168.2.100 netmask 255.255.255.0 up`。**host→手机 adb 只要二层可达，不需要默认网关**，所以 `route` 失败也不影响。
- 若确实需要外网（下载）：toybox `route` applet 在本 TWRP toybox 中**未确认存在**（`strings toybox | grep -cx route` = 0，但 `/sbin/route` 软链存在；调用会走 toybox applet 表，**待设备实测**）。替代：用 stock `/system/bin/ndc`（A1 已挂 /system 时可用）或 `toolbox route`（TWRP 自带 `toolbox` 二进制）。
- DHCP：TWRP ramdisk 无 `dhcpcd/udhcpc`；A1 可 `mount /system` 后用 `/system/bin/ndc` 或从 A2 里带 `dhcpcd`；**不建议**为首次验证引入 DHCP。

---

## 8. 固件与固件链（R1/R6 交界，当前认知）

### 8.1 固件位置与清单（modem 分区，vfat）

- 分区：`modem` = `/dev/block/sde41`，192 MiB（201,326,592 B），vfat，by-name 链接 `/dev/block/bootdevice/by-name/modem`。
- stock 挂载点：`/firmware`（**`cnss-daemon` 二进制 strings 里写死 `/firmware/image/`**）；另 `kernel cmdline firmware_class.path=/vendor/firmware_mnt/image`（TWRP cmdline 也带了，见 §2.1）。
- 关键文件（`/firmware/image/`，实测/核对）：

| 文件 | 大小 (B) | md5 |
|---|---|---|
| `wlanmdsp.mbn` | 3,384,508 | `8b662a0045e8f9616f75168a8285df9c` |
| `bdwlan.bin` | 19,152 | `84b36e8fa1b7394454a1c8a48e4f233f` |
| `bdwlan.{102,104,105,106,108,b04,b07,b09,b0a,b0b}` | 各 19,152 | 逐份同 bdwlan.bin 结构（BDF 变体） |

- 另外：`/vendor/firmware`（system 内）只有 GPU/DSP/BT 固件，**没有 WLAN 固件**；`cnss-daemon` 也会看 `/vendor/firmware/`。
- `WCNSS_qcom_cfg.ini`（13,877 B，md5 `0ea2ee7e3efd106754f3ff944fc8dc07`）在 `/system/vendor/etc/wifi/`，A1 直接可用。

### 8.2 固件链（已由 R6 大幅查清，详见 `recon/r6-notes.md` / `docs/modem-chain.md`）

| # | 动作 | 发起方 | 条件/证据 |
|---|---|---|---|
| A | **modem/MSS 启动** | **Linux 内核** IPC Router SMD probe 在 boot 早期 `subsystem_get("modem")` → 触发 PIL 加载 `modem.mdt`/`mba.mbn`/`msadp` | 不是 bootloader、不是 pm-service（pm-service 只是用户态 vote 旁路，🟡 本机是否必需未证实）。**PIL 固件请求发生在 init 之前**，`firmware_class` 会等 `/dev/.booting` 被删（TWRP init.rc 的 `on firmware_mounts_complete: rm /dev/.booting`）→ **`/firmware` 必须在 `on fs` 就挂好** |
| B | **WLAN 固件 `wlanmdsp.mbn`** | modem 固件内 TFTP 客户端 → host 用户态 `/vendor/bin/tftp_server` 读取 | RRQ 路径 `/readonly/firmware/image/wlanmdsp.mbn`；`/readonly` 不是新挂载点——**stock system.img 自带软链 `/vendor/rfs/msm/mpss/readonly/firmware -> /firmware`**（R6 已证实），所以 recovery 里需要 `/vendor/rfs` 这棵树（挂 `/system` 后 symlink 过来） |
| C | **BDF + MAC/cal** | `cnss-daemon -n -l`（QMI WLFW 客户端） | 读 `/firmware/image/bdwlan.bin`、`bdwlan.<变体>`、`bdf_*.bin`；需要 `/persist` 可读（`/persist/wlan_mac.bin`、`tftp_server` 的 `/persist/rfs/shared/server_info.txt`） |
| D | **驱动 + wlan0** | stock `qca_cld3_wlan.ko` + 手动 kickstart | `insmod` 后需 `con_mode=0` / `fwpath` / `/dev/wlan` 三处 kickstart（R3，未在 recovery 实测） |
| E | **联网** | `wpa_supplicant` → 静态 IP → adbd TCP | 见 §7 |

关键结论（推翻/修正旧说法，来自 R6）：
- ~~“bootloader 预加载 modem”~~ → **内核触发 PIL**；recovery 与 Android 同构，所以 recovery 里 modem 有机会在线（前提是 `/firmware` 早挂 + `msadp` 软链）。
- ~~“tftp_server 是 UDP 69 服务”~~ → **它是 QMI-CSI 服务端**，无 argv/无 UDP 端口；服务名来自 `/persist/rfs/shared/server_info.txt` 的 `TFTP_SERVER.1.0` 注册。
- ~~“需要手造 /readonly 软链”~~ → stock 的 `/vendor/rfs/msm/mpss/readonly/firmware -> /firmware` 已提供映射；recovery 里把 `/vendor/rfs → /system/vendor/rfs` 软链即可（§4.2 脚本第 2 步已含）。
- TWRP 的 `etc/recovery.fstab` 把 `/vendor` 映射到 **cust 分区**：只要 TWRP 不去挂 `/vendor` 就没事；若它自动挂了，改为用 cmdline 里的 `firmware_class.path=/vendor/firmware_mnt/image` 路径（把 modem 挂到 `/vendor/firmware_mnt`）。

### 8.3 recovery 内固件挂载（可执行，分「init 早期」和「脚本兜底」两段）

**① init 早期（必须放进 ramdisk 的 `init.recovery.qcom.rc`，打包时加）**：
```rc
on fs
    mount vfat ro /dev/block/bootdevice/by-name/modem /firmware
    mkdir /vendor/firmware 0755 root root
    symlink /dev/block/bootdevice/by-name/msadp /vendor/firmware/msadp
```
（若 `mount vfat` 报错：改 `mount vfat ro /dev/block/platform/soc/1da4000.ufshc/by-name/modem /firmware`，或先 `wait /dev/block/bootdevice/by-name/modem 5`。`/dev/.booting` 的放行由 TWRP 原 `on late-init` 里的 `firmware_mounts_complete` 完成，**不要**手动提前删。）

**② 脚本兜底（`netrec.sh`，晚于 init 也可，用于 B/C 阶段）**：
```sh
mkdir -p /vendor/firmware_mnt /persist /readonly
mount -t vfat -o ro /dev/block/bootdevice/by-name/modem /vendor/firmware_mnt 2>/dev/null
mount -t ext4 -o ro /dev/block/bootdevice/by-name/persist /persist 2>/dev/null
ln -sfn /system/vendor/rfs /vendor/rfs      # 给 tftp_server 的 /vendor/rfs/.../readonly/firmware 映射
ln -sfn /firmware /readonly/firmware        # 兜底：若 RRQ 真按 /readonly/... 解析
ln -sfn /dev/block/bootdevice/by-name/msadp /vendor/firmware/msadp
ls -l /firmware/image/wlanmdsp.mbn /firmware/image/bdwlan.bin
```
> 同一分区可多处 ro 挂载；**不建议**把 `wlanmdsp.mbn` 拷进 ramdisk（多占 1.68 MB 且无必要），固件永远从 modem 分区读。

---

## 9. 先例调研（可套用部分）

### 9.1 CN108770042B（OPPO 专利，2018）——流程最贴合
<https://patents.google.com/patent/CN108770042B/zh>（PDF <https://patentimages.storage.googleapis.com/a7/c5/2f/46e83f8122d735/CN108770042B.pdf>）

原文要点（说明书 [0044]–[0072]，步骤 302–310）：
- 步骤302：`mount` 确保 **system、vendor、persist** 分区挂载（系统分区异常时可能被卸载）；
- 步骤303：启动「加载 WLAN 固件所需的基础二进制服务」，`vendor/bin` 下：**Hwservice manager、`tftp_server&`、`cnss-daemon -n -l&`、`start netd&`**；
- 步骤304：`insmod /sbin/qca_cld3_wlan.ko`，启动 **`wpa_supplicant` + `wpa_cli`**；
- 步骤305/307：`wpa_cli scan` → `wpa_cli set_network` 连接；
- 步骤308/309：`dhcptool wlan0` 拿 IP → `ndc` 设 DNS/掩码/路由。
**可套用**：守护进程清单与顺序（与 stock init.qcom.rc 完全对得上）、`insmod /sbin/...`、用 wpa_cli 的流程。**差异**：我们静态 IP 省掉 dhcptool/ndc；`wpa_cli` 在小米 stock 里未找到（用配置文件直连替代）；他们 `system/vendor/persist` 三处 mount 的思路我们照抄（A1 只 mount system + firmware + cache 足够）。

### 9.2 OrangeFox「foxwifi」（begonia R12 with Wi-Fi）
<https://xdaforums.com/t/recovery-unofficial-begonia-begoniain-orangefox-recovery-r12-with-wi-fi-links2-browser.4807328/>
- 功能：recovery 内可直接连 2.4/5GHz，内置 Links2 浏览器；设备 shell 里有命令 `foxwifi on | off | ...`。
- 实现关键提示：基于 **CFW/ROM 的 firmware blobs**、且「kernel devs for Wi-Fi driver source」→ 他们是**按 recovery 内核重编 wlan 驱动 + 搬 ROM 固件**；对 stock MIUI 有 driver 差异问题（作者自己写了 known issue）。
- 对本项目：①「recovery 里塞 wifi」工程可行，已有人做成产品级；②但**驱动必须与内核匹配**——这正好印证我们 hybrid 选 stock 内核；③`foxwifi` 这种一键脚本的形态值得我们借鉴（A1 的 `netrec.sh` 即同类）。

### 9.3 Skyward-Galaxy（S20+ 骁龙，OrangeFox R12 底座）——库加载顺序
<https://xdaforums.com/t/skyward-galaxy-recovery-galaxy-s20-5g-snapdragon-2026-11-30.4809148/>
- 变更记录：「WLAN library order is **wifi-vndk → vendor → bundle → system**」「supplicant 的 HIDL 库按 VNDK 顺序加载，**预载匹配的 libc++**」「补 5 个 VNDK30 wifi HIDL 库」「vendor 的 libssl 与旧 libcrypto 不匹配 → 换 stock VNDK30 版本」。
- 对本项目 A2 直接有用：我方是 A8 vendor 库 + A9 ramdisk，**同一类问题**；按「VNDK 优先 → vendor → system」排 `LD_LIBRARY_PATH`，并确保 `libc++`/`libssl`/`libcrypto` 同源。

### 9.4 sagit 社区 zImage 互换（旁证）
<https://www.chinafix.com/forum.php?mod=viewthread&tid=1398239>
- 帖子里多人在做「解包 TWRP-3.7.0 / OrangeFox-R10，**只替换 zImage**」的合成镜像并正常使用（f2fs 挂载差异由此而来）。说明 **TWRP ramdisk 与同代 4.4.78 内核混搭在同机型上已被实践**，hybrid 思路有旁证（但换成 **stock MIUI 内核**仍属未验证，stock 内核 config 与 TWRP 内核 source 不同）。
- 另有 OrangeFox R10.0/TWRP 3.3.1 等历史版本在社区流通，可作为 TWRP 起不来时的第二选择。

### 9.5 官方 TWRP 设备树（本地）
`recresearch/android_device_xiaomi_sagit-android-9.0/`：
- `TARGET_PREBUILT_KERNEL := prebuilt/Image.gz-dtb`（2,221,056 B）——设备树本身就用**预编译内核**，与 hybrid 思路同源；
- `TW_INCLUDE_CRYPTO`、`TW_EXCLUDE_DEFAULT_USB_INIT`、`TW_USE_TOOLBOX`、`TW_SCREEN_BLANK_ON_BOOT`、`TW_THEME=portrait_hdpi`；
- `BOARD_KERNEL_CMDLINE` 与 §2.1 的 TWRP cmdline 一致（含 `firmware_class.path=/vendor/firmware_mnt/image`、`androidboot.selinux=permissive`）；
- **无任何 Wi-Fi 配置**（需自己注入）。

---

## 10. 测试、写入与回滚（设备端精确步骤）

> 以下命令与 lead 的 `tools/flash-recovery.sh`、`tools/recover-orig.sh` 一致（那两个脚本已通过 dry-run/rehearse）；这里给最小手工版，可直接复制。**任何写操作前先跑 dry-run。**

### 10.1 关键事实

> 本节是等价手工命令；**权威刷写/回滚手册是 `docs/flash-rollback.md`（实测版，含 dry-run/rehearse 结果与脚本用法）**，两者校验值一致。第一次真写前请用 `tools/verify-recovery.sh` + `tools/flash-recovery.sh`（默认 dry-run）。

- 目标分区：`/dev/block/bootdevice/by-name/recovery` → **`/dev/block/sda15`**，67,108,864 B，**绝不碰** boot(`sde40`)/system(`sde43`)/modem(`sde41`)。
- 原始备份：`$HOME/mi6-backup/partitions/recovery.img`，**整分区 md5 `<stock-recovery-md5>`**（设备当前值已核实一致）。
- 临时 root：`/data/local/tmp/exploit1 0 "cmd"`（per-process root；执行后 SELinux 全局 permissive，重启恢复）。
- 设备侧 `dd`/toybox 限制：**不支持 `conv=fsync`/`iflag`/`oflag`**（会报 `conv option disabled`）→ 用 `sync` + `blockdev --flushbufs` + `sync` 落盘。
- `/cache` 232 MiB（可用 ~220 MiB）：放 `netrec.img`(≈36 MB) + `recovery-orig.img`(64 MB) 足够；`/tmp` 是 tmpfs。

### 10.2 写入（最小手工版）

```bash
SER=192.168.2.100:5555      # 刷写阶段：ROM 里的无线 adb（不是 recovery 的 .240）
IMG=/path/to/netrec-hybrid.img          # 先做 host 校验：md5、size、header（§2.5）
adb -s $SER push "$IMG" /data/local/tmp/netrec.img
# 1) 写前回读：确认分区 == 原始备份
adb -s $SER shell '/data/local/tmp/exploit1 0 "md5sum /dev/block/bootdevice/by-name/recovery"'
#    期望 <stock-recovery-md5>；不一致就停手
# 2) staging 到 /cache（shell 可写 /data/local/tmp；root cp 进 /cache 并 chmod）
adb -s $SER shell '/data/local/tmp/exploit1 0 "cp /data/local/tmp/netrec.img /cache/netrec.img && chmod 644 /cache/netrec.img"'
adb -s $SER shell 'md5sum /cache/netrec.img'       # 双向核对 == host md5
# 3) 写分区（只写镜像长度，剩余分区内容保持原样；无需 conv=fsync）
adb -s $SER shell '/data/local/tmp/exploit1 0 "dd if=/cache/netrec.img of=/dev/block/bootdevice/by-name/recovery bs=4096 && sync && blockdev --flushbufs /dev/block/bootdevice/by-name/recovery && sync"'
# 4) 回读校验：只回读镜像长度（bs=4096 count=ceil(size/4096)）
adb -s $SER shell '/data/local/tmp/exploit1 0 "dd if=/dev/block/bootdevice/by-name/recovery bs=4096 count=8685 2>/dev/null | md5sum"'
#    36 MB 镜像对应 count：ceil(35573760/4096)=8685；要比对 host 镜像 md5
# 5) 重启进 recovery
adb -s $SER shell '/data/local/tmp/exploit1 0 "reboot recovery"'
```

### 10.3 失败回系统 / 回滚

- **启动失败表现**：黑屏、logo 死循环、或 TWRP 界面出现但很快重启 → 长按电源键 10 s 强制关机，再正常开机（**boot 分区没动，Android 一定能起来**；recovery 坏了不影响系统）。
- **回到系统后立即回滚**（boot 未动，也可在系统里先回滚再排查）：
  ```bash
  # 方式 1：用 /cache 里的回滚源（写前 stage 过）
  adb -s $SER shell '/data/local/tmp/exploit1 0 "dd if=/cache/recovery-orig.img of=/dev/block/bootdevice/by-name/recovery bs=4096 && sync && blockdev --flushbufs /dev/block/bootdevice/by-name/recovery && sync"'
  # 方式 2：/cache 被清 → 从 host 重新 push 备份
  adb -s $SER push $HOME/mi6-backup/partitions/recovery.img /data/local/tmp/recovery-orig.img
  adb -s $SER shell '/data/local/tmp/exploit1 0 "cp /data/local/tmp/recovery-orig.img /cache/recovery-orig.img && chmod 644 /cache/recovery-orig.img"'
  adb -s $SER shell '/data/local/tmp/exploit1 0 "dd if=/cache/recovery-orig.img of=/dev/block/bootdevice/by-name/recovery bs=4096 && sync && blockdev --flushbufs /dev/block/bootdevice/by-name/recovery && sync"'
  # 校验：整分区 md5 必须回到 <stock-recovery-md5>（64 MiB = 16384 页）
  adb -s $SER shell '/data/local/tmp/exploit1 0 "md5sum /dev/block/bootdevice/by-name/recovery"'
  ```
- 写前建议：`/cache/recovery-orig.img` 提前 stage 好（lead 的 flash 脚本会自动做），这样回滚不需要依赖网络传输 64 MB。
- 安全红线：电量 ≥50%；不要在 OTA/刷机中；一次只改 recovery 分区。

### 10.4 刷入后的分层验证（按顺序，失败即停）

| 步骤 | 命令 | 期望 |
|---|---|---|
| 1 TWRP 主界面 | 目视 | TWRP 3.7.0 的 `portrait_hdpi` 主题出现（hybrid 成败第一关） |
| 2 adb TCP | `adb connect 192.168.2.240:5555; adb devices`（recovery 静态 IP 见 §4.2） | `device` 状态 |
| 3 属性 | `adb shell getprop service.adb.tcp.port` | `5555`；`adb shell netstat -ln \| grep 5555` 有监听 |
| 4 分区挂载 | `adb shell mount \| grep -E 'system\|firmware'`；`ls /firmware/image/` | system/firmware ro 挂上，见 `wlanmdsp.mbn bdwlan.bin` |
| 5 模块 | `adb shell lsmod \| grep -i wlan`；`dmesg \| grep -iE 'wlan\|icnss\|cnss'` | 模块在列；日志无致命错 |
| 6 wlan0 | `adb shell ifconfig wlan0`；`netstat -ln` | 有 wlan0、有 IP（静态） |
| 7 连接性 | host `ping 192.168.2.240`；`adb push` 文件到 `/tmp` 或 `/cache` | 通 |
| 8 脚本日志 | `adb shell cat /cache/netrec.log`（回到 Android 后可从 `/cache/netrec.log` 读；`/tmp` 是 tmpfs，重启即失） | 每步 OK；有 WARN 定位哪步失败 |
| 9 刷机 | adb push ROM zip → TWRP Install | （最后一步，前面都过了再刷） |

### 10.5 已知坑
- `dd` 不要加 `conv=fsync`；`sync` 后必须 `blockdev --flushbufs`。
- 镜像小于分区：写完后分区尾部仍是原 stock recovery 残留字节，**无害**（bootloader/内核只按 header 长度读）。但**回读校验只校验镜像长度**，不要整分区比对（整分区 md5 会变）。
- TWRP 首次启动可能因 `TW_SCREEN_BLANK_ON_BOOT` 黑屏一下，按电源键亮屏；不是卡死。
- `/data` 是 FBE：recovery 里 TWRP 试图解密 MIUI 10 的 FBE 可能失败（`TW_INCLUDE_CRYPTO` 支持 A9 FBE，MIUI 10 是 A8 FBE，**未证实**），但网络恢复的意义正是绕过 /data；文件走 `/tmp`（tmpfs）或 `/cache`。

---

## 11. 风险与未证实项（按严重度）

| # | 风险 | 影响 | 缓解/回退 |
|---|---|---|---|
| R1 | **stock 内核带不动 TWRP 3.7.0 ramdisk**（A9 init/用户态、SELinux policy ver 30、TWRP 专用 mount 要求） | hybrid 黑屏/重启 | 立刻 dd 回 stock（§10.3）→ 走方案 B；或试 OrangeFox R10.0 img+stock kernel；或等 Plan C（重编 wlan.ko 用纯 TWRP） |
| R2 | **recovery 内 modem/PIL 起不来**（`/firmware` 没在 `on fs` 挂好 → modem.mdt/mba.mbn 加载超时；或 `/vendor/firmware/msadp` 缺失） | Wi-Fi 全链失败（即使 adb TCP 在，也没网络） | 按 §4.2/§8.3 的 `on fs` 早挂 + msadp 软链（R6 明确要求）；`/vendor` 不要被 TWRP 挂到 cust；失败时看 `dmesg | grep -iE 'pil|modem|msadp'` 与 `cat /sys/bus/msm_subsys/devices/modem*/state` |
| R3 | 原厂 A8 `wpa_supplicant` + HIDL/A8 库在 A9 ramdisk 加载失败（`cannot locate symbol`、`libc++`/`libssl` 不匹配） | 关联不上 AP | 按 §9.3 顺序排 `LD_LIBRARY_PATH`；或 A1 薄方案（用 /system 的同代环境跑，问题最小）；最后可改用「自己编 wpa_supplicant（A2 静态）」 |
| R4 | adbd TCP 被 `ro.adb.secure=1`/未授权拦 | host 连不上 | 首次 `adb connect` 看是否 unauthorized；预置 `/adb_keys`；或 `setprop service.adb.root 1` 后重启 adbd |
| R5 | stock 内核 `/system` 挂载失败（dm-verity/共享块） | 薄方案 A1 挂 | A2 自包含；或把 `wpa_supplicant/iw/库` 从 `/system` 里拷到 `/cache` 再运行（/cache 可写） |
| R6' | TWRP 3.7.0 的 `sepolicy`（A9）在 4.4.78 stock 内核加载失败 | init 可能 abort | `androidboot.selinux=permissive` 已在 cmdline；若仍失败，把 ramdisk 内 `sepolicy` 换成 stock recovery 的（535,886 B），再验证 |
| R7 | 现有证据均为**离线分析/静态验证**，未上机 | 结论可能被现实推翻 | 先按 §10.4 分层验证，任何一步失败都 dd 回滚；不要一次改多项变量 |

**未证实清单（明确标注）**：hybrid 启动；TWRP adbd 首次连接是否免 key；`toybox route`/`toolbox route` 在 TWRP 可用性；`wpa_cli` 在 stock 中是否存在其它位置；OrangeFox R10.0 内核 vermagic；kickstart 三处写法在 recovery 的实际有效性；pm-service 在 recovery 是否必需（R6：🟡）；`tftp_server` 在 recovery 下能否正常注册 QMI-CSI 服务（`/persist/rfs/shared/server_info.txt` 就绪后）。

---

## 12. 参考链接

- TWRP Mi 6 设备页：<https://twrp.me/xiaomi/xiaomimi6.html>
- TWRP sagit 下载目录：<https://dl.twrp.me/sagit/>
- 官方 3.7.0 md5/sha256：<https://dl.twrp.me/sagit/twrp-3.7.0_9-0-sagit.img.md5> / <https://dl.twrp.me/sagit/twrp-3.7.0_9-0-sagit.img.sha256>
- TWRP 官方设备树（GitHub，同机型）：<https://github.com/xiaomi-msm8998/twrp_device_xiaomi_sagit>（Releases 里有 3.3.1 镜像 asset）
- OrangeFox sagit release：<https://orangefox.download/release/5e5adb02581a884ee4375007>；API：<https://api.orangefox.download/v3/releases/?codename=sagit>
- AOSP adbd TCP 逻辑（Android 9）：<https://github.com/aosp-mirror/platform_system_core/blob/android-9.0.0_r1/adb/daemon/main.cpp#L206-L225>
- OPPO 专利 CN108770042B（recovery 内启动 WLAN 最小子系统）：<https://patents.google.com/patent/CN108770042B/zh>
- OrangeFox begonia R12 with Wi-Fi（foxwifi 先例）：<https://xdaforums.com/t/recovery-unofficial-begonia-begoniain-orangefox-recovery-r12-with-wi-fi-links2-browser.4807328/>
- Skyward-Galaxy（wifi HIDL 库顺序先例）：<https://xdaforums.com/t/skyward-galaxy-recovery-galaxy-s20-5g-snapdragon-2026-11-30.4809148/>
- sagit 第三方 recovery 合成/换 zImage 实践（旁证）：<https://www.chinafix.com/forum.php?mod=viewthread&tid=1398239>
- twrp.me 服务条款（勿热链/镜像）：<https://twrp.me/terms/termsofservice.html>
