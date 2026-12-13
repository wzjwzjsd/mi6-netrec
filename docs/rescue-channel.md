# 救援通道：Wi-Fi 失联后如何重新拿到 root shell（实测可用）

> 用途：Mi6 的 USB 完全不可用；当 Wi-Fi adb 挂掉、又需要 root 修系统时，用这套通道。
> 前置：另一台 Android 手机（本项目用一加 13 / PJZ110）开**蓝牙网络共享**给 Mi6；或 Mi6 有任意可用 IP 网络。

## 通道结构（2026-12-12 夜实测跑通）

```
Mi6(Termux, untrusted_app)
  └─ curl 轮询 http://HOST:8000/file/cmd.txt     # 主机 HTTP 服务
  └─ sh -c 执行命令，结果 POST /upload/out.txt
  └─ 需要 root 时：./expl 0 "<cmd>"（CVE-2019-2215 临时 root，从主机 HTTP 下发）
```

- 主机服务：`tools/rescue-http.py`（python stdlib，监听 0.0.0.0:8000；`/fix.sh`、`/file/<name>`、`/upload/<name>`）。
- Mi6 侧代理：`artifacts/rescue/a`（shell 版，curl 轮询）或 `artifacts/rescue/agent.py`（python 版）。
- root：`artifacts/rescue/exploit1`（CVE-2019-2215，16,744 B，md5 `8242372ecfd43970ff274a9a56b428d4`；在 Termux 私有目录执行，不用 adb）。
- 启动方式（Termux 一行）：`curl -s HOST:8000/a -o a; sh a`（把 `HOST` 换成运行 `tools/rescue-http.py` 的主机名或 IP）。

## 蓝牙网络共享（Mi6 Wi-Fi 坏时的唯一 IP 通道；实测）

1. 一加 13：蓝牙打开 + **蓝牙网络共享**打开（`dumpsys tethering` 显示 `bt-pan - TetheredState`，对端 `bt-pan = 192.168.44.1`）；
2. Mi6：蓝牙配对一加 13 → 已配对设备里开「互联网访问」→ 拿到 `192.168.44.4`；
3. Mi6 走一加 13 NAT 上网，可访问主机 `192.168.2.10:8000`（一加 13 与主机同一 Wi-Fi）。

## 注意

- HTTP 服务无鉴权，仅临时开、用完 `job_kill`；
- Termux 里跑的代理会随 App/系统重启消失，需要重新一行命令拉起；
- 特权命令用 `./expl 0 "<cmd>"`，命令里用绝对路径（`/system/bin/toybox` 等），因为 kernel-root 环境下 PATH 不完整；
- 不要在 root 命令末尾顺手 `echo 1 > /sys/fs/selinux/enforce`（会把当前 shell 打断），要恢复 enforcing 请单独一条命令。
