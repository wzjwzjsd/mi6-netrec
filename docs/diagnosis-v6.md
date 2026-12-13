# R9 诊断：recovery 内 insmod 后 modem 不上电（v3–v6 四轮真机日志对比 → v7 方案）

日期：2026-12-12 ｜ 设备：Xiaomi sagit / msm8998 / MIUI 10.3.1.0 (A8.0) / stock 内核 4.4.78-perf-g075c3f9
写者：R9（task-10）｜ 工作方式：纯 host 静态取证 + 四轮真机日志/参考 pstore 分析；**未操作手机**。
配套证据簿：`recon/r9-notes.md`（地址、命令、日志行号、md5 全索引）。相关：`docs/modem-chain.md`(R6)、`recon/r10-notes.md`(R10，触发者溯源，进行中)。

---

## 0. 一句话结论（TL;DR）

1. **`insmod qca_cld3_wlan.ko` 从不触发 modem 上电**。stock 内核里没有任何 WLAN 代码调用 `subsystem_get("modem")`（全 `bl` 交叉引用扫描，§3.1）；insmod 只加载 qca_cld3 驱动本身。
2. Android 正常启动时，7.753 秒那次 `subsys-restart: __subsystem_get(): Changing subsys fw_name to modem` 的**唯一可行来源**是**用户态 open 子系统字符设备 `/dev/subsys_modem`**（`subsys_device_fops.open = subsys_device_open → __subsystem_get(desc->name, desc->fw_name)`，§3.2）。它由 **per_mgr（stock `pm-service`，PerMgrSrv）**在收到 pm-proxy 的 "voting for internal modem" 后执行（高置信，§3.5）。
3. recovery v3–v6 里没有任何用户态执行这一步：pm-service 从未真正跑起来，insmod 也代替不了它 ⇒ `modem` 一直是 `OFFLINING`（该值是**内核初始值**，表示"从未上电"，不是"正在关机"，§3.4），没有任何 `subsystem_get("modem")` 日志、没有 modem.mdt/mba.mbn 加载。
4. v7 最小修复 = 在 `/firmware` 挂好、`rmt_storage`/`tftp_server` 就绪后**显式触发一次** `subsystem_get("modem")` 并保住引用：
   - 首选（无副作用）：`mount -t debugfs debugfs /sys/kernel/debug; echo get > /sys/kernel/debug/msm_subsys/modem`（`get` 不配对 `put`，modem 永不因 close 掉电）；
   - 备选（与 Android 同款，有 close→shutdown 风险）：`exec 9</dev/subsys_modem` + 独立常驻进程保 fd；
   - 另需补 `/vendor/rfs → /system/vendor/rfs` 符号链接，否则 modem 起来后 tftp_server 供不了 `wlanmdsp.mbn`，WLAN 仍起不来（§5.3）。
5. 最坏情况：modem 链仍失败 → Plan C（Android 内临时 root 流式 dd）或 mainline 路线，见 §7。

---

## 1. 证据基础与可信度（先说清楚哪些日志能用）

| 证据 | 路径 | 可用性 |
|---|---|---|
| v3/v4/v5/v6 recovery 现场日志 | `artifacts/logdump*/logdump/netrec.log`（411/405/432/428 行） | ✅ 唯一逐轮**有效**的 recovery 内核证据：脚本内 `dmesg` 抓取串（含 0–174s 内核时间戳），但只是**过滤后的片段** |
| 四轮 `last_kmsg` | `artifacts/logdump*/logdump/last_kmsg` | ❌ **四轮 md5 完全相同**（`21e6d53a…`），且无 netrec/insmod/`__subsystem_get` 痕迹 → 是更早一次普通启动的残留，这四轮没更新（TWRP 只在正常退出时刷新 last_log/last_kmsg，而 netrec 每轮都直接重启）。**不要用它下结论**。 |
| 四轮 `last_log` | 同上 | ❌ 同上（四轮 md5 `45093033…`），内容是 stock TWRP 启动日志（`Starting recovery … Mon Jul 24 03:03:46 1972`），非 netrec 轮次 |
| Android 正常启动参考 | `artifacts/pstore-console.txt`（1.9MB，29482 行） | ✅ 关键时间线可用；⚠️ 文本有随机比特损坏（同一行大小写/字符错乱），引用时以时间戳+关键词为准 |
| 构建/刷写记录 | `tools/out/netrec-build-report.json`、`artifacts/flash-*-execute.log` | ✅ 轮次↔镜像对应（v4 22:54 / v5 23:01 / v6 23:08；v6 镜像 md5 `9929e3ca…`, 39.76MB） |
| 内核反汇编 | `artifacts/unpack/recovery_Image`（= stock boot/recovery 内核，md5 `d9643201…`）+ `mi6/Image.kallsyms` | ✅ 基址 0xffffff8008080000，`文件偏移 = VA - 0xffffff8008080000`；本报告所有函数地址都按此换算 |

> v6 之后（23:26）lead 又重建过一次 `artifacts/netrec.img`（md5 `e31f61cd…`），已包含 R10 的 `/dev/subsys_modem` 3b 段；本文的 patch 建议以**该版本脚本**（`tools/wifi-load-recovery.sh`，3b 在 237–268 行）为基准。

---

## 2. 逐轮对比 v3→v6（已修复 / 仍缺）

对照列 = Android 正常启动（`pstore-console.txt` 行号）应出现的现象。

| # | 关键条件 | Android 参考 | v3 | v4 | v5 | v6 | 状态 |
|---|---|---|---|---|---|---|---|
| 1 | `/firmware`（modem 分区）在**任何 PIL 触发前**挂好 | init 在 fs 阶段挂载（6.05s） | ❌ 由脚本运行期才挂（内核 3.35s 前后，晚于 ueventd 固件处理启动） | ✅ init `on fs` 挂载（netrec-init.rc L13–16） | ✅ 同 v4 | ✅ 同 v4 | v3→v4 修复 |
| 2 | IPA 固件（`ipa_fws`）能加载 | `write /dev/ipa 1`（stock init.target.rc:72）+ ueventd 供 firmware | ❌ 无 `/dev/ipa` 写，`ipa_fws` 一直 OFFLINING | ❌ `write /dev/ipa 1` 在 `on fs` 里**阻塞 60s**：ueventd firmware_handler 等 `/dev/.booting`（init 卡在 on fs 无法删）→ `ipa_fws: Failed to locate ipa_fws.mdt(rc:-11)`（v4 L24–25/148–149），服务被推迟到 63.27s 才起 | ✅ v5 在 ramdisk 里预置 `/vendor/firmware/ipa_fws.*`，3.17s `ipa_fws: loading` → 3.21s `Brought out of reset`（v5 L24–25） | ✅ 2.6→3.28s 成功（v6 L24–25） | v4→v5 修复（代价/风险：`/dev/ipa 1` 仍在 `on fs`，见 §5.1 patch 4） |
| 3 | `rmt_storage`（modem EFS 的 QMI-CSI 服务端）在触发前运行 | 7.10s 启动，7.22s ready，modem 出 reset 后 0.23s 就收到 Open Request | ❌ NOT-running（v3 L50/64） | ✅ 进程在（v4 L90） | ✅ 在（v5） | ✅ 在（v6 L89） | v3→v4 修复 |
| 4 | `tftp_server`（QMI-CSI，供 modem 取 `/readonly/firmware/image/wlanmdsp.mbn`）运行 | 7.10s 启动 | ❌ NOT-running（v3 L53/63） | ✅ 63.27s 才起（受 #2 阻塞） | ✅ 3.25s 起 | ✅ 3.307s 起（v6 L190） | v3→v4/v5 修复 |
| 5 | tftp 的 `/readonly` → `/firmware` 映射（`/vendor/rfs/msm/mpss/readonly/firmware -> /firmware`） | stock `/vendor` 是 vendor 分区，链接树完整 | ❌ 缺失（v3 L41） | ❌ 缺失（v4 L42） | ❌ 缺失（v5 L42） | ❌ 缺失（v6 L42）；`/vendor` 在 init 里被 mkdir 成普通目录，**不是** `/system/vendor` 符号链接 | **仍缺**（v7 必修，否则 modem 起来后 WLAN 固件供给断，§5.3） |
| 6 | `ipc_router`/SMD 传输注册 | 3.710s `IPC_RTR: … Already driver registered IPCRTR` | ✅ 4.33s（v3 L148–149） | ✅ 4.23s（v4 L146–147） | ✅ 4.15s（v5 L150–151） | ✅ 4.23s（v6 L151–152） | **不是**缺失项（§4.1 排除） |
| 7 | **modem 显式上电触发（`subsystem_get("modem")`）** | ★ 7.753s `__subsystem_get(): Changing subsys fw_name to modem`（pstore L2598） | ❌ 无 | ❌ 无 | ❌ 无 | ❌ 无 | **v3–v6 全缺 = 根因** |
| 8 | `modem.mdt`/`mba.mbn` 由 ueventd 加载 | 7.768s modem.mdt（pstore L2619–2620/2628–2629）、7.784s mba.mbn（L2634） | ❌ 无 | ❌ 无 | ❌ 无 | ❌ 无 | 依赖 #7 |
| 9 | `modem: Brought out of reset` / state ONLINE | ~9.35–9.48s（`IPA received MPSS AFTER_POWERUP` 9.483s，pstore L3121） | ❌ OFFLINING | ❌ OFFLINING | ❌ OFFLINING | ❌ OFFLINING（v6 L4）/ 全部 subsys0–6 状态见 v6 L216–222 与 L69–76 | 依赖 #7 |
| 10 | `qca_cld3_wlan.ko` insmod | 7.682s `wlan: Loading driver` → 7.684s driver loaded（pstore L2447/2450） | ✅ 34.35s（v3 L204–206） | ✅ 94.52s（v4 L210–212） | ✅ 34.52s（v5 L209–211） | ✅ 17.17s（v6 L202–204） | 一直 OK |
| 11 | `cnss-daemon` 时机 | 7.787s（late_start，晚于 modem 触发但能重试） | 先于 insmod 起（无效） | 同 | 同（v5，反序） | ✅ 已改成 insmod 后起（v6 L207；进程 v6 L344） | v6 已修顺序；但 modem 不在线时它无事可做 |
| 12 | WLAN kickstart（HAL 的活） | wifi@1.0-service 打开 `/dev/wlan`、`fwpath` 等，13.1s `hdd_wait_for_recovery_completion: Recovery completed successfully`（pstore L3576/3603/3629） | ❌ `/dev/wlan` 不存在（v3 L92） | ❌ | ❌ | 🟡 首次尝试失败：写 `fwpath` 触发 `cds_get_context: Module ID 5 context is Null`（v6 L331）并在 `wlan_hdd_state_ctrl_param_write` 里 **阻塞 20s 超时**（v6 L335，内核时间 52.5→72.5s） | **仍缺**；根因是 WLAN FW/QMI 还没起来，见 §5.5 |
| 13 | `wlan0` 出现 / 关联 / IP | 12.83s `wlan0 interface created`（pstore L3576），13.1s up | ❌ | ❌ | ❌ | ❌ | 依赖 #7+#12 |
| 14 | adbd TCP 5555 | —（Android 用 USB/无线 adb） | ✅ | ✅ | ✅ | ✅（v6 L418） | 始终 OK |

**一句话**：v3→v6 把"**固件可见性 + QMI 服务端（rmt/tftp）**"这些前置条件基本修完了（#1–#4），但仍然没有人去**按 Android 的开关**——`subsystem_get("modem")`；同时 #5（tftp 路径映射）和 #12（WLAN kickstart）还缺。

---

## 3. 为什么 Android 的 insmod 能"触发"modem，而 recovery 不能？

### 3.1 内核里 `subsystem_get` 的全部调用者（aarch64 `bl` 全扫描，stock Image）

对 `recovery_Image` 的 `.text`（解压后 31600432B）做 4 字节对齐 `bl`（`0x94xxxxxx`）全扫描，命中如下（地址=文件偏移，VA=0xffffff8008080000+off；符号来自 `mi6/Image.kallsyms`）：

| 目标函数 | 调用点（`bl` 所在函数） | 触发条件（源码语义） |
|---|---|---|
| `subsystem_get`（off 0x495934，VA 0xffffff8008515934） | `msm_ipc_router_smd_remote_probe+0x1c4`（0x477590） | IPC Router SMD 传输 probe（**不是** open 用户端口就触发；Android 同内核 boot 时也未触发，见 §4.4） |
| 同上 | `glink_xprt_ch_open+0x9c`（0x478b28） | GLINK 通道被 QMI 客户端打开时 |
| 同上 | `apr_load_adsp_image`、`adsp_load_fw`×2 | ADSP 固件 |
| 同上 | `__subsystem_get+0x48`（0x495784） | 递归加载 `desc->depends_on`（依赖子系统） |
| 同上 | `subsys_debugfs_write+0xc8`（0x495a14） | ★ debugfs 写 `"get"`（/sys/kernel/debug/msm_subsys/<name>） |
| 同上 | `smd_tty_port_activate+0x284` | 打开 SMD tty 设备（/dev/smd*） |
| 同上 | `a5xx_microcode_load` | GPU 固件 |
| 同上 | `ipa3_write+0x1d0`（0xa437dc） | 写 `/dev/ipa`（→ 只拉 `ipa_fws`，不是 modem） |
| 同上 | `pil_vote_load_worker+0x2c`（0xe27470） | ipc_router 的 PIL vote 工作线程（QMI 客户端投票） |
| `subsystem_get_with_fwname`（off 0x495a6c / VA 0xffffff8008515a6c） | `venus_hfi_core_init.part.46`、`slpi_load_fw` | 只有 venus/slpi 两个调用者（正好解释 pstore 里 6.97s `…slpi`、13.48s `…venus` 两条 "Changing" 日志） |
| `__subsystem_get`（off 0x49573c / VA 0xffffff800851573c，直接调用者） | `subsystem_get`（传 fw_name=NULL）、`subsystem_get_with_fwname`（传 fw_name）、`subsys_device_open+0x80`（0x495b00，传 `desc->name, desc->fw_name`） | — |

**结论 1**：没有任何 WLAN/icnss/qcacld 调用点。`qca_cld3_wlan.ko` 的未定义符号里也没有 `subsystem_get*`/`subsystem_set_fwname`（`readelf -s | grep -i subsystem` 为空；模块不会引用内核 PIL API）。**insmod 在 Android 也不会直接触发 modem**。
**结论 2**：pstore 的 "Changing subsys fw_name to **modem**" 意味着 `__subsystem_get` 收到的 `fw_name` 非 NULL（disasm：`cbz x21, skip_print`，off 0x4957bc，只有 fw_name!=NULL 才打印并 strlcpy）。而 `subsystem_get_with_fwname` 的调用者只有 venus/slpi。⇒ **唯一剩下的来源是 `subsys_device_open`**（它传 `desc->fw_name`，modem 的 DT `qcom,firmware-name="modem"`）。

> 扫描限制：只覆盖内置 Image 的**直接 `bl`**，不含模块内 PLT 调用、间接 `blr`。但 WLAN 模块符号层面无引用 + 其余间接调用点（`subsys_debugfs_write`/`subsys_device_open`）都是用户态入口，不影响结论。

### 3.2 `subsys_device_open`：Android 7.753s 触发点的机制（disasm 全链）

`subsys_register`（off 0x493fcc，VA 0xffffff8008513fcc）为每个子系统做两件事：

1. 建 **sysfs 设备** `subsys%d`（`dev_set_name("subsys%d")`，off 0x494138→0x494144）——这就是 recovery 里看到的 `/sys/bus/msm_subsys/devices/subsys6`（`name = modem`）。**只读它的 `state` 文件不会触发任何东西**（`state_show` off 0x49343c 只是 snprintf；R6 笔记里"cat state 会触发"的说法在本内核上是**错的**，v4–v6 每轮 `cat` 都没触发即为反证）。
2. 建 **调试/字符设备接口**：
   - `debugfs_create_file(name=desc->name, mode=0644, parent=msm_subsys_dir, data=subsys, fops=&…0x1026698)`（off 0x494168–0x494184）→ `/sys/kernel/debug/msm_subsys/modem`；fops = `subsys_debugfs_read/write`（open=`simple_open`）；
   - `alloc_chrdev_region` + `device_create(class="subsys", …, "subsys_%s", desc->name)`（`subsys_%s` 字符串 @0x16124e4，off 0x494260–0x49427c）→ **`/dev/subsys_modem`**（class 名 "subsys" 来自 `subsys_restart_init` 的 `class_create`，字符串 @0x161233c，off 0x19b42ac）；
   - `cdev_init(&subsys->cdev, &fops@0x1026788)` + `cdev_add`（off 0x4942b4–0x4942c8），该 fops 的 `.open=subsys_device_open`（0x10267e0）、`.release=subsys_device_close`（0x10267f0）。

`subsys_device_open`（off 0x495a80）逻辑：`mutex_lock(list); 遍历类设备按 inode->i_rdev minor 匹配 → __subsystem_get(desc->name, desc->fw_name)`（0x495af4–0x495b00）。`/dev/subsys_modem` 的 dev_t 由 class 设备 uevent 生成：stock `ueventd.rc` 甚至给了权限规则 `/dev/subsys_* 0640 system system`（从 system.img 原串取证）——即**设计上就是给 system 用户态（pm-service/peripheral client）open 的**。

`__subsystem_get`（off 0x49573c）关键分支（逐条与反汇编对应）：

```
find_subsys(name) → 不存在 return -ENODEV                       (0x495760)
try_module_get(desc->owner) 失败 → -ENODEV                      (0x49576c–0x495778)
if (desc->depends_on) subsystem_get(desc->depends_on)            (0x49577c–0x495790)  # desc+0x108
mutex_lock; if (subsys->count) { count++; return; }              (0x4957b4–0x4957b8)  # 已上电则仅加引用
if (fw_name) pr_info("…Changing subsys fw_name to %s\n", fw_name) (0x4957bc–0x4957d8)
初始化 waitqueue; desc->powerup(desc)  ← blr [desc+0x128]        (0x495820–0x495838)  # modem_powerup→pil_boot
```

`subsys_device_close`（off 0x495694）→ `subsystem_put`；`subsystem_put`（off 0x4954c4）在 count 减到 0 时会 `desc->shutdown(desc)`（`blr [desc+0x120]`，off 0x4955f0–0x495604）并置回 OFFLINE。⇒ **用 `/dev/subsys_modem` 路径触发后，必须保持 fd 打开**，否则 close → modem 掉电（脚本里已经加了 fd 9，但只在拿不到 IP 时脚本退出即失效，见 §5.4）。

### 3.3 debugfs 的 `get`：更"安全"的同款触发（无 close→shutdown 风险）

`subsys_debugfs_write`（off 0x49594c）解析写串：`"restart"` → `subsystem_restart_dev`；`"get"` → `subsystem_get(desc->name)`（off 0x495a0c–0x495a14，**fw_name=NULL，不会打印 "Changing"**）；`"put"` → `subsystem_put`。`"get"` 只增引用不配对 put，**modem 会一直保持上电**，也不需要 fd 生命周期管理。debugfs 目录 `msm_subsys` 由 `subsys_restart_init` 在模块初始化时创建（off 0x19b426c `debugfs_create_dir("msm_subsys")`），因此只要 `mount -t debugfs` 就能看到该文件，与 Android 是否挂载过无关。
> 注意：反汇编里 `"get"` 分支在 `subsystem_get` 返回非空指针后会走 `-EIO` 返回路径，**写入可能报 EIO，但副作用（__subsystem_get→powerup）在返回前已发生**；不要以写入命令的退出码判断成败，要看 state/dmesg。此分支行为待 v7 实测确认（§6 U3）。

### 3.4 `OFFLINING` 是初始值，不是"正在关机"

`state_show` 用字符串表 `[0]=OFFLINING, [1]=OFFLINE, [2]=ONLINE`（表 @文件 0x10265e0，off 0x49343c 取 `[dev-0x38]` 索引）。子系统从未上电时该字段=0 ⇒ 显示 `OFFLINING`。所以 recovery 里 modem/venus/adsp/slpi 全是 `OFFLINING` 是正常的"未上电"初始态，**不等于有人在关它**（v4–v6 的 `crash_count=0`、无 SSR 日志也印证）。`docs/modem-chain.md` 里"OFFLINING=正在关机"的表述应修正为"初始/未上电；crash 走 restart 流程"。

### 3.5 Android 7.753s 的真实调用者 = per_mgr（pm-service，PerMgrSrv）的 "vote→power on"

时间线（pstore，行号见 §1 表）：

| 时间 | 事件 |
|---|---|
| 7.1055 | `init: starting service 'per_mgr'`（pstore L2320–2321）→ stock `pm-service` 起来，链 libbinder/libqmi/libmdmdetect/libperipheral_client（`readelf -d /vendor/bin/pm-service` 实测） |
| 7.682→7.684 | `wlan: Loading driver` / `driver loaded`（insmod 完成；**与触发无因果关系**） |
| 7.6993 | `init.svc.per_mgr=running` → `start per_proxy`（pstore L2478–2480）；/vendor/bin/pm-proxy strings 含 `Starting pm-proxy service`、`Found internal modem`、`PM-PROXY-THREAD`、**`pm-proxy-thread Voting for internal modem`** |
| **7.7536** | **`subsys-restart: __subsystem_get(): Changing subsys fw_name to modem`**（pstore L2598） |
| 7.7573 | `ipa-wan ipa3_ssr_notifier_cb: IPA received MPSS BEFORE_POWERUP`（pstore L2609） |
| 7.7688→7.784 | ueventd 加载 modem.mdt / mba.mbn；PIL 开始（pstore L2619–2634） |
| 9.483 | `IPA received MPSS AFTER_POWERUP`（pstore L3121）≈ modem 出 reset |
| 10.247 | `icnss: QMI Server Connected: state: 0x981`（pstore L3268）→ WLAN FW 侧就绪 |

pm-service 反汇编佐证（`/vendor/bin/pm-service`，从 system.img 抽取，58496B）：字符串表含
`%s can not access device file %s: %s`、`%s voting for %s`、`%s state: %s, add client %s`、`%s new state: %s`、`power on %s failed %s: %s`，以及 `"ONLINE"`/`"OFFLINE"`；
其 "power on peripheral" 代码路径（off 0x7dbc–0x7de0 附近；字段语义为推断）：
```
ldr x0,[peripheral+0x10]      ; 设备文件路径（推断：由 libmdmdetect 的 "/dev/subsys_%s" 填充）
bl  __open_2                  ; open(path, O_RDONLY)  ← 打开 /dev/subsys_<name>
str w0,[peripheral+0x90]      ; fd 存入 peripheral 结构（长期持有）
… property_set(<peripheral-prop>, "OFFLINE"/"ONLINE")
```
路径由 **libmdmdetect** 的 `get_system_info()` 生成：它 `opendir("/sys/bus/msm_subsys/devices")`，对每项 `get_subsystem_info()` 填结构（其中 `path` 字段用格式串 **`/dev/subsys_%s`**，字符串 @libmdmdetect 文件偏移 0x222b 实测）。pm-service、pm-proxy、cnss-daemon 都链 libmdmdetect/libperipheral_client。
⇒ **推断链（高置信，待 R10 文档/lead 只读采集闭环）**：per_proxy(7.699 起) 向 per_mgr 投票 internal modem → per_mgr 的 power-on 逻辑 `open("/dev/subsys_modem")`(7.7536) → 内核 `subsys_device_open→__subsystem_get(modem,modem)` → 打印 "Changing…" → `modem_powerup→pil_boot` → ueventd 供 modem.mdt/mba → ONLINE。pm-service 长期持有该 fd（vote），所以 modem 不会掉电。

**这解释了"为什么 Android 看似 insmod 后 70ms 就被拉起"：其实 70ms 后是 per_proxy 投票让 pm-service 去开 `/dev/subsys_modem`；wificond/mediacodec 的启动只是同一秒的巧合。**

### 3.6 候选原因逐条裁决（task 要求）

| 候选 | 结论 | 依据 |
|---|---|---|
| ipc_router/smd 未注册 | ❌ 排除 | recovery 每轮都有 `IPC_RTR: msm_ipc_router_smd_driver_register Already driver registered IPCRTR`（v3 L148/v4 L146/v5 L150/v6 L151–152），与 Android pstore L1537–1538 同款；且 Android 的触发也不是 SMD remote_probe（若是，boot 阶段 3.7s 就会拉 modem，实际没有） |
| `/dev/ipa` 写入时机/uC 状态 | 🟡 只影响 `ipa_fws`，与 modem 触发无关 | v3 无写入→ipa_fws OFFLINING；v4 在 `on fs` 写→阻塞 60s 失败；v5/v6 预置固件后 →3.2s `ipa_fws Brought out of reset`。`ipa3_write→subsystem_get` 拉的只有 `ipa_fws`；modem 起来后才有 `IPA received MPSS BEFORE/AFTER_POWERUP` |
| `/dev/wlan` | ❌ 不是 modem 触发者 | `/dev/wlan` 由 `qca_cld3_wlan` 加载后创建，只服务 WLAN HDD（fwpath/kickstart）；v6 里它在 52.5s 已存在（avc getattr v6 L334）但写它只得到 `cds_get_context: Module ID 5 context is Null`（v6 L331）——WLAN FW 未起，与 modem 电源无关 |
| pm-service/pd-mapper 未真正运行 | ✅ 相关（Android 的真正触发者就是 pm-service），但 recovery **不需要**运行它 | v4/v5 的 init 片段定义了 netrec_pm/netrec_pm_proxy/netrec_pd_mapper 但 ps 从未见到 → 无 binder/servicemanager/vndbinder 环境（pm-service 串含 `/dev/vndbinder`）或依赖缺失即失败。v7 用内核接口直接复刻它的最后一步即可（§5），无需补 pm-service 整套 binder 依赖 |
| 缺 wificond/RIL 类客户端 | ❌ 排除 | wificond(7.752)/ril-daemon(7.763) 都在触发之后/同时，且用户态无法直接调内核 `subsystem_get`，只能经 `/dev/subsys_*`/debugfs/SMD tty 等内核入口；fw_name 打印已把来源唯一化到 `subsys_device_open` |
| SELinux/权限 | ❌ 排除 | recovery cmdline `androidboot.selinux=permissive`（v6 L98），全部 avc `permissive=1`，insmod/fwpath 写都成功 |
| 时序（/firmware 挂载、ueventd 就绪） | 🟡 v3/v4 有过问题，v5/v6 已解决 | v5/v6 IPA fw 3.2s 成功说明 `/firmware`/ueventd 已就绪；v6 无任何 firmware 失败串。**剩下的不是时序，是没人触发** |
| **根因** | ✅ **缺显式 `subsystem_get("modem")`（用户态 open `/dev/subsys_modem` 或 debugfs 写 `get`）** | §3.1–3.5 |

---

## 4. 其它需要纠正/确认的内核行为（影响 v7 设计）

1. **`cat /sys/bus/msm_subsys/devices/subsys6/state` 不会触发上电**（`state_show` 无副作用）。R6/modem-up.sh 里"cat state 即触发"的说法作废；v4–v6 每轮都 cat 过但 modem 一直 OFFLINING，即实验反证。
2. 设备目录名是 `subsys0…subsys6`（`subsys%d`），**不是** `modem`；脚本里 `devices/modem*/state` 的 glob 永远匹配不到（v4–v6 modem-up 都报 `找不到 …/modem*/state`）。要按 `name` 文件查找（v6 脚本已改对，modem-up.sh 未改）。
3. `desc->depends_on`（desc+0x108）非空时 `__subsystem_get` 会先递归拉依赖子系统——对 modem 若配置了依赖（如 ipa_fws），会先确保其在线；ipa_fws 在 v5/v6 已 ONLINE，不构成阻塞。未取到 modem 的 DT 里该属性是否存在（§6 U6）。
4. `smd_tty_port_activate→subsystem_get` 是**另一条**理论可用入口（open /dev/smd* 触发对应 PIL），但 SMD tty 设备与 edge 的映射复杂，且不能产生 Android 那条 "Changing" 日志，仅作备选记录（§6 U7）。
5. recovery 里 `modem-up.sh` 的"触发"实现（读 state / 等 sysfs）均无效；v7 应让 wifi 脚本自己做 §3.3/§3.2 的触发，modem-up.sh 仅保留诊断、或把它的触发段替换。

---

## 5. v7 可执行修改（行级 patch）

前提：沿用 stock 内核 + TWRP 3.7.0 ramdisk；镜像构建走 `tools/out/build-netrec-final.sh`（base=`netrec-hybrid-base.img`，append `artifacts/netrec-init.rc`）。**当前 v7 候选镜像（23:26 重建，md5 `e31f61cd…`）已含 R10 的 `/dev/subsys_modem` 3b 段，但缺 §5.2/5.3 的 3 处。**

### 5.1 `artifacts/netrec-init.rc`（init fragment，现 71 行）行级 patch

```diff
@@ on fs 块（第 10–25 行）
 on fs
     wait /dev/block/bootdevice/by-name/system
     mount ext4 /dev/block/bootdevice/by-name/system /system ro
+    # v7-1: tftp_server 需要 /vendor/rfs 树把 modem 的 /readonly/* 映射到 /firmware；
+    #        stock 里 /vendor 是 vendor 分区（/vendor/rfs/…/readonly/firmware -> /firmware），
+    #        recovery 的 /vendor 是 ramdisk 目录（还要放 firmware_mnt/wlan 配置），故只补 rfs 子树。
+    symlink /system/vendor/rfs /vendor/rfs
     wait /dev/block/bootdevice/by-name/modem
     mount vfat /dev/block/bootdevice/by-name/modem /firmware ro
@@ 第 23 行 write /sys/module/firmware_class/parameters/path 之后
     write /sys/module/firmware_class/parameters/path /vendor/firmware_mnt/image
+    # v7-2: debugfs（TWRP init 不挂）。subsystem_restart 的 msm_subsys 目录在 kernel 里已建，
+    #        挂上后 /sys/kernel/debug/msm_subsys/modem 即可写 "get" 触发 modem。
+    mount debugfs debugfs /sys/kernel/debug
     # IPA 固件/初始化（stock 在 post-fs 写 /dev/ipa 1）
     write /dev/ipa 1
```
```diff
 # on boot 块（第 63–70 行）保持不动：
#   触发必须等 /firmware 挂好 + rmt_storage/tftp_server 起来之后；on boot 里 netrec_wifi 是最后一个
#   启动的（且 netrec_wifi 内部步骤 1→2→3a/3b 再触发），顺序天然满足，无需在 init 加触发。
```
> 建议把 `write /dev/ipa 1` 从 `on fs` 移到 `on boot`（v4 教训：固件此刻不可见时该写入会阻塞 init 60s；v5/v6 靠 ramdisk 预置 `ipa_fws.*` 才免于阻塞，保持现状也可以，但移走更稳）。

### 5.2 `tools/wifi-load-recovery.sh`（当前含 R10 3b，237–268 行）行级 patch

**(a) 3b 之前插入 3a：debugfs 主触发（首选）**

```diff
@@ 第 234–236 行 "mkdir -p /data/misc/wifi …" 之后、第 237 行 "# ---- 3b." 之前
 mkdir -p /data/misc/wifi /data/vendor/wifi /dev/socket 2>/dev/null
 [ -d "$SYS_MNT/bin" ] && VLIB="$SYS_MNT/lib64:$SYS_MNT/vendor/lib64${VLIB:+:$VLIB}"
+# ---- 3a. debugfs 显式触发（首选）：write "get" -> subsystem_get("modem")，无 put 配对 ----
+#   证据：subsys_register 建 debugfs 文件 msm_subsys/<name>（fops 的 write 支持 restart/get/put），
+#   "get" 只给子系统加引用并 powerup，永不因 close 掉电（Android 用的是 /dev/subsys_modem open 路径）。
+if ! is_mount /sys/kernel/debug; then
+    mkdir -p /sys/kernel/debug 2>/dev/null
+    mount -t debugfs debugfs /sys/kernel/debug 2>>"$LOG" && log "3a) debugfs mounted"
+fi
+if [ -e /sys/kernel/debug/msm_subsys/modem ]; then
+    echo get > /sys/kernel/debug/msm_subsys/modem 2>>"$LOG"
+    # 注意：本内核该分支可能返回 EIO，副作用在返回前已发生；看 state/dmesg，不看退出码
+    log "3a) 已写 debugfs get -> /sys/kernel/debug/msm_subsys/modem"
+else
+    warn "3a) /sys/kernel/debug/msm_subsys/modem 不存在（debugfs 未挂/内核无该入口）"
+fi
```

**(b) 3b 改为 fallback + 独立保活进程（关键：脚本退出不能关 fd）**

```diff
@@ 3b 段内（脚本 249–257 行）
 if [ -c "$DEV" ]; then
     if exec 9<"$DEV" 2>>"$LOG"; then
         log "3b) 已打开 $DEV (fd 9)，等待 modem 上电（fd 保持不关）"
     else
         warn "3b) 打开 $DEV 失败"
     fi
 else
     warn "3b) $DEV 不存在（/sys/class/subsys/subsys_modem/dev 不可读？）"
 fi
+# v7: 把"持有 fd"与脚本自身解耦——脚本失败退出（拿不到 IP）时 fd 9 会被关闭，
+#     subsystem_put 归零会 desc->shutdown 关掉 modem。用独立常驻进程保引用。
+if [ -c "$DEV" ]; then
+    ( exec 9<"$DEV"; while :; do sleep 3600; done ) >>"$LOG" 2>&1 &
+    log "3b) 已派生 fd 保持进程（pid $!），modem 不会因主脚本退出掉电"
+fi
```

**(c) 第 2 步挂载后补 `/vendor/rfs` 检查/兜底（与 init patch v7-1 双保险）**

```diff
@@ 第 205–208 行 verify 之后
 verify "ls -l $FW_ARG_MNT/image/wlanmdsp.mbn …"
+warn "" 2>/dev/null
+if [ ! -e /vendor/rfs/msm/mpss/readonly/firmware ]; then
+    mkdir -p /vendor 2>/dev/null
+    ln -sfn "$SYS_MNT/vendor/rfs" /vendor/rfs 2>>"$LOG" && log "2) 补 /vendor/rfs -> $SYS_MNT/vendor/rfs"
+fi
+[ -e /vendor/rfs/msm/mpss/readonly/firmware ] \
+    && log "2) tftp 映射 OK: /vendor/rfs/msm/mpss/readonly/firmware -> $(readlink /vendor/rfs/msm/mpss/readonly/firmware 2>/dev/null)" \
+    || warn "2) tftp 映射仍缺失：modem 取不到 /readonly/firmware/image/wlanmdsp.mbn（WLAN 固件供给会断）"
```

**(d) 第 1 步停用/降级 modem-up hook（其触发逻辑已证伪），并在最后落全量 dmesg**

```diff
@@ 第 173–178 行
-    if [ -x "$MODEM_UP_HOOK" ]; then
-        log "1) 调用 modem-up hook: $MODEM_UP_HOOK"
-        "$MODEM_UP_HOOK" >>"$LOG" 2>&1
+    if [ -x "$MODEM_UP_HOOK" ]; then
+        # v7: modem-up.sh 里的"cat state 触发"已被证伪（state_show 无副作用）；只用其 --check-only 诊断
+        log "1) 调用 modem-up hook（仅诊断）: $MODEM_UP_HOOK --check-only"
+        "$MODEM_UP_HOOK" --check-only >>"$LOG" 2>&1 || true
@@ 第 420–430 行 汇总/sync 之前（脚本退出前）
+verify "dmesg > /cache/dmesg-v7.txt 2>/dev/null; cp /tmp/modem-up.log /cache/ 2>/dev/null"
```
> 现有 kickstart 段（330–…行）建议加保护：`fwpath` 写在 WLAN FW 未就绪时会阻塞 20s（v6 L335），用 `timeout 8` 包一层并先等 `/dev/wlan` 出现（若 toybox 有 `timeout`；否则后台写+轮询）。这一步属 WLAN 阶段，不影响 modem 验证。

### 5.3 payload 新增文件清单

**必需新增：无。** 触发全走内核已有接口（debugfs 文件 / `/dev/subsys_modem` 设备节点 + shell `exec`），不需要 pm-service/pm-proxy、不需要 extra .so。
- 若 `mknod` 兜底要用：只用 toybox `mknod`（TWRP 自带）；class 路径 `/sys/class/subsys/subsys_modem/dev` 已由反汇编证实（class 名 "subsys"）。
- 保持现有 payload 即可（`libmdmdetect.so`/`libperipheral_client.so` 等已在，但 v7 不依赖它们）。
- `artifacts/netrec-init.rc` 的 v7-1/v7-2 两行 + 脚本 patch 会由 `tools/out/build-netrec-final.sh` 自动打进去（它 cp `tools/wifi-load-recovery.sh` 和 `artifacts/netrec-init.rc`）。

### 5.4 重建 + 刷写命令（lead 执行）

```bash
cd $HOME/mi6-netrec
bash tools/out/build-netrec-final.sh          # 产出 artifacts/netrec.img + tools/out/netrec-build-report.json
python3 tools/bootimg.py info artifacts/netrec.img | head -12
md5sum artifacts/netrec.img
# 刷写前校验：tools/flash-recovery.sh 默认 dry-run，确认 --execute；先记录当前 recovery md5
```

### 5.5 验证命令与预期 dmesg（v7 上机后按此判读）

**阶段 A：modem 触发（本次核心）**

```sh
# recovery 内 / adb 5555 / TWRP 终端
grep -a "3a)\|3b)" /cache/netrec.log
for d in /sys/bus/msm_subsys/devices/*/; do [ "$(cat $d/name)" = modem ] && echo "$d $(cat $d/state)"; done
ls -l /dev/subsys_modem; cat /sys/class/subsys/subsys_modem/dev 2>/dev/null
cat /sys/kernel/debug/msm_subsys/modem 2>/dev/null   # 挂 debugfs 后应能看到状态/字符串
dmesg | grep -iE "Changing subsys|modem\.mdt|mba\.mbn|MBA boot|modem: Brought out of reset|ipa3_ssr_notifier|rmt_storage_open_cb"
cat /cache/dmesg-v7.txt | tail -300
```

预期出现（任一触发路径成功后；时间从触发时刻起 0–3s）：

```
subsys-restart: __subsystem_get(): Changing subsys fw_name to modem        # 仅 /dev/subsys_modem 路径会打印；debugfs get 路径不打印
ueventd: firmware: loading 'modem.mdt' for '/devices/soc/4080000.qcom,mss/firmware/modem.mdt'
pil-q6v5-mss 4080000.qcom,mss: modem: loading from 0x000000008d000000 to 0x0000000094000000
ueventd: firmware: loading 'mba.mbn' for '/devices/soc/4080000.qcom,mss/firmware/mba.mbn'
pil-q6v5-mss 4080000.qcom,mss: MBA boot done
subsys-pil-tz 4080000.qcom,mss: modem: Brought out of reset              # 判定 ONLINE 的硬标志
ipa-wan ipa3_ssr_notifier_cb:2544 IPA received MPSS BEFORE_POWERUP
ipa-wan ipa3_ssr_notifier_cb:2551 IPA BEFORE_POWERUP handling is complete
rmt_storage_open_cb: Processing: Open Request for /boot/modem_fs1        # ONLINE 后 ~0.2s
# state: ONLINE
```

**阶段 B：WLAN 链（A 成功后再看，属于下一卡点，不在本任务闭环）**

```
# tftp 侧（本次必须看到 modem 的 RRQ）：
tail -50 /cache/netrec-tftp.log        # /readonly/firmware/image/wlanmdsp.mbn
# 内核 side：
icnss: QMI Server Connected: state: 0x981
ueventd: firmware: loading 'wlan/qca_cld/WCNSS_qcom_cfg.ini' …
ueventd: firmware: loading 'wlan/qca_cld/wlan_mac.bin' …
hdd_wait_for_recovery_completion: Recovery completed successfully
cds_enable: CDS Start is successful
ls /sys/class/net            # 应出现 wlan0
```
若 A 成功而 B 断在 tftp：优先查 `/vendor/rfs/msm/mpss/readonly/firmware -> /firmware`（§5.1/5.2c）+ tftp_server 进程 + `/persist/rfs/shared/server_info.txt=TFTP_SERVER.1.0`。若 B 断在 `/dev/wlan`/`fwpath`：参考 pstore 里 wifi@1.0-service 行为，考虑用 stock `android.hardware.wifi@1.0-service` 二进制（TWRP 有 hwservicemanager）或更细的 kickstart 序列（下一轮任务）。

---

## 6. 未证实项 + 给 lead 的只读采集命令

| # | 未证实 | 采集命令（Android，root 只读） | 期望 |
|---|---|---|---|
| U1 | Android 7.753s 的 open 者确为 **pm-service**，且它长期持有 `/dev/subsys_modem` fd | `ls -l /dev/subsys_*`；`ls -l /sys/class/subsys/`；`PID=$(pidof pm-service); ls -l /proc/$PID/fd 2>/dev/null | grep -i subsys`；`logcat -d -b all | grep -iE "PerMgrSrv|voting for|Found internal modem|new state"` | `/dev/subsys_modem` 存在且 pm-service fd 表里有它（闭环 §3.5） |
| U2 | Android 的 `/sys/kernel/debug/msm_subsys/modem` 可读、内容格式 | `mount | grep debugfs`；`ls -l /sys/kernel/debug/msm_subsys/ | head`; `cat /sys/kernel/debug/msm_subsys/modem` | 存在且显示状态；验证 debugfs 入口名/权限（0644） |
| U3 | recovery 里 `mount -t debugfs` 能成功；`echo get > …/modem` 的返回码与副作用 | 只能 v7 上机验证（recovery 内） | 写入可能 EIO，但 dmesg/state 应变化 |
| U4 | TWRP ueventd 是否自动创建 `/dev/subsys_modem`（若没有，脚本 mknod 兜底是否可用） | v7 recovery 内 `ls -l /dev/subsys*; cat /sys/class/subsys/subsys_modem/dev` | 有节点；无则 `mknod c <maj> <min>` 后 open 仍应触发 |
| U5 | 仅 modem ONLINE 是否足够让 WLAN FW 起（tftp+wlanmdsp 链路） | v7 阶段 B 的 dmesg+tftp 日志 | 期望 `icnss QMI Server Connected` |
| U6 | modem 的 DT `desc->depends_on` 是否为空（影响触发时的递归依赖） | Android：`cat /proc/device-tree/soc/4080000.qcom,mss/qcom,* 2>/dev/null | strings`；或 `grep -r "" /proc/device-tree/soc/4080000.qcom,mss/ 2>/dev/null` | 无 `depends-on` 即空（ipa_fws 已在线也不阻塞） |
| U7 | `smd_tty` 打开 `/dev/smd*` 是否也能触发（备选入口） | recovery 内 `ls -l /dev/smd*`（v7 dump） | 仅记录，不作为 v7 路径 |
| U8 | v3/v4 轮 `last_log/last_kmsg` 陈旧原因（TWRP 未正常退出不刷新） | 无需采集；v7 脚本已改为主动写 `/cache/dmesg-v7.txt` | — |

补充（本机已做的只读证据，无需手机）：
- `readelf -d /vendor/bin/pm-service`（system.img 抽取）：NEEDED 含 libbinder/libqmi_csi/libmdmdetect/libperipheral_client → 反证 recovery 里直接跑 pm-service 的成本（binder+vndbinder+qmi 全链），故 v7 不应依赖它。
- system.img 内 ueventd 规则原文：`/dev/subsys_* 0640 system system`（`grep -aob "/dev/subsys"` @2645148954/2941092395/2998519723/3239273328，其中 2998519723 附近的 rc 文本）。

---

## 7. 最坏情况退路

1. **v7 阶段 A 失败**（state 仍 OFFLINING 且无 modem.mdt 加载）：
   - 先看 `/cache/netrec.log` 的 3a/3b 行确定是"入口不存在/打不开"还是"触发了但 PIL 失败"；
   - 触发了但 PIL 失败 → `/firmware` 挂载/ueventd 时序问题（回到 v5 前的坑，检查 init `on fs` 是否真的跑了、`/dev/block/bootdevice` 是否 ready）；
   - 入口不存在 → 手工 `mknod`（class 路径见 §5.3），或改用 `smd_tty` 入口（§6 U7），或退到 Plan C。
2. **Plan C（已有备份，随时可退）**：Android 内临时 root（CVE-2019-2215，实测 5/5 成功）→ `adb shell` stdin 流式 dd 写 recovery/boot/system；风险高于 recovery 联网，但完全不依赖 modem/WLAN。备份 `$HOME/mi6-backup/partitions/`（recovery 原 md5 `<stock-recovery-md5>`）。
3. **Plan B（mainline）**：R7/R11 评估中；WCN3990 的 ath10k_snoc 路线也绕不开 modem 的话，优先级低于 Plan C。
4. 任何情况下：boot 分区未动，长按电源 10s 即可回 Android；recovery 坏掉可用备份镜像 dd 回滚。

---

## 附录 A：本报告引用的关键地址/字符串速查

| 项 | 值 |
|---|---|
| 内核链接基址 | `0xffffff8008080000`（KASLR off 已由 CVE 工作实测） |
| `__subsystem_get` / `subsystem_get` / `subsystem_get_with_fwname` | off `0x49573c` / `0x495934` / `0x495a6c` |
| `subsys_device_open` / `subsys_device_close` / `subsystem_put` | off `0x495a80` / `0x495694` / `0x4954c4` |
| `subsys_debugfs_write`（restart/get/put） | off `0x49594c`；命令串 `restart`@0x16f19f4、`get`@0x162dd5a、`put`@0x167ea63 |
| 子设备 char fops（.open/.release） | fops @0x1026788；open ptr 0x10267e0、release ptr 0x10267f0 |
| debugfs fops（read/write/simple_open） | fops @0x1026698（read 0x10266a8, write 0x10266b0, open 0x10266f0） |
| 设备名/类名格式串 | `subsys%d`@0x1612484、`subsys_%s`@0x16124e4、`msm_subsys`@0x1612338、类名 `subsys`@0x161233c |
| "Changing" 打印格式 | `subsys-restart: %s(): Changing subsys fw_name to %s\n` @0x161214b |
| 状态字符串表 | @0x10265e0 = [OFFLINING, OFFLINE, ONLINE] |
| `subsys_restart_init`（bus_register + debugfs_create_dir + class_create） | off `0x19b426c` 起 |
| 复现命令 | `llvm-objcopy -I binary -O elf64-littleaarch64 -B aarch64 recovery_Image Image.elf`；`llvm-objdump -D --no-show-raw-insn --start-address=0x49573c --stop-address=0x495934 Image.elf` |

## 附录 B：v7 之后建议的最小下一轮（R12 候选）

1. 阶段 A 一旦 ONLINE，立刻抓全量 `dmesg > /cache/dmesg-v7.txt` + `cat /sys/kernel/debug/msm_subsys/*` + `/cache/netrec-tftp.log`；
2. 若 WLAN 阶段卡 tftp/`/vendor/rfs`，补 §5.1 的 symlink 后复测；
3. 若 WLAN 阶段卡 `/dev/wlan`/HAL kickstart，研究用 stock `android.hardware.wifi@1.0-service` + `hostapd`/`wpa_supplicant` 的最小 HAL 替身（TWRP 有 hwservicemanager/servicemanager 二进制，但需 binder 与 SELinux 上下文齐备；成本待评估）。

---

## 8. v7/v8 实测回填与日志判读决策树（2026-12-12 23:40，来自 lead）

- **v7**（≈R10 版本）：已刷、未通。已实现 `/dev/subsys_modem` open 触发（3b，fd 9 保持），但**尚无** `/vendor/rfs` symlink、无 debugfs。
- **v8**（md5 `76c6fcc7…`，待刷）= v7 + (a) init `on fs`：`symlink /system/vendor/rfs /vendor/rfs`；`mkdir /sys/kernel/debug` + `mount debugfs debugfs /sys/kernel/debug`；(b) 脚本 3b：open 后派生**独立保活 subshell** 持 fd，60s 未 ONLINE 则 fallback `echo get > /sys/kernel/debug/msm_subsys/modem` 再等 60s；(c) 成功路径脚本常驻不掉 fd。→ 与本文 §5 的 patch 建议一致（v8 已覆盖 v7-1/v7-2 与 5.2(a)(b)）。

拿到 v7 的 `/cache/netrec.log` 后按以下顺序判读（决定 v8 重点）：

| 日志现象 | 判读 | 下一步 |
|---|---|---|
| `3b) /dev/subsys_modem 不存在` 且无 `3b) mknod …` | TWRP ueventd 没给 class 设备建节点 | 查 recovery 内 `ls -l /sys/class/subsys/`；若无该 class → 类设备注册失败（不该发生，内核已 probe）；若有 → 用 `cat /sys/class/subsys/subsys_modem/dev` 手工 mknod |
| 有 `3b) mknod /dev/subsys_modem c MAJ MIN` 但仍 `不存在/打不开` | mknod 参数或 cdev 未 add | `ls -l /sys/class/subsys/*/dev` 核对 7 个设备的 maj:min；open 返回 ENXIO=没有对应 cdev |
| `3b) 已打开 …` 但 dmesg 无 `Changing subsys fw_name to modem`、state 仍 OFFLINING | open 成功但 `__subsystem_get` 早退：minor 匹配错设备 / `try_module_get(desc->owner)` 失败 / `desc->depends_on` 递归失败 | 对比 `/sys/class/subsys/*/dev` 全部 maj:min；若 open 命中的是别的子系统，dmesg 会有对应的 "Changing…to <其它名>"；都没有则 mknod 的 min 与 modem 不匹配 |
| 有 `Changing subsys fw_name to modem`，无 modem.mdt/mba 加载 | 触发成功，PIL 固件供给失败 | 查 `/proc/mounts | grep firmware`、`/sys/module/firmware_class/parameters/path`、ueventd 是否在（v5/v6 证明这条链 OK；失败多半是 /firmware 未挂上） |
| 有 `modem: loading from 0x8d000000` / `MBA boot done` 但无 `modem: Brought out of reset` | PIL/MBA 认证失败或等待 EFS | 看更早 `pil-q6v5-mss`/`Failed to locate` 行、`rmt_storage` 是否在跑 |
| 有 `Brought out of reset` / state=ONLINE | 阶段 A 成功 ✅ | 进入阶段 B：看 `/cache/netrec-tftp.log` 是否有 `wlanmdsp.mbn` RRQ、`icnss: QMI Server Connected`、wlan0 |

v8 的两个注意点：
1. **debugfs `get` 的返回码不可作为判据**：本内核 `subsys_debugfs_write` 的 "get" 分支在 `subsystem_get` 成功返回非空指针后仍走 `-EIO`（反汇编 off 0x495a14→0x4959f0），即 `echo get` 可能报 I/O error，但 `__subsystem_get→powerup` 已在返回前发生。只看 state/dmesg。
2. **fallback 在 60s 后执行是安全的**：此时 open 已持一份引用，`get` 再加一份，不会重复/冲突；即使 open 路径失败，get 也能独立拉起。因此 v8 若仍失败，最可能是 `msm_subsys/modem` debugfs 文件不存在（debugfs 未挂成功）或 `/dev/subsys_modem` 节点问题，而非触发机制本身。
