# Nura Recovery 触屏 GUI（GUI v3 / 扁平 Metro 风格）

LVGL 8.3 触屏 GUI，给无 USB 网络 recovery 用：显示连接信息、Wi-Fi 管理、
镜像刷写、分区备份/恢复、系统设置与日志诊断。**业务逻辑与 UI 分离**：GUI 不直接
操作设备，只通过 `scripts/netrec-ctl.sh` 的 key=value 命令接口驱动（host 用 mock 后端）。

> 公开仓库说明：第三方 `vendor/`、`bin/`、`build/`、实现截图与 aarch64 二进制不随公开仓库发布；
> 构建前请先运行 `tools/fetch-vendor.sh`（需要网络）并自备 host/AArch64 工具链。设备端页面/交互测试
> 计数与本仓库同步（launcher 37/37、probe 171 PASS / 575 个触控目标 0 违规、shell-probe 293 PASS/ok）。

GUI v3（阶段 2 包 D）按设备端设计规格重写：

- 信息架构：**首页 + 4 个二级页**（连接与传输 / 镜像与刷写 / 备份与恢复 / 系统与设置），
  无底部 5-tab 导航，无旧「系统诊断」工程面板、ADB、启动 SSH。
- 顶栏：二级页返回、页面标题、网络状态胶囊（已连接 · IP / 未连接 / 重启中）、主题切换按钮。
- 视觉：Win10/8.1 扁平 Metro（直角细边、#0078D4 强调色、磁贴、无阴影/渐变）；
  1080×1920 严格一屏；深色默认 + 浅色可切；中文默认 + English 可切。
- 触控：所有可点击控件 ≥ 88×88 px（`ui_probe` 自动遍历 37 个 mock 场景共 575 个
  可交互对象审计通过，0 个小于 88×88）。
- 文案：用户化中文/英文，不使用内部术语（操作锁 / 硬校验 / bootimg / fsync / 回读 md5 /
  设备端同步 / 只读分区 / HTTP 响应流 / 传输链 / 命名规则 等）；进度区标题为「最近进展」，
  结果区为「核对结果」；原始技术日志只出现在「系统与设置 → 日志与诊断」。
- 无 ADB 入口，界面不出现设备型号/品牌字符串。

## 页面与弹窗

| 页面 | 内容 / 交互 | 弹窗 |
| --- | --- | --- |
| 首页 | 连接电脑主卡（`ssh root@<IP>`、端口 22/2222、6 位连接码大字、Web URL 单行、SSH/Web 运行状态、ⓘ 说明）；状态瓦片（Wi-Fi/存储/服务）；4 个任务磁贴（仅图标+标题）；重启回 Android | 首页说明、重启确认 |
| 连接与传输 | 当前连接详情卡；Wi-Fi 列表（已连接行「断开并重启」、其他行「连接」、锁/需密码标签）；QWERTY 密码键盘（每键/眼睛/退格/空格/大写/取消/连接均 ≥88）；PC 传输入口 | 切换 Wi-Fi 确认（保存并重启约 20 秒，R30 行为）、断开并重启确认、PC 传输说明 |
| 镜像与刷写 | 镜像列表（名称/大小/路径/时间/完整 md5/持久或临时/删除）、刷新/核对 md5、上传镜像说明、三分区卡片（boot/recovery/system 风险标签）、下一步审核；审核页（字段/完整 md5/试运行/正式刷写/ⓘ/勾选/返回修改/继续）；进度页（步骤条、64% 大字、进度条、已写/总量/速度/剩余、镜像/目标/模式/状态、四阶段、最近进展 5 行、锁提示、取消/等待）；结果页（成功/失败/取消、核对结果、源 md5、继续刷写/重启/查看日志） | 二次确认、system 危险确认（勾选风险 + 长按 2 秒）、模式说明、上传说明、删除镜像 |
| 备份与恢复 | 目的分段（保存到设备（占空间·重启保留）/直接保存到电脑（不占空间））；boot/recovery/system 行 + 开始备份（system 标「推荐保存到电脑」）；流式 offer（「请在电脑网页端接收」、Web 地址、剩余有效期、取消）；备份列表（标签/大小/时间/完整 md5/下载/恢复/删除/刷新）；恢复审核/确认/进度/结果；原厂 recovery 大按钮与「如何准备…」 | 流式说明、覆盖确认、删除备份、恢复确认、system 恢复危险确认、如何准备备份 |
| 系统与设置 | 主题深/浅、语言中文/English（`ui-prefs-set` 持久化）；日志与诊断（网络/刷写/服务/系统日志 4 页签、日志窗、刷新、下载日志、系统日志摘要、服务状态、清空筛选、复制诊断信息、SSH 查看完整日志、横幅「以下为原始诊断日志，供排查问题使用」）；关于；重启 Android 危险卡 | 下载日志、复制诊断信息、SSH 日志、重启确认 |

所有确认弹窗包含对象 / 大小 / md5 / 后果 / 取消 / 确认；所有破坏性操作二次确认；
取消或失败不会显示成功。

## 目录结构

```
gui/
├── build.sh              # host / aarch64 / shots / run / probe / shell-probe / ctl-test / test
├── Makefile              # TARGET=host | aarch64（aarch64 工具链设置保持不变，由 lead 构建）
├── lv_conf.h             # LVGL 配置（32bpp、所需组件、CJK 字体、断言关闭策略）
├── include/              # netrec.h(netrec_state_t/action/backend) platform.h frame.h ui.h
│                         # ui_strings.h ui_icons.h（由工具生成）
├── src/
│   ├── main.c            # 入口：参数、初始化、主循环、--shot 37 场景、--dump-state
│   ├── ui.c              # 首页/4 二级页、弹窗、键盘、主题与语言、刷新与输入
│   ├── backend_mock.c    # host mock：全部页面/弹窗/状态确定性场景 + 交互状态机
│   ├── backend_shell.c   # 设备后端：异步调用 netrec-ctl.sh、解析/轮询/锁/状态机
│   ├── backend_common.c  # 后端分发
│   ├── backend_util.c    # 子进程/解析/格式化/netrec_err_text 错误 token 映射
│   ├── frame.c           # 共享 CPU framebuffer + BMP 快照
│   ├── platform/         # platform_sdl / platform_fbdev / platform_dummy
│   └── font/             # 12 个生成的字体 C 源（CJK 24/28、Bold 28/32/40/56、
│                         #   数字 96/128、图标 32/48/96、键盘 28；约 9.7 MB 源文件）
├── scripts/netrec-ctl.sh # GUI ↔ 恢复环境唯一命令接口（包 A）；netrec-gui.sh 启动脚本
├── tests/
│   ├── ui_probe.c        # 真实 ui.c 点击链路 + 触控 ≥88 审计（mock backend）
│   ├── shell_wifi_probe.c# backend_shell Wi-Fi/状态/锁/轮询协议测试
│   ├── shell_flash_probe.c# backend_shell 刷写/备份/恢复/日志/设置协议测试
│   ├── test-netrec-gui.sh# launcher 触摸检测 fixture 测试（37）
│   ├── test-ctl-misc.sh  # ctl 杂项 host 测试（26）
│   ├── test-ctl-flash.sh # ctl 刷写 host 测试（71）
│   └── fixtures/         # netrec-ctl-stub.sh / -slow.sh / flash-status fixtures + 生成脚本
├── tools/gen-fonts.sh    # 重新生成全部字体与 ui_icons.h（lv_font_conv + Noto CJK + Material Icons）
├── tools/extract_chars.py tools/gen-icons.py tools/icons.txt
└── vendor/               # LVGL 8.3 等第三方依赖（gitignore）
```

## 构建与测试（host）

```sh
cd gui
./build.sh host          # gcc + SDL2 -> bin/netrec-gui-host
./build.sh shots         # mock 37 场景 -> artifacts/gui-v3-shots/*.png（1080×1920）
./build.sh probe         # ui_probe：171 PASS / 0 FAIL（含 575 个触控对象 ≥88 审计）
./build.sh shell-probe   # shell_wifi_probe + shell_flash_probe：293 PASS/ok / 0 FAIL
./build.sh ctl-test      # ctl misc 26 passed + ctl flash 71 passed
./build.sh test          # launcher shell 测试：37 passed, 0 failed
./build.sh run           # 打开 540×960 SDL 窗口（1080×1920 逻辑分辨率）
```

`./build.sh shots` 默认输出到 `artifacts/gui-v3-shots/`（可用 `SHOT_DIR=...` 覆盖；截图不随公开仓库发布），
生成 37 张 1080×1920 PNG + `all-screens.png` + `wifi-screens.png`（共 39 张）。
截图覆盖：首页、连接、Wi-Fi 键盘/切换确认/断开确认、PC 传输、刷写列表/审核/确认/
system 危险/进度/结果（成功/失败/取消）、备份主视图/流式 offer/恢复审核/确认/
system 危险/备份进度/备份成功/恢复进度/恢复成功/恢复失败、设置/日志刷写页/诊断日志页、
重启确认、首页说明、模式说明、上传说明、流式说明、如何准备备份、删除备份、覆盖确认、
锁占用、浅色英文首页。

交互：鼠标=手指；键盘 `←/→` 翻页、`Enter` 主操作、`1`–`5` 直达页面、`Esc` 返回/退出。

## 后端协议（netrec-ctl.sh v3）

`backend_shell.c` 以异步 job + 周期轮询驱动 ctl（空闲 1 s，操作中 300–1000 ms），
不阻塞 LVGL 主循环。`status` 解析并映射到 `netrec_state_t`（version/build/git/gui_version、
lock/lock_owner/lock_op/lock_opid/lock_message、ssh_ports/web_up/web_port、stock_backup*、
cache_free/backup_dir/images_count/backups_count、wifi/ip/gateway/signal 等；过滤 adb）。

调用命令：

```
status, images, scan-images
image-check <name> <target>, image-delete <name>
flash-start <img> <target> dryrun=0|1 confirm=1 [danger_ack=1] owner=gui
flash-status, flash-cancel, flash-clear
backup-list
backup-start <part> cache|stream [name=] [overwrite=1] owner=gui
backup-status, backup-cancel, backup-delete
restore-check <name> <part>
restore-start <name> <part> confirm=1 [danger_ack=1] owner=gui
restore-status, restore-cancel
rollback-start（兼容）
ui-prefs, ui-prefs-set theme=dark|light lang=zh|en
log-list, log-read <id> [lines], dmesg-summary [n]
reboot system|recovery
wifi-scan, wifi-status, wifi-connect, wifi-disconnect
```

状态机以 ctl 状态文件（`$NETREC_RUN/flash.state`、`backup.state`、`restore.state`、
`lock.d`、`stream.offer`）为准，不自行推断成功；错误 token 经 `netrec_err_text()`
映射为用户化中文（含原因与下一步）；`lock-busy` 与其他锁状态驱动按钮禁用/等待提示。

Wi-Fi 保持 R30 行为：保存配置后自动重启（约 20 秒），连接同一 SSID 才即时成功；
UI 在确认弹窗、等待状态与连接状态正确呈现，不做即时切换。

## 主题 / 语言 / 字体

- 主题深色/浅色：顶栏主题按钮或设置页切换，`ui-prefs-set` 持久化；启动读 `ui-prefs`。
- 语言中文/English：设置页切换，`ui-prefs-set` 持久化；所有页面与弹窗双语。
- 字号：正文 28–31 px，次要 24 px+，标题 40–56 px，进度百分比 128 px，连接码 96 px。
- 字体子集：非 ASCII UI 字符 **388** 个（来自 `ui_strings.h`、`ui.c`、`backend_mock.c`、
  `backend_shell.c`、`scripts/netrec-ctl.sh`）+ ASCII；图标子集 **39** 个（`tools/icons.txt`）。
  12 个字体文件：`ui_font_cjk_{24,28}`、`ui_font_cjk_bold_{28,32,40,56}`、
  `ui_font_num_{96,128}`、`ui_font_icon_{32,48,96}`、`ui_font_kb_28`。

修改文案或图标后重新生成：

```sh
cd gui
bash tools/gen-fonts.sh     # 重新生成 src/font/*.c 与 include/ui_icons.h（需 vendor 字体/lv_font_conv）
./build.sh host && ./build.sh probe && ./build.sh shots
```

## 设备侧启动 / aarch64

`scripts/netrec-gui.sh`（触摸检测、fbcon 解绑、日志）与 `tests/test-netrec-gui.sh`
保持 R30 行为。aarch64 静态二进制在宿主机用 `./build.sh aarch64` / `make TARGET=aarch64`
构建（需要 `gui/vendor/` 工具链/sysroot，公开仓库不提供 vendor/二进制）；产物复制到
`tools/nura/netrec-gui`（不提交）。

安全默认：`FLASH_DRYRUN=1`、`ROLLBACK_EXECUTE=0`；真实写入需要审核页选择「正式刷写」、
二次确认，system 分区还需勾选风险并长按 2 秒（`danger_ack=1`）。

## 截图目录

`./build.sh shots` 默认输出到 `artifacts/gui-v3-shots/`（37 场景 PNG + 2 拼图，共 39 张，
1080×1920）：`01-home` … `37-diag-logs`。截图与历史 R18 截图均不随公开仓库发布；
本地生成路径可用 `SHOT_DIR` 覆盖。
