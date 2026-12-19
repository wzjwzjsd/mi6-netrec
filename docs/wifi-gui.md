# Wi-Fi 扫描 / 连接（R17 设备侧后端 → R27/R28/R30 加固与重启式连接）

> 面向：触屏 GUI（R18/task-21）联调、真机验证、后续维护。
> 纯主机实现的设备侧后端，最终在 Nura recovery（小米 6 sagit）里通过
> `/usr/share/netrec/netrec-ctl.sh` 暴露给 GUI；GUI 不需要知道 iw/wpa_cli/udhcpc。
>
> **当前版本（R30，2026-12-17）**：连接/断开继续走「保存 profile + 写 misc `boot-recovery` +
> `reboot -f`」，不在运行中切网或重启 supplicant。R30 进一步：60 s 监督对活着的 supplicant
> **只** `reassociate`（不再 `enable/select`，也不 terminate/kill/restart）；坏 saved profile
> 先隔离 `.bad` 再写 BCB + 重启，下次开机无 saved profile 时按默认配置只关联一次（不再原地
> 重启 supplicant）；SSID/PSK 拒绝 CR/LF/控制字符（`bad-ssid`/`bad-psk`）；connect 先暂存
> profile、BCB 成功后才覆盖，disconnect 先 BCB 成功才删档/flush；`_nw_reboot_recovery()`
> 失败返回 `error=reboot-failed` + `state=failed`；misc 解析改 sed/白名单 + 4 MiB 校验；
> WPA3→`SAE`+`ieee80211w=2`，WPA2/WPA3→`WPA-PSK SAE`+`ieee80211w=1`；监督计时用墙钟 elapsed。
> 原因：运行中重启 supplicant、动态 `add_network/select_network`、`ip link set wlan0 down`
> 会让 WCN3990/ath10k 固件崩溃（`ath10k_snoc: firmware crashed!` + WMI `-108`），网络不可恢复。
> 真机证据、最新镜像与遗留限制见 §10；R32 新增 Web 控制台交互见 §11（R30 设备侧规则不变）。

## 1. 范围与文件

| 文件 | 作用 |
|---|---|
| `tools/nura/netrec-wifi.sh` | **R17 新增；R28/R30 重写连接路径**。Wi-Fi 扫描/连接/断开/状态库；被 GUI 桥和启动脚本 source。R27 的动态连接 worker 已被 R28 的“写 profile + 重启”取代；R30 加输入校验、staged profile、BCB 先行、WPA3 SAE 与 reboot-failed 处理 |
| `tools/nura/gui-netrec-ctl.sh` | 安装为设备上的 `/usr/share/netrec/netrec-ctl.sh`；R28 起 `wifi-connect` / `wifi-disconnect` 纯透传到 `netrec-wifi.sh`，原有子命令协议不变 |
| `tools/nura/netrec-net.sh` | 启动联网时优先使用 `/cache/nura-wifi.conf`（GUI 保存的 profile）；R27/R28/R30 起开机只关联一次、绝不 kill/terminate/restart 活着的 supplicant；home SSID 走静态 IP，其它 AP 走 DHCP→静态回退；坏 profile 隔离 `.bad` + BCB + 重启，下次开机无 saved profile 时按默认配置只关联一次 |
| `tools/nura/netrec-common.sh` | `netrec_online_now` / `netrec_is_online`（R27 真实在线判定）、supervision tick（R28/R30 非破坏性：60 s 只 `reassociate` 活 supplicant，墙钟 elapsed，180 s 回退）、`netrec_apply_static_ip` / `netrec_wifi_start_once` / `netrec_misc_dev`（R30 sed/白名单 + 4 MiB 校验）等 |
| `tools/nura/init` | `/init` 监督循环调用 `netrec_supervision_tick`；boot 确认与 watchdog 使用真实在线判定 |
| `tools/nura/netrec-watchdog.sh` | 240 s boot watchdog：`ONLINE` 标记或真实在线（wlan0 associated + 可用 IPv4 + sshd）才解除武装；R30 不再 source `/run/netrec.devs` |
| `tools/nura/tests/test-wifi.sh` | 主机单测（**33 用例**，fake iw/wpa_cli/wpa_supplicant/pidof/killall/pkill/reboot/udhcpc/ip/sync） |
| `tools/nura/tests/fixtures/{bin,data}/` | 测试用假命令与扫描样本数据（含 R30 的 fake `sync`） |
| `tools/nura/tests/test-runtime.sh` | 运行时/看门狗/监督/启动回退单测（**23 用例**） |
| `docs/wifi-gui.md` | 本文档 |
| `recon/r17-wifi-notes.md` | R17 实测/单测证据（历史；未随公开仓库发布） |

设备上相关既有资产（已在镜像中）：
`/usr/sbin/iw`、`/sbin/wpa_cli`、`/sbin/wpa_supplicant`、busybox `udhcpc/awk/ip`、
`/etc/netrec/wpa_supplicant.conf`（两个开放 SSID）、`/etc/netrec/netrec.conf`（静态 IP、
`NETREC_STATIC_SSIDS`）。`wpa_supplicant` 由 `netrec-net.sh` 以
`ctrl_interface=DIR=/run/wpa_supplicant` 启动，所以 **所有 wpa_cli 调用都必须带
`-p /run/wpa_supplicant -i wlan0`**（否则报 `Failed to connect to non-global ctrl_ifname`；
单测里 fake wpa_cli 会校验这一点）。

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

状态文件 `$RUN/wifi.scan.state`（`$RUN` 默认 `/tmp/netrec`，见 §9）：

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

### 2.3 `netrec-ctl.sh wifi-connect <ssid> <security> [psk]`（R28/R30）

- 参数必须由调用方按 shell 规则引用：**SSID 含空格必须整体加引号**
  （`wifi-connect "Cafe Guest" WPA2 "pass phrase"`）。
- `security` 白名单：`OPEN`、`WEP`、`WPA`、`WPA2`、`WPA2/WPA3`、`WPA3`；`OPEN`/`WEP`
  不需要 psk；其余必须给 psk，否则同步失败 `error=psk-required`。
- **输入校验（R30）**：SSID/PSK 在入口拒绝 CR/LF 及所有控制字符（0x01–0x1f、0x7f），
  分别返回 `error=bad-ssid` / `error=bad-psk`，`wifi.state` 写 `state=failed`；旧 profile
  不会被破坏，也不会写入 wpa_supplicant 指令注入。
- **语义（按当前关联 SSID 分支）**：
  1. **同 SSID**（目标 SSID == 当前关联 SSID 且 `wpa_state=COMPLETED`）：立即成功。
     写 `ONLINE` 标记与 `state=connected`，输出
     `wifi-connect|ok|ssid=<ssid>|ip=<ip>`。**不扫描、不碰 supplicant、不重启**；
     若是 `NETREC_STATIC_SSIDS` 中的 home SSID，仅重新应用静态地址（纯地址操作）；
     其它 AP 只在当前没有可用 IPv4 时补走 DHCP→静态回退。
  2. **不同 SSID**：校验参数 → 生成新 profile 到暂存文件
     `/cache/nura-wifi.conf.staged.$$`（0600，合法 wpa_supplicant 配置）→
     写 misc 首 4 KiB 为 `boot-recovery`（BCB，先校验 misc 设备）→ 成功后 `mv` 覆盖
     `/cache/nura-wifi.conf` → `wifi.state` 写 `state=connecting`（附提示 `message=`）→
     `sync` → `reboot -f`；ctl 输出 `wifi-connect|ok|reboot=1`。**本次启动不会尝试关联新
     SSID**。若 profile 写入失败 → `profile-write-failed`（旧 profile 保留）；若 BCB 写入
     失败 → `misc-write-failed`（删除暂存文件，旧 profile 保留）；若 `reboot -f` 失败 →
     `error=reboot-failed` 且 `wifi.state` 写 `state=failed`（新 profile 已提交）。
- 完成时 stdout 一行：

```
wifi-connect|ok|ssid=<ssid>|ip=<ip>     # 同 SSID，立即可用
wifi-connect|ok|reboot=1                # 不同 SSID：profile 已保存，正在重启 recovery
wifi-connect|fail|error=<token>         # 参数/profile/misc 失败，未重启
```

- 状态文件 `$RUN/wifi.state`（每步原子重写）：

```
state=connecting|connected|failed|disconnected
ssid=<...>
error=<token 或空>
ip=<... 或空>
security=<security>          # 附加字段，GUI 可忽略
ip_source=dhcp|static        # 附加字段，GUI 可忽略
message=<提示文本>           # 重启式连接/断开时可选写入，GUI 可忽略
```

- **WPA3/WPA2-WPA3 写入（R30）**：`WPA3` → `key_mgmt=SAE` + `ieee80211w=2`；
  `WPA2/WPA3` → `key_mgmt=WPA-PSK SAE` + `ieee80211w=1`；不再降级为纯 `WPA-PSK`。
  WPA3 仍属 experimental（未经真机 AP 验证，见 §8）。
- **profile 注释**：只写 `# security=`、`# ssid_len=`、`# saved=`，不再插值原始 SSID。
- **重启后的连接**：下次 recovery 开机由 `netrec-net.sh` 读取 saved profile 只关联一次：
  `NETREC_STATIC_SSIDS` 中的 home SSID 直接静态 IP（`192.168.2.240/24`）；其它 AP
  先 DHCP、失败回退静态；坏 profile 先隔离 `.bad`，再写 `boot-recovery` BCB 并重启，下次
  开机无 saved profile 时按默认配置只关联一次；若 BCB/重启失败则不动 supplicant，继续
  180 s 回 Android（见 §4.6、§8）。
- **没有同步错误反馈**：不同 SSID 时 ctl 在重启前无法知道密码是否正确/AP 是否可达，
  因此总是先返回 `ok|reboot=1`（除非 BCB/reboot 写入本身失败）；失败会在下次启动的
  saved profile 关联阶段暴露（`.bad` + BCB + 重启 → 默认配置一次），见 §8.8。

### 2.4 `netrec-ctl.sh wifi-disconnect`（R28/R30）

```
wifi-disconnect|ok|reboot=1             # 成功：已删除 saved profile，正在重启 recovery
wifi-disconnect|fail|error=<token>      # 失败：misc 不可写，未重启
```

顺序（R30）：先写/校验 misc `boot-recovery`（失败返回 `misc-write-failed`，保留
profile 与 IPv4），成功后删除 `/cache/nura-wifi.conf`（及 `.bad`）、清掉 wlan0 的 IPv4 与
默认路由、`wifi.state` 写 `state=disconnected`（附 `message=`）、`sync`、`reboot -f`，
输出 `wifi-disconnect|ok|reboot=1`；`reboot -f` 失败返回 `error=reboot-failed` 且
`wifi.state` 写 `state=failed`。重启后回到内置 `/etc/netrec/wpa_supplicant.conf`（两个
开放 SSID）。不再在运行中调用 `wpa_cli disconnect` 或 flush 后留在旧 supplicant 上。

### 2.5 错误码（`error=`）

| token | 场景 |
|---|---|
| `no-wlan0` | `/sys/class/net/wlan0` 不存在（scan/connect） |
| `scan-tool-missing` | 无 wpa_cli 且无 iw |
| `scan-timeout` | iw 兜底扫描超过预算（15s） |
| `scan-failed` / `parse-failed` | 扫描命令失败 / 解析失败 |
| `ssid-required` | wifi-connect 未给 SSID |
| `bad-ssid` / `bad-psk` | SSID/PSK 含 CR/LF 或控制字符（R30） |
| `bad-security` | security 不在白名单 |
| `psk-required` | 加密网络没给 psk |
| `profile-write-failed` | 写暂存/最终 `/cache/nura-wifi.conf` 失败（目录不可写/磁盘满等） |
| `misc-write-failed` | 找不到 4 MiB misc 分区或写 BCB 失败（connect 保留旧 profile；disconnect 保留 profile/IP） |
| `reboot-failed` | `_nw_reboot_recovery()` 返回非 0（`reboot -f` 失败；R30，`state=failed`） |
| `wifi-backend-missing` | 镜像里没有 netrec-wifi.sh（构建未集成），命令优雅失败 |

> R17 动态连接路径的 `add-network-failed`、`set-network-failed`、
> `select-network-failed`、`ctrl-start-failed`、`assoc-timeout`、`ip-config-failed`、
> `connect-timeout` 在 R28/R30 的 `wifi-connect` 中**不再产生**（没有运行时关联/worker）。
> 关联超时只发生在下次启动的 saved profile 阶段，记录在 `/cache/nura-netrec.log` 与
> `/cache/nura-wifi.log`，不会作为 `wifi-connect` 的 stdout 错误返回。

### 2.6 时间预算

| 操作 | 上限/行为 |
|---|---|
| wifi-scan | ≤15s（wpa_cli 路径通常 1–4s；iw 兜底受 `WIFI_SCAN_BUDGET=15` 硬限） |
| wifi-connect（同 SSID） | 接近即时（只做 status 查询 + 可选地址配置） |
| wifi-connect（不同 SSID） | 暂存 profile + 写 BCB + 提交 profile + `sync` + `reboot -f`，通常 1–2s 内返回 `reboot=1` |
| wifi-disconnect | 写 BCB + 删 profile/flush IPv4 + `sync` + `reboot -f`，通常 1–2s 内返回 `reboot=1` |
| 下次启动 saved profile 关联 | 关联 ≤20s（`WIFI_ASSOC_TIMEOUT`，10s 时 reassociate 一次）+ DHCP ≤约 10s 或直接静态 |
| GUI 侧超时 | `wifi-scan` 25s、`wifi-connect` 45s、`wifi-status` 10s、`wifi-disconnect` 10s（`backend_shell.c`）；R28 正常路径远低于上限 |

## 3. 状态机

扫描（R17 语义，R28 未变）：

```
idle --wifi-scan--> scanning --ok--> done(count=N)
                        \--失败--> failed(error=...)
```

连接（R28）：

```
wifi-connect
  ├─ 参数校验（ssid/控制字符/security/psk/wlan0）── 失败 --> failed(error=...)，不重启
  ├─ 目标 SSID == 当前关联 SSID 且 COMPLETED
  │     ├─ 写 ONLINE marker
  │     ├─ home SSID：重新应用静态 IP；其它：缺 IP 时 DHCP→静态
  │     └─ connected(ssid, ip, ip_source)，输出 ok|ssid=...|ip=...
  └─ 不同 SSID
        ├─ 暂存 /cache/nura-wifi.conf.staged.$$（0600；合法 wpa_supplicant 配置）
        ├─ 写 misc boot-recovery BCB（失败：删暂存，旧 profile 保留，misc-write-failed）
        ├─ BCB 成功后 mv 覆盖 /cache/nura-wifi.conf，state=connecting（message=…）
        ├─ reboot -f（失败：error=reboot-failed + state=failed）；输出 ok|reboot=1
        └─ 下次启动：
              saved profile 关联（≤20s）
                ├─ 成功：home SSID 静态 IP；其它 DHCP→静态 → ONLINE → 正常启动
                └─ 失败：隔离为 .bad → 写 boot-recovery BCB → reboot -f
                      （BCB/reboot 失败：不碰 supplicant，继续 180s 回退）
                      └─ 再下次启动（无 saved profile）：默认配置只关联一次
                            ├─ 成功：静态 IP → ONLINE
                            └─ 失败：无 ONLINE → 60s 非破坏重试 → 180s 回 Android
```

断开（R28/R30）：

```
wifi-disconnect
  ├─ 写/校验 misc boot-recovery BCB（失败：misc-write-failed，profile/IP 保留）
  ├─ 删除 /cache/nura-wifi.conf（及 .bad）+ flush IPv4/默认路由
  ├─ state=disconnected → sync → reboot -f；输出 ok|reboot=1
  │     （reboot 失败：error=reboot-failed + state=failed）
  └─ 下次启动按内置默认配置关联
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

> R28 的 `wifi-scan` 仍会触发一次 wpa_cli/iw 扫描；**`wifi-connect` 不再扫描**。
> 在恢复环境里主动扫描不会重启 supplicant 或 down 接口；仍未在固件崩溃场景下单独验证。

### 4.2 dBm → 百分比

```
pct = round((dbm + 90) * 100 / 60)，截断到 [0,100]
-90 → 0，-60 → 50，-45 → 75，-30 → 100；-95 → 0，-25 → 100
```

### 4.3 连接（R28/R30 重启式）

- **同 SSID 快路径**：先读当前 SSID（`wpa_cli status`，缺省用 `iw link`）并确认
  `wpa_state=COMPLETED`；命中后不调用 `scan`/`add_network`/`select_network`/`killall`，
  不写 misc、不重启。home SSID 用 `wifi_apply_static` 重新应用静态地址（地址操作不会
  动 supplicant 或固件）；其它 AP 仅在 IPv4 缺失/链路本地时补 DHCP→静态。
- **不同 SSID**：参数校验通过后（入口拒绝 CR/LF/控制字符；`_nw_write_wpa_conf` 写入
  边界再次校验），`_nw_write_wpa_conf` 生成完整单网络 wpa_supplicant 配置：
  - 先写暂存文件 `/cache/nura-wifi.conf.staged.$$`，`chmod 600`；BCB 写成功后才 `mv`
    覆盖正式 profile（默认 `/cache/nura-wifi.conf`，`WIFI_CACHE_CONF` 可覆盖）；
  - `ctrl_interface=DIR=$WPA_CTRL_DIR`、`update_config=0`、`ap_scan=1`；
  - `OPEN` → `key_mgmt=NONE`；`WEP` → `key_mgmt=NONE` + `wep_key0` + `wep_tx_keyidx=0`；
    `WPA`/`WPA2` → `psk=...` + `key_mgmt=WPA-PSK`；`WPA2/WPA3` → `psk=...` +
    `key_mgmt=WPA-PSK SAE` + `ieee80211w=1`；`WPA3` → `psk=...` + `key_mgmt=SAE` +
    `ieee80211w=2`；
  - SSID/PSK 经 `_nw_wpa_quote()` 转义（`\` 与 `"`）；64 位十六进制 PSK 原样写为
    raw key，其它按带引号 passphrase；profile 注释头只有 `# security=`、`# ssid_len=`、
    `# saved=`（R30：不再插值原始 SSID）；
  - 临时文件 + `chmod 600` + `mv` 原子落盘。
- 顺序（R30）：写 BCB 前 `wifi.state` 先置 `state=connecting`；BCB 写入用 4 KiB 全零块 +
  `WIFI_BOOT_CMD`（默认 `boot-recovery`）`dd conv=notrunc`，`sync` 后 `reboot -f`；只有
  `_nw_reboot_recovery()` 成功返回 0 才输出 `ok|reboot=1`。misc 解析顺序见 §4.5。
- 写 profile 或 BCB 失败时不重启，分别返回 `profile-write-failed` /
  `misc-write-failed`（BCB 失败时删除暂存文件、旧 profile 原样保留），`wifi.state` 置
  `state=failed` 并保留真实 `error=`；`reboot -f` 失败返回 `error=reboot-failed` 且
  `state=failed`。
- 不再有 `add_network`/`set_network`/`select_network`/`disable_network`/
  `remove_network`/后台 worker；连接成功后 supplicant 仍由**下次启动**的
  saved-profile 配置驱动。任何路径都不再 `enable_network`/`select_network`/terminate/
  kill/restart 活 supplicant。

### 4.4 DHCP（为什么自己生成事件脚本）

镜像里 **没有** `/usr/share/udhcpc/default.script`（busybox udhcpc 的默认脚本，
已从镜像解包核实），因此 `wifi_apply_dhcp` 在 `$WIFI_RUN/udhcpc.script` 现场生成一个
最小事件脚本：`bound/renew` 时 `ip addr add $ip/$mask`、`ip route add default via
$router`、按 `$dns` 写 `$WIFI_RESOLV_CONF`（默认 `/etc/resolv.conf`）。这样即使镜像里缺
默认脚本也能配置 IP。

命令：`udhcpc -i wlan0 -n -q -f -t 5 -T 2 -s /run/udhcpc.script`
（`-n` 拿不到租约退出、`-q` 拿到租约退出、`-f` 前台保证退出码/配置同步、
`-T 2` 把最坏耗时压到约 10s）。

`wifi_apply_static`（R28 也用于 home SSID 的启动路径）：flush 旧地址/路由 → 加
`NETREC_IP/NETREC_PREFIX` → link up → 加默认路由（失败时 `replace`）→ 写 DNS。

### 4.5 保存 profile 与 misc BCB

- profile 路径默认 `/cache/nura-wifi.conf`（`WIFI_CACHE_CONF`），0600；内容本身是一份
  合法的 wpa_supplicant 配置。R30 先写 `.staged.$$`，misc BCB 写成功后才 `mv` 覆盖正式
  profile（BCB 失败保留旧 profile），然后在重启前生效。
- 失败处理（R30）：`netrec-net.sh` 先把坏 profile 改名为 `/cache/nura-wifi.conf.bad`
  （`_wifi_quarantine_profile`），再写 `boot-recovery` BCB 并 `reboot -f`；下次开机无
  saved profile 时按内置 `/etc/netrec/wpa_supplicant.conf` 只关联一次（不再原地
  terminate/重启 supplicant）。BCB/重启失败时不碰 supplicant，返回失败交 180s Android
  fallback。
- 明文 PSK 说明：recovery 里没有 Android keystore，/cache 是设备本地 ext4 分区
  （Android 下仅 root 可读）；这是恢复环境内的便利换安全取舍。删掉该文件即回到内置
  开放 SSID 配置。
- `misc` 解析顺序（`wifi_connect` 写 BCB、`/init` 180s 清 BCB、watchdog/坏 profile 回退
  共用同一优先级；R30 不再 `source /run/netrec.devs`）：
  1. `/run/netrec.devs` 的 `DEV_MISC`（用 sed 解析 `DEV_MISC=`/`DEV_CACHE=`，路径白名单：
     绝对路径、无 `..`、仅 `[A-Za-z0-9/_.-]`）；
  2. `MISC_PART_DEV`，其次 `MISC_PART`（`/etc/netrec/netrec.conf`）；
  3. `/dev/block/by-name/misc`、`/dev/block/bootdevice/by-name/misc`、
     `/dev/disk/by-partlabel/misc`；
  4. `/sys/class/block/sd*` 中 4 MiB（8192 扇区）的分区扫描：优先与 cache 同 LUN 的候选，
     否则唯一候选；
  5. `NETREC_MISC_FALLBACK`（默认 `/dev/sda9`，作为最后手段仅做 4 MiB 尺寸校验，不做
     全局唯一性判断）。
  所有候选（包括 fallback）都必须存在、非目录且 sysfs 尺寸为 8192 扇区；BCB 写入为
  4 KiB 全零 + 命令串，`conv=notrunc` + `sync`。

### 4.6 netrec-net.sh 启动集成（R27/R28/R30）

```
wpa_conf = /cache/nura-wifi.conf   (存在且含 network= 时；wifi_saved_conf_path)
         | /etc/netrec/wpa_supplicant.conf
```

- 启动路径只关联一次：`netrec_wifi_start_once` 在 supplicant 不存在时启动一次
  （清理 stale ctrl socket 仅在无存活进程时）；若已有活着的 supplicant 则**始终保留**
  并返回 0，不再 terminate/restart（R30）。
- saved profile 关联成功（≤20s，10s 时 reassociate 一次）后：
  - 解析 saved conf 的 `ssid=`（支持 `\"`/`\\` 转义）；
  - SSID 在 `NETREC_STATIC_SSIDS`（默认 `MyRouter-2.4G MyRouter-5G`）→ 直接静态 IP；
    静态失败才回落 DHCP；
  - 其它 AP：先 DHCP，失败回退 `NETREC_IP/PREFIX/GW` 静态（与 GUI 一致）。
- saved profile 关联或地址失败 → `.bad` 隔离 → 写 `boot-recovery` BCB → `reboot -f`
  （R30，`_wifi_reboot_to_default`）：
  - **不** terminate/kill/restart 活着的 supplicant；下次 recovery 开机无 saved profile，
    按内置默认配置只关联一次；
  - 若 `.bad` 重命名失败、BCB 写失败或 `reboot -f` 失败：不碰 supplicant，记录日志并
    返回失败，交 `/init` 监督 180s Android fallback。
  - 默认配置成功 → 静态 IP + ONLINE；失败 → `start_wifi` 返回 1，无 ONLINE。
- `netrec-net.sh wifi default`（或 `WIFI_FORCE_DEFAULT=1`）跳过 saved profile，仅用内置
  配置；`/init` 的 60 s 重试固定传 `wifi default`，避免坏 saved profile 吃掉重试预算。
- `do_full` 的 boot 确认与 watchdog 使用 `netrec_is_online()`：
  `ONLINE` 标记 **或** 真实在线（wlan0 associated + 可用 IPv4 + sshd 监听）。
- 若镜像里没有 `netrec-wifi.sh`，`netrec-net.sh` 行为与 R16 完全一致（优雅降级）。

### 4.7 `/init` 监督与 watchdog（R27/R28/R30）

- 真实在线：`netrec_online_now = netrec_wifi_associated && ip_any_assigned && ssh_listening`
  （关联用 `iw dev wlan0 link` 的 `Connected to`；`ip_any_assigned` 排除 169.254）。
  `netrec_is_online = [ -f "$ONLINE" ] || netrec_online_now`。
- `/init` 每 30s 调用 `netrec_supervision_tick`（`NETREC_SUPERVISE_*` 状态）：
  - 在线 → 清零丢失计时/重试标记；恢复时记 `online restored after Ns`；
  - 未关联但仍有 IPv4 → 记录 stale IP 并 flush（防止假在线）；
  - 离线计时（R30）用 `date +%s` 墙钟 elapsed 推进（最小步长 interval=30s，避免 60s
    重试阻塞导致 180s 漂移）；
  - ≥60s 且未重试 → **非破坏性**重试默认配置：活着的 supplicant **只** `reassociate`
    （R30：不再 `enable_network`/`select_network`，也不 terminate/kill/restart）；只有
    supplicant 不存在时才用默认配置启动一次；
  - ≥180s → 清 misc BCB（解析同 §4.5，经 sed/白名单 + 4 MiB 校验）→ `sync` →
    `reboot -f`（返回则重试一次）。
- boot watchdog（`NETREC_TIMEOUT=240`）仍独立运行，在线即解除；240s 到点同样清 BCB
  回 Android（R30 解析 `/run/netrec.devs` 不再 `source`）。两个安全网互不冲突：监督
  180s 先回退，watchdog 240s 兜底。

## 5. 单测（主机，无需设备/root）

```sh
cd mi6-netrec
sh -n tools/nura/netrec-wifi.sh tools/nura/gui-netrec-ctl.sh tools/nura/netrec-net.sh
tools/nura/tests/test-wifi.sh        # 33 passed, 0 failed
tools/nura/tests/test-runtime.sh     # 23 passed, 0 failed（隔离运行，见下）
```

测试把 `tools/nura/tests/fixtures/bin` 前插到 `PATH`，用假 `iw` / `wpa_cli` /
`wpa_supplicant` / `pidof` / `killall` / `pkill` / `reboot` / `sync` / `udhcpc` / `ip`
驱动库；所有状态目录都在 mktemp 临时目录里，不碰主机网络。R30 的假 `sync` 只返回 0，
避免 host 测试 flush 宿主机文件系统（设备 BCB 写入仍调用真实 `sync`）。fixture：

| fixture | 行为 |
|---|---|
| `bin/wpa_cli` | 校验每次调用都带 `-p $CASE/wpa -i wlan0`（否则退出 4）；按当前 running+conf 判定 status/ping；支持 `FAKE_BAD_SSIDS`、`COMPLETE_AFTER`、`REASSOC_HELPS`、`scan_results` 输出 `data/scan_results.txt`；记录调用到 `wpa.calls`；R28/R30 不再支持 `add_network` 等动态命令（误用会报错） |
| `bin/wpa_supplicant` | 严格复现 `ctrl_iface exists and seems to be in use`（socket 未清则启动失败）；记录 conf/start 次数，设置 `wpa.running` 与 ctrl socket；可配启动失败次数 |
| `bin/killall` / `bin/pkill` / `bin/pidof` | 模拟进程信号/存活（含忽略 SIGTERM 直到 -9 的 stubborn 场景）；不替 helper 清 socket |
| `bin/reboot` / `bin/reboot-wifi.sh` | 记录 `reboot -f` 调用，不真重启主机；供 connect/disconnect/180s 回退与 reboot-failed 断言 |
| `bin/sync` | R30 host fixture：`exit 0`，不 flush 宿主机文件系统 |
| `bin/iw` | `scan` 输出 `data/iw_scan.txt`（可配失败）；`link` 输出连接/断开样本 |
| `bin/udhcpc` | ok 模式会真的调用库生成的 `-s` 事件脚本（从而验证 IP 配置路径），fail 模式返回 1 |
| `bin/ip` | 用状态文件模拟 addr/route，支持 show/flush/add/link/route add\|replace\|del |

`data/scan_results.txt` 覆盖：OPEN、WPA2、WPA2/WPA3 混合、WPA1、WEP、WPA3、
隐藏 SSID（空）、同 SSID 双 BSS（取最强）、弱信号 -95、SSID 含空格与引号
（`Cafe "Guest" & Bar`）。`data/iw_scan.txt` 覆盖 iw BSS 块解析的同类场景。

覆盖矩阵（**33 用例，全部通过**；host sh 与镜像内 busybox ash 均验证过扫描/解析基础路径）：

1. scan：wpa_cli scan_results 解析/排序/去重/隐藏过滤/百分比/connected 标记/`-p -i` 校验
2. scan：iw 兜底解析（RSN/Privacy/WPA2/WPA3）
3. scan：无 wlan0 → `wifi-scan|fail|error=no-wlan0`
4. scan：iw 失败 → `scan-failed`
5. connect：同 SSID 立即 ok（无 probe/restart/reboot/profile 写入）
6. connect：不同 SSID 暂存/保存 OPEN profile（0600）+ misc `boot-recovery` + `reboot -f`
7. connect：WPA2-PSK profile（`psk=` + `key_mgmt=WPA-PSK`）
8. connect：SSID/PSK 转义（空格/引号/反斜杠）写入 profile
9. connect：同 SSID 且为 home SSID → 静态 IP，不走 DHCP
10. connect：加密 AP 缺 psk → `psk-required`，不重启
11. connect：无 wlan0 → `error=no-wlan0`
12. connect：非法 security → `error=bad-security`
13. connect：无 misc 设备 → `error=misc-write-failed`，不重启，旧 profile 保留
14. connect：profile 写入失败 → `error=profile-write-failed`，不重启
15. connect：SSID/PSK 换行/控制字符拒绝（`bad-ssid`/`bad-psk`），不产生注入配置
16. connect/disconnect：`reboot -f` 返回非 0 → `error=reboot-failed`，`state=failed`
17. connect/disconnect：misc 失败保留 saved profile + IPv4
18. connect：WPA3=`SAE`+`ieee80211w=2`；WPA2/WPA3=`WPA-PSK SAE`+`ieee80211w=1`
19. helper：`netrec_misc_dev` 安全解析（不 source、白名单、4 MiB 校验，含 fallback）
20. disconnect：写 misc `boot-recovery` + 删 profile + `reboot -f`
21. status：已连接完整行
22. status：未连接零值行
23. helper：wpa_supplicant 引号转义 / 64 位 hex psk 原样 raw key
24. helper：saved profile 查找（缺失/损坏/有效）
25. helper：saved profile SSID 解析 + `NETREC_STATIC_SSIDS` 匹配
26. syntax：`sh -n` 全部脚本/fixtures；静态扫描禁止动态/破坏性连接路径（跨 netrec-wifi/common/net/init）
27. ctl：`wifi-scan` 协议 + scan 状态文件
28. ctl：`wifi-connect` 同 SSID 后 `wifi-status` 协议
29. ctl：`wifi-connect` 不同 SSID → saved profile + `ok|reboot=1`
30. ctl：`wifi-disconnect` → `ok|reboot=1`
31. ctl：legacy `status` 子命令不回归
32. ctl：未知子命令 exit 2，usage 列出 wifi-*
33. ctl：缺 netrec-wifi.sh → `wifi-backend-missing` 优雅失败 + 状态文件

运行时/看门狗/监督另由 `tools/nura/tests/test-runtime.sh` 覆盖（**23 用例**）：真实在线
判定（关联+IPv4+sshd，7 个 watchdog 场景）、stale IPv4 flush、60s 活 supplicant 仅
reassociate（断言无 enable/select/terminate/kill/restart）、缺失时启动一次、180s 回退、
boot 坏 profile `.bad` + BCB + 重启及下次开机默认配置一次、home SSID 静态、good profile
DHCP、坏 profile + 默认失败两阶段后无 ONLINE + watchdog 回退等。test-runtime 会模拟
`reboot -f` 并可能影响同进程组，host 验证时应在隔离会话运行（如 setsid 后台轮询结果），
不要直接在有其他任务的 shell 里执行。

## 6. 构建集成

> **R25/R30 更新（2026-12-17）**：R20 公开导出时 `tools/build-nura-recovery.sh` 已经包含
> `netrec-wifi.sh` 的预检、安装与静态 gate；R27（源 `30de8bf`）把构建报告里的
> `runtime.online` 改为 `ONLINE marker (...) or (wlan0 associated + usable IPv4 + sshd
> listening)`；R28/R30 未新增安装项（`init`、`netrec-common.sh`、`netrec-net.sh`、
> `netrec-wifi.sh`、`netrec-watchdog.sh` 原有安装循环已覆盖；tests/fixtures 与 fake
> `sync` 不随镜像发布）。

R17 记录保留作历史说明：镜像要让 GUI 的 wifi-* 生效，需要把库安装进 `/etc/netrec/`
（构建脚本的必需文件列表、安装循环与静态 gate 均包含 `netrec-wifi.sh`）。若目标镜像
缺 `netrec-wifi.sh`，GUI 的 wifi-* 返回 `wifi-backend-missing`（优雅降级），启动走
内置配置路径。

**真机免重建立即验证**（把文件推到运行中的 recovery，dropbear 无 scp，用 ssh + stdin 重定向）：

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

> ⚠️ R28/R30 的 `netrec-net.sh`/`netrec-common.sh` 与 `init` 配合；只热替换文件不能改变
> 正在运行的监督循环逻辑，完整 R28/R30 行为必须**重建镜像**后验证（最新 R30 镜像已包含）。

## 7. 真机验证步骤

前提：Nura recovery 已启动并联网（`ssh root@192.168.2.240`，22/2222 端口，
`~/.ssh/id_ed25519`），且镜像已重建（R28/R30 需要 `init`/`netrec-common.sh`/
`netrec-net.sh`/`netrec-wifi.sh`/`netrec-watchdog.sh` 全部为新版；最新镜像已内置）。

> ⚠️ **不要**在运行中手动 `killall wpa_supplicant`、重启 supplicant、动态
> `wpa_cli select_network`/`enable_network` 或 `ip link set wlan0 down`：已在真机确认会
> 触发 `ath10k_snoc: firmware crashed!`，网络不可恢复。换网请走下面的 `wifi-connect`
> （保存 profile + 重启 recovery）路径；需要验证固件崩溃 fallback 时才做人工 killall
> （本次真机验证中仅该人为测试出现预期崩溃）。

```sh
SSH="ssh -i ~/.ssh/id_ed25519 -p 22 root@192.168.2.240"

# 0) 基础状态：supplicant 在跑、接口存在、当前连接的 SSID
$SSH 'pidof wpa_supplicant; ls /sys/class/net/wlan0; wpa_cli -p /run/wpa_supplicant -i wlan0 status'

# 1) 同 SSID 连接：应立刻返回 ok|ssid=...|ip=...，不 scan/不重启/不写 profile
$SSH 'sh /usr/share/netrec/netrec-ctl.sh wifi-connect "MyRouter-2.4G" OPEN'
$SSH 'cat /tmp/netrec/wifi.state; cat /run/netrec.online; wpa_cli -p /run/wpa_supplicant -i wlan0 status | grep -E "wpa_state|ssid"'

# 2) 换 5G：暂存 profile + 写 misc + 提交 profile + 重启；ctl 立即返回
$SSH 'sh /usr/share/netrec/netrec-ctl.sh wifi-connect "MyRouter-5G" OPEN'
#   -> wifi-connect|ok|reboot=1
# 重启前可核对（旧 profile 只在 BCB 成功后覆盖；无 .staged 残留）：
$SSH 'stat -c "%a %n" /cache/nura-wifi.conf; grep -E "ssid=|key_mgmt|ieee80211w" /cache/nura-wifi.conf; ls /cache/nura-wifi.conf*; dd if=$(sed -n "s/^DEV_MISC=//p" /run/netrec.devs) bs=1 count=16 2>/dev/null'
# 等 recovery 重启回来（约 1 分钟）：
$SSH 'iw dev wlan0 link | grep -E "Connected to|SSID"; ip -4 addr show dev wlan0; cat /cache/nura-netrec.log | tail -40'
#   期望：SSID=MyRouter-5G，IP=192.168.2.240/24，日志有 static IP ... for saved home SSID，无固件 crash

# 3) 换回 2.4G：重复步骤 2，目标 "MyRouter-2.4G"；重启后仍为静态 .240

# 4) 非 home AP（例如不加密/其它 SSID）：重启后先 DHCP，失败回退静态
#    （注意静态 .240 仅在 192.168.2.0/24 内可达）

# 5) 断开/忘记网络：先写 BCB 再删 profile/flush + 重启回默认配置
$SSH 'sh /usr/share/netrec/netrec-ctl.sh wifi-disconnect'
#   -> wifi-disconnect|ok|reboot=1；重启后按 /etc/netrec/wpa_supplicant.conf（2.4G 优先）

# 6) 坏 saved profile：写入不可关联 profile 后重启（或切到不可达 AP）
#    下次启动期望：日志 saved profile FAILED -> quarantined bad saved profile ->
#    boot-recovery BCB + reboot（不 terminate/restart supplicant）；再下一次启动无
#    saved profile，按默认配置只关联一次成功（无固件 crash）。

# 7) 180s 回 Android（负向测试；优先用关闭 AP/移出范围，不要 kill 活 supplicant）
#    确认 /run/netrec.online 不存在且无在线链路后，观察 /cache/nura-netrec.log：
#    <=30s: supervision: wlan0 not associated but still has stale IPv4 ... -> flush
#    >=60s: supervision: ... retrying default Wi-Fi config (non-destructive)
#           活 supplicant 只 reassociate（日志无 select/enable）；缺失则 start once
#    >=180s: supervision: NOT online for ... -> fallback to Android（墙钟 elapsed）
#            -> 清 misc BCB -> reboot -f 回 Android（新镜像实测约 237s）
```

排查命令：

```sh
$SSH 'iw dev wlan0 link'                              # 关联/信号
$SSH 'wpa_cli -p /run/wpa_supplicant -i wlan0 status' # wpa_state/ssid/id
$SSH 'cat /cache/nura-wifi.log'                       # 连接/断开日志（connect/disconnect/profile/misc/reboot）
$SSH 'cat /cache/nura-netrec.log'                     # 启动联网与监督日志
$SSH 'ip -4 addr show dev wlan0; ip route'            # DHCP/静态结果
$SSH 'ls -l /run/wpa_supplicant/'                     # ctrl socket 是否存在
$SSH 'ls -l /cache/nura-wifi.conf*'                   # profile / .bad / .staged 产物
```

GUI 侧验证点：诊断页 → Wi-Fi 页，扫描列表出现 AP（OPEN/WPA2 标签、信号条）；
同 SSID 点击连接 → 状态迅速变绿并显示 IP；不同 SSID 点击连接 → 保持“连接中”遮罩，
recovery 重启后新 GUI 读取实际状态显示新 SSID/IP（新镜像内嵌 R28/R30 GUI 二进制
`af1c4591…`，真机运行中已验证）。

回滚：recovery 重启会回 Android（misc BCB 已清）；若 saved profile 导致下次 recovery
启动连不上，开机流程会自动 `.bad` 隔离 + 写 BCB 重启，下次开机按默认配置只关联一次，
或 ssh 进 recovery 后删 `/cache/nura-wifi.conf` 再重启。

## 8. 风险与已知限制

1. **WPA3-SAE 为 experimental**：R30 已按要求写入 `key_mgmt=SAE` + `ieee80211w=2`
   （WPA2/WPA3 混合写 `key_mgmt=WPA-PSK SAE` + `ieee80211w=1`），不再降级为纯
   `WPA-PSK`；但**未经真机 WPA3 AP 验证**，GUI 列表仍显示 WPA3 标签。SAE-only AP 失败时
   仍走坏 profile 路径（`.bad` + BCB + 重启 + 默认配置一次）。
2. **WEP 仅 best-effort**（`wep_key0`），未在真机验证；现代路由器基本不用。
3. **PSK 明文存 `/cache/nura-wifi.conf`**（0600，recovery 内无 keystore）；
   删除该文件即回退（或 `wifi-disconnect`）。
4. **DHCP 失败回退的静态 IP 是 192.168.2.240**：若目标 AP 不在 192.168.2.0/24，
   这个静态地址不可达。home SSID 走静态；其它 AP 优先 DHCP，失败才回退静态。
5. **扫描耗时**：正常 1–4s；极端情况下 wpa_cli 无结果会走 iw 兜底，最长 15s。
   GUI 必须异步调用，不能卡 UI。
6. **WCN3990/ath10k 固件在运行中切网会崩溃**（R27/R28/R30 的核心真机结论）：
   - 运行中 kill/重启 `wpa_supplicant`、动态 `wpa_cli add_network/set_network/
     select_network/enable_network`、或 `ip link set wlan0 down` → dmesg
     `ath10k_snoc: firmware crashed!` + 大量 WMI `-108`，网络不可恢复；旧动态连接/
     干净重启/原地 terminate 路径已删除或仅保留未使用兼容函数；
   - 换网必须保存 profile 后重启 recovery，让开机流程只关联一次；同 SSID 则直接成功；
   - 因此 `wifi-connect` 不同 SSID 会**先返回 `ok|reboot=1` 然后整机重启**：通过 SSH
     操作时连接会断开约 1 分钟；GUI 保持“连接中”遮罩直到重启后的新进程显示实际网络；
   - 断开（`wifi-disconnect`）同样走写 BCB + 删除 profile + 重启，而非运行时
     `wpa_cli disconnect`；
   - 60 s 监督对活 supplicant **只** `reassociate`（R30 移除 enable/select）；只有
     supplicant 缺失时才启动一次，绝不 kill/restart。
7. **SSID 含 `|`** 会破坏行协议（`|` 分隔、协议无转义，字段会错位）；含 tab 会破坏
   `wpa_cli scan_results` 解析。这类 SSID 未支持（现实极少），`netrec-wifi.sh` 入口也
   拒绝控制字符。若未来支持 `|`，需在 **GUI 解析侧做对称反转义**（P2-7 待办）。
8. **错误密码/不可达 SSID 不会在 `wifi-connect` 时同步报错**：R28/R30 不尝试运行时
   关联，不同 SSID 一律先 `ok|reboot=1`（仅 BCB/reboot 本身失败会同步报错）；下次启动
   saved profile 关联超时（约 20s，10s 时 reassociate 一次）后隔离 `.bad`、写 BCB 重启；
   再下次启动按默认开放 SSID 只关联一次（再失败则 60s/180s 回退）。排查看
   `/cache/nura-netrec.log` 的 `wifi: saved profile FAILED` / `quarantined` 与
   `boot-recovery BCB + reboot`。
9. **GUI/旧工具兼容**：`wifi-connect` 输出从 R17/R27 的 `ok|ssid=..|ip=..` 变为不同 SSID
   时的 `ok|reboot=1`；`wifi-disconnect` 输出增加 `|reboot=1`，并可能出现
   `fail|error=reboot-failed`。R28/R30 GUI `backend_shell.c` 已按 `reboot=1` 保持
   connecting 状态；旧 GUI 只解析 `ok` 也不会阻止重启，但可能短暂显示错误状态。解析
   库/脚本应按前缀 `wifi-connect|ok|` 兼容。遗留 P2-1：GUI 未新增 `state=rebooting`
   且无 `wifi_job_finish` host C 单测（R30 未改 GUI C 源码/二进制）。
10. **旧错误码不再出现**：见 §2.5。依赖 `assoc-timeout`/`connect-timeout` 的调用方需
    改为读取 `/cache/nura-netrec.log` 或下次启动后的状态。
11. **坏 profile 回退不再原地重启 supplicant**：R30 改为 `.bad` 隔离 + BCB + `reboot -f`；
    若 BCB 写或 `reboot -f` 失败，不碰活 supplicant，返回失败交 180s Android fallback。
    真机新镜像已验证该路径（无固件崩溃）。
12. **60s 非破坏重试只能重新关联当前网络**：若固件已崩但 supplicant 进程仍在，
    reassociate 可能无效，只能等 180s 回 Android（实测约 237s，受 30s tick 影响；或
    watchdog 240s 兜底）。
13. **构建未集成**：`wifi-backend-missing`（§6），需镜像包含 `netrec-wifi.sh`。
14. **misc fallback 语义**：`netrec_misc_dev()` 对标准路径与 cache-LUN/sysfs 扫描做
    4 MiB 尺寸与候选唯一性限制；末尾 `NETREC_MISC_FALLBACK` 作为最后手段仅做 4 MiB
    校验，不做全局唯一性判断（需结合设备分区拓扑确认）。
15. **状态/协议遗留**：GUI 侧对 `reboot=1` 的处理只在设备端短暂显示 connecting，未新增
    独立 `state=rebooting` 字段；行协议 `|` 转义缺失（P2-7）需 GUI 对称解析后才能支持。

## 9. 状态文件与关键路径速查

`$RUN` = `NETREC_RUN`，默认 `/tmp/netrec`（netrec-gui.sh / GUI 桥一致）；`netrec-wifi.sh`
自身默认 `WIFI_RUN=/run`，由 GUI 桥/测试覆盖：

| 文件 | 内容 |
|---|---|
| `/tmp/netrec/wifi.state` | connect/disconnect 状态机（§2.3/§2.4；含 `message=` 可选） |
| `/tmp/netrec/wifi.scan.state` | scan 状态（§2.1） |
| `/tmp/netrec/wifi.scan.results` | 最近一次扫描的 `wifi|...` 行（调试/GUI 兜底） |
| `/tmp/netrec/wifi.scan.raw` / `.iw` | wpa_cli 原始表 / iw 原始输出（调试） |
| `/tmp/netrec/udhcpc.script` | 现场生成的 udhcpc 事件脚本 |
| `/run/netrec.online` | ONLINE 标记（写入即解除 watchdog；真实在线也可解除） |
| `/run/netrec.devs` | 设备发现结果（`DEV_MISC`/`DEV_CACHE` 等；R30 用 sed 解析，不 source） |
| `/cache/nura-wifi.conf` | 上次保存的 wpa_supplicant 配置（0600；下次启动优先） |
| `/cache/nura-wifi.conf.bad` | 关联失败的 bad profile 隔离产物（隔离后写 BCB + 重启） |
| `/cache/nura-wifi.log` | 后端日志（connect/disconnect/profile/misc/reboot） |
| `/cache/nura-netrec.log` | 启动联网、监督、watchdog 日志 |
| `/etc/netrec/wpa_supplicant.conf` | 内置默认开放 SSID 配置（2.4G 优先 / 5G） |
| `/etc/netrec/netrec.conf` | `NETREC_*`、`NETREC_STATIC_SSIDS`、`NETREC_TIMEOUT=240` |

## 10. R27/R28/R30 变更记录、真机证据与验证状态（2026-12-17）

### 10.1 真机证据（2026-12-17）

1. **运行中切网崩固件**：在 recovery 中 kill/重启 supplicant、动态
   `add_network/select_network` 或 `ip link set wlan0 down` 后，dmesg 出现
   `ath10k_snoc: firmware crashed!` + 大量 WMI `-108`；扫描/关联/网络均不可恢复。
2. **开机首次关联正常**：默认开放 2.4G 或已保存 profile 的冷启动关联可用。
3. **旧实现在线判定 bug**：仅看 wlan0 是否有 IPv4；supplicant 死后残留静态 IP 被误判
   在线，`/init` 监督永不重试/回退（旧镜像 `7a468df2…` 上出现）。
4. **180 s 回 Android 已验证**：旧镜像上两次实测断网 180s 清 misc BCB → `reboot -f`
   回 Android 生效；新镜像再次验证（实测约 237s）。
5. **新镜像（源 `cc56846`，17,960,960 B，md5
   `8d84dabb7c0789837a1e0135907b5e08`）全路径真机验证**：
   - T1 同 SSID 2.4G 立即成功（无重启）；
   - 2.4G→5G 与 5G→2.4G：保存 profile + BCB + reboot 均成功（静态 `.240`、ONLINE、无
     固件崩溃）；
   - `wifi-disconnect` → 删档 + 重启回默认 2.4G；
   - 坏 saved profile → `.bad` 隔离 + BCB + 重启 → 下次启动默认配置一次关联成功（无
     固件崩溃）；
   - 60s 监督在 supplicant 缺失时只 start once / reassociate（日志无 select/enable）；
   - 180s（实测 237s）清 BCB + `reboot -f` 回 Android；
   - 仅人为 `killall` 测试时出现固件崩溃（预期，用于验证 fallback）；
   - GUI 新二进制 `af1c4591…` 在运行（含 `reboot=1`/`state=connecting` 处理）。

### 10.2 修复摘要

- **R27（源仓库 `30de8bf`）**：
  - 真实在线判定：`wlan0 associated + 可用 IPv4 + sshd`；`ONLINE` 标记单独仍解除武装；
  - `/init` 监督：未关联但残留 IPv4 → flush；60s 重试默认配置；180s 清 BCB 回 Android；
  - `netrec-net.sh` boot 确认与 watchdog 改用真实在线；`wifi default` 仅重试内置配置；
  - 原 R27 的「干净重启 supplicant」连接路径在真机暴露固件崩溃后被 R28 废弃；
  - `verify-recovery.sh` 增加 `VERIFY_PROFILE=nura`：写前状态/前 64B 头与 stock 备份不同时
    仅 WARN、不算 FAIL，并与待刷镜像头比较；host-only `--skip-device` 结果
    **PASS=14 WARN=0 FAIL=0 SKIP=1**；
  - `tools/build-nura-recovery.sh` 报告的 online 定义更新为 associated + IPv4 + sshd。
- **R28（源仓库 `74ee457`）**：
  - `wifi-connect` 改为「同 SSID 直返 / 不同 SSID 写 profile + 写 misc BCB + reboot」；
  - `wifi-disconnect` 改为「删 profile + 写 misc BCB + reboot」；
  - 删除运行中 worker/动态 wpa_cli 路径与 clean-restart 死代码；
  - `netrec-net.sh` 启动只关联一次；home SSID 静态 IP；其它 DHCP→静态；
  - `/init` 60s 重试非破坏化（不 kill 活 supplicant），180s 保留；
  - GUI：`backend_shell.c` 识别 `reboot=1`，保持 connecting 遮罩、不启动 status 轮询，
    重启后新 GUI 显示实际网络；
  - launcher：`NETREC_TOUCH=/dev/input/...` 在 `NETREC_DEV_ROOT` 沙箱下解析到
    `$DEV_ROOT/input/...`，不再误查宿主机 `/dev/input`（`gui/scripts/netrec-gui.sh` 与
    `tools/nura/netrec-gui.sh` 保持一致；launcher 测试 37/37）；
  - `gui/scripts/netrec-ctl.sh` 与 `tools/nura/gui-netrec-ctl.sh` 的 `wifi-connect` 改为纯透传。
- **R30（源仓库 `d587983` R30 修复 + `cc56846` GUI 二进制/文档元数据）**：
  - 60s 监督对活 supplicant **只** `reassociate`，彻底删除 `enable_network`/
    `select_network`（含 id==0）；任何路径不 kill/restart 活 supplicant、不 `ip link set ... down`；
  - 坏 saved profile：先隔离 `.bad`，再写 `boot-recovery` BCB + `reboot -f`；下次开机无
    saved profile 时按默认配置关联一次（不再原地 terminate/restart supplicant）；BCB/
    reboot 失败时不碰 supplicant 并返回失败，继续 180s fallback；
  - 拒绝 SSID/PSK 中 CR/LF/控制字符（`bad-ssid`/`bad-psk`）；profile 注释不再插值原始 SSID；
    security token 白名单校验；
  - `_nw_reboot_recovery()` 失败返回非 0；connect/disconnect 报
    `fail|error=reboot-failed` + `state=failed`；
  - connect 先写 `.staged.$$`，BCB 成功后才 `mv` 覆盖 profile；disconnect 先 BCB 成功再
    删档/flush IPv4；
  - `netrec_misc_dev()` 不再 `source /run/netrec.devs`，改 sed/白名单 + 4 MiB 校验；
    watchdog/net 脚本移除 source；
  - WPA3→`key_mgmt=SAE` + `ieee80211w=2`；WPA2/WPA3→`WPA-PSK SAE` + `ieee80211w=1`；
  - 监督计时用墙钟 `date +%s` elapsed（最小步长 30s）；
  - 未改 GUI C 源码/未重编二进制；P2-1（`state=rebooting`/C 单测）与 P2-7（`|` 转义 GUI
    对称解析）留作待办。

### 10.3 测试与验证状态

| 套件 | 结果（2026-12-17 host，公开仓库实跑） |
|---|---|
| `tools/nura/tests/test-wifi.sh` | **33 passed, 0 failed** |
| `tools/nura/tests/test-runtime.sh` | **23 passed, 0 failed**（隔离运行） |
| `tools/nura/tests/test-ssh.sh` | **17 passed, 0 skipped, 0 failed**（带镜像 busybox；缺依赖时 16 PASS + 1 SKIP） |
| `tools/nura/tests/test-build-script.sh` | **6 passed, 0 failed** |
| `tools/build-nura-recovery.sh --selftest` | **12 passed, 0 failed** |
| `tools/nura/selftest-host.sh --image <built image>` | **49 passed, 0 failed**（需自行构建镜像；公开仓库不含镜像） |
| `tools/remote/selftest.sh` | **72/72 PASS, FAIL=0** |
| `tools/remote/test-ssh-parallel.sh` | **13 passed, 0 failed** |
| `tools/remote/test/test-flash-recovery-parse.sh` | **9/9 PASS** |
| GUI `./build.sh test` / `probe` / `shell-probe` | **37/37** / **PROBE OK (30 PASS)** / **226 PASS (0 failures)** |
| `VERIFY_PROFILE=nura tools/verify-recovery.sh --skip-device --image ...` | **PASS=14 WARN=0 FAIL=0 SKIP=1** |

真机验证状态（新镜像 `8d84dabb…`，源 `cc56846`）：

| 路径 | 状态 |
|---|---|
| 同 SSID 2.4G 立即成功（无重启） | ✅ 已真机验证 |
| 2.4G→5G、5G→2.4G（保存 profile + BCB + 重启 recovery） | ✅ 已真机验证（静态 `.240`、ONLINE、无固件崩溃） |
| `wifi-disconnect`（删档 + 重启默认 2.4G） | ✅ 已真机验证 |
| 坏 saved profile（`.bad` + BCB + 重启 → 默认配置一次） | ✅ 已真机验证（无固件崩溃） |
| 60s 监督（supplicant 缺失只 start once/reassociate） | ✅ 已真机验证（日志无 select/enable） |
| 180s 回 Android（清 BCB + `reboot -f`） | ✅ 已真机验证（实测约 237s）；旧镜像 `7a468df2…` 也验证过 |
| 人工 `killall` 固件崩溃 fallback | ✅ 预期出现崩溃并验证 fallback（仅人为测试） |
| GUI 新二进制 `af1c4591…` 运行 | ✅ 真机运行中（含 `reboot=1`/`state=connecting`） |
| 非 home AP DHCP→静态、WPA3 真机 AP | 🟡 host 单测覆盖 / WPA3 未经真机 AP 验证（experimental） |

### 10.4 镜像与 GUI 二进制说明

- 最新镜像（源仓库 `cc56846` 构建）：**17,960,960 B**，md5
  **`8d84dabb7c0789837a1e0135907b5e08`**，sha256
  `6d096bddd0271216fc96e1ca69120f61be2f59c517850a384b4f5f2b78018c68`（构建报告
  `dirty_files=4` 仅为未跟踪 recon 报告；未提交，公开仓库不发布镜像）。
- 该镜像内嵌 R28/R30 GUI 二进制（`backend_shell.c` 的 `reboot=1` 处理）：
  **2,022,560 B**，md5 **`af1c4591b7f5141ee3d2b894c7c58f19`**，真机运行中已核对。
  公开仓库不跟踪 `tools/nura/netrec-gui` 二进制；`gui/` 源码 + `gui/build.sh aarch64`
  可重建（R22 历史二进制为 2,022,496 B / md5 `30fe73d514b33bca7ccd7c75f18b34a6`）。
- **剩余限制（公开记录）**：P2-1 GUI `reboot=1` 设备端短暂状态/无 host C 单测（R30 未改
  GUI 源码/二进制）；P2-7 行协议 `|` 转义需 GUI 侧对称解析；`netrec_misc_dev` fallback
  末尾仅 4 MiB 校验（唯一性语义见 §4.5/§8.14）；WPA3 未经真机 AP 验证（建议标注
  experimental）；host fixtures 只验证命令序列，不等同真机固件验证。

## 11. R32 Web 控制台 Wi-Fi 交互与双端锁（2026-12-19）

R32 的设备侧 Wi-Fi 库/协议/铁律与 R30 完全相同（同 SSID 即时；不同 SSID 或断开 = 保存 profile +
misc `boot-recovery` + 重启恢复；不 kill/restart supplicant、不动态切网）。新增 Web 控制台
（`netrec-web`，8080）与设备端 GUI v3 共用同一个 `netrec-ctl.sh` 与操作锁：

- **Web 切换/断开**：当目标 SSID 与当前不同或用户选择断开时，前端在**发出请求之前**先显示
  “正在重启设备…”遮罩（含“前往登录”入口，并按 2.5 s 间隔探测会话），随后再调用
  `POST /api/wifi/connect` / `POST /api/wifi/disconnect`。设备约 20 余秒后恢复并生成新的 6 位连接码，
  旧会话失效，页面自动跳转登录页。**同 SSID 连接仍即时成功**，不显示重启遮罩。
- **设备/Web 双端锁**：`wifi-connect`、`wifi-disconnect`、`reboot` 与其他写操作一样先检查 ctl 操作锁；
  Web 端锁忙返回 HTTP 423 + lock 对象并禁用操作；GUI 顶栏状态胶囊在任何页面显示占用方/提示。
- **R32 相关测试**：`tools/nura/netrec-web/tests/test-web.sh` **352 passed**（含 Wi-Fi 状态/扫描/
  连接/断开确认、锁忙 423、日志不含 PIN/PSK/token）；`tools/nura/tests/test-wifi.sh` 仍为
  **33/33**；`tools/nura/tests/test-runtime.sh` **23/23**（隔离运行）。
- **Web/GUI 限制**：HTTP 明文仅限可信局域网；Web 登录失败 5 次/IP 冷却 30 秒；会话 30 分钟空闲过期；
  不含 TLS。实现截图、镜像与二进制不随公开仓库发布。
