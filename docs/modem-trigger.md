# R10：Android 7.753s「modem 上电」真实触发者溯源 & recovery 最小触发方案

> 任务：task-11（R10 溯源，r10-modem-trigger）｜2026-12-12
> 方法：stock 内核 Image（`4.4.78-perf-g075c3f9`，md5 `b2d1ead663095ac33e9660cc6feb63cb`，与 `artifacts/unpack/recovery_Image` **完全相同**）反汇编 + 完整 kallsyms xref；stock `system.img` 二进制/rc 静态分析；Android pstore 早期 dmesg 时序；lead 在运行态 Android 的只读采集佐证。
> **未操作手机**（真机数据均由 lead 代采，见 §2.8）。标记：✅证实 / 🟡未证实 / ❌证伪。

---

## TL;DR（结论先行）

0. **✅真机验证（v7 recovery，2026-12-12 23:27）**：按方案 B（`exec 9</dev/subsys_modem` 保持 fd）
   在 recovery 里 open 后，dmesg 实测出现：
   `[16.901101] subsys-restart: __subsystem_get(): Changing subsys fw_name to modem` →
   `[16.902947] pil-q6v5-mss … modem: loading from 0x8d000000 to 0x94000000` →
   `[16.976938] MBA boot done` → `[17.927920] modem: Brought out of reset` →
   `state=ONLINE`，`/dev/subsys_modem` 的 fd 保持（`15 -> /dev/subsys_modem`）。
   与本文预测**逐字一致**（详见 §2.10）。⚠️ 但 WLAN 仍未起（wlan0 未出现）：新卡点在 **modem 侧 WLAN
   protection-domain（`msm/modem/wlan_pd`）没起来**，见 §2.10/§5。

1. **触发机制（✅反汇编证实）**：userspace `open("/dev/subsys_modem")`（char 设备 `243:6`）
   → 内核 `subsys_device_open()`
   → `__subsystem_get(desc->name, desc->fw_name)`，即 `("modem","modem")`
   → `notify_each_subsys_device(BEFORE_POWERUP)` → `desc->powerup`（偏移 0x128）= `modem_powerup`
   → `pil_boot()` → `request_firmware("modem.mdt"/"mba.mbn")` → 9.35s「Brought out of reset」。
   **关闭 fd 会 `subsystem_put`，refcount 归零即调 `desc->shutdown` 把 modem 关掉** ⇒ 必须保持 open。

2. **Android 7.753s 的触发者（✅高置信）**：
   **`/vendor/bin/pm-service`（init 服务名 `per_mgr`，7.105524 启动）** —— 在收到
   **`/vendor/bin/pm-proxy`（服务名 `per_proxy`，7.699156 启动，由 `init.svc.per_mgr=running` 触发）**
   的首个「internal modem」vote 后，用 `libmdmdetect.get_system_info()` 枚举出的
   `"/dev/subsys_modem"` 路径做 `open(path, O_RDONLY)` 并**把 fd 存下来当 vote 引用**（7.753574 内核收到 open，晚于 per_proxy 启动 54ms）。
   - 决胜判据：内核里 `__subsystem_get` 只在**调用方传了非 NULL `fw_name`** 时才打印
     `Changing subsys fw_name to %s`；传 NULL 的 `subsystem_get(name)` 路径**静默**。
     7.753574 那条日志 ⇒ 只能来自 `subsys_device_open`（或 `with_fwname`，但其 builtin 调用者只有 venus/slpi，见 §1.2/§2.7）。
   - ❌ 已排除：`ipc_router smd remote probe`、`glink_xprt_ch_open`、`smd_tty_port_activate`、
     `ipa3_write`、`pil_vote_load_worker`、`subsys_debugfs_write`（都调 `subsystem_get(name)`，fw_name=NULL，不会打这条日志）；
     `qca_cld3_wlan.ko`（strings 中 `subsystem_get*` 0 命中）；`ss_ramdump`（7.7859 才启动，晚了 32ms）；
     `ssr_setup`（只读写 sysfs `/sys/bus/msm_subsys/...`，不 open `/dev/subsys_*`）。

3. **recovery 最小触发（按可行性排序）**：
   - **方案 A（首选，无需 fd 生命周期管理）**：挂 debugfs 后 `echo get > /sys/kernel/debug/msm_subsys/modem`
   - **方案 B（v7 已采用；与 Android 等价）**：`mknod /dev/subsys_modem c 243 6`（若 ueventd 未建）→ `exec 9</dev/subsys_modem` 并**常驻不关**
   - 方案 C stock 服务：pm-service/pm-proxy 依赖 binder+servicemanager+QMI+libperipheral_client，recovery 不可行（仅讨论）
   - 方案 D QMI/ipc_router 客户端：不最小（仅讨论）
   - 方案 E 内核态函数指针劫持（CVE-2019-2215 任意写）：仅讨论，不推荐
   前置硬条件：**触发前 `/firmware` 与 `/vendor/firmware_mnt`（cmdline `firmware_class.path=/vendor/firmware_mnt/image`）必须已挂好、ueventd 在跑**，否则 request_firmware 60s 超时。

---

## 1. 内核机制（反汇编证据）

内核：`Image` = 31,600,432 B，链接基址 `_head=_text=0xffffff8008080000`（KASLR 实测关闭），
**file offset = vaddr − 0xffffff8008080000**（已用 rodata 字符串与 BL 目标双向校验）。
工具：`llvm-objdump`（把 raw Image 包成最小 ELF64 后反汇编）+ 自写 BL/adrp xref 扫描器（`tools/kdis.py`、`tools/refs3.py`，见 §附录 B）。

### 1.1 符号地址表（`Image.kallsyms`）

| 符号 | 地址 | 说明 |
|---|---|---|
| `__subsystem_get` | `0xffffff800851573c` | 真正的 get/powerup 实现 |
| `subsystem_get` | `0xffffff8008515934` | 包装：`__subsystem_get(name, NULL)`（x1=0） |
| `subsystem_get_with_fwname` | `0xffffff8008515a6c` | 包装：`__subsystem_get(name, fw_name)` |
| `subsys_device_open` | `0xffffff8008515a80` | `/dev/subsys_*` 的 **.open** → `__subsystem_get`（BL@`0x8515b00`） |
| `subsys_device_close` | `0xffffff8008515694` | `/dev/subsys_*` 的 **.release** → `subsystem_put` |
| `subsystem_put` | `0xffffff80085154c4` | refcount−1；归零 → `desc->shutdown` |
| `subsys_register` | `0xffffff8008513fcc` | 创建设备：debugfs 文件、class 设备 `/dev/subsys_%s`、cdev、devt |
| `subsys_restart_init` | `0xffffff8009a34210` | 创建 bus `msm_subsys`、debugfs 目录、class `subsys`、chrdev 区（major 243） |
| `subsys_debugfs_write` | `0xffffff800851594c` | debugfs 写处理（`restart`/`get`/`put`） |
| `subsys_debugfs_read` | `0xffffff80085138e4` | debugfs 读处理，格式 `"%d\n"` = **refcount** |
| `subsystem_restart_dev` | `0xffffff8008513674` | debugfs `restart` 走的完整 SSR |
| `subsys_device_fops` | `0xffffff80090a6788` | `.open`=+0x58=subsys_device_open，`.release`=+0x68=subsys_device_close（read/write/ioctl 全 NULL） |
| `subsys_debugfs_fops` | `0xffffff80090a6698` | `.read`=+0x10，`.write`=+0x18，`.open`=simple_open |
| `subsys_attrs` | `0xffffff8009c8bfa8` 起 | 总线设备属性组（name/state/restart_level/crash_count/firmware_name/system_debug…） |

### 1.2 谁调用 `__subsystem_get` / `subsystem_get*`（全量 BL xref，无遗漏）

**`__subsystem_get` 直接调用者只有 3 个**：

| 调用点 | 所属函数 | 传入 fw_name | 打印日志？ |
|---|---|---|---|
| `0x8515940` | `subsystem_get` | **NULL** | ❌静默 |
| `0x8515a74` | `subsystem_get_with_fwname` | **非 NULL** | ✅打印 |
| `0x8515b00` | `subsys_device_open` | `desc->fw_name`（数组地址，必非 NULL） | ✅打印 |

**`subsystem_get(name)` 的 builtin 调用者（10 处）**：

| 调用点 | 函数 | 触发场景 | 与 modem 关系 |
|---|---|---|---|
| `0x84f7590` | `msm_ipc_router_smd_remote_probe+0x1c4` | SMD 传输 probe | 本机 boot 未执行（见 §2.7） |
| `0x84f8b28` | `glink_xprt_ch_open+0x9c` | GLINK 通道 open | 需先有通道活动 |
| `0x84fd02c` | `apr_load_adsp_image+0x30` | ADSP | 非 modem |
| `0x850198c`/`0x8501a30` | `adsp_load_fw+0xf4/+0x198` | ADSP | 非 modem |
| `0x8515784` | `__subsystem_get+0x48` | restart-group 领袖递归 get | 传 NULL，静默 |
| `0x8515a14` | `subsys_debugfs_write+0xc8` | debugfs 写 `get` | fw=NULL，静默但**会 powerup**（方案 A） |
| `0x858325c` | `smd_tty_port_activate+0x284` | SMD TTY | 非 modem |
| `0x85e12c8` | `a5xx_microcode_load+0xf8` | GPU 微码 | 非 modem |
| `0x8ac37dc` | `ipa3_write+0x1d0` | IPA 字符设备写 | fw=NULL；且 /dev/ipa 无客户端写入时不会发生 |
| `0x8ea7470` | `pil_vote_load_worker+0x2c` | ipc_router 的 PIL vote | fw=NULL |

**`subsystem_get_with_fwname` 的 builtin 调用者（2 处）**：
`0x88bdeb4 venus_hfi_core_init.part.46`（venus）、`0x8b88c84 slpi_load_fw`（slpi，fw_name=`slpi_v2`）。
— 这就是 pstore 里 `6.972362 Changing subsys fw_name to slpi_v2` 的来源：sensors-ssc 驱动 `slpi_loader_do` 调度工作（6.972346）后 16µs；**与 7.753s 的 modem 无关**。

### 1.3 日志语义判据（本次溯源的关键）

`__subsystem_get` 反汇编（`0x8515750`–`0x85157f0`）：

```
0x8515758  mov  x21, x1              ; x21 = fw_name
...
0x85157b4  ldr  w0, [x19,#0x498]     ; dev->count
0x85157b8  cbnz w0, 0x85158d4        ; count!=0 → 只加引用，不 powerup
0x85157bc  cbz  x21, 0x85157f0       ; ★ fw_name==NULL → 跳过打印
0x85157c0  adrp/add x1=0xffffff80090a6940 "__subsystem_get"
0x85157c4  adrp/add x0=0xffffff800969214d  "subsys-restart: %s(): Changing subsys fw_name to %s\n"
0x85157d8  bl   printk               ; printk(fmt, "__subsystem_get", fw_name)
0x85157dc  strlcpy(desc->fw_name (desc+8, char[256]), fw_name, 0x100)
0x85157f0  notify_each_subsys_device(&dev, 1, 2)   ; BEFORE_POWERUP
0x851582c  ldr  x0,[x29,#0x48] (=dev); ldr x0,[x0] (=desc); ldr x1,[x0,#0x128] ; desc->powerup
0x8515838  blr  x1                    ; modem_powerup(desc)
```

- 另一条括号格式 `"Changing subsys [%s] fw_name to [%s]"`（`0x9692107`）在别处（restart 路径），本机 pstore 没出现。
- ⇒ **看到不带括号的 `Changing subsys fw_name to modem`（7.753574）= 调用方传了非 NULL fw_name。
  在全部候选里，只有「userspace open `/dev/subsys_modem`」(subsys_device_open 把 `desc->fw_name` 传入) 能产生它。**
  ✅ 这一条把「ipc_router/glink/QMI 栈把 modem 拉起来」的旧假设直接证伪（那些路径 fw_name=NULL，只会静默 powerup）。

### 1.4 设备接口是怎么建出来的（`subsys_restart_init` + `subsys_register` 反汇编）

`subsys_restart_init`（initcall，`0x9a34210`）：
1. `mutex_init`；2. `bus_register(&msm_subsys_bus)`（bus 名 **`msm_subsys`**，`0x9624f07`）；
3. `debugfs_create_dir("msm_subsys", NULL)` → **`/sys/kernel/debug/msm_subsys`**（字符串 `0x9692338`）；
4. `__class_create(NULL, "subsys", &lock_key)` → **`/sys/class/subsys/`**（字符串 `0x969233c` = `"subsys"`）。

`subsys_register(desc)`（`0x8513fcc`）为每个子系统：
1. `dev_set_name(&dev->dev, "subsys%d", id)` + `device_register` → 总线设备 **`/sys/bus/msm_subsys/devices/subsys0..6`**
   （带 `name`/`state`/`restart_level`/`crash_count`/`firmware_name`/`system_debug` 等属性，`subsys_attrs` 属性组）；
2. `debugfs_create_file(desc->name, 0644, msm_subsys_dentry, dev, &subsys_debugfs_fops)`
   → **`/sys/kernel/debug/msm_subsys/<name>`**（本机：`.../modem`）；
3. `alloc_chrdev_region(&devt, 0, 4, "subsys")`（首个设备的 major 由内核动态分配，本机 **243**），minor 逐子系统 +1；
4. `device_create(subsys_class, parent=desc->[0x110] /*mss 平台设备*/, devt, NULL, "subsys_%s", desc->name)`
   → **`/sys/class/subsys/subsys_modem`**（字符串 `0x96924e4`），ueventd 据此建 **`/dev/subsys_modem`**；
5. `cdev_init(&dev->cdev, &subsys_device_fops)` + `cdev_add(&dev->cdev, devt, 1)`，并把 `devt` 存到 `dev+0x528`。

`subsys_device_open`（`0x8515a80`）反汇编要点：
遍历设备链表，用 `dev->devt & 0xfffff`（minor）与 `inode->i_rdev & 0xfffff` 匹配；
命中后 `__subsystem_get(desc->name, &desc->fw_name[0])`（x0=`[desc+0]` 名字，x1=`desc+8` 的 fw_name 数组）。
不支持 read/write/ioctl（fops 里全 NULL）——**open 本身就是「上电/加引用」操作**。

`subsystem_put`（`0x85154c4`）反汇编要点：
`dev->count==0` 时再 put → printk + `brk #0x800`（**refcount mismatch 告警**）；
`count--` 归零 → notify(BEFORE_SHUTDOWN) → 关时钟/寄存器 → `desc->shutdown(desc, 0)`（`0x85155fc` 间接调用）
⇒ **最后一次 close 会真的关 modem**。

`subsys_debugfs_write`（`0x851594c`，最多取 9 字节 + `strim`）支持三个命令（字符串 `restart`@`0x97719f4`、`get`@`0x96add5a`、`put`@`0x96fea63`）：

| 写入 | 动作 | 内核效果 | 是否打印 Changing 日志 |
|---|---|---|---|
| `get` | `subsystem_get(desc->name)` | 加引用；count 0→1 时 powerup（PIL 加载固件） | ❌（fw_name=NULL） |
| `restart` | `subsystem_restart_dev(dev)` | 完整 SSR：先 shutdown 再 powerup（**不要用**，会先关） | 视路径 |
| `put` | `subsystem_put(dev)` | 减引用；归零则 shutdown modem | ❌ |
| 其他 | 返回 `-EINVAL` | — | — |

`subsys_debugfs_read`：`snprintf(buf, 40, "%d\n", dev->count)` ⇒ `cat /sys/kernel/debug/msm_subsys/modem` 打印**当前引用计数**（触发前应为 `0`，`get`/open 后为 `1`）。这是最省事的验证手段。

### 1.5 本机对象布局速查（反汇编实测）

- `subsys_device`：`[dev+0x000]=desc`，`[dev+0x490]=module`，`[dev+0x498]=count(u32)`，`[dev+0x4c0]=cdev`，`[dev+0x528]=devt`。
- `subsys_desc`：`[+0x000]=name(char*)`，`[+0x008]=fw_name(char[256])`，`[+0x108]=restart-group 领袖名(char*)`，`[+0x110]=parent device`，`[+0x118]=module`，`[+0x120]=shutdown`，`[+0x128]=powerup`，`[+0x168]=powerup 失败后是否跳过 shutdown 的标志`。
- modem 的 `powerup` = `modem_powerup` → `pil_boot()`（`pil-q6v5-mss`），`fw_name="modem"` 来自 DT `qcom,firmware-name`。

---

## 2. Android 7.753s 触发者取证

### 2.1 pstore 时间线（`artifacts/pstore-console.txt`，行号为该文件行）

| 时刻 | 行 | 事件 |
|---|---|---|
| 6.972106 | 2178 前 | `init: processing action (early-boot)`；adsp_loader/sensors-ssc 调度加载 |
| 6.972346/362 | 2178 | `slpi_loader_do: scheduling work` → **16µs 后** `Changing subsys fw_name to slpi_v2`（内核 `slpi_load_fw`→`with_fwname`，✅非 modem） |
| 7.105524/635 | 2320/2321 | `init: starting service 'per_mgr'`（= **pm-service**） |
| 7.260783 | 2387 | `Changing subsys fw_name to spss` → 7.301199 `spss: Failed to locate spss.mdt(rc:-11)`。**同款 open 路径在 boot 早期已被用过一次**（pm-service 的 peripheral 表含 spss，见 §2.4） |
| 7.694523 | — | `processing action (persist.sys.ssr.restart_level=*)` |
| 7.694642/760 | 2469/2471 | `init: starting service 'ssr_setup'`（oneshot，7.772926 exit 0；**只碰 sysfs，不是触发者**） |
| 7.698988 | 2478 | `processing action (init.svc.per_mgr=running)` |
| 7.699156/300 | 2479/2480 | `init: starting service 'per_proxy'`（= **pm-proxy**） |
| 7.752249 | 2595 | `starting 'wificond'`（WiFi 框架，非 modem 触发者） |
| **7.753574** | **2598** | **`subsys-restart: __subsystem_get(): Changing subsys fw_name to modem` ← 触发点** |
| 7.757280/758906 | — | `ipa-wan ipa3_ssr_notifier_cb: IPA received MPSS BEFORE_POWERUP` / handling complete（IPA 只是 subsys_notif 观察者） |
| 7.768 | 2619 | `ueventd: firmware: loading 'modem.mdt' …` |
| 7.772087 | — | `class_start main … returned 0 took 65.6ms` |
| 7.773536 | 2629 | `pil-q6v5-mss 4080000.qcom,mss: modem: loading from 0x8d000000 to 0x94000000` |
| 7.784230/795098 | — | `mba.mbn` 加载 → 7.913855 `Loading MBA` → 7.985048 `MBA boot done` |
| 9.352631 | — | `pil-q6v5-mss … modem: Brought out of reset` |
| 9.476824 | — | `apr_tal_link_state_cb: edge[mpss] link state[0]` |
| 9.481720/771 | — | `Subsystem error monitoring/handling services are up` / `modem: Power/Clock ready interrupt received` |
| 9.582202/269 | — | `rmt_storage…Open Request for /boot/modem_fs1` / `sysmon_clnt_svc_arrive… modem's SSCTL service` |
| 10.247391 | 3268 | `icnss: QMI Server Connected: state: 0x981`（**modem 起来之后** WLAN QMI 才连上） |

### 2.2 用户态「唯一能 open `/dev/subsys_*` 的组件」证据

1. 内核 `device_create(..., "subsys_%s", desc->name)` ⇒ 节点名 `/dev/subsys_<name>`（§1.4）。
2. stock `system.img` 里 `/vendor/ueventd.rc:269`：`/dev/subsys_* 0640 system system` ⇒ **这些节点是给 userspace 用的**（✅lead 实测 7 个节点 `crw-r----- system system 243,0..6`，modem=**243:6**）。
3. 对 5.3GB `system.img` 全盘 grep（`grep -aob "/dev/subsys"`，4 处命中经 `debugfs icheck`+`ncheck` 定位）：
   - `/vendor/lib/libmdmdetect.so`
   - `/vendor/lib64/libmdmdetect.so`
   - `/vendor/ueventd.rc`
   - 1 处位于未分配块（已删文件，忽略）
   ⇒ **全系统只有 `libmdmdetect` 会构造 `/dev/subsys_*` 路径**；链接它的二进制只有 4 个：
   `pm-service`、`pm-proxy`、`ssr_setup`、`subsystem_ramdump`（`readelf -d` 证实）。
4. `ssr_setup` 只 import `get_soc_name`（只读 `/sys/bus/esoc/...`），**不会**构造 `/dev/subsys_%s`（该字符串只在 `get_system_info`/`get_esoc_details` 里用）；且它 7.6948–7.7729 全程在跑 → 时段上吻合但**能力上不可能**，排除。

### 2.3 `libmdmdetect.so` 的关键代码（反汇编）

- `get_system_info(struct system_info *out)` `0x1984`：
  1. `stat/open/opendir("/sys/bus/esoc/devices")`（0x202d）先找外置 modem；
  2. `opendir("/sys/bus/msm_subsys/devices")`（0x22f4）→ 对每个 `subsysN` 用 **read_file(0x1070)** 读 `<dev>/name`（格式 `%s/%s/name`）；
  3. 名字以 `modem`/`slpi`/`spss` 开头的 → 调 `get_subsystem_info(&out->items[i], name)`。
- `get_subsystem_info(out, name)` `0x17a0`：
  - 根据名字前缀填 `type`；`strlcpy` 名字/端口/link；
  - **`snprintf(out+0x44, 255, "/dev/subsys_%s", name)`**（`0x1954`–`0x1968`，字符串 `0x222b`）⇒ **`soc_info` 里带着字符设备路径**。
- `read_file(path, buf, len)` `0x1070`：`__open_2(path, O_RDONLY)` + `read` + 去尾换行（lib 里**唯一**的 `open` 调用点，说明它自己不会 open `/dev/subsys_*`）。

### 2.4 `pm-service`（per_mgr）的关键代码（反汇编）

- 构建 peripheral 表时调用 `get_system_info(sp+0x10)`（`0x5ad8`），遍历 subsystem 记录（stride `0x364`，最多 4 esoc+8 internal），
  只保留 3 类名字（`.data 0xe188`：**`"modem"`**、`+0x88 = "slpi"`、`+0x110 = "spss"`）。
- 构造 peripheral 对象：`new(0x100)`，构造函数参数 `x1=name, x2=&soc_info[+0x44]`（即 **"/dev/subsys_<name>"**，`0x5720`）→ 存进对象 `[+0x10]`。
- **vote → 上电** 的代码（`0x7d98`–`0x7e18`）：
  ```
  0x7dbc  ldr  x0, [x20, #0x10]     ; x0 = object->dev_path  = "/dev/subsys_modem"
  0x7dc0  mov  w1, wzr              ; O_RDONLY
  0x7dc4  bl   open
  0x7dc8  str  w21, [x20, #0x90]    ; ★ object->fd = fd （vote 引用，长期持有）
  0x7dd8  cmp  w21, #0x1 ; b.lt 错误处理
  0x7de0  ldr w11,[x20,#0xa0] ; +1   ; object->voters++
  0x7dfc  property_set("vendor.peripheral."+name+".state", "ONLINE")
  0x7e10  mov w1,#3 ; bl set_state    ; 状态机 → ONLINE
  ```
  只有 `[obj+0xc0]` 为 0（尚未持有 fd）时才真正 `open`；否则复用已有 fd。
  （`0x7d94` 的 `property_set` 值 "OFFLINE"@0x9a08 / "ONLINE"@0x9b06 与字符串 `vendor.peripheral.`+`.state` 对应。）
- 其它字符串/branch 佐证：`"%s state: %s, add client %s"`、`"%s new state: %s"`、`"%s removing vote for %s"`、
  `"QMI service peripheral restart request from %s"` ⇒ 这就是一个「按票持有内核引用」的 peripheral manager。
- **实测旁证**：7.260783 的 `Changing subsys fw_name to spss` + 7.301 的 `Failed to locate spss.mdt` ——
  pm-service 的表里就有 spss，说明这条 open 路径在本机 boot 早期确实被执行过（至于 spss 是谁的票，见 §2.9）。

### 2.5 `pm-proxy`（per_proxy）的关键代码（反汇编）

- 动态符号：`get_system_info`（libmdmdetect）、`pm_client_connect`/`pm_client_register`/`pm_client_event_acknowledge`（libperipheral_client）；**无 open/close/ioctl import**（它自己打不开设备）。
- 字符串：`"Starting pm-proxy service"`、`"Failed to get device configuration"`、**`"Found internal modem"`**、`"PM-PROXY-THREAD"`、**`"pm-proxy-thread Voting for internal modem"`**、`"pm-proxy-thead vote fail"`。
- init：`init.target.rc:173 service per_mgr /vendor/bin/pm-service`；`:179 service per_proxy /vendor/bin/pm-proxy`（`disabled`）；
  `:185 on property:init.svc.per_mgr=running → start per_proxy`。
- ⇒ 流程：per_proxy 启动 → `get_system_info()`（识别 internal modem）→ 通过 binder 向 pm-service 注册客户端 → 发「vote for modem」。

### 2.6 判定（top-2 候选 + 证据）

**候选 1（采用）：pm-service 在 pm-proxy 首个 vote 时 `open("/dev/subsys_modem")` 并持有 fd。**
证据：
1. 日志格式判据证明触发者是 `subsys_device_open`（§1.3）；
2. 全系统只有 libmdmdetect 构造 `/dev/subsys_%s`，其消费者 pm-service 的 vote 处理恰好有 `open(...,O_RDONLY)` 且把 fd 存为引用（§2.3/2.4）；
3. 时间线：per_mgr 7.1056 起；per_proxy 7.6993 起；**54ms 后**（7.753574）modem 上电——正好是「proxy 初始化 + binder 注册 + 首票 + pm-service 处理」的合理耗时；
4. pm-service 同一 open 路径在 7.2608 已对 **spss** 用过一次（§2.1），机制 live；
5. 其它 3 个 libmdmdetect 消费者：ssr_setup 能力排除（§2.2-4）；ss_ramdump 7.7859 才起（晚了 32ms）；pm-proxy 无 open import。
6. 与公开 msm8998 机型 logcat 的 `PerMgrSrv: …add client PM-PROXY-THREAD` / `PM-PROXY-THREAD voting for modem` / `modem new state: going on-line` 一致（R6 已收录）。

**候选 2（保留）：pm-service 启动阶段自行 open 过的某个 peripheral（已被日志证实为 spss，7.2608）后再对 modem 做「状态轮询式 open」。**
证据：同候选 1；差别只在「是首票触发」还是「pm-service 内部状态机在某个时刻补 open」。两者对 recovery 的结论完全相同（都是 open `/dev/subsys_modem`）。
🟡 未能从 pstore 直接看到「哪个 pid open」——console 日志不记录 open 者；故保留此二选一表述。

### 2.7 排除清单（❌ 证伪/排除）

| 假设 | 反证 |
|---|---|
| ipc_router SMD probe 在 boot 拉起 modem（R6 旧假设） | probe 走 `subsystem_get(name)` fw=NULL → **不会**打 7.753 那条日志；且 pstore 3.71s 已注册，系统直到 7.75 前无 modem PIL 动作 |
| glink_xprt_ch_open / smd_tty_port_activate / ipa3_write / pil_vote_load_worker | 同上，全部 fw=NULL 静默；IPA 只是在 7.757 收到 BEFORE_POWERUP 通知（观察者） |
| WLAN 栈（icnss/QMI WLFW）拉起 modem（R6 旧假设） | `qca_cld3_wlan.ko`（7.682 insmod）strings 中 `subsystem_get*` **0 命中**；pstore 中 icnss QMI 连接在 **10.247**，是 modem 上电的**结果**不是原因 |
| ssr_setup | 只 import `get_soc_name`；只读写 `/sys/bus/msm_subsys/devices/*/{name,restart_level}`；不会 open `/dev/subsys_*` |
| `cat <busdev>/state` 触发 | sysfs 属性读取不经过 `subsys_device_open`；v6 实测读 `subsys6/state` 前后均 OFFLINING ✅ |
| bootloader/XBL 拉 modem | pstore：PIL 驱动 2.15s 就位但**不加载**，固件 7.773s 才请求 |

### 2.8 lead 真机采集佐证（2026-12-12 23:25，Android 运行态，只读）

- `/dev/subsys_{ipa_fws,venus,spss,a540_zap,adsp,slpi,modem}` = `crw-r----- system system`，**243,0 … 243,6**（modem=243,6）。
- `/sys/class/subsys/` 下同名 7 项（含 `dev`、`power`）。
- `/sys/bus/msm_subsys/devices/subsys0..6` 的 `name`：1=venus 2=spss 3=a540_zap 4=adsp 5=slpi **6=modem**（0 读被 SELinux 挡，推断 ipa_fws）。
- `/sys/devices/soc/4080000.qcom,mss/subsys/subsys_modem` 存在 ⇒ 与反汇编里 `device_create(parent=desc->[0x110])` 吻合。
- 进程：`pm-service(system 760)`、`pm-proxy(system 900)`、`rmt_storage(nobody 757)` 在跑。
⇒ 节点名、class 名、major/minor、parent、进程集合全部与静态分析一致 ✅。

### 2.9 未证实项（§5 汇总）

1. pstore 不记录 open 者 pid，「首票触发」vs「pm-service 内部轮询」二选一未定 📌（不影响 recovery 方案）。
2. 7.2608 的 spss open 究竟是 pm-service 自己还是某客户端票 → 未定（不影响结论）。
3. `desc->[0x108]`（restart-group 领袖名）在 modem 上是否为 NULL 未实测；若非 NULL，`get` 会先对领袖做一次 `subsystem_get`（静默）。
4. ueventd 在 recovery 冷启动时是否一定建出 `/dev/subsys_modem`（未实测，故方案 B 自带 mknod 兜底；方案 A 不依赖它）。

### 2.10 v7 recovery 真机验证结果（2026-12-12 23:27，`artifacts/v7_forensics.txt`）

**触发成功（✅与预测逐字一致）**：
```
[Tue Oct 10 02:48:19] 1) modem state (subsys6//state) = OFFLINING        ← 触发前
[Sat Dec 12 15:27:26] 3b) 已打开 /dev/subsys_modem (fd 9)，等待 modem 上电（fd 保持不关）
[Sat Dec 12 15:27:26] 3b) modem state after open: ONLINE (MODEM_ONLINE=1)
[   16.901101] subsys-restart: __subsystem_get(): Changing subsys fw_name to modem   ★
[   16.902947] pil-q6v5-mss 4080000.qcom,mss: modem: loading from 0x000000008d000000 to 0x0000000094000000
[   16.906122] ueventd: firmware: loading 'msadp' … could not find firmware for msadp
[   16.906413] pil-q6v5-mss 4080000.qcom,mss: Debug policy not present - msadp. Continue.
[   16.906463] pil-q6v5-mss 4080000.qcom,mss: Loading MBA and DP (if present) from 0x94500000 to 0x94600000 size 100000
[   16.976938] pil-q6v5-mss 4080000.qcom,mss: MBA boot done
[   17.927920] pil-q6v5-mss 4080000.qcom,mss: modem: Brought out of reset
[   18.059326] … Subsystem error monitoring/handling services are up
[   18.059364] … modem: Power/Clock ready interrupt received
[   18.162207] rmt_storage…Open Request for /boot/modem_fs1!  → sysmon SSCTL modem 连接成功
[   18.337281] Sending QMI_IPA_INIT_MODEM_DRIVER_REQ_V01 → 18.425751 response received
===DEVS===  /dev/subsys_* 7 个节点（243,0..6）由 recovery ueventd 自动创建 ✅（mknod 兜底未用上）
===MIN===   243:6
===PMFD===  15 -> /dev/subsys_modem   （脚本常驻，fd 未关闭 ✅）
===DBG===   1                        （debugfs 的 refcount=1，与预期一致）
===PROPS=== [vendor.peripheral.modem.state]: [ONLINE]
            [vendor.peripheral.shutdown_critical_list]: [modem ]
            [vendor.peripheral.slpi.state]: [OFFLINE]
            [vendor.peripheral.spss.state]: [OFFLINE]
```
- 最后这组 `vendor.peripheral.*` 属性来自 Android 运行态采集，**直接证实 §2.4/§2.6 的 pm-service 模型**：
  pm-service 的 peripheral 表就是 **{modem, slpi, spss}**（与 .data 表逐项一致）；modem 因有 vote/被 open
  而 `state=ONLINE`，slpi/spss 从未被 vote ⇒ `OFFLINE`；`shutdown_critical_list=modem` 与字符串
  `vendor.peripheral.shutdown_critical_list` 对应。
- 耗时：触发→Brought out of reset = **1.02s**（Android 为 1.58s，recovery 无并发负载更快）。

**⚠️ 新卡点：modem 上电成功但 WLAN 仍不起（wlan0 未出现）**
```
[18.725144] wlan: Loading driver v5.1.1.28U … driver loaded
[21.038630] R0: wlan: [580:E :QDF] cds_get_context: Module ID 5 context is Null
[41.051404] R0: wlan: [580:F :HDD] wlan_hdd_state_ctrl_param_write: 11104: Timed-out waiting in wlan_hdd_state_ctrl_param_write
（kickstart 写 fwpath=/vendor/firmware → 25s 无 wlan0；重试 /firmware/image、/vendor/firmware 均失败）
```
对照 Android 同一时刻的**真正 WLAN 上电链**（pstore）：
```
[10.244086] service-notifier: root_service_service_ind_cb: indication received from msm/modem/wlan_pd, state: 0x1ffffff…
[10.247391] icnss: QMI Server Connected: state: 0x981        ← icnss 连上 modem 侧的 wlan_pd 服务
[12.676964] ueventd: firmware: loading 'wlan/qca_cld/WCNSS_qcom_cfg.ini' for '…/18800000.qcom,icnss/firmware/…'
[12.827663] ueventd: firmware: loading 'wlan/qca_cld/wlan_mac.bin' …
```
⇒ Android 的顺序是 **modem 起来 → modem advertise `msm/modem/wlan_pd` → icnss QMI WLFW 连上 → 下载
WCNSS_qcom_cfg.ini/wlan_mac.bin → wlan0**。v7 里 `wlan_pd` 从未出现（无 service-notifier/icnss 连接日志），
所以 wlan 驱动在 `wlan_hdd_state_ctrl_param_write` 上空等 40s。**这与 modem 触发无关，是下一跳问题**（R11 方向）：
- 最可能：modem 启动时需要通过 **TFTP 从 tftp_server 取 `/readonly/firmware/image/wlanmdsp.mbn`** 才能把
  WLAN DSP（`wlan_pd`）拉起来；recovery 里 `tftp_server` 的 path-prefix 映射（`/readonly` → `/firmware`）
  或 QMI 注册时序不对（v7 audit 显示 tftp_server 直到 18.418 才做 socket connect，即 modem 起来后才注册）。
- 建议下一轮实验：① `netrec_tftp` 改为前台/带日志启动，看是否收到 RRQ；② 按 stock 结构建
  `/vendor/rfs/msm/mpss/readonly/firmware -> /firmware`（v6 已报过该目录缺失 WARN）；
  ③ 触发 modem 前就把 tftp 的 QMI 注册打通（servreg/pd-mapper 就绪）再 open；
  ④ 对照检查 `/sys/kernel/debug/icnss/*`、`cnss-daemon` 的 wlfw_cal 缓存（`/data/misc/wifi`）。

---

## 3. recovery 最小触发方案

**通用前置（三种方案都要）**：
1. modem 分区挂到 `/firmware`，**且**挂到 `/vendor/firmware_mnt`（kernel cmdline `firmware_class.path=/vendor/firmware_mnt/image`）；
   或用 `echo -n /firmware/image > /sys/module/firmware_class/parameters/path` 改路径。
   现 payload `wifi-load-recovery.sh` §2 已同时挂两处（v6 实测 `ipa_fws.mdt` 成功加载，说明 ueventd 取固件链路是通的 ✅）。
2. `/system` 已挂（rmt_storage/tftp_server 需要）、`rmt_storage` 在跑（modem 起来后 9.58s 会请求 `/boot/modem_fs1/fs2`）。
3. 触发**必须**在固件就绪之后；失败一次后子系统状态机可能停在 OFFLINING/CRASHED，重试前最好重启 recovery。

### 方案 A（首选，最简、无 fd 生命周期问题）：debugfs `get`

```sh
mkdir -p /sys/kernel/debug
grep -q ' /sys/kernel/debug ' /proc/mounts || mount -t debugfs debugfs /sys/kernel/debug
cat /sys/kernel/debug/msm_subsys/modem          # 期望 "0"（当前引用计数）
echo get > /sys/kernel/debug/msm_subsys/modem   # ★ 触发：subsystem_get("modem")
cat /sys/kernel/debug/msm_subsys/modem          # 期望 "1"
```
- 原理：`subsys_debugfs_write` 比较 `restart`/`get`/`put`；`get` → `subsystem_get(desc->name)` → `__subsystem_get(name, NULL)`；
  count 0→1 触发 powerup。**无需 fd 保持**，也不会像 close 那样 shutdown（引用永远留在 1）。
- 若 debugfs 未挂/挂不上：`mount -t debugfs none /sys/kernel/debug`（toybox mount 支持）。
- 预期 dmesg（**注意：因为 fw_name=NULL，不会出现 "Changing subsys fw_name to modem" 这一行**）：
  ```
  ueventd: firmware: loading 'modem.mdt' for '/devices/soc/4080000.qcom,mss/firmware/modem.mdt'
  ueventd: loading /devices/soc/4080000.qcom,mss/firmware/modem.mdt took ...
  pil-q6v5-mss 4080000.qcom,mss: modem: loading from 0x000000008d000000 to 0x0000000094000000
  ueventd: firmware: loading 'mba.mbn' for '/devices/soc/480000.qcom,mss/firmware/mba.mbn'
  pil-q6v5-mss 4080000.qcom,mss: Debug policy not present - msadp. Continue.
  pil-q6v5-mss 4080000.qcom,mss: Loading MBA
  pil-q6v5-mss 4080000.qcom,mss: MBA boot done
  ... modem.b03..b28 加载 ...
  pil-q6v5-mss 4080000.qcom,mss: modem: Brought out of reset
  pil-q6v5-mss 4080000.qcom,mss: Subsystem error monitoring/handling services are up
  pil-q6v5-mss 4080000.qcom,mss: modem: Power/Clock ready interrupt received
  apr_tal_link_state_cb: edge[mpss] link state[0]
  ```
- 验证状态：`for d in /sys/bus/msm_subsys/devices/*/; do [ "$(cat $d/name)" = modem ] && cat $d/state; done` → `ONLINE`
- 判读：见 §3.6。

### 方案 B（v7 已采用；与 Android 完全等价的路径）：open `/dev/subsys_modem` 并**长期持有 fd**

```sh
DEV=/dev/subsys_modem
[ -c "$DEV" ] || {   # ueventd 没建出来就自己建
    SPEC=$(cat /sys/class/subsys/subsys_modem/dev 2>/dev/null)   # 例如 "243:6"
    [ -n "$SPEC" ] && mknod "$DEV" c "${SPEC%%:*}" "${SPEC##*:}" && chmod 660 "$DEV"
}
exec 9<"$DEV"        # ★ open() = subsystem_get + powerup；fd 9 永不关闭
# 脚本/守护进程必须常驻（一旦退出 → close → subsystem_put → count 0 → desc->shutdown → modem 掉电）
while :; do sleep 3600; done
```
- 本机实测：节点 `243:6`、`crw-r----- system system`（Android 侧；recovery 里 ueventd 无 vendor 规则 → 默认 0600 root，root 可开）。
- 预期 dmesg：**第一行就是** `subsys-restart: __subsystem_get(): Changing subsys fw_name to modem`，随后同方案 A 的 PIL 序列。
- 注意：
  1. 必须保持 fd；用 `exec 9<` 让 shell 常驻（init `oneshot` 脚本退出会连带关闭 fd）。
  2. 不要重复 open/close 玩（第二次 put 到 0 会 shutdown；count 已 0 时 put 会触发 `brk` 警告）。
  3. 若 open 返回 `ENODEV`：major/minor 不对（用 class 的 `dev` 文件重建）；若 `open` 成功但无 PIL 动作：看 §3.6 判读。

### 方案 C（仅讨论，不推荐）：起 stock 服务/二进制

- `pm-service`：需要 `libbinder`+servicemanager（`/dev/binder` / `vndbinder`）、`/vendor/lib64` 全部依赖（libqmi_cci/libqmi_csi/libperipheral_client/libmdmdetect）、property 服务、QMI CSI socket/服务名注册，还要 QMI 客户端来投票 ⇒ recovery 里搭全套不现实。
- `pm-proxy`：依赖 binder + pm-service，自己打不开设备（无 open import）。
- `subsystem_ramdump 2`（`ss_ramdump`，7.7859 启动）：它用 `libmdmdetect` 枚举并打开**所有** `/dev/subsys_*`（顺带把 modem 拉起来），但：①要 `/system`+全部依赖库；②会占用 ramdump 流程；③时机上比 Android 的首票还晚。**不推荐作为最小触发**，但可当「顺便验证 open 路径」的参照。
- `ssr_setup`：不碰字符设备，纯 sysfs 写 `restart_level`，**不可能**触发 powerup。

### 方案 D（仅讨论）：QMI/ipc_router 客户端

- 原理：ipc_router 的 `pil_vote_load_worker`（`0x8ea7470`）在本地 QMI 客户端访问远端处理器服务时可 `subsystem_get(name)`；GLINK 通道 open 同理。
- 不可行的原因：①需要 ipc_router 客户端与远端服务名（QMI 服务表要由 modem 侧 advertise，鸡生蛋问题）；②这些路径 fw_name=NULL，即使触发也**不会**出现 7.753 那条日志（无法与实测对齐）；③recovery 里没有 QMI 库/服务框架。⇒ 仅作为「其他机型/其他路径」记录。

### 方案 E（仅讨论，不实现）：内核态函数指针劫持

- 前提：本机 KASLR 关闭、kallsyms 精确（`0xffffff8008080000` 基址已知），CVE-2019-2215 任意写已在 Android 侧打通（`cve20192215/`，5/5 成功）。
- 可行点（讨论）：
  1. **改写 `subsys_device_fops`**（`0xffffff80090a6788`）的 `.open` 指针为 `__subsystem_get` 之类的 gadget —— 需要伪造参数，不实用；
  2. **直接改 modem `subsys_device` 的 `count`**（`dev+0x498`）：把 0 改成 1 只会「假装已上电」，不会真 powerup；
  3. **更实用的是改 `desc->powerup`**（modem desc 在 `pil-q6v5-mss` 的 `subsys_register` 参数里，desc 地址可由 `find_subsys` 静态定位）指向一个「会调用 pil_boot 的包装」——但 recovery 里没有可注入的代码页，故不可行；
  4. 也可以用它把 `/dev/subsys_modem` 节点的 major/minor 或 SELinux 状态改掉——没必要（现在 root + permissive 已可 open）。
- 结论：**没有必要**；方案 A/B 已是内核提供的正规入口。仅当 recovery 内核把 debugfs 关了 + ueventd/mknod 都不可用时才考虑。

### 3.6 失败判读表（v7 实测正好可用）

| 观察 | 含义 | 处理 |
|---|---|---|
| dmesg 无任何 `Changing subsys fw_name to modem` / 无 `modem: loading` | open 没走到内核（节点错 major/minor、或没打开成功） | `ls -l /dev/subsys_modem`；`cat /sys/class/subsys/subsys_modem/dev` 重建；改用方案 A |
| 有 `Changing subsys fw_name to modem`，随后 `request_firmware` 失败/60s 超时 | 固件路径不对（ueventd 找不到 modem.mdt） | 确认 `/vendor/firmware_mnt/image/modem.mdt` 可读；写 `firmware_class.path`；再重启 recovery 重试 |
| `modem.mdt` 加载了，但卡在 `Loading MBA` / MBA 超时 | `mba.mbn` 缺失/认证失败/超时参数 | 检查 mba.mbn；`/sys/module/pil_msa/parameters/pbl_mba_boot_timeout_ms` |
| 到 `Brought out of reset` 但无 QMI/`icnss QMI Server Connected` | rmt_storage/tftp/cnss-daemon 没跑或 ipc_router 未就绪 | 起 rmt_storage（`/system/vendor/bin/rmt_storage`，需 `/system`+libs），看 `sysmon-qmi … modem's SSCTL service` |
| open 后立刻 `modem: OFFLINING`/报 shutdown | 打开了又关闭（fd 没保住，或脚本退出） | 保证 fd 常驻（方案 B 用 `while :; do sleep`；方案 A 无此问题） |

### 3.7 预期完整序列（Android 实测，供 recovery 对照）

`Changing subsys fw_name to modem` → `ueventd: loading 'modem.mdt'` → `pil-q6v5-mss … modem: loading from 0x8d000000 to 0x94000000` →
`mba.mbn` → `Debug policy not present - msadp. Continue.` → `Loading MBA` → `MBA boot done` → `modem.b03…b28` →
`Brought out of reset` → `Subsystem error monitoring/handling services are up` → `Power/Clock ready interrupt received` →
`apr_tal_link_state_cb: edge[mpss] link state[0]` → `rmt_storage…Open Request for /boot/modem_fs1` → `sysmon-qmi … modem's SSCTL service` →
（WLAN 侧）`icnss: QMI Server Connected: state: 0x981`。

---

## 4. 验证命令清单（recovery 内直接 copy-paste）

```sh
# 0) 前置
grep -E ' /(firmware|vendor/firmware_mnt|system) ' /proc/mounts
ls -l /firmware/image/modem.mdt /firmware/image/mba.mbn /vendor/firmware_mnt/image/modem.mdt
cat /sys/module/firmware_class/parameters/path
ps | grep -E 'rmt_storage|tftp_server|cnss'
dmesg | grep -iE 'Subsystem error monitoring|pil|subsys' | tail -20

# 1) 触发前状态（只读，安全）
cat /sys/kernel/debug/msm_subsys/modem 2>/dev/null            # 需先 mount debugfs；=refcount
for d in /sys/bus/msm_subsys/devices/*/; do
  printf '%s name=%s state=%s restart_level=%s\n' "$d" \
     "$(cat $d/name 2>/dev/null)" "$(cat $d/state 2>/dev/null)" "$(cat $d/restart_level 2>/dev/null)"
done

# 2A) 方案 A 触发（推荐）
mkdir -p /sys/kernel/debug
grep -q ' /sys/kernel/debug ' /proc/mounts || mount -t debugfs debugfs /sys/kernel/debug
cat   /sys/kernel/debug/msm_subsys/modem          # 期望 0
echo get > /sys/kernel/debug/msm_subsys/modem    # 触发
cat   /sys/kernel/debug/msm_subsys/modem          # 期望 1

# 2B) 方案 B 触发（v7 路径）
ls -l /dev/subsys_modem
cat /sys/class/subsys/subsys_modem/dev            # 期望 243:6
exec 9</dev/subsys_modem                          # 触发；保持 fd

# 3) 判读
dmesg | grep -iE 'Changing subsys fw_name to modem|modem: loading|mba|MBA|Brought out of reset|Power/Clock' | tail -20
for d in /sys/bus/msm_subsys/devices/*/; do [ "$(cat $d/name)" = modem ] && cat $d/state; done   # 期望 ONLINE
```

---

## 5. 未证实 / 风险 / 后续

**未证实**
1. Android 侧「首票触发 vs pm-service 内部轮询」二选一（pstore 无 pid 记录）；对 recovery 无影响。
2. 7.2608 spss 的 open 归因（pm-service 自身 or 客户端票）。
3. modem desc 的 restart-group 领袖（`desc+0x108`）是否为 NULL。
4. recovery 的 ueventd 是否自动建 `/dev/subsys_modem`（方案 A 不依赖；方案 B 已带 mknod 兜底）。
5. 方案 A 的 `get` 路径未在真机 recovery 上实测（本次任务不允许操作手机）——但代码路径与方案 B 的 powerup 完全相同，仅 refcount 语义更省心。

**风险**
- 关 fd → modem 掉电（方案 B 必须常驻）。
- 触发时固件未就绪 → PIL 失败，子系统状态可能变脏；建议「先挂载 → 再触发」，失败就重启 recovery 再来。
- `echo restart` 会走先 shutdown 的 SSR 路径，**不要**用来上电。

**后续建议（给 lead / 下一轮）**
1. v7（方案 B）若 open 成功但未见 `modem: loading`：立刻切方案 A（debugfs `get`），两者能快速区分「节点/open 问题」与「PIL 固件问题」。
2. modem ONLINE 后再看 `icnss: QMI Server Connected`、`wlan0` 出现、`kickstart`（fwpath）——WLAN 侧剩余链路。
3. 若需要复现 Android 的 vote 语义（modem 常开）：保持 fd + 不再 put；方案 A 天然满足。

---

## 附录 A：关键常量/地址速查

| 项 | 值 |
|---|---|
| Image md5 / 链接基址 | `b2d1ead663095ac33e9660cc6feb63cb` / `0xffffff8008080000`（= file offset 0） |
| `/dev/subsys_modem` | char **243:6**，class `subsys`，parent `/sys/devices/soc/4080000.qcom,mss`，cdev fops = `subsys_device_fops` |
| debugfs | `/sys/kernel/debug/msm_subsys/<name>`，mode 0644；读=`refcount %d`；写 `get`/`put`/`restart` |
| bus 属性 | `/sys/bus/msm_subsys/devices/subsysN/{name,state,restart_level,crash_count,firmware_name,system_debug}` |
| 消息格式 | `subsys-restart: %s(): Changing subsys fw_name to %s`（fmt `0x969214d`，fw_name 非 NULL 才打） |
| modem desc 关键偏移 | `desc+0x000` name、`+0x008` fw_name[256]、`+0x108` group 名、`+0x120` shutdown、`+0x128` powerup |
| 触发内核串 | `subsys-restart: __subsystem_get(): Changing subsys fw_name to modem` |

## 附录 B：方法（可复现）

1. `file Image` → raw arm64 Image；`Image.kallsyms` 15.7 万符号，`_head=0xffffff8008080000`，已实测 KASLR off。
2. 无 aarch64 objdump/capstone 也可：
   - `tools/kdis.py wrap /tmp/kimg.elf` —— 把 raw Image 包装成最小 ELF64（`.text` sh_addr=BASE，PT_LOAD），然后
     `llvm-objdump -d --triple=aarch64 --start-address=0x… --stop-address=0x… /tmp/kimg.elf`；
   - `tools/kdis.py xref <sym>` —— 全镜像扫 BL(0x94000000 模板) 的 imm26，算目标地址，命中后映射回 kallsyms 符号（§1.2 的表就是这样得到的，**直接调用无遗漏**）；
   - `tools/refs3.py 0xffffff80096924e4=…` —— 扫 adrp+add 序列定位「字符串/rodata 的代码引用」（用于找 class/bus/debugfs 创建点与命令字符串）。
   - `tools/kdis.py str <vaddr>`、`near <vaddr>`、`calls <sym>` 辅助读 rodata 字符串与符号归属。
3. 用户态：`debugfs -R "dump /vendor/bin/xxx ./xxx" system.img` 取证二进制/rc；`grep -aob "/dev/subsys" system.img` + `debugfs icheck/ncheck` 做「字符串 → inode → 路径」映射（5.3GB 扫 ~70s）；`readelf -d/-Ws` 看依赖/导入符号；`llvm-objdump -d --triple=aarch64 <ELF>` 直接反汇编 stock 的 aarch64 用户态 ELF。

## 附录 C：证据文件

- `artifacts/pstore-console.txt`（Android 早期 dmesg，行号见 §2.1）
- `artifacts/logdump_v6/logdump/netrec.log`（v6 失败现场：insmod OK、`subsys6/state=OFFLINING`、无 PIL）
- `recon/r10-extract/`（本次从 system.img 抽出的：`ssr_setup`、`subsystem_ramdump`、`pm-service`、`pm-proxy`、`ssr_diag`、`libmdmdetect.so`、`libperipheral_client.so`、`libsubsystem_control.so`、`ueventd.rc`、`qca_cld3_wlan.ko`、反汇编 `.asm`）
- `artifacts/v7_forensics.txt`（**v7 真机验证**：触发成功 dmesg、fd/节点/属性、WLAN 卡点现场）
- `recon/r10-notes.md`（过程笔记、反汇编原文摘录、地址推导、v7 复核）
