# Nura netrec initramfs 启动审计（R15 · task-16）

> 审计员：r15-boot-audit　日期：2026-12-13 03:1x–03:3x　**纯主机审计：未改代码、未操作手机**
>
> 对象：
> - 工作树：HEAD `e596a3d` + lead 未提交修复（`tools/nura/{init,netrec-common.sh,netrec-net.sh,etc/netrec/netrec.conf}`）
> - 镜像：`artifacts/nura/netrec-nura.img`（19,275,776 B，md5 `10d32976b6d8521b81c7f26eb614cf0d`，2026-12-13 03:14 构建，ramdisk 861 项）
> - 对比基线：`artifacts/nura-boot1..4/` 四次真机启动日志
>
> **结论：当前 artifact 不能直接刷。** P0×3（其中 1 条会让 PID 1 在 watchdog 之前直接 panic/黑屏）；P1×9 会在 P0 修好后继续静默降级；P2×9 为诊断/健壮性问题。全部证据可用 §7 的命令在 host 复现。
>
> **R25 注（2026-12-17）**：本文是 R15 时点的历史审计记录；文中出现的 `timeout_s=150` / `NETREC_TIMEOUT=150` 是当时的旧值/配置漂移现象，R23/R25 已将 `NETREC_TIMEOUT` 统一为 **240**（conf、common 默认、watchdog、构建报告与文档）。

---

## 0. TL;DR 清单

| # | 优先级 | 问题 | 后果 |
|---|---|---|---|
| P0-1 | **P0** | `/init` L19 `exec </dev/console>` 在任何 `mkdir` 之前；当前 ramdisk **没有 /dev**，内核 `CONFIG_DEVTMPFS_MOUNT=n` 不自动挂 devtmpfs；busybox ash 对 exec 重定向失败是致命的 | 内核 `Warning: unable to open an initial console.` → /init 第 19 行失败 → **PID 1 退出 → kernel panic**；watchdog 不启动、/cache 无日志、黑屏 |
| P0-2 | **P0** | 挂载点目录创建时序错：`/dev/pts /dev/shm` 在 `mount devtmpfs /dev` **之前**建（随后被 devtmpfs 覆盖）；`/sys/kernel/debug /sys/fs/pstore` 在 `mount sysfs /sys` 之前建（随后被 sysfs 覆盖） | devpts/debugfs/pstore 挂载全部静默失败（`2>/dev/null`）：SSH **无 pty**；rproc deferred/debugfs 诊断全空 |
| P0-3 | **P0** | 挂载失败只 `echo WARN` 到 console 并继续（/init L36–42），后续所有检查都没有前置断言 | 正是本次事故模式：/proc /sys 全空仍跑完整流程，pidof/netstat/rproc/`/sys/class/net` 全部假阴性，直到 watchdog 240 s 才回 Android，看起来像"wifi 起不来" |
| P1-1 | P1 | build 脚本不创建挂载点空目录、cpio 无空目录、静态闸门不检查目录/shell 语法/脚本清单 | 同类问题在任何一次干净重建都会重现（本次即回归） |
| P1-2 | P1 | `netrec-common.sh` L74–81 `run_capture` 的 `_rc=$?` 在 `if` 之后取到恒 0；失败也 `return 0` | `modprobe` 失败被当成功，日志谎报 `rc=0` |
| P1-3 | P1 | `start_daemons` 在 rproc 可用前启动 `rmtfs -s`；rmtfs 源码在 `rproc_init()` 失败时直接 `return 1`（退出），脚本却打印"started pid"且不校验 | rmtfs 实际没在跑，modem/EFS 链路静默缺失；pd-mapper 同类风险 |
| P1-4 | P1 | `CONFIG_INPUT_EVDEV=m` 且无 udev；`load_base_modules` 不 `modprobe evdev` | `/dev/input/event*` 永不出现 → **触屏 GUI 永远 touch=none**（boot1–4 gui.log 已证实） |
| P1-5 | P1 | `dropbear -R -B ...`：`-B` 的真实含义是 **Allow blank password logins**（不是后台/不 fork）；且缺 `-E`，dropbear 默认写 syslog（镜像无 syslogd） | sshd 失败时日志里没有任何原因（boot3 "did not listen (see log)" 但 log 里为空）；另外误开了空密码登录开关 |
| P1-6 | P1 | `use_cache_log` 只判断 `mountpoint` 不判断可写；`mount_cache_dev` 允许 ro 回退 | 一旦 cache 只能 ro 挂载，LOG 切到不可写路径，之后**所有日志静默丢失** |
| P1-7 | P1 | watchdog 在 cache 挂载之前启动并固化 `LOG=/tmp/...`；init 之后 export 不影响已启动子进程 | `WATCHDOG/BCB` 等关键行不进 /cache，重启后丢失，事故不可复盘 |
| P1-8 | P1 | 240 s 固定 deadline + 失败路径（rproc_wait 90 + reload 30 + modem retry 40 + wlan 40 + wifi 65 ≈ 265 s）超过 deadline；GUI 又要等全部网络流程结束才启动 | 失败轮次在 230 s 才走到 GUI，240 s 被 watchdog 打断；用户全程无反馈 |
| P1-9 | P1 | `/sys` 缺失时 netrec-devs 发现全空，只靠 conf 里的 sda16/sde41/sda9 硬编码 fallback 兜底 | 日志只写 "misc: NOT found by discovery, fallback /dev/sda9"，易误判为 GPT 变了；degraded 状态没有显式记录 |
| P2-1 | P2 | `CONFIG_PSTORE` 未开启，`mount -t pstore`（/init L34）永远失败并隐藏 | /init 前 panic 没有 pstore 观察通道（preaudit 风险 5 依旧）；建议删 mount 或内核开 ramoops |
| P2-2 | P2 | diag-router 需要 `/dev/ffs-diag`（configfs+functionfs，镜像未挂 configfs） | 每次启动固定报错噪音；不用就删，要用就补 configfs+ffs |
| P2-3 | P2 | `CONFIG_RTC_HCTOSYS not set` + `RTC_DRV_PM8XXX=m` 未加载 → 系统时间 1970 | 日志时间 00:00:01、/cache 文件 mtime 1970（真机日志已见），不影响联网，影响取证排序 |
| P2-4 | P2 | busybox applet / 外部工具全量核对结论：**不缺**（305 applets；wpa_cli 在 /sbin，iw 在 /usr/sbin；mdev 未用、devtmpfs 代替） | 无需改动；建议做成构建闸门（见 §6） |
| P2-5 | P2 | 硬编码 fallback（/dev/sda16 /dev/sde41 /dev/sda9）掩盖发现失败 | 建议 discovery 失败时 `status_set DISCOVERY=fallback` + console WARN |
| P2-6 | P2 | rootfs 缺 `/var/run /var/tmp /etc/mtab` | busybox mount/umount 用 `/proc/mounts` 兜底（已实测 OK），但建议 mkdir + `/var/run -> /run` |
| P2-7 | P2 | PID 1 不 reap 子进程（无 `wait`/CHLD trap） | 后台 shell/sshd/gui 退出留僵尸；目前量小无实害 |
| P2-8 | P2 | 配置/报告漂移：build report 写死 `timeout_s=150` vs conf 240；`NETREC_SSH_PORTS` 未被 start_sshd 使用；`start_wlan` 失败仍死等 40 s；GUI hooks（wifi-start.sh 等）未进镜像 | 误导 + GUI"Wi-Fi 重连/SSH"按钮显示"脚本未配置"（与 R15b/R15c 相关） |
| P2-9 | P2 | 可选硬化：用 `tools/cpio_newc.py` 在 build 时写入 `dev/`、`dev/console`(5:1)、`dev/null`(1:3) 条目（cpio newc 可直接编码 rdev，无需 root mknod） | 与 P0-1 的 guard 双保险，让内核在 exec 前就能拿到 console |

---

## 1. 事实基线（全部在 host 侧复核）

### 1.1 当前 artifact 的 ramdisk
```
$ python3 tools/bootimg.py unpack artifacts/nura/netrec-nura.img -o /tmp/img
$ gzip -dc /tmp/img/ramdisk | cpio -it --quiet | wc -l           # 861
$ gzip -dc /tmp/img/ramdisk | cpio -it --quiet | grep -E '^(dev|proc|sys)(/|$)'   # 无输出
$ md5sum /tmp/img/x/init tools/nura/init                          # 14594bfb… 相同（=lead 修复版）
```
→ 顶层只有 `bin etc images init lib root sbin usr var`；**没有 dev/proc/sys/run/tmp/cache 等任何挂载点目录**（`artifacts/nura/netrec-nura.contents.txt` 同样没有）。

### 1.2 内核（pmOS 6.0.0 #4，从镜像 kernel 段抽 IKCONFIG 得出，与 apk 内 `boot/config` 逐字节一致）
| 配置 | 值 | 影响 |
|---|---|---|
| `CONFIG_DEVTMPFS` | y | 可用 |
| `CONFIG_DEVTMPFS_MOUNT` | **not set** | **initramfs 启动时内核不会自动挂 /dev**；/dev/console 必须由 ramdisk 或 /init 提供 |
| `CONFIG_PROC_FS` / `CONFIG_SYSFS` / `CONFIG_TMPFS` | y | 均可用 |
| `CONFIG_DEBUG_FS` | y | pstore 之外唯一的早期诊断入口（需正确 mkdir） |
| `CONFIG_PSTORE` | **not set** | pstore 不存在 |
| `CONFIG_INPUT_EVDEV` | **=m** | 无 udev 时必须显式 modprobe，否则没有 `/dev/input/event*` |
| `CONFIG_VT` / `VT_CONSOLE` / `VT_HW_CONSOLE_BINDING` / `FRAMEBUFFER_CONSOLE` / `DRM_FBDEV_EMULATION` | y | console=tty1、GUI 可 unbind fbcon |
| `CONFIG_DRM_MSM` | =m | /init 后台 modprobe msm 后才有 /dev/fb0 |
| `CONFIG_UNIX98_PTYS` | y | 只要 /dev/pts 挂上就能开 pty |
| `CONFIG_MODULE_SIG` | not set | 模块加载无签名限制 |
| `CONFIG_FW_LOADER_USER_HELPER` | not set | 内核直接读 /lib/firmware（含软链到 /firmware），split 固件方案成立 |
| `CONFIG_RTC_HCTOSYS` | not set | 时间保持 1970（日志 `[00:00:01]` 即源于此） |

抽取方法见 `recon/r15-notes.md` §2。

### 1.3 四次真机日志（boot1–4）的判定
- 四次 dmesg 都有 `Run /init as init process`，且**都没有** `Warning: unable to open an initial console.` —— 说明那四次启动的内核成功打开了 `/dev/console`，即**那些 ramdisk 里有 /dev**（当前 03:14 artifact 没有 → 这是干净重建引入的回归；历史镜像里 /dev 的来源见 `recon/r15-notes.md` §8 未决项）。
- boot3（`nura-boot3/netrec.log`）：`modules: mss remoteproc device not found yet`、`pd-mapper: failed to open remoteproc class: No such file or directory`、`Failed to get rprocfd`、`ls: /sys/class/remoteproc/: No such file or directory`、`cmdline:` 为空、`sshd: dropbear did not listen`、`net: bring-up incomplete: modem= wlan=no ip=no ssh=no`、`init: network NOT online`。
- 同一次 boot 的 dmesg 却显示 `remoteproc remoteproc0: 4080000.remoteproc is available`（17.2 s）与 rmi4 input 注册（17.3 s）→ **设备在、只是 /sys 没挂**。
- boot4 新增诊断行：`sysfs: classes=0 remoteproc_class=no net_class=no`。
- boot1–4 的 gui.log：`no evdev touchscreen found`，且 GUI 被反复拉起（pidof 依赖 /proc → 恒失败）。
- 启动时序（boot3）：17 s 模块 → rproc_wait 90 s → 108 s 失败 → reload 30 s → 139 s → modem retry 40 s → 179 s → ath10k 40 s → 219 s → dropbear → 230 s 放弃 → 240 s watchdog 回 Android。

### 1.4 host 侧行为测试（目标 aarch64 `busybox.static` + qemu-aarch64-static，详见 recon 笔记）
1. `exec </no/such/console >…`：busybox ash **退出 rc=1**，后续语句不执行；stdin/out/err 全关闭时同样退出。
2. 加 guard `[ -c /dev/console ] && exec …`：继续执行 rc=0。
3. /proc 被 tmpfs 遮住时：`pidof` rc=1 无输出；`netstat -lnt` 只打印表头 rc=0；`mountpoint` 仍基于 stat 正常工作；`ip` 走 netlink 正常。
4. overlay 挂载语义：先建子目录再 `mount tmpfs` 到父目录 → 子目录消失（ls 0 项）；对消失路径 `mount devpts` → `mount point does not exist` rc=32；在挂载后的 fs 里 mkdir 再挂 → OK。

---

## 2. P0 问题（刷机前必须修）

### P0-1　PID 1 在 /dev 存在之前 `exec`，当前镜像必 panic

**症状**
刷入 03:14 的 artifact 后：内核打印 `Warning: unable to open an initial console.`，随后 `/init` 第 19 行 `exec </dev/console >/dev/console 2>&1` 失败；busybox ash 对 special builtin 的重定向失败是**致命错误**（实测进程直接退出，见 §1.4-1），PID 1 退出 → 内核 `Attempted to kill init!` / `No init found` 类 panic。最终表现：黑屏、无 watchdog、/cache 无任何日志，只能长按电源回 Android。

**根因（证据链）**
- `tools/nura/init:19` `exec </dev/console >/dev/console 2>&1` —— 在任何 `mkdir` 之前。
- `tools/nura/init:26-30` 才 `mkdir -p … /dev …` 并 `mount -t devtmpfs devtmpfs /dev`；顺序反了。
- 当前 artifact ramdisk 无 `dev` 条目（§1.1），且 `CONFIG_DEVTMPFS_MOUNT not set`（§1.2）→ 内核在 run /init 前无处找 `/dev/console`。
- 内核 Image 里有 `Warning: unable to open an initial console.` 字符串，行为与内核常规一致（打开失败只告警、/init 无 0/1/2 fd）。
- boot1–4 dmesg 无此告警 → 历史镜像有 /dev；当前是回归。

**最小修复**（`tools/nura/init`，重排 + guard，其余逻辑不动）
```diff
-PATH=/bin:/sbin:/usr/bin:/usr/sbin
-export PATH
-umask 022
-# kernel hands PID 1 an open /dev/console fd; make all output default there
-exec </dev/console >/dev/console 2>&1
-
-# ---------------------------------------------------------------- mounts ---
-# The initramfs rootfs is a bare Alpine root: /proc, /sys, /dev, /run, ... do
-# NOT exist unless we create them.  Mounting onto a missing directory fails
-# silently and breaks /sys/class/remoteproc, /proc (pidof), /dev/input, ...
-# so create every mount point first, then verify each mount.
-mkdir -p /proc /sys /dev /dev/pts /dev/shm /run /tmp /cache /firmware \
-         /root /etc/dropbear /mnt /images /var/log /sys/kernel/debug /sys/fs/pstore
+PATH=/bin:/sbin:/usr/bin:/usr/sbin
+export PATH
+umask 022
+
+# ---------------------------------------------------------------- mounts ---
+# 1) everything is created first: the initramfs rootfs is a bare Alpine root
+mkdir -p /proc /sys /dev /run /tmp /cache /firmware /root /etc/dropbear \
+         /mnt /images /var/log /var/tmp /var/run
+
+# 2) /dev must exist BEFORE the console takeover: without CONFIG_DEVTMPFS_MOUNT
+#    the kernel cannot open /dev/console, and a failed `exec` redirection kills
+#    busybox ash -> PID 1 exits -> panic.  Retry once, then fall back.
+i=0
+while ! mount -t devtmpfs -o mode=0755 devtmpfs /dev 2>/dev/null; do
+    i=$((i + 1))
+    [ "$i" -ge 3 ] && { echo "FATAL: devtmpfs not mounted" >/dev/console 2>/dev/null; sync; reboot -f; }
+    sleep 1
+done
+# 3) take over the console only when the node really exists (never fail this exec)
+[ -c /dev/console ] && exec </dev/console >/dev/console 2>&1
+
+# 4) mount points that must be created *on* the mounted filesystems
+mkdir -p /dev/pts /dev/shm /run /tmp
+mount -t proc -o nosuid,nodev,noexec proc /proc
+mount -t sysfs -o nosuid,nodev,noexec sysfs /sys
+mkdir -p /sys/kernel/debug
+mount -t devpts -o gid=5,mode=0620 devpts /dev/pts 2>/dev/null
+mount -t tmpfs tmpfs /run 2>/dev/null
+mount -t tmpfs tmpfs /tmp 2>/dev/null
+mount -t debugfs -o mode=0700 debugfs /sys/kernel/debug 2>/dev/null
```
（完整固定写法见 §5；`pstore` 已删，理由 P2-1。）

**验证**
```bash
# host：ramdisk 里应出现 dev/proc/sys（若按 §6 也在 build 里建目录，可双重保证）
gzip -dc artifacts/nura/netrec-nura.ramdisk.cpio.gz | cpio -it --quiet | grep -E '^(dev|proc|sys)$'
# 真机首启：dmesg 不出现 "unable to open an initial console."；/cache/nura-netrec.log 第一行存在
```

---

### P0-2　子挂载点被覆盖挂载隐藏 → devpts/debugfs/pstore 静默挂载失败

**症状**
即使 P0-1 修好（mkdir 在 exec 之前），/init L26 预建的 `/dev/pts /dev/shm` 会在 L30 `mount -t devtmpfs devtmpfs /dev` 后消失；L31 `mount -t devpts devpts /dev/pts 2>/dev/null` 因挂载点不存在失败且无输出。同理 L27 预建的 `/sys/kernel/debug /sys/fs/pstore` 在 L29 sysfs 挂载后消失，L34/L35 的 pstore/debugfs 挂载静默失败。

**后果**
- SSH 无 pty：OpenSSH 默认请求 pty，dropbear 分配失败（`/dev/pts/N` 不存在）→ "PTY allocation request failed"，交互 shell 没有行编辑/窗口控制（scp 不受影响，所以很容易被误判为"ssh 正常"）。
- debugfs 缺失：`dump_rproc_topology`/`dump_modem_diag` 里的 `/sys/kernel/debug/devices_deferred` 永远空（rproc deferred probe 诊断失效）。
- pstore 本来就不存在（P2-1），但挂载点缺失会让"以后开了 pstore 也不生效"。

**根因**
`tools/nura/init:26-35` 的 mkdir 列表在覆盖挂载之前；P0-1 的修复若照抄现有列表会把这个 bug 原样带过去（所以 §5 的固定写法把子目录 mkdir 放在各自挂载之后）。

**host 复现实验**（§1.4-4）
```
先建 dir/sub 再 mount tmpfs 到 dir → sub 消失；mount devpts dir/sub → "mount point does not exist" rc=32；
在挂载后的 dir 里 mkdir sub 再 mount → OK
```

**最小修复**：即 §5 固定写法（mkdir 子目录在 devtmpfs/sysfs 之后），另外给 devpts 挂载加显式校验：
```sh
mount -t devpts -o gid=5,mode=0620 devpts /dev/pts 2>/dev/null
mountpoint -q /dev/pts || echo "mount: WARN /dev/pts NOT mounted (ssh pty will fail)" >/dev/console
```

**验证**：真机 `mountpoint -q /dev/pts; echo $?`；`ssh root@192.168.2.240` 能分配 tty（提示符/行编辑正常）；`ls /dev/pts` 非空。

---

### P0-3　挂载失败只 WARN 不中止 → 全链路假阴性（本次事故的放大器）

**症状**
/init L36–42 只把缺失的挂载点打到 console，随后继续跑：cache/固件发现退到硬编码 fallback，`pidof`/`netstat`/`rproc_find`/`[ -d /sys/class/net/… ]`/`mountpoint -q` 全部变成假阴性，watchdog 240 s 后才回 Android。表面上像"wifi 固件问题"，实际是 /proc /sys 没挂。

**根因**
`tools/nura/init:36-42` 的检查只 warn；且检查集合不含 `/dev/pts`、`/sys/kernel/debug`。下游没有一个统一断言入口。

**最小修复**
```diff
-for _m in /proc /sys /dev /tmp /run; do
-    if mountpoint -q "$_m" 2>/dev/null; then
-        :
-    else
-        echo "mount: WARN $_m is NOT mounted" >/dev/console 2>/dev/null
-    fi
-done
+mount_ok() { mountpoint -q "$1" 2>/dev/null || grep -q " $1 " /proc/mounts 2>/dev/null; }
+_fatal=0
+for _m in /dev /proc /sys; do
+    if ! mount_ok "$_m"; then _fatal=1; echo "mount: FATAL $_m NOT mounted" >/dev/console 2>/dev/null; fi
+done
+for _m in /dev/pts /run /tmp /sys/kernel/debug; do
+    mount_ok "$_m" || echo "mount: WARN $_m NOT mounted" >/dev/console 2>/dev/null
+done
+if [ "$_fatal" = 1 ]; then
+    # 无法依赖 /dev 写 BCB；立刻 reboot 是唯一逃生路径（配合 P1 的 watchdog 修复）
+    echo "FATAL: critical mounts missing -> reboot -f" >/dev/console 2>/dev/null
+    sync; sleep 1; reboot -f
+fi
```
（`mount_ok` 加 `/proc/mounts` 兜底是因为 boot1–4 的经验：`mountpoint` 基于 stat 可用，但如果连 stat 语义都异常时仍能兜底。）

**验证**：host 上故意用一个缺 `dev/` 的 rootfs 重建 cpio → 应看到 `FATAL` + reboot，而不是继续；真机首启日志有 `mount: FATAL` 时不会再出现后续 "modules:" 行。

---

## 3. P1 问题（P0 修好后仍然会静默降级）

### P1-1　build 不建挂载点目录 / cpio 无空目录 / 静态闸门不管这些

**症状**：任何一次干净构建（`build-nura-recovery.sh:239` `rm -rf "$ROOT"`）都会回到"没有 /proc /sys /dev 目录"的状态；本次事故正是这个回归。P0-1/P0-2 的运行时 mkdir 能兜住挂载，但兜不住"内核在 /init 之前打开 /dev/console"，也挡不住下次有人再改乱顺序。

**根因**
- `build-nura-recovery.sh:339-352`（step 6）只 `install` 文件，不建挂载点空目录；
- `:392-406`（step 7 gates）不检查目录、不检查 `/etc/netrec/*.sh`、不做 shell 语法门；
- `:411-424`（step 8）直接 `find .` 打包；
- `:426-439`（required 清单）没有目录项，也漏了 `netrec-{common,devs,fw,net}.sh`。

**最小修复**（build 脚本，加在 step 6 末尾 / step 7）
```diff
 install -m 0644 "$NURA_DIR/etc/profile" "$ROOT/etc/profile"
+
+# --- mount-point dirs: /init creates them too, but they must be in the cpio
+#     (defense in depth; also keeps the ramdisk inspectable and makes the
+#      static gate below meaningful) ---------------------------------------
+for _d in proc sys dev dev/pts dev/shm run tmp cache firmware mnt images \
+          var/log var/tmp var/run; do
+    install -d "$ROOT/$_d"
+done
```
```diff
 # step 7 gates 里 append
+for _d in proc sys dev run tmp cache firmware mnt images; do
+    grep -qxF "$_d" "$WORK/ramdisk-files.txt" || die "ramdisk missing mount dir /$_d"
+done
+for _s in init etc/netrec/netrec-common.sh etc/netrec/netrec-devs.sh \
+          etc/netrec/netrec-fw.sh etc/netrec/netrec-net.sh; do
+    qemu-aarch64-static -L "$ROOT" "$ROOT/bin/busybox.static" sh -n "$ROOT/$_s" \
+        || die "shell syntax error: /$_s"
+done
```
**验证**：重建后 `cpio -it | grep -x dev` 命中；删掉 `install -d "$ROOT/dev"` 后 build 必须在 gate 处失败。

---

### P1-2　`run_capture` 返回值恒 0（modprobe 失败被吞）

**症状**：`load_base_modules` 里所有 `run_capture modprobe …` 失败时既不记录真实 rc，也返回 0；日志出现 `^ command failed (rc=0)` 这种自相矛盾的行（ash 下 `if "$@"; then …; fi` 之后 `$?` 是 if 的 0）。

**根因**：`netrec-common.sh:74-81`。
```sh
run_capture() { if "$@" >>"$LOG" 2>&1; then return 0; fi; _rc=$?; …; return $_rc; }
```
**最小修复**
```diff
 run_capture() {
-    if "$@" >>"$LOG" 2>&1; then
-        return 0
-    fi
-    _rc=$?
+    if "$@" >>"$LOG" 2>&1; then
+        return 0
+    else
+        _rc=$?
+    fi
     log "  ^ command failed (rc=$_rc): $*"
     return $_rc
 }
```
**验证**：host 用目标 busybox `sh` 跑 `run_capture false; echo $?` → 现在应为 1；真机日志不再有 `(rc=0)` 的矛盾行。

---

### P1-3　rmtfs 在 rproc 可用前启动 → 直接退出；"started pid" 是假的

**症状**：boot3/4 日志 `Failed to get rprocfd`，但下一行仍写 `daemon: rmtfs -s -P -r started pid 454`；实际 rmtfs 已退出，modem EFS 链路缺失，且没人发现。

**根因**
- `netrec-net.sh:132-155`（start_daemons）在 `load_base_modules` 之后立即启动 daemons，rproc 可能尚未 probe 完；
- `rmtfs.c:531-537`（`-s`）在 `rproc_init()` 失败时 `fprintf("Failed to get rprocfd"); return 1;` → 进程退出（源码已在 `r12-src/r13/rmtfs-src/rmtfs.c` 核对）；
- 启动后没有 `pidof` 校验（且旧镜像里 /proc 未挂，pidof 也不可用）。

**最小修复**
```diff
 if ! pidof rmtfs >/dev/null 2>&1; then
     rmtfs -s -P -r >>"$LOG" 2>&1 &
     log "daemon: rmtfs -s -P -r started pid $!"
 fi
+sleep 1
+if ! pidof rmtfs >/dev/null 2>&1; then
+    log "daemon: rmtfs died at start (rproc not ready?) - retry after rproc_wait"
+    rproc_wait 30 >/dev/null 2>&1 || true
+    rmtfs -s -P -r >>"$LOG" 2>&1 &
+    log "daemon: rmtfs retry pid $!"
+fi
```
pd-mapper / diag-router 同样加 "启动后 1 s 校验 pidof，失败重试一次"（diag-router 的根因见 P2-2）。

**验证**：真机日志出现 `daemon: rmtfs verified`；`netrec-ctl status` 里 `pidof rmtfs`；modem 起来后 `rmtfs` 仍存活。

---

### P1-4　`evdev` 模块从不加载 → /dev/input 永远不存在 → GUI 触摸死

**症状**：boot1–4 `gui.log` 全部 `no evdev touchscreen found (use --touch /dev/input/eventN)`；dmesg 里 rmi4 已注册 `input4/input5`（Synaptics S3330），但 `/dev/input/event*` 不存在。

**根因**
- `CONFIG_INPUT_EVDEV=m`（§1.2）；镜像内无 udev，设备注册不会触发 kmod 自动加载（`CONFIG_UEVENT_HELPER_PATH=""`）；
- `netrec-net.sh:109-130` 只 `modprobe qcom_hwspinlock/smp2p/qcom_q6v5_mss/qrtr/qrtr-smd/rmtfs_mem/msm/i2c-qup/rmi_i2c`，没有 `evdev`；
- boot3 dmesg 的 `Modules linked in:` 列表里没有 `evdev`，可直接证明。

**最小修复**
```diff
     ( modprobe i2c-qup >>"$LOG" 2>&1; modprobe rmi_i2c >>"$LOG" 2>&1; \
+      modprobe evdev >>"$LOG" 2>&1; \
       log "modules: touch (qup+rmi4+evdev) loaded" ) &
```
**验证**：真机 `ls /dev/input/event*`、`cat /sys/class/input/event*/device/name`（应有 `Synaptics S3330`）、GUI 日志 `[platform] touch device /dev/input/eventN`。
**附注（非本任务写作用域）**：`tools/nura/netrec-gui.sh:56` 的设备名匹配是大小写敏感的 `*synaptics*`，匹配不到 `Synaptics S3330`；但 GUI 二进制自身会扫 `/dev/input/event*` 并用 EVIOCGABS 自检（`gui/src/platform/platform_fbdev.c:180-198`），所以 evdev 加载后触摸仍应可用。launcher 的匹配修复属 R15b（task-17）。

---

### P1-5　dropbear 参数错误：`-B` = 允许空密码登录；缺 `-E` 导致 sshd 错误不可见

**症状**：boot3 `sshd: dropbear did not listen (see log)`，但 `$LOG` 里没有任何 dropbear 输出，无法知道是 bind 失败、hostkey 生成失败还是别的原因。

**根因**
- `netrec-net.sh:252`：`dropbear -R -B -p 22 -p 2222 -P /run/dropbear.pid`；
- 从镜像内 dropbear 二进制的 usage 串核对：`-B  Allow blank password logins`、`-E  Log to stderr rather than syslog`、`-F  Don't fork into background` —— 当前用 `-B` 并没有"后台/不 fork"的含义（dropbear 默认后台），却误开了空密码登录；同时没加 `-E`，错误全进不存在的 syslog。

**最小修复**
```diff
-dropbear -R -B -p 22 -p 2222 -P /run/dropbear.pid >>"$LOG" 2>&1
+dropbear -R -E -p 22 -p 2222 -P /run/dropbear.pid >>"$LOG" 2>&1
```
（如要彻底避开后台语义不确定性，可 `dropbear -R -F -E … &` 再由 supervision 保活。）

**验证**：故意占用 22 端口后启动 → 日志里应出现 `Error binding local address …`；`grep dropbear /cache/nura-netrec.log` 有内容。

---

### P1-6　cache 只读回退时，日志会静默丢光

**症状**：`mount_cache_dev` 按 `rw → rw,noload → ro → ro,noload` 回退（`netrec-devs.sh:85-96`）；一旦只能 ro 挂载，`use_cache_log` 仍把 `LOG` 切到 `/cache/nura-netrec.log`，之后 `log()` 全部 `2>/dev/null` 静默失败，`dump_dmesg` 也写不进 /cache —— 事故现场变空白。

**根因**：`netrec-common.sh:92-101` 只 `mountpoint -q`，不检查可写。

**最小修复**
```diff
 use_cache_log() {
-    if mountpoint -q "$CACHE_DIR" 2>/dev/null; then
+    if mountpoint -q "$CACHE_DIR" 2>/dev/null && [ -w "$CACHE_DIR" ]; then
         cp -f "$LOG" "$CACHE_DIR/$NETREC_LOGFILE" 2>/dev/null
         LOG="$CACHE_DIR/$NETREC_LOGFILE"
         DLOG="$CACHE_DIR/$NETREC_DMESG"
         log "persistent log -> $LOG"
         return 0
     fi
+    log "WARN: $CACHE_DIR not writable, keeping tmpfs log $LOG"
     return 1
 }
```
**验证**：真机 `mount -o remount,ro /cache` 后 `netrec-ctl retry-net`，日志应出现 WARN 且继续写 /tmp；或 host 上用只读 bind 模拟。

---

### P1-7　watchdog 的日志不进 /cache（事故不可复盘）

**症状**：`WATCHDOG: …`、`misc BCB cleared/写入失败`、`reboot -f` 等关键行只出现在 console 和 /tmp（tmpfs），重启即丢；事后从 Android 侧读 `/cache/nura-netrec.log` 看不到 watchdog 段。

**根因**：`/init:61` 启动 watchdog 时 cache 还没挂（cache 在 L64–85 处理），watchdog 在 L10-14 source common 时 `LOG=/tmp/nura-netrec.log`；L76-79 的 `export NETREC_LOG` 只影响之后 fork 的子进程，不影响已在运行的 watchdog。

**最小修复**（watchdog 内，写日志时双写；无需改启动顺序）
```diff
+_wlog() { log "$*"; [ -w /cache ] && printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" >>/cache/nura-netrec.log 2>/dev/null; }
-log "WATCHDOG: no wlan0+IP+sshd after ${NETREC_TIMEOUT}s -> FALLBACK TO ANDROID"
+_wlog "WATCHDOG: no wlan0+IP+sshd after ${NETREC_TIMEOUT}s -> FALLBACK TO ANDROID"
```
其余 WATCHDOG 行同理；或在 watchdog 里等 `/cache/nura-netrec.log` 出现后 `use_cache_log`。
**验证**：真机断网触发 watchdog → 重启后 `/cache/nura-netrec.log` 末尾有 `WATCHDOG` 行。

---

### P1-8　240 s deadline 小于失败路径耗时；GUI 又排在全部网络流程之后

**症状**：boot3 失败路径实测 17 s 才发现 rproc 不可见，90 s rproc_wait + 30 s reload + 40 s modem retry + 40 s wlan + 45 s wifi ≈ 265 s > 240 s；230 s 才启动 GUI，240 s 被 watchdog 打断。成功路径（modem 正常）预计 60–120 s，但 modem 失败时本轮几乎必然看到 watchdog。

**根因**
- `netrec-common.sh:29` `NETREC_TIMEOUT=150` 默认 / conf 240，固定 deadline 不感知进度；
- `netrec-net.sh:157` `rproc_wait 90` 与 `:181` `rproc_wait 30` 在 /sys 修复后可以缩短（rproc 17 s 就绪）；
- `/init:145-156` GUI 在 `netrec-net.sh full` 返回之后才启动。

**最小修复（建议组合）**
1. watchdog 进度续期：`/init` 在每个 stage 后 `touch /run/netrec.progress`；watchdog 循环里若 `/run/netrec.progress` mtime 在最近 90 s 内则重置 `_waited=0`（并在日志记为 `watchdog: progress, deadline extended`）。
2. `start_modem` 的 `rproc_wait 90` → `rproc_wait 30`（失败重试路径再看情况）。
3. 可选：GUI 提前到 cache 挂载后启动（网络仍在后台跑），用户先看到状态页。
**验证**：失败轮次日志里 watchdog 不再在 bring-up 中途触发（或明确记录 extended）；总耗时统计。

---

### P1-9　/ sys 缺失时发现逻辑全空，仅靠硬编码 fallback，degraded 状态无记录

**症状**：本次事故中 cache/misc/modem 发现全空，只靠 conf 里 `/dev/sda16 /dev/sde41 /dev/sda9` 兜底；日志只有 `misc: NOT found by discovery, fallback /dev/sda9`，很容易误判"GPT 变了 / 分区表改了"。

**根因**：`netrec-devs.sh:22-25` 依赖 `/sys/class/block`；`find_cache/find_misc/find_modem` 对空结果不区分"没找到"与"sysfs 不可用"。

**最小修复**
```diff
 dev_sectors() { cat "$NETREC_SYS_BLOCK/$1/size" 2>/dev/null; }
+
+# entry guard: without sysfs the size-based discovery silently returns nothing
+if [ ! -r "$NETREC_SYS_BLOCK" ]; then
+    log "ERR: $NETREC_SYS_BLOCK missing (sysfs not mounted?) - using fallbacks only"
+    status_set DISCOVERY sysfs-missing
+fi
```
并在 init 发现结束后 `status_set DISCOVERY sysfs|fallback|failed`。
**验证**：真机 `/run/netrec.status` 有 `DISCOVERY=sysfs`；旧镜像里应显示 `sysfs-missing`。

---

## 4. P2（诊断/健壮性，不阻塞）

- **P2-1 pstore**：`CONFIG_PSTORE not set` → `/init:34` 的 `mount -t pstore pstore /sys/fs/pstore` 永远失败（还被 `2>/dev/null` 隐藏）。/init 前 panic 没有任何持久观察通道（preaudit 风险 5 仍在）。建议：要么在 pmOS 内核包开 `CONFIG_PSTORE + CONFIG_PSTORE_RAM`（ramoops 需要 DT 预留内存），要么删掉这行 mount 并在文档里明确"早期崩溃只能靠黑屏/长按电源"。
- **P2-2 diag-router**：`/dev/ffs-diag` 需要 `mount -t configfs configfs /sys/kernel/config` + functionfs 配置，镜像没做 → 每次 `diag-router: cannot open device folder /dev/ffs-diag`（boot3/4 日志）。不用就把它从镜像删掉（省 ~0.1 MB + 无噪音）；要用就补 configfs+ffs 初始化。
- **P2-3 RTC/时间**：`CONFIG_RTC_HCTOSYS not set`、`RTC_DRV_PM8XXX=m` 且未加载 → `date` 恒 1970，/cache 文件 mtime 1970（boot 日志 `Jan 1 00:00`）。不影响联网/日志相对顺序；影响取证与按 mtime 排序。可选：`modprobe rtc-pm8xxx` + `hwclock -s`（需 CONFIG_RTC_HCTOSYS 或 hwclock 支持）。
- **P2-4 工具审计结论**：busybox applets 305 个，脚本用到的 `sh ash mount umount mountpoint pidof netstat ip find xargs awk sed cut tr wc head tail grep base64 od dd cp ln mkdir rm cat dmesg reboot sleep date uname chmod ls ps kill killall sync printf echo test timeout setsid nohup mdev` 全部存在；外部 `kmod(modprobe) wpa_supplicant wpa_cli(/sbin) iw(/usr/sbin) dropbear rmtfs tqftpserv pd-mapper diag-router qrtr-lookup netrec-gui` 全部在。唯一"缺"的 mdev 不需要（devtmpfs 负责节点）。建议把这份清单写进构建闸门（§6），避免以后换 busybox 配置时静默缺失。
- **P2-5 fallback 掩盖**：`NETREC_CACHE_FALLBACK=/dev/sda16`、`NETREC_MODEM_FALLBACK=/dev/sde41`、`NETREC_MISC_FALLBACK=/dev/sda9` 是 LUN 顺序敏感值。建议 fallback 命中时 console WARN + `status_set CACHE_SRC fallback`，并在 netrec-ctl status 里显示。
- **P2-6 缺 `/var/run /var/tmp /etc/mtab`**：rootfs 只有 `/var/log`。busybox mount/umount 走 `/proc/mounts` 兜底（host 已验证 mountpoint/umount 不依赖 /etc/mtab），暂未出问题；建议 §5 的 mkdir 列表加上 `/var/tmp /var/run`，并 `ln -sf /run /var/run`。
- **P2-7 PID 1 不 reap**：`/init` 没有 `wait`/CHLD trap，后台子 shell、GUI、sshd 重启会留僵尸。当前量小；建议 supervision loop 顶部加 `wait 2>/dev/null`（非阻塞收割）或 `trap ':' CHLD`。
- **P2-8 配置/报告漂移**：
  - `build-nura-recovery.sh:603` 报告里 `'timeout_s': 150` 写死，和 conf `NETREC_TIMEOUT=240` 不一致；
  - `netrec.conf` 的 `NETREC_SSH_PORTS` 没有被 `start_sshd` 使用（L252 硬编码 `22 2222`）；
  - `start_wlan`（L198-210）失败后固定等 40 s 无 fast-fail；
  - GUI hooks `wifi-start.sh/ssh-start.sh/adb-start.sh/rollback.sh`（`gui-netrec-ctl.sh:61-64`）未打进镜像 → GUI 的"Wi-Fi 重连/SSH/ADB"按钮返回"脚本未配置"（属 R15b/R15c 协调项）。
- **P2-9 可选硬化：cpio 写 `/dev` 节点**：主机非 root 也能用 `tools/cpio_newc.py` 直接编码 char 设备条目（newc 头里的 rdevmajor/rdevminor），在 build 时向 ramdisk 追加 `dev`(0755 dir)、`dev/console`(5:1)、`dev/null`(1:3)。这样即使 /init 还没跑，内核也能拿到 console（双保险）。需要改 build 脚本：用 cpio_newc 生成附加段再与主 cpio 拼接（内核支持 initramfs 多段 cpio 拼接）。

---

## 5. `/init` 开头应有的一段固定写法（可直接照抄）

> 顺序原则：**先建目录 → 先挂 /dev → 再接管 console → 再挂 proc/sysfs → 在挂载后的文件系统上建子目录 → 最后统一断言**。
> 关键点：`mkdir` 永远在对应 `mount` 之前；**覆盖挂载（devtmpfs/sysfs）之后的子目录要重新 mkdir**；`exec </dev/console` 必须有存在性保护；/dev /proc /sys 失败必须走 fallback 而不是继续。

```sh
#!/bin/sh
# ===== boot-critical preamble: nothing below may assume any directory exists ==
PATH=/bin:/sbin:/usr/bin:/usr/sbin
export PATH
umask 022

log_c() { printf '%s\n' "$*" >/dev/console 2>/dev/null; }

# 1) mount points first (initramfs rootfs is a bare Alpine root)
mkdir -p /proc /sys /dev /run /tmp /cache /firmware /root /etc/dropbear \
         /mnt /images /var/log /var/tmp /var/run

# 2) /dev MUST come before the console takeover
#    (CONFIG_DEVTMPFS_MOUNT=n: the kernel cannot open /dev/console for us)
_i=0
until mount -t devtmpfs -o mode=0755 devtmpfs /dev 2>/dev/null; do
    _i=$((_i + 1))
    if [ "$_i" -ge 3 ]; then
        log_c "FATAL: cannot mount devtmpfs on /dev - rebooting to Android"
        sync; sleep 1; reboot -f
    fi
    sleep 1
done

# 3) take over the console only if the node exists; a failed `exec` redirection
#    is fatal for busybox ash (PID 1 would die)
[ -c /dev/console ] && exec </dev/console >/dev/console 2>&1

# 4) real mount points (these live *on* the mounted filesystems below)
mkdir -p /dev/pts /dev/shm /run /tmp
mount -t proc  -o nosuid,nodev,noexec proc  /proc
mount -t sysfs -o nosuid,nodev,noexec sysfs /sys
mount -t devpts -o gid=5,mode=0620 devpts /dev/pts 2>/dev/null
mount -t tmpfs tmpfs /run 2>/dev/null
mount -t tmpfs tmpfs /tmp 2>/dev/null

# 5) pseudo filesystems whose mount points are INSIDE the mounts above
mkdir -p /sys/kernel/debug               # must be after sysfs is mounted
mount -t debugfs -o mode=0700 debugfs /sys/kernel/debug 2>/dev/null
# mount -t pstore ...                   # only if CONFIG_PSTORE is enabled

# 6) hard-gate: /dev /proc /sys are required by everything that follows
mount_ok() { mountpoint -q "$1" 2>/dev/null || grep -q " $1 " /proc/mounts 2>/dev/null; }
_fatal=0
for _m in /dev /proc /sys; do
    if mount_ok "$_m"; then
        log_c "mount-check: $_m=ok"
    else
        _fatal=1; log_c "mount-check: $_m=FATAL (not mounted)"
    fi
done
for _m in /dev/pts /run /tmp /sys/kernel/debug; do
    mount_ok "$_m" || log_c "mount-check: $_m=WARN (not mounted)"
done
if [ "$_fatal" = 1 ]; then
    log_c "FATAL: critical mounts missing - rebooting to Android"
    sync; sleep 1; reboot -f
fi

# 7) only from here on source the netrec helpers / log to /cache etc.
#    . /etc/netrec/netrec-common.sh
```

---

## 6. build-nura-recovery.sh 建议改动（与 §3 P1-1 配套）

1. **step 6 末尾**：`install -d` 全部挂载点空目录（proc sys dev dev/pts dev/shm run tmp cache firmware mnt images var/log var/tmp var/run）。
2. **step 7 gates**（在 `check-rootfs.py` 之后）：
   - `qemu-aarch64-static … busybox.static sh -n` 逐个检查 `/init`、`/etc/netrec/*.sh`、`/sbin/netrec-ctl`（本次 9 个脚本全部通过，当前可作 baseline）；
   - ramdisk 造出后（step 8 之后）检查 `ramdisk-files.txt` 必须含 `proc sys dev run tmp cache firmware mnt images` 与 `etc/netrec/netrec-common.sh` 等 4 个脚本；
   - 检查脚本引用到的 busybox applet 全在 `/bin`（内置 305 个 applet 的清单已有：`$WORK/busybox-applets.txt`）。
3. **step 10 报告**：`timeout_s` 从 conf 读取（当前写死 150，实际 240）；把 `mount_dirs`、`init_open_check=（/dev 在 exec 前 mount 的 grep 断言）` 写进 build.json。
4. **可选**：用 `tools/cpio_newc.py` 给 ramdisk 追加 `dev/console` 等节点（P2-9），让 P0-1 从"防"变"双保险"。

---

## 7. 复现/验证命令（host，全部无设备操作）

```bash
cd $HOME/mi6-netrec

# 7.1 当前 artifact 是否缺挂载点目录（应无输出）
python3 tools/bootimg.py unpack artifacts/nura/netrec-nura.img -o /tmp/nura-img
gzip -dc /tmp/nura-img/ramdisk | cpio -it --quiet | grep -E '^(dev|proc|sys)(/|$)'

# 7.2 内核是否自动挂 devtmpfs（抽 IKCONFIG，见 recon/r15-notes.md §2）
gzip -dc r12-src/r13/build/extract/kernel/boot/vmlinuz > /tmp/Image
python3 - <<'EOF'
d=open('/tmp/Image','rb').read(); i=d.find(b'IKCFG_ST'); j=d.find(b'IKCFG_ED',i)
import gzip; cfg=gzip.decompress(d[i+8:j]).decode()
for k in ('CONFIG_DEVTMPFS','CONFIG_DEVTMPFS_MOUNT','CONFIG_PROC_FS','CONFIG_SYSFS',
          'CONFIG_PSTORE','CONFIG_INPUT_EVDEV','CONFIG_DEBUG_FS','CONFIG_RTC_HCTOSYS'):
    print('\n'.join(l for l in cfg.splitlines() if l.startswith(k)))
EOF

# 7.3 目标 busybox 行为（exec 失败致命 / run_capture 恒 0 / 无 proc 的 pidof·netstat）
R=r12-src/r13/build/root
qemu-aarch64-static -L $R $R/bin/busybox.static sh /path/to/test-script   # 见 recon/r15-notes.md §4

# 7.4 覆盖挂载会隐藏预建子目录（devpts 失败的原因）
unshare -Urm sh -c 'mkdir -p /tmp/mt/pts && mount -t tmpfs t /tmp/mt && ls /tmp/mt | wc -l'

# 7.5 真机首启（下次刷机后）看这三处
#   /cache/nura-netrec.log 第一行 = mount-check: /dev=ok /proc=ok /sys=ok
#   grep -c 'unable to open an initial console' /cache/nura-dmesg.log == 0
#   mountpoint -q /dev/pts && echo pty-ok
```

---

## 8. 与其他 R15 任务的边界

- **R15b（task-17）GUI 触摸**：本审计提供 boot 侧根因（P1-4 evdev 未加载）与 launcher 大小写匹配提示；`netrec-gui.sh`/`gui/**` 的修改属 task-17，本文件不改。
- **R15c（task-18）远程工作流**：其 `tools/remote/*` 依赖 ssh；P1-5/P0-2 修好后 ssh 才能稳定交互；/cache 日志路径与 `nura-*.log` 命名不变。
- 本审计未改任何代码（仅本文档 + `recon/r15-notes.md`），未 git commit，未操作手机。
