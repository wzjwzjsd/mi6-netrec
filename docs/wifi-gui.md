# Wi-Fi 扫描 / 连接（R17 设备侧后端）

> 面向：触屏 GUI（R18/task-21）联调、真机验证、后续维护。
> 纯主机实现的设备侧后端，最终在 Nura recovery（小米 6 sagit）里通过
> `/usr/share/netrec/netrec-ctl.sh` 暴露给 GUI；GUI 不需要知道 iw/wpa_cli/udhcpc。

## 1. 范围与文件

| 文件 | 作用 |
|---|---|
| `tools/nura/netrec-wifi.sh` | **新增**。Wi-Fi 扫描/连接/断开/状态库；被 GUI 桥和启动脚本 source |
| `tools/nura/gui-netrec-ctl.sh` | **修改**。安装为设备上的 `/usr/share/netrec/netrec-ctl.sh`；新增 4 个子命令 + 状态文件，原有子命令协议不变 |
| `tools/nura/netrec-net.sh` | **修改**。启动联网时优先使用 `/cache/nura-wifi.conf`（GUI 连接成功后保存），saved profile 走 DHCP→静态回退；默认开放 SSID 路径行为不变 |
| `tools/nura/tests/test-wifi.sh` | **新增**。主机单测（22 用例，fake iw/wpa_cli/udhcpc/ip） |
| `tools/nura/tests/fixtures/{bin,data}/` | **新增**。测试用假命令与扫描样本数据 |
| `docs/wifi-gui.md` | 本文档 |
| `recon/r17-wifi-notes.md` | 实测/单测证据 |

设备上相关既有资产（已在镜像中，R17 未改）：
`/usr/sbin/iw`、`/sbin/wpa_cli`、`/sbin/wpa_supplicant`、busybox `udhcpc/awk/ip`、
`/etc/netrec/wpa_supplicant.conf`（两个开放 SSID）、`/etc/netrec/netrec.conf`（静态 IP）。
`wpa_supplicant` 由 `netrec-net.sh` 以 `ctrl_interface=DIR=/run/wpa_supplicant` 启动，
所以 **所有 wpa_cli 调用都必须带 `-p /run/wpa_supplicant -i wlan0`**（否则报
`Failed to connect to non-global ctrl_ifname`；单测里 fake wpa_cli 会校验这一点）。

## 2. 固定协议（GUI 按此解析）

所有输出都是纯文本行，`|` 分隔；数值均为十进制。状态文件是 key=value 行。

> **协议已知限制（R25 记录）**：行协议按 `|` 分隔且**不做转义/引用**——SSID 若含 `|`，字段会错位（含制表符还会破坏 `wpa_cli scan_results` 解析），这类 SSID 当前不支持，详见 §8.7。状态文件仍是 key=value。

### 2.1 `netrec-ctl.sh wifi-scan`

扫描期间/结束后把结果写到 stdout（每个 AP 一行，信号强→弱）：

```
wifi|<ssid>|<signal_dbm>|<signal_pct>|<security>|<freq_mhz>|<connected:0|1>
```

- `signal_dbm`：整数 dBm（如 `-45`）
- `signal_pct`：`-90 dBm → 0`、`-30 dBm → 100`，线性并截断（公式见 §4.2）
- `security` ∈ `OPEN | WEP | WPA | WPA2 | WPA2/WPA3 | WPA3`（判定见 §4.1）
- `freq_mhz`：如 `2412`/`5180`
- `connected`：`1` = 该 SSID 是当前 wpa_supplicant 已关联的 SSID，否则 `0`

最后一行：

```
wifi-scan|done|count=<N>
```

失败时（stdout 只有一行，进程退出码非 0）：

```
wifi-scan|fail|error=<token>
```

状态文件 `$RUN/wifi.scan.state`（`$RUN` 默认 `/tmp/netrec`，见 §3）：

```
state=scanning|done|failed
count=<N>
error=<token>
```

### 2.2 `netrec-ctl.sh wifi-status`

```
wifi-status|connected=0|1|ssid=<...>|ip=<...>|gw=<...>|signal=<pct>
```

- `connected=1`：`wpa_cli status` 的 `wpa_state=COMPLETED`（`iw link` 作为兜底）
- `ssid`/`ip`/`gw`：无值时为**空**（例：`ssid=|ip=|gw=`）
- `signal`：当前连接信号百分比；未连接时 `0`
- 始终输出一行、退出码 0（即使没有 wlan0），便于 GUI 安全轮询

### 2.3 `netrec-ctl.sh wifi-connect <ssid> <security> [psk]`

- 参数必须由调用方按 shell 规则引用：**SSID 含空格必须整体加引号**
  （`wifi-connect "Cafe Guest" WPA2 "pass phrase"`）。
- `security` 白名单同上；`OPEN`/`WEP` 不需要 psk；其余必须给 psk，
  否则同步失败 `error=psk-required`。
- 语义：**后台 worker + 前台等待**。命令本身会阻塞到连接成功/失败
  （最长 `WIFI_CONNECT_DEADLINE=55s`），期间 worker 持续更新状态文件；
  GUI 的 shell backend 应把它当异步命令执行并轮询状态文件，不要阻塞 UI 线程。
- 完成时 stdout 一行：

```
wifi-connect|ok|ssid=<ssid>|ip=<ip>
wifi-connect|fail|error=<token>
```

- 状态文件 `$RUN/wifi.state`（每步重写）：

```
state=connecting|connected|failed|disconnected
ssid=<...>
error=<token 或空>
ip=<... 或空>
security=<security>          # 附加字段，GUI 可忽略
ip_source=dhcp|static        # 附加字段，GUI 可忽略
```

### 2.4 `netrec-ctl.sh wifi-disconnect`

```
wifi-disconnect|ok
```

断开 wpa_supplicant、清空 wlan0 的 IP/默认路由，`wifi.state` 写
`state=disconnected`。**不删除** `/cache/nura-wifi.conf`（下次启动仍会优先用它；
如需忘记网络，手工删文件后重启）。

### 2.5 错误码（`error=`）

| token | 场景 |
|---|---|
| `no-wlan0` | `/sys/class/net/wlan0` 不存在 |
| `scan-tool-missing` | 无 wpa_cli 且无 iw |
| `scan-timeout` | iw 兜底扫描超过预算（15s） |
| `scan-failed` / `parse-failed` | 扫描命令失败 / 解析失败 |
| `ssid-required` | wifi-connect 未给 SSID |
| `bad-security` | security 不在白名单 |
| `psk-required` | 加密网络没给 psk |
| `ctrl-start-failed` | wpa_supplicant 未运行且启动失败 |
| `add-network-failed` | `wpa_cli add_network` 失败 |
| `set-network-failed` | `set_network ssid/psk` 失败 |
| `select-network-failed` | `select_network` 失败 |
| `assoc-timeout` | 20s 内未到 `wpa_state=COMPLETED`（密码错/信号差/AP 拒绝） |
| `ip-config-failed` | DHCP 失败且静态回退也失败 |
| `connect-timeout` | 调用方等待超过 55s（worker 被 kill） |
| `wifi-backend-missing` | 镜像里没有 netrec-wifi.sh（构建未集成，见 §6），命令优雅失败 |

### 2.6 时间预算

| 操作 | 上限 |
|---|---|
| wifi-scan | ≤15s（wpa_cli 路径通常 1–4s；iw 兜底受 `WIFI_SCAN_BUDGET=15` 硬限） |
| wifi-connect | 关联 ≤20s（`WIFI_ASSOC_TIMEOUT`）+ DHCP ≤约 10s（`-t 5 -T 2`）+ 开销；ctl 等待上限 55s |

## 3. 状态机

扫描：

```
idle --wifi-scan--> scanning --ok--> done(count=N)
                        \--失败--> failed(error=...)
```

连接（worker 内部顺序）：

```
connecting
  ├─ ensure wpa_supplicant（未运行时用 saved profile/内置 conf 拉起）
  ├─ wpa_cli scan（让 supplicant 认识目标 BSS）
  ├─ add_network -> set_network ssid/key_mgmt/psk|wep_key0
  ├─ disable_network/remove_network 其它网络（防止自动回连旧 AP）
  ├─ select_network -> 轮询 wpa_state=COMPLETED（≤20s）
  ├─ DHCP：flush IP -> udhcpc -n -q -f -t 5 -T 2 -s <生成脚本>
  │     └─ 失败 -> 静态回退 NETREC_IP/PREFIX/GW（netrec.conf）
  ├─ 成功：可选保存 /cache/nura-wifi.conf（chmod 600）
  └─ connected(ssid, ip, ip_source)
失败路径：failed(error=assoc-timeout|ip-config-failed|...)
```

`wifi-status` 是只读查询，不改变状态机。

## 4. 实现要点

### 4.1 扫描：首选 wpa_cli，iw 兜底

1. 若 `wpa_cli -p /run/wpa_supplicant -i wlan0 ping` 通：
   先 `scan` 触发，再轮询 `scan_results`（≤4s，`WIFI_SCAN_WAIT`）。表格式：
   `bssid<TAB>freq<TAB>signal<TAB>flags<TAB>ssid`
2. 若拿不到任何 BSS 行：`iw dev wlan0 scan`，解析 BSS 块
   （`freq:`/`signal:`/`SSID:`/`RSN:`/`WPA:`/`capability:...Privacy`/
   `Authentication suites:`），带 15s 总预算（后台执行 + kill 超时）。
3. 两种来源都做：隐藏 SSID（空/`\x00...`）过滤；同 SSID 去重取最强；
   按 dBm 降序排序；标记当前已连接 SSID。

security 判定：

| 来源特征 | 结果 |
|---|---|
| flags/IE 含 `WPA3` 或 `SAE`，且含 `WPA2`/`RSN` | `WPA2/WPA3` |
| 仅 SAE/WPA3 | `WPA3` |
| 含 `WPA2` 或 `RSN` | `WPA2` |
| 含 `WPA-`（WPA1 IE） | `WPA` |
| Flags `[WEP]` 或 `Privacy` 且无 RSN/WPA | `WEP` |
| 都没有 | `OPEN` |

### 4.2 dBm → 百分比

```
pct = round((dbm + 90) * 100 / 60)，截断到 [0,100]
-90 → 0，-60 → 50，-45 → 75，-30 → 100；-95 → 0，-25 → 100
```

### 4.3 连接

- `add_network` 返回的 id 必须是数字，否则失败。
- SSID/psk 经 `_nw_wpa_quote()` 转义后以 `wpa_cli` 参数传给 supplicant
  （`set_network <id> ssid "\"<ssid>\""`，内部空格安全）；64 位十六进制 psk
  直接原样传（wpa_supplicant 的 raw key 形式），其它按 passphrase 引号包裹。
- PSK 网络：`psk + key_mgmt WPA-PSK`（WPA2/WPA2-WPA3 混合可连；
  **纯 WPA3-SAE 不支持**，见 §8）。WEP：best-effort `key_mgmt NONE` +
  `wep_key0` + `wep_tx_keyidx 0`。
- 连接前会把其它 network `disable_network`；同 SSID 的旧 network 会
  `remove_network`，避免 supplicant 自动选回旧网络。
- 关联失败时删除刚加的临时 network（不留垃圾配置）。
- 关联成功后才动 IP：先 flush 再 DHCP，DHCP 失败回退静态；两条路径都要求
  `ip -4 addr` 真的出现地址才算成功（不只看 udhcpc 退出码）。

### 4.4 DHCP（为什么自己生成事件脚本）

镜像里 **没有** `/usr/share/udhcpc/default.script`（busybox udhcpc 的默认脚本，
已从 `artifacts/nura/netrec-nura.img` 解包核实），因此 `wifi_apply_dhcp` 在
`$WIFI_RUN/udhcpc.script` 现场生成一个最小事件脚本：`bound/renew` 时
`ip addr add $ip/$mask`、`ip route add default via $router`、按 `$dns` 写
`$WIFI_RESOLV_CONF`（默认 `/etc/resolv.conf`）。这样即使镜像里缺默认脚本也能配置 IP。

命令：`udhcpc -i wlan0 -n -q -f -t 5 -T 2 -s /run/udhcpc.script`
（`-n` 拿不到租约退出、`-q` 拿到租约退出、`-f` 前台保证退出码/配置同步、
`-T 2` 把最坏耗时压到约 10s）。

### 4.5 保存 profile（供下次 recovery 启动）

连接成功后（默认 `WIFI_SAVE_CONFIG=1`，`/cache` 不 writable 时跳过）写
`/cache/nura-wifi.conf`：

- 内容本身是一份合法的 wpa_supplicant 配置（`network={ ssid=... key_mgmt=... }`），
  顶部注释带 `ssid/security/saved` 元数据；`chmod 600`。
- 下次启动 `netrec-net.sh` 优先 `wpa_supplicant -c /cache/nura-wifi.conf`，
  从而免 GUI 自动连回上次的 AP（开放或 WPA2-PSK 均可）。
- 明文 PSK 说明：recovery 里没有 Android keystore，/cache 是设备本地 ext4
  分区（Android 下仅 root 可读）；这是恢复环境内的便利换安全取舍。
  删掉该文件即回到内置开放 SSID 配置。

### 4.6 netrec-net.sh 启动集成

```
wpa_conf = /cache/nura-wifi.conf   (存在且含 network= 时)
         | /etc/netrec/wpa_supplicant.conf
```

- saved profile：先 DHCP，失败回退 `NETREC_IP/PREFIX/GW` 静态（与 GUI 连接一致）。
- 内置开放 SSID：保持原逻辑（关联后无条件静态 IP）。
- `do_full` 的 online 判定由「必须有 NETREC_IP」改为「有非 169.254 的 IPv4」，
  这样 saved profile 走 DHCP 也能正确 `mark_online`（清零 misc BCB、disarm watchdog）。
- 若镜像里没有 `netrec-wifi.sh`，`netrec-net.sh` 行为与 R16 完全一致（优雅降级）。

## 5. 单测（主机，无需设备/root）

```sh
cd mi6-netrec
sh -n tools/nura/netrec-wifi.sh tools/nura/gui-netrec-ctl.sh tools/nura/netrec-net.sh
tools/nura/tests/test-wifi.sh        # 22 passed, 0 failed
```

测试把 `tools/nura/tests/fixtures/bin` 前插到 `PATH`，用假 `iw` / `wpa_cli` /
`udhcpc` / `ip` 驱动库；所有状态目录都在 mktemp 临时目录里，不碰主机网络。
fixture：

| fixture | 行为 |
|---|---|
| `bin/wpa_cli` | 校验每次调用都带 `-p $CASE/wpa -i wlan0`（否则退出 4）；状态机（select 后第 N 次 status 变 COMPLETED，可配 999 模拟密码错）；`scan_results` 输出 `data/scan_results.txt`；记录所有调用到 `wpa.calls` |
| `bin/iw` | `scan` 输出 `data/iw_scan.txt`（可配失败）；`link` 输出连接/断开样本 |
| `bin/udhcpc` | ok 模式会真的调用库生成的 `-s` 事件脚本（从而验证 IP 配置路径），fail 模式返回 1 |
| `bin/ip` | 用两行状态文件模拟 addr/route，支持 show/flush/add/link/route add\|replace\|del |

`data/scan_results.txt` 覆盖：OPEN、WPA2、WPA2/WPA3 混合、WPA1、WEP、WPA3、
隐藏 SSID（空）、同 SSID 双 BSS（取最强）、弱信号 -95、SSID 含空格与引号
（`Cafe "Guest" & Bar`）。`data/iw_scan.txt` 覆盖 iw BSS 块解析的同类场景。

覆盖矩阵（22 用例，全部通过，host bash 与镜像内 busybox v1.37 ash 各跑一遍）：

1. scan：wpa_cli scan_results 解析/排序/去重/隐藏过滤/百分比/connected 标记/`-p -i` 校验
2. scan：iw 兜底解析（RSN/Privacy/WPA2/WPA3）
3. scan：无 wlan0 → `wifi-scan|fail|error=no-wlan0`
4. scan：iw 失败 → `scan-failed`
5. connect：OPEN 成功 + DHCP IP + profile 0600 + 旧网络 disable/remove
6. connect：WPA2-PSK（psk 含空格/引号/`&`）+ profile
7. connect：密码错 → `assoc-timeout` + 临时 network 清理
8. connect：DHCP 失败 → 静态回退（自定义 netrec.conf 10.1.2.3/24）
9. connect：无 wlan0
10. connect：加密网络缺 psk → `psk-required`（且不产生 wpa_cli 调用）
11. status：已连接完整行
12. status：未连接零值行
13. disconnect：wpa disconnect + IP 清空 + 状态文件
14. helper：wpa_supplicant 引号转义 / 64 位 hex psk
15. helper：saved profile 查找（缺失/损坏/有效）
16. syntax：`sh -n` 全部脚本 + fixtures
17. ctl：`wifi-scan` 协议 + scan 状态文件
18. ctl：`wifi-connect` 后 `wifi-status` 协议
19. ctl：`wifi-disconnect` 协议
20. ctl：legacy `status` 子命令不回归
21. ctl：未知子命令 exit 2，usage 列出 wifi-*
22. ctl：缺 netrec-wifi.sh → `wifi-backend-missing` 优雅失败 + 状态文件

测试证据：`recon/r17-wifi-notes.md`。

## 6. 构建集成（需要 lead / build owner 补 1 处）

> **R25 更新（2026-12-17）**：R20 公开导出时 `tools/build-nura-recovery.sh` 已经包含 `netrec-wifi.sh` 的预检、安装与静态 gate；以下 R17 记录保留作历史说明。

R17 **未改** `tools/build-nura-recovery.sh`（写作用域限制）。镜像要让 GUI 的
wifi-* 生效，需要把新库安装进 `/etc/netrec/`，最小改动 2 行：

1. `tools/build-nura-recovery.sh:155` 的必检文件列表加 `netrec-wifi.sh`
   （`for f in init netrec-common.sh ... netrec-wifi.sh netrec-ctl ...`）；
2. `tools/build-nura-recovery.sh:359` 的安装循环加 `netrec-wifi.sh`
   （`for f in netrec-common.sh ... netrec-net.sh netrec-wifi.sh netrec-watchdog.sh`）。

（可选）第 7 步静态 gate 的 required 列表加 `./etc/netrec/netrec-wifi.sh`。
否则：GUI 的 wifi-* 返回 `wifi-backend-missing`（可优雅降级），启动仍走 R16 旧逻辑。

另注：`gui/scripts/netrec-ctl.sh` 是 `tools/nura/gui-netrec-ctl.sh` 的 **git
跟踪副本**，R17 后两者已不同；改为 GUI host 测试用的话需同步（本任务写作用域不含 gui/**）。

**真机免重建立即验证**（把两个文件推到运行中的 Nura recovery，dropbear 无 scp，
用 ssh + stdin 重定向）：

```sh
cd mi6-netrec
ssh root@192.168.2.240 'cat > /etc/netrec/netrec-wifi.sh && chmod 755 /etc/netrec/netrec-wifi.sh' \
    < tools/nura/netrec-wifi.sh
ssh root@192.168.2.240 'cat > /usr/share/netrec/netrec-ctl.sh && chmod 755 /usr/share/netrec/netrec-ctl.sh' \
    < tools/nura/gui-netrec-ctl.sh
# 启动脚本的 saved-profile 逻辑（重启后仍生效）：
ssh root@192.168.2.240 'cat > /etc/netrec/netrec-net.sh && chmod 755 /etc/netrec/netrec-net.sh' \
    < tools/nura/netrec-net.sh
```

## 7. 真机验证步骤

前提：Nura recovery 已启动并联网（`ssh root@192.168.2.240`，22/2222 端口，
`~/.ssh/id_ed25519`），且镜像已重建或按 §6 手工推了文件。

```sh
SSH="ssh -i ~/.ssh/id_ed25519 -p 22 root@192.168.2.240"

# 0) 基础状态：wpa_supplicant 在跑、接口存在
$SSH 'pidof wpa_supplicant; ls /sys/class/net/wlan0; wpa_cli -p /run/wpa_supplicant -i wlan0 status'

# 1) 状态查询（应显示当前 boot SSID，connected=1）
$SSH 'sh /usr/share/netrec/netrec-ctl.sh wifi-status'

# 2) 扫描（≤15s；stderr 为空，stdout 一行一个 AP + done 行）
$SSH 'sh /usr/share/netrec/netrec-ctl.sh wifi-scan'
$SSH 'cat /tmp/netrec/wifi.scan.state'

# 3) 连接开放 AP（boot SSID；连接成功会 flush 并走 DHCP/静态回退）
$SSH 'sh /usr/share/netrec/netrec-ctl.sh wifi-connect "MyRouter-2.4G" OPEN'

# 4) 连接 WPA2 AP（示例；SSID/密码按实际替换，注意 shell 引号）
$SSH 'sh /usr/share/netrec/netrec-ctl.sh wifi-connect "CMCC-n7kw" WPA2 "你的密码"'
$SSH 'cat /tmp/netrec/wifi.state'
$SSH 'cat /cache/nura-wifi.conf; stat -c %a /cache/nura-wifi.conf'

# 5) 状态/断开
$SSH 'sh /usr/share/netrec/netrec-ctl.sh wifi-status'
$SSH 'sh /usr/share/netrec/netrec-ctl.sh wifi-disconnect'

# 6) 重启后验证 saved profile 自动联网（确认 recovery 能自己上线，不依赖 GUI）
$SSH 'reboot -f'   # 或从 GUI 点重启；再次进入 recovery 后：
$SSH 'sh /usr/share/netrec/netrec-ctl.sh wifi-status; cat /cache/nura-netrec.log | grep -E "wifi:|DHCP"'
```

排查命令：

```sh
$SSH 'iw dev wlan0 link'                              # 关联/信号
$SSH 'wpa_cli -p /run/wpa_supplicant -i wlan0 status' # wpa_state/ssid
$SSH 'cat /cache/nura-wifi.log'                       # 后端日志（连接过程）
$SSH 'cat /cache/nura-netrec.log'                     # 启动联网日志
$SSH 'ip -4 addr show dev wlan0; ip route'            # DHCP/静态结果
$SSH 'ls -l /run/wpa_supplicant/'                     # ctrl socket 是否存在
```

GUI 侧验证点：诊断页 → Wi-Fi 页，扫描列表出现 AP（OPEN/WPA2 标签、信号条）、
点击连接后状态文件从 connecting→connected、诊断页 Wi-Fi 胶囊变绿并显示新 IP。

回滚：recovery 重启会回 Android（misc BCB 已清）；若 saved profile 导致下次
recovery 启动连不上，ssh 进 recovery 后删 `/cache/nura-wifi.conf` 再重启，即回到
内置开放 SSID 配置（也可用 `netrec-ctl retry-wifi` 前先删文件）。

## 8. 风险与已知限制

1. **纯 WPA3-SAE 未实现**（按任务固定协议用 `psk+WPA-PSK`）：WPA2/WPA3 混合
   AP 会以 WPA2 连上；SAE-only AP 会 `assoc-timeout`。GUI 列表仍会显示 WPA3 标签。
2. **WEP 仅 best-effort**（`wep_key0`），未在真机验证；现代路由器基本不用。
3. **PSK 明文存 `/cache/nura-wifi.conf`**（0600，recovery 内无 keystore）；
   删除该文件即回退。
4. **DHCP 失败回退的静态 IP 是 192.168.2.240**：若目标 AP 不在 192.168.2.0/24，
   这个静态地址不可达（GUI 仍显示 connected+IP）；此时应改用有 DHCP 的 AP 或
   在 `/etc/netrec/netrec.conf` 改静态段。
5. **扫描耗时**：正常 1–4s；极端情况下 wpa_cli 无结果会走 iw 兜底，最长 15s。
   GUI 必须异步调用，不能卡 UI。
6. **wifi-connect 会 flush 当前 IP**（重新 DHCP）：若主机正通过同一 wifi ssh
   到 recovery，连接动作会短暂断连（换 AP 时必然断）；建议 Wi-Fi 切换用触屏
   或接受 ssh 重连。连接失败不会自动回旧 AP（旧 network 已 disable/remove）。
7. **SSID 含 `|`** 会破坏行协议（`|` 分隔、协议无转义，字段会错位）；含 tab 会破坏 wpa_cli scan_results
   解析。这类 SSID 未支持（现实极少）。`wifi-connect` 的 SSID 参数虽经 shell 引用，但 `wifi-scan`/`wifi-status` 的输出行无法表达 `|`。
8. **测试口 20s 关联超时**：错误密码表现为 `assoc-timeout`，GUI 可提示
   “密码错误或信号弱”让用户重试。
9. **构建未集成前**：`wifi-backend-missing`（§6），需 build script 添加安装行。

## 9. 状态文件路径速查

`$RUN` = `NETREC_RUN`，默认 `/tmp/netrec`（netrec-gui.sh / GUI 桥一致）：

| 文件 | 内容 |
|---|---|
| `/tmp/netrec/wifi.state` | connect 状态机（§2.3） |
| `/tmp/netrec/wifi.scan.state` | scan 状态（§2.1） |
| `/tmp/netrec/wifi.scan.results` | 最近一次扫描的 `wifi|...` 行（调试/GUI 兜底） |
| `/tmp/netrec/wifi.scan.raw` / `.iw` | wpa_cli 原始表 / iw 原始输出（调试） |
| `/tmp/netrec/wifi.pid` | 连接 worker pid（运行中才有） |
| `/cache/nura-wifi.conf` | 上次成功连接的 wpa_supplicant 配置（0600，下次启动优先） |
| `/cache/nura-wifi.log` | 后端日志 |
