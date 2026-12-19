# netrec-web — GUI v3 Web HTTP 服务（包 B）

C11 / POSIX、无第三方依赖的静态 HTTP 服务，面向设备端 recovery 环境（aarch64 musl），
也可用 host gcc 编译后在本机运行测试。服务提供：

- 同源静态页面（`--root`，包 C 提供 `index.html` / `login.html` / `assets/*`）
- 登录会话（设备 6 位连接码 → HttpOnly SameSite=Strict cookie）
- 设备状态、Wi-Fi、镜像上传/下载/删除、刷写、备份（cache / 流式）、恢复、日志/dmesg、重启 API
- 所有写操作通过 `netrec-ctl.sh` 子进程执行（直接 argv，不经过 shell），共享操作锁

## 构建

```sh
cd tools/nura/netrec-web

make TARGET=host       # 本机 gcc  -> build/netrec-web-host
make TARGET=aarch64    # cross clang + gui/vendor/sysroot-aarch64
                       #          -> build/netrec-web-aarch64
make clean
```

aarch64 目标与 `gui/Makefile` 一致：`clang --target=aarch64-linux-musl --sysroot=../../../gui/vendor/sysroot-aarch64 -static -pthread -fuse-ld=lld`，
使用 `AARCH64_GCCRT := $(SYSROOT)/usr/lib/gcc/aarch64-alpine-linux-musl/15.2.0`。
容器内无 clang，aarch64 编译由宿主 lead 验证。

## 运行

```sh
./build/netrec-web-host \
    --port 8080 \
    --root /usr/share/netrec-web \
    --ctl /usr/share/netrec/netrec-ctl.sh \
    --log /tmp/netrec-web.log
```

监听 `0.0.0.0:<port>`。收到 `SIGTERM`/`SIGINT` 时停止 accept、关闭活动连接并回收子进程后退出（最多等待约 3 秒）。
启动时若未设置 `NETREC_LOCK_OWNER`，会设置为 `web`，使 ctl 创建的操作锁标记为 Web 端发起。

### 参数与环境变量

| 参数 | 环境变量 | 默认值 | 说明 |
|---|---|---|---|
| `--port N` | `NETREC_WEB_PORT` | `8080` | 监听端口；命令行优先 |
| `--root DIR` | `NETREC_WEB_ROOT` | `/usr/share/netrec-web` | 静态资源根目录 |
| `--ctl PATH` | `NETREC_CTL` | `/usr/share/netrec/netrec-ctl.sh` | ctl 脚本路径 |
| `--log PATH` | `NETREC_WEB_LOG` | `/tmp/netrec-web.log` | 访问/错误日志（不记录 PIN/PSK/Cookie/token） |

也支持 `--port=8080` 形式；`--help` / `-h` 打印用法。未知参数退出码 2。

ctl 沿用其测试钩子环境变量（父进程环境透传给子进程）：`NETREC_ROOT`、`NETREC_RUN`、
`NETREC_CONF`、`NETREC_CACHE_FREE_OVERRIDE`、`NETREC_STREAM_TTL`、`NETREC_WIFI_LIB` 等。
本服务使用 `NETREC_ROOT` 定位本地上传目录（`<ROOT>/cache/images` 持久 / `<ROOT>/images` 内存盘）及备份文件下载路径。真实设备 `/cache` 仅 256 MiB，`system` 等大镜像应使用内存盘临时保存（`dest=ram`，重启后清空），或使用流式备份保存到电脑。

## 会话与安全

- `POST /api/session` JSON `{"pin":"314159"}`：PIN 来自 ctl `status` 的 `SSH_CODE`（不写日志、不出现在 API）。
- 成功：`Set-Cookie: netrec_session=<64 hex>; HttpOnly; SameSite=Strict; Path=/; Max-Age=1800`
  （32 字节 `/dev/urandom`，内存会话表，30 分钟空闲过期，最多 64 个会话）。
- 失败：`401 {"ok":false,"error":"bad-pin","message":...,"remaining":N,"remaining_attempts":N}`。
- 同一客户端 IP 连续 5 次失败后冷却 30 秒：`429 {"ok":false,"error":"rate-limited",...,"retry_after":30}` +
  `Retry-After` 头；冷却期间已有合法会话仍可用。
- 除 `/api/session` 外所有 `/api/*` 需会话 cookie，否则 `401 {"ok":false,"error":"unauthorized",...}`。
- 页面：`/login`、`/login.html`、`/favicon.ico`、`/assets/*` 公开；其余页面未登录时 `302 Location: /login`。
  `/` 映射 `index.html`（缺失时回退 `dashboard.html`）；无扩展名回退 `<name>.html`。
- 请求带 `Origin` 时校验与 `Host` 同源（含默认端口省略），不同源返回 `403 forbidden`。
- 路径解码后拒绝 `..` 段、反斜杠、控制字符、非法/空 `%` 编码；静态文件用 `O_NOFOLLOW` 打开，仅普通文件。
- 所有响应带 `X-Content-Type-Options: nosniff`、`Referrer-Policy: no-referrer`；
  API 为 `Cache-Control: no-store`，静态资源为 `no-cache`。
- 请求体（JSON）上限约 1 MiB；上传支持大文件流式落盘，上限 4 GiB；拒绝 `Transfer-Encoding: chunked`。
- 服务采用每连接一个 pthread（512 KiB 栈，最多 64 并发，超限 503），流式备份/大上传期间其他请求
  （如 `/api/status`）仍可响应。当前统一返回 `Connection: close`（不做 Keep-Alive）。
- ctl 输出如有 `device` 含 Xiaomi/Mi 6/sagit/小米 字样，API 替换为 `Android 设备`；
  `/api/status`、`/api/version` 不返回 `SSH_CODE`、`adb_up`、`adb_port` 等字段。

## 统一错误格式

```json
{"ok":false,"error":"lock-busy","message":"设备端正在执行刷写操作",
 "lock":{"state":"flash","owner":"gui","op":"flash","opid":"op-...","percent":0,"message":"..."}}
```

| HTTP | 典型 error |
|---|---|
| 400 | `bad-request`、`bad-name`、`bad-target`、`bad-mode`、`confirm-required`、`danger-ack-required`、`stream-only`、`bad-token`（流式下载无效令牌见 409）、`bad-source`、`bad-value`、`empty`、`length-required`、`chunked-not-supported` |
| 401 | `unauthorized`、`bad-pin` |
| 403 | `forbidden` |
| 404 | `not-found` |
| 409 | `exists`、`no-space`、`verify-failed`、`not-busy`、`bad-token` / `token-expired`（流式下载） |
| 423 | `lock-busy`（带 `lock` 对象；所有锁冲突统一 423） |
| 429 | `rate-limited`（带 `remaining`/`retry_after`） |
| 500 | `ctl-failed`、`io-error`、`md5-failed`、`pin-unavailable`、`reboot-failed` 等 |

## API 表

所有路径均为同源相对路径；下表除 `/api/session` 外均需登录 cookie。

### 会话 / 状态 / 系统

| 方法与路径 | 说明 |
|---|---|
| `POST /api/session` | 登录；body `{pin}`；设置会话 cookie |
| `GET /api/session` | `{ok,authenticated,expires_in?}`（无需登录） |
| `DELETE /api/session` | 销毁当前会话并清 cookie（无需登录） |
| `GET /api/status` | 设备/版本/网络/服务/存储/锁/flash/backup/restore/stock_backup 综合快照 |
| `GET /api/version` | `{ok,version,build,git,device,kernel}` |
| `POST /api/reboot` | body `{confirm:true,target?:"system"|"recovery"}`；缺 confirm 400；锁忙 423 |
| `GET /api/prefs` | 读取设备端 UI 偏好 `{ok,theme,lang}`（附加接口） |
| `PUT /api/prefs` | body `{theme?:"dark"|"light",lang?:"zh"|"en"}`（附加接口） |

`/api/status` 结构概要：

```json
{"ok":true,"device":"Android 设备","version":"3.0","gui_version":"3.0","build":"...","git":"...","kernel":"...",
 "network":{"wifi":"up|down","ssid":"","ip":"","gw":"","gateway":"","signal":0,"iface":"wlan0"},
 "services":{"ssh":false,"web":true,"web_port":8080,"ssh_ports":[22,2222]},
 "storage":{"cache_free":0,"ram_free":0,"free_space":0,"images_count":0,"backups_count":0,"images_dir":"/cache/images","backups_dir":"/cache/backups","backup_dir":"/cache/backups"},
 "lock":{"state":"idle|flash|backup|backup-stream|restore","owner":"","op":"","opid":"","percent":0,"message":""},
 "flash":{"state":"idle|precheck|running|verifying|done|error|cancelled","percent":0,"written":0,"total":0,"speed":0,"image":"","target":"","dryrun":false,"phase":"","verify_md5":"","image_md5":"","error":"","error_token":"","message":"","opid":"","owner":"","simulated":false,"snapshot":""},
 "backup":{"state":"idle|offer|running|verifying|done|error|cancelled","percent":0,"written":0,"total":0,"speed":0,"partition":"","name":"","dest":"","md5":"","phase":"","error":"","message":"","opid":"","owner":"","expires_in":0,"expires_at":"","url":"","offer_token?":"...","download_url?":"..."},
 "restore":{"state":"idle|running|verifying|done|error|cancelled","percent":0,"written":0,"total":0,"speed":0,"name":"","partition":"","phase":"","verify_md5":"","md5":"","error":"","message":"","opid":"","owner":""},
 "stock_backup":{"available":false,"name":"recovery-orig.img","md5":"","source":""}}
```

### Wi-Fi

| 方法与路径 | 说明 |
|---|---|
| `GET /api/wifi` | 当前连接状态 `{ok,connected,wifi,ssid,ip,gw,signal,signal_pct,iface}` |
| `POST /api/wifi/scan` | 扫描 AP：`{ok,count,aps:[{ssid,signal_dbm,signal_pct,security,freq,connected}]}` |
| `POST /api/wifi/connect` | body `{ssid,security?,psk?,confirm:true}`；缺 confirm 400；锁忙 423；可返回 `reboot_required/reboot` |
| `POST /api/wifi/disconnect` | body `{confirm:true}`；缺 confirm 400；锁忙 423 |

### 镜像 / 上传

| 方法与路径 | 说明 |
|---|---|
| `GET /api/images` | `{ok,images:[{name,size,md5,path,mtime,source:"cache"|"ram"}]}` |
| `GET /api/images/<name>/download` | 原文件下载（`Content-Disposition: attachment` + `X-Netrec-Md5`） |
| `POST /api/images/upload?name=<name>&overwrite=0|1&dest=cache|ram` | raw body + 必填 `Content-Length`；`dest=cache`（默认）写 `/cache/images`，`dest=ram` 写内存盘 `/images`（重启清空，用于 `system` 等大镜像；可用内存不足返回 409 `no-memory`）；成功 `{ok,name,size,md5,source,dest}` |
| `DELETE /api/images/<name>` | 删除；锁忙 423 |

上传流程：校验名字白名单（`.img`，仅 `A-Za-z0-9._-`，5..128 字符，拒绝 `..`）→ 锁检查
（任意锁忙 423）→ `ctl status cache_free` 空间检查 → 目标已存在且 `overwrite=0` 返回 409 `exists` →
写 `<ROOT>/cache/images/.upload-<32hex>.part` 或 `<ROOT>/images/.upload-<32hex>.part`（`O_EXCL`）→ 边收边算 MD5 → `fsync` →
`rename`（overwrite=1）或 `link`+`unlink`（overwrite=0，原子不覆盖）→ fsync 目录。
超限/断开/写入失败删除临时文件。支持 `Expect: 100-continue`（通过校验后才发 `100 Continue`）。

### 刷写

| 方法与路径 | 说明 |
|---|---|
| `POST /api/flash/check` | body `{image,target}` → `{ok,error,message,name,size,md5,target,part_size,part_dev,bootimg,risk,errors}`；失败按 token 映射状态码 |
| `POST /api/flash/start` | body `{image,target,mode:"dryrun"|"real",confirm?,danger_ack?}`；real 需 `confirm`，system 还需 `danger_ack`；返回 `{ok,opid,state,image,target,dryrun}` |
| `GET /api/flash/status` | flash 状态字段 + `lock` |
| `POST /api/flash/cancel` | 仅当锁 `op=flash` 且 `owner=web`；无锁 409 `not-busy`，非本端 423 |

### 备份 / 流式下载 / 恢复

| 方法与路径 | 说明 |
|---|---|
| `GET /api/backups` | `{ok,backups:[{name,partition,size,md5,mtime,stock,path,source}]}` |
| `POST /api/backups` | body `{partition,dest:"cache"|"stream",name?,overwrite?}`；system+cache 400 `stream-only`；cache 返回运行态；stream 返回 `{ok,state:"offer",opid,partition,dest,name,total,download_url:"/api/backups/stream?token=...",expires_in:300,owner:"web"}` |
| `GET /api/backups/stream?token=` | 认证后流式下载分区原始字节；`Content-Type: application/octet-stream`、`Content-Disposition: attachment; filename="<name>"`、`Content-Length`、`X-Netrec-Partition`；单次 token；客户端断开即 SIGTERM ctl 并等待释放锁 |
| `POST /api/backups/stream-cancel` | 取消进行/待接收的流式备份（仅 `op=backup-stream`） |
| `GET /api/backup/status` | 当前备份状态 + `lock`；`state=offer` 时额外返回 `offer_token` 与 `download_url`（供已认证 Web 接收设备端 offer）；`/api/backups/status` 为别名 |
| `POST /api/backup/cancel` | 取消备份；无锁 409 `not-busy`；非 web owner（非 offer 状态）423 |
| `GET /api/backups/<name>/download` | 下载备份文件（`X-Netrec-Md5`） |
| `DELETE /api/backups/<name>` | 删除备份；锁忙 423 |
| `POST /api/backups/<name>/restore` | body `{partition?,confirm:true,danger_ack?}`；system 需 `danger_ack`；返回 `{ok,opid,state,name,partition,total,owner}` |
| `GET /api/restore/status` | 恢复状态 + `lock` |
| `POST /api/restore/cancel` | 仅 `op=restore` 且 `owner=web`；无锁 409，非本端 423 |

流式备份状态机：`POST /api/backups dest=stream` → ctl `backup-start <part> dest=stream owner=web`
→ ctl 写 `state=offer` 并占 `backup-stream` 锁 → Web 返回 `download_url`（相对路径）→ 客户端带 cookie
请求 `GET /api/backups/stream?token=` → 服务先 `backup-status` 校验 offer+token，再 `posix_spawn`
ctl `backup-stream-read <part> <token>`，stdout 管道直接边读边写客户端（不整文件缓冲），stderr 捕获用于
错误 token 映射；正常结束等待子进程退出后 `backup-status` 中带 `md5`；客户端断开/写失败向子进程发
`SIGTERM` 并等待其释放锁（ctl 记录 `state=cancelled,error=client-abort`）。

### 日志 / 诊断

| 方法与路径 | 说明 |
|---|---|
| `GET /api/logs/sources` | `{ok,sources:[{id:"netrec"|"gui"|"ctl"|"web",path,size,lines}]}` |
| `GET /api/logs?source=<id>&lines=200` | 默认 JSON `{ok,source,lines,total,text}`；`Accept: text/plain` 返回纯文本；source 白名单，lines 1..5000 |
| `GET /api/logs/download?source=<id|all>` | 附件下载 `<id>.log` 或 `netrec-logs.txt`；文本经 ctl 脱敏 |
| `GET /api/dmesg` | `{ok,source:"dmesg",text,lines:[...]}`（ctl `dmesg-summary`，脱敏 MAC/凭据） |

## ctl 调用清单（直接 argv）

| API | ctl 命令 |
|---|---|
| 登录 | `status`（读取 `SSH_CODE`） |
| `/api/status` | `status`、`flash-status`、`backup-status`、`restore-status`、`lock-info` |
| `/api/version` | `version` |
| `/api/reboot` | `reboot <target>` |
| `/api/wifi` | `status` |
| `/api/wifi/scan` | `wifi-scan`（30s 超时） |
| `/api/wifi/connect` | `wifi-connect <ssid> <security> <psk>` |
| `/api/wifi/disconnect` | `wifi-disconnect` |
| `/api/images` | `images` |
| `/api/images/<name>/download` | `images`（查找路径/md5） |
| `POST /api/images/upload` | `lock-info`、`status`（`cache_free`）；`dest=ram` 另检查 `/proc/meminfo` `MemAvailable`（预留 256 MiB，测试可用 `NETREC_MEMINFO` 覆盖） |
| `DELETE /api/images/<name>` | `image-delete <name>` |
| `/api/flash/check` | `image-check <image> <target>` |
| `/api/flash/start` | `flash-start <image> <target> dryrun=0|1 [confirm=1] [danger_ack=1] owner=web`，随后 `flash-status` |
| `/api/flash/status` | `flash-status`、`lock-info` |
| `/api/flash/cancel` | `lock-info`、`flash-cancel` |
| `POST /api/backups` | `backup-start <part> dest=cache|stream [name=..] [overwrite=1] owner=web` |
| `GET /api/backups` | `backup-list` |
| `GET /api/backups/<name>/download` | `backup-list` |
| `DELETE /api/backups/<name>` | `backup-delete <name>` |
| `/api/backups/<name>/restore` | `restore-start <name> <part> confirm=1 [danger_ack=1] owner=web` |
| `/api/backup/status` | `backup-status`、`lock-info` |
| `POST /api/backup/cancel` | `lock-info`、`backup-status`/`backup-cancel` |
| `GET /api/backups/stream?token=` | `backup-status`、`backup-stream-read <part> <token>` |
| `/api/restore/status` | `restore-status`、`lock-info` |
| `/api/restore/cancel` | `lock-info`、`restore-cancel` |
| `/api/logs*` | `log-list`、`log-read <id> <lines|0>` |
| `/api/dmesg` | `dmesg-summary <n>` |
| `/api/prefs` | `ui-prefs`、`ui-prefs-set theme=.. lang=..` |
| 锁冲突辅助 | `lock-info`（补齐 lock-busy 输出缺失字段） |

所有 ctl 调用通过 `posix_spawn`/`posix_spawnp` 直接传 argv；stdout/stderr 用非阻塞 pipe + `poll` 捕获，
超时 SIGKILL 并回收子进程；流式读使用共享 stdout 管道。

## 测试

```sh
sh tools/nura/netrec-web/tests/test-web.sh
```

脚本自动 `make TARGET=host`，使用真实 ctl (`tools/nura/gui-netrec-ctl.sh`) + 临时
`NETREC_ROOT`/`NETREC_RUN`/`NETREC_CONF` 夹具、fake `reboot`/`dmesg`/`ip`/`iw`/`dd` 包装、
fake Wi-Fi 库和临时 docroot，在随机端口启动 `netrec-web-host` 并用 curl/python raw socket 覆盖：

- 静态页/登录跳转/路径穿越/非法编码/畸形请求/同源 Origin 校验
- 未登录 401、错误 PIN 剩余次数、5 次失败 429+Retry-After、正确登录 cookie、登出、过期/伪造 cookie
- `/api/status` 脱敏（无机型/PIN/ADB）、`/api/version`、prefs
- 锁忙 423 覆盖删除/备份/刷写/Wi-Fi/重启/恢复/上传
- Wi-Fi 状态/扫描/连接/断开确认
- 镜像列表/下载/上传/409 exists/overwrite=1/名字非法/缺 Content-Length/chunked/空上传/删除
- 刷写 check、dryrun/real 完成、confirm/danger_ack、取消、锁释放
- 备份 cache（含 md5/下载/覆盖/删除）、system+cache 拒绝
- 流式备份 5 MiB system 分区（Content-Length/头/md5/单次 token）、设备端 offer 经 `/api/backup/status` 接收、
  流式期间 `/api/status` 并发响应、客户端断开释放锁（`client-abort`）、stream-cancel
- 恢复 confirm/danger_ack/回读完成/取消
- 日志 sources/read/download/text 脱敏、dmesg 脱敏
- 重启 confirm/锁忙/BCB 写入、日志不含 PIN/Cookie/PSK/token、SIGTERM 优雅退出

要求：无需 root、不触碰真实设备；输出 `PASS`/`FAIL` 计数并以失败数作为退出码。

## 目录

```
tools/nura/netrec-web/
├── Makefile            host / aarch64 构建
├── netrec-web.c        main、参数/信号、监听、连接线程、静态文件
├── api.c               全部 /api/* 路由与 ctl 结果映射
├── http.c / http.h     最小 HTTP/1.1 解析/响应、URL 解码、路径安全
├── json.c / json.h     JSON 解析（顶层对象）与 JSON 字符串构建
├── session.c / session.h  内存会话 + 按 IP 失败限速 + 随机 hex
├── ctl.c / ctl.h       posix_spawn 运行 ctl、pipe 捕获/流式、key=value 解析
├── md5.c / md5.h       上传自校验 MD5
├── app.h               共享配置/日志/API 入口
├── tests/test-web.sh   host 自动化测试
└── README.md
```

静态资源目录 `static/` 随仓库提供（包 C 前端页面/JS/CSS/README），构建镜像时安装到 `/usr/share/netrec-web/`；公开仓库不提交 `build/` 与 `netrec-web-aarch64` 二进制。
