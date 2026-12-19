> **R32 更新**：本文件主体保留 R14–R30 的旧版（Android 10 风格 5-tab）GUI 设计/修复记录，供历史溯源；GUI v3 的页面/交互/构建/测试与 Web 控制台见 [docs/gui-v3.md](gui-v3.md)，设备端页面细节见 [gui/README.md](../gui/README.md)。

# GUI 设计：小米 6（sagit）网络 recovery 触屏界面（R14）

> 任务 task-15 · 作者 r14-touch-gui · 2026-12-13
> R15b 更新（task-17 · r15b-gui-touch，2026-12-13）：§7.4 触摸检测/排障按真机证据重写；
> launcher 加固（等待/多源检测/mknod 自愈/探针模式/失败诊断），未改 C 代码。
> **R16 更新（task-19 · r16-gui-android10，2026-12-13）：GUI 按 Android 10 / Material
> Design 2 重做（v2），当前截图在 `artifacts/gui-screenshots-v2/`；v1 外观规格保留在
> §3 作对照，v2 规格见 §2.1。`tools/nura/netrec-gui` 已同步为 v2 二进制。**
> **R18 更新（task-21 · r18-gui-wifi，2026-12-13）：新增 Wi-Fi 扫描/连接页面
> （诊断页网络卡片 → Wi-Fi 页），backend_shell 按 R17 协议实现 wifi-scan /
> wifi-status / wifi-connect / wifi-disconnect 的异步轮询；当前截图在
> `artifacts/gui-screenshots-v3/`（14 屏 + 2 张拼图），规格见 §2.2。**
> 代码：`mi6-netrec/gui/` · 截图 v3：`mi6-netrec/artifacts/gui-screenshots-v3/`
> （v2：`artifacts/gui-screenshots-v2/`，v1：`artifacts/gui-screenshots/`）·
> 纯主机工作（未操作手机）
> 相关：`docs/distro-recovery.md`（R12 §3 GUI 落点）、
> `docs/incident-wlan-wedge.md`（恢复流程硬性要求）、`docs/nura-recovery.md`（R13 镜像）

## 0. 结论先行

1. 交付了一个**可运行、可截图、可交叉编译**的 LVGL 8.3 触屏 GUI：5 页
   （诊断 / 镜像 / 刷写 / 恢复 / 设置）+ 确认/进度/结果状态机。**v2（R16）已按
   Android 10 / Material Design 2 重做**：深色 #121212 + 圆角卡片 + Large Top App
   Bar + pill 按钮 + 5 项底部导航（选中胶囊）+ 圆形进度 + Material Icons；规格见 §2.1。
2. **host mock 已跑通并产出 8 张 1080x1920 PNG**（v2：`artifacts/gui-screenshots-v2/`；
   R18 起为 14 张，见 §2.2.6；
   含 4x2 `all-screens.png` 拼图）：诊断 / 镜像 / 刷写确认 / 刷写进度 / 刷写完成 /
   刷写失败 / 回滚重启 / 设置。与设备的唯一差别是显示/输入后端（SDL ↔ fbdev/evdev）。
3. **aarch64 静态二进制已重建（R18）**：`gui/bin/netrec-gui-aarch64`，1,988,696 B，
   md5 `12f6202df0f698192c9d6fbdf751b9be`，`ELF 64-bit ARM aarch64, statically
   linked`；已覆盖到 `tools/nura/netrec-gui`（`cmp` 一致）。qemu 下 14 帧与 host
   逐字节一致（§2.2.8）。任务要求的「Alpine
   chroot + qemu」路线在本机**不可行**（见 §5.3，缺 binfmt_misc + 无 root），实际用
   **clang 交叉 + Alpine v3.24 aarch64 musl sysroot**，并验证 aarch64 二进制在
   qemu 下渲染出的 8 帧与 x86_64 host **逐字节相同**（cmp 全部 IDENTICAL）。
4. GUI 与业务解耦：GUI 只执行 `gui/scripts/netrec-ctl.sh` 并解析 key=value；
   mock/shell 两个后端可切换。默认 **FLASH_DRYRUN=1 / ROLLBACK_EXECUTE=0**，
   真实写入必须显式打开。
5. **R18 新增了 Wi-Fi 页面**（诊断页「网络」卡片可点，加 chevron；设置页也有入口）：
   扫描（spinner + 禁用 + 状态文件轮询）、AP 列表（信号排序/锁图标/信号条/已连接徽章）、
   OPEN 确认对话框、WPA/WPA2 密码键盘（LVGL keyboard + textarea，显示/隐藏）、
   连接中遮罩、Material 错误对话框（原因 + 重试）、断开/刷新/返回。
   backend_shell 用异步子进程 + `$RUN/wifi*.state` 轮询实现（`backend_poll()` 最坏
   ~20 ms，不阻塞 UI）；mock 提供 6 个确定性 Wi-Fi 场景。截图
   `artifacts/gui-screenshots-v3/`，规格 §2.2，后端协议 §4.3。
6. 未验证项（与 v1 相同）：真机触摸（R15b 已修复 initramfs `/dev` 缺失 + launcher
   检测逻辑，待重打镜像确认；见 §7.4）、真实 dd 写入（纯主机工作，首次真机验证步骤
   见 §7）、**v2 新界面尚未在真机 fb0 上复测**（渲染路径与 v1 完全一致，风险在
   外观/点击位置，不是后端）。fbdev 显示与 GUI 启动已在 v1 真机验证（1080x1920，
   日志 `artifacts/nura-boot3/`）。触摸检测逻辑有 host fixture 测试：`./build.sh test`。

## 1. 目标与约束

**用户目标**：手机屏幕上的触摸 GUI，用来操作「无 USB 网络 recovery」流程：
Wi-Fi（开放 SSID + 静态 IP）→ ssh/adb → 选镜像 → dd 刷写 → 回滚/重启。
GUI 是这条流程的**操作面板**，不是重写 R13 的网络恢复脚本。

约束与取舍：
- 设备 1080x1920 竖屏；触摸为 rmi4 evdev；显示优先 `/dev/fb0`（Nura 6.0 内核
  `CONFIG_DRM_FBDEV_EMULATION=y`；stock/TWRP 下也有 fb0），DRM 直连留作后续可选。
- 不依赖设备上已有 GUI 栈（无 Wayland/X、无 phosh）：LVGL 软件渲染 + fbdev，
  一个静态可执行文件，放 initramfs 即可。
- 静态链接（musl），不依赖发行版 rootfs；host 上另有 SDL2 mock 方便调 UI/截图。
- 业务逻辑与 UI 分离：UI 只读 `netrec_state_t`、只调 `backend_action()`；
  所有设备知识（分区、接口、脚本路径、dd、hook）都在 `netrec-ctl.sh` / 配置里。
  以后接 hybrid TWRP recovery 还是 distro initramfs，只需换 ctl 脚本/配置。
- R12 曾建议 host 侧 GUI + 设备 tty1 状态行；用户明确要**设备触屏 GUI**，本任务按
  用户要求实现，但保留了 mock 后端以便两条路线（hybrid/distro）共用同一 UI 投资。

## 2. 目录结构

```
mi6-netrec/gui/
├── build.sh / Makefile / lv_conf.h / README.md
├── include/
│   ├── netrec.h            # 后端/状态/动作接口（UI 唯一依赖）
│   ├── platform.h          # 显示+输入 HAL（sdl / fbdev / dummy）
│   ├── frame.h             # 共享 CPU framebuffer + BMP
│   ├── ui.h                # 页面/刷新/输入 API
│   ├── ui_strings.h        # 全部中文文案（同时是字体子集来源）
│   ├── backend_util.h      # 子进程/解析/格式化工具
│   └── backend_internal.h  # 后端内部结构
├── src/
│   ├── main.c              # CLI、LVGL 初始化、主循环、--shot/--dump-state
│   ├── ui.c                # 5 屏、导航、刷新、状态机、输入映射（~1200 行）
│   ├── backend_mock.c      # 确定性 mock（截图/演示/单元调试）
│   ├── backend_shell.c     # 设备后端（fork+exec netrec-ctl.sh，解析 key=value）
│   ├── backend_common.c / backend_util.c
│   ├── frame.c             # ARGB8888 帧 + BMP writer
│   ├── platform.c
│   ├── platform/platform_sdl.c    # host：SDL2 窗口 540x960（逻辑 1080x1920）
│   ├── platform/platform_fbdev.c  # 设备：/dev/fb0 + evdev（XRGB8888/RGB565）
│   ├── platform/platform_dummy.c  # 无头：内存帧 + BMP（截图 / qemu 自检）
│   └── font/               # 生成的 CJK 子集：ui_font_cjk_{18,22,28}.c + num_44.c
├── scripts/
│   ├── netrec-ctl.sh       # ★ 设备唯一入口（status/images/flash/rollback/reboot/hook）
│   ├── netrec-gui.sh       # 解绑 fbcon + 自动找触摸 + 启动 GUI
│   └── netrec.conf.example # /etc/netrec/netrec.conf 模板
├── tools/
│   ├── gen-fonts.sh        # lv_font_conv 生成字库
│   ├── extract_chars.py    # 从 ui_strings.h + src/*.c 提取非 ASCII 字符
│   └── fetch-vendor.sh     # 拉取/裁剪 vendor（LVGL、sysroot、lld、字体）
└── vendor/                 # 不入 git（见 gui/.gitignore）：LVGL 8.3.11、Alpine sysroot、lld、字体
```

## 2.1 v2 Android 10 风格（当前版本，R16）

> task-19 · r16-gui-android10 · 2026-12-13 · 纯主机工作（未操作手机）。
> 只改 UI 层：`gui/src/ui.c`、`gui/include/ui_strings.h`、字体/图标/调色板/布局；
> `netrec_state_t`、`backend_action()`、`netrec-ctl.sh` 协议、fbdev/evdev 平台后端
> **均未改动**，因此设备侧集成方式与 §7 完全一致。

### 2.1.1 设计基准

- 设备面板固定 1080x1920；代码里定义 **1 dp = 2 px**（`DP(x)` 宏），即按
  **540x960 dp** 布局，让 Material 的 16dp 栅格 / 48dp 触摸目标 / 28sp 大标题能
  1:1 落到这块屏上（16dp=32px，48dp=96px，28sp=56px）。
- 深色主主题：背景 `#121212`，卡片 `#1E1E1E`，次级面 `#242424`/`#2C2C2C`，
  1dp 分隔线 `#2E2E2E`；文字 `#E8EAED` / `#9AA0A6` / `#5F6368`。
- 强调色 Material Blue：填充 `#1A73E8`，深色主题前景/图标 `#8AB4F8`，
  primary container `#1E3A5F`；语义色成功 `#34A853`（浅 `#81C995`）、
  警告 `#F9AB00`（浅 `#FDD663`）、错误 `#B3261E`（浅 `#F28B82`）。
- 不画阴影、不用图片资源：层级靠面底色 + 1dp 描边/分隔线，1080x1920 软渲染成本低。

### 2.1.2 字号与字体（`gui/tools/gen-fonts.sh` 生成并提交）

| 角色 | LVGL 字体变量 | 尺寸 | 实际用途 |
|---|---|---|---|
| Display | `ui_font_num_96` | 96px = 48dp | 圆形进度中央百分比（只含数字 `% . :`） |
| H1 | `ui_font_cjk_bold_56` | 56px = 28dp | 每页 Large Top App Bar 标题、结果标题 |
| H2 | `ui_font_cjk_bold_32` | 32px = 16dp | 卡片标题、强调行 |
| Body-strong | `ui_font_cjk_bold_28` | 28px = 14dp | 按钮文字、列表行标题 |
| Body | `ui_font_cjk_28` | 28px = 14dp | 行标签/值、副标题、日志正文 |
| Caption | `ui_font_cjk_24` | 24px = 12dp | 胶囊、行副标题、12dp 说明 |
| Icons | `ui_font_icon_48` / `_96` | 24dp / 48dp | Material Icons 子集（导航/按钮/行图标/hero） |

字体生成细节：
- 中文源：`vendor/downloads/NotoSansCJKsc-Regular.otf` 与 Bold 版。Bold 由
  `gui/tools/extract-ttc.py` 从宿主 `NotoSansCJK-Bold.ttc` 中抽出 SC face
  （lv_font_conv/opentype.js 不认 `.ttc` 容器）；生成过一次后缓存在 vendor 下。
- 子集：ASCII `0x20-0x7e` + `tools/extract_chars.py` 扫 `include/ui_strings.h`
  与 `src/*.c` 得到的 **~246 个中文字符**（bpp4、no-compress、no-kerning）。
- 图标：`gui/tools/icons.txt` 是唯一事实源（ASCII 字母 ↔ Material Icons 码点，
  如 `A dashboard e871`）。`tools/gen-icons.py` 同时生成 `include/ui_icons.h`
  的 `ICON_*` 宏和 lv_font_conv 的 `--range 0xE871=>0x41` 重映射参数，C 代码里
  写 `ICON_WIFI`（即 `"G"`）即可，不出现 PUA 转义。
- **改文案/加图标后必须重跑 `gui/tools/gen-fonts.sh`**；漏字会显示占位方框（v1 的
  "豆腐块"）。字体 C 源合计约 5.0 MB，让静态二进制增加约 0.54 MB。

### 2.1.3 栅格与组件规范

```
顶部状态条        64px (=32dp)   品牌 + 模式胶囊 + Wi-Fi 状态胶囊（绿底含 IP）
Large Top App Bar 192px (=96dp)  H1 + 副标题（左），可选圆形图标按钮（右）
内容区            滚动列，左右 32px 边距，卡片间距 24px
卡片              圆角 32px (=16dp)，内边距 32px，无阴影，行间 1dp 分隔线
行                普通 64-72px；可点击列表行 128-140px（≥48dp 触摸目标）
胶囊按钮          高 96px (=48dp)，radius=圆形；filled / tonal / outlined / danger
底部导航          152px (=76dp)，5 项；选中项 64x32dp 胶囊 + 蓝图标 + 白文字
进度              圆形 arc（20dp 线宽、圆头、#8AB4F8）+ 96px 百分比 + 状态说明
```

组件实现对照（都在 `gui/src/ui.c`）：
| 组件 | 实现 |
|---|---|
| 卡片/行/抬头 | `mk_card()` / `mk_row()` / `mk_kv()` / `mk_kv_icon()` / `card_head()` |
| 可点击行 | `mk_listrow()`（圆形色底图标 + 标题/副标题 + 调用方追加 pill/chevron） |
| 胶囊 | `mk_pill()` / `pill_set()`；按钮 `mk_button(icon,text,style,w,h)` + `style_button()` |
| 圆形按钮 | `mk_icon_button()`（Top App Bar 右侧刷新/重扫） |
| 圆形图标底 | `mk_circle()` / `circle_set_color()` |
| 日志/命令块 | `mk_scroll_box()` / `mk_log_label()` / `set_log()`（按行裁尾） |
| 圆形进度 | `lv_arc`（`rotation=270`，0-360°，圆头 20dp） |

### 2.1.4 8 屏截图索引（`artifacts/gui-screenshots-v2/`，R16 历史；R18 的完整 14 屏见 §2.2.6）

| 文件 | 页面 / 状态 | 内容要点 |
|---|---|---|
| `01-diagnostics.png` | 诊断（mock 全在线） | 状态条 WIFI 绿胶囊；设备/网络/服务/日志 4 张卡；底部 3 个动作按钮 |
| `02-images.png` | 镜像列表 | 数量+目录摘要卡（含「重新扫描」tonal 按钮）；3 个镜像行（圆形盘片图标、MD5 副标题、选中绿胶囊）；底部「下一步：刷写」 |
| `03-flash-progress.png` | 刷写进度 | 圆形进度 62% + 「写入中 · 试运行」；进度卡（已写入/速度/剩余）；日志卡；红色 outline「中止」 |
| `04-restore.png` | 回滚与重启 | 当前状态卡、备份卡（可用 pill + MD5）、三条图标动作行（回滚红/重启系统绿/重启 Recovery 黄）、安全提示卡 |
| `05-settings.png` | 设置（只读） | 环境/网络/路径 3 张卡，行右侧值；底部只读说明 |
| `06-flash-confirm.png` | 刷写确认 | 红色警告 banner；信息卡（镜像/大小/MD5/分区/设备/模式 + 命令预览）；确认勾选行；「写入流程」三步卡；取消/开始刷写 |
| `07-flash-done.png` | 刷写完成 | 绿色 hero 对勾 96px + 镜像/大小；已写入/速度/分区；回读日志；返回/重启设备 |
| `08-flash-error.png` | 刷写失败 | 红色 hero 错误图标 + 后端错误文本；已写入 12.4/40.0 MB；ABORT 日志；返回/重启设备 |
| `all-screens.png` | 拼图 | 4 列 x 2 行、每屏 405x720（便于整体核对布局/对齐） |

生成命令：`cd gui && ./build.sh shots`
（R18 起默认输出到 `artifacts/gui-screenshots-v3/`，14 屏 + 2 张拼图；`SHOT_DIR=` 可覆盖）。
截图由 `--backend mock --shot` 走 `platform_dummy`（无窗口，不依赖 X/Wayland）。

### 2.1.5 与 v1 的主要差异

- **主题**：`#0B1220/#142033 + 蓝边框` → Android 10 的 `#121212/#1E1E1E + 1dp 分隔线`，
  圆角统一 16dp；强调色 sky-blue → Material Blue，新增成功/警告/错误语义色与容器色。
- **顶栏**：v1 104px 品牌栏 → 64px 状态条（品牌 + 状态胶囊）+ 192px Large Top App Bar
  （每页大标题 + 副标题 + 右侧图标动作）。
- **导航**：选中块状高亮 → 图标胶囊；图标由 FontAwesome symbol 改为 Material Icons 子集。
- **字体**：18/22/28/44 → 24/28/32(bold)/56(bold)/96；H1 与正文拉开层次。
- **列表**：行内增加圆形色底图标、副标题、右侧 pill/chevron；镜像页增加目录摘要卡、
  选中态描边与底部使用提示。
- **刷写确认**：警告 banner + 信息卡（命令预览并入）+ 确认勾选行 + 三步写入流程卡，
  一屏讲清"写什么/怎么写/怎么确认"。
- **进度/结果**：进度弧+百分比重新排版（状态说明移到弧下）；结果页 hero 图标 96px；
  完成页显示镜像名+大小而不是重复副标题。
- **内存/性能**：`LV_MEM_SIZE` 768KB → 1MB；去阴影；日志只显示尾部 N 行
  （诊断 5 行 / 刷写 8 行），不再整段 tail 滚动。

### 2.1.6 aarch64 产物与验证（v2，历史；R18 的新二进制见 §2.2.8）

```
gui/bin/netrec-gui-aarch64   1,792,128 B   md5 0cfdb128c244e28a0e381f0116677126
tools/nura/netrec-gui        同字节（cmp 一致）
$ qemu-aarch64-static gui/bin/netrec-gui-aarch64 --version     → NetRecovery GUI 2.0
$ qemu-aarch64-static ... --backend mock --shot /tmp/a64        → 8 张 1080x1920 BMP
```

qemu 渲染出的 8 帧与 host x86_64 渲染结果 `cmp` 全部 IDENTICAL，说明交叉产物不只是
"能编译"：字体、图标、布局、状态机都在 aarch64 上真正跑通、与 host 逐像素一致。

### 2.1.6b 点击链路自测（`gui/tests/ui_probe.c`）

静态截图无法证明"点得到"。`./build.sh probe` 用 mock 后端 + dummy 平台跑真实
`ui.c`：按标签文字找到**可见且可点击**的控件，合成触摸事件，断言页面/后端状态
（21 项断言全 PASS）。它抓到并修掉两个截图看不出的 bug：装饰容器抢点击
（`mk_plain/mk_pill` 现在清掉 `LV_OBJ_FLAG_CLICKABLE`）、"置灰"按钮仍可点
（`style_button()` 现在同时 add/clear `LV_STATE_DISABLED`）。

### 2.1.7 真机部署注意点

- 重打镜像前：`gui/bin/netrec-gui-aarch64` → `tools/nura/netrec-gui`（`cmp` 校验）。
  `tools/build-nura-recovery.sh` 会把后者安装到镜像 `/usr/bin/netrec-gui`。
- `tools/nura/init`、`tools/nura/netrec-gui.sh` **不需要改**：仍按 `/usr/bin/netrec-gui`
  启动，fbdev/evdev/旋转参数与 v1 相同。
- 首次上真机建议先看诊断页：确认状态条 Wi-Fi 胶囊变绿、日志卡出现
  `GUI started`；触摸若偏移，按 §7.4.2 调 `--touch-rotate / --invert-*`。
- v2 只改外观：所有写操作仍由 `netrec-ctl.sh` 执行，默认 `FLASH_DRYRUN=1`。

## 2.2 Wi-Fi 页面（R18，当前版本）

> task-21 · r18-gui-wifi · 2026-12-13 · **纯主机开发（未操作手机）**。
> 后端设备侧（`netrec-ctl.sh wifi-*` 子命令 + `netrec-wifi.sh`）由 R17（task-20）
> 实现；本任务只按固定协议调用，未修改 `tools/nura/*.sh`。

### 2.2.1 入口与导航

- **诊断页「网络」卡片**：原来的 SSID 摘要行改为可点击行（右侧 chevron），点按打开
  Wi-Fi 页；IP/网关两行与卡片标题保持不变。
- **设置页「网络」卡片**底部新增「Wi-Fi 扫描与连接」列表行（图标 + 副标题 + chevron），
  同样进入 Wi-Fi 页。
- Wi-Fi 页是 `NETREC_SCREEN_WIFI`（枚举 index 5，**不是**第 6 个底部导航 tab）：
  底部导航仍显示 5 项并高亮父级「诊断」；顶部 App Bar 右侧是「刷新状态」按钮；
  底部动作栏「返回」回诊断（Android back / Esc 同样先尝试关闭对话框，再回诊断）。

### 2.2.2 页面结构（自上而下）

| 区域 | 内容 |
|---|---|
| 当前连接卡 | 圆形 Wi-Fi 图标 + SSID + `wlan0 · 信号 N%` + 状态 pill（已连接/连接中/连接失败/未连接）+ IP/网关两行；未连接时下方提示「连接后可用 SSH / ADB 与主机通信」 |
| 扫描状态行 | 扫描中转圈 + 「正在扫描附近的网络…」；完成显示「找到 N 个网络 · 按信号排序」；失败显示错误原因（红字） |
| AP 列表 | 行：图标（OPEN=Wi-Fi 绿 / 加密=锁 黄）、SSID（4b 粗体）、`WPA2 · 5 GHz · 79%` 副标题、4 格信号条、已连接绿 pill 或 chevron；按信号降序（`pct` 降序、同信号按 SSID） |
| 底部动作栏 | 返回（outlined）/ 扫描（filled；扫描中 spinner +「扫描中…」+ 置灰）/ 断开（danger，仅已连接时显示） |

### 2.2.3 交互流程

1. 进入页面（任意入口）→ 异步发 `wifi-status` 刷新顶部卡。
2. 点「扫描」→ 发 `wifi-scan`；按钮立即变「扫描中…」+ spinner 并禁用；GUI 每
   200 ms 轮询 `$RUN/wifi.scan.state` + 子进程 stdout 文件，`state=done` 后解析、
   排序并重建列表。
3. 点 AP 行：
   - **OPEN** → Material 确认对话框「连接开放网络」+ SSID + 说明，取消/连接；
   - **WEP/WPA/WPA2/WPA2/WPA3/WPA3** → 密码对话框：LVGL textarea（password mode，
     `*` 掩码）+ LVGL 系统键盘（`ui_font_kb_28`）+ 眼睛图标显示/隐藏 + 取消/连接；
     空密码点连接 → 提示「请输入密码后点「连接」」。
4. 连接中：全屏 scrim + spinner 卡片「正在连接 / `<ssid>` / 正在协商密钥并获取 IP 地址」；
   扫描按钮置灰、断开按钮隐藏。
5. 成功：关闭遮罩，顶部卡立刻显示 SSID/IP/信号（随后异步 `wifi-status` 补网关/信号）；
   列表对应行出现「已连接」pill。
6. 失败：Material 错误对话框（红底错误 hero +「连接失败」+ SSID + 后端 error 文本 +
   取消/重试）；「重试」重新打开该 AP 的密码对话框（预填上次密码，可修改）；取消则
   回页面（同一错误不会反复弹）。
7. 已连接时点「断开」→ `wifi-disconnect`；顶部卡回「未连接」、IP 清空、列表徽章清除。
8. 顶部刷新按钮 / 重新进入页面 → 异步 `wifi-status`。

### 2.2.4 状态机

GUI 状态（`netrec_state_t` 新字段）：

```
wifi: UNKNOWN/DOWN ──wifi-connect──> CONNECTING  (wifi_connecting=1, wifi_target_ssid)
                                        ├─ $RUN/wifi.state=connected → UP（ssid/ip）+ 异步 wifi-status
                                        └─ wifi.state=failed          → FAIL + wifi_error → 错误对话框
UP ──wifi-disconnect──> DOWN（清 ssid/ip/gw/signal）
wifi-scan: idle ──wifi-scan──> wifi_scanning=1 ──state=done──> wifi_scan_done=1 + wifi_aps[]（已排序）
                                             └──state=failed──> wifi_scan_failed=1 + wifi_error
每完成一次扫描 wifi_scan_seq++（UI 用它判断是否重建列表，避免每帧重建）
```

shell backend 的异步 job（同一时刻只允许一个）：

```
shell_wifi_t.kind = IDLE | SCAN | STATUS | CONNECT | DISCONNECT
轮询间隔 200 ms；超时：SCAN 25 s / CONNECT 45 s / STATUS 10 s / DISCONNECT 10 s
```

- 所有 `wifi-*` 命令都是 `fork + execvp` 后立即返回（action 同步返回 < 1 ms），
  stdout 重定向到 `$RUN/gui-wifi.out`；`backend_poll()` 只做 `waitpid(WNOHANG)` +
  读小状态文件。
- `$RUN` = `NETREC_RUN` 环境变量或 `/tmp/netrec`（与 ctl 默认一致）；GUI 在子进程里
  显式 `NETREC_RUN=<同目录>`，保证状态文件路径一致。
- 启动 scan/connect 前删除旧状态文件，避免把上一次的 `connected/failed` 误当本次结果。
- 连接/断开期间，1 s 一次的通用 `status` 轮询结果会被保存/恢复，不会把 CONNECTING
  覆盖回旧值；连接成功后再由 `wifi-status` 刷新网关/信号。
- 实测（`./build.sh shell-probe`，host fixture）：`backend_poll()` 最坏 18~22 ms，
  断言 < 100 ms；扫描/连接全程 UI 不卡顿。

### 2.2.5 后端协议（GUI ↔ `netrec-ctl.sh`，与 R17 对齐）

```
wifi-scan      stdout 逐行：
               wifi|<ssid>|<dbm>|<pct>|<security>|<freq>|<connected>
               最后一行 wifi-scan|done|count=N（失败 wifi-scan|fail|error=...）
               过程状态 $RUN/wifi.scan.state：state=scanning|done|failed, count=, error=
               security ∈ OPEN|WEP|WPA|WPA2|WPA2/WPA3|WPA3；GUI 过滤空 SSID，按 pct 降序
wifi-status    wifi-status|connected=0|1|ssid=<...>|ip=<...>|gw=<...>|signal=<pct>
wifi-connect   wifi-connect <ssid> <security> [psk]   （后台执行）
               $RUN/wifi.state: state=connecting|connected|failed, ssid=, error=, ip=
               完成时 stdout：wifi-connect|ok|ssid=...|ip=... 或 wifi-connect|fail|error=...
wifi-disconnect wifi-disconnect|ok
```

GUI 侧实现位置：`src/backend_shell.c`（协议解析 + 异步 job + 状态文件轮询）、
`src/backend_util.c`（`netrec_cmd_start/poll/kill` 非阻塞子进程）、
`src/backend_mock.c`（演示数据 / 成功与失败模拟）。

### 2.2.6 截图索引（`artifacts/gui-screenshots-v3/`）

v3 目录同时包含 v2 的 8 屏（回归对照，编号不变）+ Wi-Fi 页 6 个状态 + 2 张拼图：

| 文件 | 页面 / 状态 | 内容要点 |
|---|---|---|
| `01-diagnostics.png` … `08-flash-error.png` | v2 的 8 屏 | 回归对照；诊断页网络卡片已有 chevron，设置页网络卡片多了 Wi-Fi 入口行 |
| `09-wifi-scanning.png` | Wi-Fi · 扫描中 | 扫描按钮 spinner +「扫描中…」+ 置灰；状态行转圈；保留上次列表 |
| `10-wifi-list.png` | Wi-Fi · 列表 | 顶部已连接卡（IP/网关/信号）；「找到 7 个网络 · 按信号排序」；OPEN 绿 / 锁黄、信号条、已连接 pill |
| `11-wifi-password.png` | Wi-Fi · 密码键盘 | 密码对话框：标题/SSID·安全、掩码输入框、眼睛图标、取消/连接、LVGL 深色键盘（退格/回车/方向/对勾均为图标，无豆腐块） |
| `12-wifi-connecting.png` | Wi-Fi · 连接中 | 全屏遮罩 spinner +「正在连接 / Xiaomi_5G / 正在协商密钥并获取 IP 地址」；扫描置灰、断开隐藏 |
| `13-wifi-connected.png` | Wi-Fi · 连接成功 | 顶部卡 Xiaomi_5G + `192.168.2.50` + 信号 79%；列表对应行「已连接」；底部断开按钮出现 |
| `14-wifi-error.png` | Wi-Fi · 连接失败 | 错误对话框：红色 hero +「连接失败」+ SSID + 密码错误原因 + 取消/重试 |
| `all-screens.png` | 全部 14 屏拼图 | 7 列 x 2 行，每屏 270x480 |
| `wifi-screens.png` | Wi-Fi 6 状态拼图 | 3 列 x 2 行，每屏 540x960 |
| `aarch64-qemu-check.txt` | 产物验证证据 | size/md5/sha256、qemu --version/--list-scenarios、14/14 帧逐字节一致 |

生成命令：`cd gui && ./build.sh shots`（`SHOT_DIR=` 可覆盖输出目录）。

### 2.2.7 字体 / 图标 / 键盘

- 新增中文文案后重跑 `gui/tools/gen-fonts.sh`：CJK 子集从 231 增至 **277** 个非 ASCII
  字符（3 个正文/标题字号），无豆腐块。
- 新增 Material Icons：`visibility`(e8f4)、`visibility_off`(e8f5)、`lock`(e897)、
  `chevron_left`(e5cb)，仍由 `tools/icons.txt` 单一事实源生成。
- **键盘字体 `ui_font_kb_28`**（新增）：ASCII + 把 Material 图标重映射到 LVGL
  `LV_SYMBOL_*` 码点（F55A 退格 / F053 左 / F054 右 / F00C 对勾 / F8A2 回车 /
  F11C 键盘）。`lv_conf.h` 打开 `LV_USE_KEYBOARD=1`、`LV_USE_TEXTAREA=1`（此前为 0），
  textarea 密码掩码字符用 ASCII `*`（`lv_textarea_set_password_bullet`），避免缺字形。
- 字体 C 源合计约 5.1 MB；aarch64 二进制因此从 1,792,128 B 增至 1,988,696 B。

### 2.2.8 aarch64 产物与验证（R18）

```
gui/bin/netrec-gui-aarch64   1,988,696 B   md5 12f6202df0f698192c9d6fbdf751b9be
                             sha256 0ebef6570c17e39fb73fd09b1f816622c1fc27d3610c58bb56540e531a4bfd51
tools/nura/netrec-gui        同字节（cmp 一致）
$ qemu-aarch64-static gui/bin/netrec-gui-aarch64 --version          → NetRecovery GUI 2.0
$ qemu-aarch64-static ... --list-scenarios | wc -l                  → 14
$ qemu-aarch64-static ... --backend mock --shot <dir>               → 14 张 1080x1920 BMP
```

qemu（8.2.2）下 aarch64 渲染的 14 帧与 host x86_64 逐字节 `cmp` **全部一致**
（含键盘/对话框/中文字体），见 `artifacts/gui-screenshots-v3/aarch64-qemu-check.txt`。
另用 qemu + fixture `netrec-ctl.sh` 跑通 shell 后端 `--dump-state`（aarch64 上
fork/exec host 脚本、解析 status 正常）。

### 2.2.9 测试与证据

- `./build.sh probe`：UI 点击链路（mock + dummy 平台）新增 Wi-Fi 用例：
  点网络卡片进 Wi-Fi 页 → 扫描 → 列表出现 → 点 WPA AP 弹密码框 → Esc 关闭 →
  断开 → 点 OPEN AP 弹确认框 → 取消 → 返回诊断；30 项断言全 PASS。
- `./build.sh shell-probe`（新增）：`backend_shell` + `tests/fixtures/netrec-ctl-stub.sh`
  验证协议解析：scan 结果排序/隐藏 SSID 过滤、错误密码 → FAIL+error、正确密码 →
  UP+IP、断开清 IP、`backend_poll()` 最坏 < 100 ms（22 项断言全 PASS）。
- `./build.sh test`：launcher 触摸检测 37 项不回归。

### 2.2.10 真机部署 / 验证要点与已知限制

- 部署：`gui/bin/netrec-gui-aarch64` → `tools/nura/netrec-gui`（`cmp` 一致），
  `tools/build-nura-recovery.sh` 打进镜像即可；**launcher/init 无需改动**。
  前提是镜像里的 `netrec-ctl.sh` 已含 R17 的 `wifi-*` 子命令，否则页面会提示
  「无法启动扫描：netrec-ctl.sh 不可用」。
- 首测顺序：诊断页 → 点网络卡片 → 顶部卡应显示既有连接（netrec-net.sh 的静态 IP）→
  扫描 → 连一个 WPA2 AP → 看 IP/网关 → 断开 → 再连；失败时看错误文本是否来自 ctl。
- 扫描期间 wlan0 会短暂 busy（`iw scan`），当前连接可能短暂抖动；GUI 保留旧列表避免闪烁。
- 密码只存在于进程内存 + execv 命令行（`/proc/<pid>/cmdline` 可见，recovery 单用户
  环境可接受）；GUI 自身不落盘，ctl 若要持久化须自行加密/说明（见 R17 文档）。
- 限制：同一时刻只有一个 wifi job（连接中不允许扫描）；页面停留时不轮询
  `wifi-status`（靠 1 s 的 `status` 兜底，ctl 需在 status 中报 wifi/ssid/ip）；
  扫描结果不跨页面/进程保存（每次进入需重新扫描）。

## 3. UI 规格（1080x1920）— v1 旧外观，历史对照

> 以下是 R14/R15b 的 v1 外观（sky-blue 深色主题），已由 §2.1 的 v2
> Android 10 风格取代；保留用于对照截图与回归判断。

整体：深色主题（`#0B1220` 底 / `#142033` 卡片 / `#38BDF8` 强调色），
顶部状态栏 104px，底部 5 标签导航 150px，内容区 1032x1624。
字号：CJK 18（小字）/22（正文）/28（标题），进度大数字 44（纯 ASCII 数字字体）。

| 页 | 内容 | 交互 |
|---|---|---|
| ① 诊断 | 设备卡（内核/模式/目标分区）、网络卡（状态 pill/SSID/IP/网关/网卡/信号）、服务卡（SSH/ADB/ADB 地址）、日志卡（tail，可滚动） | 重连 Wi-Fi / 启动 SSH / 启动 ADB / 刷新 |
| ② 镜像 | 镜像目录、数量、重新扫描、列表（名称/大小/MD5/选中态） | 点行选中；「下一步：刷写」→ 刷写页 |
| ③ 刷写 | 三态：确认（红色警告 + 镜像/分区/设备/模式 + 「我已核对」勾选 + 将执行命令预览）→ 进度（弧形 62% + 已写入/速度/剩余 + 日志）→ 结果（成功/失败图标、回读日志、重启/返回） | 勾选后才可开始；中止；返回 |
| ④ 恢复 | 当前环境/boot 状态、备份镜像（名称/MD5/可用性）、三个大按钮（回滚 stock recovery / 重启到系统 / 重启到 Recovery）、三条安全提示 | 回滚默认 dry-run；重启直接执行 |
| ⑤ 设置 | 只读：设备/内核/当前 IP、配置文件、SSID/静态 IP/网关、SSH/ADB 端口、镜像目录、脚本目录、日志文件、目标分区设备、后端、显示、版本 | 无写入（改配置请编辑文件） |

输入映射（`ui_input()`）：
- 触摸：单点 tap 触发按钮；在可滚动容器（日志/镜像列表）上拖动由 LVGL 处理滚动。
- 键盘兜底（host SDL / 设备音量键）：`←/→` 或 `↑/↓` 翻页，`Enter` 当前页主操作，
  `Esc/Back` 回诊断页（在诊断页再按=退出），数字 `1–5` 直达页面。
- fbdev 后端把 `KEY_VOLUMEUP→Enter`、`KEY_VOLUMEDOWN→Next`、`KEY_BACK→Back`。

## 4. 状态机与后端接口

### 4.1 状态机

```
Wi-Fi : UNKNOWN → DOWN → CONNECTING → UP
                              └→ FAIL（重试 / 用户点"重连 Wi-Fi"）
Wi-Fi 页（R18，扫描/连接目标 AP 的选择与密码键盘）见 §2.2.4——
  扫描列表与 connect 目标都是 netrec_state_t 的 wifi_* 扩展字段。
Flash : IDLE → ARMED ──(勾选+开始)──→ RUNNING → DONE
                  ↑                        └→ ERROR（中止/失败）
                  └──────── dismiss ←──────┘
Rollback: idle → running → done（失败时 done+错误文案）
```

`netrec_state_t`（`include/netrec.h`）里所有字段都由后端填，UI 只读。
`tick` 字段仅用于调试；主循环用整结构 memcmp 判断是否需要 `ui_refresh()`。

### 4.2 后端接口（`netrec.h`）

```c
netrec_backend_t *backend_create_mock(int argc, char **argv);
netrec_backend_t *backend_create_shell(int argc, char **argv);
void backend_poll(netrec_backend_t *b, netrec_state_t *st);
int  backend_action(netrec_backend_t *b, netrec_state_t *st,
                    netrec_action_t act, const char *arg);
```

动作：`REFRESH / RESCAN / WIFI_RECONNECT / WIFI_SCAN / WIFI_STATUS /
WIFI_CONNECT / WIFI_DISCONNECT / SSH_START / ADB_START / SELECT_IMAGE /
FLASH_ARM / FLASH_START / FLASH_CANCEL / FLASH_DISMISS / ROLLBACK_START /
REBOOT_SYSTEM / REBOOT_RECOVERY / QUIT`。

R18 新增的 4 个 Wi-Fi 动作（`backend_shell` 里是异步 job，不阻塞 UI）：
- `WIFI_SCAN`：`netrec-ctl.sh wifi-scan`，完成结果写入 `st->wifi_aps[]` / `wifi_scan_*`；
- `WIFI_STATUS`：`netrec-ctl.sh wifi-status`，刷新 ssid/ip/gateway/signal；
- `WIFI_CONNECT`：arg = `ssid<TAB>security<TAB>psk`（OPEN 时 psk 为空），后台连接；
- `WIFI_DISCONNECT`：断开并清空连接字段。

- `backend_mock`：确定性状态机（Wi-Fi 连接 2 s、刷写 18.4 MB/s、回滚 2.5 s），
  `--shot` 截图模式用它固定 5+3 个场景。
- `backend_shell`：设备真后端。每 1 s `netrec-ctl.sh status`、每 5 s `images`、
  刷写时每 300 ms `flash-status`、每 1.5 s `log-tail`；用 fork+execvp 调用脚本
  （不经过 shell，避免镜像路径/参数的引号转义问题）。

### 4.3 `netrec-ctl.sh` 协议（设备侧唯一接口）

```
status        key=value：mode/device/kernel/target_part/target_dev/images_dir/
              scripts_dir/log_file/config_file/wifi/ssid/ip/gateway/iface/
              wifi_signal/ssh_up/adb_up/ssh_port/adb_port/flash_dryrun/cfg_*/
              uptime/free_space/rollback_*
images        行格式 image|<name>|<size>|<md5|->|<path>|<mtime>，md5 有缓存
scan-images   清 md5 缓存重算
flash-start <path> / flash-status / flash-cancel / flash-clear
rollback-start       默认 dry-run；ROLLBACK_EXECUTE=1 且存在 hook 才真回滚
reboot system|recovery   recovery 时先向 misc 分区写 "boot-recovery"
wifi-reconnect / ssh-start / adb-start   调用 /usr/share/netrec/*.sh hook
log-tail [n]

# R18 新增（协议由 R17 在设备侧实现，GUI 只按此调用）：
wifi-scan          stdout: wifi|<ssid>|<dbm>|<pct>|<security>|<freq>|<connected>
                   最后一行 wifi-scan|done|count=N（失败 wifi-scan|fail|error=...）
                   $RUN/wifi.scan.state: state=scanning|done|failed, count=, error=
wifi-status        wifi-status|connected=0|1|ssid=...|ip=...|gw=...|signal=<pct>
wifi-connect <ssid> <security> [psk]
                   后台执行；$RUN/wifi.state: state=connecting|connected|failed,
                   ssid=, error=, ip=；完成 stdout wifi-connect|ok|...|fail|...
wifi-disconnect    wifi-disconnect|ok
```

`$RUN` = `NETREC_RUN` 或 `/tmp/netrec`。GUI 侧解析/轮询实现见 §2.2.5，超时与
非阻塞保证见 §2.2.4。

镜像 md5：`$RUN/md5.cache` 按 `path|size|mtime` 缓存；首次扫描 64MB 镜像约
0.2–0.5 s（GUI 每 5 s 后台轮询，暂时接受；可后续异步化）。
刷写：`FLASH_DRYRUN=1`（默认）以 40 MB/s 模拟进度写 `/tmp/netrec/flash.state`；
`=0` 时按 4 MiB 分块 `dd conv=fsync` 并逐块更新进度。**真实写入前必须人工核对
镜像 md5 与目标分区**；建议后续把真实写入换成 R5 的 `tools/flash-recovery.sh`
（带写前 md5、写后回读校验）作为 hook。

配置 `/etc/netrec/netrec.conf` 见 `gui/scripts/netrec.conf.example`。

## 5. 构建

### 5.1 host mock（gcc + SDL2）

```sh
cd mi6-netrec/gui
./tools/fetch-vendor.sh     # 首次：LVGL 8.3.11 + lv_font_conv + sysroot + lld + 字体
./tools/gen-fonts.sh        # 文案/图标变动后重建字体（Noto SC 子集 + Material Icons）
./build.sh host             # -> bin/netrec-gui-host  (gcc, SDL2, 3,795,424 B)
./build.sh shots            # -> ../artifacts/gui-screenshots-v3/*.png（14 屏 + 2 拼图）
./build.sh run              # 交互窗口 540x960（逻辑 1080x1920）
./build.sh test             # launcher 触摸检测 fixture 测试（37 项，无需硬件/手机）
./build.sh probe            # 点击链路冒烟测试（v2 导航/选行/门禁/刷写/回滚 + R18 Wi-Fi 流程，30 项断言）
./build.sh shell-probe      # R18 新增：backend_shell Wi-Fi 协议/异步轮询测试（22 项断言）
```

`./build.sh test` 只跑 `gui/tests/test-netrec-gui.sh`（假 /sys、/proc、/dev fixture），
可用 `NETREC_TEST_ALT_SH=/usr/lib/initcpio/busybox` 追加在设备同款 busybox ash 下复测。

截图走 `platform_dummy`（无窗口，不依赖 X/Wayland），BMP 经 ffmpeg 转 PNG：
`01-diagnostics … 08-flash-error`（v2 8 屏，回归对照）+
`09-wifi-scanning / 10-wifi-list / 11-wifi-password / 12-wifi-connecting /
13-wifi-connected / 14-wifi-error`（R18 Wi-Fi 6 状态）；另生成 7x2 拼图
`all-screens.png`（R18 起为 7x2、每屏 270x480）与 `wifi-screens.png`
（Wi-Fi 6 状态 3x2、每屏 540x960）。默认输出目录为 `artifacts/gui-screenshots-v3/`
（`SHOT_DIR=` 可覆盖）。

字体/图标生成（v2 新增，只需在 host 跑）：
- `tools/gen-fonts.sh` 调 `vendor/fontconv`（lv_font_conv）生成 6 个 CJK 尺寸
  （24/28/bold28/bold32/bold56/num96）+ 2 个 Material 图标字体（48/96）到
  `gui/src/font/`，同时刷新 `gui/include/ui_icons.h`；
- Bold 源 `NotoSansCJKsc-Bold.otf` 由 `tools/extract-ttc.py` 从宿主
  `/usr/share/fonts/noto-cjk/NotoSansCJK-Bold.ttc` 抽出 SC face（.ttc 不被
  opentype.js 支持）；Regular 源在 `vendor/downloads/`；
- 图标映射在 `tools/icons.txt`，新增图标 = 加一行 + 重跑 `gen-fonts.sh`。

### 5.2 aarch64 静态二进制（实际采用）

```sh
./build.sh aarch64          # -> bin/netrec-gui-aarch64
file bin/netrec-gui-aarch64
# ELF 64-bit LSB executable, ARM aarch64, statically linked, BuildID=13e1a910...
```

做法：
1. **交叉编译器**：host `clang 23.1.7`，`--target=aarch64-linux-musl`。
2. **sysroot**：Alpine v3.24 `main/aarch64` 包（`fetch-vendor.sh` 按 APKINDEX
   自动解析版本，本次为）：
   - `musl 1.2.6-r3`、`musl-dev 1.2.6-r3`（crt1.o/libc.a/头文件）
   - `linux-headers 7.0.0-r1`（`linux/fb.h`、`linux/input.h`）
   - `libgcc-static 15.2.0-r5`（libgcc.a）+ `gcc 15.2.0-r5`（crtbeginT.o/crtend.o/libgcc_eh.a）
3. **链接器**：Arch 的 clang 不附带 `ld.lld`，从 Arch extra 包
   `lld-23.1.7-1` 解包出 `ld.lld`（依赖包内 `liblld*.so`），用
   `gui/vendor/toolchain/bin/ld.lld` 包装脚本 + `PATH` 提供；链接参数
   `-static -fuse-ld=lld -B<gccdir> -L<gccdir> -lm`。
4. 产物（v2）1,792,128 B，md5 `0cfdb128c244e28a0e381f0116677126`，未 strip；
   `llvm-strip` 可再省 ~400 KB（当前保留符号便于现场排查）。v1 为 1,255,952 B，
   增量来自 v2 字体（H1 56px bold 等）。

**验证（qemu-aarch64-static，主机用户态）**：

```
$ qemu-aarch64-static bin/netrec-gui-aarch64 --version   → NetRecovery GUI 2.0
$ qemu-aarch64-static bin/netrec-gui-aarch64 --backend mock --shot /tmp/a64
  saved 8 张 1080x1920 bmp
$ cmp /tmp/a64/*.bmp <host 渲染>   → 8 张全部 IDENTICAL（v2 实测）
```

→ 说明交叉产物不是"能编译"而已：GUI 渲染路径、字体、状态机都在 aarch64 上真正跑通。

### 5.3 Alpine chroot + qemu 路线为什么没走（卡点记录）

任务建议 `apk.static + qemu-aarch64-static` 用户态 chroot 装 `build-base` 后编
LVGL。本机实测**不可行**：

- `/proc/sys/fs/binfmt_misc` **不存在**（内核未提供/未注册 qemu 处理器）→
  aarch64 ELF 不能被内核透明执行；chroot 里跑 `gcc`（x86_64 二进制跑不了）或
  aarch64 `gcc`（需要 binfmt 才能被 exec）都到不了编译阶段；GCC 驱动还会再
  exec `cc1/as/collect2`，即使手工用 `qemu-aarch64-static /usr/bin/gcc` 启动，
  子进程 exec 也会失败（ENOEXEC）。
- 注册 binfmt_misc、mount、chroot 需要 **root**；本会话 uid=1000，`sudo` 被
  `no_new_privs` 禁止（`sudo: 已设置"no new privileges"标志`）。`unshare -r`
  可以拿到 userns root，但 binfmt 注册是初始命名空间全局状态，无法在 userns 内完成。
- R12/R13 用的只是 `apk.static`（x86_64）做**离线解包**（不执行 aarch64 程序），
  所以当时没暴露这个问题。

`./build.sh chroot` 会明确打印上述卡点并退出。**替代方案（已实现）**：
clang 交叉 + 预解包 Alpine sysroot（§5.2）——不需要执行任何 aarch64 工具链，
产物同样是真正的静态 aarch64 二进制，可复现、无 root 依赖。其他备选（未采用）：
下载 musl.cc 预编译 aarch64-linux-musl-cross 工具链（~100MB，国内网络慢）、
或等发行版 rootfs 起来后在设备上原生 gcc 编译（更慢且需要能先联网）。

## 6. vendor 依赖与可复现性

`vendor/` 全部不入 git（`gui/.gitignore`），`tools/fetch-vendor.sh` 一键重建：
- LVGL **8.3.11**：gitee 镜像 `gitee.com/mirrors/lvgl`（国内快，实测 25 MB/0.3 s），
  GitHub 直连为备用；解包后裁剪到 `src + lvgl.h + lv_conf_template.h`，再删掉
  不用的内置字库 → **5.6 MB**（原 99 MB）。
- `lv_font_conv`（npm，只有改文案时才需要）。
- Alpine aarch64 sysroot（aliyun 镜像，按 APKINDEX 解析版本）。
- Arch `lld` 包（aliyun 镜像）。
- Noto Sans SC 字体（生成字库用；生成的 `src/font/*.c` 已提交，正常构建不需要字体）。

CJK 字库：`tools/gen-fonts.sh` 用 `tools/extract_chars.py` 从
`ui_strings.h + src/*.c` 提取全部非 ASCII 字符（本次 **231 字**），生成 18/22/28
三个字号 + 纯 ASCII 44 数字字体，共 1.3 MB C 源；LVGL 内置 Montserrat 只用于
`LV_SYMBOL_*` 图标。改中文文案后必须重新生成，否则会显示豆腐块。

## 7. 真机集成方案（R13 Nura recovery 镜像）

> 前提：纯主机工作，以上均**未在真机验证**；本节是给 lead/用户的首测步骤。

### 7.1 放进 initramfs

R13 正在组装 `artifacts/nura/netrec-nura.img`（kernel+dtb+最小 initramfs）。
在 initramfs 打包前加入（路径可调，只要求 ctl 与 GUI 能互相找到）：

```
<initramfs>/
├── usr/bin/netrec-gui                      ← gui/bin/netrec-gui-aarch64
├── usr/share/netrec/
│   ├── netrec-ctl.sh                       ← gui/scripts/netrec-ctl.sh
│   ├── netrec-gui.sh                       ← gui/scripts/netrec-gui.sh
│   └── wifi-start.sh / ssh-start.sh / adb-start.sh   ← R13 的网络/服务脚本
└── etc/netrec/netrec.conf                  ← gui/scripts/netrec.conf.example
```

init 脚本（R13 的 /init 或 90-netrec 脚本）在 devtmpfs/proc/sys mount 完成后：

```sh
mkdir -p /tmp/netrec
# 1) 起网络（R13 既有流程：modem/tqftpserv/rmtfs → wpa_supplicant → 静态 IP）
/usr/share/netrec/wifi-start.sh &
/usr/share/netrec/ssh-start.sh &
/usr/share/netrec/adb-start.sh &
# 2) 起 GUI（后台；先起也可以，GUI 显示"连接中"并在 ctl 轮询后自动更新）
/usr/share/netrec/netrec-gui.sh &
```

GUI 不假设网络已就绪；它每 1 s 读一次 status，所以**先起 GUI 更方便观察**。
唯一硬依赖是 `/dev/fb0` 存在（见 7.2）。

### 7.2 fb console 冲突（必须处理）

Nura 内核有 `CONFIG_FRAMEBUFFER_CONSOLE=y + DRM_FBDEV_EMULATION=y`，R12 已验证
`console=tty1` 能在 panel 上出文字控制台。问题是：**fbcon 会在内核 printk 时
直接画到同一块 framebuffer**，把 GUI 覆盖花。

处理顺序（`netrec-gui.sh` 已实现 1–2，失败不阻塞）：
1. 启动 GUI 前解绑 fbcon：`for v in /sys/class/vtconsole/vtcon*; do
   case "$(cat $v/name)" in *framebuffer*) echo 0 > $v/bind;; esac; done`；
2. `echo 0 > /sys/class/graphics/fbcon/cursor_blink`（若存在）；
3. 内核 cmdline 建议加 `vt.global_cursor_default=0`、`quiet loglevel=3`，
   但**保留 `console=tty1`** 用于首测看启动日志（GUI 起来后再解绑）；
4. 如果 `vtconsole` 不存在（fbcon 未编译），把 kernel cmdline 改成
   `console=tty0` 或 `console=ttyS0`（pmOS 设备通常没有串口，用 pstore 取日志）；
5. GUI 退出/崩溃时不恢复 fbcon（recovery 场景直接重启）。

### 7.3 显示：fbdev 优先，DRM 可选

- GUI 打开 `/dev/fb0`，`FBIOGET_VSCREENINFO` 读取真实分辨率/bpp，
  支持 **32bpp XRGB8888**（DRM fbdev 模拟）与 **16bpp RGB565**（simplefb 等），
  行对齐用 `finfo.line_length`，只按脏矩形写像素（不整屏刷新）。
- 1080x1920x32bpp 单帧 8.3 MB；LVGL 用两个 1080x240 的部分缓冲区（约 2 MB 内存），
  刷新只覆盖脏区，写 fb 是 CPU memcpy 级别。
- 目前**未做 page flip**（同 TWRP minui 的做法：直接写显示中的 buffer）。
  如出现撕裂，可在 `yres_virtual >= 2*yres` 时用 `FBIOPAN_DISPLAY` 双缓冲
  （`platform_fbdev.c` 预留了 rotate 字段，实现约 30 行）。
- 若某些内核只有 DRM 没有 fb0：需要加 `platform_drm.c`（libdrm + dumb buffer +
  drmModePageFlip），本次未实现；R12 的 Nura 6.0 内核确认有 fbdev 模拟，
  所以优先按 fb0 走，DRM 留作 Plan B。

### 7.4 触摸（rmi4 evdev）：检测流程与排障（R15b 重写）

**真机证据（2026-12-13，`artifacts/nura-boot3/`、`artifacts/nura-boot4/`）**：
GUI 进程与 fbdev 显示正常（1080x1920），但日志是
`netrec-gui: ... touch=none` + `[platform] no evdev touchscreen found`
→ 无触摸。同一启动的 dmesg 显示 rmi4 在 17 s 已注册
`Synaptics S3330`（input4）/ `rmi4-00.fn1a`（input5），而 GUI 在约 230 s 才启动，
所以不是时序问题：该次启动 **`/dev/input` 没有可用的 event 节点**、
`/sys/class` 也为空（boot4 日志 `sysfs: classes=0`），即 initramfs 的
`/proc` `/sys` `/dev` 挂载不完整（lead 已在 `/init` 修复并加挂载校验）。
另外旧 launcher 的名字匹配有大小写 bug：`*synaptics*` 匹配不到
`Synaptics S3330`，而 `*rmi4*` 会命中非触摸的 `rmi4-00.fn1a`（没有 ABS 轴）。
R15b 的 launcher 已按下面流程加固（只改 shell，未改 C 代码）。

#### 7.4.1 launcher 检测流程（`gui/scripts/netrec-gui.sh`）

1. **等待**：`/dev/input/event*` 最多等 `NETREC_TOUCH_WAIT` 秒（默认 20 s，
   满足 ≤20 s 要求），每秒重试；设备出现前不会提前失败。
2. **候选来源**（按优先级自动降级）：
   a. sysfs：`/sys/class/input/event*/device/{name,capabilities/abs}` +
      `event*/dev` 里的 major:minor；
   b. `/proc/bus/input/devices`（sysfs 未挂载时）；
   c. `/dev/input/by-path/*event*`（前两者都不可用时的最后手段）。
3. **打分选设备**：设备名大小写不敏感匹配（touch 类关键词 +60、`rmi4` 类 +30），
   ABS 能力位图非零 +60，`/dev` 节点已存在 +5；按键/电源键/传感器/无线等明显
   非触摸设备名直接排除（-100）。**得分 ≥80 才传 `--touch`**——所以
   `rmi4-00.fn1a`（无 ABS）不会被误选，`Synaptics S3330`（有 ABS）会被选中。
4. **节点自愈**：选中的 `/dev/input/eventN` 不存在、但 sysfs 有 major:minor 时，
   launcher 用 `mknod` 补建（initramfs `/dev` 不完整时的兜底）。
5. **失败兜底**：检测失败时把候选表 + 挂载状态 + `/dev/input` 列表 +
   `/proc/bus/input/devices` 摘要 + dmesg input 行写进 `NETREC_GUI_LOG`
   （默认 `/cache/nura-gui.log`），然后**不带 `--touch`** 启动 GUI，让它
   `platform_fbdev.c` 内置的 evdev ABS 扫描再试一次。
6. **覆盖**：`NETREC_TOUCH=/dev/input/eventN` 优先于自动检测（首测强制指定用）。

launcher 只负责"传一个已验证的节点"；GUI 二进制的内置扫描
（遍历 event0..31，用 `EVIOCGABS` 找 ABS_MT/ABS 轴）保留为纯兜底，两者不冲突。
**R15b 未改任何 C 代码，`aarch64` 静态二进制不需要重编**；镜像重打时
`tools/build-nura-recovery.sh` 会从 `tools/nura/netrec-gui.sh` 安装新 launcher
（两份 launcher 必须一致，`./build.sh test` 会校验）。

launcher 可选环境变量：

| 变量 | 默认 | 说明 |
|---|---|---|
| `NETREC_TOUCH` | 空 | 强制触摸节点（覆盖自动检测） |
| `NETREC_TOUCH_WAIT` | 20 | 触摸等待秒数（≤20 s） |
| `NETREC_FB_WAIT` | 15 | `/dev/fb0` 等待秒数 |
| `NETREC_GUI_LOG` | `/cache/nura-gui.log` | launcher + GUI 日志（/cache 不可写时退 /tmp） |
| `NETREC_GUI_ARGS` | 空 | 追加 GUI 参数（校准用，如 `--touch-rotate 90`） |
| `NETREC_GUI_PROBE` | 0 | `=1` 只做检测并打印报告，不启 GUI、不动 fbcon |
| `NETREC_GUI_DEBUG` | 0 | `=1` 成功时也把候选表写进日志 |
| `NETREC_SYSFS_ROOT` / `NETREC_PROC_ROOT` / `NETREC_DEV_ROOT` | `/sys` `/proc` `/dev` | 主机测试/取证用替代根 |

#### 7.4.2 校准：方向/轴反了怎么办

先按 `rotate=0` 首测；如果点击位置偏移/镜像，按顺序试（每次只改一个参数；
`pkill netrec-gui` 后 init 监督循环会自动重启）：

```sh
# 只跑 launcher 检测、不启 GUI（安全，不动显示）：
NETREC_GUI_PROBE=1 /usr/share/netrec/netrec-gui.sh

# 强制节点 + 试旋转（再试 180 / 270；轴反向再加 --invert-x / --invert-y）：
NETREC_TOUCH=/dev/input/event4 NETREC_GUI_ARGS="--touch-rotate 90" \
    /usr/share/netrec/netrec-gui.sh
```

校准值确定后写进 `/etc/netrec/netrec.conf` 的 `NETREC_GUI_ARGS`（或 init 启动
launcher 那行的环境变量），再重打镜像。触摸坐标映射逻辑在
`platform_fbdev.c` 的 `touch_map()`（归一化 0..1000 → 显示分辨率）。

#### 7.4.3 排障命令（镜像里没有 evtest）

```sh
# 1) 设备节点在不在（/dev/input 为空 = devtmpfs 没挂上）
ls -l /dev/input/
mount | grep ' /dev '

# 2) 内核认识的输入设备（名字/事件号/ABS 能力）
cat /proc/bus/input/devices
for e in /sys/class/input/event*; do
    echo "$e: $(cat "$e/device/name" 2>/dev/null)"
done
cat /sys/class/input/event4/device/capabilities/abs    # 非 0 = 有 ABS 轴

# 3) 没有 evtest 时读原始事件（struct input_event = 24 B 小端）
dd if=/dev/input/event4 bs=24 count=8 2>/dev/null | od -An -tx1
# 手指按住屏幕时重复执行，应看到 type=0003（EV_ABS）事件

# 4) launcher 自己的检测报告（不启 GUI、不动 fbcon）
NETREC_GUI_PROBE=1 /usr/share/netrec/netrec-gui.sh
# 成功样例：
#   touch: candidate event4 name="Synaptics S3330" abs=yes node=yes score=125 src=sysfs
#   touch: selected /dev/input/event4 (... source=sysfs after 0s)
# 失败样例（/dev 没挂上）：
#   diag: /dev/input MISSING (devtmpfs not mounted? mount -t devtmpfs devtmpfs /dev)

# 5) launcher + GUI 日志（持久化，回 Android 后仍在）
cat /cache/nura-gui.log
```

#### 7.4.4 与 init 的配合

`/init` 在网络 bring-up 后启动 GUI，并在监督循环里检测进程消失后重启；launcher
每次重启都会重新等待/检测触摸，所以 rmi4 晚注册也能恢复。**前提是 `/init` 先
创建并挂载 `/proc` `/sys` `/dev`**（R15b 已修：mkdir 挂载点 + 挂载后校验）；
`mknod` 自愈只能补 `/dev` 节点，补不了没挂载的 `/proc`/`/sys`，而
`NETREC_GUI_PROBE` 的 `diag:` 行会直接指出哪个没挂。

### 7.5 与 R13 镜像的拼接步骤（示意）

> 实际镜像构建脚本 `tools/build-nura-recovery.sh` 是从 `tools/nura/` 下的副本安装的，
> 所以改 launcher 后必须同步两份（`cp gui/scripts/netrec-gui.sh tools/nura/`），
> `./build.sh test` 会做逐字节一致性校验。**R15b 只改 launcher，无需重编 aarch64 二进制。**

```sh
# 假设 R13 已解包 initramfs 到 <initrd>/
install -D -m755 gui/bin/netrec-gui-aarch64      <initrd>/usr/bin/netrec-gui
install -D -m755 gui/scripts/netrec-ctl.sh       <initrd>/usr/share/netrec/netrec-ctl.sh
install -D -m755 gui/scripts/netrec-gui.sh       <initrd>/usr/share/netrec/netrec-gui.sh
install -D -m644 gui/scripts/netrec.conf.example <initrd>/etc/netrec/netrec.conf
# 在 <initrd>/init（或 R13 的 hook 脚本）末尾追加 7.1 的 4 行启动命令
# 重新打包 initramfs + bootimg.py 拼 recovery.img（R13 流程）
```

体积影响：GUI 1.2 MB + ctl 脚本 16 KB + 配置 2 KB（在 recovery 槽 64 MB 预算里
可忽略；gzip 后约 +0.5 MB）。

### 7.6 首测观察点（1 分钟内）

| 时间 | 期望 |
|---|---|
| 0–3 s | 内核启动，tty1 出字；`msm.ko` 加载后 panel 点亮、`/dev/fb0` 出现 |
| ~3–5 s | 内核启动，tty1 出字；`msm.ko` 加载后 panel 点亮、`/dev/fb0` 出现 |
| ~17 s | rmi4 注册 `Synaptics S3330`（input4）/ `rmi4-00.fn1a`（input5） |
| ~180–240 s | R13 网络 bring-up 结束后 launcher 启动：解绑 fbcon，GUI 出现（顶部"网络恢复 Mi 6·sagit"，诊断页显示未连接/连接中） |
| 任意 | 点"镜像"应列出 `/images/*.img`；点行选中；"下一步：刷写"进入确认页（默认"试运行（不写设备）"） |
| 触摸无效 | 先 `NETREC_GUI_PROBE=1 /usr/share/netrec/netrec-gui.sh` 看候选表/diag；`ls -l /dev/input/`、`cat /proc/bus/input/devices`；`NETREC_TOUCH=/dev/input/event4` 强制；再按 §7.4.2 校 rotate/invert |
| 失败 | 黑屏但 SSH 通 → `cat /cache/nura-gui.log`（launcher+GUI 日志）；无 fb0 → `ls /dev/fb*`、`dmesg | grep -i drm`（Nura 6.0 显示从 ~180 s 才出来，注意等待） |

失败回滚：boot 分区未动，长按电源 10–15 s 强制重启回 Android；recovery 槽可随时
从 Android root 用备份 `recovery.img` dd 回去（R5 流程）。

## 8. 风险与未验证项

| # | 风险 | 影响 | 缓解 |
|---|---|---|---|
| 1 | 真机 fb0 不存在/时序太晚 | GUI 起不来（黑屏） | launcher 等 fb0 最多 15 s（`NETREC_FB_WAIT`）；R12/Nura 6.0 已确认有 fbdev 模拟；备用 tty1 状态行 |
| 2 | rmi4 触摸轴方向/范围未知 | 点不准/反方向 | `--touch-rotate/invert` 参数 + §7.4.2 手动校准；无触摸时仍可用音量键/SSH |
| 3 | 真实 dd 写入未验证（dry-run 默认） | 误刷风险 | 默认 dry-run；真实写入前核对 md5 + 目标分区；建议接 R5 `flash-recovery.sh` 做回读校验 |
| 4 | 刷写页 md5 只显示不强制校验 | 镜像损坏仍可能写入 | ctl 在 flash-start 里已算 md5；后续在 ctl 中加"写前 md5 校验、写后回读比对"（R5 脚本已有，可直接 hook） |
| 5 | 1080x1920 软件渲染 CPU/内存占用未实测 | 界面卡顿/内存不足 | 部分缓冲 + 脏矩形刷新；LVGL 池 768 KB；首测看 `top`/帧率，必要时降刷新/简化日志区 |
| 6 | GUI 进程崩溃 | 操作面板消失（网络/ssh 仍在） | init 里可加 respawn；先保证网络+ssh，GUI 只是面板 |
| 7 | 中文文案改动后忘记重生成字库 | 豆腐块 | README/本文档标注；`build.sh` 检测缺字库时自动 `gen-fonts.sh`（需字体源） |
| 8 | hybrid TWRP 路线与 TWRP 自身 UI 抢 fb0 | 花屏/双 UI | 不建议同时跑：hybrid 先用 TWRP UI，distro 路线用本 GUI（详见 §9） |
| 9 | 未在真机验证（本任务纯主机） | 集成风险 | §7 首测 checklist；失败回滚路径明确（boot 不动） |
| 10 | chroot 构建路线不可用 | 若他人环境有 binfmt 可切换 | `build.sh chroot` 会检测并提示；当前 clang 交叉方案已验证可用 |

## 9. 与 hybrid TWRP recovery 的关系

- **distro/Nura 路线（主线）**：本 GUI 直接跑在自建 initramfs 里，独占 `/dev/fb0`，
  TWRP 不参与 —— 推荐。
- **hybrid（stock 内核 + TWRP ramdisk）路线**：TWRP 的 `recovery` 进程自己用 minui
  画 UI（同样写 fb0）。同时跑两套 UI 会互相覆盖。若要在这个路线用本 GUI，可选：
  1. init 里不启动 TWRP 的 `recovery` 服务，只起 `adbd` + 网络 + 本 GUI
     （需要改 TWRP ramdisk 的 init.rc，侵入性较高，未验证）；
  2. 保持 TWRP UI 不动，本 GUI 只在 distro 路线使用（推荐）；
  3. 设备侧只跑 `netrec-ctl.sh` + tty1 状态行，GUI 放 host（R12 建议方案）。
- 两条路线 GUI 代码完全复用，只需换 `netrec-ctl.sh` 的实现/配置（hybrid 里
  分区与 hook 路径不同）。

## 10. 交付物清单

| 路径 | 说明 |
|---|---|
| `gui/bin/netrec-gui-host` | host mock 二进制（SDL2，3,795,424 B，gitignore） |
| `gui/bin/netrec-gui-aarch64` | **aarch64 静态二进制 v3/R18（1,988,696 B，md5 12f6202d…）**，放 initramfs 用 |
| `tools/nura/netrec-gui` | 上述二进制的镜像内副本（与 `gui/bin/netrec-gui-aarch64` cmp 一致） |
| `gui/src/**`、`gui/include/**`、`gui/Makefile`、`gui/build.sh`、`gui/lv_conf.h` | 源码与构建 |
| `gui/scripts/netrec-ctl.sh` | 设备后端接口（status/images/flash/rollback/reboot/hook） |
| `gui/scripts/netrec-gui.sh` | 设备启动包装（fbcon 解绑、等 fb0、触摸多源探测/mknod 自愈/探针模式；R15b 加固，镜像用副本 `tools/nura/netrec-gui.sh` 必须同步） |
| `gui/tests/test-netrec-gui.sh` | launcher 触摸检测 fixture 测试（37 项；host sh / busybox ash / 镜像 aarch64 busybox 均可跑） |
| `gui/scripts/netrec.conf.example` | 配置模板 |
| `gui/tools/{gen-fonts.sh,extract_chars.py,fetch-vendor.sh}` | 字库/vendor 可复现工具 |
| `gui/tools/{extract-ttc.py,gen-icons.py,icons.txt}` | v2 工具：.ttc→.otf 抽 face、Material Icons 子集生成（含 `include/ui_icons.h`） |
| `gui/tests/ui_probe.c` | host 点击链路冒烟测试：按标签文字点真实控件，断言页面/后端状态（`./build.sh probe`）；R18 增加 Wi-Fi 页流程用例 |
| `gui/tests/shell_wifi_probe.c`、`gui/tests/fixtures/netrec-ctl-stub.sh` | R18：backend_shell ↔ ctl 的 Wi-Fi 协议/异步轮询测试（`./build.sh shell-probe`） |
| `gui/src/font/ui_font_kb_28.c` | R18：LVGL 系统键盘字体（ASCII + LV_SYMBOL 图标重映射） |
| `gui/README.md` | 使用说明 |
| `artifacts/gui-screenshots-v3/*.png` | **R18**：14 张 1080x1920 截图（v2 8 屏 + Wi-Fi 6 状态）+ `all-screens.png` 7x2 + `wifi-screens.png` 3x2 拼图 + `aarch64-qemu-check.txt` |
| `artifacts/gui-screenshots-v2/*.png` | v2：8 张 1080x1920 截图 + `all-screens.png` 4x2 拼图（历史对照） |
| `artifacts/gui-screenshots/*.png` | v1 旧截图（历史对照） |
| `recon/r16-gui-notes.md` | R16 v2 设计/构建/qemu 验证笔记 |
| `recon/r18-wifi-gui-notes.md` | R18 Wi-Fi 页面的实现/测试/截图/qemu 验证证据 |
| `docs/gui-design.md` | 本文档 |
| `recon/r15-gui-notes.md` | R15b 真机证据（boot3/boot4）、根因、加固方案、验证记录 |

## 11. 下一步建议（按优先级）

1. **真机首测**（用户起床后，按 §7.6）：只读验证 GUI 显示/触摸/状态刷新；
   不改 `FLASH_DRYRUN`。
2. Wi-Fi 页真机验证（依赖 R17 ctl）：诊断页 → 网络卡片 → 扫描/WPA2 连接/断开，
   核对顶部卡 IP 与 `$RUN/wifi.state`；即镜像里 ctl 需含 `wifi-*` 子命令。
3. 触摸校准：先用 `NETREC_GUI_PROBE=1` 确认节点，再用 `NETREC_TOUCH` +
   `NETREC_GUI_ARGS="--touch-rotate ... --invert-x/y"` 校准（§7.4.2），
   定下来的值写进 netrec.conf / init 的 launcher 环境变量。
4. 真实刷写接入 R5 `tools/flash-recovery.sh`：ctl 的 `flash-start` 改为调用它
   （写前 md5、写后回读校验），GUI 解析其进度输出；确认无误后
   `FLASH_DRYRUN=0` 仅用于受控测试。
5. 回滚真实化：`rollback-start` 调 R5 `recover-orig.sh`（同样默认 dry-run，
   `ROLLBACK_EXECUTE=1` 才执行）。
6. 性能/稳定性：真机上测 GUI CPU 占用；如卡顿，降低日志刷新频率、缩小日志区；
   init 加 respawn；GUI 退出时不必恢复 fbcon（直接 reboot）。
7. 可选：`platform_drm.c`（无 fb0 时）/ WiFi 扫描选网页 / 镜像 md5 手动校验按钮 /
   屏幕亮度控制（`/sys/class/backlight`）。

## 真机显示修复（2026-12-13）：命令模式 DSI 面板需要每帧 kickoff

- 现象：GUI 进程正常、`/dev/fb0` 读回是完整 GUI，但手机实屏一直停在启动内核日志（第一次真机验收时也出现过“GUI 没启动”的错觉）。
- 根因：msm8998 JDI R63452 是 **command-mode DSI** 面板；fbcon 未绑定时没有代码触发 MDP kickoff/atomic commit。LVGL 只 memcpy 到 fb0 映射内存，显示屏内部 GRAM 从不刷新，画面停留在最后的内核 console 帧。
- 修复：`gui/src/platform/platform_fbdev.c` 的 `fbdev_present()` 每帧调用 `ioctl(fb_fd, FBIOPAN_DISPLAY, &var)`（xoffset/yoffset=0, activate=FB_ACTIVATE_NOW），走 `drm_fb_helper_pan_display()` → `drm_client_modeset_commit_locked()`，等价 fbcon 每次重绘的原子提交/刷屏。
- 验证：热替换 aarch64 二进制后手机实屏立刻显示 GUI（用户现场确认），fb0 读回与实屏一致。

## R22 审阅修复（2026-12-17，task-26）

针对 `netrec-review.md` 的 GUI/ctl 条目修复（纯主机开发 + fixture，未操作手机）：

- **P0-1 刷机协议统一**：`gui/src/backend_shell.c` 以 `netrec-ctl.sh` 的键为准解析
  `state/percent/written/total/speed/image/dryrun/message/error`，同时兼容旧
  `flash*` 别名；`eta=` 缺省时由剩余字节/速度推导（§4.3 的 flash 协议即新键）。
  `gui/tests/fixtures/flash-status-*.txt` 由 `tests/fixtures/gen-flash-fixtures.sh`
  **从真实 `scripts/netrec-ctl.sh` 生成**（`--check` 校验无漂移），覆盖
  idle/running/done(dryrun+real)/error(missing image+dd 失败)/cancelled/legacy。
  `flash-start` 失败时 ctl 在 stdout 打印 `state=error`+`error=` 并 exit 1。
  done 页现在展示 ctl 的 `message=`（「试运行完成（未写入设备）」/「写入完成（未回读校验，请人工核对）」）。
- **P1-8 中止**：新增 `NETREC_FLASH_CANCELLED`；ctl `flash-cancel` 写
  `state=cancelled` + `message=已中止` 并保留进度、打印新状态；GUI 立即切到结果页
  「已中止 / 写入已中止，未写入设备」，清空 error，停止进度轮询。
- **P1-12 capture 退出码**：`netrec_cmd_capture()` 返回真实子进程退出码；
  `-1` 传输/exec 错误、`-2` 超时（SIGKILL）、`-3` 输出溢出（SIGKILL，不再按成功返回）。
  刷写启动/中止/重启/回滚/SSH/ADB/重连均检查失败：ctl 的 `error=`/`rollback_msg=`
  优先展示（`action_error` 显示在恢复页与日志框），失败启动不再进入「写入中」。
- **P1-13 异步轮询**：`status`（1 s）、`images`（5 s）、`log-tail`（1.5 s）、
  `flash-status`（运行中 300 ms）与 `scan-images` 全部改为 `netrec_cmd_start()` +
  `netrec_cmd_poll()` 异步任务（stdout 落 `$RUN/gui-<cmd>.out`）；通用队列串行，
  flash-status 独立槽位；每个任务有硬超时（4/8/3/3/30 s），超时 kill 并保留旧状态。
  初始快照也异步（首帧立即可绘）；`--dump-state` 通过 `backend_quiescent()` 等待初始快照。
  实测（slow-ctl fixture）：修复前单次 `backend_poll()` 最坏 **1718 ms**（4 s 仅 3 次调用）；
  修复后最坏 **1 ms**（同 fixture 下 594+ 次调用完成，状态/图片/flash 进度全部到达）。
- **P1-14 重启到 Recovery**：ctl 按 `DEV_MISC`（`/run/netrec.devs`）→ `MISC_PART_DEV`
  → `MISC_PART` → by-name/by-partlabel → sysfs 4 MiB 扫描（优先 cache/target 同 LUN）
  → `$NETREC_MISC_FALLBACK` 解析并校验 4 MiB 尺寸；写前 probe 读 + 记录旧 BCB，写
  4 KiB 全零 + `boot-recovery` 后回读校验；任一失败不重启并返回 error。
  `tests/test-ctl-misc.sh` 26 项覆盖（含无 misc / 尺寸不符 / 回读不符拒绝重启）。
- **P1-16 触摸 fd**：`platform_fbdev.c` 所有失败路径统一 `ts_close()`（close + `ts_fd=-1`），
  警告文案改为「touch unavailable - running without touch input」；fb 打开失败也关 fd。
- **P2**：`netrec_strcpy()` 增加 `dst==src` 保护（并改用 `memmove`），
  `wifi_apply_connect_state()` 空 SSID 调用点改为条件拷贝。
- **字体**：`tools/gen-fonts.sh` 把 `scripts/netrec-ctl.sh` 纳入 CJK 子集（277→286 字符，
  新增 人/存/工/缺/扇/拒/绝 等），保证 ctl 的 error/message 文案无豆腐块；
  5 个字体 C 重新生成。
- **测试**（`./build.sh shell-probe`，226 项全 PASS）：11 项 fixture 实脚本校验 +
  `test-ctl-misc.sh` 26 + `test-ctl-flash.sh` 71 + `shell_wifi_probe` 24 +
  `shell_flash_probe` 94；`./build.sh probe` 30/30；`./build.sh test` 37/37。
  另：`./build.sh ctl-test` 只跑 ctl 脚本三项测试。
- **产物**：R22 重建 `gui/bin/netrec-gui-aarch64` = 2,022,496 B，md5
  `30fe73d514b33bca7ccd7c75f18b34a6`，`cmp` 同步到 `tools/nura/netrec-gui`；
  qemu `--version`/`--list-scenarios`(14) 通过。诊断/刷写完成/失败页回归截图存
  `recon/r22-review-gui-shots/`（未随公开仓库发布）。**R28/R30 构建为 2,022,560 B，
  md5 `af1c4591b7f5141ee3d2b894c7c58f19`**（见文末 R28/R30 节；最新镜像 `8d84dabb…`
  已内嵌该二进制并在真机运行）。

## R28/R30 变更（2026-12-17）：重启式 Wi-Fi 连接 + launcher DEV_ROOT 修复

R28 把 recovery 的 Wi-Fi 换网改为「保存 profile + 重启 recovery」后，GUI 侧只做最小兼容
改动（协议与设备侧细节见 [docs/wifi-gui.md](wifi-gui.md) §10）。**R30 未修改 GUI C 源码、
未重编二进制**，仅设备侧修复与测试同步：

- **`backend_shell.c` 识别 `wifi-connect|ok|reboot=1`**：在 `wifi_job_finish()` 中，若
  `wifi-connect` 返回成功且 stdout 含 `reboot=1`，保持 `st->wifi = NETREC_WIFI_CONNECTING`、
  `st->wifi_connecting = 1`、清空 `wifi_error`，**不启动 status 轮询**（避免与 reboot 抢
  状态）；GUI 继续显示“连接中”遮罩，直到 recovery 重启后新进程通过 `status`/`wifi-status`
  读到实际网络。同 SSID 连接仍返回 `ok|ssid=...|ip=...`，走原有 `WIFI_UP` 路径；
  `wifi-disconnect|ok|reboot=1` 同样按重启处理。
- **launcher DEV_ROOT 修复**：`gui/scripts/netrec-gui.sh` 的 `_detect()` 在
  `NETREC_TOUCH=/dev/input/eventN` 覆盖模式下，若设置 `NETREC_DEV_ROOT`（沙箱/替代
  devtmpfs 根），节点存在性检查解析到 `$NETREC_DEV_ROOT/input/eventN`，不再误查宿主机
  `/dev/input`；`gui/scripts/netrec-gui.sh` 与 `tools/nura/netrec-gui.sh` 保持逐字节一致
  （`./build.sh test` 校验）。
- **ctl 脚本**：`gui/scripts/netrec-ctl.sh` 与 `tools/nura/gui-netrec-ctl.sh` 的
  `cmd_wifi_connect` 改为纯透传（所有决策在 `netrec-wifi.sh`），协议注释同步 R28；
  `wifi-disconnect` 透传 `netrec-wifi.sh`（删 profile + 重启）。
- **构建/产物**：`gui/src/backend_shell.c` 有改动，R28 重新构建
  `gui/bin/netrec-gui-aarch64` = **2,022,560 B**，md5
  **`af1c4591b7f5141ee3d2b894c7c58f19`**；公开仓库不跟踪该二进制。R30 构建的新镜像
  （源 `cc56846`，17,960,960 B，md5 `8d84dabb7c0789837a1e0135907b5e08`，sha256
  `6d096bddd0271216fc96e1ca69120f61be2f59c517850a384b4f5f2b78018c68`）已内嵌该
  R28/R30 二进制，并在真机上核对运行 md5 `af1c4591…`（含 `reboot=1` + `state=connecting`
  处理）；R22 历史二进制为 2,022,496 B / md5 `30fe73d514b33bca7ccd7c75f18b34a6`。
- **R30 设备侧行为（GUI 无需改动）**：60 s 监督对活 supplicant 只 `reassociate`（不再
  enable/select/terminate/kill/restart）；坏 saved profile 隔离 `.bad` 后写 `boot-recovery`
  BCB + 重启，下次开机按默认配置只关联一次（不再原地重启 supplicant）；SSID/PSK 拒绝
  CR/LF/控制字符（`bad-ssid`/`bad-psk`）；connect 先暂存 profile、BCB 成功后才覆盖，
  disconnect 先 BCB 成功才删档/flush；`reboot-failed` 写 `state=failed`；misc 改
  sed/白名单 + 4 MiB 校验；WPA3→`SAE`/`ieee80211w=2`，WPA2/WPA3→`WPA-PSK SAE`/
  `ieee80211w=1`；监督计时用墙钟 elapsed。GUI 仍按 `state=connecting` + `reboot=1` 兼容。
- **测试**（2026-12-17 host，公开仓库临时副本 + vendor）：launcher **37/37**；
  `./build.sh probe` **30 PASS / 0 FAIL**；`./build.sh shell-probe` **226 项全 PASS**
  （11 fixtures + 26 + 71 + 24 + 94；全 PASS、0 failures）；`./build.sh ctl-test`
  11/11 fixtures + 26 + 71 通过；设备侧 host 套件 `test-wifi.sh` **33/33**、
  `test-runtime.sh` **23/23**（隔离运行）。
- **真机**：新镜像（`8d84dabb…`）全路径真机验证通过——同 SSID 2.4G 立即成功；2.4G↔5G
  保存 profile + BCB + 重启成功（`.240`、ONLINE、无固件崩溃）；`wifi-disconnect`、坏
  profile `.bad` + BCB + 重启 → 默认配置一次、60s 监督只 start once/reassociate、180s
  （实测约 237s）清 BCB 回 Android；GUI 新二进制 `af1c4591…` 在运行（详见
  [docs/wifi-gui.md](wifi-gui.md) §10.3）。
- **剩余限制（R30 公开记录）**：P2-1 GUI `reboot=1` 设备端短暂状态 / 无 `wifi_job_finish`
  host C 单测（R30 未改 GUI 源码/二进制，仍用 `state=connecting` + `reboot=1`）；P2-7 行
  协议 `|` 转义需 GUI 解析侧对称修改；WPA3 未经真机 AP 验证（experimental）。

## R32 变更（2026-12-19）：GUI v3 重写 + Web 控制台

GUI v3（R32 阶段 2）把设备端 GUI 按新信息架构重写为 **Win10/8.1 扁平 Metro** 风格，并新增 PC
Web 控制台；完整规格、API、构建与测试见 [docs/gui-v3.md](gui-v3.md)。

- **信息架构**：首页（连接电脑主卡 + 状态瓦片 + 4 个任务磁贴 + 重启 Android）+
  4 个二级页：连接与传输 / 镜像与刷写 / 备份与恢复 / 系统与设置；无底部 5-tab 导航、无 ADB 入口、
  界面不显示固定机型名。
- **视觉与触控**：1080×1920 固定一屏；深色默认/浅色可切、中文默认/English 可切；所有可点击
  控件 ≥ 88×88 px——`./build.sh probe` 遍历 37 个 mock 场景共 **575** 个可交互对象，**0 个小于
  88×88**（171 PASS / 0 FAIL）。
- **后端与协议**：`backend_shell.c` 异步调用 ctl v3（镜像/刷写/备份/恢复/日志/偏好/Wi-Fi/重启/
  操作锁），以 ctl 状态文件为准不自行推断成功；`backend_mock.c` 覆盖全部页面/弹窗演示态。
  真实分区容量来自 ctl `status` 的 `part_{boot,recovery,system}_{dev,size}`（真机 64 MB / 64 MB /
  5 GB；mock 设计值 64 MB / 64 MB / 3.0 GB）。
- **安全交互**：目标仅 boot/recovery/system；正式刷写/恢复二次确认，system 还需勾选风险 + 长按
  2 秒；写入后回读 md5 校验；system 备份仅直接保存到电脑（stream-only）；boot/recovery 写前默认
  快照；boot/recovery 镜像校验 bootimg 头。
- **双端锁**：GUI 与 Web 共用 ctl 操作锁（`lock.d`/`lock.info`）；锁忙时 GUI 顶栏状态胶囊在任意
  页面显示占用方/提示，Web 进入锁定视图并禁用冲突操作。
- **Web 控制台**：`tools/nura/netrec-web/`（C11/POSIX，8080，同源静态页 + HTTP API，HttpOnly
  会话 cookie，PIN = 每启动随机连接码）；1440×900 布局、1024×768 可用；深色/浅色、中文/English；
  日志/诊断页只读脱敏日志。
- **构建/测试**：GUI 新增 3 个字体 C（CJK Bold 40、数字 128、图标 32）并重建其余子集；
  `./build.sh test` 37/37、`probe` 171 PASS（575 目标 0 违规）、`shell-probe` 293 PASS/ok、
  `ctl-test` 26+71；`tools/nura/netrec-web/tests/test-web.sh` 352 passed；ctl host 套件
  `test-ctl-v3.sh` 433、`test-ctl-flash.sh` 71、`test-ctl-misc.sh` 26、`test-wifi.sh` 33、
  `test-runtime.sh` 23、`test-build-script.sh` 8、`test-ssh.sh` 16+1 skip；`selftest-host.sh`
  53/53、`verify-recovery.sh --skip-device` PASS=14 WARN=0 FAIL=0 SKIP=1。
- **历史记录**：上方 R14–R30 旧版设计、R20/R21 显示修复、R22 审阅修复、R28/R30 重启式 Wi-Fi
  连接与 launcher 修复等章节保留；R32 未改变 R30 的 Wi-Fi 铁律（Web 端切网/断开先显示“正在重启
  设备…”遮罩再发请求，恢复后自动跳登录页）。实现截图、镜像与 aarch64 二进制不随公开仓库发布。
