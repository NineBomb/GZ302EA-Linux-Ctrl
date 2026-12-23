# 部署与验收记录

## 2026-12-23 首次部署

- 仓库：`https://github.com/NineBomb/GZ302EA-Linux-Ctrl`（main `86097c2`）
- 目标机：GZ302EA / Ryzen AI MAX+ 395，Arch Linux `7.3.9-arch1-1`
- 目标机已安装 `git 2.56.1`，克隆于 `/home/llmuser/GZ302EA-Linux-Ctrl`，与 `origin/main` 同步

### 安装动作
- `install.sh` 停用并禁用 `asus-performance-mode.service`、`asus-fan-curve.service`、`asus-uv.service`
- 安装 `/usr/local/sbin/gz302ea-ctrl.py`、`/etc/gz302ea-ctrl.conf`、`/etc/systemd/system/gz302ea-ctrl.service`
- `gz302ea-ctrl.service`：`enabled` + `active`，`After=systemd-modules-load.service sysinit.target`，`Before=multi-user.target`，启动前等待 `ryzen_smu` sysfs 就绪
- 出厂风扇曲线自动备份到 `/etc/gz302ea-ctrl.fan.backup`
- 未重启机器（llama-server 正在提供 LLM 服务，避免干扰），通过 `systemctl restart gz302ea-ctrl.service` 验证服务启动路径

### 验收读数（`gz302ea-ctrl.py status`）

```
platform_profile : performance  (ttp=1)
governor / EPP   : performance / performance
PPT (PM table)   : limit SPL=140.0W fPPT=140.0W sPPT=140.0W
Tctl (PM table)  : 99.0°C
GPU CO           : -20  (arg=0xFFEC)
pwm_enable       : pwm1=1 pwm2=1
风扇曲线 CPU     : 39/49/58/65/73/82/90/103°C → 0/0/0/23/74/178/255/255
风扇曲线 GPU     : 39/49/59/66/75/83/90/100°C → 0/0/0/18/82/186/255/255
```

### 部署中发现并修复的问题
1. PPT 写入后 PM table 更新有约 1 秒延迟 → 改为轮询最多 6 秒校验。
2. MP1 sysfs 节点名误写为 `mp1_cmd` → 修正为 `mp1_smu_cmd`。
3. `ppt_*` sysfs 开机读回占位值 `5`，写入后读回最后设定值；以 PM table 为准，已同步修正文档措辞。
4. `install.sh` 用 `systemctl enable --now` 对已运行服务不会重新应用 → 改为 `systemctl restart`。
5. `ppt_apu_sppt` sysfs 硬上限 130W（140W 返回 EINVAL）→ 改用 SMU MP1 `0x23`（mW）直写，PM table `0x018` 校验 140.0W。

## 2026-12-23 参数调整与旧服务清理（commit `45f889d`）

- `cpu_co`: `-44` → **`-55`**
- `apu_ppt_watts`: 新增 **140W**（MP1 `0x23` → `140000` mW，PM table `0x018` = 140.0W）
- 其余参数不变（SPL/fPPT/sPPT 140W、GPU CO -20、Tctl 99°C、performance 档、Windows 风扇曲线）
- 清理旧服务与脚本（先备份到 `/root/gz302ea-ctrl-legacy-backup`）：
  `asus-performance-mode.service`、`asus-fan-curve.service`、`asus-uv.service`、`cpufreq-performance.service`、
  `/usr/local/sbin/asus-fan-curve.sh`、`/usr/local/sbin/asus-uv.py`、`/usr/local/sbin/gh_uv.py`、`/etc/asus-fan-curve.backup`
- 注：清理 `cpufreq-performance.service` 时其 `ExecStop` 会把 governor/EPP 写回 `powersave/balance_performance`，
  因此 `install.sh` 必须在新旧服务切换后 `restart gz302ea-ctrl.service` 重新应用 performance。

## 2026-12-23 永久固化 CO 参数

- `cpu_co`: `-55` → **`-40`**（永久写入 `config.conf` 与 `/etc/gz302ea-ctrl.conf`）
- `gpu_co`: `-20` → **`-10`**（永久写入 `config.conf` 与 `/etc/gz302ea-ctrl.conf`）
- 其余参数不变（performance、PPT/APU 140W、Tctl 99°C、风扇曲线）
- `status` 改为显示 GPU CO 实际读回值与 CPU CO 最近写入记录（`/var/lib/gz302ea-ctrl/state.json`），便于后续继续调参核实

## 2026-12-23 迁移为零依赖 Bash 版

- 主程序由 `gz302ea-ctrl.py` 替换为 `gz302ea-ctrl.sh`，仅依赖 `bash` + coreutils（`od` / `sleep` / `tr`）
- SMU 参数与命令字节用 bash 内建 `printf %b` 生成小端二进制；PM table float32 通过 `od` 读取原始 uint32 后在 bash 64 位整数运算中解码为毫单位（毫瓦/毫摄氏度）
- 配置文件由 JSON 改为纯 shell 变量（`KEY=VALUE`），`source` 加载，无需 Python json 模块
- 状态记录改为 `/var/lib/gz302ea-ctrl/state.conf`；`install.sh` 自动清理旧 `.py`、旧 `state.json` 与 `__pycache__`
- 参数与行为不变：performance、PPT/APU 140W、CPU CO -40、GPU CO -10、Tctl 99°C、Windows 风扇曲线

## 2026-12-23 交互式 TUI 菜单

- 新增 `gz302ea-menu.sh`（安装为 `/usr/local/sbin/gz302ea-menu`），布局仿 G-Helper、操作仿 make menuconfig，零 Python 依赖
- 五个页面：模式（三档预设切换与保存）、CPU（CO / Tctl / 调度器）、GPU（CO + 实时电压频率温度）、功耗（SPL/sPPT/fPPT / APU slow）、风扇（CPU/GPU 各 8 点曲线编辑、全速、恢复）
- 键盘：↑↓选择、←→调整、Enter 应用、F1-F5/Tab 切页、A 全部应用、S 保存配置、F 全速、R 恢复、Q/Esc 退出
- 配置文件扩展为三档预设（`PERF_*` / `BAL_*` / `QUIET_*`），性能档默认值与当前固化参数完全一致；`gz302ea-ctrl.sh` 按 `MODE` 自动解析对应档位，兼容旧扁平配置
- 本地已通过 `bash -n` 与全五页键盘模拟渲染测试

## 2026-12-23 LTS 内核切换后重新部署

- 对端内核由 `7.3.9-arch1-1` 切换为 `6.18.70-1-lts`，`ryzen_smu` 模块未适配新内核，`/sys/kernel/ryzen_smu_drv/` 缺失导致服务失败
- 处理：`pacman -S --noconfirm --needed linux-lts-headers`，克隆 `https://github.com/amkillam/ryzen_smu.git`（0.1.7）到 `/usr/src/ryzen_smu`，`make` 后安装 `ryzen_smu.ko` 到 `/usr/lib/modules/6.18.70-1-lts/extra/`，`depmod -a && modprobe ryzen_smu`
- 运行 `install.sh` 重新部署单档（performance）并永久固化：`MODE=performance`、`GPU_CO=-10`、`CPU_CO=-40`、PPT/APU 140W、Tctl 99°C、Windows 风扇曲线；清理旧 Python 版 `.py`
- 实测读回：PM table SPL/fPPT/sPPT/APU 均 140.0W、Tctl 99.0°C、GPU CO -10（SMU 0x20）、CPU CO -40、`pwm_enable=1`、菜单 `gz302ea-menu` 正常启动
- 后续内核升级需重复模块重建步骤，或在 `/etc/modules-load.d/ryzen_smu.conf` 基础上配合 DKMS

## 2026-12-23 独立功耗墙与新固化参数

- `set_ppt` 支持 SPL / fPPT / sPPT 三项独立设定与校验（配置键 `*_SPL_WATTS` / `*_FPPT_WATTS` / `*_SPPT_WATTS`，旧单值 `*_PPT_WATTS` 仍兼容 JSON 旧配置）
- 性能档永久固化：`SPL=97W`、`fPPT=105W`、`sPPT=110W`、`APU=140W`、`CPU CO=-30`、`GPU CO=-10`、`Tctl=99°C`；菜单功耗页相应拆为 4 个独立可调行
- 部署后实机读回：PM table `0x000/0x008/0x010/0x018` = 105/105/110/140W，GPU CO -10，CPU CO -30
- **DSDT 逆向结论（纠正早先「固件锁定」误判）**：
  - G-Helper `SetPower()` 走 `\\.\ATKACPI` IOCTL `0x0022240C`，依次写 `A3(0x001200A3)=SPL`、`A0(0x001200A0)=sPPT`、`C1(0x001200C1)=fPPT`；Linux `asus-wmi` 的 `ppt_pl1_spl`/`ppt_pl2_sppt`/`ppt_fppt` 映射到完全相同的 DEVID，并调用同一 WMI DEVS 方法
  - DSDT `_SB.ATKD.WMNB` 中：`A0` → `WEBC(0x28,1,IIA1)`；`C1` → `WEBC(0x2D,1,IIA1)`；`A3` → `SSZE=7; MSID=0x2E; DECI=IIA1*1000; ALIB(0x0C,DPTI)` → SSDT1 `A032` → `A018(0x4A, ...)` → **MP1 mailbox (0x03B10928/78/98) 命令 `0x4A`，参数 mW**
  - 单独写 `ppt_fppt` 会经 EC 连带把 SPL 拉到 fPPT，必须按 DSDT 在 C1 之后补发 **MP1 `0x4A` = SPL×1000 mW** 才能独立固定 SPL；实测 `MP1 0x4A(97000)` 返回 OK，SPL≈97.5W 与 fPPT=105W、sPPT=110W 共存
  - 脚本 `set_ppt` 已按此顺序实现（A3→A0→C1→MP1 `0x4A`），并保留 SPL 跟随 fPPT 时的明确警告以防其他固件差异
- **实机验收通过（commit `1f05744`，重启后部署）**：PM table `0x000/0x008/0x010/0x018` 精确读回 **97.0 / 105.0 / 110.0 / 140.0W**，CPU CO -30、GPU CO -10、Tctl 99.0°C、风扇曲线与 `pwm_enable=1` 全部正确，日志无警告，菜单正常启动

## 2026-12-23 参数微调（固化）

- 性能档更新为：`SPL=93W`、`fPPT=97W`、`sPPT=105W`、`APU=140W`、`CPU CO=-30`、`GPU CO=-5`、`Tctl=99°C`
- 其余（档位、风扇曲线、服务与脚本）不变
- **Windows/Linux 差异最终结论**：G-Helper 界面与 WMI DSTS 显示的是配置值（93/97/105），而本机 SMU 固件的有效 SPL 被钳制为 fPPT（实测 MP1 `0x14` 与 PSMU `0x31` 写入无效，MP1 `0x16` 会把 SPL 拉到 fPPT）。Linux 采用完全相同写入（A3→A0→C1 + MP1 `0x15`/`0x16`），配置读回 `93/105/97`，PM table 有效 `97/97/105`，与 Windows 实际硬件行为一致；脚本校验接受该钳制并在日志提示。
- 修复 `save_state` 误 `source` 状态文件覆盖配置中 `GPU_CO` 的问题；实机读回 GPU CO -5 正确

## 2026-12-23 APU slow 降至 97W

- 性能档 `PERF_APU_PPT_WATTS`：`140` → **`97`**（`ppt_apu_sppt` sysfs 与 SMU MP1 `0x23` 同步写入），其余参数不变

## 2026-12-23 CO 归零

- `CPU_CO`：`-30` → **`0`**，`GPU_CO`：`-5` → **`0`**（不降压）
- PPT 93/97/105W、APU 97W、Tctl 99°C、风扇曲线均不变

## 2026-12-23 竞态规避版（不修改 ASUS WMI/ACPI 平台档位）

- 新增 `SKIP_PLATFORM_PROFILE=1`：`apply` 时跳过 `platform_profile` / `throttle_thermal_policy` 写入，保持 `balanced`/ttp=0，规避 `DEVS(0x00120075)` 的 15 组 SMU 参数 + EC `0x11=0x04` 竞态
- 其余全部启用：`SPL=93 / fPPT=97 / sPPT=105 / APU=97 W`、`CPU_CO=-40`、`GPU_CO=-10`、`Tctl=99°C`、Windows 8 点风扇曲线、`governor/EPP=performance`
- 重新加载 `ryzen_smu`（0.1.7），恢复 `gz302ea-ctrl.service`，用于 A/B 验证「除平台档位外全套参数」是否稳定
