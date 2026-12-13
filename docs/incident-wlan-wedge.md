# 事故记录：hybrid recovery 实验把 Android WLAN 链弄挂（2026-12-12 夜 ~ 2026-12-13 凌晨）

> 严重级别：高（一度失去与手机的全部数据通道）；最终已恢复，未丢数据。
> 相关：`docs/modem-trigger.md`、`docs/modem-chain.md`、`docs/diagnosis-v6.md`

## 现象

1. 多次刷 hybrid recovery（stock 内核 + TWRP ramdisk）并反复 reboot 后，回到 Android：
   - Wi-Fi 开关能开、能扫描到 AP，但**点连接无反应 / 一直失败**；
   - 日志：`WifiStateMachine: CMD_START_CONNECT ... ` 后紧跟 `E WifiStateMachine: CMD_START_CONNECT but no requests and not connected, bailing`，`SCAN_RESULTS_EVENT ... known=0`。
2. 同时出现「按重启变成关机」：按重启后不重启，直接黑屏关机。
3. 期间 USB 不可用、无 SIM 卡，唯一远程通道（Wi-Fi adb）失效 → 一度完全失联。

## 根因链（实测日志）

1. recovery 实验会运行 stock 的 `rmt_storage` / `tftp_server` / `pm-service` 并 **open `/dev/subsys_modem` 触发 modem 上电**；随后直接 sysrq 重启（持有 fd 不释放）。
2. 下一次 Android 启动（本次日志）：modem ONLINE 后，**WLAN 固件（WLFW）ready 异常慢/传不上来**：
   - `tftp_server` 出现 hung task 警告（`CPU: ... Comm: tftp_server Tainted: G W O`）；
   - `wlan_hdd_state_ctrl_param_write` 每 20s 超时（46s/66s/86s），`wlan0` 迟迟不出现；
   - 最终（冷启动后）`icnss: QMI Server Connected: state 0x981` → `icnss: WLAN FW is ready: 0xd87` 在 **91 秒**才完成（正常 ~10-13 秒）。
3. 如果 Wi-Fi 开关/自动连接在 WLFW ready 之前触发，`WifiStateMachine` 内部连接状态机会进入不一致状态（连接请求被 `bailing` 丢弃），之后即使 Wi-Fi/扫描正常也无法连接。
4. 强杀 `system_server` 会让 MIUI 进入框架软重启循环（**禁止操作**）。

## 恢复步骤（已验证有效）

1. **长按电源 10–15 秒强制关机**，等 5 秒再开机（冷启动）；
2. 开机后 **保持 Wi-Fi 关闭 1–2 分钟**（等 WLAN 固件/`wlan0` 完全就绪，实测 ~91s）；
3. 再打开 Wi-Fi，等扫描列表，点一次目标网络 → 正常连接。

## 给后续 recovery 设计的硬性要求

1. 在 recovery 里操作 modem/WLAN 后，**重启前必须释放 `/dev/subsys_modem` 的 fd**（或 debugfs `put`），让 modem 干净下电；
2. 不要在 modem ONLINE 时直接 sysrq/硬重启；
3. recovery 自己的 `tftp_server` 若发生 hung task，下次 Android 启动会付出代价（WLFW 延迟/失败）→ 恢复失败时应尽量 **先释放资源再自动重启**，且重启后给 Android 留足 2 分钟再开 Wi-Fi；
4. **不要 kill system_server**（MIUI 框架会软重启循环）；
5. 救援通道优先级：Wi-Fi adb → 蓝牙网络共享 + Termux 轮询 HTTP 代理（见 `docs/rescue-channel.md`）→ TWRP 触屏操作。

## 附带确认

- `/persist/wlan_mac.bin` 与备份逐字节一致（MAC 已核对，不在公开文档中记录）→ 不是 persist/modemst 数据损坏；
- `misc` 分区 bootloader command 字段已确认为空（全 0）→ 不是 `boot-recovery` 残留。
