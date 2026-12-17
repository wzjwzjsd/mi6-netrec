# Recovery SSH 登录：每次启动 6 位随机码 + 并行会话（R19）

> 设备：Xiaomi Mi 6 (sagit) / Nura v26.06 mainline recovery（`artifacts/nura/netrec-nura.img`）
> 实现：`tools/nura/netrec-ssh.sh`（新）、`tools/nura/init`、`tools/nura/netrec-net.sh`、
> `tools/nura/gui-netrec-ctl.sh`（status 行）
> 主机工具：`tools/remote/ssh-parallel.sh`（新）
> 测试：`tools/nura/tests/test-ssh.sh`、`tools/remote/test-ssh-parallel.sh`

## 1. 目标与结论（TL;DR）

| 项目 | 结论 |
|---|---|
| 登录方式 | **公钥（ed25519 authorized_keys）** 与 **每次启动的 6 位数字码（root 密码）** 同时可用 |
| 6 位码 | 每次启动从 `/dev/urandom` 生成 6 位数字（保留前导 0），一次启动内固定；重启即换 |
| 密码 hash | 镜像自带 busybox `cryptpw -m sha512` 生成 `$6$` hash（随机 salt），启动时重写 `/etc/shadow` 的 root 行；ramfs 可写，不留持久凭据 |
| dropbear 参数 | 仍是 `dropbear -R -E -p 22 -p 2222 -P /run/dropbear.pid`；**不需要加任何参数**就允许 root 密码登录（默认允许，不能加 `-s`/`-g`/`-w`）；未加任何并发/会话数限制 |
| 并行会话 | dropbear 默认 fork-per-connection，多并发天然可用；验证方法见 §5 |
| 码的可见位置 | 手机 console/屏幕日志行、`/cache/nura-netrec.log`（GUI 日志卡片）、`/cache/nura-ssh-code.txt`、`netrec-ctl status` 的 `SSH_CODE=`（GUI `netrec-ctl.sh status` 也输出该行） |
| 安全边界 | 仅局域网使用；6 位码是**临时便利凭据**（空间 1e6、无速率限制），不是长期密码；公钥才是强通道 |

**为什么改**：R13 镜像的 `/etc/shadow` 是 build 时写死的
`openssl passwd -6 -salt nura13 changeme` —— 所有刷过这个镜像的设备、所有启动都是同一个
root 密码 `changeme`。R19 把密码改成“每次启动随机、只在本次启动有效”，避免镜像泄漏一个长期口令。

**R23 更新（2026-12-17）**：构建期**不再写任何固定密码**——`/etc/shadow` 的 root 行直接写 `root:*`，
启动时由 `netrec-ssh.sh` 写入当次随机 6 位码的 `$6$` hash；`authorized_keys` 允许为空（`--pubkey` 可选），
无公钥时仅能靠当次 6 位码登录。

## 2. 镜像内实现

### 2.1 启动顺序

```
/init
 ├─ 挂 /proc /sys /dev /run（ramfs 可写）
 ├─ 挂 /cache（Android ext4 sda16；可选，失败也能跑）
 ├─ R19: netrec_ssh_setup            ← 尽早生成码 + 写 /etc/shadow + 发码
 │      · /cache/nura-ssh-code.txt  (0644)
 │      · /run/netrec.status         SSH_CODE=<code>
 │      · /cache/nura-netrec.log     "sshd: 6-digit login code: <code>"
 │        （同一行也写到 console，手机屏幕上能看到）
 ├─ stage2..stage6：modem / wifi 等
 ├─ /etc/netrec/netrec-net.sh full   ← 独立进程，start_sshd 调 netrec_ssh_start
 │      · setup 幂等：/run/netrec.ssh.done 存在 → 复用同一个码，不重生成
 │      · 启动 dropbear -R -E -p 22 -p 2222 -P /run/dropbear.pid
 ├─ GUI（可选）
 └─ R19: netrec_ssh_publish          ← 见 2.4，把 SSH_CODE 补回 status
      └─ 监督循环（30s：保 sshd 活着、刷新 status）
```

### 2.2 6 位码生成（`/dev/urandom`）

```sh
tr -dc '0-9' </dev/urandom | head -c 6
```

* 取的是**字符**而不是整数取模，所以 `001234` 这类前导 0 不会丢（测试
  `test-ssh.sh` 用固定 urandom fixture 断言 `001357` 原样出现）；
* 万一没有 `tr/head`，回退 `od -An -N4 -tu4 /dev/urandom` + `%06d` 补零；
* 每次启动只生成一次：`/run/netrec.ssh.done`（boot 级 tmpfs）作标记，
  `/cache` 里的码文件是给人看的副本；两种来源都会校验是 6 位数字。

### 2.3 密码 hash 与 `/etc/shadow`

镜像里已确认 **`/bin/cryptpw` 存在**（busybox applet，`/bin/*` 都指向
`busybox.static`），所以设备侧直接：

```sh
printf '%s\n' "$code" | cryptpw -m sha512 -S "$salt"     # $6$..., salt 随机 12 字符
```

（密码走 stdin，不进 `ps` argv；failover：`mkpasswd -m sha512` → `openssl passwd -6`
→ 都没有则写 `*` 并在日志里警告“password login disabled”，公钥仍可用。）

写 `/etc/shadow` 时只替换 root 行的 hash 字段，其余字段/其它用户行原样保留，
`chmod 0600`；同时确保 `/etc/passwd` 有 `root:x:0:0:root:/root:/bin/sh`（dropbear
用 `getpwnam`/`getspnam` 查账号）。**公钥**用的
`/root/.ssh/authorized_keys` 不碰、只把权限修成 600、目录 700。

> 为什么 dropbear 能读 `$6$`：镜像里 `/usr/sbin/dropbear`（v2026.91）动态符号表
> 有 `getpwnam`、`getspnam`、`crypt`，镜像的 musl 导出 `getspnam/getspnam_r/crypt/crypt_r`，
> 即 root 认证走 shadow + musl crypt；`$6$` 与 busybox `cryptpw -m sha512` 完全兼容
> （同一 salt 下 `cryptpw` 输出与 `openssl passwd -6` 逐字节相同，见
> `recon/r19-ssh-notes.md` 的实测记录）。

### 2.4 发布：码写到哪、怎么读

| 位置 | 内容/权限 | 用途 |
|---|---|---|
| `/cache/nura-ssh-code.txt` | 6 位码，**0644** | 回 Android 后仍可读；最可靠的跨重启读取点 |
| `/run/netrec.status` | `SSH_CODE=<code>` | `netrec-ctl status` 直接打印；GUI 也可加卡片 |
| `/cache/nura-netrec.log` | `sshd: 6-digit login code: <code>` | GUI 日志卡片、手机屏幕 console |
| `netrec-ctl.sh status`（GUI bridge） | `SSH_CODE=<code>` 行 | 触屏 GUI/脚本读取（新增行，旧 key 不变） |

注意：`netrec-common.sh` 的 `stage()` 每次都会**截断** `/run/netrec.status`。所以
`/init` 在网络阶段之后再调一次 `netrec_ssh_publish`（只补写 `SSH_CODE=`，不重新生成码），
保证进入监督循环后 status 里始终有码。

### 2.5 dropbear 启动参数（**不需要额外参数**）

```sh
dropbear -R -E -p 22 -p 2222 -P /run/dropbear.pid
```

* `-R`：没有 host key 时自动生成（每次启动换 host key，所以主机端默认要
  `StrictHostKeyChecking=no`）；
* **不要**加 `-s`（禁用所有密码登录）、`-g`（禁用 root 密码登录）、`-w`（禁止 root 登录）、
  `-B`（只允许空密码，语义反了）、`-T`/`-G`（认证/组限制）。R19 的启动脚本里没有这些参数，
  测试会断言 argv 中不出现它们；
* 默认就是 **root 密码登录允许**；公钥和密码认证可同时用；
* 没有任何“最大会话数/最大并发”参数；dropbear 默认 fork-per-connection。

## 3. 主机侧登录用法

### 3.1 公钥（首选，先验证通道）

```sh
ssh -i ~/.ssh/id_ed25519 -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null root@192.168.2.240 'netrec-ctl status | head'
```

### 3.2 6 位码（交互密码）

先拿到本次启动的码（三选一）：

1. **手机屏幕**：开机 console 里 `sshd: 6-digit login code: NNNNNN`（GUI 日志页也能看）；
2. **已能公钥 ssh 时**：
   ```sh
   ssh -i ~/.ssh/id_ed25519 root@192.168.2.240 \
       'cat /cache/nura-ssh-code.txt; netrec-ctl status | grep SSH_CODE'
   ```
3. **回 Android 后**（`/cache` 一直保留）：
   ```sh
   adb -s 192.168.2.100:5555 shell 'cat /cache/nura-ssh-code.txt'
   ```

然后交互登录（输入码）：

```sh
ssh -o PubkeyAuthentication=no -o PreferredAuthentications=password \
    -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@192.168.2.240
```

主机装了 `sshpass` 时可一条命令（码经环境变量，不出现在 argv）：

```sh
CODE=314159
SSHPASS="$CODE" sshpass -e ssh -o PubkeyAuthentication=no \
    -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@192.168.2.240 'id'
```

`tools/remote/ssh-parallel.sh --password "$CODE" ...` 也走同样的 sshpass 路径。

> 端口 22 与 2222 都监听；连 2222：`ssh -p 2222 ... root@192.168.2.240`。

## 4. 并行 SSH 会话

### 4.1 为什么不用改

dropbear 每个连接 fork 一个子进程（父进程只 accept），没有 `MaxSessions`/
`MaxStartups` 之类的限制；R19 启动参数也未加 `-T`/`-G` 等限制项。所以：

* 多个交互 shell、多个 `ssh host cmd`、`scp/rsync` 和 ssh 转发可以同时进行；
* 每个连接独立认证：6 位码可以在并发连接里反复使用（同一启动内不变）；
* 任何“限制并发”的配置（如 dropbear 的 `-T`、系统级 MaxSessions）都没有启用。

### 4.2 验证方法（真机）

```sh
# 1) 开 3 个并发会话
for i in 1 2 3; do
  ssh -i ~/.ssh/id_ed25519 -o StrictHostKeyChecking=no \
      -o UserKnownHostsFile=/dev/null root@192.168.2.240 "sleep 15" &
done
# 2) 第 4 个会话里看进程表：应看到 1 个父 dropbear + 每个连接 1 个子 dropbear，
#    以及 3 个 sleep（busybox ps 输出）
ssh -i ~/.ssh/id_ed25519 root@192.168.2.240 'ps | grep "[d]ropbear"; ps | grep "[s]leep"'
```

期望：`ps` 里 dropbear 行数 ≥ 4（父 + 3 子）；`sleep` 行数 = 3；3 个后台 ssh 都正常
结束（`wait` 返回 0）。

### 4.3 主机工具 `tools/remote/ssh-parallel.sh`

对多个目标并发跑同一条命令/脚本，逐目标打印输出+退出码，最后汇总：

```sh
# 默认目标 = recovery（192.168.2.240:22）
./tools/remote/ssh-parallel.sh --cmd 'netrec-ctl status | head -3'

# 多目标（recovery 别名、指定端口、user@host 混用），自定义 key
./tools/remote/ssh-parallel.sh \
    --targets 'recovery recovery:2222 root@192.168.2.240:22' \
    --key ~/.ssh/id_ed25519 --cmd 'uname -a'

# 并行跑脚本（内容经 stdin 交给远端 sh -s）
./tools/remote/ssh-parallel.sh --file ./some-script.sh

# 6 位码密码认证（需要主机 sshpass；密码经 SSHPASS 环境变量，不进 argv）
./tools/remote/ssh-parallel.sh --password 314159 --cmd 'id'

# 只看看会执行什么（不连手机；主机侧测试/演练用）
./tools/remote/ssh-parallel.sh --dry-run --targets 'recovery 10.0.0.9:22' --cmd 'id'
```

要点：

* 默认关闭 host key 校验（recovery 的 `-R` 每次启动换 host key）；`--strict-host-key`
  可开启（会写 `~/.ssh/known_hosts_ssh_parallel`）；
* `--jobs N` 限并发（默认 0 = 全部同时）；`--timeout` 连接超时；`--quiet` 只显示失败；
* 退出码：0 全部目标 rc=0；1 至少一个失败；2 参数错误；
* 没有 sshpass 时 `--password` 会直接报错并提示安装（Arch：`pacman -S sshpass`）或改用 `--key`。

主机侧完整自测（假 ssh/假 sshpass，不连手机）：

```sh
tools/remote/test-ssh-parallel.sh            # 13 个用例
tools/nura/tests/test-ssh.sh                 # 17 个用例（含真 busybox cryptpw）；缺可选依赖时该项记 SKIP、不计 PASS，仅 FAIL 才失败
```

## 5. 安全边界（必读）

* **定位**：recovery 只应该在可信局域网（如家里 Wi-Fi）里开机；6 位码只是“临时便利登录”，
  不是长期凭据，开机即变、重启即失效，不会在设备里留下持久密码（/etc/shadow 在 ramfs）。
* **强度**：6 位数字空间 1e6，dropbear 没有登录速率限制/锁定（每次连接默认最多试 10 次）。
  在同一 LAN 上被暴力猜中的风险远高于公钥方式，所以公钥优先；6 位码用于“主机没带私钥/私钥
  不在手边”的救急场景。
* **可见性**：码会出现在手机屏幕、`/cache/nura-ssh-code.txt`（0644）、日志和 status 里；
  能看到设备屏幕或能读 `/cache` 的人本来就能拿到 recovery 的 root 通道——这与现有恢复镜像的
  威胁模型一致（无加密、无鉴权要求）。
* **暴露面**：dropbear 监听 `0.0.0.0:22` 与 `:2222`；不要在不可信网络/公网映射下开机；
  用完建议回 Android（看门狗/`reboot`），下次启动码已换。
* 公钥 `authorized_keys` 仍是主通道；私钥请只放可信主机（本仓库约定 `~/.ssh/id_ed25519`）。

## 6. 真机验证步骤（lead）

前置：由 lead 在 `tools/build-nura-recovery.sh` 里加安装行（见 §7）后重建镜像并刷入
recovery 槽（boot 分区不动，回滚命令见 `docs/nura-recovery.md`）。

1. **启动看码**：开机后手机屏幕/console 或 GUI 日志页应出现
   `sshd: 6-digit login code: NNNNNN`；`/cache/nura-netrec.log` 里同一行。
2. **公钥通道（先验证网络/sshd）**：
   ```sh
   ssh -i ~/.ssh/id_ed25519 -o StrictHostKeyChecking=no \
       -o UserKnownHostsFile=/dev/null root@192.168.2.240 \
       'cat /cache/nura-ssh-code.txt; grep ^root: /etc/shadow; netrec-ctl status | grep SSH_CODE'
   ```
   期望：码 6 位、shadow 是 `$6$...`（与 build 时的旧固定 hash 不同）、
   `SSH_CODE=` 与文件一致。
3. **6 位码密码登录**（另开一个终端；用第 2 步拿到的码）：
   ```sh
   ssh -o PubkeyAuthentication=no -o PreferredAuthentications=password \
       -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@192.168.2.240 'id; uname -r'
   ```
   期望 `uid=0(root)`；故意输错码应 `Permission denied`。
4. **并行会话**：§4.2 的 3 并发 + `ps | grep [d]ropbear`，期望多个 dropbear 子进程；
   `tools/remote/ssh-parallel.sh --targets 'recovery recovery:2222' --cmd 'uname -r'`
   应两个目标都 rc=0。
5. **每次启动换码**：`reboot` 回 Android 再进 recovery（或直接重启进 recovery），确认
   `/cache/nura-ssh-code.txt`、`netrec-ctl status` 的 `SSH_CODE=` 变了，旧码登录失败。
6. **公钥 fallback 不受影响**：第 2 步就是用公钥登录成功的；`authorized_keys` 内容不应变化。

## 7. 构建集成（lead 做，本任务不改 build 脚本）

`tools/build-nura-recovery.sh` 需要加 1 个文件（两处）：

```sh
# 第 155 行附近的预检查列表：把 netrec-ssh.sh 加进去
for f in init netrec-common.sh netrec-devs.sh netrec-fw.sh netrec-net.sh \
         netrec-wifi.sh netrec-ssh.sh netrec-watchdog.sh netrec-ctl check-rootfs.py fw-mdt-audit.py; do

# 第 359 行附近的安装循环：同样加 netrec-ssh.sh
for f in netrec-common.sh netrec-devs.sh netrec-fw.sh netrec-net.sh netrec-wifi.sh \
         netrec-ssh.sh netrec-watchdog.sh; do
    install -m 0755 "$NURA_DIR/$f" "$ROOT/etc/netrec/$f"
```

不需要其它 build 改动：`netrec-net.sh`/`init`/`gui-netrec-ctl.sh` 的改动都在原文件里。
重建后可用 `check-rootfs.py`/静态检查确认 `/etc/netrec/netrec-ssh.sh` 在镜像中。

## 8. 故障排查

| 现象 | 检查 |
|---|---|
| 密码登录总是 `Permission denied` | `grep ^root: /etc/shadow` 是否 `$6$...`（不是 `*`/`!`）；`cat /cache/nura-ssh-code.txt` 与输入是否一致；日志里有没有 `root password hash set (...)` 警告 |
| 日志没有 6 位码行 | `ls -l /etc/netrec/netrec-ssh.sh` 是否在镜像里（build 是否加了安装行）；`/cache` 是否挂上；`netrec-ssh.sh status` 看 `SSH_SHADOW`/`SSH_CODE` |
| 重启后码没变 | `/run` 没挂 tmpfs 或 `/run/netrec.ssh.done` 残留（正常情况下重启即清空）；检查 `mountpoint /run` |
| 公钥登录也不通 | 与 R19 无关的老问题：看 `mount /cache`、`dropbear` 日志、`netrec-ctl status` 的 `ssh_up` |
| 主机 `ssh` 报 host key 变化 | recovery 的 dropbear 每次启动重新生成 host key：用 `-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null`（ssh-parallel 默认就这样） |
| 并发被限制 | 确认启动参数没有 `-T`/`-G` 等；`ps \| grep [d]ropbear` 看子进程数；本镜像默认无限制 |

## 9. 文件与测试清单

| 文件 | 说明 |
|---|---|
| `tools/nura/netrec-ssh.sh` | 新增：码生成/hash/shadow/发布/dropbear 启动，库 + CLI 两种用法 |
| `tools/nura/init` | 挂 `/cache` 后 `netrec_ssh_setup`；进监督循环前 `netrec_ssh_publish` |
| `tools/nura/netrec-net.sh` | source 该库；`start_sshd` → `netrec_ssh_start`（旧镜像 fallback 保留） |
| `tools/nura/gui-netrec-ctl.sh` | `status` 输出新增 `SSH_CODE=` 行（旧 key 不变） |
| `tools/remote/ssh-parallel.sh` | 新增：多目标并发 ssh 工具 |
| `tools/nura/tests/test-ssh.sh` | 新增：17 个 host 单测（真 busybox `cryptpw` + 假 dropbear/netstat）；依赖缺失的用例输出 `SKIP` 并单列，不计入 PASS；退出码只由 FAIL 决定（R25 更新） |
| `tools/remote/test-ssh-parallel.sh` | 新增：13 个 host 单测（假 ssh/sshpass，不连手机） |
| `recon/r19-ssh-notes.md` | 证据与实现记录 |
