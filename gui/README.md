# Mi 6 (sagit) 网络恢复 — 触屏 GUI（R18 / Android 10 风格）

LVGL 8.3 触屏 GUI，给「无 USB 网络 recovery」用：显示恢复环境状态、选择镜像、
刷写进度/确认、回滚/重启、只读配置。**业务逻辑与 UI 分离**：GUI 不直接操作设备，
只通过 `scripts/netrec-ctl.sh` 的 key=value 命令接口驱动（host 用 mock 后端）。

R16（task-19）把外观重做为 **Android 10 / Material Design 2 风格**：深色 #121212 +
#1E1E1E 圆角卡片、Material Blue、Large Top App Bar、pill 按钮、5 项底部导航（选中胶囊）、
圆形进度 + 96px 百分比、Material Icons 子集、中文字体 24/28/32/56px（H1 用 Bold）。
设计规格见 `docs/gui-design.md` §2.1；截图在 `artifacts/gui-screenshots-v2/`。

R18（task-21）新增 **Wi-Fi 扫描与连接页**：诊断页「网络」卡片（chevron）与设置页入口
进入；当前连接卡、扫描（spinner+禁用）、AP 列表（信号排序/锁/信号条/已连接徽章）、
OPEN 确认、WPA/WPA2 密码键盘（LVGL keyboard + textarea，显示/隐藏）、连接中遮罩、
Material 错误对话框（原因+重试）、断开/刷新/返回。设备后端按 R17 的
`netrec-ctl.sh wifi-*` 协议异步轮询（不阻塞 UI）；mock 后端提供 6 个确定性场景。
规格见 `docs/gui-design.md` §2.2，截图在 `artifacts/gui-screenshots-v3/`。

R22（2026-12-17 审阅修复）统一 flash-status 协议键名（`state/percent/written/total/speed/image/dryrun/message/error`，C 端兼容旧 `flash_*`）、把 ctl 调用改为异步轮询（slow fixture 下主线程最坏 poll 由 1718 ms 降到 1 ms）、修 `FLASH_CANCEL`（新增「已中止」状态）、重启到 Recovery（MISC 设备解析）、触摸 fd 与 capture 退出码等问题；字体子集 277→286 字符（纳入 ctl 中文文案）。详见 `docs/gui-design.md` 的 R22 章节与 README §10。

R28（2026-12-17 Wi-Fi 恢复加固）设备侧换网改为「保存 profile + 重启 recovery」：不同 SSID 的 `wifi-connect`
返回 `wifi-connect|ok|reboot=1`，GUI 据此保持“连接中”遮罩且不启动 status 轮询，等 recovery 重启后由新进程
读到实际网络；`wifi-disconnect` 也走写 BCB + 删除 profile + 重启。launcher 修复 `NETREC_TOUCH=/dev/input/...` 在
`NETREC_DEV_ROOT` 沙箱下误查宿主机 `/dev/input` 的问题（`scripts/netrec-gui.sh` 与 `../tools/nura/netrec-gui.sh`
保持逐字节一致）。协议与真机状态见 `../docs/wifi-gui.md` §10、`../docs/gui-design.md` 的 R28/R30 章节。

R30（2026-12-17 固件安全加固）未改 GUI C 源码/二进制：设备侧 60s 监督只 `reassociate`、坏 saved profile
`.bad` + BCB + 重启、控制字符拒绝、staged profile/BCB 先行、misc sed/白名单 + 4 MiB 校验、WPA3 SAE 等；
最新镜像（源 `cc56846`，17,960,960 B，md5 `8d84dabb7c0789837a1e0135907b5e08`）内嵌 R28/R30 GUI 二进制
（2,022,560 B，md5 `af1c4591b7f5141ee3d2b894c7c58f19`）并已在真机运行，GUI `reboot=1`/`state=connecting`
路径真机验证通过。测试计数（host）：launcher 37/37、`probe` 30 PASS、`shell-probe` 226 项、
`test-wifi.sh` 33/33、`test-runtime.sh` 23/23。遗留限制：P2-1（GUI `state=rebooting`/无 host C 单测）与
P2-7（`|` 转义需 GUI 解析侧对称修改）；WPA3 未经真机 AP 验证（experimental）。

```
gui/
├── build.sh              # host / aarch64 / shots / run / chroot 探测
├── Makefile
├── lv_conf.h             # LVGL 配置（32bpp、5 屏所需最小组件、CJK 字体）
├── include/              # 接口层：netrec.h(backend/state) platform.h frame.h ui.h
├── src/
│   ├── main.c            # 入口：参数、LVGL 初始化、主循环、--shot 截图模式
│   ├── ui.c              # 5 屏 + Wi-Fi 子页 UI、导航、对话框/键盘、刷新、输入映射
│   ├── backend_mock.c    # host mock：确定性状态机（截图/演示用）
│   ├── backend_shell.c   # 设备后端：调用 netrec-ctl.sh 并解析输出
│   ├── backend_common.c  # 后端分发
│   ├── backend_util.c    # 子进程/解析/格式化/共享状态工具
│   ├── frame.c           # 共享 CPU framebuffer + BMP 快照
│   ├── platform.c        # 平台分发
│   ├── platform/
│   │   ├── platform_sdl.c    # host：SDL2 窗口（缩放），鼠标=触摸，键盘模拟
│   │   ├── platform_fbdev.c  # 设备：/dev/fb0 (XRGB8888/RGB565) + evdev 触摸
│   │   └── platform_dummy.c  # 无头：渲染到内存并保存 BMP（截图/qemu 自检）
│   └── font/             # 生成字体：Noto SC 子集 24/28/bold28/bold32/bold56 + num96
│                         #   + Material Icons 48/96 + 键盘字体 kb28（约 5.8 MB C 源）
├── scripts/
│   ├── netrec-ctl.sh     # ★ GUI ↔ 恢复环境的唯一命令接口（POSIX sh）
│   ├── netrec-gui.sh     # 设备启动脚本：解绑 fbcon、等 fb0、多源找触摸（R15b）
│   └── netrec.conf.example
├── tests/
│   └── test-netrec-gui.sh  # launcher 触摸检测 fixture 测试（无需硬件）
├── tools/
│   ├── gen-fonts.sh      # 重新生成 CJK + 图标字体（字符串/图标变化时）
│   ├── extract_chars.py  # 从 ui_strings.h/源码提取用到的汉字
│   ├── extract-ttc.py    # 从 .ttc 集合中抽单个 face（Bold 源；lv_font_conv 不认 ttc）
│   ├── gen-icons.py      # tools/icons.txt -> include/ui_icons.h + 图标字体码点映射
│   ├── icons.txt         # Material Icons 子集唯一事实源（ASCII 字母 ↔ 图标码点）
│   └── fetch-vendor.sh   # 下载并裁剪 LVGL/字体/工具链 sysroot（vendor/ 不入 git）
└── vendor/               # 第三方依赖，gitignore（约 57 MB）
```

## 快速开始（host mock）

```sh
cd gui
./tools/fetch-vendor.sh      # 首次：拉 LVGL + Alpine sysroot + lld + 字体
./build.sh host              # -> bin/netrec-gui-host（gcc + SDL2）
./build.sh run               # 打开 540x960 窗口（1080x1920 逻辑分辨率）

./build.sh shots             # 生成截图到 ../artifacts/gui-screenshots-v3/*.png
./build.sh test              # launcher 触摸检测测试（37 tests, 37 passed；假 /sys /proc /dev）
./build.sh probe             # UI 点击链路冒烟测试（mock+dummy，30 PASS / 0 FAIL）
./build.sh shell-probe       # backend_shell Wi-Fi/flash 协议与异步轮询测试（226 项全 PASS：129 PASS + 97 ok）
./build.sh ctl-test          # 只跑 flash/ctl fixture 与两个 ctl host 测试（R22 新增）
```

交互：鼠标=手指；键盘 `←/→` 翻页、`Enter` 主操作、`1`–`5` 直达页面、`Esc` 返回/退出。
窗口是 1080x1920 的 1/2 缩放；截图始终是完整 1080x1920。

## 构建 aarch64 静态二进制

```sh
./build.sh aarch64           # -> bin/netrec-gui-aarch64（静态 musl，约 2.02 MB；R28/R30 2,022,560 B / md5 af1c4591b7f5141ee3d2b894c7c58f19；R22 为 2,022,496 B / 30fe73d514b33bca7ccd7c75f18b34a6）
qemu-aarch64-static bin/netrec-gui-aarch64 --version
qemu-aarch64-static bin/netrec-gui-aarch64 --backend mock --shot /tmp/shots
```

任务原本要求 Alpine chroot + qemu-aarch64-static 的用户态构建；本机
`/proc/sys/fs/binfmt_misc` 不存在且无 root，qemu 无法透明执行 aarch64 工具链
子进程（cc1/as/ld），所以改用 **clang 交叉编译 + Alpine v3.24 aarch64 musl sysroot**，
产物是真正的静态 aarch64 可执行文件，已验证可在 qemu 下渲染出与 host 完全一致的帧。
细节与证据见 `../docs/gui-design.md` §5。

## 设备侧启动

```sh
# 1) 把文件放进 initramfs
install -m755 bin/netrec-gui-aarch64        <initramfs>/usr/bin/netrec-gui
install -m755 scripts/netrec-ctl.sh         <initramfs>/usr/share/netrec/
install -m755 scripts/netrec-gui.sh         <initramfs>/usr/share/netrec/
install -m644 scripts/netrec.conf.example   <initramfs>/etc/netrec/netrec.conf

# 2) init 脚本里（网络起来前后都可以，GUI 会显示"连接中"）
/usr/share/netrec/netrec-gui.sh &
```

`netrec-gui.sh` 会：解绑 fbcon（避免内核日志画花 GUI）→ 等 `/dev/fb0` →
等触摸节点出现（≤20 s）→ 多源检测（sysfs 名字+ABS 能力 / `/proc/bus/input/devices`
/ `by-path`，必要时 `mknod` 补节点；`NETREC_TOUCH` 可强制）→
`exec netrec-gui --backend shell --platform fbdev [--touch eventN]`。
检测失败时会把候选设备表、挂载状态、dmesg input 行写进日志，并让 GUI 内置的
evdev 扫描兜底。日志在 `/cache/nura-gui.log`（`/cache` 不可写时退 `/tmp`）。

只检查触摸检测、不启动 GUI（首测/排障最有用，不动显示）：

```sh
NETREC_GUI_PROBE=1 /usr/share/netrec/netrec-gui.sh
# 强制节点 + 旋转校准：
NETREC_TOUCH=/dev/input/event4 NETREC_GUI_ARGS="--touch-rotate 90" \
    /usr/share/netrec/netrec-gui.sh
```

注意：镜像构建（`tools/build-nura-recovery.sh`）安装的是
`tools/nura/netrec-gui.sh`，改 `gui/scripts/netrec-gui.sh` 后必须同步副本，
`./build.sh test` 会校验两份逐字节一致。
真机集成的完整步骤、fb console 冲突、DRM vs fbdev、触摸校准、风险见
`../docs/gui-design.md` §7/§8。

## 后端接口（netrec-ctl.sh）

GUI 只执行这个脚本并解析 key=value；配置在 `/etc/netrec/netrec.conf`：

```
status          内核/模式/目标分区/网络/SSH/ADB/回滚/镜像目录/配置（只读显示）
images          逐行 image|name|size|md5|path|mtime（md5 带缓存）
scan-images     清缓存重新算 md5
flash-start <img>  FLASH_DRYRUN=1（默认）只模拟进度，不写设备
flash-status / flash-cancel / flash-clear
rollback-start  回滚（默认 dry-run，需 ROLLBACK_EXECUTE=1）
reboot system|recovery
wifi-reconnect / ssh-start / adb-start（调用 /usr/share/netrec 下的 hook 脚本）
log-tail [n]
# R18（后端由 R17 实现，GUI 按协议异步调用）：
wifi-scan        行 "wifi|<ssid>|<dbm>|<pct>|<security>|<freq>|<connected>" + done 行
wifi-status      wifi-status|connected=0|1|ssid=...|ip=...|gw=...|signal=<pct>
wifi-connect <ssid> <security> [psk]   同 SSID → ok|ssid=...|ip=...；不同 SSID → 保存 profile + 重启 → ok|reboot=1
wifi-disconnect  wifi-disconnect|ok|reboot=1（写 BCB + 删 profile + 重启）
```

> 已知限制：Wi-Fi 行协议用 `|` 分隔且不做转义，SSID 含 `|` 会导致字段错位（含 tab 会破坏
> `wpa_cli` 解析），这类 SSID 当前不支持；详见 `docs/wifi-gui.md` §2/§8.7。

安全默认：**FLASH_DRYRUN=1**、**ROLLBACK_EXECUTE=0**，GUI 刷写页会显示当前是
「试运行（不写设备）」还是「真实写入」。先真机验证 Wi-Fi/SSH/ADB、核对镜像与分区后
再把 `/etc/netrec/netrec.conf` 的 `FLASH_DRYRUN` 改为 0（建议真实刷写时改用 R5 的
`tools/flash-recovery.sh` 作为 hook，带 md5 回读校验）。

## 截图

`artifacts/gui-screenshots-v3/`（R18，14 张 1080x1920 PNG + `all-screens.png` 7x2
+ `wifi-screens.png` 3x2 拼图）：
`01-diagnostics` `02-images` `03-flash-progress` `04-restore` `05-settings`
`06-flash-confirm` `07-flash-done` `08-flash-error`（v2 回归）+
`09-wifi-scanning` `10-wifi-list` `11-wifi-password` `12-wifi-connecting`
`13-wifi-connected` `14-wifi-error`（Wi-Fi 6 状态）。
v2 截图保留在 `artifacts/gui-screenshots-v2/`，v1 在 `artifacts/gui-screenshots/` 作对照。
注（R22）：截图数量仍为 14；R22 未重跑 `shots`，`07-flash-done.png` 是旧版（done 页新增 ctl message 行前）；R22 回归图未随公开仓库发布。

## 修改 UI 文案 / 图标后

```sh
# 1) 改 include/ui_strings.h 或 src/*.c 里的中文；新增图标改 tools/icons.txt
# 2) 字源：vendor/downloads/NotoSansCJKsc-Regular.otf + Bold
#    （Bold 缺失时 gen-fonts.sh 会自动从宿主 NotoSansCJK-Bold.ttc 抽 SC face，
#      也可 FORCE=1 跑 fetch-vendor.sh）
bash tools/gen-fonts.sh && ./build.sh host && ./build.sh shots
make -j8 TARGET=host && ./build.sh shots
```

字体只包含 UI 实际用到的 **286** 个非 ASCII 字符（3 个正文字号 + 2 个标题字号；R22 起含 `scripts/netrec-ctl.sh` 的 ctl 中文文案）+ ASCII，
外加键盘字体 `ui_font_kb_28`（ASCII + 把 Material 图标重映射到 LVGL `LV_SYMBOL_*`
码点，保证系统键盘的退格/回车/箭头/对勾不是豆腐块）。字体 C 源约 5.8 MB；
aarch64 静态二进制约 2.02 MB：**R28/R30 构建 = 2,022,560 B，md5 `af1c4591b7f5141ee3d2b894c7c58f19`**
（R22 为 2,022,496 B / md5 `30fe73d514b33bca7ccd7c75f18b34a6`；公开仓库不跟踪 `../tools/nura/netrec-gui`，
构建镜像前需自行复制或设 `NETREC_GUI_BIN`）。最新镜像（源 `cc56846`，17,960,960 B，
md5 `8d84dabb7c0789837a1e0135907b5e08`）已内嵌该 R28/R30 二进制并在真机运行
（`reboot=1`/`state=connecting` 路径已验证）。
