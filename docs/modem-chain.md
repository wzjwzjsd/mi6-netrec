# recovery 内 modem/PIL 启动与 WLAN 固件供给链（msm8998 / sagit / WCN3990）

> R6 调研产出。目标：为「stock 内核 + TWRP 3.7.0 ramdisk」拼装的 **netrec.img** 解决 WLAN 的底层前提——
> **让 modem（MSS）在 recovery 里跑起来，并让 AP 侧能把 `wlanmdsp.mbn` 喂给 modem**。
> 配套：`tools/modem-up.sh`（recovery 内执行脚本）、`recon/r6-notes.md`（原始证据簿）。
> 方法：本机静态取证（stock 内核 `Image` 反汇编 + `system.img`/`persist.img`/`modem.img` 备份 + TWRP ramdisk 解包），
> **未操作手机**。凡未闭环的点标 🟡，确定证实的标 ✅，证伪的标 ❌。

---

## 0. 结论速览

| 问题 | 结论 | 证据强度 |
|---|---|---|
| modem 固件由谁加载？bootloader 还是 Linux？ | **Linux 内核 PIL**（bootloader 只做安全启动认证；`mba.mbn`/`modem.mdt`/`modem.bXX` 由内核 `pil_boot` 读文件后写入 DDR 并启动 Q6）。 | ✅ 本机 Image 反汇编 + 公开源码 |
| 何时触发？ | **按需（on-demand）触发，不在 kernel boot**：本机 pstore 实测首次 `subsystem_get("modem")` 在 **7.753s**（`rmt_storage` 7.10s、`wlan.ko` insmod 7.68s、`wificond` 7.752s 之后），由 **WLAN/QMI 栈拉起**（icnss QMI WLFW 初始化 → IPC Router/GLINK 通道打开 → 内核 `subsystem_get_with_fwname("modem")` → `modem_powerup()` → `pil_boot()` → `request_firmware()`）。kernel 里 `ipc_router_smd_xprt`/`glink_xprt_ch_open` 的 `subsystem_get` 调用路径确实存在（反汇编证实），但本机 boot 时并未在 init 前自动调它。 | ✅ **pstore 实证** + 本机 Image 反汇编 |
| recovery 里 modem 会自己起来吗？ | **不会自动起**。recovery 里没有 WLAN HAL/wificond 去触发 QMI 通道，必须**显式触发**：`cat /sys/bus/msm_subsys/devices/modem/state`（open → `__subsystem_get` → 间接调用 `desc->powerup` → `pil_boot`，反汇编证实）或 insmod wlan.ko 让 icnss 去触发。触发前 `/firmware` 必须已挂好。 | ✅ 机制+反汇编；🟡 netrec 实测待做 |
| 只靠开机后跑脚本能救吗？ | **能触发，但“挂载”必须早于触发**。因为触发是按需的，脚本完全可以“先挂 /firmware 再 cat state 触发”；⚠️ 但若 recovery 里别的服务（如 R3 的 insmod）先触发了 PIL 而 /firmware 还没挂，就会失败。**结论：init 阶段挂 /firmware 是必须的（不能只靠脚本）**，脚本负责“触发 + 起服务 + 等待 + 诊断”。 | ✅ 实证推论（见 §2.5、§9 R1） |
| `tftp_server` 怎么用？端口 69？ | **不是 UDP TFTP、没有端口 69、没有命令行参数**。它是 **QMI-CSI 服务端**（RFS/TFTP over IPC Router），服务名由 `/persist/rfs/shared/server_info.txt` 决定（本机 = `TFTP_SERVER.1.0`），把 modem 的 `/readonly/...` 请求映射到 `/firmware/...`。 | ✅ 二进制/配置/symlink 全链取证 |
| modem 的 `/readonly/firmware/image/wlanmdsp.mbn` 落到哪？ | `/vendor/rfs/msm/mpss/readonly/firmware`（stock system 里的 symlink `-> /firmware`）+ `/image/wlanmdsp.mbn` ⇒ `/firmware/image/wlanmdsp.mbn`。 | ✅ |
| BDF 谁下发？ | `cnss-daemon` 经 QMI WLFW（`wlfw_send_bdf_download_req`），BDF 文件在 `/firmware/image/`（`bdwlan.bin`、`bdf_c2/d5/d5s.bin` 等）。 | ✅（R1 已闭环，本轮补依赖） |
| 最小必需服务集 | **`rmt_storage`（modem 出 reset 后 0.23s 就来读 EFS，pstore 实证）+ `tftp_server`（wlanmdsp 供给）+ `cnss-daemon -n -l`（BDF/WLFW）**。`pd-mapper`、`pm-service/pm-proxy` 本机**非必需**（🟡 无因果证据；stock 里 per_proxy 在 modem 触发前 54ms 起来，但触发更可能来自 icnss/QMI 按需路径），best-effort 可选。 | ✅ rmt/tftp/cnss 必需；🟡 pd-mapper/pm-service 为非必需 |

---

## 1. 平台与链路总览

```
                 ┌─────────────────── kernel (stock 4.4.78, recovery 与 Android 同一个 Image) ───────────────────┐
 bootloader      │                                                                                              │
 (XBL/ABL)       │  ipc_router_smd_xprt probe ──► smd_edge_to_pil_str(edge) ──► subsystem_get("modem")            │
 只做认证/启动   │                                     │                                                        │
 ──────────────► │                                     ▼                                                        │
                 │        modem_powerup() ──► pil_boot() ──► request_firmware("mba.mbn") / ("msadp")            │
                 │                                     │        └─► request_firmware("modem.mdt") + modem.bXX     │
                 │                                     │                    │                                    │
                 │                     (固件来自 userspace: /firmware/image) ◄── ueventd firmware_handler        │
                 │                                     ▼                                                        │
                 │                          MSS(Q6) 运行 → /sys/bus/msm_subsys/devices/modem/state = ONLINE         │
                 └─────────────────────────────────────┬────────────────────────────────────────────────────────┘
                                                       │ QMI over IPC Router (SMD)
        ┌──────────────────────────────────────────────┼──────────────────────────────────────────────┐
        │ AP userspace                                 │                                              │
        │  rmt_storage (QMI-CSI 服务端) ◄──────────────┤ modem 取 EFS(modemst1/2, fsc, fsg)            │
        │  tftp_server (QMI-CSI 服务端) ◄──────────────┤ modem 取 /readonly/firmware/image/wlanmdsp.mbn │
        │      └─ /vendor/rfs/msm/mpss/readonly/firmware -> /firmware                                  │
        │  cnss-daemon -n -l (QMI WLFW 客户端) ───────►┤ 下发 BDF、收 cal、驱动 /dev/wlan 的 FW_READY    │
        │  wlan.ko (R3) ──► /dev/wlan ────────────────►│ WLAN 子系统随 modem 启动                       │
        └─────────────────────────────────────────────────────────────────────────────────────────────┘
```

**关键认知**：WCN3990 的 WLAN 是「**modem 里的 WLAN 子系统**」（`ro.wlan.chip=39xx`），WLAN 固件 `wlanmdsp.mbn` 由 modem 自己经 RFS/TFTP 向 AP 取；AP 内核的 `icnss` 只做 QMI 客户端（WLFW），**不读任何 wlan 固件文件**（R1 已证）。所以 **modem 不起来 = WLAN 一定起不来**，modem 链是 netrec 的一级前置。

---

## 2. modem 由谁、在何时拉起（本机取证）

### 2.1 触发者：内核 IPC Router 的 SMD 传输 probe

对 stock 内核 `Image`（31600432 B，与备份 `recovery.img` 内核 md5 `d9643201651166361e8b4acb8d82c9cf` 同源）做 aarch64 `bl` 调用图扫描，并在 `mi6/Image.kallsyms`（基址 `0xffffff8008080000`）上归属符号，得到：

```
0xffffff80084f7590  msm_ipc_router_smd_remote_probe  ->  subsystem_get
0xffffff80084f75d8  msm_ipc_router_smd_remote_probe  ->  smd_named_open_on_edge
0xffffff800850c464  modem_powerup                     ->  pil_boot
0xffffff8008507da4  subsys_powerup                    ->  pil_boot
0xffffff800850de74  pil_boot                          ->  request_firmware
0xffffff800850b7f8  pil_mss_reset_load_mba           ->  request_firmware   # mba.mbn
0xffffff800850b894  pil_mss_reset_load_mba           ->  request_firmware   # msadp
0xffffff8008515b00  subsys_device_open                ->  __subsystem_get    # open sysfs 也会触发
0xffffff8008ea7470  pil_vote_load_worker              ->  subsystem_get      # ipc_router 内 PIL vote
```

`msm_ipc_router_smd_remote_probe()` 关键指令（文件偏移 0x4773cc 起）：

```
0x477564  mov  w0, w25          ; w25 = edge id
0x477568  bl   smd_edge_to_pil_str    ; edge id -> PIL 名（modem edge 即 "modem"）
0x477588  mov  x0, x2
0x477590  bl   subsystem_get          ; ★ 在 driver probe 时就请求拉起远端子系统
0x4775cc  ...
0x4775d8  bl   smd_named_open_on_edge
```

同一个 probe 在公开内核源码里也有同样结构（CAF `ipc_router_smd_xprt.c` 的 `msm_ipc_router_smd_remote_probe`，[源码](https://android.git.googlesource.com/kernel/msm/+/bd91122223fd4cf1f5bbda7d03b488f4292c38a3/drivers/soc/qcom/ipc_router_smd_xprt.c)）。
DT 里本机 `qcom,ipc_router_smd_xprt` 节点存在（Image 内 DTB 字符串已证），驱动在 boot 时 probe（pstore：3.71s `msm_ipc_router_smd_driver_register`）。但 **probe 不等于已经拉起 modem**：pstore 实测 modem 的 PIL 是 **7.753s** 才被触发的（见 §2.5），且触发时 `/firmware` 已挂好。所以正确模型是：

- **代码上**：`ipc_router_smd_xprt` / `glink_xprt_ch_open` / `smd_tty_port_activate` / `pil_vote_load_worker` 都在“需要某个远端处理器时”调 `subsystem_get`（反汇编证据见上表）——即 **按需拉起**。
- **本机实际**：这台机器上真正第一个 `subsystem_get("modem")` 来自 **WLAN/QMI 栈初始化**（icnss → QMI WLFW 客户端 → IPC Router/GLINK 通道打开），发生在 userspace 起来之后（pstore 7.753s），不是 kernel boot。

> 结论：**不是 bootloader 预加载 modem**。公开资料同样描述「PIL 在 Linux 内核里 load MBA + modem images、再 reset/启动 Q6，内核可随时重启 modem（每次 restart 都走 pil_boot）」（DEF CON 27 议题 *Exploiting Qualcomm WLAN and Modem Over The Air*，[slides](https://media.defcon.org/DEF%20CON%2027/DEF%20CON%2027%20presentations/DEFCON-27-Xiling-Gong-Peter-Pi-Exploiting-Qualcomm-WLAN-and-Modem-Over-The-Air.pdf)；CAF `peripheral-loader.c` 的 `pil_boot()` 会 `request_firmware("%s.mdt")`，见[源码](https://android.git.googlesource.com/kernel/msm/+/bd91122223fd4cf1f5bbda7d03b488f4292c38a3/arch/arm/mach-msm/peripheral-loader.c)；`pil_mss_reset_load_mba()` 先 `mba.mbn`/`msadp`，见 [pil-msa.c](https://android.googlesource.com/kernel/msm/+/android-7.1.0_r0.2/drivers/soc/qcom/pil-msa.c)）。
>
> **对 recovery 的意义**：触发是“按需”的 ⇒ 我们可以自己选时机（挂好固件后再触发）；同时也意味着 **recovery 不会自动拉起 modem**，必须显式触发（脚本的 `cat state` 或 R3 的 insmod）。

### 2.2 那 Android 是怎么拿到固件的？——kernel 固件「用户态兜底」+ `/dev/.booting`

modem PIL 触发时 rootfs 里根本没有固件（init 还没跑）。Android 的机制是：

1. 内核 `request_firmware()` 先试直接路径（`firmware_class.path`，本机 cmdline 里没有；TWRP cmdline 里有 `/vendor/firmware_mnt/image`，该路径在 boot 早期不存在）。
2. 失败后走 **userspace fallback**（`CONFIG_FW_LOADER_USER_HELPER_FALLBACK=y`，R1 从 stock config 取到），发 uevent 给 `ueventd`，默认等 **60s**（`/sys/module/firmware_class/parameters/timeout`）。
3. Android 的 `ueventd/inits` 的 **firmware_handler** 在 `/etc/firmware`、`/odm/firmware`、`/vendor/firmware`、`/firmware/image` 里找文件；并且在 **`/dev/.booting` 存在期间先等待**，等 init 把所有带固件的分区挂完、触发 `firmware_mounts_complete` 删掉该标记后才放行/放弃。
   - AOSP 源码 `firmware_handler.cpp` 的 `IsBooting() { return access("/dev/.booting", F_OK) == 0; }` 即此机制（[源码](https://android.googlesource.com/platform/system/core/+/9949ec5f5672a839937ed08dfc338494418cdb03/init/firmware_handler.cpp)）。
   - 该标记由 init 创建，删除放在 `init.rc` 的 `on firmware_mounts_complete`，目的正是「等所有可能承载固件的文件系统挂载完成」（AOSP 提交说明，[commit](https://android.googlesource.com/platform/system/core/+/80c7a5e8a861de42ddade15704f1785953cee345%5e%21/rootdir/init.rc)；recovery 侧的对应修改见 [bootable/recovery commit](https://android.googlesource.com/platform/bootable/recovery/+/9eb8c8b%5e%21)）。

**TWRP ramdisk 里这套机制是完整的**（`artifacts/unpack_twrp/rd/` 实测）：
- `init.rc` 有 `on firmware_mounts_complete: rm /dev/.booting`，且 `on late-init` 的顺序是 `early-fs → fs → post-fs → post-fs-data → load_*_props → firmware_mounts_complete`。
- `init` 二进制（`/sbin/ueventd` 也是它）strings 含 `system/core/init/firmware_handler.cpp`、`/dev/.booting`、`/etc/firmware/`、`/odm/firmware/`、`/vendor/firmware/`、**`/firmware/image/`**。
- `init.recovery.qcom.rc` 已经有 `on early-init: mkdir /firmware 0771 system system`。

⇒ **推论（本方案的核心设计）**：只要在 netrec 的 `on fs` 阶段把 `modem` 分区挂到 `/firmware`，那么
（a）内核在 boot 早期发出的 `request_firmware("mba.mbn"/"modem.mdt")` 会一直等到 `firmware_mounts_complete`，
（b）此时 `/firmware/image/mba.mbn`、`modem.mdt`、`modem.bXX` 已可见，ueventd 直接喂给内核，
（c）modem PIL 成功 → state=ONLINE → WLAN 链才有戏。

### 2.3 用户态还有两条「旁路」（本机是否必需：🟡）

- **sysfs open 触发**：`subsys_device_open()` 直接调 `__subsystem_get()`（§2.1 表），而 `__subsystem_get` 内部在 `count==0` 时会经 `desc->powerup`（偏移 0x128 的间接调用 `blr`，本机反汇编 0x495838 处证实）走到 `modem_powerup → pil_boot`。即 **`cat .../modem/state` 本身就会触发一次 modem PIL**。这是 recovery 里「显式触发」的唯一现成内核入口（另一个是让 icnss/QMI 客户端自己去触发）。
  ⚠️ 注意：`__subsystem_get` 前面还有一个 `ldr [x0,#0x490]` + `uxtb` 判断（0x49576c），不满足时直接返回错误；`[x19,#0x498]`（count）非 0 时走“已在线”分支。因此 `cat state` 触发要求子系统当前 `count==0` 且未被标记不可用——recovery 里通常成立。
- **PIL vote / pm-service**：`pil_vote_load_worker` 位于 `ipc_router.c`（`0xffffff8008ea7444`，周边全是 `ipc_router_*` 符号），是 IPC Router 在本地 QMI 客户端要访问远端处理器服务时的「投票拉起」机制。另有 stock 的 `pm-service`（`PerMgrSrv`，QMI-CSI 服务 + binder `IPeripheralManager`）字符串含 `APPS/MPSS/WCNSS/ADSP`、`"%s voting for %s"`；其它 msm8998 机型 logcat 有 `PerMgrSrv: modem state: is off-line, add client PM-PROXY-THREAD`、`PM-PROXY-THREAD voting for modem`、`modem new state: going on-line`（[例 1](https://haagch.frickel.club/files/logcat.txt)、[例 2](https://drive.google.com/file/d/1-UGUHDx0tu7fNznrYu3M-xueRvyKHYEZ/view)），Pixel/msm8996 的提交也说「Peripheral manager is used to boot up the subsystems」（[marlin commit](https://android.googlesource.com/device/google/marlin/+/73e5ce850b550ad970da87b08fa1b9ab45324986%5e%21)）。
  ⇒ 目前**无法判定**本机 stock 的 modem 上电是否依赖 pm-service 投票；**但从原理上 kernel probe 的 `subsystem_get` 已经足够把它拉起来**，脚本里把 pm-service 当「可选的第二保险」（且它依赖 binder/servicemanager，recovery 里未必齐，见 §8.3）。

### 2.4 stock 实测时间线（pstore console-ramoops，**决定性证据**）

来源：`mi6-netrec/artifacts/pstore-console.txt`（lead 于 2026-12-12 从手机 `/sys/fs/pstore/console-ramoops-0` 拉取，1.9 MB，是**上一次正常开机的完整早期日志**）：

| 时间 | 日志（节选/还原） | 含义 |
|---|---|---|
| 0.716s | `icnss 18800000.qcom,icnss: Platform driver probed successfully` | icnss 内置驱动早早期 probe（**不加载 modem**） |
| 2.15s | `pil-q6v5-mss 4080000.qcom,mss: ...`（mba-mem 保留内存） | modem PIL 驱动就位（No pas_id 提示，不影响） |
| 3.71s | `IPC_RTR: msm_ipc_router_smd_driver_register ... IPCRTR` | IPC Router 传输就绪 |
| **6.97s** | `init: processing action (firmware_mounts_complete)` | `/dev/.booting` 被删，firmware_handler 放行（此时 modem 分区已被 init 在 fs 阶段挂上） |
| 7.10s | `init: starting service 'rmt_storage'…` / `init: starting service 'tftp_server'…` | **两个 QMI-CSI 服务端先起来**（class core） |
| 7.22s | `rmt_storage:INFO:main: Done with init now waiting for messages!` | rmt_storage 就绪，等 modem 的 EFS 请求 |
| **7.68s** | `wlan: Loading driver v5.1.1.28U` / `wlan: driver loaded`（init.target.rc:170 insmod） | qca_cld3_wlan.ko 加载（icnss QMI 客户端即将初始化） |
| 7.699s | `init: processing action (init.svc.per_mgr=running)` → `starting service 'per_proxy'` | pm-service 已 running，pm-proxy 起来（🟡 是否参与 modem 上电未定） |
| 7.752s | `init: starting service 'wificond'` | WiFi 框架进程启动 |
| **7.753s** | `subsys-restart: __subsystem_get(): Changing subsys fw_name to modem` | ★ **modem PIL 触发点**（`subsystem_get_with_fwname("modem", …)`） |
| 7.757s | `ipa-wan: IPA received MPSS BEFORE_POWERUP` → `BEFORE_POWERUP handling is complete` | IPA 收到 subsys 通知（数据面让路） |
| 7.765–7.79s | `ueventd: firmware: loading 'modem.mdt'…` / `loading 'mba.mbn'… took 0.01s` | **从 `/firmware/image/` 供固件**（ueventd firmware_handler） |
| 7.91s | `ueventd: firmware: could not find firmware for msadp` → `pil-q6v5-mss: Debug policy not present - msadp. Continue.` | ★ **msadp 缺失是允许的**（非必需，见 §5.4） |
| 7.98s | `pil-q6v5-mss: MBA boot done` | MBA 认证/启动完成 |
| 8.1–9.35s | `ueventd: loading modem.b02 … b28` → `modem: Brought out of reset` | modem 各段加载完成、出 reset（= ONLINE） |
| 9.58s | `rmt_storage_open_cb: Processing: Open Request for /boot/modem_fs1/fs2/fsg/fsc` | ★ modem 一起就通过 rmt_storage 读 EFS（**rmt_storage 必须先在跑**） |
| 10.25s | `icnss: QMI Server Connected: state: 0x981` | WLFW QMI 连上 modem |
| 12.8s | `ueventd: firmware: loading 'wlan/qca_cld/WCNSS_qcom_cfg.ini' / 'wlan_mac.bin'` | icnss 的 request_firmware（ini/mac，非 wlanmdsp） |
| 13.1s | `wifi@1.0-servic … hdd_wait_for_recovery_completion: Recovery completed successfully` / `cds_enable: CDS Start is successful` | WLAN 驱动完成 bring-up（`wlan0` 出现） |
| 20.2s | `cnss-daemon … set_gateway_params …` | 联网后 DHCP/网关参数 |

关键判读：
1. **modem 触发不在 kernel boot**，而在 userspace 起来后、由 WLAN/QMI 栈按需触发（`Changing subsys fw_name to modem` 前 1ms 是 wificond 启动、前 70ms 是 wlan.ko insmod；更上游是 icnss QMI 客户端连 WLFW 需要打开到 MPSS 的通道）。
2. **触发时 `/firmware` 早已挂好**（init 在 fs 阶段挂的，6.97s 前），所以 `modem.mdt`/`mba.mbn` 一次加载成功（各 0.01s）——这就是 Android 从不“等固件超时”的原因。
3. **msadp 不存在 OK**（kernel 打印 “Debug policy not present - msadp. Continue.”）。
4. **rmt_storage 在 modem 之前就绪**，modem 出 reset 后 0.23s 立刻要 EFS。
5. `rfs_access` 服务不存在（`do_start: Service rfs_access not found`），无害。

### 2.5 netrec（recovery）期望时序

```
T0  kernel boot
    └─ pil-q6v5-mss / icnss / ipc_router 驱动 probe 就位（**不加载 modem**）
T1  init 起；/dev/.booting 存在 → 所有 firmware 请求等待
T2  late-init: trigger fs   ← ★ netrec 在 init.recovery.qcom.rc 的 on fs 挂 /firmware（必须在打包时加）
T3  trigger firmware_mounts_complete → rm /dev/.booting
T4  （脚本/init）挂 /system、/vendor symlink、/persist；起 rmt_storage、tftp_server（class core 等价）
T5  ★ 显式触发 modem：`cat /sys/bus/msm_subsys/devices/modem/state`
      open → subsys_device_open → __subsystem_get → desc->powerup（间接调用，反汇编证实）→ pil_boot
      → request_firmware("modem.mdt"/"mba.mbn") → ueventd 从 /firmware/image 供给 → ONLINE
      （替代触发：R3 的 insmod qca_cld3_wlan.ko → icnss QMI → 与 stock 相同的按需路径）
T6  modem ONLINE → 起 cnss-daemon -n -l（QMI WLFW 客户端）
T7  insmod qca_cld3_wlan.ko（若 T5 未用 insmod 触发）→ /dev/wlan
T8  cnss-daemon 下发 BDF；modem 经 tftp_server 取 /readonly/firmware/image/wlanmdsp.mbn
    → WLAN FW ready → wlan0 → wpa_supplicant → IP → adbd tcp 5555
```

> **强结论（必须写进构建）**：`/firmware` 的挂载要放在 **init 的 `on fs`**，不能只靠开机后的 `modem-up.sh`。原因：触发时机不完全可控（R3 的 insmod 或其它 QMI 客户端都可能先触发 PIL），一旦触发时固件不可见，PIL 失败后即便再触发也可能因 `ipc_router` 通道状态而难以恢复（§9 R1）。脚本里的 `cat state` 触发是“兜底与显式化”，不是替代 init 挂载。

---

## 3. recovery 内如何判定 modem 状态

### 3.1 入口与命令

```sh
# 子系统列表与名字
ls /sys/bus/msm_subsys/devices/
for d in /sys/bus/msm_subsys/devices/*; do
  echo "$(cat $d/name 2>/dev/null): state=$(cat $d/state 2>/dev/null) restart_level=$(cat $d/restart_level 2>/dev/null) crash_count=$(cat $d/crash_count 2>/dev/null)"
done
# 只看 modem
cat /sys/bus/msm_subsys/devices/modem/state
# debugfs 侧（如 debugfs 已挂）
ls /sys/kernel/debug/msm_subsys/ ; cat /sys/kernel/debug/msm_subsys/modem
# PIL 相关 dmesg
dmesg | grep -iE "pil|mba|msadp|subsys|modem|request_firmware|firmware|ipc_router"
```

### 3.2 state 取值含义（本机内核字面量 ✅）

| 值 | 含义 | 处置 |
|---|---|---|
| `ONLINE` | PIL 完成、Q6 已运行；SMD/QMI 通道可用 | 直接进入 tftp/cnss 阶段 |
| `OFFLINE` | 未加载/已关闭（**boot 早期 PIL 失败也会停在这里**） | 先确认 `/firmware` 已挂 + 固件文件在，再 `cat state` 重触发；仍失败见 §9 |
| `OFFLINING` | 正在关机（SSR/主动 shutdown） | 等 1–2s 复查；反复 OFFLINING 说明有人在 shutdown（引用计数归零） |
| 读不到 / 无 sysfs | 内核无 msm_subsys 或路径不同 | `ls /sys/bus/msm_subsys/` 确认；本机内核含 `CONFIG_MSM_PIL*`（R1 已证） |

注意：
- 内核里**没有 "Crashed" 这个 state 值**；崩溃信息看 `crash_count`（计数）+ dmesg 的 `subsys-restart`/`SSR` 日志。
- **`cat state` 的 open 会走 `subsys_device_open → __subsystem_get`**：即「读状态」会顺手给子系统加引用并可能触发 powerup；close 时 `subsystem_put`。正常有 ipc_router 等内核客户端持引用，不会因 cat 结束就掉电；但排查时别把「cat 一下」当成纯只读操作。
- `restart_level` 可写（`RESTART`/`SYSTEM`/`RELATED` 之类），**不要**在 recovery 乱写；`system_debug` 也勿动。

### 3.3 「PIL 是否已经失败过」的判据（dmesg）

```
firmware: could not find firmware for modem.mdt        # ueventd 找不到文件（挂载晚/没挂）
Direct firmware load for modem.mdt failed with error -2
<...> Failed to locate modem.mdt (rc:-2)                # pil_boot 失败
<...> MBA data is NULL / MBA boot failed / MBA boot timed out
subsys-restart: subsystem_restart_dev(modem) ...
msm_subsys: modem is Online / state ONLINE
```
只要看到前几条 + state 停在 `OFFLINE`，就说明「首次 PIL 已完成失败」，**运行期重试成功率不高**（见 §9 R1）。

---

## 4. netrec 的最小启动顺序

### 4.1 主方案：init.rc 早期挂载（打包时做，**不可省**）

在 TWRP ramdisk 的 `init.rc`（或 `init.recovery.qcom.rc`）里加：

```rc
# netrec: 让 ueventd firmware_handler 等我们挂完 /firmware（AOSP 原生机制；TWRP init 里如已自带该标记则无副作用）
on early-init
    write /dev/.booting 0

# netrec: modem 固件分区必须在任何 PIL 触发之前可见（pstore 实证 stock 在 fs 阶段就挂好）
on fs
    wait /dev/block/bootdevice/by-name/modem 5
    mount vfat ro /dev/block/bootdevice/by-name/modem /firmware
    # 可选(推荐)：照顾 TWRP cmdline 的 firmware_class.path=/vendor/firmware_mnt/image（内核直接路径优先，省掉 uevent 往返）
    mkdir /vendor 0771 root root
    mkdir /vendor/firmware_mnt 0755 root root
    mount vfat ro /dev/block/bootdevice/by-name/modem /vendor/firmware_mnt
```

说明：
- `msadp` **不需要处理**（pstore 实证：`could not find firmware for msadp` → `Debug policy not present - msadp. Continue.`）；stock 的 `/vendor/firmware/msadp -> msadp 分区` symlink 只是给“开了 debug policy”的场景用，本机 `androidboot…` 场景下可省。
- 同一 vfat 分区挂两次（`/firmware` 与 `/vendor/firmware_mnt`）是安全的，vfat 允许多挂载点；`/vendor/firmware_mnt` 只为命中 cmdline 里的 `firmware_class.path`（内核 `_request_firmware` 先试直接路径，成功就不走 uevent，更快更稳）。**注意 `/vendor` 必须是 ramdisk rootfs 里的普通目录**（见下面第 3 个坑），不能被 TWRP 挂上 cust。
- 若只挂一处，选 `/firmware`（ueventd 的 firmware_handler 搜索路径 `/firmware/image/` 覆盖它；pstore 实证 stock 就是走这条）。

要点/坑：
- **顺序**：必须放在 `init.recovery.qcom.rc` 的 `on fs` 里 `symlink /dev/block/platform/soc/1da4000.ufshc /dev/block/bootdevice` **之后**（否则 by-name 路径不存在）。
- 若 `mount vfat` 在该时机仍失败（ueventd 尚未建好分区节点），改用 `/dev/block/platform/soc/1da4000.ufshc/by-name/modem`，或加 `wait`；实在不行可在 `on early-init` 的第二个块里 `start ueventd` 之后挂（风险更高）。
- `/vendor` 在 ramdisk rootfs 里是**新建目录 + 不要被 TWRP 挂上 cust 分区**：TWRP 的 `etc/recovery.fstab` 把 `/vendor` 映射到 `/dev/block/bootdevice/by-name/cust`（sagit 无独立 vendor 分区）。只要不让 TWRP 去挂 `/vendor`，我们后建的 `/vendor` 目录/symlink 不会被覆盖；`tools/modem-up.sh` 还会兜底检查并修正。
- 若镜像的 cmdline 保留 TWRP 的 `firmware_class.path=/vendor/firmware_mnt/image`：**无害**（该路径早期不存在，内核自动回落到 uevent 用户态加载）；也可顺手在 ramdisk 里造 `/vendor/firmware_mnt/image -> /firmware/image` 让「直接路径」也成立（可选优化）。

### 4.2 启动顺序表（recovery 运行期）

| # | 动作 | 命令 / 路径 | 依赖 | 期望 |
|---|---|---|---|---|
| 0 | 判定 | `cat /sys/bus/msm_subsys/devices/modem/state` | sysfs | 记录初值；若 `ONLINE` 可跳到 #4 |
| 1 | 挂固件分区 | `mount -t vfat -o ro /dev/block/bootdevice/by-name/modem /firmware` | by-name | `/firmware/image/{mba.mbn,modem.mdt,modem.b00..,wlanmdsp.mbn,bdwlan.bin}` 可见 |
| 2 | 挂 system | `mount -t ext4 -o ro /dev/block/bootdevice/by-name/system /system` | by-name | 拿到 `/system/bin/linker64`、`/system/lib64`、`/system/vendor/{bin,lib64,rfs}` |
| 3 | vendor 视图 | `ln -s /system/vendor /vendor` | #2 | `/vendor/rfs/msm/mpss/readonly/firmware -> /firmware` 生效 |
| 4 | persist | `mount -t ext4 -o ro /dev/block/bootdevice/by-name/persist /persist` | by-name | `/persist/rfs/shared/server_info.txt` = `TFTP_SERVER.1.0` |
| 5 | /data 缓存 | `/data` 不可用时 `mount -t tmpfs tmpfs /data; mkdir -p /data/misc/wifi` | — | cnss-daemon 可写 cal 缓存 |
| 6 | 等 modem | 轮询 `cat state`（每次 cat 都是一次 `subsystem_get` 触发） | #1 | `ONLINE`（PIL 已在 boot 完成则秒回） |
| 7 | rmt_storage | `/vendor/bin/rmt_storage &` | #2,#3 | 注册 QMI-CSI 服务；供 modem EFS |
| 8 | tftp_server | `/vendor/bin/tftp_server &` | #2,#3,#4 | 注册 `TFTP_SERVER.1.0`；供 modem 取 `wlanmdsp.mbn` |
| 9 | pd-mapper（可选） | `/vendor/bin/pd-mapper &` | #2 | 🟡 本机无 qrtr，大概率不必需 |
| 10 | pm-service/pm-proxy（可选） | `/vendor/bin/pm-service &` → `pm-proxy &` | binder + servicemanager（🟡 未必齐） | 第二保险；不等它 |
| 11 | insmod（R3） | `insmod /vendor/lib/modules/qca_cld3_wlan.ko` | stock 内核 | `/dev/wlan` 出现 |
| 12 | cnss-daemon | `/vendor/bin/cnss-daemon -n -l &` | #9?,#10?,#11 | 下发 BDF、等 FW ready，`wlan0` 出现 |

推荐顺序依据：stock 的 `init.target.rc` 就是 `on boot: start rmt_storage; start rfs_access; …; insmod wlan.ko`，`cnss-daemon` 是 `late_start`；`tftp_server` 是 `class core`（早于 cnss）；`pd_mapper`、`per_mgr` 都是 `class core`。即 **QMI-CSI 服务端（rmt_storage/tftp_server）先于 QMI 客户端（cnss-daemon）**。

### 4.3 为什么 `tftp_server` 必须在 cnss-daemon 之前

`wlanmdsp.mbn` 不是 AP 主动 push，而是 **modem 侧在 WLFW 初始化时向 AP 发 RRQ**（R1 已证 modem 固件内 TFTP 客户端 + 字面路径 `/readonly/firmware/image/wlanmdsp.mbn`）。cnss-daemon 只是「催促 WLFW 开始 BDF/固件流程」的 QMI 客户端；真正取 `wlanmdsp` 的是 modem。⇒ 顺序：`/firmware` 挂好 → tftp_server 在跑 → 再让 cnss-daemon/WLFW 动。

---

## 5. 依赖清单（含体积，来自本机 system.img / modem.img 备份实测）

### 5.1 AP 侧二进制（`/vendor/bin`，来自 stock `system.img`）

| 文件 | 体积 | 本链必需？ | 作用 |
|---|---|---|---|
| `tftp_server` | 91,352 B | **必需** | RFS/TFTP QMI-CSI 服务端：wlanmdsp/bdf 等文件供给 |
| `rmt_storage` | 32,856 B | **必需（准）** | QMI-CSI 服务端，modem EFS 分区（modemst1/2、fsc、fsg）；modem 启动早期就要 |
| `cnss-daemon` | 65,720 B | **必需** | QMI WLFW 客户端：BDF 下发、cal 读写、MAC 获取 |
| `pd-mapper` | 24,048 B | 🟡 可选 | protection-domain mapper（本机内核无 qrtr，大概率非必需） |
| `pm-service` | 58,496 B | 🟡 可选 | `PerMgrSrv`，APPS/MPSS/WCNSS 投票；第二保险，需 binder |
| `pm-proxy` | 7,048 B | 🟡 可选 | 代理投票，由 `init.svc.per_mgr=running` 触发 |
| **小计** | **279,520 B** | — | — |

### 5.2 vendor 库（`/vendor/lib64`，随二进制一起需要）

`libqmi_csi.so` 27,776 / `libqmi_common_so.so` 6,576 / `libqmi_cci.so` 48,496 / `libqmi_encdec.so` 19,048 / `libqmiservices.so` 141,104 / `libjson.so` 48,088 / `libcld80211.so` 14,976 / `libperipheral_client.so` 69,376 / `libmdmdetect.so` 14,992
⇒ **合计 ≈ 390 KB**（其中 cnss-daemon 要 qmiservices/cci/cld80211; pd-mapper 要 json; pm-service 要 peripheral_client/mdmdetect）

### 5.3 system 侧（`/system/lib64` + loader，两种策略）

要么 **挂 stock `/system`**（推荐，0 体积代价，且顺手拿到 `/vendor/rfs` 树），要么打进 ramdisk：

| 文件 | 体积 | 说明 |
|---|---|---|
| `/system/bin/linker64` | ~1.1 MB | vendor 二进制的 interpreter（**写死** `/system/bin/linker64`） |
| `libc.so` | 1,035,128 | C 运行库 |
| `libm.so` / `libdl.so` | 228,656 / 10,688 | — |
| `liblog.so` / `libcutils.so` / `libutils.so` | 100,032 / 77,024 / 126,328 | — |
| `libbinder.so` | 601,880 | 仅 pm-service/pm-proxy 需要 |
| `libc++.so` | 917,704 | vendor 二进制大量依赖 |
| `libnl.so` | 135,904 | cnss-daemon |

**推荐：挂 `/system`**（TWRP 本来就能挂），ramdisk 只放 `/sbin/modem-up.sh`（19 KB）。若必须离线自持：上述 system 库 ≈ 3.2 MB，加 vendor 侧 ≈ 0.67 MB，ramdisk 预算仍远小于 `recovery` 分区 64 MB（TWRP ramdisk 现 57 MB cpio + kernel 16.7 MB，需注意压缩后总量）。

### 5.4 数据/固件（不打包进 ramdisk，运行时挂载）

| 项 | 来源 | 体积 | 作用 |
|---|---|---|---|
| `modem` 分区（vfat） | `/dev/block/bootdevice/by-name/modem`（sde41） | 192 MB 分区 | `/firmware/image/mba.mbn` 230,056 / `modem.mdt`+`modem.b00..b12` / `wlanmdsp.mbn` 3,384,508 / `bdwlan.bin`+10 变体 各19,152 / `bdf_c2.bin/bdf_d5.bin/bdf_d5s.bin` |
| `persist` 分区（ext4） | by-name/persist | — | `/persist/rfs/shared/server_info.txt`（15 B，`TFTP_SERVER.1.0`）、`/persist/rfs/msm/mpss/`、`/persist/wlan_mac.bin`（`wlan0=<device-mac>`） |
| `msadp` 分区 | by-name/msadp（sde6，256 KB，实测全 0） | — | PIL 会 `request_firmware("msadp")`，但**本机实测缺失 OK**：pstore `ueventd: could not find firmware for msadp` → `pil-q6v5-mss: Debug policy not present - msadp. Continue.`（非必需） |
| `/data/misc/wifi` | tmpfs 或真 /data | — | cnss-daemon `wlfw_cal_%02d.bin` 缓存（丢了会重下） |
| `/vendor/rfs/...` 树 | stock `/system/vendor/rfs` | 极小（symlink 为主） | `/readonly` 等前缀映射 |

---

## 6. `tftp_server` 细节（本轮重点纠偏）

### 6.1 它到底是什么

- **不是** UDP/69 的经典 TFTP。`readelf -d` 依赖 `libqmi_csi.so`（QMI **服务端**库）；strings 全是 `TFTP_PKT_OPCODE_TYPE_*`、`qmi_csi_*`、`conn opened sd = %d, port = [proc = %d, port = %d]`、`Max TFTP client limit reached`。
- 传输层是 **IPC Router 上的 QMI**：tftp_server 注册 QMI 服务 `TFTP_SERVER.<maj>.<min>`，modem（MPSS）作为客户端连上后，用 TFTP 协议包（RRQ/WRQ/DATA/ACK）读写 **RFS**（Remote File System）路径。
- **没有命令行参数**（stock init：`service tftp_server /vendor/bin/tftp_server`，`class core`，`user root`；pstore 实测 7.104s 启动，早于 modem 触发 7.753s ✅）。
- 本机 pstore 里它的 SELinux 域是 `u:r:rfs_access:s0`（init 给了 seclabel），且访问 `/data/vendor/tombstones` 被 avc 拒绝——**无害**（那是 ramdump 目录）。
- 对照 mainline：`tqftpserv` 是同一角色的开源实现（AF_QIPCRTR 上的 TFTP），其 `translate.c` 定义 `READONLY_PATH "/readonly/firmware/image/"`、`READWRITE_PATH "/readwrite/"`，把只读固件路径映射到 remoteproc 固件目录（[源码](https://raw.githubusercontent.com/SirSireesh/tqftpserv/main/translate.c)、[包说明](https://packages.altlinux.org/en/sisyphus/srpms/tqftpserv/3383010571902904906)）。Android 版用 `/vendor/rfs/...` 目录树 + symlink 实现同样语义。

### 6.2 服务名：`/persist/rfs/shared/server_info.txt`

本机 `persist.img` 实测：`/persist/rfs/shared/server_info.txt`，15 字节，内容 **`TFTP_SERVER.1.0`**（无换行）。
二进制里对应 `shared/server_info.txt`（相对 base `/persist/rfs`）、`TFTP_SERVER.%d.%d`、`instance id: %u has path prefix of NULL`。
⇒ recovery 里必须把 `/persist` 挂上；若该文件缺失/内容不对，modem 可能找不到 TFTP 服务（🟡 具体失败表现待实测；脚本会检查并提示）。

### 6.3 路径映射表（modem 请求 → host 文件）

tftp_server 的路径前缀（folder）是硬编码的，本机 strings 可见完整列表：`/vendor/rfs/msm/mpss`、`/vendor/rfs/msm/mpss/hlos`、`/persist/rfs/msm/mpss`、`/persist/hlos_rfs/shared`、`/vendor/rfs/mdm/...` 等。对 MPSS（modem）实例：

| modem 侧请求路径 | host 解析路径 | 实际文件 |
|---|---|---|
| `/readonly/firmware/image/wlanmdsp.mbn` | `/vendor/rfs/msm/mpss/readonly/firmware/image/wlanmdsp.mbn` →（symlink `readonly/firmware -> /firmware`）→ `/firmware/image/wlanmdsp.mbn` | ✅ 3,384,508 B |
| `/readonly/firmware/image/bdwlan.bin` | 同上 → `/firmware/image/bdwlan.bin` | ✅ 19,152 B |
| `/readonly/firmware/image/bdf_d5.bin` 等 | 同上 | ✅ |
| `/readwrite/...` | `/vendor/rfs/msm/mpss/readwrite/...` →（symlink `-> /persist/rfs/msm/mpss`） | EFS/日志写入 |
| `/hlos/...` | `/vendor/rfs/msm/mpss/hlos/...` →（symlink `-> /persist/hlos_rfs/shared`） | 共享目录 |

关键 symlink 实拍（`system.img` 里 `/vendor/rfs/msm/mpss/`）：

```
readonly/firmware -> /firmware          ← ★ 本链核心
hlos             -> /persist/hlos_rfs/shared
ramdumps         -> /data/vendor/tombstones/rfs/modem
readwrite        -> /persist/rfs/msm/mpss
shared           -> /persist/rfs/shared
```

⇒ **这就是「modem 固件由 host tftp_server 供给」的完整映射**：只要挂好 `/system`（或复刻这棵树）+ `/firmware` + `/persist`，`wlanmdsp.mbn` 就在正确位置。

### 6.4 运行要求与失败串

- 依赖（NEEDED）：`libqmi_csi libqmi_common_so libcutils liblog libc++ libdl libc libm`；interpreter `/system/bin/linker64`。
- 运行用户：root（stock init `user root`）；内部会尝试 `setuid/setgid` 到 `rfs`（uid 2951），失败只打 `Failed to set GID/UID to RFS`（🟡 不致命）。
- wakelock：`/sys/power/wake_lock`（`TFTP_wakelock`）。
- 失败串（strings）：`Socket open failed errno = %d`、`Server folder init failed! error = %d.`、`Invalid arguments: client_info is null`、`Max TFTP client limit reached. Dropping pkt`、`Connect_remote failed: proc = %d port = %d timeout(ms)= %d`、`Found shared path : %s`。
- 就绪判据：`ps | grep tftp_server` 在跑 + `/persist/rfs/shared/server_info.txt` 内容正确 + `/vendor/rfs/msm/mpss/readonly/firmware -> /firmware` 存在。

---

## 7. `cnss-daemon` 依赖与启动

### 7.1 启动命令（stock 原文）

```
service cnss-daemon /system/vendor/bin/cnss-daemon -n -l
    class late_start
    user system
    group system inet net_admin wifi
    capabilities NET_ADMIN
```
⇒ recovery 里以 root 跑等价（多出来的 group/cap 不影响；`-n`=前台/不 daemonize，`-l`=logcat 级别输出到 stderr，正好方便我们重定向到日志）。

### 7.2 依赖

| 依赖 | 说明 |
|---|---|
| 二进制 | `/system/vendor/bin/cnss-daemon`（= `/vendor/bin/cnss-daemon`，65,720 B） |
| NEEDED | `libcutils liblog libqmi_cci libqmi_common_so libnl libcld80211 libperipheral_client libmdmdetect libqmiservices libc++ libc libdl libm`；`/system/bin/linker64` |
| 固件 | `/firmware/image/`：`bdwlan.bin`、`bdf_c2.bin`、`bdf_d5.bin`、`bdf_d5s.bin`（按 `ro.boot.hwversion`/`soc_id` 选） |
| 可写目录 | `/data/misc/wifi/`（`wlfw_cal_%02d.bin` 缓存；缺失会重下） |
| QMI | 需要 modem ONLINE + ipc_router 正常；WLFW 是 modem 上的 QMI 服务 |
| 设备节点 | `/dev/wlan`（由 `qca_cld3_wlan.ko` 创建，R3 负责）；🟡 未见 `/dev/ipa` 硬依赖（strings 无），IPA 是数据面的事 |
| 属性 | `ro.vendor.extension_library`、`ro.boot.hwversion`、`/sys/devices/soc0/soc_id`、`persist.cnss-daemon.debug_level`（recovery 里缺省值多半无害） |
| 网络 sysctl | `/proc/sys/net/ipv4/{tcp_use_userconfig,tcp_adv_win_scale,tcp_delack_seg,tcp_limit_output_bytes}`（写失败仅告警） |

### 7.3 时序要点

`cnss-daemon` 是 **QMI 客户端**：modem 未 ONLINE 时连不上 WLFW；驱动未 insmod 时没有 `/dev/wlan` 可打开。stock 里它是 `late_start`（pstore：7.787s 启动，比 modem ONLINE 9.35s 还早 —— 说明它能容忍“暂时连不上”并重试）。⇒ recovery 里的合理顺序是：**modem ONLINE → insmod wlan.ko → 起 cnss-daemon**（也可以先起，让它自己重试，但在 recovery 里会增加噪音/失败日志）。

BDF 下发链（R1 已闭环）：`cnss-daemon` → QMI WLFW `bdf_download_req` → modem 回 `initiate_cal_download`/BDF 请求 → cnss-daemon 读 `/firmware/image/bdwlan.bin`（或按 soc/hwversion 选 `bdf_c2/d5/d5s`）→ 分片下发 → `Wait for CNSS_BDF_DOWNLOAD_DONE` → 驱动 `FW_READY`。

### 7.4 失败串

```
Failed to start wlfw service
Failed to Download the BDF File
Wait for CNSS_BDF_DOWNLOAD_DONE
Sending DMS get mac address / Send DMS get mac address failed / Invalid mac addr detected
WLPS service disconnect, called with error %d
Fail to send cal_report_request / Unmatched cal data ...
```
dmesg/driver 侧（R1/R3 已整理）：`icnss: ... QMI ... timeout`、`Send msa_info req failed`、`FW_READY` 超时、`wlan: ... failed to get ready event`。

---

## 8. 启动失败排查（按 dmesg 关键串定位）

| dmesg / 日志串 | 含义 | 处置 |
|---|---|---|
| `firmware: could not find firmware for modem.mdt` / `mba.mbn` | PIL 请求时 `/firmware/image` 不可见（挂载太晚/没挂） | 检查 `/proc/mounts`；把挂载放进 init `on fs`（§4.1）；`cat /sys/module/firmware_class/parameters/timeout` 确认 60 |
| `Direct firmware load for ... failed` | 直接路径（`firmware_class.path`）失败，转 uevent | 正常现象；看后续 uevent 是否成功 |
| `Failed to locate modem.mdt (rc:-2)` / `Failed to locate blob ... or blob is too big` | PIL 读固件失败（缺失/超时/段越界） | `ls -l /firmware/image/modem.mdt /firmware/image/modem.b0*`；核对分区是否 vfat 完整 |
| `MBA data is NULL` / `MBA boot failed` / `MBA boot timed out` | MBA（`mba.mbn`）缺失/损坏/校验失败/超时 | 确认 `/firmware/image/mba.mbn`（230,056 B）在且分区可读；`msadp` 缺失**不是**原因（pstore 已证不致命） |
| `subsys-restart` / `SSR` / `crash_count` 增长 | modem 起来又崩 | 看 `crash_count`、`/sys/kernel/debug/msm_subsys/modem`；先排除固件错版（sagit 专用 modem.img） |
| `ipc_router` / `SMD`/`GLINK` 相关错误、QMI 全部超时 | IPC Router 通道未建立 ⇒ 某次 PIL 已失败，或 modem 没起来 | 这是 **R1 风险**：先确认 `/firmware` 早挂 + state；必要时重启 recovery 重来（让触发时固件已在），或改 init 早挂载 |
| `failed to set RLIMIT`/`libqmi_csi` 注册失败 | QMI 服务没注册（modem 未 up 或目录缺失） | 先看 state；再看 `/vendor/rfs`/`/persist` 是否挂全 |
| `/dev/wlan` 不存在 | wlan.ko 未加载/加载失败 | R3：`insmod` 报错看 vermagic/signature；本方案必须 stock 内核 |

脚本 `tools/modem-up.sh` 在 FAIL 时会自动打印上述所需现场（state、mounts、固件文件、进程、dmesg 摘要、手动命令）。

---

## 9. 风险清单（按严重度）

| # | 风险 | 影响 | 缓解 |
|---|---|---|---|
| R1 | **触发时固件不在**：modem PIL 是“按需触发”（pstore：7.753s，由 WLAN/QMI 栈触发）；若 netrec 里任何客户端（R3 的 insmod、某个 QMI 工具、pn 脚本）在 `/firmware` 挂好之前触发它，`request_firmware` 会等 ueventd 直到超时（🟡 本机未暴露 `firmware_class/timeout` 参数，默认 60s）然后失败；失败后 `ipc_router/GLINK` 通道状态可能不干净，再 `cat state` 重触发未必能恢复 QMI | modem 可能永久 OFFLINE 或“ONLINE 但 QMI 不通” ⇒ **WLAN 全废** | **硬性要求：init.rc 的 `on fs` 就挂 `/firmware`**（§4.1，不能只靠脚本）；`modem-up.sh` 的顺序是“先挂载/起服务、最后才触发”；打包后用 pstore/dmesg 验证 `firmware: loading 'modem.mdt'` 出现在 modem trigger 之后 |
| R2 | `/vendor` 被 TWRP fstab 映射到 cust 分区 | `/vendor/rfs/...` 树错乱 → tftp_server 映射失效 | 不让 TWRP 挂 /vendor；脚本检测到已挂会 umount 并 `ln -s /system/vendor /vendor` |
| R3 | `/data` 是 FBE，TWRP 未必能挂 | cnss-daemon 写 `wlfw_cal_*` 失败 | 脚本用 **tmpfs 顶替 /data**（只做缓存，重启即失，会重下） |
| R4 | vendor 二进制需要 `/system/bin/linker64` + system lib64；不挂 /system 就跑不起来 | tftp/cnss 全起不来 | 挂 stock `/system`（推荐）；或把 §5.3 的 ~3.2 MB 库打进 ramdisk |
| R5 | SELinux：TWRP 用 `u:r:recovery:s0`/permissive 上下文运行 stock vendor 二进制 | 可能被 domain 规则拦（打开 `/firmware`、QMI socket 等） | TWRP 默认 permissive（`androidboot.selinux=permissive`）；脚本可用 `setenforce 0`（若可用）并记录 `getenforce` |
| R6 | recovery 分区体积（64 MB；TWRP ramdisk 已 ~57 MB cpio、kernel 16.7 MB） | 加库/固件可能超限 | 固件不打包（挂分区）；库优先挂 /system；`tools/inject-netrec.py` 会校验镜像大小（R4） |
| R7 | modem 崩（SSR）或 `crash_count` 增长 | WLAN 掉线 | `crash_count` 观察；避免反复 `cat state` 造成引用抖动；必要时重启 |
| R8 | `pd-mapper`/`pm-service` 在 recovery 里起不来（binder/qrtr 依赖） | 🟡 若本机 modem 上电真的依赖 pm-service 投票，则 modem 不起来 | 主方案不依赖它们（内核 probe 触发）；若实测必须，则在 init rc 里加 servicemanager/hwservicemanager 服务并启动 pm-service |
| R9 | 误操作刷写（recovery 分区） | 变砖风险（本机 USB 坏，只能靠 Android root dd 回滚） | 见 `docs/flash-rollback.md` / `tools/flash-recovery.sh`（R5）；始终保留原 recovery 备份可回写 |

---

## 10. 退路：modem 在 recovery 起不来时怎么办

### 10.1 首选退路：不依赖 recovery 的网络，回到「Android 内临时 root + 无线 adb」

本项目的真实目标是「无 USB 也能传文件/刷机」。netrec 只是手段之一；若 modem/WLAN 在 recovery 里拉不起来，**直接放弃 netrec 的 WLAN**，改用已在 Android 里跑通的路径：

1. stock Android 开机（modem 必然起来，因为 Android 的 init 会挂 `/firmware`，机制已明）。
2. 用 CVE-2019-2215 exploit 拿临时 root + 无线 adb（`/data/local/tmp/exploit1 0 "cmd"`，见 `ailookme.md`；per-process root + SELinux permissive）。
3. 在 Android 里 **dd 刷写/备份/回收**：`dd if=/sdcard/netrec.img of=/dev/block/bootdevice/by-name/recovery bs=4096`，或反向回写原始 recovery；文件传输用 adb push/pull（无线 adb）或 Termux `scp`。
   - 已有脚本：`tools/flash-recovery.sh`（默认 dry-run）、`tools/recover-orig.sh`、`tools/verify-recovery.sh`（R5），流程/风险见 `docs/flash-rollback.md`。
4. 要「刷 ROM / 改分区」：同样在 Android root 下 `dd` 对应分区（system/boot/vendor），或用 TWRP 仅作 **本地** recovery（进 TWRP 后先插 OTG U 盘——但本机无 USB，不可行）⇒ 实际上 Android 内 dd 是唯一稳的刷写途径。

### 10.2 次选：让 netrec 至少能「离线可用」

即使 WLAN 不通，netrec 仍可提供：TWRP 的文件管理/分区备份到 `/cache`（64MB recovery 侧重启后 `/cache` 还在）、`/data` 可读（若 TWRP 能解 FBE）等。可用「Android 侧先把要刷的镜像放进 `/cache`，再重启进 recovery 由 TWRP/脚本 dd」的接力方式，绕开 recovery 网络。

### 10.3 其它技术路线（成本高，仅记录）

- 用官方 TWRP 内核（自编 `4.4.78-perf+`）+ 自编 `qca_cld3_wlan.ko`（改 `MODULE_SIG_FORCE`、LOCALVERSION、vermagic）——R1 已评估，工作量大、ABI/签名风险高。
- 在 stock 内核上加 kernel cmdline `firmware_class.path=/firmware/image` + init 早挂载——**这其实就是主方案的一部分**，可进一步增强成功率为「直接路径成功，连 uevent 都不依赖」。
- 把 `wlanmdsp.mbn` 等塞进 ramdisk 并用 `firmware_class.path` 指向 ramdisk 内目录——体积 3.4MB+，且 modem 走 RFS/TFTP 仍需要 tftp_server + /vendor 树，**省不掉服务**，不推荐。

---

## 11. 上机验证清单（netrec 首次启动时按序做）

```sh
# 1) 触发与固件加载是否按预期发生（最关键，顺序要对：trigger 在前、firmware loading 在后）
dmesg | grep -iE "Changing subsys fw_name to modem|firmware: loading|firmware: could not find|Direct firmware load|mba|msadp|modem.mdt|Brought out of reset" | head -40
#    期望看到: Changing subsys fw_name to modem → firmware: loading 'modem.mdt' → ... → Brought out of reset
#    若 firmware: could not find 出现在 trigger 之前/同时 → init 里 /firmware 挂太晚（§4.1）

# 2) modem 状态
cat /sys/bus/msm_subsys/devices/modem/state
ls /sys/bus/msm_subsys/devices/

# 3) 挂载/映射
cat /proc/mounts | grep -E " /(firmware|system|vendor|persist|data) "
ls -l /vendor/rfs/msm/mpss/readonly/firmware     # 必须 -> /firmware
cat /persist/rfs/shared/server_info.txt           # 必须 TFTP_SERVER.1.0

# 4) 跑脚本（完整流程）
/sbin/sh /sbin/modem-up.sh

# 5) 服务与 WLAN
ps | grep -E "tftp_server|rmt_storage|cnss-daemon"
insmod /vendor/lib/modules/qca_cld3_wlan.ko      # R3 的脚本会做
ls -l /dev/wlan; ls /sys/class/net
# 后续 wpa_supplicant / adbd tcp 见 docs/wifi-loading.md
```

---

## 12. 与其它任务的衔接

- **R1**（`docs/wifi-stack.md`）：modem 链、tftp_server 存在性、BDF 由 cnss-daemon 下发、固件在 modem 分区——本文件在其上把「谁触发 PIL / tftp 怎么映射 / recovery 要补什么」闭环。
- **R3**（`docs/wifi-loading.md` / `tools/wifi-load-recovery.sh`）：`insmod qca_cld3_wlan.ko`、`WCNSS_qcom_cfg.ini`、`wpa_supplicant`、IP/adbd —— 本文件是它的**前置**（modem 不在线，R3 全部无效）。
- **R4**（`docs/build-pipeline.md` / `tools/inject-netrec.py`）：把 §4.1 的 init.rc 补丁与 `tools/modem-up.sh` 注入 ramdisk；注意 `/vendor` 不要被 TWRP fstab 的 cust 映射污染。
- **R5**（`docs/flash-rollback.md`）：netrec 失败时的回滚与 Android 内 dd 刷写退路（§10.1）。

---

## 13. 引用

本机证据（静态）：`mi6/Image` + `mi6/Image.kallsyms`（反汇编）；`$HOME/mi6-backup/partitions/{system,persist,modem,recovery}.img`；`artifacts/unpack_twrp/rd/`。
本机证据（动态）：`mi6-netrec/artifacts/pstore-console.txt`（`console-ramoops-0` 文本，上一次正常开机完整早期日志，**§2.4 的全部时间线来源**）；`artifacts/recon4.txt`（当前 boot 运行期 dmesg）。
原始取证记录见 `mi6-netrec/recon/r6-notes.md`（含每条命令与命中地址）。

公开资料：
- DEF CON 27：*Exploiting Qualcomm WLAN and Modem Over The Air*（PIL 在 Linux 内核加载 MBA/modem images、可随时 restart modem）— [slides](https://media.defcon.org/DEF%20CON%2027/DEF%20CON%2027%20presentations/DEFCON-27-Xiling-Gong-Peter-Pi-Exploiting-Qualcomm-WLAN-and-Modem-Over-The-Air.pdf)
- AOSP `firmware_handler.cpp`（`/dev/.booting` → `IsBooting()`、搜索路径）— [源码](https://android.googlesource.com/platform/system/core/+/9949ec5f5672a839937ed08dfc338494418cdb03/init/firmware_handler.cpp)
- AOSP init.rc：把 `unlink("/dev/.booting")` 移到 `firmware_mounts_complete`（等固件分区挂完）— [commit](https://android.googlesource.com/platform/system/core/+/80c7a5e8a861de42ddade15704f1785953cee345%5e%21/rootdir/init.rc)
- bootable/recovery init.rc 同步该机制（recovery 场景）— [commit](https://android.googlesource.com/platform/bootable/recovery/+/9eb8c8b%5e%21)
- CAF `ipc_router_smd_xprt.c`：`msm_ipc_router_smd_remote_probe()` 在 probe 时拉起远端子系统 — [源码](https://android.git.googlesource.com/kernel/msm/+/bd91122223fd4cf1f5bbda7d03b488f4292c38a3/drivers/soc/qcom/ipc_router_smd_xprt.c)（另见 SMD XPRT probe 延迟处理提交 [commit](https://gitlab.e.foundation/e/devices/samsung/android_kernel_samsung_msm8916/-/commit/1d3598c2723273732d31b550a763044eb1c72576)）
- CAF `peripheral-loader.c`：`pil_boot()` 读 `%s.mdt` 并加载段 — [源码](https://android.git.googlesource.com/kernel/msm/+/bd91122223fd4cf1f5bbda7d03b488f4292c38a3/arch/arm/mach-msm/peripheral-loader.c)
- CAF `pil-msa.c`：`pil_mss_reset_load_mba()` 先 `mba.mbn`、再 `msadp`（DP data pointer）— [源码](https://android.googlesource.com/kernel/msm/+/android-7.1.0_r0.2/drivers/soc/qcom/pil-msa.c)
- CAF `subsystem_restart.c`：`enum subsys_state { SUBSYS_OFFLINING, SUBSYS_OFFLINE, SUBSYS_ONLINE }` 与 sysfs state 字符串 — [源码](https://android.googlesource.com/kernel/msm/+/69b8f7e6279713b127bbf51a0ac7cf8d1bd2bf88/drivers/soc/qcom/subsystem_restart.c)
- Pixel/marlin 提交：「Peripheral manager is used to boot up the subsystems」— [commit](https://android.googlesource.com/device/google/marlin/+/73e5ce850b550ad970da87b08fa1b9ab45324986%5e%21)
- msm8998 mainline WLAN 先决条件（MSS 必须运行；需 pd-mapper/rmtfs/tqftpserv）— [postmarketOS wiki](https://wiki.postmarketos.org/wiki/Qualcomm_Snapdragon_835_(MSM8998)#WLAN)、[LKML 讨论](https://lore-kernel.gnuweeb.org/linux-wireless/49bcc88d-2562-40c9-81f6-64a48deb2066@freebox.fr/t.atom)
- `tqftpserv`（QRTR 上的 TFTP 服务端，`/readonly/firmware/image/` 映射语义）— [translate.c](https://raw.githubusercontent.com/SirSireesh/tqftpserv/main/translate.c)、[包说明](https://packages.altlinux.org/en/sisyphus/srpms/tqftpserv/3383010571902904906)
- PerMgrSrv“vote for modem” 实机 logcat — [例 1](https://haagch.frickel.club/files/logcat.txt)、[例 2](https://drive.google.com/file/d/1-UGUHDx0tu7fNznrYu3M-xueRvyKHYEZ/view)
- OPPO 专利 CN108770042B（系统起不来时启动 WLAN 最小子系统：hwservicemanager + tftp_server + cnss-daemon + insmod + wpa_supplicant）— [Google Patents](https://patents.google.com/patent/CN108770042B/en)
