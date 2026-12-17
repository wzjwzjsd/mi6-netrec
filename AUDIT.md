# AUDIT — R20 公开导出审计（sanitized snapshot）

> 对象：`mi6-netrec` 公开仓库快照。截至 2026-12-17 审阅修复前，共 **3 个 commit / 145 个文件**：
> initial `2849c68` = 源仓库 `bb7aa6e`（R18）；第二个 commit `2318c55` = 源仓库 `af3a85a`
> （R19：SSH 每次启动随机 6 位登录码 + 并行会话 + `ssh-parallel.sh`）；第三个 commit `0176249` =
> 双语 README（英文默认 + 中文译文）与 `DESCRIPTION.txt`。**2026-12-17 审阅修复**（R22–R25）作为后续
> 提交追加，commit 与文件数会继续变化——以 §7 的实时命令为准；逐条修复清单见 [README §10](README.md#10-2026-12-17-review-fixes)。
> 方式：`git archive` 只读导出 → 移除/脱敏 → `git init` + 三次 commit（无旧历史）。
> 本文件记录：移除清单、R19 增量脱敏、敏感项清理与复查命令、当前规模、构建前置、保留项判断、审阅修复核对入口。

## English summary

Sanitized public snapshot of the Mi 6 network-recovery project, delivered as three commits
(R18 initial `2849c68`, R19 increment `2318c55` with the per-boot 6-digit SSH login code +
parallel sessions, and `0176249` adding the bilingual README + `DESCRIPTION.txt`), followed
by the 2026-12-17 review-fix commit(s) recorded in [README §10](README.md#10-2026-12-17-review-fixes).
Commit and file counts in §1/§4 are current as of the latest check and grow with the
review-fix commits; use the live commands in §7. The export was produced with `git archive`, then all internal
evidence notes
(`recon/`), large artifacts (`artifacts/`, images, logs, backups), binaries
(`tools/nura/netrec-gui*`), internal GitHub/SSH setup docs, the internal project plan,
device-unique identifiers (serial/MAC/SSIDs/host paths/key fingerprints), restore
checksums and default credentials were removed or replaced; R19 files were sanitized with
the same rules (old fixed password hash not published, example code `123456` replaced,
fake key fixture de-shaped). Verification commands and their results are listed in §3–§4. The repository is source-only: no recovery images,
no device dumps, no third-party binaries; build inputs (Nura/pmOS APKs, Alpine packages,
LVGL/fonts/sysroot) must be fetched by the user. License: MIT (generated font data retains
upstream OFL-1.1 / Apache-2.0 notices).

The README is bilingual: `README.md` is English (default) and `README.zh-CN.md` is the Chinese
translation.

## 1. 快照来源与边界

| 项 | 值 |
|---|---|
| 源仓库 | `mi6_netrec`（私有开发仓库）；R18 = `bb7aa6e`，R19 = `af3a85a` |
| 导出命令 | 第一次 `git archive bb7aa6e`；R19 增量 = `git diff bb7aa6e af3a85a` 应用到已脱敏树 + 新文件按同一规则脱敏 |
| 含入范围 | R18 HEAD 内源码/脚本/文档/GUI 字体生成数据（156 个文件中的可公开部分）；R19 的 10 个新增/修改文件；双语 README 与 `DESCRIPTION.txt`（2 个新文件） |
| 不含 | `recon/` 证据簿（含 R19 的 `recon/r19-ssh-notes.md`）、`artifacts/` 产物、任何设备镜像/备份/日志/密钥、`docs/plan.md`、`docs/github-ssh-setup.md`、`tools/github/**` |
| 历史 | 新仓库 3 个 commit（initial + R19 增量 + 双语 README），作者 `mi6-netrec <noreply@example.com>`（中性名，与原仓库 `fri` 无关）；2026-12-17 审阅修复提交（docs 提交 + lead 的源码同步提交）在其后追加 |
| 源仓库后续变动 | R19 提交 `af3a85a` 已作为第二个 commit 纳入；此后源仓库新增的 R22–R25 审阅修复（GUI/运行时/远程/文档）由 lead 统一同步进本仓库 |

### 1.1 commit 的组成

| commit | 内容 | 文件数 |
|---|---|---|
| initial `2849c68` | 源仓库 `bb7aa6e`（R18）sanitized 导出 | 138 |
| R19 增量（第二个 commit `2318c55`） | 源仓库 `af3a85a`：5 个新文件 + 5 个修改文件，脱敏后叠加 | +5 → 143 |
| 双语 README（第三个 commit `0176249`） | 英文默认 `README.md` 重写 + 新增 `README.zh-CN.md`、`DESCRIPTION.txt` + `AUDIT.md` 补双语说明 | +2 → 145 |

> 2026-12-17 审阅修复：docs/README 修复由 R25 提交（不增删文件）；代码/脚本同步由 lead 统一提交（可能新增测试 fixture，文件数随之增加）。同步后请重跑 §7 重新计数。

R19 修改的 5 个文件（`tools/build-nura-recovery.sh`、`tools/nura/init`、`tools/nura/netrec-net.sh`、
`tools/nura/gui-netrec-ctl.sh`、`gui/scripts/netrec-ctl.sh`）只含 `netrec-ssh.sh` 安装/挂钩与
`SSH_CODE=` 状态行，diff 上下文未触及 initial 的脱敏行，直接 `git apply` 后复查通过。


## 2. 移除清单（相对 HEAD 导出）

| 路径 | 数量/大小 | 原因 |
|---|---|---|
| `recon/**` | 20 文件 / ~340 KB | 内部侦察证据簿：含真实设备 IP/MAC/序列号、主机路径、SSH 公钥指纹、刷机日志等 |
| `artifacts/**` | 未进入 archive（源仓库根 `.gitignore` 已排除；工作区 1.5 GB） | recovery 镜像成品、GUI 截图、boot/dmesg 日志、探测结果、备份相关、`*.img` |
| `tools/nura/netrec-gui` | 约 2.02 MB（R22 后 2,022,496 B） | aarch64 二进制（GUI 静态可执行文件），改由 `gui/` 源码 + 构建脚本产出 |
| `tools/nura/netrec-gui-host` | HEAD 中不存在 | host 版重构产物，同属构建输出 |
| `tools/github/**` | 12.9 KB | 含本机路径/密钥路径的 GitHub 推送脚本 |
| `docs/github-ssh-setup.md` | 23 KB | 含本机 SSH 配置、公钥指纹、GitHub 账号信息与 authenticated push 细节 |
| `docs/plan.md` | 9.4 KB | 内部项目计划/任务板：含内部任务 ID、本地仓库路径、凭据吊销说明 |
| `gui/vendor/**`、`gui/bin/**`、`gui/build/**`、`gui/tools/*.tar.*` | 未进入 archive（`.gitignore` 排除） | 第三方源码/工具链/构建产物（约 57 MB，可由 `fetch-vendor.sh` 重建） |
| `tools/out/**`、`*.img`、`*.log`、`*.ko*`、`*.bin`、`*.gz`、`*.zip`、`*.tar.*`、`*.b64` 等 | 0 个 | archive 内本来没有；导出后复查确认 0 |
| 密钥/凭据类：`.pub`、私钥、`authorized_keys`、`known_hosts*`、`*.psk`、PAT/token | 0 个文件 | 磁盘上无实体密钥文件；文字引用改为通用占位/说明 |
| 备份/分区表/dump | 0 个 | 仅保留代码/文档，无备份镜像与分区表数据 |

### 2.1 R19 增量文件与脱敏

| 文件 | 类型 | 脱敏处理 |
|---|---|---|
| `docs/ssh-auth.md` | 新增 | 主机路径→`$HOME/...`；旧固定密码引用→`changeme`；示例 6 位码 `123456`→`314159`；`~/.ssh/id_ed25519_phone`→`~/.ssh/id_ed25519`；设备 IP 末段改为 `.100`；旧固定 shadow hash 改为文字占位 |
| `tools/nura/netrec-ssh.sh` | 新增 | 历史固定密码注释→`changeme`；无主机路径/密钥/真实码 |
| `tools/nura/tests/test-ssh.sh` | 新增 | 主机路径→`$HOME/mi6-src`；旧固定 shadow hash→占位；fixture 6 位码/`123456`→`314159`；假公钥 fixture 去掉 key 形状；R20 时 17/17 通过；R25 起依赖缺失的用例记 `SKIP`、不计 PASS（有 busybox+openssl 时 17/17，无 qemu 时 16 PASS + 1 SKIP） |
| `tools/remote/ssh-parallel.sh` | 新增 | `~/.ssh/id_ed25519_phone`→`~/.ssh/id_ed25519`；默认 recovery IP 保留示例 `.240`；无密钥/PAT |
| `tools/remote/test-ssh-parallel.sh` | 新增 | 无主机路径/真实密钥；假密码常量仅测试用；测试仍 13/13 通过 |
| `tools/build-nura-recovery.sh` | 修改 | 仅新增 `netrec-ssh.sh` 安装/校验行；原有脱敏（`$HOME/mi6-src`、`changeme`、`MyRouter-*`）保留 |
| `tools/nura/init`、`tools/nura/netrec-net.sh` | 修改 | 仅新增 R19 启动挂钩（source/调用 `netrec-ssh.sh`），无敏感内容 |
| `gui/scripts/netrec-ctl.sh`、`tools/nura/gui-netrec-ctl.sh` | 修改 | 仅新增 `ssh_code_read()` 与 `SSH_CODE=` 状态行，无敏感内容 |

> R19 同时新增 `recon/r19-ssh-notes.md`（内部证据簿，含真机码/环境记录），按 `recon/**` 规则**未导出**。


## 3. 敏感项清理映射（逐类）

| 类别 | 原值/模式 | 处理后 |
|---|---|---|
| 设备序列号 | `3B15AU02…`（另一台手机） | HEAD 中不存在；复查 0 命中 |
| 手机 Wi-Fi MAC | `ec:d0:9f:…`、`da:c2:e3:…`、`ecd09fb…` | 删除（`<device-mac>`/`<redacted>` 或整行移除） |
| 手机 IP（Android Wi-Fi adb） | `192.168.2.18x` | `192.168.2.100`（示例值） |
| 主机 IP / 网关 | `192.168.2.12x` | `192.168.2.10`（示例值）；网关 `192.168.2.1` 保留为示例 |
| recovery 静态 IP | `192.168.2.240` | **保留为示例值**（文档明示为可改配置，见 §6） |
| GUI mock 示例 IP | `192.168.2.13x` | `192.168.2.50`（示例值） |
| 真实 SSID | `ImmortalWrt-<band>`（真实 SSID） | `MyRouter-2.4G` / `MyRouter-5G`（示例值；路由器固件平台名 ImmortalWrt 作为通用开源固件名保留） |
| 本机绝对路径 | `/home/fri/shouji/...`、`/run/media/fri/...`、`~/shouji/...` | `$HOME/...` 或相对路径；Python 工具改为 `os.path.expanduser('~/...')` / 环境变量 |
| 主机名 | `arch`（主机名 + `arch:8000`） | 通用 `HOST` / 示例 IP |
| SSH 公钥指纹 | `SHA256:ZMKh…` | 删除（不保留指纹） |
| SSH 私钥/公钥文件 | `~/.ssh/id_ed25519_*` | 通用 `~/.ssh/id_ed25519(.pub)` 路径引用；无密钥文件内容 |
| recovery 兜底密码 | `net…`（构建写死） | `changeme`（文档/脚本默认值统一替换，提示构建时自设）；R23 起构建期不再写固定密码（`/etc/shadow` 为 `root:*`，启动时写随机码 hash） |
| GUI 测试用示例 PSK | `12345678` | `changeme` |
| 示例 6 位登录码 | `123456`（文档/测试示例） | `314159`（明确的示例值；R19 实际码每次启动随机生成） |
| R13 旧固定 shadow hash | `$6$nura13$qX26…`（旧默认口令的 hash） | 删除/替换为占位，不发布任何口令 hash |
| 测试用假公钥 | `ssh-ed25519 AAAAC3…test@host` | 替换为普通占位字符串（不出现 key 形状） |
| 设备备份校验和 | stock recovery `8679a2…`、boot `b8129c…`、镜像 md5 等 | stock recovery 校验和替换为 `<stock-recovery-md5>` 等占位；TWRP 官方镜像校验和保留（公开可下载）；其余为公开 ROM/构建产物校验和（见 §6） |
| 设备唯一材料 | IMEI/MEID、手机号、ADB serial | HEAD 中不存在；复查 0 命中 |

## 4. 最终规模与文件类型

- 文件数：**145**（`git ls-files | wc -l`；initial 138 + R19 新增 5 + 双语 README/`DESCRIPTION.txt` 新增 2；截至 2026-12-17 审阅修复前；R25 docs 提交不增删文件，源码同步后随新增测试 fixture 增加）
- commit 数：**3**（审阅修复前；R20 initial + R19 增量 + 双语 README）→ **6**（R25 三个 docs 提交后，文件数仍 145）；lead 的源码同步提交后递增，以实际 `git log` 为准
- 体积：**工作树约 7.7 MB**（`du -sh --exclude=.git`；含 `.git` 对象约 10.5 MB；其中 `gui/src/font/*.c` 生成的字体 C 数组约 5.5 MB，R22 字体扩容后约 5.8 MB）
- 文件类型：全部为文本（shell/C/Python/Markdown/Makefile/JSON/TSV 等）；
  **0 个 ELF/二进制/图片/压缩包**，**0 个镜像/备份/日志/内核模块**。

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
  校验和、本地产出镜像 md5 等属于公开固件或构建产物标识，不含设备唯一数据；
  涉及设备备份的 recovery 校验和已替换为占位符。
- **CVE 引用**：文档提及 CVE-2019-2215 等公开漏洞用于自有设备调试与合规研究；
  **不包含** exploit 源码/二进制（`artifacts/rescue/exploit1` 等未发布）。
- **`docs/` 内部引用**：docs 是 R1–R19 工程笔记，仍会引用 `recon/` 证据簿与本地
  `artifacts/` 产物；这些材料不发布，README 已说明。保留历史引用便于溯源。
- **字体数据**：`gui/src/font/*.c` 为 `lv_font_conv` 从 Noto Sans CJK（OFL-1.1）与
  Material Icons（Apache-2.0）生成的 C 数组，随源码提交以保证 GUI 可构建；
  许可证说明见 `gui/src/font/README.md` 与 `LICENSE`。
- **许可证**：项目原创部分 MIT；第三方构建时组件各自遵循上游许可证（不随仓库分发）。

## 7. 一键复查（在仓库根目录执行）

```sh
# 0) commit 数、作者、文件清单（含 2026-12-17 审阅修复后请以实际为准）
git log --oneline | wc -l          # R20 + 双语 README 后为 3；R25 docs 提交后为 6；源码同步后更多
git log --format='%h %an <%ae> %s' # 作者均为 mi6-netrec <noreply@example.com>
git ls-files | wc -l               # R20 + 双语 README 为 145；审阅修复若新增测试/fixture 会增加
du -sh --exclude=.git .            # 工作树 ~7.7M（含 .git 约 10.5M）

# 1) 无二进制/镜像/备份/日志/压缩包
find . -type f -not -path './.git/*' -exec file --brief --mime {} \; | grep -v '^text/' | wc -l   # 0
find . -type f -not -path './.git/*' \( -name '*.img' -o -name '*.log' -o -name '*.ko*' -o -name '*.bin' \
      -o -name '*.mbn' -o -name '*.mdt' -o -name '*.tar.*' -o -name '*.zip' \
      -o -name '*.gz' -o -name '*.xz' -o -name '*.pub' -o -name 'authorized_keys' \
      -o -name 'known_hosts*' \) | wc -l                                          # 0

# 2) 设备/主机唯一标识与凭据（全部期望 0；命令排除 AUDIT.md 自身与 .git 目录）
grep -rInE --exclude=AUDIT.md --exclude-dir=.git '3B15AU02BWU00000|ec:d0:9f:bb:58:97|da:c2:e3:88:c3:7c|ecd09fbb5897' .
grep -rInE --exclude=AUDIT.md --exclude-dir=.git '/home/fri|/run/media/fri|/Users/|C:\\\\Users' .
grep -rInE --exclude=AUDIT.md --exclude-dir=.git 'ImmortalWrt-2\.4G|ImmortalWrt-5G' .
grep -rInE --exclude=AUDIT.md --exclude-dir=.git 'ssh-ed25519|BEGIN (OPENSSH|RSA) PRIVATE KEY|ghp_|github_pat_|api[_-]?key' .
grep -rInE --exclude=AUDIT.md --exclude-dir=.git '8679a275645c|5e394edb17a2|93a1efaf7b2d|e0b1955b3bc2|IMEI|MEID' .
grep -rInE --exclude=AUDIT.md --exclude-dir=.git 'id_ed25519_phone|SHA256:ZMKh|password .?netrec|密码 .?netrec|arch:8000|nura13 netrec' .
grep -rInE --exclude=AUDIT.md --exclude-dir=.git '192\.168\.2\.(183|137|121)\b' .
# 独立 6 位数字口令“123456”按数字边界匹配（排除 0123456789… 之类的假 hash 子串）
grep -rInE --exclude=AUDIT.md --exclude-dir=.git '(^|[^0-9])123456([^0-9]|$)' .   # 0

# 3) R19 主机单测（不连手机、不碰真实 /etc）
sh tools/nura/tests/test-ssh.sh          # 期望 17 passed, 0 skipped, 0 failed
                                         # （缺 qemu/busybox 时 16 passed, 1 skipped；SKIP 不计 PASS，仅 FAIL 才非零退出）
bash tools/remote/test-ssh-parallel.sh   # 期望 13 passed, 0 failed
# 语法：sh -n / bash -n 全部 R19 脚本与修改文件

# 4) 撤销/未跟踪文件（干净仓库）
git status --short                 # 期望空
```

## 8. 判定与残余风险

- 本快照按「公开可上传」标准处理；仍建议上传前由用户复核 GitHub 账号/仓库名与
  LICENSE 署名是否符合预期。
- **R19 增量审计**：旧固定口令 hash 不发布（测试 fixture 改占位）；文档/测试中的示例
  6 位码改为 `314159`；测试假公钥去掉 key 形状；主机路径与私钥路径按 initial 规则替换。
  R19 的 6 位码本身是运行时随机生成、仅本次启动有效，仓库中不存在真实码。
- `docs/` 中保留的公开资料引用（上游项目链接、社区 issue、按机型/SoC 的先例）不涉及
  个人身份信息；引用的私有 IP 与示例密码均为占位值。
- 若后续从私有仓库重新导出（或源仓库再前进），请重跑 §7 命令并同步更新本文件；
  R19 提交 `af3a85a` 之后如有新提交，需重新走隔离/脱敏流程。
- **2026-12-17 审阅修复**：逐条清单（P0/P1/P2 + 修复 + 文件）见 [README.md §10](README.md#10-2026-12-17-review-fixes)
  与 [README.zh-CN.md §10](README.zh-CN.md#10-2026-12-17-审阅修复记录)。docs/README 修复在本次文档提交；
  代码/脚本修复由 R22–R24 在私有源仓库完成后由 lead 统一同步；同步后按 §7 重新核对 commit/文件数并更新 §4。

---

## 9. 2026-12-17 审阅修复记录（摘要）

The 2026-12-17 review follow-up (R22–R25) is recorded item by item (3 P0, 17 P1, 10 P2 —
fix and touched files) in [README.md §10](README.md#10-2026-12-17-review-fixes) and
[README.zh-CN.md §10](README.zh-CN.md#10-2026-12-17-审阅修复记录). Documentation/README
fixes are in this docs commit; code/script fixes are synced by the lead's review-fix
commit. **Review-fix commit: `<to be filled by lead>`.** After syncing, re-run §7 and
update §4 if the file count changed.

审阅修复（R22–R25，2026-12-17）逐条记录见 [README.md §10](README.md#10-2026-12-17-review-fixes)
与 [README.zh-CN.md §10](README.zh-CN.md#10-2026-12-17-审阅修复记录)：覆盖 `netrec-review.md`
的 3 个 P0、17 个 P1、10 个 P2（修复内容 + 改动文件）；docs/README 修复在本次文档提交，
代码/脚本修复由 lead 的同步提交带入本仓库。**审阅修复 commit：`<由 lead 填写>`。**
同步后请重跑 §7 命令，若文件数变化请同步更新 §4。
