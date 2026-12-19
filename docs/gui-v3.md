# GUI v3 与 Web 控制台（R32）

> 范围：设备端触摸 GUI（LVGL 8.3，1080×1920）+ PC Web 控制台（`netrec-web`，8080）+ 两者共享的
> ctl/操作锁。设备端页面细节与服务/API 细节分别见 [gui/README.md](../gui/README.md) 与
> [tools/nura/netrec-web/README.md](../tools/nura/netrec-web/README.md)。
> 本仓库为纯源码公开导出：**实现截图、recovery 镜像与 aarch64 二进制均不随公开仓库发布**。

## 1. 一页概览

- **设备端**：1080×1920 固定布局；首页（连接电脑主卡 + 状态瓦片 + 4 磁贴 + 重启 Android）+
  4 个二级页：`连接与传输`、`镜像与刷写`、`备份与恢复`、`系统与设置`。Win10/8.1 扁平 Metro
  风格、深色默认/浅色可切、中文默认/English 可切；所有可点击控件 ≥ 88×88 px；无 ADB 入口、
  不显示固定机型名（通用「Android 设备」）。顶栏状态胶囊在操作锁忙时显示「网页端正在操作」/
  锁提示/「设备正在操作」，任何页面可见。
- **Web 端**：面向 PC 的 1440×900 布局（1024×768 无横向溢出）；登录（6 位连接码 = 每启动随机
  SSH 密码/Web PIN，不在日志或 API 中回显）、概览、连接与传输（Wi-Fi 扫描/连接/断开 + PC
  传输）、镜像与刷写、备份与恢复、日志、设置。同源静态页 + HTTP API，HttpOnly 会话 cookie。深色/
  浅色与中文/English 均可切。
- **共享操作锁**：`flash` / `backup` / `backup-stream` / `restore` 任一时刻只允许一个；另一端轮询
  状态、禁用冲突操作并显示等待提示；Web 在设备端刷写时进入“设备正在刷写”锁定视图；GUI 顶栏显示
  占用方。锁冲突 API 统一返回 HTTP 423 + lock 对象。
- **安全默认**：目标仅 `boot` / `recovery` / `system`；正式刷写/恢复须 `confirm=1`，`system` 另须
  `danger_ack=1`（勾选风险 + 长按 2 秒）；写入后从目标分区回读并比对 md5，不一致 `verify-failed`；
  `system` 备份只允许直接保存到电脑（`stream-only`）；`boot`/`recovery` 正式刷写前默认快照旧分区；
  boot/recovery 镜像须通过 Android bootimg 头校验。
- **Wi-Fi 沿用 R30 铁律**：同 SSID 即时；不同 SSID/断开 = 保存 profile + misc `boot-recovery` +
  重启恢复（约 20 秒量级，连接码更新）；不 kill/restart 活着的 supplicant、不 `ip link set down`、
  不动态切网。Web 在不同 SSID/断开时**先显示“正在重启设备…”遮罩再发请求**，设备回来后自动跳登录页。
- **真机容量与时钟**：`/cache` 仅 256 MiB；`/images` 由 init 挂载 4 GiB tmpfs（RAM，重启清空）；
  真实分区 boot/recovery 64 MiB、system 5 GiB（设备节点随 LUN 字母变化，按 sysfs `PARTNAME` 动态
  解析）；主内核无 RTC，init 联网后后台 NTP 同步时间（日志/备份名/界面显示真实时间）。

## 2. ctl 扩展（`tools/nura/gui-netrec-ctl.sh`，镜像同步 `gui/scripts/netrec-ctl.sh`）

要点：

- 旧命令/旧键兼容（旧 `flash-start <path>`、`FLASH_DRYRUN` 默认、`rollback-start`）。
- 新命令：`version`、`image-check`、`image-delete`、`backup-list/start/status/cancel/verify/delete/stream-read`、
  `restore-check/start/status/cancel`、`op-status`、`lock-info`、`log-list`、`log-read`、`dmesg-summary`、
  `ui-prefs`/`ui-prefs-set`；`status` 增加
  `version/build/git`、`ssh_ports=22 2222`、`ssh_up`（任一端口）、`web_up`/`web_port`、`lock*`、
  `cache_free`、`backup_dir`、`stock_backup*`、`images_count/backups_count`、`part_{boot,recovery,system}_{dev,size}`。
- 目标分区解析：先尝试环境覆盖/配置、`/dev/disk/by-partlabel`、`/dev/block/by-name`、
  `/dev/block/bootdevice/by-name`，最后按 sysfs `/sys/class/block/sd*/uevent` 的 `PARTNAME` 查找并
  映射到 `/dev/<name>`。真机 by-partlabel 并不包含目标分区，且重启后 LUN 字母会变；sysfs 动态解析
  是可靠方式；无法解析时拒绝操作（`no-partition`）。
- 大文件尺寸用 `file_size_bytes()`（`stat -c %s` 快路径 + `wc -c` 兜底），避免真机 BusyBox 对
  64 MB/数 GB 文件 `wc -c` 极慢导致列表/状态卡顿；`md5_cached`、备份列表、镜像检查、快照、校验均已切换。
- 操作锁：`$RUN/lock.d`（原子 mkdir）+ `$RUN/lock.info`，`owner=gui|web`、`op`、`opid`、`pid`；
  陈旧锁清理；锁忙输出 `error=lock-busy` + `owner/op/opid/message`；`image-delete`、`backup-delete`、
  `wifi-connect`、`wifi-disconnect`、`reboot`、`flash-start`、`backup-start`、`restore-start` 均检查锁。
- 状态文件：`$RUN/{flash,backup,restore,rollback}.state`、`$RUN/stream.offer` / `stream.active`；终态释放锁。
- 流式备份：`backup-start <part> stream [owner=web|gui]` 返回一次性 `token`（300 秒过期）与
  `url=http://<ip>:8080/api/backups/stream?token=...`；`backup-stream-read <part> <token>` 仅向 stdout
  输出分区原始字节，边读边更新进度/md5；客户端断开/过期/取消 → `cancelled` 并释放锁；不写设备存储。
- 原始日志只由日志/诊断页读取（`log-list`/`log-read`/`dmesg-summary`，脱敏 MAC/凭据）；进度页/结果页/
  弹窗文案面向普通用户，原始技术日志只出现在「系统与设置 → 日志与诊断」。

## 3. Web 服务 `netrec-web`（`tools/nura/netrec-web/`）

- 纯 C11/POSIX，无第三方依赖；每连接线程 + 全局会话/限速表；静态文件来自 `--root`（默认
  `/usr/share/netrec-web`）；默认 `--port 8080`、`--ctl /usr/share/netrec/netrec-ctl.sh`、
  `--log /tmp/netrec-web.log`。
- 认证：`POST /api/session` 用 ctl `status` 的 `SSH_CODE`（6 位）登录；HttpOnly + SameSite=Strict
  cookie，30 分钟空闲过期；同 IP 连续 5 次失败冷却 30 秒（429）；`/api/status` 不返回 PIN/ADB，
  剔除机型字样。
- API：session/status/version/wifi(scan/connect/disconnect)/images(list/download/upload/delete)/
  flash(check/start/status/cancel)/backups(list/start/download/delete/restore)/backup(stream/status/cancel)/
  restore(status/cancel)/logs(sources/read/download)/dmesg/prefs/reboot。统一错误体
  `{ok:false,error,message,lock?}`，状态码 400/401/403/404/409/423/429/500；锁忙 → 423 + lock 对象。
- `/api/status` 新字段：`storage.ram_free = min(MemAvailable, /images 所在文件系统可用)`；
  `partitions` 提供 `{boot,recovery,system}` 的真实 `{size,dev}`，供 Web 目标磁贴/备份行显示设备
  容量（mock 仍为设计值）。
- 上传：`Content-Length` 必填（不支持 chunked 上传）、写 `.upload-<rand>.part` → fsync → md5 → 原子
  rename；同名且 `overwrite=0` → 409；断开清理临时文件；上传期间锁忙拒绝（先 `lock-info`）。
  `dest=cache|ram`：`ram` 写 `/images`（真机 tmpfs 4 GiB），同时校验 MemAvailable 与内存盘可用空间
  并预留 256 MiB（不足 409 `no-memory`）；`cache` 校验 `/cache` 可用空间（不足 409 `no-space`）。
  上传上限 4 GiB。
- 流式备份：`POST /api/backups {dest:"stream"}` → 返回 `download_url`；`GET /api/backups/stream?token=`
  启动 ctl `backup-stream-read` 并把 stdout 直接转发为 HTTP 响应体；客户端断开 → 终止子进程、ctl
  释放锁；`GET /api/backup/status` 暴露进度与完成 md5（以及设备端 offer 的
  `offer_token/download_url`）。
- 测试：`tools/nura/netrec-web/tests/test-web.sh`（host 构建 + 真实 ctl sandbox + curl；**352 项**）。
  aarch64 构建（宿主机）：
  ```sh
  PATH="$PWD/gui/vendor/toolchain/bin:$PATH" make -C tools/nura/netrec-web TARGET=aarch64
  cp tools/nura/netrec-web/build/netrec-web-aarch64 tools/nura/netrec-web-aarch64
  ```
  （未 strip 约 1.0 MB；静态 musl。公开仓库不提交该二进制。）

## 4. 设备端 GUI（`gui/`）

- LVGL 8.3 + fbdev/evdev；host mock 用 SDL2；1080×1920 固定布局。
- 页面/弹窗/触控/文案对照设计稿；主题/语言持久化到 `/cache/netrec-ui.conf`
  （`ui-prefs`/`ui-prefs-set`）。
- 后端：`backend_shell.c` 异步调用 ctl（status/镜像/刷写/备份/恢复/日志/偏好/Wi-Fi/重启），以 ctl
  状态文件为准，不自行推断成功；`backend_mock.c` 提供全部页面/弹窗演示态。
- 分区容量：`netrec_state_t` 保存 `part_boot_size/part_recovery_size/part_system_size`（由 ctl
  `status` 填充）；`ui_part_size()` 优先使用真实值，缺省 64 MiB/64 MiB/3 GiB。真机显示 64 MB/64 MB/
  5 GB，mock 显示 64 MB/64 MB/3.0 GB（设计值）；boot 由原 32 MB 修正为 64 MB。
- Mock 数据与规则对齐：备份列表仅 recovery-orig/boot/recovery 三行（不含 system 保存在设备）；
  cache 可用 38 MB（256 MiB 分区扣 3×64 MiB 备份）；system 恢复演示场景由 probe 注入临时 system
  备份行。
- 字体：`gui/tools/gen-fonts.sh` 自动提取 UI/ctl 文案中的全部非 ASCII 字符生成 CJK 子集；
  `tools/icons.txt` 维护 Material Icons 映射；改文案后重新生成并检查缺字。
- 构建/测试（详细见 [gui/README.md](../gui/README.md)）：
  ```sh
  cd gui
  ./build.sh host
  ./build.sh probe        # 点击链路 smoke + 575 个触控目标审计
  ./build.sh shell-probe  # backend_shell 与 ctl stub 协议测试
  ./build.sh ctl-test     # ctl host tests + flash fixture 一致性
  ./build.sh shots        # 生成截图（SHOT_DIR 可覆盖；截图不随公开仓库发布）
  ./build.sh aarch64      # 宿主 clang + vendor/sysroot-aarch64
  ```
  aarch64 产物复制到 `tools/nura/netrec-gui`（公开仓库不提交该二进制）。
- 设备二进制安装为 `/usr/bin/netrec-gui`，launcher `/usr/share/netrec/netrec-gui.sh`（R30 触摸检测/
  防撕裂逻辑保留）。

## 5. 构建与 init 集成

- `tools/build-nura-recovery.sh` 新增必需输入：
  - `tools/nura/netrec-web-aarch64`（或 `NETREC_WEB_BIN=<path>`）
  - `tools/nura/netrec-web/static/index.html`（或 `NETREC_WEB_STATIC_DIR=<dir>`）
  - `tools/nura/netrec-gui`（或 `NETREC_GUI_BIN=<path>`）
  将它们安装到 `/usr/bin/netrec-web`、`/usr/share/netrec-web/`、`/usr/bin/netrec-gui`；
  构建报告 JSON 新增 `web` 区块（binary/sha256/source/static files/bytes/port）。
- `tools/nura/init`：
  - 网络 bring-up 后：若在线，后台启动 best-effort NTP 同步（`ntp.aliyun.com`、`pool.ntp.org`，
    各 6 s 超时；不阻塞启动；离线/不可达仅记日志）。解决主内核无 RTC 导致 1970 时间/备份名问题。
  - 在 `/images` 挂载 `tmpfs,size=4G,mode=755`（若挂载失败回退 rootfs 并记 WARN）；`/images` 重启清空。
  - `stage 8` 启动 GUI、`stage 9` 启动 `netrec-web --port 8080 --root /usr/share/netrec-web
    --ctl /usr/share/netrec/netrec-ctl.sh --log /tmp/netrec-web.log`；supervision 循环检测进程消失
    并重启；不阻塞启动，不影响 R30 60 s/180 s 监督。
- 旧镜像/无 web 二进制的镜像仍可启动（init 检查可执行文件存在）；构建脚本会提前报错并给出构建提示。
- 最终镜像（构建产物，不随公开仓库发布）：`18,817,024 B`（17.95 MiB，小于 64 MiB recovery 分区），
  `version=r32-gui-v3`，md5 `c5a5e36a0a942758188445a78ce13dbc`，sha256
  `fa737144d1c7a094bf7f06015105fd798c18d7865e8c17d660121e1a349210ec`；内嵌 GUI
  `2,891,432 B`（md5 `66370ae7e3b42f32d8d0750329ad0d1e`）、`netrec-web` `1,046,112 B`
  （md5 `9f9d22bc489cf8f0ba66910984f6e415`）、静态资源 20 文件 `415,692 B`、`netrec-ctl.sh`
  md5 `4f0aee86ccf58a0d168e402a94419546`；`selftest-host.sh` 53/53、
  `verify-recovery.sh --skip-device` PASS=14 WARN=0 FAIL=0 SKIP=1。

## 6. 安全与限制

- 仅 HTTP 局域网明文（登录/设置页明确提示），无 TLS；仅同源与 PIN 会话保护。
- `netrec-web` HTTP/1.1 每响应 `Connection: close`（未实现 Keep-Alive）；chunked 上传不支持（要求
  Content-Length）。`favicon.ico` 仍为 404（无外部资源/无功能影响）。
- 流式备份一次性 token 300 秒有效、不支持断点续传；完成后 md5 在状态中展示供核对。
- 真机 system 分区 5 GiB：Web 上传上限 4 GiB 且 `/images` tmpfs 4 GiB（预留 256 MiB），支持约
  3.75 GiB 以内 system 镜像；完整 5 GiB raw system 镜像不能经 Web/RAM 暂存后刷写；`system` 流式
  备份不受限（直接流到 PC）。
- 真机真实刷写仅执行了 recovery；boot/system 验证到 image-check/审核/危险确认门控/试运行/取消/互斥；
  真实 system/boot 写入由 host 测试覆盖，真机未写 userdata/boot/Android。
- 离线启动时 NTP 不可达，时钟停留在内核默认值（仅影响时间显示/文件名，不影响功能）；运行中手动改
  时间会使旧会话失效（启动时同步尚无会话）。
- 原厂备份兼容：优先 `/cache/backups/recovery-orig.img`，兼容旧 `/images/recovery-orig.img`
  （标记为 RAM/临时）。
- 面向用户文案不出现内部术语（操作锁/硬校验/bootimg/fsync/回读 md5/传输链等）；原始日志仅日志/
  诊断页可见。
- 日志“全部”标签只展示 netrec 主日志；服务=ctl、Web=web、GUI 经来源行查看；下载“全部”合并四来源。

## 7. 测试与验收摘要（2026-12-19）

- ctl：`tools/nura/tests/test-ctl-v3.sh` 433 passed；`gui/tests/test-ctl-flash.sh` 71；
  `gui/tests/test-ctl-misc.sh` 26；`tools/nura/tests/test-wifi.sh` 33；
  `tools/nura/tests/test-ssh.sh` 16 passed + 1 skipped；`tools/nura/tests/test-build-script.sh`
  （bash）8；`tools/nura/tests/test-runtime.sh` 23（脱离会话运行）。
- netrec-web：`tools/nura/netrec-web/tests/test-web.sh` 352 passed（host）。
- GUI：`./build.sh test`（launcher）37/37；`./build.sh probe` 171 PASS / 0 FAIL（575 个可交互
  目标 0 个小于 88×88）；`./build.sh shell-probe` 293 PASS/ok / 0 FAIL；`./build.sh ctl-test`
  26 + 71 passed；`./build.sh shots` 37 场景 + 2 拼图（共 39 张，截图不发布）。
- Web 静态：`node --check` 全部 JS；i18n 键 zh/en 各 846 完全一致；无外链/CDN。
- 镜像：`selftest-host.sh` 53/53；`VERIFY_PROFILE=nura verify-recovery.sh --skip-device`
  PASS=14 WARN=0 FAIL=0 SKIP=1。
- 真机验收（最终镜像）：Web 全流程（上传/刷写/危险确认/试运行取消/备份/流式（含 5 GiB system 流式
  md5 与设备一致）/恢复/日志/设置/锁/主题语言/1024 布局）、Wi-Fi 2.4G↔5G 双向切换（重启遮罩/
  新连接码/自动重登/0 固件崩溃）、坏 profile 隔离、3 GiB RAM 上传、GUI 与 Web 锁状态同步；
  原始截图与镜像不随公开仓库发布。
