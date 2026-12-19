# mi6-netrec — 小米6（sagit）无 USB 网络 recovery

[English](README.md) | **简体中文**

> 给 **USB 数据口彻底损坏**的小米6 做一套「不接电脑 USB 也能刷机/救援」的 recovery：
> 开机自建 Wi-Fi + SSH + 触屏 GUI（R32 另加 PC Web 控制台），用户态完全跑在内存里，从 recovery
> 里就能收日志、传镜像、dd 写分区、回滚分区。

本仓库是 R20 的 **sanitized 公开导出**，共三个 commit、无旧历史：initial `2849c68` = 源仓库 `bb7aa6e`（R18 状态）；第二个 commit `2318c55` 叠加源仓库 `af3a85a`
（**R19：每次启动随机 6 位 SSH 登录码 + 并行会话 + `ssh-parallel.sh`**）；第三个 commit 加入本双语 README（与 `DESCRIPTION.txt`）。
**2026-12-17 审阅修复**为之后的提交：三个 `docs:` 提交（`9472dfd`、`0d2feb4`、`08747f6`）、源码同步提交 `7db0159` 与回填提交 `ef37f59`。
**R27/R28 Wi-Fi 恢复加固与 GUI 修复**（源提交 `30de8bf`、`74ee457`）同步在 **`8e01c2b`**（25 个文件：21 修改 + 4 个新 fixture）。
**R30**（源 `d587983` R30 修复 + `cc56846` GUI 二进制/文档元数据）的固件安全监督/profile/重启加固与测试同步在 **`422291b`**，
随后由 R29/R30 文档/README/AUDIT 提交更新文档。**R32 GUI v3**（源 `c38a527`：设备端 LVGL GUI
重写 + `netrec-web` Web 控制台 + ctl/锁/init/NTP/tmpfs/分区修复）同步在 **`R32_SYNC_SHA`**（42 个新文件 +
40 个修改的代码/脚本 + 文档），随后是本 docs/README/AUDIT 更新与回填 SHA 的跟进提交。当前状态：
**13 个 commit / 232 个文件**——逐条清单见 [§10](#10-2026-12-17-审阅修复记录) 与 [AUDIT.md](AUDIT.md)
（commit/文件数）。
仓库**不含** recovery 镜像成品、设备备份/分区表/dump、第三方二进制、R32 截图、密钥、日志与本地路径；
移除清单与复查方法见 [AUDIT.md](AUDIT.md)。

---

## 1. 背景

- 设备：Xiaomi Mi 6（`sagit` / MSM8998 / Snapdragon 835），MIUI 10.3.1.0 / Android 8.0，
  内核 `4.4.78-perf-g075c3f9`，BL 已解锁；recovery 分区 64 MiB。
- **USB 数据口硬件损坏**：Android 和 recovery 下 adb/fastboot 都无法枚举（实测），
  也没有 SD 卡槽。常规的「fastboot flash / recovery adb push」路线全部不可用。
- 可用的救命通道只有两条：Android 系统内的 **Wi-Fi adb**（`persist.adb.tcp.port=5555`，
  配合 CVE-2019-2215 临时 root 做只读/写分区操作），以及本文这套
  **自带网络能力的 recovery**。
- 项目的目标：把 recovery 变成一台「能自己上网的维护机」——开机后连 Wi-Fi、起 SSH、
  显示触屏 GUI，然后远程完成传文件、校验、刷写、回滚。

> CVE-2019-2215 仅用于**自有设备**的现场调试；仓库不包含 exploit 二进制或可直接
> 复用的利用代码，只保留流程文档与脚本中的调用接口。请遵守所在地法律与授权边界。

## 2. 两条技术路线

| 路线 | 做法 | 状态 |
|---|---|---|
| **Hybrid**（已归档） | stock 4.4.78 内核 + TWRP 3.7.0 ramdisk，把 WLAN 驱动/固件/wpa_supplicant 注入 ramdisk | 能启动到 recovery、modem/PIL 能拉起，但 recovery 内 WLFW 链路未跑通，最终被 Nura 路线替代（过程见 [docs/recovery-integration.md](docs/recovery-integration.md)、[docs/diagnosis-v6.md](docs/diagnosis-v6.md)） |
| **Nura mainline recovery**（当前） | pmOS/Nura 6.0 mainline 内核 + 自建最小 Alpine initramfs：busybox + 269 个内核模块 + wpa_supplicant/iw + dropbear + qrtr/rmtfs/tqftpserv/pd-mapper + 触屏 GUI；modem 固件运行时从 stock `modem` 分区就地加载，不进镜像 | ✅ 构建可复现、结构静态校验通过、**真机已启动并联网/SSH/GUI**（详见下文与 [docs/nura-recovery.md](docs/nura-recovery.md)） |

Nura 路线镜像约 17 MiB（firmware-free），远小于 64 MiB 的 recovery 槽；启动后：
modem 6.4 s running → ath10k 8.2 s probe → 13 s 关联 Wi-Fi → 14 s 网络在线
（静态 IP + 默认路由）→ dropbear 监听 22/2222（root 公钥登录 + 每次启动随机 6 位码）→ 触屏 GUI
（1080×1920，自动解绑 fbcon）→ Web 控制台 8080（R32；静态资源在 initramfs）→ 240 s
（`NETREC_TIMEOUT=240`）内未联网则看门狗自动清 BCB 回 Android。R32 把 `/images` 挂为 4 GiB tmpfs，
并在联网后后台 best-effort 同步 NTP 时间（主内核无 RTC）。

**Wi-Fi 连接模型（R27/R28/R30，2026-12-17）。** 真机测试表明，ath10k/WCN3990 固件在运行中切换 Wi-Fi 时会
**崩溃**：重启 `wpa_supplicant`、动态 `wpa_cli add_network/select_network` 或 `ip link set wlan0 down`
会产生 `ath10k_snoc: firmware crashed!` 和 WMI `-108`，之后网络不可恢复。因此 R28/R30 在运行中绝不切网或重启
活着的 supplicant：`wifi-connect` 对**相同 SSID** 立即返回成功；**不同 SSID** 先校验输入（SSID/PSK 含
CR/LF/控制字符分别拒绝为 `bad-ssid`/`bad-psk`），把新 profile 暂存为 0600 文件，写 misc `boot-recovery` BCB，
成功后才覆盖 `/cache/nura-wifi.conf`，再 `sync` + `reboot -f` 并返回 `wifi-connect|ok|reboot=1`（BCB 写失败保留
旧 profile；`reboot -f` 失败返回 `error=reboot-failed` 且 `state=failed`）。`wifi-disconnect` 先写 BCB，成功后
再删 profile/flush IPv4，并重启回默认配置。下次 recovery 启动按 saved profile **只关联一次**。`/init` 监督使用
真实在线判定（`wlan0 associated + 可用 IPv4 + sshd`，或 `ONLINE` 标记），flush 残留 IPv4；60 s（墙钟 elapsed）
重试时，活着的 supplicant 只做 `reassociate`（不存在才按默认配置启动一次；**绝不** enable/select/terminate/
kill/restart），180 s 清 misc BCB + `reboot -f` 回 Android（240 s boot watchdog 仍为第二道安全网）。坏 saved
profile 先隔离为 `.bad`，写 `boot-recovery` BCB 并重启，下次开机无 saved profile 时只按默认配置关联一次；若
BCB 写入或重启失败，不碰 supplicant，继续 180 s 回退。`netrec_misc_dev()` 用 sed/白名单解析 `/run/netrec.devs`
（不再 `source`），所有候选（含 fallback）都校验 4 MiB。最新构建镜像产物（源 `cc56846`，2026-12-17）为
**17,960,960 B，md5 `8d84dabb7c0789837a1e0135907b5e08`**，sha256
`6d096bddd0271216fc96e1ca69120f61be2f59c517850a384b4f5f2b78018c68`；内嵌 R28/R30 GUI 二进制
（**2,022,560 B，md5 `af1c4591b7f5141ee3d2b894c7c58f19`**，含 `reboot=1` + `state=connecting` 处理）。
镜像与 GUI 二进制均不提交到公开仓库。详见 [docs/wifi-gui.md](docs/wifi-gui.md) §10 与
[docs/nura-recovery.md](docs/nura-recovery.md) §13。

## 2.1 GUI v3 与 Web 控制台（R32，2026-12-19）

- **设备端触屏 GUI（LVGL 8.3，1080×1920）**：Win10/8.1 扁平 Metro 风格；深色默认/浅色可切、中文默认/
  English 可切；首页（SSH 命令、6 位连接码、Web URL、状态瓦片、4 个任务磁贴、重启 Android）+ 4 个二级页：
  连接与传输 / 镜像与刷写 / 备份与恢复 / 系统与设置。所有可点击控件 ≥ 88×88 px（host probe 遍历 37 个
  场景 575 个可交互对象，0 违规）；无 ADB 入口、不显示固定机型名。主题/语言持久化到
  `/cache/netrec-ui.conf`（`ui-prefs`/`ui-prefs-set`）。
- **PC Web 控制台（`tools/nura/netrec-web/`，端口 8080）**：C11/POSIX 静态 HTTP 服务 + 同源页面
  （1440×900 布局，1024×768 可用）：登录（6 位连接码与 SSH 密码相同、每启动随机；HttpOnly
  SameSite=Strict cookie，30 分钟空闲过期，同 IP 连续 5 次失败冷却 30 秒）、概览、连接与传输（Wi-Fi
  扫描/连接/断开 + PC 传输）、镜像与刷写、备份与恢复、日志与诊断、设置。统一错误体；锁忙返回 HTTP 423
  + lock 对象；`/api/status.partitions` 暴露真实分区容量。
- **共享 ctl 与操作锁**：GUI、Web 与命令行都调用同一个 `tools/nura/gui-netrec-ctl.sh`（镜像内与
  `gui/scripts/netrec-ctl.sh` 逐字节一致）；`lock.d`/`lock.info` 保证同一时刻只有一个
  `flash`/`backup`/`backup-stream`/`restore`。设备端操作时 Web 进入锁定视图；Web 操作时设备端顶栏状态
  胶囊在任意页面显示占用方/提示。
- **安全默认**：目标白名单仅 `boot`/`recovery`/`system`；正式刷写/恢复需 `confirm=1`，`system` 另需
  `danger_ack=1`（勾选风险 + 长按 2 秒）；写入后从目标分区回读并比对 md5（不一致 `verify-failed`）；
  `system` 备份仅允许直接保存到电脑（`stream-only`）；`boot`/`recovery` 正式刷写前默认快照旧分区；
  boot/recovery 镜像须通过 Android bootimg 头校验。
- **真实容量与时钟**：`/cache` 仅 256 MiB；`/init` 在 `/images` 挂载 4 GiB tmpfs（RAM，重启清空）；
  真实 boot/recovery 分区 64 MiB、system 5 GiB（按 sysfs `PARTNAME` 动态解析，LUN 字母变化不影响）；
  联网后后台 NTP 同步时间。
- **Wi-Fi（R30 规则不变 + Web 交互）**：同 SSID 立即成功；不同 SSID 或断开 = 保存 profile + misc
  `boot-recovery` BCB + 重启恢复。Web 端在**发请求之前**先显示“正在重启设备…”遮罩，设备回来后自动跳
  登录页；不 kill/restart 活 supplicant、不动态切网。
- **构建/init**：镜像构建另需 `tools/nura/netrec-web-aarch64`（或 `NETREC_WEB_BIN`）、
  `tools/nura/netrec-web/static/`（或 `NETREC_WEB_STATIC_DIR`）、`tools/nura/netrec-gui`（或
  `NETREC_GUI_BIN`）；`/init` 在 `stage 9` 启动并守护 Web 服务，不阻塞 R30 的 60 s/180 s 监督与
  240 s watchdog；构建报告新增 `web` 区块。
- **最新 R32 镜像产物（已构建，未提交/未发布）**：`18,817,024 B`，version `r32-gui-v3`，md5
  `c5a5e36a0a942758188445a78ce13dbc`，sha256
  `fa737144d1c7a094bf7f06015105fd798c18d7865e8c17d660121e1a349210ec`；内嵌 GUI `2,891,432 B`
  （md5 `66370ae7e3b42f32d8d0750329ad0d1e`）与 `netrec-web` `1,046,112 B`（md5
  `9f9d22bc489cf8f0ba66910984f6e415`）。公开仓库不包含镜像、aarch64 二进制、实现截图与 `recon/`。
- **host 测试计数（R32）**：ctl-v3 433、ctl-flash 71、ctl-misc 26、wifi 33、ssh 16+1 skipped（有镜像
  busybox 时 17/17）、runtime 23（隔离会话）、build-script 8、netrec-web 352；GUI launcher 37、probe
  171 PASS（575 目标 0 违规）、shell-probe 293 PASS/ok、ctl-test 26+71（GUI host 构建需
  `fetch-vendor.sh` + SDL2）；镜像 `selftest-host.sh` 53/53、`verify-recovery.sh --skip-device`
  PASS=14 FAIL=0 SKIP=1。
- 详见 [docs/gui-v3.md](docs/gui-v3.md)、[gui/README.md](gui/README.md)、
  [tools/nura/netrec-web/README.md](tools/nura/netrec-web/README.md)。

## 3. 当前状态（R20 导出：R18 `bb7aa6e` + R19 `af3a85a`，2026-12-13；2026-12-17 审阅修复与 R27/R28/R30 同步；R32 GUI v3 2026-12-19）

| 项 | 状态 |
|---|---|
| recovery 镜像构建 | ✅ `tools/build-nura-recovery.sh` 可复现（固定 mtime + `gzip -9n`，连续两次构建 md5 一致） |
| 静态自检 | ✅ bootimg 重解析、kernel/DTB round-trip、ramdisk gzip+cpio 重解、ELF 依赖 0 缺失、镜像 < 分区且余量 > 2 MiB；主机套件：`test-ctl-v3.sh` **433**、`test-ctl-flash.sh` **71**、`test-ctl-misc.sh` **26**、`test-wifi.sh` **33/33**、`test-runtime.sh` **23/23**（隔离运行）、`test-ssh.sh` **16 passed + 1 skipped**（有 busybox 时 17/17）、`test-build-script.sh` **8/8**、`build-nura-recovery.sh --selftest` 12/12、`netrec-web/tests/test-web.sh` **352**、`remote/selftest.sh` 72/72；`selftest-host.sh` 在 R32 镜像上 **53/53**；`VERIFY_PROFILE=nura verify-recovery.sh --skip-device --image <image>` = **PASS=14 WARN=0 FAIL=0 SKIP=1**（需原始备份满足 `backup-exists`） |
| 真机启动 | ✅ Nura recovery 在 recovery 槽真实启动；fbcon 自动解绑、触屏（Synaptics S3330）可用 |
| 网络 | ✅ 开机 Wi-Fi 关联成功（内置开放 SSID 或 saved profile）、静态 IP 在线、默认路由/DNS 正常；**R28/R30 连接模型**：同 SSID → 立即 ok（不扫描/不改 supplicant/不重启）；不同 SSID → 校验输入（拒绝控制字符）+ 暂存 profile + misc `boot-recovery` + 提交 profile + `reboot -f`，下次启动只关联一次（home SSID 静态 `.240`，其它 AP DHCP→静态）。**新镜像 `8d84dabb…`（源 `cc56846`）已真机验证**：同 SSID 立即成功、2.4G↔5G 保存 profile + 重启（`.240`/ONLINE、无固件崩溃）、`wifi-disconnect`、坏 profile `.bad` + BCB + 重启 → 默认配置关联一次；旧镜像 `7a468df2…` 与新镜像 180 s 回退均验证 |
| Wi-Fi 监督（R27/R28/R30） | ✅ 真实在线判定（`wlan0 associated + 可用 IPv4 + sshd`，或 `ONLINE` 标记）；未关联但残留 IPv4 会 flush；60 s 重试用墙钟 elapsed，活着的 supplicant 只 `reassociate`（不存在则按默认配置启动一次；**绝不** enable/select/terminate/kill/restart）；坏 saved profile → `.bad` 隔离 + BCB + 重启 → 下次开机默认配置只关联一次（不原地重启 supplicant）；180 s 清 BCB + `reboot -f` 回 Android（新镜像实测约 237 s）；240 s boot watchdog 兜底；host 单测 `test-runtime.sh` 23/23 |
| SSH | ✅ dropbear 22/2222，root 公钥免密；可远程收日志、截图、传文件（真机验证） |
| SSH 6 位码 / 并行会话（R19） | ✅ 每次启动随机 6 位登录码（随机 salt 写 `/etc/shadow`，仅本次启动有效），公钥/密码双通道；dropbear fork-per-connection 支持并行会话，`tools/remote/ssh-parallel.sh` 多目标并发；host 单测 `test-ssh.sh`（17 个用例；缺依赖的用例记 `SKIP` 不计 PASS——镜像 busybox + openssl 齐全时 17/17，无 qemu 时 16 PASS + 1 SKIP）、`test-ssh-parallel.sh` 13/13，qemu 内镜像 dropbear 密码认证 E2E 通过 |
| GUI | ✅ **R32 GUI v3 重写**（LVGL 8.3，1080×1920 扁平 Metro，首页 + 4 二级页，深/浅色，中/英，触控目标 ≥88×88 审计 575 目标 0 违规，无 ADB，ctl v3 异步后端，真实分区容量）；host 测试 launcher **37/37**、`probe` **171 PASS / 0 FAIL**、`shell-probe` **293 PASS/ok**、`ctl-test` **26 + 71**；R32 GUI 二进制 2,891,432 B / md5 `66370ae7e3b42f32d8d0750329ad0d1e`（不提交）。此前 R18–R30 Android 10 5-tab GUI（launcher 37/37、`probe` 30 PASS、`shell-probe` 226 项、P2-1/P2-7）保留为 [docs/gui-design.md](docs/gui-design.md) 历史 |
| Web 控制台（R32） | ✅ `netrec-web`（8080，C11/POSIX，同源静态页 + HTTP API，HttpOnly PIN cookie，锁/423，上传 cache/ram，流式备份一次性 token，日志/dmesg 脱敏）；host `test-web.sh` **352 passed**；真机验证上传、刷写、5 GiB system 流式备份、恢复、日志、设置、锁、1024 布局、Wi-Fi 重启遮罩与自动重登 |
| 回滚安全网 | ✅ `/init` 监督 180 s 未联网自动清 misc BCB + `reboot -f` 回 Android（R27/R28；旧镜像 `7a468df2…` 与新镜像均验证，新镜像实测约 237 s），镜像内看门狗 240 s（`NETREC_TIMEOUT=240`）兜底；在线 = `ONLINE` 标记或 wlan0 associated + 可用 IPv4 + sshd；`tools/flash-recovery.sh`/`tools/remote/flash-partition.sh` 默认 dry-run，需 `--execute` 且写前要求原分区备份 + 回读校验；`tools/verify-recovery.sh` 为只读校验（无 `--execute`），支持 `VERIFY_PROFILE=nura`（R27；host-only PASS=14 WARN=0 FAIL=0 SKIP=1） |
| 远程刷机端到端 | 🟡 `tools/remote/**` 已就绪（传文件/校验/分区发现/回读/自动回滚，R24 审阅修复后离线自测 72 用例：`--dry-run` 互斥、回滚源截断校验、流式 dd 失败传播、dd 输出 fixture、覆盖冲突拒绝），真实 ROM 全流程刷写在快照时尚未执行 |
| GUI v3 / Web 真机联调（R32） | ✅ 最终 R32 镜像真机验证：Web 全流程 + GUI 真实 fb 截图 + GUI/Web 锁同步 + Wi-Fi 2.4G↔5G 重启切换 + 坏 profile 隔离 + 3 GiB RAM 上传 + system 流式备份；真实写入仅 recovery 分区（boot/system 验证门控、试运行、取消与互斥） |

> 说明：R19 的 6 位码是**临时便利凭据**（仅局域网、空间 1e6、无速率限制、每次启动即换）；
> 公钥仍是强通道。R23 起构建期**不再写任何固定兜底密码**（`/etc/shadow` 直接写 `root:*`），
> 启动时由 `netrec-ssh.sh` 写入当次随机码的 hash；不提供 `--pubkey` 时仅能靠当次 6 位码登录。
> 设计细节与主机侧登录用法见 [docs/ssh-auth.md](docs/ssh-auth.md)。

## 4. 构建前置（全部自备，仓库不附带任何第三方二进制/镜像）

### 4.1 Nura recovery 镜像

`tools/build-nura-recovery.sh` 需要用户自备以下构建输入（缓存在 `--src` 目录，
例如 `$HOME/mi6-src`，不入 git）：

| 输入 | 说明 |
|---|---|
| `linux-postmarketos-qcom-msm8998-6.0-r3.apk` | Nura（原 postmarketOS）v26.06 aarch64，含 sagit 内核/DTB/模块 |
| `firmware-xiaomi-sagit-1-r2.apk` | Nura 固件包，取 `mba.mbn`、`wlanmdsp.mbn`、`modemuw.jsn`、ath10k board/api 小文件 |
| `pd-mapper-1.1-r0.apk`、`qcom-diag-0_git20250324-r1.apk`、`apk.static` | 用户态 modem/QRTR 工具链与 apk 静态解析器 |
| Alpine v3.24 仓库（main/community） | busybox-static、kmod、e2fsprogs、dosfstools、wpa_supplicant、iw、dropbear、qrtr、rmtfs、tqftpserv 等 |
| **（推荐）设备原始备份** | stock `recovery.img` / `boot.img` 用于刷前基线校验与回滚；stock `modem.img` 用于 split 固件审计（可选 `--modem-img`）与运行时固件 staging |

宿主工具：构建预检必需 `python3`、`tar`、`gzip`、`cpio`、`find`、`sort`、`xz`、
`kmod`（`depmod`）、`qemu-aarch64-static`；输入未缓存需自动下载时用 `curl`；`git`（构建报告的版本/dirty 元数据，缺失也可构建）、`ssh-keygen`（公钥指纹）、`7z`（仅 `--modem-img`）为可选；构建期不再需要计算密码 hash（R23：`/etc/shadow` 写 `root:*`）；另假定标准 coreutils（`md5sum`/`sha256sum`/`stat`/`awk`/`sed`）。**不需要 root、不需要 pmbootstrap、不需要联网以外的特权**。

用法（纯主机，不碰手机）：

```sh
./tools/build-nura-recovery.sh --src ~/mi6-src          # 默认 $SRC=$HOME/mi6-src
# 常用选项：
#   --out DIR            输出目录（默认 artifacts/nura/）
#   --work DIR           工作目录（默认 <src>/r13/build；解析 --src 后再派生）
#   --cache DIR          缓存目录（默认 <src>/r13/cache；解析 --src 后再派生）
#   --pubkey FILE        写入镜像 authorized_keys 的 SSH 公钥（可选）
#   --modem-img FILE     额外跑 stock modem split 固件审计
#   --rebuild-rootfs     丢弃缓存重装 Alpine 用户态
#   --no-reproducible    关闭逐字节可复现
#   --selftest           只跑构建脚本 host 自检（不构建镜像）
# 环境变量：
#   NETREC_GUI_BIN=FILE        指定 aarch64 netrec-gui 二进制（默认 tools/nura/netrec-gui；
#                              干净公开 clone 不含二进制，可先 gui/build.sh aarch64 再拷入，
#                              或直接指向构建产物）
#   NETREC_WEB_BIN=FILE        aarch64 netrec-web 二进制（默认 tools/nura/netrec-web-aarch64；
#                              make -C tools/nura/netrec-web TARGET=aarch64 构建）
#   NETREC_WEB_STATIC_DIR=DIR  静态前端目录（默认 tools/nura/netrec-web/static）
```

输出 `artifacts/nura/netrec-nura.img` 与 `.md5/.sha256/.info.txt/.build.json/...`；
这些产物都不入 git（`.gitignore` 已排除）。

### 4.2 触屏 GUI（host / aarch64 交叉编译）与 Web 控制台

```sh
cd gui
./tools/fetch-vendor.sh      # 首次：拉 LVGL 8.3.11、lv_font_conv、Noto CJK 字体、
                             # Material Icons、Alpine aarch64 sysroot、lld（不入 git）
./build.sh host              # -> bin/netrec-gui-host（gcc + SDL2）
./build.sh shots             # R32 37 场景 + 2 拼图（可选；不提交）
./build.sh aarch64           # -> bin/netrec-gui-aarch64（clang + 静态 musl）
./build.sh test              # launcher 触摸检测测试（37 用例）
./build.sh probe             # UI 点击链路 + 触控目标审计（171 PASS，575 目标 ≥88）
./build.sh shell-probe       # backend_shell Wi-Fi/flash + 协议测试（293 PASS/ok）
./build.sh ctl-test          # ctl misc 26 + flash 71（含 fixture 校验）

# Web 控制台 host 构建/测试
make -C ../tools/nura/netrec-web TARGET=host
sh ../tools/nura/netrec-web/tests/test-web.sh   # 352 passed
```

- host 依赖：`gcc`、`pkg-config`、SDL2 开发包；Web 控制台仅需 `gcc`/`make`（无第三方库）。
- aarch64 依赖：`clang` + Alpine v3.24 musl sysroot（`fetch-vendor.sh` 下载）。
- R32 aarch64 GUI 二进制 2,891,432 B（md5 `66370ae7e3b42f32d8d0750329ad0d1e`）；`netrec-web`
  1,046,112 B（md5 `9f9d22bc489cf8f0ba66910984f6e415`）。拷到 `tools/nura/netrec-gui` /
  `tools/nura/netrec-web-aarch64`，或用 `NETREC_GUI_BIN` / `NETREC_WEB_BIN` 指向它。公开仓库不
  跟踪二进制与 R32 镜像（18,817,024 B，md5 `c5a5e36a0a942758188445a78ce13dbc`）；R32 镜像已内嵌
  上述两个二进制。此前 R28/R30 GUI 二进制为 2,022,560 B / md5
  `af1c4591b7f5141ee3d2b894c7c58f19`。
- 字体：`gui/src/font/*.c` 是 12 个由 `gui/tools/gen-fonts.sh` 从 Noto Sans CJK / Material Icons
  生成的 C 数组（约 9.7 MB，已提交；R32 非 ASCII UI 字符子集 388 + 图标 39；许可证见
  [gui/src/font/README.md](gui/src/font/README.md)）；UI 文案变更后用 `gen-fonts.sh` 重新生成即可。

### 4.3 刷写前置

- 手机在 Android、Wi-Fi adb 在线，且已有**全分区备份**（至少 `recovery`/`boot`）；
- 或用已启动的 Nura recovery 的 SSH 通道；
- `tools/flash-recovery.sh`、`tools/recover-orig.sh`、`tools/remote/flash-partition.sh`
  **默认 dry-run**，只有显式 `--execute`（+ 确认 / `--yes`）才写 `recovery` 分区；
  `tools/remote/flash-partition.sh` 也接受显式 `--dry-run`（等价默认），与 `--execute`
  同时给出则按用法错误拒绝（退出码 2）。
- `tools/verify-recovery.sh` 是**纯只读**校验工具：没有 `--execute` 开关，不会向任何分区写入。

## 5. 快速开始（纯主机，不触碰手机）

```sh
# 0) 概览
git ls-files | wc -l

# 1) 构建 recovery 镜像（需自备 4.1 的输入；先跑静态自检，不刷机）
./tools/build-nura-recovery.sh --src ~/mi6-src
VERIFY_PROFILE=nura ./tools/verify-recovery.sh --skip-device --image artifacts/nura/netrec-nura.img

# 2) GUI host 演示与截图（需要 vendor + SDL2；公开仓库不提供）
cd gui && ./tools/fetch-vendor.sh && ./build.sh host && ./build.sh shots

# 3) 主机侧单元测试（不连手机）
./tools/nura/selftest-host.sh                 # 需要已构建镜像（R32 镜像 53/53）
./tools/nura/tests/test-ctl-v3.sh             # R32 ctl v3 协议/锁/备份/恢复/日志（433 用例）
sh gui/tests/test-ctl-flash.sh                # ctl 刷写 host 测试（71 用例）
sh gui/tests/test-ctl-misc.sh                 # ctl 杂项 host 测试（26 用例）
./tools/nura/tests/test-wifi.sh               # R17/R28/R30 Wi-Fi 后端/ctl 协议（33 用例）
./tools/nura/tests/test-ssh.sh                # R19 6 位码/sshd/shadow/status 单测（SKIP 不计 PASS）
./tools/nura/tests/test-runtime.sh            # R27/R28/R30：在线判定/监督/回退/saved profile（23 用例；脱离会话运行）
./tools/nura/tests/test-build-script.sh       # R23：冷缓存 fixture 构建、预检、git 安全元数据（8 用例）
./tools/build-nura-recovery.sh --selftest     # R23：构建脚本 host 自检（12 项，不构建镜像）
./tools/nura/netrec-web/tests/test-web.sh     # R32 Web 控制台 host 套件（352 用例；自动构建 host 二进制）
./tools/remote/selftest.sh                    # 远程刷写工具离线自测（fake 设备，72 用例）
./tools/remote/test-ssh-parallel.sh           # R19 并行会话工具单测（13 用例）
# GUI（需 fetch-vendor.sh）：./build.sh test（37）、probe（171 PASS / 575 目标 0 违规）、
#   shell-probe（293）、ctl-test（26+71）
```

## 6. 刷写与回滚（高风险，先读文档再动手）

```sh
# 只读校验（从不写设备；无 --execute 开关）
./tools/verify-recovery.sh --image artifacts/nura/netrec-nura.img
# flash-recovery 默认 dry-run（只有 --execute 才写，写前会 staging 备份）
./tools/flash-recovery.sh --image artifacts/nura/netrec-nura.img

# 确认无误后再真正写入（会先 staging 原分区备份、写后回读 md5）
./tools/flash-recovery.sh --image artifacts/nura/netrec-nura.img --execute --yes

# 远程（手机已在 Nura recovery、SSH 可达）：
./tools/remote/put-file.sh --file artifacts/nura/netrec-nura.img
# flash-partition.sh：默认 dry-run；显式 --dry-run 等价；与 --execute 同给会被拒绝（退出码 2）
./tools/remote/flash-partition.sh --partition recovery \
    --image /cache/images/netrec-nura.img --dry-run
```

回滚与刷写安全红线见 [docs/flash-rollback.md](docs/flash-rollback.md)；
远程工具链设计见 [docs/recovery-workflow.md](docs/recovery-workflow.md)。

```sh
# recovery 已联网后的 SSH 用法（公钥，或 R19 每次启动的 6 位登录码）
ssh -i ~/.ssh/id_ed25519 root@192.168.2.240 'netrec-ctl status | grep -E "ssh_up|SSH_CODE"'
./tools/remote/ssh-parallel.sh --cmd 'netrec-ctl status | head -3'   # 多目标并发
# 6 位码密码登录（主机需 sshpass；码从手机屏幕/日志或 /cache/nura-ssh-code.txt 获取）：
#   SSHPASS=<code> sshpass -e ssh -o PubkeyAuthentication=no root@192.168.2.240
```

## 7. 目录结构

```
.
├── README.md                  # 英文完整版（默认显示）
├── README.zh-CN.md            # 本文件（中文完整版）
├── DESCRIPTION.txt            # GitHub 仓库描述（一行英文）
├── AUDIT.md                   # 公开导出审计（移除清单/敏感信息复查/构建前置；R32 计数）
├── LICENSE                    # MIT
├── docs/                      # 设计与工程笔记（已 sanitized）
│   ├── nura-recovery.md       #   Nura recovery 镜像：组成/构建/真机验证
│   ├── ssh-auth.md            #   SSH 认证：R19 6 位码/公钥/并行会话
│   ├── recovery-integration.md#   hybrid 路线与 recovery 集成
│   ├── recovery-workflow.md   #   远程工具链与端到端流程
│   ├── flash-rollback.md      #   刷写/回滚安全
│   ├── wifi-*.md              #   Wi-Fi 栈、加载、GUI 协议
│   ├── gui-design.md          #   触屏 GUI 设计与构建（R14–R30 历史）
│   ├── gui-v3.md              #   R32 GUI v3 + Web 控制台 + ctl/锁/init/构建/测试
│   ├── build-pipeline.md      #   bootimg/cpio/注入流水线
│   ├── mainline-*.md          #   主线内核/发行版路线调研
│   └── ...
├── gui/                       # LVGL 8.3 触屏 GUI（C）
│   ├── build.sh, Makefile, lv_conf.h
│   ├── include/, src/         #   UI / backend(shell/mock) / platform(fbdev/SDL/dummy)
│   ├── src/font/              #   生成的 CJK/图标字体 C 数组（OFL/Apache 派生）
│   ├── scripts/               #   netrec-ctl.sh（GUI↔系统的唯一命令接口）、netrec-gui.sh
│   ├── tests/                 #   host 测试
│   └── tools/                 #   fetch-vendor.sh / gen-fonts.sh / 图标与字符提取
└── tools/
    ├── build-nura-recovery.sh # Nura recovery 镜像构建
    ├── bootimg.py, cpio_newc.py, inject-netrec.py, prepare-payload.py
    ├── flash-recovery.sh, verify-recovery.sh, recover-orig.sh, nura-test.sh
    ├── nura/                  #   镜像内 init 与 netrec-* 脚本（含 netrec-ssh.sh）、ctl、host 自测
    │   └── netrec-web/        #   R32 Web 控制台（C11/POSIX、静态前端、host 测试）
    └── remote/                #   SSH/HTTP 传输、分区刷写、日志收集、dev loop、ssh-parallel
```

## 8. 文档索引

- 设备与路线： [docs/recon-device.md](docs/recon-device.md)、[docs/decisions.md](docs/decisions.md)、
  [docs/distro-recovery.md](docs/distro-recovery.md)、[docs/mainline-linux.md](docs/mainline-linux.md)
- Nura recovery： [docs/nura-recovery.md](docs/nura-recovery.md)、[docs/nura-boot-audit.md](docs/nura-boot-audit.md)、
  [docs/nura-preaudit.md](docs/nura-preaudit.md)
- 网络栈： [docs/wifi-stack.md](docs/wifi-stack.md)、[docs/wifi-loading.md](docs/wifi-loading.md)、
  [docs/modem-chain.md](docs/modem-chain.md)（modem/PIL 启动）
- GUI： [docs/gui-v3.md](docs/gui-v3.md)（R32 GUI v3 + Web 控制台）、
  [docs/gui-design.md](docs/gui-design.md)（R14–R30 历史）、[docs/wifi-gui.md](docs/wifi-gui.md)、
  [gui/README.md](gui/README.md)、[tools/nura/netrec-web/README.md](tools/nura/netrec-web/README.md)
- SSH： [docs/ssh-auth.md](docs/ssh-auth.md)（R19 6 位随机登录码/公钥/并行会话）
- 安全与事故： [docs/flash-rollback.md](docs/flash-rollback.md)、
  [docs/incident-wlan-wedge.md](docs/incident-wlan-wedge.md)、[docs/rescue-channel.md](docs/rescue-channel.md)
- 审阅修复： [§10 2026-12-17 审阅修复记录](#10-2026-12-17-审阅修复记录)、[AUDIT.md](AUDIT.md)

> `docs/` 是开发过程中的工程笔记（R1–R19），仍会引用未公开的 `recon/` 证据簿和
> 本地 `artifacts/` 产物；这些内部材料**不在本仓库发布**，相应引用仅作历史溯源。

## 9. 已知限制与免责声明

- **只用于自有设备**：本项目针对作者本人的小米6 开发，刷 recovery/分区属于高风险操作，
  可能变砖、丢数据；请先完成整机备份并确认可回滚，风险自负。
- CVE-2019-2215 等公开漏洞信息仅用于自有设备现场调试与合规安全研究；仓库不提供
  exploit 二进制、不鼓励用于未授权设备。
- 镜像/工具在「stock 固件 + 特定分区布局」下验证，换 ROM、换内核或换机型不保证可用。
- 开放网络等配置仅适合可信局域网；请按自己的网络环境修改
  `tools/nura/etc/netrec/*.conf` 并在构建时提供自己的公钥（不提供公钥时只能靠当次
  6 位码访问）。
- 早期 panic 无自动恢复通道（需人工长按电源回 Android）；GUI 部分页面仍以 host
  mock 验证为主；Wi-Fi 大流量稳定性有已知社区报告，首次使用建议小文件。
- **运行中切换 Wi-Fi 会崩 WCN3990/ath10k 固件（真机验证，2026-12-17）**：kill/重启
  `wpa_supplicant`、动态 `wpa_cli add_network/select_network` 或 `ip link set wlan0
  down` 会产生 `ath10k_snoc: firmware crashed!` 和 WMI `-108`。R28/R30 因此不在运行中
  切网或重启活 supplicant：同 SSID 的 `wifi-connect` 立即返回；不同 SSID 暂存 profile、
  写 misc `boot-recovery` BCB 后提交 profile 并重启 recovery（`ok|reboot=1`）；
  `wifi-disconnect` 先写 BCB 再删 profile/重启。60 s 监督重试对活 supplicant 只发
  `reassociate`（绝不 enable/select/terminate/kill/restart；supplicant 不存在才启动
  一次）。每次换网约有 1 分钟 SSH 不可用；GUI 跨重启保持“连接中”状态，重启后显示实际
  网络。密码错误/SSID 不可达**不会**在 `wifi-connect` 同步报错：下次启动 saved profile
  ≈20 s 超时后隔离 `.bad`、写 BCB 重启，再下一次启动按内置开放 SSID 只关联一次；若仍
  失败进入 60 s 非破坏重试 / 180 s 回 Android。WPA3 写为 `key_mgmt=SAE` +
  `ieee80211w=2`（WPA2/WPA3 为 `WPA-PSK SAE` + `ieee80211w=1`），但**仍属实验性、未经
  真机 AP 验证**；WEP 仍为 best-effort。`netrec_misc_dev()` 末尾 fallback 仅做 4 MiB
  校验，唯一性语义覆盖标准路径与 cache-LUN/sysfs 扫描。详见
  [docs/wifi-gui.md](docs/wifi-gui.md) §8 与 §10。
- 公开仓库**不含 recovery 镜像、GUI/Web 二进制、实现截图和 `recon/`**。最新 R32 镜像产物
  （源 `c38a527`，**18,817,024 B**，version `r32-gui-v3`，md5
  `c5a5e36a0a942758188445a78ce13dbc`）内嵌 R32 GUI（2,891,432 B）与 `netrec-web`
  （1,046,112 B），已于 2026-12-19 真机验证；均未提交。此前 R30 镜像（源 `cc56846`，
  17,960,960 B，md5 `8d84dabb7c0789837a1e0135907b5e08`，GUI `af1c4591…`）记录在
  [docs/wifi-gui.md](docs/wifi-gui.md) §10。
- **R32 Web/GUI 限制**：Web 控制台仅局域网明文 HTTP（无 TLS），每响应 `Connection: close`，拒绝
  `Transfer-Encoding: chunked` 上传；流式备份 token 一次性且 300 秒有效、不支持断点续传。`/images`
  为 4 GiB tmpfs（重启清空），上传上限 4 GiB 且预留 256 MiB，因此完整 5 GiB raw `system` 镜像不能经
  Web/RAM 暂存后刷写（请使用 system 流式备份到电脑）。离线启动时钟停留在内核默认 1970，直到 NTP
  成功；`favicon.ico` 为 404。R32 真机真实写入仅触碰 recovery 分区；boot/system 验证了 image-check、
  审核、危险确认门控、试运行、取消与互斥（真实写入路径由 host 测试覆盖）。
- GUI/后端遗留（P2-1/P2-7）：GUI 仍用 `state=connecting` + `reboot=1`（未新增
  `state=rebooting`，无 host C 单测；R30 未重编 GUI）；`|` 行协议仍不做转义，支持含
  `|` 的 SSID 需要 GUI 解析侧对称解析。
- R19 的 6 位登录码强度有限（1e6、dropbear 无速率限制），仅限可信局域网使用；
  公钥优先，用完回 Android（下次启动码即更换）。
- Wi-Fi 控制行协议（`netrec-ctl.sh wifi-scan` / `wifi-status` / `wifi-connect`）以 `|`
  分隔且**不做转义**：SSID 含 `|`（或制表符）会导致字段错位，当前不支持（现实极少见）；
  状态文件仍是 `key=value`。详见 [docs/wifi-gui.md](docs/wifi-gui.md) §8.7。

## 10. 2026-12-17 审阅修复记录

针对外部代码审阅（`netrec-review.md`，2026-12-17）的修复。代码/脚本修复由私有源仓库的 R22（GUI/ctl）、R23（运行时/构建）、R24（远程/刷写）完成并在源仓库提交为 `90cf654`，随后随源码同步提交带入本公开仓库；文档与工具修复在三个 `docs:` 提交中（R25）。之后的 **R27/R28 Wi-Fi 恢复加固**（源 `30de8bf`、`74ee457`）同步在 `8e01c2b`，**R30**（源 `d587983` + `cc56846`）同步在 **`422291b`**，文档/README/AUDIT 在 R29/R30 docs 提交更新。**R32**（源 `c38a527`：GUI v3 设备重写 + `netrec-web` Web 控制台 + ctl/锁/init/NTP/tmpfs/分区修复）同步在 **`R32_SYNC_SHA`**，随后是本次 docs/README/AUDIT 更新与回填 SHA 的跟进提交；见 §10.1（R27/R28/R30）与 §10.2（R32）。

> commit 指代：R25 的 docs/README 提交为 `git log` 中 `0176249` 之后的三个 `docs:` 提交（`9472dfd`、`0d2feb4`、`08747f6`）；源码同步 / 审阅修复提交 = **`7db0159`**（源仓库 R22–R25 修复 = `90cf654`；最后一个 commit 仅回填该 SHA 以保证引用可达）。R29 源码同步提交 = **`8e01c2b`**（源 `30de8bf` + `74ee457`；25 个文件：21 修改 + 4 新 fixture）；R30 源码同步提交 = **`422291b`**（6 修改 + 新增 `tests/fixtures/bin/sync`；源 `d587983`/`cc56846`）；R29/R30 docs 提交 = `07b8da2`。R32 源码同步提交 = **`R32_SYNC_SHA`**（源
`c38a527`，GUI v3 / R32：42 个新文件 + 40 个修改的代码/脚本，另含文档/README/AUDIT 更新）；最后一个
commit 仅回填该 SHA 以保证引用可达。下表文件清单列出每个条目的改动路径；[AUDIT.md](AUDIT.md) 的文件数
已更新到当前实际值（`232` 文件 / `13` commits）。

### P0

| # | 问题 | 修复 | 主要文件 |
|---|---|---|---|
| P0-1 | GUI 刷机页解析 `flash_*` 键名，而 `flash-status` 输出 `state=/percent=/...`，两套零交集 | 统一为 ctl 键名（`state/percent/written/total/speed/image/dryrun/message/error`；C 端保留 `flash_*` 别名）；用真 ctl 输出做 fixture 测试；`shell-probe` 现为 226 项（含 shell+flash ctl host 测试），新增 `./build.sh ctl-test` | `gui/src/backend_shell.c`、`gui/src/*`、`tools/nura/gui-netrec-ctl.sh`、`gui/scripts/netrec-ctl.sh`、`gui/tests/**` |
| P0-2 | GUI 连上 Wi-Fi 后不写 `ONLINE` → 看门狗到点 `reboot -f` 杀 SSH | 连接 worker 成功路径 `mark_online`；看门狗判定 `ONLINE` 文件 **或**（`ip_any_assigned && ssh_listening`） | `tools/nura/netrec-wifi.sh`、`tools/nura/netrec-watchdog.sh`、`tools/nura/tests/**` |
| P0-3 | `flash-partition.sh` 的「终止」用 `rc_bad` 不退出；FAIL 仍退出 0；`NETREC_DEV_*` 覆盖可映射到同一分区 | 终止分支改 `rc_die`（不再把退出码拼进 ERROR 文本）；有 FAIL 非零退出；拒绝冲突/重叠的设备覆盖 | `tools/remote/flash-partition.sh`、`tools/remote/remote-common.sh`、`tools/remote/selftest.sh` |

### P1

| # | 问题 | 修复 | 主要文件 |
|---|---|---|---|
| P1-4 | `msg()` 写 stdout，污染 `$(find_or_fetch ...)` 捕获 | 构建/下载消息改走 stderr | `tools/build-nura-recovery.sh` |
| P1-5 | 被公开导出删除的 `tools/nura/netrec-gui` 是硬依赖但不在预检 | 预检 GUI 二进制并给出可操作提示（`gui/build.sh aarch64` 后拷入，或设 `NETREC_GUI_BIN`）；支持 `NETREC_GUI_BIN` 覆盖 | `tools/build-nura-recovery.sh` |
| P1-6 | 无公钥时不创建 `authorized_keys`，却被列为必需文件 | 始终创建 `authorized_keys`（0600，可为空）；warn 文案改为「每次启动 6 位码 + 可选公钥」；构建期固定密码一并移除（`/etc/shadow` 为 `root:*`，启动时写随机码 hash） | `tools/build-nura-recovery.sh`、`tools/nura/netrec-ssh.sh` |
| P1-7 | `GIT_DIRTY=$(... \| wc -l \|\| echo "?")` 在 `pipefail` 下得到 `"0\n?"`（无 git 时必现） | `GIT_REV`/`GIT_DIRTY` 改为显式 if/else 数值兜底；无 git 也可构建 | `tools/build-nura-recovery.sh` |
| P1-8 | `FLASH_CANCEL` 不更新 `st->flash` | 取消后更新状态（idle/cancelled）、清错误并刷新 UI；刷写页新增「已中止」状态 | `gui/src/backend_shell.c`、`gui/tests/**` |
| P1-9 | 流式写远端命令以 `; sync` 结尾，dd 失败仍退出 0 | 命令链传播 dd 失败（`&& sync && flush`） | `tools/remote/remote-common.sh` |
| P1-10 | `flash-recovery.sh` 只认 BSD dd `N bytes transferred`；Android toybox 输出 `N bytes (…) copied` | 两种格式都接受（并保留 records 兜底）；仍以 md5 为主判据 | `tools/flash-recovery.sh` |
| P1-11 | 回滚回读只比 `DEV_BACKUP_SIZE`，不校验备份尺寸等于分区 | 回滚前要求备份尺寸/md5 等于目标分区；回读与分区尺寸比较 | `tools/remote/flash-partition.sh` |
| P1-12 | `netrec_cmd_capture` 不看子进程退出码；缓冲满 SIGKILL 后仍按成功返回 | 返回真实退出码/明确的超时-溢出错误；调用方展示失败 | `gui/src/backend_util.c`、`gui/src/backend_shell.c` |
| P1-13 | GUI 主线程同步跑 ctl（最坏约 18 s 冻结） | ctl 调用改为异步/轮询并设超时上限；slow fixture 实测最坏单次 poll 1718 ms→1 ms | `gui/src/backend_shell.c`、`gui/src/*` |
| P1-14 | 「重启到 Recovery」读 `MISC_PART` 但配置是 `MISC_PART_DEV`；镜像无 by-name misc | 按 `DEV_MISC` → `MISC_PART_DEV` → `MISC_PART` → 扫描回退解析；写 BCB 前后校验 | `tools/nura/gui-netrec-ctl.sh`、`gui/scripts/netrec-ctl.sh`、tests |
| P1-15 | 坏 saved Wi-Fi profile 无条件优先、失败不回退 | saved profile 失败自动回退内置 `wpa_supplicant.conf`；失败记录日志、不循环 | `tools/nura/netrec-net.sh`、`tools/nura/tests/**` |
| P1-16 | 触摸探测失败不关 fd，日志却称 running without touch | 失败路径关 fd、`ts_fd=-1`、警告准确 | `gui/src/platform/platform_fbdev.c` |
| P1-17 | 文档/示例用 `--dry-run`，但 `flash-partition.sh` 无此参数 | 脚本接受显式 `--dry-run`（默认即 dry-run；与 `--execute` 同给为用法错误，退出码 2）；文档同步 | `tools/remote/flash-partition.sh`、`docs/recovery-workflow.md`、`README*.md` |
| P1-18 | README/AUDIT 把 `verify-recovery.sh` 写成「默认 dry-run、加 `--execute`」 | 修正：`verify-recovery.sh` 纯只读、无 `--execute`；`flash-recovery.sh`/`recover-orig.sh`/`flash-partition.sh` 默认 dry-run、显式 `--execute` 才写 | `README.md`、`README.zh-CN.md`、`AUDIT.md`、`docs/recovery-workflow.md`、`docs/flash-rollback.md` |
| P1-19 | AUDIT 写「2 个 commit / 143 文件」 | 更新为当前真实值（审阅修复提交前 3 commits / 145 文件）+ 实时核对命令；计数随审阅修复提交变化 | `AUDIT.md` |
| P1-20 | 主机工具清单漏 `xz` | 补 `xz` 与完整 `need_cmd` 集合，并说明 `curl`/`git`/`openssl`/`ssh-keygen`/`7z` 何时需要 | `README.md`、`README.zh-CN.md`、`AUDIT.md`、`docs/nura-recovery.md`、源仓库 `README.md` |

### P2

| # | 问题 | 修复 | 主要文件 |
|---|---|---|---|
| P2-1 | `inject-netrec.py --pad` 校验必失败；`--no-verify` 定义后从未引用 | `--pad`：校验镜像 == 分区大小且尾部全零；`--verify` 接受零填充镜像；`--no-verify` 真正跳过校验（报告记 `verify.skipped`）；文档同步 | `tools/inject-netrec.py`、`docs/build-pipeline.md` |
| P2-2 | `test-ssh.sh` 把 SKIP 计为 PASS | `SKIP` 单列、不计 PASS；退出码只由 FAIL 决定；文档更新 | `tools/nura/tests/test-ssh.sh`、`docs/ssh-auth.md` |
| P2-3 | `gui/README.md` aarch64 体积 1.79 MB 过期 | 更新为约 2.02 MB（R22 重建：2,022,496 B，md5 `30fe73d514b33bca7ccd7c75f18b34a6`；以 `ls -l` 为准） | `gui/README.md`、`docs/nura-recovery.md` |
| P2-4 | Wi-Fi `\|` 行协议不转义 | 记录为已知限制（协议不改）；README 与 wifi-gui 文档 | `README.md`、`README.zh-CN.md`、`docs/wifi-gui.md`、`gui/README.md` |
| P2-5 | `NETREC_TIMEOUT` 三处不一致（conf 240 / common 150 / 文档 150） | 统一为 **240**（conf、common 默认、watchdog 注释/日志、build report）并更新文档 | `tools/nura/etc/netrec/netrec.conf`、`tools/nura/netrec-common.sh`、`tools/nura/netrec-watchdog.sh`、`tools/build-nura-recovery.sh`、README/docs |
| P2-6 | `--src` 不改变 `WORK`/`CACHE` | 参数解析后再派生 `WORK`/`CACHE`（显式 `--work`/`--cache`/`$WORK`/`$CACHE` 优先）；新增 `--selftest` 仅跑 host 自检；`--help` 只打印头部注释 | `tools/build-nura-recovery.sh` |
| P2-7 | POSIX 声明脚本里用了 bashism `${NETREC_SSH_PORTS// / or }` | 改 POSIX shell 写法 | `tools/nura/netrec-net.sh` |
| P2-8 | SSID 为空时 `memcpy(dst, src, n)` 自我拷贝 | 加自我拷贝保护 | `gui/src/backend_shell.c` |
| P2-9 | capture 缓冲满 SIGKILL 子进程后仍按成功返回 | 向调用方返回明确的溢出错误 | `gui/src/backend_util.c` |
| P2-10 | `selftest-host.sh` 的 `sh -n` 清单不全；构建期无语法闸门 | 补齐 selftest 语法清单；构建期加 `sh -n` 闸门；新增 host 套件 `test-runtime.sh`（15）与 `test-build-script.sh`（6）覆盖 R23 修复；`selftest-host.sh` 的两项 stale 断言也已修复（现 49/49） | `tools/remote/selftest.sh`、`tools/build-nura-recovery.sh`、`tools/nura/tests/test-runtime.sh`、`tools/nura/tests/test-build-script.sh` |

刻意不改：Wi-Fi 行协议本身（仅作为已知限制记录）、`--execute` 守卫下的刷写行为语义。

### 10.1 R27/R28/R30 后续：Wi-Fi 恢复加固与重启式连接（2026-12-17）

同步自源仓库 `30de8bf`（R27）、`74ee457`（R28）与 `d587983`/`cc56846`（R30）；真机证据与剩余限制见
[docs/wifi-gui.md](docs/wifi-gui.md) §10 与 [docs/nura-recovery.md](docs/nura-recovery.md) §13。

| 领域 | 改动 | 主要文件 |
|---|---|---|
| 真实在线 + `/init` 监督（R27/R28/R30） | 在线 = `wlan0 associated + 可用 IPv4 + sshd`（或 `ONLINE` 标记）；未关联残留 IPv4 会 flush；60 s 重试用墙钟 elapsed，活着的 supplicant 只 `reassociate`（R30：绝不 `enable_network`/`select_network`/terminate/kill/restart），不存在才按默认配置启动一次；180 s 清 BCB + `reboot -f`；240 s boot watchdog 兜底 | `tools/nura/netrec-common.sh`、`tools/nura/init`、`tools/nura/netrec-watchdog.sh`、`tools/nura/netrec-net.sh`、`tools/nura/tests/test-runtime.sh` |
| 重启式 `wifi-connect`（R28/R30） | 同 SSID → 立即 `ok|ssid=...|ip=...`（不扫描/不碰 supplicant/不重启）；不同 SSID → 校验输入（CR/LF/控制字符 → `bad-ssid`/`bad-psk`），暂存 0600 profile，写 misc `boot-recovery` BCB 后才提交 `/cache/nura-wifi.conf`，`sync` + `reboot -f` → `ok|reboot=1`；BCB 失败保留旧 profile（`misc-write-failed`）；重启失败 → `error=reboot-failed` + `state=failed`；WPA3=`SAE`+`ieee80211w=2`，WPA2/WPA3=`WPA-PSK SAE`+`ieee80211w=1`；注释不再插值原始 SSID | `tools/nura/netrec-wifi.sh`、`tools/nura/gui-netrec-ctl.sh`、`gui/scripts/netrec-ctl.sh`、`tools/nura/tests/test-wifi.sh`、fixtures |
| 开机只关联一次 + saved profile 策略（R28/R30） | `netrec-net.sh` 只使用 saved profile 一次；`NETREC_STATIC_SSIDS` home SSID 用静态 `.240`；其它 AP DHCP→静态；坏 saved profile 隔离 `.bad` 后写 `boot-recovery` BCB 并重启（不 terminate/restart 活 supplicant）；下次开机无 saved profile 时按默认配置只关联一次；BCB/重启失败时不碰 supplicant 并继续 180 s 回退；`wifi default` 跳过 saved profile | `tools/nura/netrec-net.sh`、`tools/nura/netrec-common.sh`、fixtures/tests |
| `wifi-disconnect`（R28/R30） | 先写/校验 misc `boot-recovery` BCB，成功后删除 saved profile（含 `.bad`）并 flush IPv4/路由，`reboot -f`，输出 `wifi-disconnect|ok|reboot=1`；`misc-write-failed` 保留 profile/IP；`reboot-failed` → `state=failed` | `tools/nura/netrec-wifi.sh`、ctl 脚本、tests |
| 安全解析 misc/profile（R30） | `netrec_misc_dev()` 不再 `source /run/netrec.devs`，改 sed/白名单 + 路径校验 + 4 MiB（8192 扇区）校验（含 fallback）；watchdog/net 脚本停止 source devs 文件；profile 暂存提交顺序与 disconnect BCB 先行 | `tools/nura/netrec-common.sh`、`tools/nura/netrec-net.sh`、`tools/nura/netrec-watchdog.sh`、`tools/nura/netrec-wifi.sh`、`tools/nura/tests/test-wifi.sh` |
| GUI + launcher（R28；R30 未改） | `backend_shell.c` 在 `reboot=1` 时保持 `NETREC_WIFI_CONNECTING`（不启 status 轮询），重启后新 GUI 显示实际网络；launcher 在 `NETREC_DEV_ROOT` 下解析 `NETREC_TOUCH=/dev/input/...`；两份 launcher 逐字节一致；ctl `wifi-connect`/`wifi-disconnect` 纯透传；R28/R30 二进制（`af1c4591…`，2,022,560 B）已内嵌新镜像并在真机运行；遗留 P2-1（`state=rebooting`/无 C 单测）与 P2-7（`|` 转义需 GUI 对称解析） | `gui/src/backend_shell.c`、`gui/scripts/netrec-gui.sh`、`tools/nura/netrec-gui.sh`、`gui/scripts/netrec-ctl.sh`、`tools/nura/gui-netrec-ctl.sh`、`docs/wifi-gui.md`、`docs/gui-design.md` |
| `verify-recovery` nura profile（R27） | `VERIFY_PROFILE=nura`：起点为 mainline 6.0 内核；写前状态/头部与 stock 备份不同仅 WARN 不算 FAIL，并与待刷镜像头比较；`flash-recovery.sh` 对 `*nura*` 镜像自动选择 `nura` | `tools/verify-recovery.sh`、`tools/flash-recovery.sh` |
| 构建报告在线定义（R27） | `runtime.online` 更新为 `ONLINE marker ... or (wlan0 associated + usable IPv4 + sshd listening)` | `tools/build-nura-recovery.sh` |

**验证（host，公开树）：** `test-wifi.sh` **33/33**、`test-runtime.sh` **23/23**、
`test-ssh.sh` 17/17（无镜像 busybox 时 16 PASS + 1 SKIP）、`test-build-script.sh` 6/6、
build `--selftest` 12/12、`selftest-host.sh` 49/49、`remote/selftest.sh` 72/72、
`test-ssh-parallel.sh` 13/13、flash dd parse 9/9；GUI launcher 37/37、`probe` 30 PASS、
`shell-probe` 226 PASS；`VERIFY_PROFILE=nura verify-recovery.sh --skip-device --image
<image>` = **PASS=14 WARN=0 FAIL=0 SKIP=1**（需原始备份存在）。

**真机状态（2026-12-17，新镜像源 `cc56846`，17,960,960 B，md5
`8d84dabb7c0789837a1e0135907b5e08`，GUI `af1c4591…`）：** 已刷入并验证——同 SSID 2.4G
立即成功（无重启）；2.4G→5G 与 5G→2.4G 保存 profile + BCB + 重启成功（`.240`、ONLINE、
无固件崩溃）；`wifi-disconnect` 删档并重启回默认 2.4G；坏 saved profile 隔离 `.bad`、写
BCB + 重启，下次开机按默认配置一次关联成功（无固件崩溃）；60 s 监督在 supplicant 缺失时
只启动一次/reassociate（日志无 `select`/`enable`）；180 s 回退（实测约 237 s）清 BCB 并
`reboot -f` 回 Android。仅人为 `killall` 测试触发预期固件崩溃（用于验证 fallback）。真机
运行 GUI 二进制为 `af1c4591…`（2,022,560 B）。遗留限制：GUI P2-1（`reboot=1` 短暂状态、
无 host C 单测）与 P2-7（`|` 协议转义需 GUI 对称解析）；`netrec_misc_dev` 末尾 fallback
仅 4 MiB 校验；WPA3-SAE 未经真机 AP 验证（experimental）。

### 10.2 R32 GUI v3 / Web 控制台后续（2026-12-19）

同步自源仓库 `c38a527`（私有 GUI v3 分支 `8068c20`..`c38a527`），源码同步提交为 **`R32_SYNC_SHA`**；
完整范围与脱敏见 [AUDIT.md](AUDIT.md) §2.4 与 [docs/gui-v3.md](docs/gui-v3.md)。

| 领域 | 改动 | 主要文件 |
|---|---|---|
| ctl v3 | 新增 `version`、`image-check`、`image-delete`、`backup-list/start/status/cancel/verify/delete/stream-read`、`restore-check/start/status/cancel`、`op-status`、`lock-info`、`log-list`、`log-read`、`dmesg-summary`、`ui-prefs*`；`status` 增加 version/build/git、SSH 端口、`web_up`/`web_port`、锁字段、`part_*_{dev,size}`；共享 `lock.d`/`lock.info`；流式备份一次性 token；`file_size_bytes()` 与 `printf "%.0f"` 尺寸修复 | `gui/scripts/netrec-ctl.sh`、`tools/nura/gui-netrec-ctl.sh`、`tools/nura/tests/test-ctl-v3.sh`、`gui/tests/{test-ctl-flash,test-ctl-misc}.sh` |
| Web 服务 | 新增 `netrec-web`（8080，C11/POSIX）：6 位连接码会话 cookie、失败限速、同源校验、静态前端，status/version/wifi/images(上传/下载/删除)/flash/backups(流式)/restore/logs/dmesg/prefs/reboot API，423 锁对象，`/api/status.partitions`，上传 cache/ram 空间校验 | `tools/nura/netrec-web/**` |
| 设备端 GUI v3 | 重写 LVGL GUI：1080×1920 扁平 Metro、首页 + 4 二级页、深/浅色、中/英、≥88×88 触控目标、ctl v3 异步后端、真实分区容量、顶栏锁状态、mock 场景与 probe/shell-probe 测试；12 个字体 C（新增 3 个）与图标映射 | `gui/**`（不含 vendor/bin/build） |
| 运行时 / init | `/images` 4 GiB tmpfs；后台 NTP 同步（`ntp.aliyun.com`、`pool.ntp.org`）；`stage 9` 启动并守护 Web 控制台；sysfs `PARTNAME` 分区解析；真实 boot/recovery 64 MiB / system 5 GiB | `tools/nura/init`、ctl 脚本、`gui/src/**`、`netrec-web/api.c` |
| 构建集成 | 新增必需输入 `netrec-web-aarch64`（或 `NETREC_WEB_BIN`）、`netrec-web/static`（或 `NETREC_WEB_STATIC_DIR`）、`netrec-gui`（或 `NETREC_GUI_BIN`）；安装 `/usr/bin/netrec-web` 与 `/usr/share/netrec-web/`；构建报告 `web` 区块；selftest/build-script 测试扩展 | `tools/build-nura-recovery.sh`、`tools/nura/selftest-host.sh`、`tools/nura/tests/test-build-script.sh` |
| 文档/测试 | 新增 `docs/gui-v3.md`；更新 README/README.zh-CN/AUDIT、`docs/gui-design.md`、`docs/nura-recovery.md`、`docs/wifi-gui.md`、`docs/flash-rollback.md`、`docs/recovery-workflow.md`、`gui/README.md`、`netrec-web/README.md`；host 计数 433/71/26/33/16+1/8/23/352，GUI 37/171 PASS（575 目标 0 违规）/293/26+71，selftest-host 53/53 | 文档 + 测试 |

---

## 11. 许可证

- 本仓库原创代码与文档：**MIT License**，见 [LICENSE](LICENSE)。
- `gui/src/font/*.c` 为脚本从 **Noto Sans CJK**（SIL OFL 1.1）与 **Material Icons**
  （Apache License 2.0）生成的字体数据，派生作品保留上游许可证，详见
  [gui/src/font/README.md](gui/src/font/README.md)。
- 构建时下载的第三方组件（LVGL、Alpine 包、Nura/pmOS 内核与固件等）不随仓库分发，
  各自遵循其上游许可证；`docs/` 中引用的外部资料均给出链接。
