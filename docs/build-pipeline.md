# 构建流水线：recovery 镜像解包 / 重打包 / 注入 netrec payload

> 本项目（R4，2026-12-12）目标：把「Wi-Fi + adb TCP」payload 注入 sagit 的
> TWRP recovery 镜像，产出可 `dd` 到 64MB recovery 分区的 `netrec.img`。
> 本文档是 host 侧构建流水线的完整说明：工具用法、已验证事实、从 TWRP 基础镜像
> 到 netrec 镜像的完整命令、cpio/bootimg 的坑、失败排查。
> 全量自测记录见 [`artifacts/build-selftest.txt`](../artifacts/build-selftest.txt)。

- 手机：小米 6 sagit / msm8998，MIUI 10.3.1.0（Android 8.0），内核 `4.4.78-perf-g075c3f9`，BL 解锁，USB 全坏。
- recovery 分区：`67108864 B`（64 MiB），设备块设备 `/dev/block/sda15`（by-name `recovery`）。
- 不改 boot 分区；recovery 刷坏可 `reboot` 回系统，再从备份 `dd` 回原 recovery。

## 0. 目录与输入材料

| 路径 | 内容 |
|---|---|
| `$HOME/mi6-backup/partitions/` | 全分区备份（stock）：`recovery.img`、`boot.img`、`system.img` 等 |
| `artifacts/qca_cld3_wlan.ko` | stock WLAN 驱动（6,980,286 B，vermagic `4.4.78-perf-g075c3f9 …`） |
| `artifacts/wifi-etc/` | `WCNSS_qcom_cfg.ini`、`wpa_supplicant.conf`、`wpa_supplicant_overlay.conf`、`fstman.ini` |
| `artifacts/firmware/` | 从 modem 分区拉出的 `wlanmdsp.mbn`、`bdwlan*.bin`（**不塞 ramdisk**，运行时 mount modem 分区） |
| `artifacts/bin/` | stock 用户态 `wpa_supplicant`（2,482,304 B）、`iw`（259,392 B）、`cnss-daemon`、`cnss_diag`，供注入 staging 使用 |
| `artifacts/twrp-3.7.0_9-0-sagit.img` | **hybrid 基础镜像**（33,452,032 B，md5 `808d7a9d…`，sha256 `d9e04326…`，官方 TWRP 3.7.0_9-0） |
| `tools/wifi-load-recovery.sh` | R3 交付的 recovery 内联网脚本（挂 modem/insmod/wpa_supplicant/静态 IP/开 adbd tcp） |
| `artifacts/netrec.img` | **hybrid netrec 候选镜像**（见 §4，流水线产出，payload 细节随 R3/R6 更新） |
| `tools/out/` | R4 本地工作/下载目录（非交付物，可清理） |
| `artifacts/build-selftest.txt` | 自测报告（本流水线的回归证据） |

工具全部为**纯 Python 标准库**（`bootimg.py`/`cpio_newc.py`/`inject-netrec.py`），
不依赖 `unpackbootimg`/`magiskboot`，也不依赖 root。只有 **lz4 / zstd** 压缩格式
才调用同名 CLI（`xz`/gzip/bzip2 用标准库）。

## 1. 已验证的基础事实（stock recovery / boot）

从备份镜像实测（详见 `artifacts/build-selftest.txt`）：

- 格式：Android bootimg **header v0**，`magic=ANDROID!`，`page_size=4096`，
  `os_version=0x10000133`，header 占 4096 B。
- 段布局（recovery）：header@0 → kernel@4096（**16,682,232 B**）→
  ramdisk@16,687,104（**7,226,374 B**）；`second_size=0`，`sections_end=23,916,544`。
- 加载地址：`kernel_addr=0x8000`，`ramdisk_addr=0x1000000`，`tags_addr=0x100`，
  `second_addr=0xf00000`；cmdline 在文件偏移 64，含
  `androidboot.hardware=qcom … androidboot.selinux=permissive`。
- **kernel blob = gzip(Image) + 追加 DTB**：gzip 流解压出 31,600,432 B 的 kernel
  `Image`，后面还跟约 5.39 MB 的原始 DTB 数据（Qualcomm `Image.gz-dtb` 风格）。
  → 重打包时必须把 kernel blob 当**不透明字节**原样复制；解压再压缩会丢 DTB。
- ramdisk 为 **gzip 压缩的 cpio newc**（解压后 13,587,712 B，161 个条目：
  23 目录 / 131 文件 / 7 符号链接，尾部 200 B 零填充）。
- boot.img 与 recovery.img 的 kernel blob 字节不同（各自 Image.gz-dtb），
  其余 header 字段相同；boot ramdisk 只有 2,468,448 B。
- **id 字段公式**（AOSP mkbootimg 的 v0 规则，已实测复现）：
  `sha1(kernel + LE32(len) + ramdisk + LE32(len) + second + LE32(len))`
  后补 12 个零字节凑满 32 B。stock recovery id =
  `99168e6a2708bc79500b3ad75c0d74e14f39779b`（其后 12 B 为 0）。
- 备份的 `.img` 是**整分区 64 MiB 转储**：bootimg 段结束后到文件尾是上一版固件
  的残留高熵数据（不是本镜像的一部分）。重打包只需保证新镜像 ≤64 MiB；
  写分区时 `dd` 写入镜像长度即可，尾部残留不影响 boot。
- stock/TWRP 头部的 `header_version` 均为 0；`bootimg.py` 同时支持 v1（`recovery_dtbo`）
  与 v2（独立 `dtb`）的解析/重建，已用合成镜像验证。
- **stock recovery 与 stock boot 的 kernel blob 并不相同**：recovery kernel md5
  `d9643201…`、boot kernel md5 `b770f90f…`（两者都 gzip、解压后同为 31.6MB `Image`，
  但追加的 DTB 不同）。做 recovery 镜像要用 **recovery.img 的 kernel blob**。
- **TWRP 3.7.0 镜像（hybrid 的 ramdisk 来源）**：
  - 33,452,032 B，`page_size=4096`，header v0，`os_version=0x20040134`；
    `kernel_addr=0x8000 / ramdisk_addr=0x1000000 / tags_addr=0x100`（与 stock 相同）。
  - cmdline 已含 `firmware_class.path=/vendor/firmware_mnt/image`、
    `androidboot.selinux=permissive`、`buildvariant=eng` —— **hybrid 直接继承 TWRP 的 cmdline**。
  - kernel：gzip 14,558,571 B，解压 39,501,648 B + 1,192,442 B 追加 DTB；
    banner `4.4.78-perf+ (mich@michbox) ... #1 SMP PREEMPT Wed Sep 19 17:20:20 CEST 2018`。
  - ramdisk：gzip 18,886,315 B → **cpio 57,466,112 B / 3,514 条目**（88 目录 +
    1,218 符号链接 + 2,208 文件），GNU bash/toybox/python3.10 都在里面，**没有任何 .ko**；
    init.rc import `/init.recovery.${ro.hardware}.rc`（= `init.recovery.qcom.rc`，存在），
    有 `on late-init`、`on boot` 触发器；没有 `ip`/`udhcpc`/`dhcpcd`/`wpa_supplicant`/`iw`
    （只有 toybox 的 `ifconfig/route/netstat/nc`）。
  - TWRP 的 boot image `id` 字段**不符合 AOSP v0 公式**（存储 `f23dc30c…`，AOSP 公式算出
    `2fba0ba4…`）；`bootimg.py` 默认重算 id（新镜像自洽即可），round-trip 比对时用
    `--keep-id` 可保留原 id 做字节级对照。
- **为什么用 hybrid（stock kernel + TWRP ramdisk）**：TWRP 内核是维护者自编的
  `4.4.78-perf+`，而 stock `qca_cld3_wlan.ko` 的 vermagic 是
  `4.4.78-perf-g075c3f9 SMP preempt mod_unload modversions aarch64` —— 直接塞进
  官方 TWRP 镜像会 vermagic 不匹配（TWRP 内核里还能看到 CONFIG_MODVERSIONS 的
  `disagrees about version of symbol`/`module_layout` 字符串，即使强制加载也过不了
  符号 CRC 校验）。**hybrid 用 stock recovery 的内核（内核区原样 16,682,232 B，
  md5 `d9643201…`），保证 stock 模块的 vermagic/CRC 完全匹配**，ramdisk 用 TWRP 的
  完整 recovery 用户态（可以直接跑 TWRP UI/脚本、有 bash/python/toybox）。
  hybrid 成品镜像结构 = TWRP header/cmdline + stock kernel blob + 注入后的 TWRP ramdisk。

## 2. 工具参考

### 2.1 `tools/bootimg.py` — bootimg v0/v1/v2 解析 / 解包 / 重打包

纯 Python，自动识别 gzip / lz4-legacy / lz4-frame / xz / bzip2 / zstd / 未压缩 cpio。

```bash
# 查看 header、段偏移/大小/md5、压缩格式、解压后大小、id 是否自洽
python3 tools/bootimg.py info IMG
python3 tools/bootimg.py info --json IMG

# 解包：按原样（压缩态）写出 kernel/ramdisk/second/recovery_dtbo/dtb + header json
python3 tools/bootimg.py unpack IMG -o OUTDIR
#   附加：--decompress 写 kernel.decompressed / ramdisk.cpio
#         --extract-ramdisk 用 cpio_newc.py 把 ramdisk 展开到 OUTDIR/ramdisk_root/

# 重打包（推荐：用解包出的 header json + 原 blob，保留全部 header 字段）
python3 tools/bootimg.py repack \
    --header-json OUTDIR/header-fields.json \
    --kernel OUTDIR/kernel --ramdisk OUTDIR/ramdisk -o NEW.img

# 在既有镜像上替换某一段（其它 header 字段/段全部继承）
python3 tools/bootimg.py repack --base recovery.img \
    --ramdisk /tmp/new-ramdisk.gz -o NEW.img

# hybrid：TWRP 的 header/cmdline + stock recovery 的 kernel blob（原样）
python3 tools/bootimg.py repack --base twrp.img --kernel-from stock-recovery.img \
    -o hybrid.img
# 反向 hybrid：stock 的 header + TWRP 的 ramdisk
python3 tools/bootimg.py repack --base stock-recovery.img --ramdisk-from twrp.img -o x.img

# mkbootimg 风格从零构建（sagit 默认参数）
python3 tools/bootimg.py repack --kernel Image.gz --ramdisk ramdisk.gz \
    --pagesize 4096 --base 0x0 --kernel-offset 0x8000 \
    --ramdisk-offset 0x1000000 --second-offset 0xf00000 --tags-offset 0x100 \
    --cmdline 'console=ttyMSM0,115200,n8 androidboot.hardware=qcom' -o boot.img
```

要点：

- **默认保留原 header**：`--base`/`--header-json` 下所有字段（加载地址、cmdline、
  os_version、page_size、name、extra_cmdline…）原样保留，只更新段大小与 id；
  `--kernel/--ramdisk` 传入的 blob 若已是压缩态（按魔数识别）则**字节原样**使用，
  传入原始 `Image` / 未压缩 cpio 时按 `--compress-kernel/--compress-ramdisk`
  或基础镜像原压缩格式压缩（ramdisk 默认沿用基础镜像 codec）。
- **id** 默认重算（公式见上），`--keep-id` 可保留原 id。
- `--partition-size 67108864` 做上限检查，`--pad` 才会零填充到分区大小
  （默认输出紧凑镜像，`dd` 写镜像长度即可）。
- 每次 repack 内部自检：重新解析产物、比对 kernel/ramdisk 字节、段 page 对齐、id 自洽。
- `bootimg.py` 只支持 v0/v1/v2；遇到 GKI v3/v4 会明确报错（sagit/TWRP 不涉及）。

### 2.2 `tools/cpio_newc.py` — cpio newc 读写

Android ramdisk 是 cpio newc（`070701`，兼容 `070702` crc）。本工具在内存中读写，
**完整保留** mode/uid/gid/nlink/inode/mtime/设备号/符号链接目标/条目顺序/尾部填充；
`parse → to_bytes` 对 stock ramdisk 是**字节级恒等**（自测验证）。

```bash
python3 tools/cpio_newc.py list ramdisk.cpio.gz          # .gz/.xz/.lz4 自动解压
python3 tools/cpio_newc.py list -l ramdisk.cpio
python3 tools/cpio_newc.py extract ramdisk.cpio -C OUTDIR [--mtime] [--chown]  # chown 需 root
python3 tools/cpio_newc.py create -C SRCDIR -o ramdisk.cpio [--uid 0 --gid 0 --mtime 0]
```

注意：`extract` 到普通用户目录会**丢失 uid/gid**（无 root 不能 chown），
`create` 默认写 uid=0/gid=0、mtime=0、按源文件权限。**要求完全保真时不要走
extract→create，直接用 `inject-netrec.py`（全内存操作，不改元数据）。**

### 2.3 `tools/inject-netrec.py` — 注入 payload、产出 netrec 镜像（主入口）

全内存流水线：解析基础镜像 → 解压 ramdisk → cpio 在内存中增/删/改/追加 →
按**原压缩格式**重压 → 用原 header 重建镜像 → **≤ 分区大小硬检查** →
重新解析产物做逐条目校验。默认零填充关闭（输出紧凑镜像）。

```bash
python3 tools/inject-netrec.py \
    --base artifacts/twrp-3.7.0_9-0-sagit.img \
    --inject /tmp/netrec-inject \
    --spec /tmp/netrec-inject.spec.json \
    --append /tmp/netrec-init-fragment.rc:/init.recovery.qcom.rc \
    --partition-size 67108864 \
    -o artifacts/netrec.img --report /tmp/netrec-build-report.json
```

| 参数 | 作用 |
|---|---|
| `--kernel-from IMAGE` | **hybrid 模式**：kernel blob 从另一镜像取（`--base twrp.img --kernel-from recovery.img` = stock 内核 + TWRP ramdisk），header/cmdline/加载地址仍来自 `--base` |
| `--inject DIR` | 目录树按路径覆盖进 ramdisk：文件替换/新增、目录补齐、符号链接重建；新条目 mtime=0、uid/gid=0，权限取源文件权限或 spec |
| `--spec FILE` | JSON：逐路径 `mode/uid/gid/mtime`、`defaults`、`attrs`（改已有条目属性）、`delete`（glob）、`append`（宿主文件追加到 ramdisk 文件） |
| `--delete PATTERN` | 删除匹配 glob 的 ramdisk 条目（可多次） |
| `--append SRC:TARGET` | 把宿主 `SRC` 追加到 ramdisk 里的 `TARGET`（默认自动补一个换行；`--no-ensure-newline` 关闭） |
| `--compress CODEC` | 输出 ramdisk 压缩格式，默认 `auto`=沿用基础镜像（TWRP 常用 gzip；若基础是 lz4/xz 则保持） |
| `--partition-size N` | 分区上限，默认 67108864（sagit recovery）；超出直接报错退出 |
| `--pad` | 零填充输出到分区大小（默认不填充）；构建校验会额外检查镜像正好填满分区且尾部全零；独立 `--verify` 也接受全零尾部（非零尾字节仍判 FAIL） |
| `--dry-run` | 完整构建+校验但不写文件 |
| `--no-verify` | 跳过构建后校验（不推荐）：报告写 `"verify": {"ok": null, "skipped": true, ...}`，输出明确打印 `SKIPPED`；构建/大小上限检查仍执行 |
| `--report FILE` | 写 JSON 构建报告（尺寸、md5、条目 diff、校验结果） |
| `--verify IMAGE` | **独立校验模式**（不构建）：解析 header、打印各字段/段偏移/md5、检查 id 自洽、总大小 ≤ 分区、ramdisk 可解包；配合 `--expect-kernel IMG` 校验 kernel 与该镜像逐字节一致，`--require PATH` 要求 ramdisk 含指定文件 |

产物校验（自动，失败即非零退出）：输出镜像可解析、kernel 字节不变、header 各字段
（page_size/加载地址/cmdline/os_version）保留、id 自洽、ramdisk 压缩格式与基础一致、
**所有 ramdisk 条目逐条**与预期内容/权限/md5 一致、被删条目确实消失、尺寸 ≤ 分区；
默认（非 `--pad`）还要求 `sections_end == len(image)`（无多余尾字节），`--pad` 时则要求
`len(image) == --partition-size` 且尾部全零（`--verify` 对零填充产物同样通过）。
`--no-verify` 是唯一的跳过开关（只跳过上述构建后校验，不跳过构建与大小检查）。

### 2.4 `tools/prepare-payload.py` — 从 stock system.img 一键组装注入 payload

```bash
python3 tools/prepare-payload.py --base artifacts/twrp-3.7.0_9-0-sagit.img \
    --system-image /run/media/.../system.img -o /tmp/netrec-inject
```

- 从 stock `system.img`（ext4，**root 就是 system 分区**：`/bin/iw`、`/lib64/*.so`、
  `/vendor/lib64/*.so`；用 `debugfs` 读，无需 root）提取 `wpa_supplicant`、`iw`、
  `cnss-daemon`、`cnss_diag`、`tftp_server`、`rmt_storage`；
- 用 `readelf -d` 递归解析 NEEDED 依赖闭包，`debugfs dump` 补全 `.so`；
  TWRP 基础镜像 `/sbin` 已带的 97 个库自动跳过（避免 A9 userland 被 A8 库覆盖）；
- 组装 `sbin/{wifi-load-recovery.sh, netrec/{bin,lib/modules,etc}, <libs>.so}`、
  `etc/netrec/wifi.conf`，并生成 `spec.json`（权限固定）与 `init.fragment.rc`
  （`service netrec-wifi` + `on late-init start netrec-wifi`）；
- 输出末尾直接打印 `inject-netrec.py` 构建命令，便于复制。

### 2.5 `tools/selftest.sh` — 一键回归

```bash
tools/selftest.sh            # 读 STOCK_DIR / TWRP_IMG 环境变量，写 artifacts/build-selftest.txt
```

覆盖（10 个 section）：stock recovery/boot round-trip；**TWRP 3.7.0 round-trip**；
**hybrid（stock kernel + TWRP ramdisk，未注入）结构与 `--verify`**；cpio 字节恒等；
gzip/lz4-legacy/lz4-frame/xz/bzip2/zstd/未压缩 cpio 七种 codec 自动识别；mkbootimg
对照（含其 header 差异说明）；stock 基础镜像注入 smoke test（含超限负例）；
TWRP 解包报告（kernel banner/ramdisk 布局/init 触发器）；**hybrid + payload 注入**；
以及 `artifacts/netrec.img` 候选的独立 `--verify`。环境变量：`STOCK_DIR`、`TWRP_IMG`。

## 3. 注入目录（netrec payload）布局

`--inject` 目录的层级 = recovery ramdisk 里的绝对路径（去掉开头的 `/`）。
`tools/prepare-payload.py` 会生成下面这棵树（路径与 R3 的
`/sbin/wifi-load-recovery.sh` 约定一致）：

```
/tmp/netrec-inject/
├── sbin/
│   ├── wifi-load-recovery.sh          # R3 加载脚本（mount modem/insmod/wpa/静态IP/adbd tcp）
│   ├── libnl.so … libqmi*.so          # 21 个依赖闭包库（从 stock system.img 解析，放 /sbin
│   │                                  # 供 TWRP linker 搜索；TWRP 已有的 97 个库不重复）
│   └── netrec/
│       ├── bin/
│       │   ├── wpa_supplicant          # stock 2,482,304 B
│       │   ├── iw                      # stock 259,392 B
│       │   ├── cnss-daemon             # 65,720 B
│       │   ├── cnss_diag               # 306,368 B
│       │   ├── tftp_server             # 91,352 B
│       │   └── rmt_storage             # 32,856 B
│       ├── lib/modules/qca_cld3_wlan.ko  # stock 驱动 6,980,286 B，0644
│       └── etc/WCNSS_qcom_cfg.ini
├── etc/netrec/wifi.conf                # SSID/PSK 或 STATIC_IP/GATEWAY/ADB_PORT
└── (payload 里只有会被注入的文件；构建元数据放同级)
/tmp/netrec-inject-spec.json            # inject-netrec 用：逐路径 mode/uid/gid
/tmp/netrec-inject-init.fragment.rc     # 追加到 init.recovery.qcom.rc 的 init 片段
```

`init.fragment.rc` 内容（`prepare-payload.py` 生成）：

```
# ---- netrec (appended by tools/inject-netrec.py) ----
service netrec-wifi /sbin/sh /sbin/wifi-load-recovery.sh
    user root
    group root system
    seclabel u:r:recovery:s0
    oneshot

on late-init
    start netrec-wifi
```

说明：

- `service` + `on late-init start` 是**异步**启动，不会阻塞 init（脚本自身要等
  wlan0/关联/DHCP，最长 1 分多钟）；TWRP 的 init.rc 已确认有 `late-init` 触发器，
  且 `init.rc` import 了 `/init.recovery.${ro.hardware}.rc`（= `init.recovery.qcom.rc`）。
- 固件**不注入**：脚本运行时 `mount -t vfat /dev/block/bootdevice/by-name/modem /firmware`
  （modem 分区 vfat，内有 `image/wlanmdsp.mbn`、`image/bdwlan*.bin`），并利用 TWRP cmdline
  已有的 `firmware_class.path=/vendor/firmware_mnt/image`。
- 二进制/库**不压缩**体积：payload 约 13.1 MiB，gzip 后 ramdisk +4.2 MiB，成品 37.9 MiB，
  64 MiB 分区余量 26 MiB。
- 若想手工微调 payload，直接改 `/tmp/netrec-inject/` 下的文件后重跑 §4 的构建命令即可
  （或在 `--inject` 之外用 `--delete/--append/--spec` 做增量修改）。

## 4. 产出 netrec.img：hybrid = stock 内核 + TWRP ramdisk（完整命令）

> hybrid 原因见 §1：stock `qca_cld3_wlan.ko` 的 vermagic/符号 CRC 只与 **stock 内核**
> 匹配 → kernel 必须来自 stock recovery；ramdisk 用 TWRP 3.7.0（恢复用户态完整，
> 能跑 TWRP 界面与脚本）；header/cmdline 用 TWRP 的（`firmware_class.path`、
> `selinux=permissive`、`buildvariant=eng` 都是需要的）。

```bash
cd $HOME/mi6-netrec
BASE=artifacts/twrp-3.7.0_9-0-sagit.img            # ramdisk + header/cmdline 来源
KERNEL_IMG=$HOME/mi6-backup/partitions/recovery.img
SYS=$HOME/mi6-backup/partitions/system.img
WORK=/tmp/netrec; mkdir -p "$WORK"

# 0) 校验输入
md5sum "$BASE"        # 期望 808d7a9d1d992460ca1079ec91738c32
sha256sum "$BASE"     # 期望 d9e0432688f2bc2d81783c51bb3567d0ed29834d62533878444a3c8e24ef60cc
python3 tools/bootimg.py info "$BASE"
python3 tools/bootimg.py info "$KERNEL_IMG"

# 1) 一键组装注入 payload（从 stock system.img 提取二进制并递归解析 .so 依赖闭包；
#    路径与 R3 的 /sbin/wifi-load-recovery.sh 约定一致：二进制/模块/配置在
#    /sbin/netrec/...，脚本读 /etc/netrec/wifi.conf；TWRP 已有的 97 个 /sbin 库不重复塞）
python3 tools/prepare-payload.py \
    --base "$BASE" --system-image "$SYS" -o "$WORK/inject"

#    产出：$WORK/inject/{sbin/wifi-load-recovery.sh, sbin/netrec/{bin,lib/modules,etc},
#          sbin/<21 个依赖库>.so, etc/netrec/wifi.conf, spec.json, init.fragment.rc}

# 2) 按需修改 Wi-Fi 配置（SSID/PSK 或静态 IP；没有 DHCP 客户端，静态更稳）
$EDITOR "$WORK/inject/etc/netrec/wifi.conf"

# 3) 构建 hybrid netrec 镜像：HEADER/cmdline 来自 TWRP，KERNEL 来自 stock recovery，
#    ramdisk = TWRP ramdisk + payload（内含 ≤64MiB 硬检查 + 产物逐条目校验）
python3 tools/inject-netrec.py \
    --base "$BASE" \
    --kernel-from "$KERNEL_IMG" \
    --inject "$WORK/inject" \
    --spec "$WORK/inject-spec.json" \
    --append "$WORK/inject-init.fragment.rc:/init.recovery.qcom.rc" \
    --partition-size 67108864 \
    -o artifacts/netrec.img \
    --report "$WORK/netrec-build-report.json"

# 4) 独立 --verify 复核（解析 header、kernel md5==stock、ramdisk 可解、必需条目、尺寸）
python3 tools/inject-netrec.py --verify artifacts/netrec.img \
    --expect-kernel "$KERNEL_IMG" --partition-size 67108864 \
    --require sbin/wifi-load-recovery.sh \
    --require sbin/netrec/lib/modules/qca_cld3_wlan.ko \
    --require sbin/netrec/bin/wpa_supplicant \
    --require sbin/netrec/bin/iw \
    --require init.recovery.qcom.rc

# 5) 复核产物
python3 tools/bootimg.py info artifacts/netrec.img
ls -l artifacts/netrec.img     # 必须 <= 67108864
```

### 4.1 最终镜像（v3，2026-12-12 22:35）

- `artifacts/netrec.img`：**39,747,584 B（37.91 MiB / 分区 59.2%）**，
  md5 `b001ae54f6cb6247b858da7908704943`，
  sha256 `8c50213a91d62006e19bd767e22165f4748f7f29120569eb5dae9ba975867fd9`；
- 基础镜像 `artifacts/netrec-hybrid-base.img`（35,573,760 B，md5
  `831211d05c2e827f3d855655e6b17c35` = TWRP header/cmdline + stock recovery kernel +
  pristine TWRP ramdisk）；
- 结构：
  - kernel：**stock recovery kernel blob 原样** 16,682,232 B，md5
    `d9643201651166361e8b4acb8d82c9cf`（vermagic 与厂商 wlan.ko 匹配的关键）；
  - ramdisk：TWRP 3.7.0 ramdisk + payload，gzip **23,056,606 B**（cpio 71,245,964 B，
    3,559 条目，比原 TWRP +45 条目）；
  - header/cmdline：继承 TWRP（`firmware_class.path=/vendor/firmware_mnt/image`、
    `androidboot.selinux=permissive`、`buildvariant=eng`）；
- init 注入（**只追加一次** lead 的 v3 片段 `artifacts/netrec-init.rc` 到
  `/init.recovery.qcom.rc`，+2,167 B）：
  - `on fs`：wait+mount `/system`(ro) `/firmware`(modem,vfat,ro)
    `/vendor/firmware_mnt`(modem) `/persist` `/cache`，建
    `/vendor/firmware/wlan/qca_cld`、`wlan_mac.bin` symlink，写
    `firmware_class/parameters/path=/vendor/firmware_mnt/image`
    —— **必须在 modem PIL 触发（wlan.ko insmod 后）之前完成**；
  - 服务：`netrec_rmt_storage`（stock `/system/vendor/bin/rmt_storage`，oneshot，
    modem reset 后 0.23s 读 EFS 前必须在跑）、`netrec_wifi`
    （`/sbin/sh /sbin/wifi-load-recovery.sh`，oneshot）；
  - `on late-init`：先 start rmt_storage，再 start wifi-load 脚本；
  - **tftp_server / cnss-daemon 由 wifi-load 脚本自己起**（避免 QMI 服务重复注册）。
- payload（`artifacts/netrec-final-payload/`，36 文件 + 12 目录）：
  - `/sbin/wifi-load-recovery.sh` = **R3 最新版**（含 `iw dev wlan0 connect -w` 开放网络优先、
    失败回退 wpa_supplicant；文件内可直接搜 "open network via iw" 确认）；
  - `/sbin/netrec/`：`bin/{wpa_supplicant,iw,cnss-daemon,cnss_diag,tftp_server,rmt_storage}`、
    `lib/modules/qca_cld3_wlan.ko`（6,980,286 B 原样）、`etc/WCNSS_qcom_cfg.ini`、
    `modem-up.sh`（R6 hook，脚本自动检测调用）、`start.sh`（lead 薄启动脚本，本版未启用）；
  - `/sbin/*.so`：21 个依赖闭包库（`libnl.so`、`android.hardware.wifi.supplicant@1.0.so`、
    `libqmi*`、`libcld80211.so`、`libcert_parse.wpa_s.so`、
    `vendor.qti.hardware.wifi.*` 等，从 stock system.img 提取，TWRP 自带 97 个库不重复）；
  - `/etc/netrec/wifi.conf`：`SSID=MyRouter-2.4G`、`STATIC_IP=192.168.2.240`、
    `NETMASK=255.255.255.0`、`GATEWAY=192.168.2.1`、`ADB_PORT=5555`；
  - `/vendor/firmware/wlan/qca_cld/WCNSS_qcom_cfg.ini`（lead payload）；
  - **`/etc/passwd` + `/etc/group`（重要）**：TWRP 3.7.0 ramdisk 没有这两个文件，
    而注入的 init 服务用了 `user root` / `group root system net_admin inet wifi`；
    Android init 解析 service 时 `getpwnam()/getgrnam()` 失败会**静默丢弃该 service**，
    所以必须随 payload 注入最小 passwd/group（否则 on late-init 什么都不启动）。
- 校验：
  - `python3 tools/inject-netrec.py --verify`：全 PASS；
  - `tools/verify-recovery.sh --image artifacts/netrec.img --skip-device`：
    **PASS=13 WARN=0 FAIL=0 SKIP=1**（内核版本串 `4.4.78-perf-g075c3f9`、大小 ≤64MiB 等）；
  - `tools/bootimg.py info`：header v0/page 4096/id VALID。
- 重建：`tools/out/build-netrec-final.sh`（同输入可复现；含 payload 组装 + spec +
  init 追加 + 全部校验）。

## 5. 自测结果摘要（2026-12-12，详见 artifacts/build-selftest.txt）

- stock recovery round-trip：kernel blob md5、ramdisk blob md5、解压 kernel/Image、
  解压 ramdisk cpio、header page、`[0,sections_end)` 段区域全部**字节一致**，id 一致。
- stock boot.img round-trip 同。
- cpio newc：`parse→to_bytes` 与 stock ramdisk **字节恒等**（13,587,712 B）。
- 压缩格式：gzip / lz4-legacy / lz4-frame / xz / bzip2 / zstd / 未压缩 cpio
  七种合成镜像均能自动识别、解压校验通过、id 自洽。
- **TWRP 3.7.0 round-trip**：kernel/ramdisk blob md5 一致、`[0,sections_end)` 段区域
  字节一致（`--keep-id`）、解压 kernel/Image 与 ramdisk cpio 一致。
- **hybrid（stock kernel + TWRP ramdisk，未注入）**：kernel == stock recovery kernel 原字节、
  ramdisk == TWRP 原字节、cmdline/加载地址取自 TWRP、35.6 MB ≤64 MiB、`--verify` 全 PASS。
- 注入 smoke test（stock recovery 作 base）：+8 条目、init.recovery.qcom.rc 追加、
  其余 160 条目字节不变、产物 25.6 MiB ≤64 MiB、超限负例（1 MiB 分区）正确报错。
- **hybrid + payload 注入**（§4 候选镜像）：产物 38,932,480 B（58% 分区），
  `--verify` 全 PASS（kernel md5 `d9643201…`、ramdisk 可解 3,543 条目、必需文件存在、≤64 MiB）。
- **最终 `tools/selftest.sh` 结果：`PASS=66 FAIL=0 SKIP=0`**（含 TWRP round-trip、
  hybrid、注入 smoke、候选镜像 `--verify`）；完整输出见 `artifacts/build-selftest.txt`
  （30 KB）与 §5.1。

### 5.1 TWRP 3.7.0_9-0 sagit 解包实测（hybrid 的 ramdisk 来源）

- 镜像：`artifacts/twrp-3.7.0_9-0-sagit.img`，33,452,032 B，
  md5 `808d7a9d1d992460ca1079ec91738c32`，
  sha256 `d9e0432688f2bc2d81783c51bb3567d0ed29834d62533878444a3c8e24ef60cc`（与官方一致）。
- bootimg v0，page 4096，`os_version=0x20040134`，`sections_end=33452032`；
  `kernel_addr=0x8000 / ramdisk_addr=0x1000000 / tags_addr=0x100 / second_size=0`。
- kernel：gzip 14,558,571 B → 39,501,648 B + 1,192,442 B 追加 DTB；
  banner `4.4.78-perf+ (mich@michbox) ... #1 SMP PREEMPT Wed Sep 19 17:20:20 CEST 2018`。
  与 stock recovery 内核（`4.4.78-perf-g075c3f9`，2019-03-28，16,682,232 B）**不同**，
  这是本项目采用 hybrid 的直接原因（见 §1）。
- ramdisk：gzip 18,886,315 B → cpio **57,466,112 B / 3,514 条目**
  （78 目录统计见上：88 dir / 1,218 symlink / 2,208 file），末尾 124 B 填充；**无 .ko 模块**。
  - `/sbin` 内有 adbd、bash、toolbox、toybox、insmod、lsmod、ifconfig/route/netstat/nc
    （toybox 符号链接）、mount、setprop/getprop、dmesg、netstat、python3.10 等 336 个直接条目；
    **没有** `ip`、`udhcpc`、`dhcpcd`、`wpa_supplicant`、`iw` —— 联网用户态需要注入，
    且没有 DHCP 客户端（R3 脚本因此优先静态 IP）。
  - init 结构：`init.rc` imports `/init.recovery.${ro.hardware}.rc`，
    实际存在 `init.recovery.qcom.rc`（被 init.recovery.service.rc 等一起加载），
    触发器有 `early-init / init / fs / late-init / boot / property:*`；
    `init.recovery.qcom.rc` 末尾是 `on boot` + crypto 相关 property 触发器。
  - 注入 init 片段用 `service netrec-wifi ... oneshot` + `on late-init: start netrec-wifi`
    （异步，不阻塞 init；TWRP init.rc 已确认有 late-init 触发器和 `/sbin/sh`）。
- TWRP 的 boot id 字段不符合 AOSP v0 公式（存 `f23dc30c…`，AOSP 公式得 `2fba0ba4…`），
  round-trip 用 `--keep-id` 做字节级对照；构建产物默认重算 id（自洽即可，bootloader 不校验）。
- round-trip 结果：`unpack → repack --header-json --keep-id` 后
  **`[0,sections_end)` 段区域与 TWRP 原镜像逐字节一致**（kernel/ramdisk/header/id 全同）。
- hybrid（未注入）测试：`repack --base twrp --kernel-from stock-recovery` 产物
  35,573,760 B（33.93 MiB），`--verify` 全 PASS：kernel md5 `d9643201…`（stock recovery 原样）、
  ramdisk 与 TWRP 逐字节相同、cmdline 继承 TWRP（含 `firmware_class.path` /
  `androidboot.selinux=permissive` / `buildvariant=eng`）、加载地址不变、id 自洽。

## 6. 常见坑 / 失败排查

1. **`mkbootimg` 不一定有，且现代版本会改 header**：本机 `/usr/bin/mkbootimg`
   （android-tools 37）实测会把 `second_size=0` 时的 `second_addr` 清零、并按自己的
   规则重写 `os_version`，与 stock header 不完全一致。**不要用 mkbootimg 重建
   stock/TWRP 镜像**；`bootimg.py repack --base/--header-json` 复制原 header 才是无损的。
   （kernel/ramdisk 段和 id 与 mkbootimg 一致，已交叉验证。）
2. **不要试图把 stock wlan.ko 塞进官方 TWRP 镜像直接用**：TWRP 3.7.0 内核是
   `4.4.78-perf+`（自编，2018-09-19），而 stock 模块 vermagic 是
   `4.4.78-perf-g075c3f9`；TWRP 内核还带 CONFIG_MODVERSIONS 的
   `disagrees about version of symbol`/`module_layout` 字符串，即使 `insmod -f` 绕过
   vermagic，符号 CRC 也对不上。**用 hybrid（stock recovery 内核 + TWRP ramdisk）**；
   `inject-netrec.py --kernel-from stock-recovery.img` 一条参数即可。
3. **kernel blob 是 gzip(Image)+追加 DTB，整体不透明**：可以解压看版本串，但
   **重打包时要原样复制**；不要把解压出的 `Image` 再压缩回去（会丢 DTB，且压缩结果不同）。
   本工具 `unpack` 默认写压缩态原 blob，`repack` 传入已压缩 blob 时字节原样使用。
4. **ramdisk 压缩格式必须保持**：TWRP/stock 可能是 gzip，也可能是 lz4/xz；kernel 对
   具体格式不挑，但**保持一致最稳**。`inject-netrec.py` 默认沿用基础镜像 codec
   （`--compress` 可覆盖）。传入未压缩 cpio 时 `bootimg.py repack` 也会按基础镜像
   codec 压缩（实测：raw cpio → gzip 7211382 B）。
5. **cpio 路径/权限**：
   - 路径相对、无前导 `/`、无 `..`；目录条目要在其子条目之前（`inject` 自动处理）。
   - stock recovery 的符号链接权限是 `0644`（模式位不参与 chmod），用
     `cpio_newc.py create` 从目录重建会变成 `0777`（kernel 不关心，但字节级
     round-trip 会不同）；要逐字节保真就用 `inject` 全内存路径。
   - 无 root 时 `extract --chown` 无效，`uid/gid` 会丢；`inject` 直接改归档字段，不丢。
   - 硬链接（nlink>1 同 inode）由工具保留；`create` 会按宿主 inode 重新识别。
6. **64 MiB 上限**：sagit recovery 分区 67108864 B；kernel ~16.7 MB + 压缩后 ramdisk。
   本 payload（wlan.ko 7.0 + wpa_supplicant 2.5 + iw 0.26 + cfg）压缩后 ramdisk 约
   10 MB 级，成品 ~26-30 MB，余量充足。**固件不要塞 ramdisk**（wlanmdsp.mbn 3.4MB +
   bdwlan 12×19KB 可以塞，但 modem 分区已存在，运行时 mount 更省）。
7. **`inject` 的 `--append` 目标必须已在 ramdisk 里**（TWRP 有 `init.recovery.qcom.rc`，
   stock MIUI recovery 也有）；若目标不存在会明确报错，可先用注入目录放一个空文件。
8. **备份镜像是整分区转储**：镜像段后有 40MB 左右的旧固件残留数据。`info` 会显示
   `trailing bytes / nonzero bytes`，属正常；重打包产物不需要、也不会带这些残留。
9. **本机 `/tmp` 是每次 bash 调用独立的 tmpfs（DSH 沙箱）**：跨命令的中间产物放
   `mi6-netrec/artifacts/` 或 `mi6-netrec/tools/out/`，不要依赖 `/tmp` 持久。
10. **TWRP 的 adbd TCP**：`setprop service.adb.tcp.port 5555` + `stop adbd; start adbd`
   （TWRP 自带 adbd 通常支持）；这部分由 R3 脚本负责，构建流水线只负责把脚本和二进制塞进 ramdisk。
11. **SELinux / 模块签名**：stock recovery cmdline 已带 `androidboot.selinux=permissive`；
    TWRP 一般也是 permissive。`qca_cld3_wlan.ko` 是 stock 已签名模块，vermagic 只与 **stock recovery 内核**
    （`4.4.78-perf-g075c3f9`）一致 —— 这正是 hybrid 方案（stock kernel + TWRP
    ramdisk）的原因。若误用 TWRP 自编内核（`4.4.78-perf+`）会报
    `version magic … should be …` 或 `disagrees about version of symbol`，
    用 `dmesg | grep -iE "wlan|module|vermagic|symbol"` 定位。

## 7. 交接 / 下一步

- 本流水线只做 host 侧构建与校验，**不写设备**；产物 `artifacts/netrec.img` 是
  hybrid 候选（TWRP header/cmdline + stock recovery kernel + 注入后的 TWRP ramdisk）。
- 刷写/回滚：`tools/verify-recovery.sh`、`tools/flash-recovery.sh`、`tools/recover-orig.sh`
  （R5 交付，默认 dry-run）：先把 `artifacts/netrec.img` 推到设备 `/cache`、
  host/设备侧 md5 一致后再 `dd` 到 `/dev/block/bootdevice/by-name/recovery`。
- 刷后验证顺序：`reboot recovery` → 屏幕出现 TWRP → `dmesg | grep -iE "wlan|module|vermagic"`
  → `lsmod`/`cat /proc/modules | grep wlan` → `ifconfig wlan0` / 日志 `/tmp/wifi.log`
  → 拿到 IP 后 host `adb connect <手机IP>:5555` → 只验证，不急着刷 ROM。
- **R3/R6 待补**（重建一条命令即可）：`tools/wifi-load-recovery.sh` 真机调通；
  `libnl.so`、`android.hardware.wifi.supplicant@1.0.so` 等 wpa_supplicant 缺失库；
  `tftp_server` / cnss-daemon 依赖闭包；`/etc/netrec/wifi.conf` 填 SSID/PSK 或静态 IP。
  重建：把新文件放进 §4 的 `$I` 注入目录，重跑 §4 第 5/6 步。
- 若后续换别的 recovery 基础镜像（OrangeFox/SHRP/旧 TWRP）：先
  `python3 tools/bootimg.py info NEW.img`，确认是 bootimg v0/v1/v2、
  ramdisk 压缩格式与是否有 init.recovery.qcom.rc，然后同样用 `--base NEW.img
  --kernel-from stock-recovery.img` 构建；工具会保持 ramdisk 原压缩格式并做 ≤64MiB 检查。
