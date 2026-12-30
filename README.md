# GZ302EA-Linux-Ctrl

ASUS ROG Flow Z13 (GZ302EA) / Ryzen AI MAX+ 395 (Strix Halo) / Radeon 8060S (gfx1151) 的 Linux 开机性能、功耗与风扇控制。
零 Python 依赖，仅 `bash` + 基础 coreutils（`od`/`sleep`/`tr`）。

---

## ✅ 稳定性必读 — 真正根因与必需内核参数

**本机一切「开机 2–4 分钟后整机静默硬锁」的真正根因是 NVMe D3cold 唤醒失败**（不是 SMU 竞态）：
```
0000:c3:00.0: Unable to change power state from Dcold to D0, device inaccessible
Buffer I/O error on dev nvme0n1p5 ... Aborting journal ... EXT4-fs error
```
Samsung PM9C1a（DRAM-less NVMe，64 MiB HMB，D3 entry latency 10s）在 GPU/LLM 负载后的电源状态切换中进入 D3cold 且无法回到 D0，导致根分区 `nvme0n1p5` I/O error → JBD2 中止 → EXT4 只读 → 整机挂死。硬挂时 journal 来不及落盘，所以此前一直被误判为「journal 截断、无 pstore 的 SMU 竞态」。

**必需启动参数（缺一不可）**：在 `/boot/loader/entries/arch.conf` 中加入
```
nvme_core.default_ps_max_latency_us=0
```
实测单变量对照：仅 `ttp=1` 时，默认参数 `100000` 下 **2/2 崩溃（135s / 120s）**；改为 `0` 后 **完整 PASS（含 3 分钟空闲观察）**。

**最终验收（全参数 + 768K + 不降精度 + 不改 GTT）**：
```
nvme_core.default_ps_max_latency_us=0 + amdgpu.no_vpe_idle_pg=1（额外防护）
gttsize=59328 ttm.pages_limit=15187968, ppfeaturemask=0xfff7ffff cwsr_enable=0 gpu_recovery=1
platform_profile=performance(ttp=1), SPL=93/fPPT=97/sPPT=105/APU=97
CPU CO=-40, GPU CO=-10, Tctl=99°C, Windows 风扇曲线, governor/EPP=performance
→ FINAL VERDICT: PASS (585s)
  300k_cold=2690.0 / 500k_append=2359.7 / 600k_append=2194.1 / 300k_second_cold=2669.0 tok/s
```
相比保守基线（2184/1940/1807/2190 tok/s）**提升约 +23%**。该次验收时 CO 为 -40/-10；当前已按用户要求固化为 **CPU CO=-30 / GPU CO=-15**（其余参数不变）。

补充建议：根分区 NVMe 清理至 <80%；若未来仍出现 65s I/O error，检查外接 USB 盘 `/mnt/usb`（RTL9210B-CG）与线缆。AMD gfx1151 SMU 竞态（`drm/amd work_items/51712`）与 VPE 电源门控仍是存在的上游隐患，保留 `no_vpe_idle_pg=1` 补丁作为额外防护，但并非本机故障主因。完整证据链与 12 节分析见工作区 `395-SMU竞态-深度分析报告.md`。

---

## 生产配置（当前机器实际生效，已通过完整自动测试）

| 项目 | 值 | 路径 |
|---|---|---|
| `platform_profile` | `performance`（`ttp=1`） | `/sys/firmware/acpi/platform_profile` |
| `ryzen_smu` | 已加载，`gz302ea-ctrl.service` enabled + active | `/etc/modules-load.d/ryzen_smu.conf` |
| governor / EPP | `performance` | cpufreq |
| PPT | SPL=93 / fPPT=97 / sPPT=105 / APU=97 W（2026-12-30 固化） | `asus-wmi` A3/A0/C1/B0 + SMU MP1 |
| CPU CO / GPU CO | `-40` / `-10` | MP1 `0x4C` / RSMU `0x1F` |
| Tctl 温度墙 | `98 °C`（2026-12-30 固化；当日曾试 95/96，95 与固件默认重合致签名失明，96 亦在 ±1.5 容差内，最终落 98——门闸哨兵与 PPT 签名适配代码保留，98 下 TCTL 签名恢复判别力） | MP1 `0x19` |
| 风扇曲线 | Windows G-Helper 参数换算 | WMI `0x00110024/25`，CPU 39/49/58/65/73/82/90/103°C → 0/0/0/9/29/70/100/100%；GPU 39/49/59/66/75/83/90/100°C → 0/0/0/7/32/73/100/100%；`pwm_enable=1` |

必需内核启动参数（`/boot/loader/entries/arch*.conf`）：
`nvme_core.default_ps_max_latency_us=0 amdgpu.no_vpe_idle_pg=1 amdgpu.ppfeaturemask=0xfff7ffff amdgpu.cwsr_enable=0 amdgpu.gpu_recovery=1 amdgpu.gttsize=59328 ttm.pages_limit=15187968 vm.swappiness=1 vm.vfs_cache_pressure=50`

## 前置条件

- Arch Linux，内核带 `asus-wmi` / `asus_custom_fan_curve` / `ryzen_smu` 驱动
- `ryzen_smu` 模块开机自动加载（`/etc/modules-load.d/ryzen_smu.conf` 内容为 `ryzen_smu`）
- 内核升级后需为对应内核重新编译 `ryzen_smu.ko`（源码 `/usr/src/ryzen_smu`），否则服务会因 sysfs 缺失失败
- `systemd/retry.conf` 作为 drop-in 安装到 `/etc/systemd/system/gz302ea-ctrl.service.d/retry.conf`：开机早期 SMU/EC 尚未接受 PPT 写入时自动重试（15 秒间隔，最多 6 次 / 600 秒）

## 安装

```bash
git clone https://github.com/NineBomb/GZ302EA-Linux-Ctrl.git
cd GZ302EA-Linux-Ctrl
sudo sh install.sh
```

`install.sh` 会停用并清理旧服务，安装单一 `gz302ea-ctrl.service` 并立即生效；首次应用前自动备份出厂风扇曲线到 `/etc/gz302ea-ctrl.fan.backup`。

## 常用命令

```bash
sudo /usr/local/sbin/gz302ea-ctrl.sh status              # 只读总览
sudo /usr/local/sbin/gz302ea-ctrl.sh apply               # 按配置重新应用（不碰 ttp 与 WMI PPT）
sudo /usr/local/sbin/gz302ea-ctrl.sh apply --dry-run     # 只打印将执行的操作
sudo /usr/local/sbin/gz302ea-ctrl.sh smu gpu-co -22      # 单独调 GPU CO（限 -26..0）
sudo /usr/local/sbin/gz302ea-ctrl.sh smu cpu-co -40      # 单独调 CPU CO
sudo /usr/local/sbin/gz302ea-ctrl.sh smu fppt 97         # 单独调 fPPT（SPL 跟随）
sudo /usr/local/sbin/gz302ea-ctrl.sh smu sppt 105        # 单独调 sPPT
sudo /usr/local/sbin/gz302ea-ctrl.sh smu apu-ppt 97      # 单独调 APU slow
sudo /usr/local/sbin/gz302ea-ctrl.sh fan full            # 临时风扇全速（调试用）
sudo /usr/local/sbin/gz302ea-ctrl.sh fan restore         # 恢复出厂曲线
sudo /usr/local/sbin/gz302ea-ctrl.sh reset               # 恢复安全默认
sudo sh uninstall.sh                                     # 卸载并恢复
```

## 交互式菜单

```bash
sudo gz302ea-menu
```

仿 G-Helper 布局 + make menuconfig 操作方式，全键盘控制：
`↑↓` 选择 · `←→` 调值 · `Enter` 应用 · `F1~F5/Tab` 切页 · `A` 全部应用 · `S` 保存配置 · `F` 全速 · `R` 恢复出厂曲线 · `Q/Esc` 退出。

> ⚠️ 菜单「模式」页的 `profile` 子命令可手动切 `platform_profile`，**请仅在无 GPU 负载的调试场景使用，切勿设为 `performance` 后跑长 Prefill**。

配置文件：`/etc/gz302ea-ctrl.conf`（纯 shell 变量，可直接编辑）。
状态记录：`/var/lib/gz302ea-ctrl/state.conf`。日志：`/var/log/gz302ea-ctrl.log`。

## 标准接口层（gz302ea-sched）

常驻后端（C 静态单二进制 ~1.1MB），把上述全部能力转成标准 JSON 协议，
供上层程序（agent / 脚本 / 未来 Web）调用：

- **传输**：Unix socket `/run/gz302ea-sched/sock`，JSON lines 请求/响应
- **写入**全部复用 `gz302ea-ctrl.sh` 子命令（保留写后校验闭环）；**遥测直读 sysfs**
- **红线守卫**：GPU CO [-26,0] / CPU CO [-60,0] / Tctl [80,100] / PPT [5,150]；
  `gpu_busy_percent` 超过 `SCHED_BUSY_THRESHOLD`（默认 30）时拒绝改 CO 与含 CO 的整体操作（profile/apply/reset）
- **apply 逐项幂等**（2026-12-28 加固）：脚本 `apply` 先只读快照 GPU CO（0x20 运行态）/
  TCTL / PPT / APU 回读与 state 记录，**全部=目标则整组跳过 SMU 写**（开机重试、周期校验
  对稳态机器零写入）；任一项回默认则整组重写（含无读回的 CPU CO）。`set_tctl` 自带
  写→读回沉降循环（1s×10），容忍开机固件默认推送竞态，避免整单失败触发 systemd 重试、
  在 crucible 加载窗口重写 CO。**2026-12-30 适配**：固化墙 TCTL=95 与固件默认相同，
  沉降门闸读回恒真会假通过——目标≈95 时先以哨兵 99°C 跑门闸（非默认读回被受理=窗口
  已过）再落真实值，堵住 boot@05:57 吞写失败模式的复发通道
- **回默认告警（2026-12-29 双签名去噪；2026-12-30 PPT 签名适配）**：daemon 每 60s 对比
  0x20 运行态与 state.conf 期望，遥测输出 `revert_suspect`；签名一 = TCTL≈默认 95
  交叉验证，但固化墙=95 后该签名恒真失效，判别落到**签名二 = PPT 偏离档位期望 >3W**
  （真回默认是成组事件 PPT 同动；power-gating 只让 0x20 瞬时读 0 而 PM table 不动，
  12-29 单签名自愈 ×4 实证）。签名成立才 WARNING，无签名先记 INFO，连续两心跳持续
  才升级。开机默认推送 / amdgpu fault 的伴生信号——是告警不是自动回写对象
- **vm.* 看门狗**（2026-12-29 起 vm.* 命名空间本仓独管，引擎处理会签）：每心跳对照
  `vm/98-perf-tuning.conf` 准绳（现读文件，改值即生效），偏离即 journald WARNING
  「vm-drift:」（引擎处理按关键字订阅），恢复即解除；与 `vm-boot-snapshot.service`
  （开机瞬间定格运行值+cmdline 声明）配合分辨「boot 即默认 vs boot 后被写」——
  swappiness/vfs 静默漂移事故的监护闭环
- **配置独立** `/etc/gz302ea-sched.conf`（勿与 ctrl.conf 混用——菜单保存会整文件重写吃掉未知键）
- **单写者**：暂不加锁；人工脚本/TUI 与 daemon last-writer-wins（两路都带写后校验，最终收敛）
- TUI 菜单冻结原样（source+函数调用契约不变）；`gz302ea-ctl` 是唯一新前端

```bash
gz302ea-ctl status                     # 只读遥测
gz302ea-ctl profile balanced           # 整套切档（带载拒绝）
gz302ea-ctl set gpu-co -20             # 单项调整（响应含 SMU 读回）
gz302ea-ctl --dry-run apply            # 演练（--dry-run 放命令前）
gz302ea-ctl raw '{"cmd":"status"}'     # 脚本/agent 直连
```

`install.sh` 在有 gcc 时自动编译安装（静态优先，失败回退动态）；服务
`gz302ea-sched.service`（`After=gz302ea-ctrl.service`、`Restart=on-failure`）。
完整协议、命令表与配置参考：**`docs/api.md`**。

## 重要注意

1. **GPU CO 硬钳制 `-26..0`**：满频 2900 MHz 下 -27 会导致运算出错黑屏/死机。
2. **禁止在 GPU 满载时改 CO**：服务在开机早期 GPU 空闲时执行。
3. **温度读取**：CPU 真温度 `k10temp/temp1_input`（Tctl），`amdgpu/temp1_input` 是 GPU 温度。
4. **风扇延迟生效**：曲线写入后 EC 约 30 秒才完全响应，低温有强制停转下限。
5. `ryzen_smu` 对未知命令也可能返回 `0x01`，关键写入均做「写入 + PM table 读回」校验。

详细命令与偏移见 `docs/smu-reference.md`；分组 A/B 测试脚本见 `ab-group.sh` / `ab-group.service`。
