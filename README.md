# GZ302EA-Linux-Ctrl

ASUS ROG Flow Z13 (GZ302EA) / Ryzen AI MAX+ 395 (Strix Halo) / Radeon 8060S (gfx1151) 的 Linux 开机性能、功耗与风扇控制。
零 Python 依赖，仅 `bash` + 基础 coreutils（`od`/`sleep`/`tr`）。

---

## ⚠️ 稳定性必读（防止整机硬锁）

本机 gfx1151 存在 AMD 已确认的 **SMU 命令序列化竞态**（`drm/amd work_items/51712`、Red Hat BZ #2457514、Framework Wiki Variant 2）。在 PaoAI 768K 常驻 + 长 Prefill 的负载回落窗口，以下写入会**触发整机静默硬锁**（journal 截断、无 pstore/BERT、需断电重启），经过 7 组独立 A/B 实测证实：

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

## 当前默认参数

| 项目 | 值 | 路径 |
|---|---|---|
| `platform_profile` | **不修改**（`SKIP_PLATFORM_PROFILE=1`，保持 `balanced`/ttp=0） | — |
| governor / EPP | `performance` | cpufreq |
| PPT fPPT / sPPT | **97 W / 105 W** | SMU MP1 `0x15` / `0x16` |
| PPT SPL | **97 W**（跟随 fPPT，固件限制） | SMU 自动 |
| APU slow | **97 W** | SMU MP1 `0x23` |
| CPU CO | **`-40`** | MP1 `0x4C` |
| GPU CO | **`-10`** | PSMU `0x1F`（安全边界 -26，脚本硬钳制 `-26..0`） |
| Tctl 温度墙 | `99 °C` | MP1 `0x19` |
| 风扇曲线 | Windows G-Helper 参数换算 | WMI `0x00110024/25`，CPU 39/49/58/65/73/82/90/103°C → 0/0/0/9/29/70/100/100%；GPU 39/49/59/66/75/83/90/100°C → 0/0/0/7/32/73/100/100%；`pwm_enable=1` |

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
