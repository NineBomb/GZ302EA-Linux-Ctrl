# GZ302EA-Linux-Ctrl

ASUS ROG Flow Z13 (GZ302EA) / Ryzen AI MAX+ 395 (Strix Halo) / Radeon 8060S (gfx1151) 的 Linux 开机性能、功耗与风扇控制。
零 Python 依赖，仅 `bash` + 基础 coreutils（`od`/`sleep`/`tr`）。

---

## ⚠️ 稳定性必读（防止整机硬锁）— 最终实测结论

本机 gfx1151 + PMFW 100.2.0 存在 AMD 已确认的 **SMU 命令序列化竞态**（`drm/amd work_items/51712`、Red Hat BZ #2457514、Framework Wiki Variant 2）。在 PaoAI 768K 常驻 + 长 Prefill 的负载回落/空闲窗口，会触发**整机静默硬锁**（journal 截断、无 pstore/BERT、需断电重启）。

**唯一经完整自动测试（5 项压力 + 3 分钟空闲观察）验证稳定的配置是 G10：**
- `ryzen_smu` **不要加载**、`gz302ea-ctrl.service` **保持禁用**
- `platform_profile=balanced`（`ttp=0`，不写 `platform_profile` / `throttle_thermal_policy`）
- `governor/EPP=performance`
- WMI 风扇曲线（`asus_custom_fan_curve` 8 点 + `pwm_enable=1`）
- 既有 `amdgpu.ppfeaturemask=0xfff7ffff cwsr_enable=0 gpu_recovery=1 gttsize=59328 ttm.pages_limit=15187968`

**实测对比**：G10（零 SMU 写）2192.9/1952.1/1817.4/2208.0 tok/s，稳定；任何额外经 `ryzen_smu` 或 `asus-wmi ALIB(0x0C)` 写 SMU 的方案约快 15%，但均在压力后空闲窗口硬锁。本仓库的 `gz302ea-ctrl.sh` / `gz302ea-menu` **仅作为研究与调试工具保留，不建议在本机生产启用**，直到 AMD 修复或 BIOS/PMFW 升级。

**更重要的生产约束（§10）**：上述测试全部在 **768K 上下文**下进行，此时可用 RAM 仅 ~500 MiB（61 GiB 统一内存几乎耗尽）。实测 **512K 上下文可用 RAM ~10 GiB 且无问题**，>512K 即复现 65s I/O error / 硬锁。因此**上下文 ≤512K 是比任何 SMU/WMI 调优更优先的稳定性前提**；在 512K 下可重新评估恢复性能参数。另需将 `vm.swappiness=1`、`vm.vfs_cache_pressure=50` 用 `/etc/sysctl.d/99-gz302ea.conf` 固化（当前 cmdline 有但运行时被重置为 60/100），根分区 NVMe 清至 <80%。

**768K 的可尝试软件解法（§11，按成本从低到高）**：① 把 `amdgpu.gttsize` / `ttm.pages_limit` 从 59328 / 15187968（57.9G）降到 **49152 / 12582912（48G，llamacpp-rocm 官方建议值）**，给 OS/页缓存/HMB 多留 ~10G；② llama.cpp 用 `-ctk q8_0 -ctv q8_0`、`-DGGML_HIP_NO_VMM=ON` 或 Vulkan/RADV 后端，直接把 768K 内存 footprint 压到 512K 级别；③ 内核侧 `amdgpu.no_vpe_idle_pg=1` 补丁绕开 PMFW 单次 VPE 电源门控导致的 SMU 卡死；④ 关注 ASUS 新 BIOS（PMFW 100.2.0 → 100.6.0+）与 AMD `work_items/51712`。无需为此单独换系统。

上游依据：AMD Mario Limonciello 确认的 gfx1151 SMU command serialization race（`drm/amd work_items/51712`）、Red Hat BZ #2457514、Framework Wiki Variant 2、RyzenAdj #372（FlyGoat 确认「无法检测该竞态」）、CVE-2026-138828（asus-wmi 并发评估竞态）、以及 ASUS `\_SB.A018` 无超时 SMU 等待循环。详见 `395-SMU竞态-深度分析报告.md` §9。

以下为逐项触发实测（重启 = FAIL）：

| 严禁操作 | 路径 | 实测 |
|---|---|---|
| `echo performance > /sys/firmware/acpi/platform_profile`（`ttp=1`） | WMI DEVS `0x00120075` → `ALIB(0x0C)` → **15 组 SMU 参数** + EC `0x11=0x04` | ❌ 硬锁 |
| 写 `asus-wmi` 的 `ppt_pl1_spl` / `ppt_fppt` / `ppt_pl2_sppt` / `ppt_apu_sppt` | WMI DEVS `A3/C1/A0/B0` → `ALIB(0x0C)` → MP1 mailbox | ❌ 硬锁，**与数值无关，写完立刻恢复默认仍崩** |
| 定时循环调用 `ryzenadj` / 反复写 SMU mailbox | 与 `amdgpu` 并发无共享锁 | ❌ 同类风险（RyzenAdj #372） |

**已验证安全的写入类别**（各自单独跑完整自动测试均 PASS）：
- `governor` / `EPP` = `performance`（cpufreq MSR 路径）
- WMI 风扇曲线（`0x00110024/25` → EC `SUFC`/`WEBC`，不经 `ALIB(0x0C)`）
- `ryzen_smu` **开机一次性**直写 MP1 `0x15`(fPPT) / `0x16`(sPPT) / `0x23`(APU slow) / `0x4C`(CPU CO) / `0x19`(Tctl) 与 RSMU `0x1F`(GPU CO)

因此本脚本强制：
1. `SKIP_PLATFORM_PROFILE=1`：`apply` 时**绝不写** `platform_profile` / `throttle_thermal_policy`（保持 `balanced`/ttp=0）。
2. `set_ppt` / `set_apu_ppt` **只走 SMU MP1 直写**，完全不碰 `asus-wmi` 的 `ppt_*` sysfs。
3. 本机 SMU 将 SPL 绑定在 fPPT（`MP1 0x14`/`0x4A`/`0x31` 均无效），**SPL 跟随 fPPT=97W**，无法独立设 93W。

完整证据链与上游资料：`docs/smu-reference.md`、工作区 `395-SMU竞态-深度分析报告.md`。

---

## 生产稳定配置（G10，当前机器实际生效）

| 项目 | 值 | 路径 |
|---|---|---|
| `platform_profile` | `balanced`（ttp=0，不写） | — |
| `ryzen_smu` | **未加载**（blacklist，无 `/etc/modules-load.d/ryzen_smu.conf`） | — |
| `gz302ea-ctrl.service` | **disabled** | — |
| governor / EPP | `performance` | cpufreq |
| 风扇曲线 | Windows G-Helper 参数换算 | WMI `0x00110024/25`，CPU 39/49/58/65/73/82/90/103°C → 0/0/0/9/29/70/100/100%；GPU 39/49/59/66/75/83/90/100°C → 0/0/0/7/32/73/100/100%；`pwm_enable=1` |
| PPT / CO / Tctl | **出厂默认（不写）** | 需 SMU 写，实测会硬锁 |

`config.conf`（`SKIP_PLATFORM_PROFILE=1`、`fPPT=97`/`sPPT=105`/`APU=97`、`CPU CO=-40`/`GPU CO=-10`/`Tctl=99`）保留为**研究/调试配置**，仅供在明确接受崩溃风险时手动 `apply`。

内核启动参数（存在于 `/boot/loader/entries/arch*.conf`，不经 `ryzen_smu`）：
`amdgpu.ppfeaturemask=0xfff7ffff amdgpu.cwsr_enable=0 amdgpu.gpu_recovery=1 amdgpu.gttsize=59328 ttm.pages_limit=15187968 vm.swappiness=1 vm.vfs_cache_pressure=50`

## 前置条件

- Arch Linux，内核带 `asus-wmi` / `asus_custom_fan_curve` / `ryzen_smu` 驱动
- `ryzen_smu` 模块开机自动加载（`/etc/modules-load.d/ryzen_smu.conf` 内容为 `ryzen_smu`）
- 内核升级后需为对应内核重新编译 `ryzen_smu.ko`（源码 `/usr/src/ryzen_smu`），否则服务会因 sysfs 缺失失败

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

## 重要注意

1. **GPU CO 硬钳制 `-26..0`**：满频 2900 MHz 下 -27 会导致运算出错黑屏/死机。
2. **禁止在 GPU 满载时改 CO**：服务在开机早期 GPU 空闲时执行。
3. **温度读取**：CPU 真温度 `k10temp/temp1_input`（Tctl），`amdgpu/temp1_input` 是 GPU 温度。
4. **风扇延迟生效**：曲线写入后 EC 约 30 秒才完全响应，低温有强制停转下限。
5. `ryzen_smu` 对未知命令也可能返回 `0x01`，关键写入均做「写入 + PM table 读回」校验。

详细命令与偏移见 `docs/smu-reference.md`；分组 A/B 测试脚本见 `ab-group.sh` / `ab-group.service`。
