# Nura recovery 远程工作流（R15c）— 小米6 / sagit 无 USB 网络 recovery

> 任务 task-18 · 作者 r15c-remote-workflow · 2026-12-13 · 证据簿 [`recon/r15-remote-notes.md`](../recon/r15-remote-notes.md)
> 定位：**Nura recovery 联网成功后，从主机通过 Wi-Fi/ssh 远程使用它**——传镜像 → 校验 → dd 到分区 → 回读校验 → 失败回滚 → 收日志/截图。
> 状态：主机侧工具 + 离线自测 **72/72 PASS**（R24 审阅修复后 72 用例；不连手机、不刷机）；真机端到端首次执行清单见 §10（待 recovery 联网后由 lead 执行）。

---

## 0. 一页结论（先看这里）

| 项 | 值 |
|---|---|
| 通道 | Wi-Fi（开放 SSID `MyRouter-2.4G`/`5G`）→ 静态 IP **192.168.2.240** → dropbear sshd **22 / 2222**（root，免密公钥 `~/.ssh/id_ed25519`） |
| 主机 | 同网段（当前 `192.168.2.10`，DHCP；工具用 `ip route get` 自动探测出口 IP） |
| 工具目录 | `tools/remote/`（全部主机侧 shell/python；不修改 recovery 镜像代码） |
| 传文件 | `put-file.sh`：scp（设备有 scp 时）→ **HTTP + 设备 busybox wget（当前镜像的实际主力）** → ssh `cat` 流；传完设备侧再算 md5/sha256 比对，并写 `.md5` 边车 |
| 刷分区 | `flash-partition.sh`：**默认 dry-run**；只允许 `recovery`；`boot/system` 需 `--allow-critical`；misc/persist/modem/cache/userdata **硬禁**；写前查大小/md5/类型/回滚源，写后**回读 md5**；失败打印可复制回滚命令 |
| 大镜像 | 5 GiB `system.img` 放不进 `/cache`（256 MiB）→ `--stream` 主机 ssh 管道直接 dd 到分区，回滚也同一条命令反向写回 |
| 日志/截图 | `collect-logs.sh` 抓 `/cache/nura-*.log` + dmesg + 网络/GUI/分区状态；`fb-screenshot.sh` 把 `/dev/fb0` 抓成 PNG（远程看 GUI） |
| 开发闭环 | `dev-loop.sh`：build → 刷 recovery → 重启 → 等 ssh → 收日志/截图；`selftest.sh` 离线自测（假设备，不碰真机） |
| 当前镜像 | `artifacts/nura/netrec-nura.img`，19,279,872 B，md5 `d778e9fc82494a95a2caced329267f73`（2026-12-13 03:28 构建；以最新构建产物为准） |

**最快上手**（假设手机已在 recovery 且 ssh 通）：

```bash
cd $HOME/mi6-netrec
./tools/remote/rssh.sh 'netrec-ctl status'                       # 1. 确认在线
./tools/remote/put-file.sh --file artifacts/nura/netrec-nura.img  # 2. 传到 /cache/images
./tools/remote/flash-partition.sh --partition recovery \
    --image /cache/images/netrec-nura.img --dry-run               # 3. 先 dry-run 看计划
./tools/remote/flash-partition.sh --partition recovery \
    --image /cache/images/netrec-nura.img --execute               # 4. 确认后真正写+回读校验
./tools/remote/collect-logs.sh --fb                               # 5. 收日志+截图
```

---

## 1. 前置条件与网络拓扑

```
[主机 192.168.2.10] ──Wi-Fi/LAN── [路由器 192.168.2.1] ──Wi-Fi(开放)── [小米6 recovery 192.168.2.240]
        │  ssh/scp/HTTP                                                  │
        └──────────────── 同网段直连，无端口转发 ────────────────────────┘
```

| 项 | 值/说明 |
|---|---|
| recovery IP | `192.168.2.240/24`，网关/DNS `192.168.2.1`（`tools/nura/netrec.conf` 可改） |
| ssh | dropbear `-R -B -p 22 -p 2222`；root 登录；`authorized_keys` 内嵌 `~/.ssh/id_ed25519.pub` |
| 密码兜底 | R23 起构建期不再写固定密码（`/etc/shadow` 为 `root:*`）；每次启动由 `netrec-ssh.sh` 写入随机 6 位码 hash，公钥丢失时用当次码登录（`rssh.sh` 走 BatchMode 不弹密码） |
| host key | dropbear `-R` 每次启动**重新生成 host key** → 工具默认 `StrictHostKeyChecking=no`；局域网敏感场景可 `SSH_STRICT=1`（accept-new + `~/.ssh/known_hosts_mi6`） |
| 设备侧工具 | busybox：`md5sum sha256sum wget head od dd sync blockdev df stat cat mv rm`…；**没有 `scp`/`sftp-server`/`curl`**（这是传输通道选择的依据，见 §4） |
| 设备内存储 | `/cache` = `/dev/sda16` 256 MiB ext4（**两系统共用**，Android 侧也能读到）；`/tmp` tmpfs；userdata（112 GiB）**未挂载** |
| 设备内路径 | 日志 `/cache/nura-netrec.log`、`/cache/nura-dmesg.log`、`/cache/nura-gui.log`、Web `/tmp/netrec-web.log`；镜像 `/cache/images/` 与临时内存盘 `/images/`；审计 `/cache/images/flash-history.log`；状态 `/run/netrec.status`、`/run/netrec.devs` |
| 主机资产 | 全分区备份 `$HOME/mi6-backup/`（`partitions/*.img` + `manifest_partitions.md5`）；本工具默认读它做回滚源 |
| 看门狗 | 联网失败（`NETREC_TIMEOUT=240`，约 4 分钟）自动清 misc BCB 并重启回 Android——**这是无 USB 情况下的安全网** |

### 1.1 分区表（本工具的白名单依据）

GPT 分区号在主线内核下稳定；**UFS LUN 字母（sda..sdf）不保证**，所以工具按锚点发现（§5.2）。

| 分区 | 设备（Android 侧） | 大小 | 本工具 |
|---|---|---|---|
| recovery | `/dev/sda15` | 64 MiB (67,108,864 B) | ✅ safe，默认唯一可写 |
| boot | `/dev/sde40` | 64 MiB | ⚠ critical（`--allow-critical`） |
| system | `/dev/sde43` | 5 GiB (5,368,709,120 B) | ⚠ critical（必须 `--stream`） |
| cache | `/dev/sda16` | 256 MiB | ⛔ 禁写（recovery 内已挂载为 `/cache`，镜像/日志都在里面） |
| misc | `/dev/sda9` | 4 MiB | ⛔ 禁写（Android BCB 启动控制块） |
| persist | `/dev/sda14` | 64 MiB | ⛔ 禁写（传感器/DRM 校准） |
| modem | `/dev/sde41` | 192 MiB | ⛔ 禁写（基带固件，也参与 WLAN 固件链） |
| userdata | `/dev/sda17` | ~112 GiB | ⛔ 禁写（数据，且 recovery 未挂载） |

---

## 2. 工具清单

| 脚本 | 作用 | 默认行为 |
|---|---|---|
| `tools/remote/remote-common.sh` | 公共库：ssh/scp 通道、设备探针、**LUN 无关的分区发现**、安全等级/白名单、主机备份 md5、日志 | 被 source |
| `tools/remote/rssh.sh` | 一行 ssh 进 recovery（自动 22/2222、免手写 -o）；无参数进交互 shell | 只读（你给什么命令执行什么） |
| `tools/remote/put-file.sh` | 主机 → `/cache/images`（或 `/tmp` 等白名单目录）传文件 + 校验 + `.md5` 边车 | **真正传输**（`--dry-run` 只打印） |
| `tools/remote/flash-partition.sh` | recovery 内把镜像 dd 到允许的分区；dry-run/确认/回读/回滚 | **dry-run**（显式 `--dry-run` 等价；`--execute` 才写；两者互斥） |
| `tools/remote/collect-logs.sh` | 拉 `/cache/nura-*.log`、dmesg、网络/GUI/分区状态到 `artifacts/remote-logs-<ts>/` | ssh 只读；adb 兜底**必须显式 `--via adb`** |
| `tools/remote/fb-screenshot.sh` | 抓 `/dev/fb0` 转 PNG（远程看 GUI 画面） | 只读 |
| `tools/remote/dev-loop.sh` | build → `tools/nura-test.sh` 刷 recovery → 重启 → 等 ssh → 收日志/截图 | **dry-run**（`--execute --yes` 才动） |
| `tools/remote/selftest.sh` | 离线自测（fake ssh/scp/adb + 假设备，72 用例） | 只读，不碰真机 |
| `tools/remote/http-serve.py` | `put-file.sh` 内部用的临时 HTTP 服务（自动端口，stdout 报端口） | 由 put-file 管理 |

> 与既有工具的关系：`tools/flash-recovery.sh`/`tools/recover-orig.sh` 走 **Android 侧**（无线 adb + CVE-2019-2215 临时 root）刷 recovery，两者都是**默认 dry-run、显式 `--execute` 才写**；`tools/verify-recovery.sh` 是**纯只读**校验工具（无 `--execute`，不写设备）；`tools/nura-test.sh` 是「构建→刷→进 recovery→等 ssh」的测试循环；本目录的 `flash-partition.sh` 是 **recovery 内 ssh 自写**，覆盖「传 ROM/镜像到任意允许分区」的日常使用。设备侧 GUI 的 `netrec-ctl.sh`（`FLASH_DRYRUN=1` 默认）也能刷/回滚，但**写后不回读校验**；真正刷写建议用主机侧 `flash-partition.sh`，且**不要同时**让 GUI 和主机工具写同一个分区。

---

## 3. ssh 通道用法

```bash
cd $HOME/mi6-netrec

# 常用：直接跑 recovery 内的 netrec-ctl
./tools/remote/rssh.sh 'netrec-ctl status'        # 启动阶段/网络/modem/固件/日志尾
./tools/remote/rssh.sh 'netrec-ctl log 120'       # /cache/nura-netrec.log 尾 120 行
./tools/remote/rssh.sh 'netrec-ctl dmesg 120'
./tools/remote/rssh.sh 'netrec-ctl iface'         # iw link + ip addr
./tools/remote/rssh.sh 'netrec-ctl retry-net'     # 重新拉一次网络
./tools/remote/rssh.sh 'netrec-ctl reboot-android'  # 清 misc BCB → 重启回 Android
./tools/remote/rssh.sh 'netrec-ctl reboot-recovery' # 写 BCB boot-recovery → 重启进 recovery

# 交互 shell
./tools/remote/rssh.sh
```

手工等价命令（脚本没覆盖时用）：

```bash
SSH="ssh -F /dev/null -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
     -o ConnectTimeout=8 -i ~/.ssh/id_ed25519 -p 22 root@192.168.2.240"
$SSH 'uname -a; ip -4 addr show wlan0; netstat -lnt'
```

- 端口 22 不通时试 2222（工具会自动回退）。
- 公钥丢失/手工登录：`ssh -o PubkeyAuthentication=no root@192.168.2.240`，密码为当次启动的 6 位码（见 `/cache/nura-ssh-code.txt` 或屏幕/日志；R23 起无固定兜底密码）。
- 想校验 host key：`SSH_STRICT=1 ./tools/remote/rssh.sh ...`（镜像重建后 host key 会变，需删 `~/.ssh/known_hosts_mi6` 对应行）。

---

## 4. 传文件：`put-file.sh`

### 4.1 通道选择

`--transport auto`（默认）按设备实测能力降级：

| 顺序 | 通道 | 设备侧要求 | 说明 |
|---|---|---|---|
| 1 | `scp` | 设备有 `scp` 且能提供 sftp（**当前 R13 镜像没有**，将来镜像加 `openssh-client` 后自动启用） | 主机 `scp -O`（legacy 协议）优先，失败再试默认协议 |
| 2 | `http`（当前主力） | busybox `wget`（或 `curl`） | 主机 `http-serve.py` 临时服务（自动端口、绑定到主机对手机的出口 IP），设备 `wget -O` 到 `.part` 后改名校验 |
| 3 | `stream` | 只要 `ssh`+`cat` | `cat file \| ssh 'cat > dest'`，无进度显示，HTTP 被主机防火墙拦时用 |

传完一律：设备侧 `md5sum`（+sha256，若设备有）与主机比对 → 一致才 `mv` 成正式文件；不一致自动重试/删除 `.part` 并报错。成功后设备上写 `<目标>.md5` 边车（格式 `md5  filename` + 一行 `# size/sha256/ts/transport`），`flash-partition.sh` 会**自动读取边车当 expected-md5**。

### 4.2 命令示例

```bash
# 普通镜像/ROM → /cache/images（默认目标）
./tools/remote/put-file.sh --file artifacts/nura/netrec-nura.img
#   → /cache/images/netrec-nura.img + /cache/images/netrec-nura.img.md5

# 先看计划（不传输）
./tools/remote/put-file.sh --file /path/new-system.img --dry-run

# 传到 /tmp 并改名（例如临时测试新版 GUI 二进制）
./tools/remote/put-file.sh --file gui/bin/netrec-gui --dest /tmp --name netrec-gui

# 指定通道 / 主机出口 IP / 端口
./tools/remote/put-file.sh --file boot.img --transport http --http-port 8000
./tools/remote/put-file.sh --file boot.img --transport stream   # HTTP 被拦时

# 覆盖已存在且内容不同的文件（默认拒绝）
./tools/remote/put-file.sh --file boot.img --force
```

### 4.3 约束与提示

- 只允许写设备 `/cache /tmp /images /root`（`--allow-any-dest` 才放开）。
- 目标已存在且 md5 相同 → **幂等跳过**，不重复传。
- 空间：`/cache` 只有 256 MiB，实际可用约 230 MiB（日志/旧镜像会占用）。**超过 ~200 MiB 的镜像不要走 /cache**，用 `flash-partition.sh --stream`。
- `/images` 自 R32 起由 `/init` 挂载为独立 **4 GiB tmpfs**（RAM，重启清空；挂载失败回退 rootfs 并记 WARN）；`/tmp` 是 tmpfs。大镜像上传会占用内存，仅适合临时测试；`/cache` 仅约 256 MiB。
- 传完的镜像会出现在设备 GUI 的「镜像列表页」（GUI 扫 `/images /cache/images`），可以现场让用户点选刷写（GUI 默认 dry-run）。

### 4.4 失败排查

| 现象 | 处理 |
|---|---|
| `传输通道: http` 但下载失败 | 主机防火墙拦入站 → `--transport stream`；或 `--http-addr` 指定正确出口 IP |
| `主机出口 IP 是 127.0.0.1` | 主机不在手机同网段/路由不对；检查 `ip route get 192.168.2.240` |
| `设备空间不足` | 改用 `--stream` 直接刷分区，或清理 `/cache/images` 旧文件 |
| `设备目标已存在且内容不同` | 确认要覆盖加 `--force`（先传 `.part`，校验通过才替换，不会留半个文件） |
| md5 不一致 | 自动重试 1 次后失败；检查 Wi-Fi 丢包/HTTP 服务；换 `--transport stream` 再试 |

---

## 5. 刷分区：`flash-partition.sh`（重点）

### 5.1 安全模型（硬编码，不随参数放宽）

1. **默认 dry-run**：不加 `--execute` 永远不写设备（只做只读探测 + 打印计划）。显式 `--dry-run` 也合法（等价于默认，便于在文档/脚本里写明意图）；`--dry-run` 与 `--execute` 同时给出是用法错误（退出码 2），同样不写设备。
2. **必须显式 `--partition`**：`recovery`（默认唯一可写）、`boot`/`system`（必须再加 `--allow-critical`）；`misc/persist/modem/cache/userdata` **任何参数都写不了**。
3. **交互确认**：`--execute` 在终端里要求输入 `FLASH <分区名>`；非交互环境必须 `--yes`（自动化用）。
4. **写前检查**（按顺序，全部通过才写）：
   - ssh 在线、root、`md5sum`/`dd` 存在；
   - 分区发现正确：目标设备存在、大小与 GPT 表**逐字节**一致、未挂载；
   - 镜像存在且是普通文件、镜像大小 ≤ 分区大小；
   - 镜像类型正确：`recovery`/`boot` 必须是 `ANDROID!` bootimg；`system` 必须是 raw ext4（sparse 会拒绝并提示 `simg2img`）；
   - 写前 md5：`--expected-md5` 或设备侧 `<image>.md5` 边车，且与镜像实际 md5 一致（**execute 必需**）；
   - 回滚源：设备 `/cache/recovery-orig.img`（recovery）或主机全分区备份；关键分区默认还要求「备份 md5 == 当前分区 md5」（精确 undo 点，大分区可 `--allow-stale-backup` 明示接受旧备份）。
5. **写后回读**：设备本地 `dd if=<分区> bs=4K … | head -c <image_size> | md5sum`（只回传 32 字节），与镜像 md5 比对；不一致 → 退出码 3 + 打印回滚命令。
6. **审计**：每次执行追加一行到设备 `/cache/images/flash-history.log`；主机日志 `artifacts/remote-flash-*.log`。

### 5.2 分区发现为什么可信

主线内核把 UFS LUN 暴露成 `/dev/sda..sdf`，**字母顺序不保证**（每次启动都可能不同）；但 GPT 分区号 = 设备名后缀，稳定。所以按锚点找 LUN：

- cache 锚点 = 唯一 `524288 sectors` 且分区号 **16** 的分区 → 该磁盘上 `15=recovery`、`9=misc`、`14=persist`、`17=userdata`；
- modem 锚点 = 唯一 `393216 sectors` 且分区号 **41** → 该磁盘上 `40=boot`、`43=system`。

找到后再用期望尺寸逐项校验；不一致直接拒绝（宁可不动）。排障逃生口（仍会校验尺寸/合法性）：`NETREC_DEV_RECOVERY=/dev/sdb15`、`NETREC_DEV_BOOT=...`、`NETREC_DEV_SYSTEM=...`。

### 5.3 命令示例

```bash
cd $HOME/mi6-netrec

# ---- A. recovery（最常用）----
# A1) 主机镜像 → 设备 → dry-run 看计划（会显示目标设备、镜像 md5、回滚源、回滚命令）
#     不带 --dry-run 时默认就是 dry-run；显式 --dry-run 等价（与 --execute 互斥）
./tools/remote/flash-partition.sh --partition recovery \
    --image artifacts/nura/netrec-nura.img
# A2) 真正刷写（会先 PUT 到 /cache/images、再 dd、再回读 md5）
./tools/remote/flash-partition.sh --partition recovery \
    --image artifacts/nura/netrec-nura.img --execute
# A3) 已传好的设备镜像 + 显式 expected md5
./tools/remote/flash-partition.sh --partition recovery \
    --image /cache/images/netrec-nura.img \
    --expected-md5 $(md5sum artifacts/nura/netrec-nura.img | cut -d' ' -f1) --execute --yes

# ---- B. boot / system（关键分区，先读 §6 保命规则）----
./tools/remote/flash-partition.sh --partition boot \
    --image boot-new.img --allow-critical            # dry-run
./tools/remote/flash-partition.sh --partition boot \
    --image boot-new.img --allow-critical --execute  # 需要输入 FLASH boot

# system 5 GiB 放不进 /cache → --stream 直写（约 5-10 分钟，取决于 Wi-Fi）
./tools/remote/flash-partition.sh --partition system --stream \
    --image /path/system.raw --allow-critical --execute
# 大分区默认跳过全量预读，需要明示接受「备份=旧状态」：
#   --allow-stale-backup （回滚只能回到备份时状态）
#   或 --precheck-read  （先全量读 5 GiB 校验 undo 点，耗时几分钟）

# ---- C. 只打印回滚命令（不写任何东西）----
./tools/remote/flash-partition.sh --partition recovery --print-rollback
./tools/remote/flash-partition.sh --partition boot --allow-critical --print-rollback
```

### 5.4 两种刷写方式

| 方式 | 适用 | 过程 | 失败影响 |
|---|---|---|---|
| 设备驻留（默认） | recovery/boot（64 MiB）、任何 ≤ `/cache` 可用空间的镜像 | 主机 → `/cache/images`（put-file）→ 设备内 `dd if=/cache/images/x of=/dev/sdXN` | 中途断网不影响（dd 在设备本地）；断电/写失败则分区半写 → 回滚 |
| `--stream` | **5 GiB system**、不想占 `/cache` 的镜像 | 主机 `cat img \| ssh 'dd of=/dev/sdXN bs=4M'` → 设备 sync/flush → 回读 md5 | 传输中断 → 分区半写；回滚同样用 `--stream` 从备份写回 |

两种方式写后都会：`sync` → `blockdev --flushbufs` → 回读 md5。

### 5.5 退出码

| 码 | 含义 |
|---|---|
| 0 | 成功（execute 写后回读一致）或 dry-run 前置检查全过 |
| 1 | 前置检查失败（**未写设备**）：参数/分区/尺寸/md5/类型/回滚源不满足 |
| 2 | 用法错误 |
| 3 | 已尝试写但回读失败/状态可疑（已打印回滚命令；`--auto-rollback` 失败时也是 3） |
| 4 | 用户取消（确认串不匹配 / 非交互缺 `--yes`） |
| 5 | `--auto-rollback` 自动回滚成功 |

---

## 6. 回滚

### 6.1 回滚源

| 分区 | 回滚源 | md5（2026-12-12 备份） |
|---|---|---|
| recovery | 设备 `/cache/recovery-orig.img`（stock recovery）或主机 `.../partitions/recovery.img` | `<stock-recovery-md5>` |
| boot | 主机 `.../partitions/boot.img`（设备侧可先放 `/cache/backup-boot.img`） | `b8129c8349e82de720b948dc241b88bb` |
| system | 主机 `.../partitions/system.img`（5 GiB，只能 `--stream` 回滚） | `daf7ebf9a7f62812c54c9abdfc0ff89f` |
| misc / modem / cache | 备份里都有，但**本工具不提供写入口**（需要时用 Android 侧 root dd，且必须有明确理由） | 见 `manifest_partitions.md5` |

`flash-partition.sh` 会在失败/成功时都打印**可直接复制**的回滚命令，例如：

```bash
# recovery 回滚（设备侧 stock 备份优先）
./tools/remote/flash-partition.sh --image /cache/recovery-orig.img \
    --partition recovery --expected-md5 <stock-recovery-md5> --execute --yes
# recovery 回滚（设备备份没了 → 主机备份流式写回）
./tools/remote/flash-partition.sh --stream \
    --image $HOME/mi6-backup/partitions/recovery.img \
    --partition recovery --expected-md5 <stock-recovery-md5> --execute --yes
# boot 回滚（当前内容是坏的 → --allow-stale-backup 是预期参数）
./tools/remote/flash-partition.sh --stream \
    --image $HOME/mi6-backup/partitions/boot.img \
    --partition boot --allow-critical --allow-stale-backup --execute --yes
```

`--auto-rollback`（仅当回滚源在设备 `/cache` 上时可用）会在回读失败后自动写回并校验，退出码 5。

### 6.2 保命规则（无 USB/fastboot 的设备）

1. **recovery 槽是唯一远程入口**：boot/system 只在 recovery 已验证联网可用、备份 md5 已核对的前提下才动。
2. **一次只动一个分区**，写后回读校验通过再做下一件事；recovery 和 boot **不要同时**处于未验证状态。
3. recovery 写坏仍有救：**boot 未动** → 长按电源 10–15 s 回 Android → 无线 adb（`192.168.2.100:5555`）+ `tools/recover-orig.sh`/`tools/flash-recovery.sh` 从 Android 侧回写 stock recovery；恢复后重启即回 Android。
4. misc/modem/persist/cache/userdata **不写**（本工具硬禁）；写坏 misc 可能连「reboot 进 recovery」都失效。
5. **system 写入前必须确认「不依赖 Android 也能进 recovery」的硬件方式**（电源+音量键组合；本项目**尚未在 Nura recovery 下验证**）。在验证前，刷 system 视为高风险：一旦 Android 起不来且无法按键进 recovery，将失去唯一入口。
6. 看门狗只保证「recovery 自己失败时回 Android」，**不保证 Android 坏掉时能回 recovery**——这是系统分区刷写风险的本质来源。
7. 本工具不会自动重启设备；重启由人显式执行（`netrec-ctl reboot-android|reboot-recovery`），刷完先看回读结果再决定。

### 6.3 recovery 层之外的兜底

- Android 侧回滚脚本：`tools/recover-orig.sh`（默认 dry-run，`--execute --yes` 真写）、`tools/flash-recovery.sh`（完整安全流水线，只写 recovery）。
- 设备侧 GUI：`netrec-ctl.sh rollback-start`（需 `ROLLBACK_EXECUTE=1`）——GUI 现场操作者用；主机侧建议用本工具。
- 主机全分区备份恢复说明：`$HOME/mi6-backup/README_RESTORE.txt`。

---

## 7. 失败排查

### 7.1 没有 ssh（recovery 没联网 / 已回 Android）

```bash
./tools/remote/collect-logs.sh --via ssh      # 先试（= --via auto）
# ssh 不通时：
# 1) 等看门狗：240 s 内没 online 会自动清 misc BCB 并重启回 Android（设备可救，boot 未动）
# 2) Android 回来后再读 /cache（recovery 日志持久化在 cache 分区）：
./tools/remote/collect-logs.sh --via adb
#    需要：手机在 Android、无线 adb 192.168.2.100:5555 在线、/data/local/tmp/exploit1 在位。
# 3) 连 adb 都没有：用 tools/nura-test.sh 的失败分支（读 pstore/串口观察），见该脚本注释。
```

> `--via adb` 会通过 adb 对真机执行 CVE-2019-2215 临时 root 命令（只读 cat/ls/dmesg）。`--via auto` **只尝试 ssh，不会自动动手机**。

### 7.2 ssh 通但操作失败

| 现象 | 排查 |
|---|---|
| `分区发现失败` | `./tools/remote/rssh.sh 'ls /sys/class/block; cat /proc/mounts; netrec-ctl status'`；必要时用 `NETREC_DEV_*` 逃生口 |
| `尺寸与预期不符` | 设备/LUN 映射与备份不符 → **停下**，对比 `artifacts/fw2b.txt` 与 `recon/r13-notes.md`，不要强行写 |
| `目标分区当前已挂载` | 写 cache 等挂载分区会被拒；确认选的是 recovery/boot/system |
| `没有任何回滚源` | 检查主机备份盘是否挂载；或用 `--backup-host` 指定；recovery 场景先在 Android 侧确认 `/cache/recovery-orig.img` 存在 |
| `备份与当前分区内容不一致` | 关键分区要求精确 undo 点；确认备份是否是当前版本，或 `--allow-stale-backup` 明示接受旧备份 |
| `镜像类型 ... ≠ 期望` | recovery/boot 要 `ANDROID!` bootimg、system 要 raw ext4；sparse 先 `simg2img` |
| `设备镜像 md5 与 expected 不一致` | 重新 `put-file.sh` 传（边车会自动更新）；或核对 `md5sum` |
| 写后 `回读 md5 不一致` | 立即按打印的命令回滚；检查 `/cache` 是否写满、镜像是否被截断、Wi-Fi 是否中途断（stream 模式） |

### 7.3 关键日志位置

| 内容 | 设备路径 | 主机收集位置 |
|---|---|---|
| netrec 主日志（stage/网络/失败原因） | `/cache/nura-netrec.log` | `artifacts/remote-logs-<ts>/cache-nura-netrec.log` |
| 内核 dmesg 落盘 | `/cache/nura-dmesg.log` | `.../cache-nura-dmesg.log` |
| GUI 日志 | `/cache/nura-gui.log` | `.../cache-nura-gui.log` |
| 当前 dmesg | `dmesg` | `.../dmesg.txt` |
| 网络/监听端口 | `ip addr`/`iw`/`netstat` | `.../net.txt` |
| 挂载/磁盘/模块/remoteproc/fb/GUI 进程 | — | `.../system.txt` |
| 刷写审计 | `/cache/images/flash-history.log` | `.../system.txt`（tail） |
| 状态文件 | `/run/netrec.status`、`/run/netrec.devs` | `.../status.txt` |
| Android 侧兜底 | `adb` + `/cache` | `--via adb` 时的同名文件 |

---

## 8. 远程开发测试闭环

### 8.1 更新 GUI 二进制并看画面（不需要重刷镜像）

```bash
cd $HOME/mi6-netrec
# 1) 传新二进制到 /tmp（rootfs 是 RAM，重启即丢；测试用）
./tools/remote/put-file.sh --file gui/bin/netrec-gui --dest /tmp --name netrec-gui
# 2) 停旧 GUI、起新的（init 每 30s 巡检，新进程同名不会被打扰）
./tools/remote/rssh.sh 'killall netrec-gui 2>/dev/null; chmod +x /tmp/netrec-gui; \
    NETREC_GUI_LOG=/cache/nura-gui.log /tmp/netrec-gui --backend shell --platform fbdev >/dev/null 2>&1 &'
# 3) 抓屏幕看效果
./tools/remote/fb-screenshot.sh --out artifacts/gui-remote.png
# 4) 收 GUI 日志
./tools/remote/collect-logs.sh --out artifacts/remote-gui-logs
```

- 设备显示由 fbdev 后端直接写 `/dev/fb0`；`fb-screenshot.sh` 就是读同一块 framebuffer（1080x1920，当前镜像 32bpp/stride 4352，自动从 sysfs 读参数；`--format` 可切换像素序）。
- GUI 的 `/cache/nura-gui.log` 会持久化到 cache，失败回 Android 后仍可读。
- 更完整的「重刷镜像→验证」循环用 `dev-loop.sh`（下一个条目）。

### 8.2 一键开发循环：`dev-loop.sh`

```bash
# 默认 dry-run：只打印将执行的步骤（不构建/不刷机/不重启）
./tools/remote/dev-loop.sh

# 真跑：构建 → tools/nura-test.sh 刷 recovery+重启 → 等 ssh → 收日志+截图
./tools/remote/dev-loop.sh --execute --yes --fb

# 只刷已有镜像（不构建）
./tools/remote/dev-loop.sh --execute --yes --skip-build --image artifacts/nura/netrec-nura.img
# 只等 ssh + 收日志（不构建不刷）
./tools/remote/dev-loop.sh --execute --yes --skip-build --skip-flash --fb
```

注意：`dev-loop.sh` 的构建/刷写段依赖 **Android 侧无线 adb + 临时 root**（当前 `192.168.2.100:5555` + `/data/local/tmp/exploit1`）；等 ssh/收日志段依赖 recovery 已联网。它内部调用既有 `tools/nura-test.sh`/`tools/flash-recovery.sh`，不重写 Android 侧流水线。

### 8.3 手工闭环命令清单

```bash
./tools/remote/rssh.sh 'netrec-ctl status'                       # 状态
./tools/remote/put-file.sh --file <file>                         # 传文件
./tools/remote/fb-screenshot.sh                                  # 截图
./tools/remote/collect-logs.sh --fb                              # 日志+状态+截图
./tools/remote/flash-partition.sh --partition recovery --image <dev镜像> --dry-run   # 看计划
./tools/remote/flash-partition.sh --partition recovery --image <dev镜像> --execute   # 写+校验
./tools/remote/rssh.sh 'netrec-ctl reboot-android'               # 回 Android（会清 BCB）
```

---

## 9. 安全注意事项汇总

- **默认 dry-run**：`flash-partition.sh`/`dev-loop.sh` 不写；`put-file.sh` 默认传（目标仅限白名单目录）。
- **显式确认目标分区**：`--partition` 必填；boot/system 需 `--allow-critical`；`--execute` 需终端输入 `FLASH <分区>` 或 `--yes`。
- **写前查大小与镜像大小、写前 md5（expected 必需）、写后回读 md5**；写前镜像类型校验（bootimg/ext4，拒 sparse）。
- **只允许写指定分区**：白名单硬编码；misc/persist/modem/cache/userdata 不可写；目标已挂载拒绝。
- **回滚源必须先验证**：关键分区默认要求「备份 md5 == 当前分区 md5」才是精确 undo 点；没有回滚源默认拒绝写。
- **不自动重启/不自动清 BCB**：重启动作永远由人触发；看门狗只负责 recovery 自己失败时回 Android。
- **host key 不校验**（`StrictHostKeyChecking=no`）是为适配 dropbear 每次重建 host key；局域网有被中间人风险，敏感操作可 `SSH_STRICT=1`。
- **不要同时用 GUI 和主机工具写同一分区**；GUI 的刷写默认是模拟（`FLASH_DRYRUN=1`）。
- 本工具只做「写分区」，不做分区表/erase/userdata 操作；需要这些时人工处理并另做备份。

---

## 10. 真机首次执行清单（待 lead/用户执行）

前提：Nura recovery 已联网，`./tools/remote/rssh.sh 'netrec-ctl status'` 显示 `CHECK=online` / `SSH=listening`。

1. **只读自检**
   - `./tools/remote/collect-logs.sh --fb` → 确认日志/截图正常；
   - `./tools/remote/flash-partition.sh --partition recovery --image artifacts/nura/netrec-nura.img`（dry-run）→ 期望：LUN 锚点找到、`/dev/sd?15` 尺寸 64 MiB、回滚源 md5 `<stock-recovery-md5>`。
2. **滚动验证 recovery（当前分区是 stock 时，刷 Nura 镜像/或反之）**
   - dry-run 通过后 `--execute`；观察回读 md5 一致、退出码 0；
   - `netrec-ctl reboot-recovery`（或 Android 侧流程）重启进 recovery → 再验证 ssh/日志/截图。
3. **boot/system 先不要动**：等 recovery 槽经过至少一次完整重启 + 联网 + 看门狗路径验证后，再按 §6 保命规则单独处理；system 必须 `--stream`。
4. 记录每步 `flush-history.log`、`artifacts/remote-flash-*.log`、`recon/r15-remote-notes.md`。
5. 若 recovery 写入/回读失败：按打印的回滚命令恢复 stock recovery（`<stock-recovery-md5>`），或长按电源回 Android 用 `tools/recover-orig.sh`。

### 未验证项（诚实清单）

- [ ] 真机上 `flash-partition.sh` 全链路（本任务只做主机侧 + shake 设备离线自测）；
- [ ] 主线内核下 LUN 字母实际映射是否与锚点假设一致（工具会校验尺寸，不一致会拒绝而非写错）；
- [ ] `--stream` 5 GiB system 的实际速度/耗时（估计 5–15 分钟，取决于 Wi-Fi）；
- [ ] 刷坏 system/boot 后「不依赖 Android 进入 recovery」的硬件按键组合（**高风险未知，刷 system 前必须先确认**）；
- [ ] GUI 的 fbdev 输出与 `fb-screenshot.sh` 的像素序（若颜色错，调 `--format xrgb|rgbx|rgb565`）；
- [ ] 设备侧 dropbear 是否允许并发多条 ssh（工具主要是串行调用，无影响）。

---

## 11. 附录

### 11.1 环境变量

| 变量 | 默认 | 说明 |
|---|---|---|
| `REMOTE_HOST` / `REMOTE_PORT` | `192.168.2.240` / `22` | ssh 目标；端口不通自动试 `REMOTE_PORT_ALT=2222` |
| `REMOTE_USER` / `SSH_KEY` | `root` / `~/.ssh/id_ed25519` | 登录 |
| `SSH_STRICT` | `0` | 1=启用 accept-new host key 校验（`~/.ssh/known_hosts_mi6`） |
| `CONNECT_TIMEOUT` | `8` | ssh ConnectTimeout 秒 |
| `MI6_BACKUP_DIR` | `$HOME/mi6-backup` | 主机全分区备份根目录（含 `partitions/`、`manifest_partitions.md5`） |
| `HOST_BACKUP_DIR` | `$MI6_BACKUP_DIR/partitions` | 备份镜像目录 |
| `R_CACHE` / `R_IMAGES` / `R_DEV_BACKUP` | `/cache` / `/cache/images` / `/cache/recovery-orig.img` | 设备路径 |
| `NETREC_DEV_<NAME>` | 空 | 强制指定分区设备（如 `NETREC_DEV_RECOVERY=/dev/sdb15`，仍校验尺寸） |
| `ARTIFACTS_DIR` / `LOG_DIR` | `artifacts/` | 主机日志/收集产物（gitignore） |
| `SSH_STRICT` / `FAKE_*` | — | `FAKE_*` 仅离线自测用（见 `tools/remote/test/fake-ssh` 头注释） |

### 11.2 离线自测

```bash
./tools/remote/selftest.sh       # 72 个用例：参数/dry-run/分区发现(含 LUN 字母漂移)/
                                 # 三条传输通道/写法检查/回读/回滚/日志/截图/dev-loop dry-run；
                                 # R24 新增 --dry-run 互斥、回滚源截断校验、流式 dd 失败传播、dd 输出 fixture、覆盖冲突等
# 产物：artifacts/remote-selftest/{selftest.log,dev/,fixtures/}
```

### 11.3 相关文档

- [`docs/nura-recovery.md`](nura-recovery.md) — Nura 网络 recovery 镜像（R13）与真机首测 checklist
- [`docs/flash-rollback.md`](flash-rollback.md) — Android 侧刷写/回滚安全流水线（R5）
- [`docs/rescue-channel.md`](rescue-channel.md) — Wi-Fi 失联时的救援通道
- [`docs/incident-wlan-wedge.md`](incident-wlan-wedge.md) — WLAN 被弄挂的事故与恢复要求
- [`recon/r15-remote-notes.md`](../recon/r15-remote-notes.md) — 本任务自测证据与设计决策

---

## 12. R32 补充：Web 控制台 / GUI v3 入口与共享锁（2026-12-19）

- 设备启动网络后除 SSH/触屏 GUI 外，另在 **8080** 启动 Web 控制台（`netrec-web`，静态资源在
  initramfs `/usr/share/netrec-web/`，日志 `/tmp/netrec-web.log`）；登录码与当次启动的 6 位 SSH
  连接码相同，会话 30 分钟空闲过期。
- 上传：`dest=cache` 写 `/cache/images`（持久，受 `/cache` 约 256 MiB 限制）；`dest=ram` 写
  `/images`（4 GiB tmpfs，重启清空，上传同时校验可用内存并预留 256 MiB，上限 4 GiB）。Web 的
  `system` 备份只能直接流式保存到电脑（`stream-only`）。
- 双端锁：GUI/Web/命令行共用 `netrec-ctl.sh` 操作锁，同一时刻只允许一个 `flash`/`backup`/
  `backup-stream`/`restore`；冲突 API 返回 423 + lock 对象，另一端禁用冲突操作并提示等待。
- 分区发现：`/dev/disk/by-partlabel` 在真机不含 boot/recovery/system 且 LUN 字母可能变化，ctl 按
  sysfs `PARTNAME` 动态解析并验证；`/api/status.partitions` 提供真实容量。
- 更多细节见 [docs/gui-v3.md](gui-v3.md)；离线自测命令与计数见 README §5 与
  [tools/nura/netrec-web/README.md](../tools/nura/netrec-web/README.md)。
