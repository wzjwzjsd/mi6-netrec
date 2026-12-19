# 刷写与回滚手册 — sagit recovery 分区（无 USB）

> 适用工程：`mi6-netrec`（小米6 sagit / MIUI 10 / Android 8.0 / 内核 4.4.78-perf-g075c3f9）
> 负责人：r5-flash-safety（task-6 R5）｜更新：2026-12-12 22:1x
> 状态：**脚本与只读实测完成；设备未被刷写过（本次工作全程 0 次分区写入）**。真正刷写由 lead 在 `artifacts/netrec.img` 产出后执行。

---

## 1. 结论先行

| 交付物 | 路径 | 说明 |
|---|---|---|
| 只读校验 | [`tools/verify-recovery.sh`](../tools/verify-recovery.sh) | **纯只读、无 `--execute`**；镜像结构（≤64MiB / `ANDROID!` / 头字段 / 截断检测）+ 设备分区 md5 回读与备份比对 + boot 分区比对；输出 PASS/FAIL |
| 刷写 | [`tools/flash-recovery.sh`](../tools/flash-recovery.sh) | **默认 dry-run**；`--execute` 才写；`--rehearse` 做完整 staging 演练但不 dd |
| 回滚 | [`tools/recover-orig.sh`](../tools/recover-orig.sh) | **默认 dry-run**；`--execute` 用原始备份覆盖 recovery；`--use-cache` 用设备已 staged 的回滚源 |
| 本手册 | `docs/flash-rollback.md` | checklist / 风险 / 失败处置 / 实测证据 |

**三条铁律**

1. **只写 recovery 分区**（`/dev/block/bootdevice/by-name/recovery` → `/dev/block/sda15`，64MiB）。
   本机 USB 全坏、fastboot 不通，`boot/system/modem/persist/GPT` 一旦写错**没有 EDL/下载模式兜底**，脚本里已加禁写断言。
2. **写前必须能在 host 侧证明「当前 recovery == 原始备份」**（md5 相等），写前必须先把原始备份 staged 到设备 `/cache/recovery-orig.img` 并校验。
3. **写完先验 recovery（Wi-Fi + adb over Wi-Fi 通不通），再谈刷 ROM**；recovery 失败时 boot 未动 → 长按电源 10s 回系统 → 回滚。

**默认安全策略**：不带参数运行 `flash-recovery.sh` 只会做前置检查并打印将要执行的命令，**不会 push、不会 dd**。`--execute` 在没有 `--yes` 的非交互环境下会直接拒绝（实测退出码 4，设备零写入）。

**hybrid 镜像硬约束（2026-12-12 22:15 lead 更新）**：netrec 镜像 = **stock 内核 + TWRP ramdisk 注入**。`verify-recovery.sh` 现在强制校验：

| 检查 | 期望 | 说明 |
|---|---|---|
| `page_size` | `4096` | sagit 固定 |
| `kernel_size` | `16682232` | stock `Image.gz` 大小；TWRP 原始内核是 14558571 → FAIL |
| `ramdisk_size` | `0 < size ≤ 32MiB`（28MiB 提示线） | 注入 wlan.ko/wpa_supplicant 后仍要放得下 64MiB 分区 |
| 内核版本串 | `4.4.78-perf-g075c3f9` | 解压镜像内 kernel Image 后扫描 `Linux version`；出现 `4.4.78-perf+` = TWRP 原始内核 → 拼装错误 **FAIL** |
| 文件大小 | `≤ 67108864` | 分区上限 |

预期值可用环境变量覆盖：`EXPECTED_PAGE / EXPECTED_KERNEL_SIZE / EXPECTED_KERNEL_VERSION / MAX_RAMDISK`。

---

## 2. 事实基线（2026-12-12 实测）

| 项 | 值 | 证据来源 |
|---|---|---|
| 设备 | Xiaomi Mi 6 `sagit`，Android 8.0，MIUI 10.3.1.0(OCACNZY) | `getprop` |
| 无线 adb | `adb -s 192.168.2.100:5555 shell`（`persist.adb.tcp.port=5555`） | `adb devices` → `device` |
| 临时 root | `/data/local/tmp/exploit1 0 "cmd"`（CVE-2019-2215，per-process root，16744 B） | 实测 `id` → `uid=0 context=u:r:kernel:s0` |
| SELinux | 平时 Enforcing；**每次 exploit 运行后全局变 Permissive，重启自动恢复** | `getenforce` 前后对比 |
| recovery 分区 | `/dev/block/sda15`（by-name 链接）；`blockdev --getsize64` = **67108864 B** | 实测 |
| boot 分区 | `/dev/block/sde40`（`by-name/boot`），本流程**不动** | 备份表 |
| cache 分区 | `/dev/block/sda16`，232MiB（可用 220MiB 起，staged orig 后 153MiB） | `df -k /cache` |
| 原始 recovery 备份 | `$HOME/mi6-backup/partitions/recovery.img`，67108864 B，md5 **`<stock-recovery-md5>`** | `md5sum` + `manifest_partitions.md5` 一致 |
| 原始 boot 备份 | `.../partitions/boot.img`，md5 **`b8129c8349e82de720b948dc241b88bb`** | 同上 |
| 设备当前 recovery md5 | **`<stock-recovery-md5>`**（== 备份） | root `md5sum` 实测 |
| 设备当前 boot md5 | **`b8129c8349e82de720b948dc241b88bb`**（== 备份） | root `md5sum` 实测 |
| stock recovery 头 | `ANDROID!`，kernel=16682232，ramdisk=7226374，page=4096，header_version=0，头计算占用 23916544 B，余量 43192320 B | `verify-recovery.sh` / python 解析 |
| 备份设备前 64B md5 | `c136405355b698ba75f824eb2e0d0913`（host 备份 == 设备分区） | `dd bs=64 count=1 \| md5sum` |
| TWRP 基础镜像 | `artifacts/twrp-3.7.0_9-0-sagit.img`，33452032 B；kernel_size=14558571、ramdisk_size=18886315、page=4096；md5 `808d7a9d1d992460ca1079ec91738c32`、sha256 `d9e0432688f2bc2d81783c51bb3567d0ed29834d62533878444a3c8e24ef60cc` | 实测解析 |
| TWRP 原始内核版本 | 解压后 39501648 B，版本串 **`4.4.78-perf+`**（≠ stock，故不能直接用 TWRP 内核） | `parse_kernel_version` 实测 |

**镜像预算**：netrec.img 将是「stock/TWRP 基础镜像 + 注入 wlan.ko(6.98MB) + wpa_supplicant(2.4MB) + iw(0.26MB) + init 脚本」，预计 30–45MiB，远小于 64MiB；`verify-recovery.sh` 会强制检查 `≤67108864 B` 且头计算占用不越界、文件未截断。

---

## 3. 只读实测记录（本次工作，命令均可复制）

> 全部为**只读**操作；唯一涉及写的是向 `/cache`、`/data/local/tmp` 写 staging **文件**（演练/回滚源），**没有任何一次 `dd` 写入 recovery/boot/system/modem 分区**。
> 最终复核（全部测试跑完后）：recovery md5 仍为 `<stock-recovery-md5>`、boot md5 仍为 `b8129c83…`，与备份一致。

### 3.1 root 读分区 md5 的引号写法（已实测两种）

```bash
# 形式 A：host 单引号包住整条命令，exploit 的参数用双引号（脚本采用这种）
adb -s 192.168.2.100:5555 shell '/data/local/tmp/exploit1 0 "md5sum /dev/block/bootdevice/by-name/recovery"'
# 输出：<stock-recovery-md5>  /dev/block/bootdevice/by-name/recovery

# 形式 B：exploit 参数用单引号（也可用，但脚本统一用 A，避免与说明性文本冲突）
adb -s 192.168.2.100:5555 shell "/data/local/tmp/exploit1 0 'md5sum /dev/block/bootdevice/by-name/recovery'"
```

要点（**写脚本时踩过的坑**）：

- `$?`、`$(...)` 在「host → adb sh → exploit 的 sh -c」之间会被**求值两次**：如果远程命令里需要 shell 展开，必须转义成 `\$?`，更稳妥的是**脚本里避免使用 `$`**（本仓库三个脚本都遵守）。
- 读 md5 用 `md5sum <块设备>` 比 `dd | md5sum` 更简单，二者都只读；`md5sum` 直接读 64MiB 约 **2–3s**（走 exploit 全程约 3–7s）。
- `/cache` 目录是 `755 system:cache`；**SELinux Enforcing 时 shell 用户读不了 `/cache` 里的文件（Permission denied），Permissive 时可以**。脚本对 `/cache` 的 md5 一律「shell 先试、失败回退 root 只读」（`device_md5_any` / verify 里的同样逻辑）。
- exploit 偶发 clobber 失败（一次实测日志：`[B] readv=-1 errno=14(Bad address)` → `clobber retry 1/2` → 成功）。脚本对**只读** root 命令做 3 次重试；**写命令不自动重试**（避免重复写）。

### 3.2 64B 头回读（host/设备精确比对）

```bash
# host：备份前 64B
head -c 64 $HOME/mi6-backup/partitions/recovery.img | md5sum
# c136405355b698ba75f824eb2e0d0913  -
# 设备：root 下 dd 前 64B
adb -s 192.168.2.100:5555 shell '/data/local/tmp/exploit1 0 "dd if=/dev/block/bootdevice/by-name/recovery bs=64 count=1 2>/dev/null | md5sum"'
# c136405355b698ba75f824eb2e0d0913  -
```

两者一致 → 设备当前 recovery 与 host 备份是同一镜像（不只是「大小一样」）。

**「root `dd` 到 `/cache` 再 md5」路径也实测过**（任务书的备选方案；/cache 目录属主 system，root 可直接写）：

```bash
adb -s 192.168.2.100:5555 shell '/data/local/tmp/exploit1 0 "dd if=/dev/block/sda15 of=/cache/.r5-probe.bin bs=4096 count=16; md5sum /cache/.r5-probe.bin; rm -f /cache/.r5-probe.bin"'
# 65536 bytes；md5 = 97b39bd4971581563453aea9bcc296b0
# host: head -c 65536 .../recovery.img | md5sum  →  97b39bd4971581563453aea9bcc296b0  ✅
```

结论：两条读回路径都可用。脚本默认用**更快的 `md5sum <块设备>`**（不占 /cache 空间），需要落文件时用 `root dd → /cache → md5sum`。

### 3.3 **设备 toybox `dd` 的限制（关键，直接改变刷写命令写法）**

| 测试 | 命令 | 结果 |
|---|---|---|
| `conv=fsync` | `dd ... count=1 conv=fsync` | ❌ `dd: conv option disabled`（设备 toybox 编译时关闭了 conv） |
| `conv=fsync,notrunc` | 同上 | ❌ `dd: conv option disabled` |
| `iflag=direct` | `dd if=/dev/block/sda15 ... iflag=direct` | ❌ `dd: unknown operand iflag` |
| `oflag=direct` | `dd ... oflag=direct` | ❌ `dd: unknown operand oflag` |
| 普通 dd | `dd if=/dev/block/sda15 of=/dev/null bs=4096 count=1` | ✅ `1+0 records in … rc=0` |
| `sync` | `sync` / `sync -f /dev/block/sda15` | ✅ rc=0 |
| `blockdev` | `blockdev --getsize64 /dev/block/sda15`；`blockdev --flushbufs /dev/block/sda15` | ✅ `67108864`；flushbufs rc=0 |
| `head -c` | `head -c 16384 /dev/block/sda15` | ❌ `head: not integer: c`（老 toybox 不支持 `-c`） |

**因此本工程刷写命令固定为（不要加 `conv=fsync`，会直接失败）：**

```bash
dd if=/cache/netrec.img of=/dev/block/bootdevice/by-name/recovery bs=4096 \
  && sync && blockdev --flushbufs /dev/block/bootdevice/by-name/recovery && sync
```

> 任务书原始示例里的 `conv=fsync` 在本机 toybox 上不可用；改用 `sync` + `blockdev --flushbufs` 达到同样落盘效果。回读校验用 `dd if=<part> bs=4096 count=<页数> | md5sum`。

**写链完整语法实测（只读方式：把 `of=` 换成 `/dev/null`）**：

```bash
adb -s 192.168.2.100:5555 shell '/data/local/tmp/exploit1 0 "dd if=/cache/recovery-orig.img of=/dev/null bs=4096 count=2 && sync && blockdev --flushbufs /dev/block/bootdevice/by-name/recovery && sync && echo WRITE_CHAIN_SYNTAX_OK"'
# 2+0 records out / 8192 bytes transferred / WRITE_CHAIN_SYNTAX_OK  ✅
```

**execute 路径的完整回读命令实测（只读，当前分区==备份所以 md5 可预期）**：

```bash
adb -s 192.168.2.100:5555 shell '/data/local/tmp/exploit1 0 "dd if=/dev/block/bootdevice/by-name/recovery bs=4096 count=16384 2>/dev/null | md5sum"'
# <stock-recovery-md5>  -   ✅（== 备份 md5）
```

**exploit 稳定性**：本次实测中 exploit 偶发失败，两次不同表现——① `clobber retry` 后成功；② 自检失败直接 `[-] arbitrary-write primitive self-test failed, abort before touching kernel`。**失败发生在触碰内核之前，命令不会被执行**，因此只读命令可安全重试；脚本对写操作不盲目重试，而是先读分区 md5 判定「没写进去/部分写/已写进去」再决定。

### 3.4 staging 链路实测（`--rehearse`，真实 push/cp，但不写分区）

2026-12-12 22:05 用合成的测试镜像跑通全链路（测试镜像已删除，未留在设备/仓库）：

```
push 64MiB 备份 → /data/local/tmp/r5-recovery-orig.img     17.9 MB/s（3.6s）
root cp → /cache/recovery-orig.img && chmod 644
shell md5sum /cache/recovery-orig.img                       = <stock-recovery-md5>（== 备份）✅
push 23.9MiB 测试镜像 → /data/local/tmp/r5-netrec.img      14.2 MB/s
root cp → /cache/netrec.img && chmod 644
shell md5sum /cache/netrec.img                              = 与 staging 源一致 ✅
rm -f /data/local/tmp/r5-*.img（设备 /cache 副本保留作为写源/回滚源）
rehearse 结束；复核 recovery md5 仍 = <stock-recovery-md5>（没有写分区）✅
```

同时验证了**页对齐补齐逻辑**：非 4096 对齐的 23917544 B 镜像 → 尾部补 0x00 3096 B → 23920640 B = 5840×4096；改写的回读命令 `count=5840` 与之匹配。

### 3.5 设备空间/权限

```
/cache：232MiB 总，初始可用 220MiB；staging 64MiB 回滚源后可用 153MiB
        （flash 会再占用 ≤64MiB 的 netrec.img，动态检查「还需多少」，已 staged 的不重复占）
/data ：110GiB，可用 ~60GiB（/data/local/tmp 放 push 中转，足够）
root 对 /cache 可写（[ -w /cache ] 检查通过）
```

### 3.6 脚本实测（全部通过，设备零写入）

| 测试 | 命令 | 结果 |
|---|---|---|
| verify host+device | `./tools/verify-recovery.sh` | `PASS=16 WARN=0 FAIL=0 SKIP=1`，14s |
| verify 坏镜像 | `--skip-device --image /tmp/bad.img` | 退出码 1，`magic 不是 ANDROID!`、`bootimg 头解析失败` |
| verify 截断镜像 | `--skip-device --image truncated.img` | 退出码 1，`镜像被截断：23000000 < 23916544` |
| flash dry-run（无镜像） | `./tools/flash-recovery.sh` | 退出码 1，`目标镜像尚未产出`，其余检查全 PASS，**零写入** |
| flash dry-run | `--image <备份>` / 合成镜像 | 退出码 0，打印 push/dd/回读全部命令，**零写入** |
| flash execute 守卫 | `--execute < /dev/null`（无 `--yes`） | 退出码 4，`非交互环境需同时加 --yes…已取消，未写任何分区`；`/cache/netrec.img` 不存在、分区 md5 未变 |
| flash rehearse | `--rehearse --image <合成镜像>` | 退出码 0，staging 全链路通过，**未 dd**；再次运行复用已 staged 文件（幂等） |
| recover-orig dry-run | `./tools/recover-orig.sh` | 退出码 0，复用 `/cache/recovery-orig.img`（md5==备份），打印 dd 命令，零写入 |
| recover-orig --use-cache | `--use-cache` | 退出码 0，校验设备回滚源 md5 后打印命令，零写入 |
| recover-orig execute 守卫 | `--execute < /dev/null` | 退出码 4，拒绝且零写入 |
| execute 路径写链语法 | 同上 `of=/dev/null` 只读验证 | `WRITE_CHAIN_SYNTAX_OK`，sync + flushbufs 均 rc=0 |
| execute 路径回读命令 | `dd bs=4096 count=16384 \| md5sum` | `<stock-recovery-md5>` == 备份 md5 |
| 最终全量 verify | `--image <备份>` | `PASS=23 WARN=1 FAIL=0 SKIP=0`，13.6s |
| hybrid 校验：TWRP 原始镜像 | `--skip-device --image artifacts/twrp-3.7.0_9-0-sagit.img` | 退出码 1：`kernel_size=14558571 != 16682232` + `内核版本串 = 4.4.78-perf+（TWRP 原始内核）→ 拼装错误`，**符合预期拒绝** |
| hybrid 校验：合成 hybrid（stock 内核+TWRP ramdisk） | `--skip-device --image artifacts/stage/hybrid-test.img` | 退出码 0：`kernel_size == 16682232`、`内核版本串 == 4.4.78-perf-g075c3f9（stock 内核 ✓）`、`ramdisk_size=18886315 ≤ 32MiB` |
| hybrid 校验：stock 备份 | `--skip-device --image <备份>` | 退出码 0：`内核版本串 == 4.4.78-perf-g075c3f9` ✅ |

设备 `/cache/recovery-orig.img` 现已 staged（md5 `<stock-recovery-md5>` == 备份）——这是**留给 lead 的回滚源**，请勿当成垃圾清掉；`/cache/netrec.img`（测试假镜像）已删除。

---

## 4. 工具用法

三个脚本的共同约定：

- 设备默认 `192.168.2.100:5555`（覆盖：`--serial` 或环境变量 `ADB_SERIAL`）；
- 设备端 root 命令统一 `adb shell '/data/local/tmp/exploit1 0 "<cmd>"'`；
- 日志默认写 `artifacts/`（`flash-*.log`、`recover-orig-*.log`，git 忽略），可用 `--log-dir` 改；日志里包含**每条 adb 命令原文**，可复制复现；
- 临时/staging 大文件放在 `artifacts/stage/`（不要用 `/tmp`：本机每次 bash 调用 `/tmp` 是独立 tmpfs）。

### 4.1 `verify-recovery.sh`（只读）

> **只读工具**：没有 `--execute`，也没有 `--dry-run` 开关；只执行只读检查（host 镜像结构校验 + 设备侧 md5 回读），不会向任何分区写入。真正的写入只发生在 `flash-recovery.sh` / `recover-orig.sh` 显式 `--execute` 时（两者默认 dry-run）。

```bash
./tools/verify-recovery.sh                 # 校验 artifacts/netrec.img + 设备状态
./tools/verify-recovery.sh --skip-device   # 只校验 host 镜像/备份
./tools/verify-recovery.sh --quick         # 跳过 boot 分区 64MiB md5（省 ~5s）
./tools/verify-recovery.sh --no-root       # 跳过需要临时 root 的读分区操作
./tools/verify-recovery.sh --image X.img   # 指定镜像
```

检查项：镜像存在/大小 ≤67108864/`ANDROID!`/magic 直读/头字段（kernel_size、ramdisk_size、page_size、header_version、cmdline）/页对齐/头计算占用/截断检测/`file` 类型/**hybrid 硬约束（page=4096、kernel_size=16682232、ramdisk≤32MiB）**/**内核版本串（解压 kernel Image 后必须是 `4.4.78-perf-g075c3f9`，`4.4.78-perf+` 直接 FAIL）**；备份存在+大小+manifest md5；设备在线+sagit+by-name 链接+分区容量+当前分区 md5（== 备份）+前 64B md5+boot 分区 md5（== 备份）+cache/data 空间+root 对 /cache 写权限+已 staged 的回滚源。
退出码：0 PASS / 1 有 FAIL / 2 用法错误。

### 4.2 `flash-recovery.sh`（默认 dry-run）

```bash
./tools/flash-recovery.sh                                    # DRY-RUN：检查+打印计划（零写入）
./tools/flash-recovery.sh --image artifacts/netrec.img       # 指定镜像
./tools/flash-recovery.sh --rehearse                         # 演练：真 push/cp/md5 staging，不 dd
./tools/flash-recovery.sh --execute                          # 真刷写（交互输入 FLASH 确认）
./tools/flash-recovery.sh --execute --yes                    # 真刷写（自动化/非交互）
./tools/flash-recovery.sh --execute --yes --auto-rollback    # 写或校验失败时自动回滚
```

执行顺序（`--execute` 时）：

1. 安全断言（目标必须是 recovery；禁写名单 boot/system/modem）；
2. 前置检查：镜像结构（调 verify）、备份存在+md5+manifest、adb/机型/电量≥50%、分区容量、当前 recovery md5 记录、boot md5（== 备份）、/cache 与 /data 空间（**动态**：已 staged 的不重复占）、root 对 /cache 可写；
3. 本地镜像**页对齐 pad** 到 bs 整数倍，记 staging md5；
4. **先 staging 回滚源**：`/cache/recovery-orig.img`（md5 必须 == 备份；已存在正确则跳过 push）；
5. staging 新镜像：`adb push → /data/local/tmp` → 校验 → `root cp /cache/netrec.img` + `chmod 644` → 再校验（push 后、cp 后**双向**比对）；
6. 写入：`dd if=/cache/netrec.img of=<recovery> bs=4096 && sync && blockdev --flushbufs <recovery> && sync`，并核对 dd 报告字节数 == staging 大小；
7. 回读：`dd if=<recovery> bs=4096 count=<staging 页数> | md5sum` == staging md5；
8. 复核 boot 分区 md5 仍 == 备份；
9. 打印「reboot recovery / adb connect / 失败时回滚命令 / 长按电源回系统」，保留 `/cache/recovery-orig.img` 与 `/cache/netrec.img`。

失败时：自动做状态判定（前缀 md5 == 新镜像 → 其实已写入；全量 md5 == 备份 → 未写入；否则部分写入），**只有判定「未写入」才会自动重试（最多 3 次）**，部分写入立即转回滚；并打印回滚方法；`--auto-rollback` 会直接调用 `recover-orig.sh --execute --yes --use-cache`。
退出码：0 成功/dry-run 通过 / 1 前置失败（未写） / 2 用法 / 3 已尝试写但需人工处理 / 4 用户取消 / 5 自动回滚后结束。

### 4.3 `recover-orig.sh`（默认 dry-run）

```bash
./tools/recover-orig.sh                        # DRY-RUN：检查+打印回滚命令
./tools/recover-orig.sh --execute              # 真回滚（交互输入 RECOVER）
./tools/recover-orig.sh --execute --yes        # 自动化回滚
./tools/recover-orig.sh --execute --yes --use-cache   # 设备上已有回滚源，不重新 push
```

回滚源优先级：设备 `/cache/recovery-orig.img`（md5 == 备份则复用）→ 否则从 host 备份 push。
写后同样 sync/flushbufs + 全 64MiB 回读 md5 == 备份 + boot 未变复核。
退出码：0 成功/dry-run 通过 / 1 前置失败（未写） / 2 用法 / 3 已尝试写但需人工处理 / 4 取消。

---

## 5. 刷写 checklist（lead 执行时逐项打勾）

### 5.1 写前

- [ ] **镜像就绪且来自可信流水线**：`artifacts/netrec.img` 存在、`tools/verify-recovery.sh --image artifacts/netrec.img` 全 PASS；镜像 md5 与 R4 报告/构建日志一致；大小 ≤67108864 B 且未被截断。
- [ ] **hybrid 内核校验通过**：verify 输出 `kernel_size == 16682232`、`内核版本串 == 4.4.78-perf-g075c3f9`；若看到 `4.4.78-perf+` 或 kernel_size=14558571 → 说明混入了 TWRP 原始内核，**禁止刷写**，让 R4 用 stock 内核重拼。
- [ ] **备份盘已挂载**：`$HOME/mi6-backup/partitions/recovery.img` 可读、md5 == `<stock-recovery-md5>`（manifest 校验）。
- [ ] `tools/verify-recovery.sh` 全 PASS（尤其：当前 recovery md5 == 备份、boot md5 == 备份）。
- [ ] 电量 ≥50%（脚本检查，实测 87–91%），**不要边刷边充劣质充电器**；手机温度正常。
- [ ] 关闭 MIUI 自动更新/OTA（OTA 可能重写 recovery 分区）；不要同时跑其他会操作分区的脚本。
- [ ] 已知晓回滚三条路径（`recover-orig.sh` / 设备上 `/cache/recovery-orig.img` / 长按电源 10s 回系统）。
- [ ] 接受「刷完后 recovery 可能黑屏/循环」的后果：boot 未动，**能回系统**。
- [ ] 先跑 `--rehearse` 确认 staging 链路通（可选但推荐）。

### 5.2 写中

- [ ] 用 `./tools/flash-recovery.sh --image artifacts/netrec.img --execute`（或 `--execute --yes`），确认输出 `dd 完成: 67108864/… bytes`、`回读 md5 == 源 md5`、`boot 分区 md5 仍 == 备份`。
- [ ] 写入期间**不要拔网/关屏/动手机**；Wi-Fi adb 断线时先等 30s，脚本会报错并停止。
- [ ] 若出现 FAIL：立刻看脚本打印的状态判定与回滚命令；**不要**在状态不明时重复 `--execute`。

### 5.3 写后 / 验证顺序（重要）

> **验证顺序：先进 recovery 验 Wi-Fi/adb，再谈刷 ROM。**

1. `adb -s 192.168.2.100:5555 shell reboot recovery`（此后无线 adb 会断开）。
2. 等 60–120s：手机应进 recovery（屏幕出现 TWRP/自定义 UI）；在路由器 DHCP 列表或 `nmap -sn 192.168.2.0/24` 找新 IP。
3. `adb connect <新IP>:5555` → `adb devices` 显示该 IP 为 `device`。
4. 在 recovery 里跑网络自检：`ip addr`、`ping 192.168.2.1`、`adb shell getprop`；确认 Wi-Fi 确实由 recovery 自己连上（TWRP 内看到 `wlan0` 有 IP）。
5. **以上全通，才进入刷 ROM 步骤**（adb push ROM zip → TWRP install → 验证系统能起）。
6. 任何一步失败：按第 7 节处置，先回系统，不要继续刷。

---

## 6. 风险点（按严重度）

| # | 风险 | 影响 | 缓解 |
|---|---|---|---|
| 1 | **写入中途断电/断网/exploit 崩溃** | recovery 分区半写 → recovery 不能启动（**系统仍可启动**） | 电量≥50%；脚本一次 dd + sync + flushbufs 连续执行；写后回读；失败即回滚 |
| 2 | **镜像超 64MiB / 被截断 / 结构错** | 写入后 recovery 无法引导 | `verify-recovery.sh` 强制检查大小/头/截断；超限即 FAIL 不写 |
| 3 | **boot/system/modem/GPT 被误写** | 无 USB/fastboot 时可能**真砖**，无 EDL 兜底 | 脚本硬编码只允许 recovery；禁写断言；本手册全程只碰 recovery |
| 4 | **回滚源丢失**（/cache 被清、备份盘没挂载） | 无法从设备侧回滚 | 写前必须 staging `/cache/recovery-orig.img` 并校验；host 备份是最终回滚源；`recover-orig.sh` 会重新 push |
| 5 | **SELinux / 权限**：Enforcing 时 shell 读不了 `/cache`、普通 adb 写不了 `/cache` | 校验命令失败 | 所有 root 操作走 exploit；`/cache` md5 有 root 回退；staging 走 `/data/local/tmp` 再 root cp |
| 6 | **exploit 偶发失败（clobber retry）** | 单条 root 命令失败 | 只读命令 3 次重试；写命令不重试，失败后做状态判定再人工决定 |
| 7 | **hybrid 拼装错内核**（误用 TWRP 原始内核 `4.4.78-perf+` 或 kernel_size≠16682232） | recovery 起不来 / 起来了也 insmod 不了厂商 wlan.ko → 无 Wi-Fi | verify 强制 FAIL 拦截；TWRP 原始镜像 md5 `808d7a9d…` 已知会被拒；只接受 stock 内核 hybrid 镜像 |
| 7b | **模块签名 / vermagic**（wlan.ko 7MB / PKCS#7 签名 / stock 内核 4.4.78-perf-g075c3f9） | recovery 里 insmod 失败 → 没 Wi-Fi（但 recovery UI/adb-usb 仍在） | 与「刷 recovery 分区」本身无关；hybrid 用 stock 内核时 vermagic 天然匹配；失败不破坏系统，回滚即可 |
| 8 | **recovery 启动循环**（新 recovery 崩溃 → 自动重启进 recovery） | 无法直接进系统 | 长按电源 10s 强制断电 → 正常开机（boot 未动）→ 回滚 |
| 9 | **MIUI OTA** 后台重写 recovery | 刷完的 netrec 被覆盖 | 刷前关闭自动更新；刷后尽快验证 |
| 10 | **/cache 空间**：232MiB 需容纳 netrec.img + recovery-orig.img（≤128MiB） | staging 失败 | 脚本动态计算剩余需求（已 staged 的部分不重复占）+ 16MiB 余量 |

---

## 7. 失败表现与处置

| 现象 | 可能原因 | 处置 |
|---|---|---|
| `reboot recovery` 后黑屏/无反应（hybrid 起不来） | 新 recovery 内核/ramdisk 不兼容（如误用 TWRP 原始内核） | 长按电源 10s 强制重启 → 正常进系统 → 从 Android root 用原备份 dd 回 recovery（`recover-orig.sh --execute --yes`，md5 `<stock-recovery-md5>`）；boot 分区不动 |
| recovery 能进 UI 但 **Wi-Fi 连不上 / 没有 wlan0** | wlan.ko 未加载、固件路径/分区未 mount、wpa_supplicant 配置错 | recovery 内看 `/tmp/recovery.log`、`dmesg`；这**不影响回系统**；可先用 USB 缺省的 adb? （本机 USB 坏 → 直接长按电源回系统修镜像） |
| recovery 进了但 `adb connect` 失败 | adbd TCP 未起（`service.adb.tcp.port` 未设/init 未执行） | 同上；回系统后 `recover-orig.sh` 或改镜像重刷 |
| 屏幕循环重启 | recovery 启动即 panic，bootloader 反复进 recovery | 长按电源 10s 断电 → 正常开机键开机（不要按音量键进 recovery）→ 回滚 |
| `flash-recovery.sh` 报 `回读 md5 不一致` | 写入未生效/被缓存/设备状态异常 | 先 `verify-recovery.sh` 复核；仍不一致 → `recover-orig.sh --execute --yes`（回滚源已 staged） |
| adb 写入过程中断线 | Wi-Fi 抖动/设备重启 | 等设备恢复；`verify-recovery.sh` 判定状态；按 `flash` 打印的状态结论决定重试或回滚 |

**回系统方法（recovery 坏了也能用）**：**长按电源键 10 秒强制重启** → 正常开机进 Android（boot 分区未动）→ 无线 adb 恢复后跑 `recover-orig.sh --execute --yes`。设备上若仍有 `/cache/recovery-orig.img`（md5 已校验），`--use-cache` 免 push。

**回滚命令速查**：

```bash
# 推荐：host 脚本（默认 dry-run，加 --execute 真写）
./tools/recover-orig.sh --execute --yes               # 需要时自动 push 备份
./tools/recover-orig.sh --execute --yes --use-cache   # 设备上已有回滚源
# 等价设备端命令（adb 仍可用时）：
adb -s 192.168.2.100:5555 shell '/data/local/tmp/exploit1 0 "dd if=/cache/recovery-orig.img of=/dev/block/bootdevice/by-name/recovery bs=4096 && sync && blockdev --flushbufs /dev/block/bootdevice/by-name/recovery && sync"'
```

---

## 8. 当前设备状态（交接给 lead）

- **recovery 分区未刷写**：md5 仍 `<stock-recovery-md5>`（== 原始备份）；**boot 分区未动**：md5 仍 `b8129c8349e82de720b948dc241b88bb`。
- 设备 `/cache/recovery-orig.img` **已 staged 且 md5 校验通过**（64MiB，回滚源就绪）；`/cache/netrec.img`（测试假镜像）已删除。
- SELinux 当前为 **Permissive**（本次只读实测跑了 exploit 的副作用），重启即恢复 Enforcing。若要立刻恢复（root 下，由 lead 统一操作）：`echo 1 > /sys/fs/selinux/enforce`（不要用 `exploit1 0 "" enforce1`，不稳定）。
- 设备上已有 lead 的其他工作目录（`/cache/fw`、`/cache/rec`、`/cache/rec2`、`/cache/gpt_head.bin` 等），本流程不触碰。
- 测试证据日志：`artifacts/flash-*-dryrun.log`、`artifacts/flash-*-rehearse.log`、`artifacts/recover-orig-*-dryrun.log`、`artifacts/stage/test*.log`（均 git 忽略）。
- TWRP 基础镜像已就位：`artifacts/twrp-3.7.0_9-0-sagit.img`（sha256 `d9e04326…`，md5 `808d7a9d…`）；**其原始内核是 `4.4.78-perf+`、kernel_size=14558571，不能直接刷**，必须由 R4 与 stock 内核（16682232）+ 注入后的 TWRP ramdisk 重拼成 hybrid，并用 verify 的 kernel 检查确认。

**lead 真正刷写前需确认**：① `artifacts/netrec.img` 已产出且 verify 全 PASS（尤其 md5 记录进构建日志）；② 本手册第 5.1 节 checklist；③ 写前再跑一次 `verify-recovery.sh`（确认设备仍是「recovery==备份、boot==备份」）；④ 刷写用 `--execute --yes`（或交互 `--execute`），**不要**加任何绕过参数；⑤ 刷完按第 5.3 节顺序只验证 Wi-Fi/adb，通之前不刷 ROM。

---

## 9. 附录：关键命令速查

```bash
# 0) 设备在线
adb connect 192.168.2.100:5555 && adb -s 192.168.2.100:5555 get-state

# 1) 只读体检（host+device）
./tools/verify-recovery.sh --image artifacts/netrec.img

# 2) 演练 staging（不写分区）
./tools/flash-recovery.sh --image artifacts/netrec.img --rehearse

# 3) 真刷写（先 dry-run 看一遍，再执行）
./tools/flash-recovery.sh --image artifacts/netrec.img
./tools/flash-recovery.sh --image artifacts/netrec.img --execute --yes

# 4) 重启进 recovery 并验证网络（先 Wi-Fi/adb，后 ROM）
adb -s 192.168.2.100:5555 shell reboot recovery
# 60-120s 后：
adb connect <手机新IP>:5555 && adb devices

# 5) 失败回滚（默认 dry-run）
./tools/recover-orig.sh
./tools/recover-orig.sh --execute --yes --use-cache

# 6) 回系统（recovery 坏时）：长按电源 10 秒
```

关键路径：

- 镜像：`$HOME/mi6-netrec/artifacts/netrec.img`（R4 产出）
- 备份：`$HOME/mi6-backup/partitions/{recovery,boot}.img`
- 设备回滚源：`/cache/recovery-orig.img`
- 脚本：`tools/{verify-recovery,flash-recovery,recover-orig}.sh`
- 日志：`artifacts/flash-*.log`、`artifacts/recover-orig-*.log`

## 10. 变更记录

- 2026-12-12 22:1x（r5-flash-safety）：首版。脚本 3 个 + 本手册；完成只读实测（md5 一致、boot 一致、toybox dd 限制、staging/rehearse 链路、execute 守卫）；设备零写入。
- 2026-12-12 22:15+（r5-flash-safety）：按 lead 更新，verify 增加 hybrid 硬约束（page=4096 / kernel_size=16682232 / ramdisk≤32MiB）与内核版本串检查（stock `4.4.78-perf-g075c3f9`，`4.4.78-perf+` 直接 FAIL）；用 TWRP 原始镜像（FAIL）与合成 hybrid（PASS）双向实测；recover-orig 回滚说明补充 hybrid 起不来的处置。

---

## 10. R32 补充：GUI v3 / Web 控制台共用安全规则（2026-12-19）

- **入口**：设备端 GUI v3 与 PC Web 控制台（`http://<device-ip>:8080`，6 位连接码登录）都通过
  `netrec-ctl.sh` 刷写/备份/恢复，并与命令行工具共享同一操作锁（同一时刻只允许一个 `flash`/
  `backup`/`backup-stream`/`restore`）。
- **默认安全**：目标白名单仅 `boot`/`recovery`/`system`；试运行默认不写设备；正式刷写/恢复须
  `confirm=1`，`system` 另须 `danger_ack=1`（勾选风险 + 长按 2 秒）；写入后从目标分区回读并比对
  md5（不一致 `verify-failed`）；`boot`/`recovery` 正式写前默认自动快照旧分区；boot/recovery 镜像
  须通过 Android bootimg 头校验；`system` 备份只允许直接保存到电脑（`stream-only`）。
- **设备容量**：`/cache` 约 256 MiB；`/images` 为 init 挂载的 4 GiB tmpfs（重启清空）；目标分区按
  sysfs `PARTNAME` 动态解析（真机 boot/recovery 64 MiB、system 5 GiB），`/api/status.partitions`
  暴露真实容量。Web 上传上限 4 GiB（RAM 暂存预留 256 MiB），完整 5 GiB raw system 镜像不能经
  Web/RAM 暂存后刷写，请使用流式备份。
- **真机验证边界**：R32 真机只实际写入 recovery（写前快照 + 写后回读校验）；boot/system 仅验证
  image-check、审核、危险确认门控、试运行、取消与互斥，未在真机写入 userdata/boot/Android。
- **构建/测试**：详见 [docs/gui-v3.md](gui-v3.md)；`test-ctl-v3.sh` 433、`test-ctl-flash.sh` 71、
  `test-ctl-misc.sh` 26、`netrec-web/tests/test-web.sh` 352、`selftest-host.sh` 53/53。
