# AUDIT — R20 公开导出审计（sanitized snapshot）

> 对象：`mi6-netrec` 公开仓库快照。初始导出为 **3 个 commit / 145 个文件**：
> initial `2849c68` = 源仓库 `bb7aa6e`（R18）；第二个 commit `2318c55` = 源仓库 `af3a85a`
> （R19：SSH 每次启动随机 6 位登录码 + 并行会话 + `ssh-parallel.sh`）；第三个 commit
> `0176249` = 双语 README（英文默认 + 中文译文）与 `DESCRIPTION.txt`。
> **2026-12-17 审阅修复**（R22–R25）追加：三个 `docs:` 提交 `9472dfd`、`0d2feb4`、`08747f6`
> （不增删文件）+ 源码同步提交 **`7db0159`**（源仓库修复基线 `90cf654`；新增 40 个
> 测试/fixture 文件、修改 38 个代码/脚本文件），以及一个仅回填同步 SHA 的跟进提交。
> **R27/R28/R30** 随后同步：`8e01c2b`（源 `30de8bf` + `74ee457`，25 个文件：21 修改 +
> 4 个新测试 fixture）、**`422291b`**（R30 源 `d587983`/`cc56846`；6 个修改 + 新 fake
> `sync` fixture），以及 R29/R30 文档/README/AUDIT 更新（docs commit，HEAD）→ 共
> **11 个 commit / 190 个文件**。逐条修复清单见 [README §10](README.md#10-2026-12-17-review-fixes)。
> 方式：`git archive` 只读导出 → 移除/脱敏 → `git init` + 三次 commit（无旧历史）；
> 2026-12-17 修复在公开仓库中作为 docs 提交与源码同步提交追加。
> 本文件记录：移除清单、R19/R22–R25/R27–R30 增量脱敏、敏感项清理与复查命令、当前规模、构建前置、保留项判断、审阅修复核对入口。

## English summary

Sanitized public snapshot of the Mi 6 network-recovery project, delivered as three base commits
(R18 initial `2849c68`, R19 increment `2318c55` with the per-boot 6-digit SSH login code +
parallel sessions, and `0176249` adding the bilingual README + `DESCRIPTION.txt`), followed by
the 2026-12-17 review-fix work: three `docs:` commits (`9472dfd`, `0d2feb4`, `08747f6`), the
source-sync commit **`7db0159`** (R22–R25 code/test fixes committed in the private source repo as
`90cf654`: 38 modified code/script files + 40 new tests/fixtures), and a tiny SHA-record
follow-up. Later R27/R28/R30 hardening is synced in **`8e01c2b`** (source `30de8bf` + `74ee457`;
25 files: 21 modified + 4 new fixtures) and **`422291b`** (R30 source `d587983`/`cc56846`; 6
modified files + new fake `sync` fixture), with README/docs/AUDIT aligned in the R29/R30 docs
commit (HEAD). Current state: **11 commits / 190 files**; commit and file counts in §4 and §7
are verified live. The export was produced with `git archive`, then all internal evidence notes
(`recon/`, including R22–R25/R27–R30 review notes, `r30-fixes-report.md`,
`full-code-review-20261217.md`, the R30 test fixture sync commit is text-only, and
`recon/r22-review-gui-shots/`), large artifacts (`artifacts/`, images, logs, backups), binaries
(`tools/nura/netrec-gui*`, the latest 2,022,560 B / md5 `af1c4591…` GUI build is not committed),
internal GitHub/SSH setup docs, the internal project plan and status snapshot (`docs/plan.md`,
`docs/STATUS-20261213.md`), device-unique identifiers (serial/MAC/SSIDs/host paths/key
fingerprints), restore checksums and default credentials were removed or replaced. R19,
R22–R25 and R27–R30 files were sanitized with the same rules: old fixed password hash not
published (the R23 build no longer writes any fixed password at all), example 6-digit code
`123456` replaced by `314159`, fake key fixtures de-shaped, mock/test SSIDs mapped (`MyRouter-*`),
new fixtures reviewed one by one (the R24 `dd-output-*` fixtures keep only dd output lines; R30
adds a five-line fake `sync` stub). Verification commands and their results are listed in
§3–§4 and §7. The repository is source-only: no recovery images, no device dumps, no third-party
binaries; build inputs (Nura/pmOS APKs, Alpine packages, LVGL/fonts/sysroot, and the aarch64 GUI
binary) must be fetched/built by the user. License: MIT (generated font data retains upstream
OFL-1.1 / Apache-2.0 notices).

The README is bilingual: `README.md` is English (default) and `README.zh-CN.md` is the Chinese
translation.

## 1. 快照来源与边界

| 项 | 值 |
|---|---|
| 源仓库 | `mi6_netrec`（私有开发仓库）；R18 = `bb7aa6e`，R19 = `af3a85a`，R22–R25 审阅修复 = `90cf654`，R27 = `30de8bf`，R28 = `74ee457`，R30 = `d587983`（R30 修复）+ `cc56846`（GUI 二进制/文档元数据） |
| 导出命令 | 第一次 `git archive bb7aa6e`；R19 增量 = `git diff bb7aa6e af3a85a` 应用到已脱敏树 + 新文件按同一规则脱敏；2026-12-17 源码同步 = 按 `c046afe..90cf654` 的 R22–R25 变更、R27/R28 (`30de8bf`/`74ee457`) 与 R30 (`d587983`) 变更逐文件对照公开版脱敏写入（先 `git show <rev>:<path>` 取源文件，再套用既有脱敏映射；未直接导出 `recon/`、`artifacts/`、`tools/out/`、GUI 二进制） |
| 含入范围 | R18 HEAD 内源码/脚本/文档/GUI 字体生成数据（156 个文件中的可公开部分）；R19 的 10 个新增/修改文件；双语 README 与 `DESCRIPTION.txt`（2 个新文件）；2026-12-17 审阅修复的 docs/README 更新（三个 docs 提交）与 R22–R25 源码/测试/新 fixture（40 个新文件 + 38 个修改文件）；R27/R28 同步（`8e01c2b`，21 修改 + 4 新 fixture）与 R30 同步（`422291b`，6 修改 + 1 新 fake `sync` fixture）；R29/R30 docs 更新 |
| 不含 | `recon/` 证据簿（含 R22–R25/R27–R30 审阅笔记、`recon/r30-fixes-report.md`、`full-code-review-20261217.md` 与 `recon/r22-review-gui-shots/`）、`artifacts/` 产物、任何设备镜像/备份/日志/密钥、`tools/out/**`、`docs/plan.md`、`docs/STATUS-20261213.md`、`docs/github-ssh-setup.md`、`tools/github/**`、`gui/vendor|bin|build/**`、`tools/nura/netrec-gui`（二进制） |
| 历史 | 新仓库 3 个初始 commit（initial + R19 增量 + 双语 README）+ 3 个 R25 docs 提交 + 1 个 R22–R25 源码同步提交 + 1 个 hash 回填跟进提交 + 1 个 R27/R28 同步提交 + 1 个 R30 同步提交 + 1 个 R29/R30 docs 提交 = 11 个 commit；作者均为 `mi6-netrec <noreply@example.com>`（中性名，与原仓库 `fri` 无关） |
| 源仓库后续变动 | R22–R25 审阅修复（`90cf654`）、R27/R28（`30de8bf`/`74ee457`）与 R30（`d587983`/`cc56846`）均已同步进本仓库；源仓库此后新改动需另行走同一脱敏/审计流程 |

### 1.1 commit 的组成

| commit | 内容 | 文件数 |
|---|---|---|
| initial `2849c68` | 源仓库 `bb7aa6e`（R18）sanitized 导出 | 138 |
| R19 增量（第二个 commit `2318c55`） | 源仓库 `af3a85a`：5 个新文件 + 5 个修改文件，脱敏后叠加 | +5 → 143 |
| 双语 README（第三个 commit `0176249`） | 英文默认 `README.md` 重写 + 新增 `README.zh-CN.md`、`DESCRIPTION.txt` + `AUDIT.md` 补双语说明 | +2 → 145 |
| R25 docs 主提交 `9472dfd` | 2026-12-17 审阅文档修复（verify-recovery 只读、AUDIT 计数、`xz`、240 s、已知限制、§10 修复记录） | +0 → 145 |
| R23 docs 同步 `0d2feb4` | R23 运行时事实（无固定密码、宿主测试计数、构建选项、`NETREC_TIMEOUT=240`） | +0 → 145 |
| R22 docs 同步 `08747f6` | R22 GUI 事实（测试计数、2.02 MB 二进制、flash 协议统一、字体 286 字符） | +0 → 145 |
| 源码同步 `7db0159` | 源仓库 `90cf654` 的 R22–R25 代码/测试/fixture（38 改 + 40 新）+ README/docs/AUDIT 计数与 49/49 对齐 | +40 → 185 |
| hash 回填（第 8 个 commit） | 仅把源码同步 commit 的短 SHA 填入 README §10 / AUDIT §9（因 amend 会改变 commit SHA，故单独回填以保持引用真实可达）；不增删文件 | +0 → 185 |
| R27/R28 同步 `8e01c2b` | 源 `30de8bf`（R27）+ `74ee457`（R28）：Wi-Fi 恢复加固、GUI `reboot=1`、launcher DEV_ROOT、verify-recovery nura profile；21 个修改 + 4 个新 fixture（`pidof`、`reboot`、`reboot-wifi.sh`、`wpa_supplicant`） | +4 → 189 |
| R30 同步 `422291b` | 源 `d587983`/`cc56846`：60s 仅 reassociate、坏 profile `.bad`+BCB+重启、控制字符拒绝、staged profile/BCB 先行、misc sed/白名单+4 MiB、WPA3 SAE、墙钟监督、测试 33/23；6 个修改 + 新 fake `sync` fixture | +1 → 190 |
| R29/R30 docs 提交（HEAD） | README.md/README.zh-CN.md/AUDIT.md、docs/{wifi-gui,nura-recovery,gui-design}.md、gui/README.md 同步 R27/R28/R30 行为、新镜像/ GUI 事实、测试计数 33/23 与审计计数；不增删文件 | +0 → 190 |

R19 修改的 5 个文件（`tools/build-nura-recovery.sh`、`tools/nura/init`、`tools/nura/netrec-net.sh`、
`tools/nura/gui-netrec-ctl.sh`、`gui/scripts/netrec-ctl.sh`）只含 `netrec-ssh.sh` 安装/挂钩与
`SSH_CODE=` 状态行，diff 上下文未触及 initial 的脱敏行，直接 `git apply` 后复查通过。

## 2. 移除清单（相对 HEAD 导出）

| 路径 | 数量/大小 | 原因 |
|---|---|---|
| `recon/**` | R20 时 20 文件 / ~340 KB；R22–R25 新增审阅笔记与 `recon/r22-review-gui-shots/` | 内部侦察证据簿：含真实设备 IP/MAC/序列号、主机路径、SSH 公钥指纹、刷机日志、R22–R25 审阅证据等 |
| `artifacts/**` | 未进入 archive（源仓库根 `.gitignore` 已排除；工作区 1.5 GB+） | recovery 镜像成品、GUI 截图、boot/dmesg 日志、探测结果、备份相关、`*.img` |
| `tools/nura/netrec-gui` | 2,022,496 B（R22 重建） | aarch64 二进制（GUI 静态可执行文件），改由 `gui/` 源码 + 构建脚本产出（公开 clone 需 `gui/build.sh aarch64` 后拷入或设 `NETREC_GUI_BIN`） |
| `tools/nura/netrec-gui-host` | HEAD 中不存在 | host 版重构产物，同属构建输出 |
| `tools/github/**` | 12.9 KB | 含本机路径/密钥路径的 GitHub 推送脚本 |
| `docs/github-ssh-setup.md` | 23 KB | 含本机 SSH 配置、公钥指纹、GitHub 账号信息与 authenticated push 细节 |
| `docs/plan.md` | 9.4 KB | 内部项目计划/任务板：含内部任务 ID、本地仓库路径、凭据吊销说明 |
| `docs/STATUS-20261213.md` | 61 行 | 源仓库内部状态快照（含私有仓库/镜像/后续路线，公开导出不含） |
| `tools/out/**` | 工作区 3 个文件（`build-netrec-final.sh`、`netrec-build-report.json`、`netrec-final-spec.json`） | 构建产物/报告；archive 与本次同步均不含 |
| `gui/vendor/**`、`gui/bin/**`、`gui/build/**`、`gui/tools/*.tar.*` | 未进入 archive（`.gitignore` 排除） | 第三方源码/工具链/构建产物（约 57 MB，可由 `fetch-vendor.sh` 重建） |
| `*.img`、`*.log`、`*.ko*`、`*.bin`、`*.gz`、`*.zip`、`*.tar.*`、`*.b64` 等 | 0 个 | archive 内本来没有；导出后复查确认 0 |
| 密钥/凭据类：`.pub`、私钥、`authorized_keys`、`known_hosts*`、`*.psk`、PAT/token | 0 个文件 | 磁盘上无实体密钥文件；文字引用改为通用占位/说明 |
| 备份/分区表/dump | 0 个 | 仅保留代码/文档，无备份镜像与分区表数据 |

### 2.1 R19 增量文件与脱敏

| 文件 | 类型 | 脱敏处理 |
|---|---|---|
| `docs/ssh-auth.md` | 新增 | 主机路径→`$HOME/...`；旧固定密码引用→`changeme`；示例 6 位码 `123456`→`314159`；`~/.ssh/id_ed25519_phone`→`~/.ssh/id_ed25519`；设备 IP 末段改为 `.100`；旧固定 shadow hash 改为文字占位 |
| `tools/nura/netrec-ssh.sh` | 新增 | 历史固定密码注释→`changeme`；无主机路径/密钥/真实码 |
| `tools/nura/tests/test-ssh.sh` | 新增 | 主机路径→`$HOME/mi6-src`；旧固定 shadow hash→占位；fixture 6 位码/`123456`→`314159`、`001234`→`001357`；假公钥 fixture 去掉 key 形状；R20 时 17/17 通过；R25 起依赖缺失的用例记 `SKIP`、不计 PASS（有 busybox+openssl 时 17/17，无 qemu 时 16 PASS + 1 SKIP） |
| `tools/remote/ssh-parallel.sh` | 新增 | `~/.ssh/id_ed25519_phone`→`~/.ssh/id_ed25519`；默认 recovery IP 保留示例 `.240`；无密钥/PAT |
| `tools/remote/test-ssh-parallel.sh` | 新增 | 无主机路径/真实密钥；假密码常量仅测试用；测试仍 13/13 通过 |
| `tools/build-nura-recovery.sh` | 修改 | 仅新增 `netrec-ssh.sh` 安装/校验行；原有脱敏（`$HOME/mi6-src`、`changeme`、`MyRouter-*`）保留 |
| `tools/nura/init`、`tools/nura/netrec-net.sh` | 修改 | 仅新增 R19 启动挂钩（source/调用 `netrec-ssh.sh`），无敏感内容 |
| `gui/scripts/netrec-ctl.sh`、`tools/nura/gui-netrec-ctl.sh` | 修改 | 仅新增 `ssh_code_read()` 与 `SSH_CODE=` 状态行，无敏感内容 |

> R19 同时新增 `recon/r19-ssh-notes.md`（内部证据簿，含真机码/环境记录），按 `recon/**` 规则**未导出**。

### 2.2 2026-12-17 源码同步增量（R22–R25，基线 `90cf654`）

新增 40 个文件（全部为文本；带执行位的都是 shell 脚本/fixture，0 个 ELF/二进制）：

| 分组 | 文件数 | 内容 | 脱敏/检查 |
|---|---|---|---|
| `gui/tests/fixtures/` | 14 | 11 个 flash 状态/错误 fixture（由真实 `scripts/netrec-ctl.sh` 生成）、`gen-flash-fixtures.sh`、`netrec-ctl-slow.sh`、`images-list.txt` | 仅示例镜像名/哑 md5（`0123…`）/测试临时路径；无主机路径/真实设备标识 |
| `gui/tests/` | 3 | `shell_flash_probe.c`、`test-ctl-flash.sh`、`test-ctl-misc.sh` | 测试均在临时目录 + fake 设备/fixture 上运行；无真实 misc/设备路径 |
| `tools/nura/tests/fixtures/bin/` | 2 | `killall`、`pkill` host 测试 stub | 无敏感内容 |
| `tools/nura/tests/fixtures/runtime-bin/` | 11 | `dmesg`、`iw`、`killall`、`netstat`、`pidof`、`pkill`、`reboot`、`sleep`、`sync`、`wpa_cli`、`wpa_supplicant` 测试 stub | `ImmortalWrt-2.4G/5G`→`MyRouter-2.4G/5G`；其余为合成 SSID/临时路径 |
| `tools/nura/tests/` | 2 | `test-runtime.sh`、`test-build-script.sh` | SSID 同上；busybox 搜索路径的 `r12-src`→`mi6-src`（与公开构建默认 `$HOME/mi6-src` 一致）；无 `/home/fri` |
| `tools/remote/test/fixtures/` | 7 | `dd-output-{bsd-transferred,toybox-copied,gnu-copied,records-only,records-in-only,truncated,no-match}.txt` | **仅保留 dd 输出行**（`records in/out`、`N bytes …`、`dd: write error`），去掉前面的 exploit1 运行日志片段；解析行为不变 |
| `tools/remote/test/` | 1 | `test-flash-recovery-parse.sh` | 无敏感内容 |

修改的 38 个代码/脚本文件（R22–R25）：GUI 侧（`gui/build.sh`、`include/{backend_internal,backend_util,netrec,ui_strings}.h`、
`scripts/netrec-ctl.sh`、`src/{backend_common,backend_mock,backend_shell,backend_util,main,ui}.c`、
`src/platform/platform_fbdev.c`、5 个 CJK 字体 C、`tests/{fixtures/netrec-ctl-stub.sh,shell_wifi_probe.c}`、
`tools/gen-fonts.sh`）；Nura/构建侧（`tools/build-nura-recovery.sh`、`tools/flash-recovery.sh`、
`tools/inject-netrec.py`、`tools/nura/{gui-netrec-ctl.sh,init,netrec-common.sh,netrec-net.sh,netrec-watchdog.sh,netrec-wifi.sh,selftest-host.sh}`、
`tools/nura/tests/{test-ssh.sh,test-wifi.sh}`）；远程/刷写侧（`tools/remote/{flash-partition.sh,remote-common.sh,selftest.sh}`、
`tools/remote/test/{fake-ssh,fixture-parttable.tsv}`）。脱敏要点：
`tools/build-nura-recovery.sh` 的 `/home/fri/shouji/r12-src`→`$HOME/mi6-src`、`id_ed25519_phone`→`id_ed25519`、`mi6_netrec`→`mi6-netrec`、SSID→`MyRouter-*`、selftest 假公钥去 key 形状（`test-selftest-pubkey-fixture`）、warn 文案去掉旧密码名；
`gui/src/backend_mock.c` 的 SSID/IP（`.137`→`.50`）、mock 6 位码 `374152`→`314159`、mock rollback md5 由 `8679a275b2e0…` 改为全哑值 `0123456789abcdef0123456789abcdef`；
`gui/tests/shell_wifi_probe.c` 的 SSID/IP 同前、测试 PSK `12345678`→`changeme`；
`tools/remote/test/fixture-parttable.tsv` 的备份路径→`$HOME/mi6-backup/...`；
`tools/nura/tests/test-ssh.sh` 的 R25 SKIP 改动应用在已脱敏的 R19 文件上（保留 `$HOME/mi6-src`、占位 hash、`001357`/`314159`、`test-authorized-key-fixture`）。

同步提交另含的文档修改：`README.md`、`README.zh-CN.md`、`AUDIT.md`、`docs/gui-design.md`（补 R20/R21 显示修复与 R22 审阅修复章节；回归截图目录标注未发布）、`docs/nura-recovery.md`（`selftest-host` 49/49 与 stale 断言修复说明）、`docs/ssh-auth.md`（示例前导零码统一为 `001357`，与 fixture 一致）、`docs/decisions.md` 与 `docs/recovery-workflow.md`（去掉通用路由器固件名，改为“开源固件/路由器”）。

### 2.3 R27/R28/R30 源码同步增量

- **R29 同步 `8e01c2b`**（源 `30de8bf` R27 + `74ee457` R28，25 个文件：21 修改 + 4 新）：
  修改 `gui/scripts/netrec-ctl.sh`、`gui/scripts/netrec-gui.sh`、`gui/src/backend_shell.c`、
  `tools/build-nura-recovery.sh`、`tools/nura/gui-netrec-ctl.sh`、`tools/nura/init`、
  `tools/nura/netrec-common.sh`、`tools/nura/netrec-gui.sh`、`tools/nura/netrec-net.sh`、
  `tools/nura/netrec-watchdog.sh`、`tools/nura/netrec-wifi.sh`、
  `tools/nura/tests/{test-runtime.sh,test-wifi.sh}`、`tools/verify-recovery.sh` 及测试 fixtures；
  新增 4 个 fixture（`fixtures/bin/{pidof,reboot,reboot-wifi.sh,wpa_supplicant}`）。
  脱敏核对：SSID 使用 `MyRouter-*`（`test-runtime.sh` 中的真实 SSID 全部替换），其余为
  `Neighbor-2G`/`GoodNet` 等合成值；无主机路径/真实 IP/密钥；tests/fixtures 全为文本脚本。
- **R30 同步 `422291b`**（源 `d587983` R30 修复 + `cc56846` GUI 二进制/文档元数据）：
  修改 `tools/nura/{netrec-common.sh,netrec-net.sh,netrec-watchdog.sh,netrec-wifi.sh}`、
  `tools/nura/tests/{test-runtime.sh,test-wifi.sh}`；新增 `tools/nura/tests/fixtures/bin/sync`
  （5 行 `exit 0` 的 host 测试 stub，避免 host 测试 flush 宿主机文件系统）。
  `test-runtime.sh` 的脱敏 SSID `MyRouter-2.4G/5G` 保持不变；R30 新增断言均为合成值
  （`EvilNet`、`OnlyWPA3`、`MixedNet` 等）；`netrec_misc_dev` 测试使用临时路径；
  无 `recon/`、无 GUI 二进制、无构建产物进入提交。
- **R29/R30 文档更新**（docs commit HEAD）：`README.md`、`README.zh-CN.md`、`AUDIT.md`、
  `docs/{wifi-gui,nura-recovery,gui-design}.md`、`gui/README.md`；记录 R27/R28/R30 行为、
  最新镜像（17,960,960 B，md5 `8d84dabb7c0789837a1e0135907b5e08`，源 `cc56846`，未发布）
  与内嵌 GUI 二进制（2,022,560 B，md5 `af1c4591b7f5141ee3d2b894c7c58f19`，未发布）、
  host 测试计数 33/33 与 23/23、真机验证结果与剩余限制（P2-1/P2-7、misc fallback、WPA3
  experimental）。源仓库的内部 `recon/{r30-fixes-report.md,full-code-review-20261217.md}`
  等未复制。

---

## 3. 敏感项清理映射（逐类）

| 类别 | 原值/模式 | 处理后 |
|---|---|---|
| 设备序列号 | `3B15AU02…`（另一台手机） | 全树 0 命中 |
| 手机 Wi-Fi MAC | `ec:d0:9f:…`、`da:c2:e3:…`、`ecd09fb…` | 删除（`<device-mac>`/`<redacted>` 或整行移除）；0 命中 |
| 手机 IP（Android Wi-Fi adb） | `192.168.2.18x` | `192.168.2.100`（示例值） |
| 主机 IP / 网关 | `192.168.2.12x` | `192.168.2.10`（示例值）；网关 `192.168.2.1` 保留为示例 |
| recovery 静态 IP | `192.168.2.240` | **保留为示例值**（文档明示为可改配置，见 §6） |
| GUI mock 示例 IP | `192.168.2.13x` | `192.168.2.50`（示例值） |
| 真实 SSID | `ImmortalWrt-2.4G/5G`（真实 SSID） | `MyRouter-2.4G` / `MyRouter-5G`（示例值；新增测试/fixture 同样替换）；路由器固件平台名在公开文档中也不再出现（统一写“路由器/开源固件”），全树 `ImmortalWrt` 0 命中 |
| 本机绝对路径 | `/home/fri/shouji/...`、`/run/media/fri/...`、`~/shouji/...` | `$HOME/...` 或相对路径；Python 工具改为 `os.path.expanduser('~/...')`/环境变量；R22–R25 新文件同样清理 |
| 主机名 | `arch`（主机名 + `arch:8000`） | 通用 `HOST` / 示例 IP；公开文档中仅保留 `arch/` 内核路径等非主机名用法 |
| SSH 公钥指纹 | `SHA256:ZMKh…` | 删除（不保留指纹） |
| SSH 私钥/公钥文件 | `~/.ssh/id_ed25519_*` | 通用 `~/.ssh/id_ed25519(.pub)` 路径引用；无密钥文件内容；R22–R25 的 `id_ed25519_phone` 引用同上 |
| recovery 兜底密码 | `net…`（构建写死） | `changeme`（文档/脚本默认值统一替换，提示构建时自设）；R23 起构建期不再写固定密码（`/etc/shadow` 为 `root:*`，启动时写随机码 hash）；新构建脚本 warn 文案不再出现旧密码名 |
| GUI 测试用示例 PSK | `12345678` | `changeme`（R22 `shell_wifi_probe.c` 同样处理） |
| 示例 6 位登录码 | `123456`（文档/测试示例） | `314159`（明确的示例值；R19 实际码每次启动随机生成）；mock 的 6 位码同样用 `314159`；`123456` 按数字边界 0 命中 |
| R13 旧固定 shadow hash | `$6$nura13$qX26…`（旧默认口令的 hash） | 删除/替换为占位（`PLACEHOLDER_FIXED_R13_HASH`），不发布任何口令 hash |
| 测试用假公钥 | `ssh-ed25519 AAAAC3…test@host` | 替换为普通占位字符串（`test-authorized-key-fixture` / `test-selftest-pubkey-fixture`，不出现 key 形状） |
| 设备备份校验和 | stock recovery `8679a275…`、`5e394edb…`、`93a1efaf…`、`e0b1955b…`、`8679a2…` 等 | 替换为 `<stock-recovery-md5>`/`<nura-image-md5>`/`<nura-image-sha256>`/`<kernel-md5>`/`<dtb-md5>` 占位；mock 的 md5 改为全哑值；TWRP 官方镜像校验和与公开 ROM/构建产物校验和保留（§6） |
| 设备唯一材料 | IMEI/MEID、手机号、ADB serial | 全树 0 命中 |
| R24 dd fixture 里的设备运行输出 | exploit1 的 `uid`/binder/`deadbeef` 日志行 | 仅保留 dd 输出行，去掉 exploit 运行日志上下文 |
| 测试/工具里的缓存路径 | `r12-src`（新增 `test-runtime.sh` busybox 搜索路径） | `mi6-src`（与公开构建默认 `$HOME/mi6-src` 一致）；文档中既有的 `r12-src` 仅指本机缓存目录名，无主机路径/密钥 |
| 文档示例前导零码 | `001234`（`docs/ssh-auth.md` 解释文字，与 fixture `001357` 不一致） | 统一为 `001357`（与 `test-ssh.sh` fixture 一致；非真实码） |
| R27/R28/R30 新增测试 SSID/IP/路径 | 源 `test-runtime.sh` 的 `ImmortalWrt-2.4G/5G`；R30 控制字符测试用例 | 保持 `MyRouter-2.4G/5G`；控制字符用例使用 `EvilNet`/`Tab\tNet`/`Neighbor-2G` 等合成值，无真实 SSID/设备标识；fixtures 只含 fake 命令/stub |
| R30 新镜像/GUI 校验和 | 最新镜像 md5/sha256、GUI 二进制 md5 | 仅作为公开构建产物标识写入文档（镜像与二进制本身不提交、不发布） |

## 4. 最终规模与文件类型

- 文件数：**190**（`git ls-files | wc -l`；initial 138 + R19 新增 5 + 双语 README/`DESCRIPTION.txt` 新增 2 + R22–R25 同步新增 40 + R29 同步新增 4 + R30 同步新增 1；docs 提交不增删文件；截至 2026-12-17 本次同步）
- commit 数：**11**（`2849c68`、`2318c55`、`0176249`、`9472dfd`、`0d2feb4`、`08747f6`、`7db0159`、hash 回填提交、`8e01c2b`、`422291b`、R29/R30 docs 提交 HEAD）
- 体积：**工作树约 8.4 MB**（`du -sh --exclude=.git .`；`.git` 目录约 5.7 MB，含 `.git` 合计约 14 MB；其中 `gui/src/font/*.c` 生成的字体 C 数组约 6.0 MB / 6,005,730 B，R22 字体扩容后已提交）
- 文件类型：全部为文本（shell/C/Python/Markdown/Makefile/JSON/TSV 等）；
  **0 个 ELF/二进制/图片/压缩包**，**0 个镜像/备份/日志/内核模块**。新增的 45 个文件中带执行位的是 shell 脚本/fixture（文本，含 R30 5 行 fake `sync`），无二进制。

## 5. 构建前置条件（仓库不含任何第三方二进制/镜像）

1. **Nura recovery 镜像**（`tools/build-nura-recovery.sh`）需要用户自备：
   Nura/pmOS v26.06 aarch64 的 `linux-postmarketos-qcom-msm8998-6.0-r3.apk`、
   `firmware-xiaomi-sagit-1-r2.apk`、`pd-mapper-1.1-r0.apk`、
   `qcom-diag-0_git20250324-r1.apk`、`apk.static`；Alpine v3.24 main/community 包；
   宿主必需（脚本预检）：`python3`、`tar`、`gzip`、`cpio`、`find`、`sort`、`xz`、`kmod`（`depmod`）、
   `qemu-aarch64-static`；输入未缓存时用 `curl` 自动下载；`git`（构建报告的版本/dirty 元数据，缺失也可构建）、
   `ssh-keygen`（公钥指纹）、`7z`（仅 `--modem-img`）为可选；构建期不再计算固定密码 hash（R23：`/etc/shadow` 写 `root:*`）。
   不可复现时自行从上游下载——本仓库不附带任何 APK/内核/固件/镜像。
2. **推荐设备备份**：stock `recovery.img`/`boot.img`（刷前基线校验、回滚）与
   `modem.img`（split 固件审计、运行时固件 staging）需从用户自己的设备导出。
3. **GUI**：host 需要 `gcc + SDL2`；aarch64 需要 `clang + ld.lld + Alpine musl sysroot`；
   `gui/tools/fetch-vendor.sh` 从上游拉取 LVGL 8.3.11、lv_font_conv、Noto CJK、
   Material Icons、sysroot（均不入库）。生成字体已提交（见 §6，字体许可证）。
   **本仓库不含预编译 `tools/nura/netrec-gui` 二进制**：构建镜像前需在 `gui/` 执行
   `./build.sh aarch64` 得到 `gui/bin/netrec-gui-aarch64`（最新 R28/R30 构建约 2.02 MB：
   2,022,560 B，md5 `af1c4591b7f5141ee3d2b894c7c58f19`；R22 历史构建 2,022,496 B，md5
   `30fe73d514b33bca7ccd7c75f18b34a6`），复制为 `tools/nura/netrec-gui`，或设置
   `NETREC_GUI_BIN=<path>`；缺二进制时构建预检会给出可操作提示并失败。最新镜像产物
   （17,960,960 B，md5 `8d84dabb7c0789837a1e0135907b5e08`，源 `cc56846`）内嵌该 R28/R30
   二进制，但镜像与二进制均不提交/不发布。
4. **刷写**：`tools/flash-recovery.sh`、`tools/recover-orig.sh`、
   `tools/remote/flash-partition.sh` 默认 dry-run，真实写入需显式 `--execute` 且要求
   原分区备份与回读校验；`tools/remote/flash-partition.sh` 的显式 `--dry-run` 等价默认，
   与 `--execute` 互斥（同时给出为用法错误，退出码 2）。`tools/verify-recovery.sh` 是
   **纯只读**校验工具：没有 `--execute`，不会写任何分区。设备侧临时 root 方案（CVE-2019-2215）
   仅用于自有设备。
5. **R19 附加（可选）**：主机侧 6 位码/并行会话登录可装 `sshpass`；不装时仍可用公钥
   （`tools/remote/ssh-parallel.sh --key`），password 模式会明确报错提示。

## 6. 保留项与判断说明

- **示例私有 IP 保留**：`192.168.2.240`（recovery 静态 IP）、`192.168.2.1`（网关）、
  `192.168.2.55`/`.100`/`.50`/`.10`（示例/测试值）均为 RFC1918 私有地址，不携带
  设备唯一信息；文档已注明可在 `netrec.conf` 修改。
- **公开镜像/构建校验和保留**：TWRP 官方镜像 md5/sha256、stock ROM 内核/引导镜像
  校验和、本地产出镜像 md5（含最新 17,960,960 B 镜像 `8d84dabb…` 与 GUI `af1c4591…`）
  等属于公开固件或构建产物标识，不含设备唯一数据；涉及设备备份的 recovery 校验和已
  替换为占位符。镜像与 GUI 二进制本身不发布。
- **CVE 引用**：文档提及 CVE-2019-2215 等公开漏洞用于自有设备调试与合规研究；
  **不包含** exploit 源码/二进制（`artifacts/rescue/exploit1` 等未发布）；R24 的 dd 解析
  fixture 已裁掉 exploit 运行日志，仅保留 dd 输出。
- **`docs/` 内部引用**：docs 是 R1–R19 工程笔记，仍会引用 `recon/` 证据簿与本地
  `artifacts/` 产物；这些材料不发布，README 已说明。保留历史引用便于溯源；
  `docs/gui-design.md` 中 R22 回归截图目录 `recon/r22-review-gui-shots/` 已标注“未随公开仓库发布”。
- **字体数据**：`gui/src/font/*.c` 为 `lv_font_conv` 从 Noto Sans CJK（OFL-1.1）与
  Material Icons（Apache-2.0）生成的 C 数组，随源码提交以保证 GUI 可构建；
  许可证说明见 `gui/src/font/README.md` 与 `LICENSE`。
- **新增测试 fixture**：均为合成/离线数据（fake sysfs、fake ssh、临时目录、示例 SSID/IP、
  哑 md5）；不含真实设备备份、密钥或主机路径。
- **许可证**：项目原创部分 MIT；第三方构建时组件各自遵循上游许可证（不随仓库分发）。

## 7. 一键复查（在仓库根目录执行）

```sh
# 0) commit 数、作者、文件清单
git log --oneline | wc -l          # 11
git log --format='%h %an <%ae> %s' # 11 行，作者均为 mi6-netrec <noreply@example.com>
git ls-files | wc -l               # 190
du -sh --exclude=.git .            # 工作树约 8.4M
du -sh .git                        # 约 5.7M
git show --stat --oneline 422291b  # R30 源码同步：6 个修改 + 1 个新增 fake sync = 7 个文件
git show --stat --oneline HEAD     # R29/R30 docs 提交：README/README.zh-CN/AUDIT/docs/gui README（7 个文件）

# 1) 无二进制/镜像/备份/日志/压缩包
find . -type f -not -path './.git/*' -exec file --brief --mime {} \; | grep -v '^text/' | wc -l   # 0
find . -type f -not -path './.git/*' \( -name '*.img' -o -name '*.log' -o -name '*.ko*' -o -name '*.bin' \
      -o -name '*.mbn' -o -name '*.mdt' -o -name '*.tar.*' -o -name '*.zip' \
      -o -name '*.gz' -o -name '*.xz' -o -name '*.pub' -o -name 'authorized_keys' \
      -o -name 'known_hosts*' \) | wc -l                                          # 0
git ls-files | grep -E '^(recon|artifacts)/|netrec-gui$|github-ssh-setup|^tools/github/|plan\.md|STATUS-20261213|r22-review-gui-shots' | wc -l   # 0

# 2) 设备/主机唯一标识与凭据（全部期望 0；命令排除 AUDIT.md 自身与 .git 目录）
grep -rInE --exclude=AUDIT.md --exclude-dir=.git '3B15AU02BWU00000|ec:d0:9f:bb:58:97|da:c2:e3:88:c3:7c|ecd09fbb5897' .
grep -rInE --exclude=AUDIT.md --exclude-dir=.git '/home/fri|/run/media/fri|/Users/|C:\\\\Users' .
grep -rInE --exclude=AUDIT.md --exclude-dir=.git 'ImmortalWrt' .
grep -rInE --exclude=AUDIT.md --exclude-dir=.git 'ssh-ed25519|BEGIN (OPENSSH|RSA) PRIVATE KEY|ghp_|github_pat_|api[_-]?key' .
grep -rInE --exclude=AUDIT.md --exclude-dir=.git '8679a275645c|5e394edb17a2|93a1efaf7b2d|e0b1955b3bc2|IMEI|MEID' .
grep -rInE --exclude=AUDIT.md --exclude-dir=.git 'id_ed25519_phone|SHA256:ZMKh|password .?netrec|密码 .?netrec|arch:8000|nura13 netrec' .
grep -rInE --exclude=AUDIT.md --exclude-dir=.git '192\.168\.2\.(183|137|121)\b' .
# 独立 6 位数字口令“123456”按数字边界匹配（排除 0123456789… 之类的假 hash 子串）
grep -rInE --exclude=AUDIT.md --exclude-dir=.git '(^|[^0-9])123456([^0-9]|$)' .   # 0

# 3) 主机单测（不连手机、不碰真实 /etc/设备）
sh tools/nura/tests/test-ssh.sh               # 17 passed, 0 skipped, 0 failed（缺 qemu/busybox 时 16 passed, 1 skipped）
sh tools/nura/tests/test-wifi.sh              # 33 passed, 0 failed（含 fake sync，不 flush 宿主机）
sh tools/nura/tests/test-runtime.sh           # 23 passed, 0 failed（隔离会话运行；fake reboot 会影响同进程组）
bash tools/nura/tests/test-build-script.sh    # 6 passed, 0 failed
bash tools/build-nura-recovery.sh --selftest  # SELFTEST RESULT: 12 passed, 0 failed
bash tools/remote/selftest.sh                 # 总用例 72：PASS=72 FAIL=0
bash tools/remote/test-ssh-parallel.sh        # 13 passed, 0 failed
bash tools/remote/test/test-flash-recovery-parse.sh   # 9/9 PASS, RESULT: OK
bash tools/nura/selftest-host.sh --image <built image>  # 49 passed, 0 failed（需已构建镜像；公开仓库不含镜像）

# GUI 测试（需先 gui/tools/fetch-vendor.sh + gcc/SDL2；在 gui/ 下执行）
./build.sh test                               # 37 tests, 37 passed
./build.sh probe                              # PROBE OK, 30 PASS / 0 FAIL
./build.sh shell-probe                        # 226 项全 PASS（11 fixtures + 26 + 71 + 24 + 94）
./build.sh ctl-test                           # 11/11 fixtures + 26 + 71

# 语法：bash -n / sh -n 与 py_compile（清单同源仓库 R23/R24 闸门）
#   build-nura-recovery.sh --selftest 覆盖 12 个镜像内 sh 脚本；
#   tools/remote/selftest.sh A1/A1b 覆盖 tools/remote + tools/nura 脚本；
#   tools/nura/tests/test-runtime.sh 校验 runtime 脚本与 fixtures；
#   另对全部 *.sh/init/netrec-ctl/fake-* 跑 bash -n，对 tools/bootimg.py 等跑 py_compile。
python3 -m py_compile tools/bootimg.py tools/cpio_newc.py tools/inject-netrec.py tools/prepare-payload.py \
    tools/nura/check-rootfs.py tools/nura/fw-mdt-audit.py tools/nura/patch-dtb-reserved.py \
    tools/rescue-http.py tools/remote/http-serve.py tools/refs.py tools/refs2.py tools/refs3.py

# 4) 撤销/未跟踪文件（干净仓库）
git status --short                 # 期望空
```

## 8. 判定与残余风险

- 本快照按「公开可上传」标准处理；仍建议上传前由用户复核 GitHub 账号/仓库名与
  LICENSE 署名是否符合预期。
- **R19 增量审计**：旧固定口令 hash 不发布（测试 fixture 改占位）；文档/测试中的示例
  6 位码改为 `314159`；测试假公钥去掉 key 形状；主机路径与私钥路径按 initial 规则替换。
  R19 的 6 位码本身是运行时随机生成、仅本次启动有效，仓库中不存在真实码。
- **2026-12-17 审阅修复审计**：源仓库 `90cf654` 的 R22–R25 变更按文件核对后同步；新增/修改
  文件逐个检查真实 SSID、主机路径、设备 IP、序列号/MAC、密钥形状、真实校验和与示例口令，
  结果见 §2.2/§3；`tools/nura/netrec-gui` 二进制与 `recon/`、`artifacts/`、`tools/out/`、
  `docs/STATUS-20261213.md` 未发布。同步后全树敏感 grep 0 命中、测试与语法检查通过。
- `docs/` 中保留的公开资料引用（上游项目链接、社区 issue、按机型/SoC 的先例）不涉及
  个人身份信息；引用的私有 IP 与示例密码均为占位值。
- 若后续从私有仓库重新导出（或源仓库再前进，例如 `90cf654` 之后的运行时加固），请重跑
  §7 命令并同步更新本文件；新提交需重新走隔离/脱敏流程。
- **R27/R28/R30 同步审计**：源 `30de8bf`/`74ee457`/`d587983`（及 `cc56846` GUI 二进制/文档
  元数据）的公开变更按文件核对后同步；R30 新增/修改文件逐个检查真实 SSID、主机路径、
  设备 IP、序列号/MAC、密钥形状、真实校验和与示例口令，结果见 §2.3/§3；`recon/`
  （含 `r30-fixes-report.md`、`full-code-review-20261217.md`）与 `artifacts/`、GUI 二进制
  均未发布。同步后全树敏感 grep 0 命中、静态检查通过。
- **已知限制**：公开仓库不含构建镜像与 `tools/nura/netrec-gui` 二进制，`selftest-host.sh`
  需要用户自己构建的镜像；`docs/` 历史笔记仍会提到 `recon/`/`artifacts/` 路径；R30 遗留
  P2-1（GUI `state=rebooting`/无 host C 单测，未改 GUI）、P2-7（`|` 转义需 GUI 对称解析）、
  `netrec_misc_dev` fallback 仅 4 MiB 校验、WPA3 未经真机 AP 验证（experimental）。

---

## 9. 2026-12-17 审阅修复记录（摘要）

The 2026-12-17 review follow-up (R22–R25) is recorded item by item (3 P0, 17 P1, 10 P2 —
fix and touched files) in [README.md §10](README.md#10-2026-12-17-review-fixes) and
[README.zh-CN.md §10](README.zh-CN.md#10-2026-12-17-审阅修复记录). Source-repo fixes
(R22 GUI/ctl, R23 runtime/build, R24 remote/flash, R25 docs/tools) were committed as
`90cf654`; the public repository carries the documentation/README fixes in three `docs:`
commits (`9472dfd`, `0d2feb4`, `08747f6`) and the code/script/test sync in the source-sync
commit **`7db0159`** (38 code files modified, 40 new tests/fixtures), the later R27/R28 sync
**`8e01c2b`** and R30 sync **`422291b`** (6 modified files + new fake `sync` fixture), and the
R29/R30 docs commit (HEAD). Current state: **190 files / 11 commits total**. After syncing,
§4 and §7 were re-run and updated.

审阅修复（R22–R25，2026-12-17）逐条记录见 [README.md §10](README.md#10-2026-12-17-review-fixes)
与 [README.zh-CN.md §10](README.zh-CN.md#10-2026-12-17-审阅修复记录)：覆盖 `netrec-review.md`
的 3 个 P0、17 个 P1、10 个 P2（修复内容 + 改动文件）。源仓库修复提交为 `90cf654`；
公开仓库的文档/README 修复在三个 `docs:` 提交（`9472dfd`、`0d2feb4`、`08747f6`），
代码/脚本/测试同步与 49/49 计数对齐在源码同步提交 **`7db0159`**（其后一个仅回填该 SHA 的跟进提交）；R27/R28 同步在 `8e01c2b`，R30 同步在 `422291b`，R29/R30 文档更新在 docs commit（HEAD）。
当前规模：**11 个 commit / 190 个文件**；§7 命令与敏感项 grep 已实跑通过。

R27/R28/R30 后续（2026-12-17）：源仓库 `30de8bf`（R27）、`74ee457`（R28）与
`d587983`/`cc56846`（R30）已同步至公开仓库 `8e01c2b`、`422291b` 及 R29/R30 docs 提交
（HEAD）；host 计数更新为 `test-wifi.sh` 33/33、`test-runtime.sh` 23/23，新增 fake `sync`
fixture；最新镜像（17,960,960 B，md5 `8d84dabb…`，内嵌 GUI `af1c4591…`）与真机验证结果
记录在 README/docs，镜像与二进制不发布。
