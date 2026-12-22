# GZ302EA / Strix Halo 实测接口速查

## 1. 平台档位

| 档位 | `platform_profile` | `throttle_thermal_policy` | EC 0x11 |
|---|---|---|---|
| 静音 | `quiet` | 2 | 0x02 |
| 均衡 | `balanced` | 0 | 0x01 |
| 性能 | `performance` | 1 | 0x04 |

本机有两个 provider：`amd-pmf` 与 `asus-wmi`。**必须写 `/sys/firmware/acpi/platform_profile`**，写 `throttle_thermal_policy` 只会改 asus-wmi，聚合值变 `custom`。

## 2. PPT 功耗墙

写入路径：`/sys/devices/platform/asus-nb-wmi/ppt_pl1_spl`、`ppt_pl2_sppt`、`ppt_fppt`，值为整数瓦特。

校验路径：`/sys/kernel/ryzen_smu_drv/pm_table`（version `0x0064020C`）：

| 偏移 | 含义 |
|---|---|
| `0x000` | SPL limit (W) |
| `0x004` | SPL / SoC 当前功耗 (W) |
| `0x008` | fPPT limit (W) |
| `0x010` | sPPT limit (W) |
| `0x018` | APU slow limit (W) |
| `0x048` | Tctl limit (°C) |
| `0x54C` | VDDGFX (V) |
| `0x550` | GFXTEMP (°C) |
| `0x558` | GFXCLK (MHz) |

注意 `ppt_*` sysfs 开机未写入时读回内核初始化占位值 `5`；写入后读回最后一次设定值，但 PM table 更新有约 1 秒延迟，因此以 PM table 轮询校验为准。其中 `ppt_apu_sppt` sysfs 硬上限 130W（超过返回 EINVAL），要设 140W 必须走 SMU MP1 `0x23`，以 PM table `0x018` 校验。

## 3. SMU 命令（ryzen_smu sysfs）

调用方式：向 `smu_args` 写 6 个 uint32（小端，24 字节），向 `rsmu_cmd` 或 `mp1_smu_cmd` 写 4 字节命令号，等待 0.3s 后读回命令寄存器作为 rsp。

| 功能 | 通道 | 命令 | 参数编码 |
|---|---|---|---|
| GPU CO 写 | `rsmu` | `0x1F` | `((0x100000 if m<0 else 0) + m) & 0xFFFF` |
| GPU CO 读 | `rsmu` | `0x20` | `smu_args[0]` 转有符号 |
| CPU 全核 CO 写 | `mp1` | `0x4C` | `(0x100000 - steps) & 0xFFFFFFFF` |
| Tctl 温度墙 | `mp1_smu` | `0x19` | 摄氏度整数 |
| APU slow 功耗墙 | `mp1_smu` | `0x23` | 毫瓦（140W → `140000`），对应 G-Helper `SetApuSlow` |

GPU CO 编码示例：`0→0x0000`、`-10→0xFFF6`、`-20→0xFFEC`、`-22→0xFFEA`、`-26→0xFFE6`。以脚本 `gpu_margin_arg()` 为准。

**GPU CO 实测边界**：满频 2900MHz 下每步约 -6.06mV；-26 稳定，-27 运算出错死机；CO 仅在高频高电压区生效（2450MHz 下电压极差仅 21.6mV）。

## 4. 风扇曲线

- 曲线设备：`/sys/class/hwmon/hwmon*/name == asus_custom_fan_curve`（编号动态，按 name 定位）
- 读数设备：`/sys/class/hwmon/hwmon*/name == asus` 下的 `fan1_input` / `fan2_input`
- 节点：`pwm{1,2}_auto_point{1..8}_{temp,pwm}`，`pwm{1,2}_enable`
- `pwm_enable` 语义：`1` = 启用自定义曲线；`2` = 禁用（出厂自动）；`3` = 禁用并恢复出厂
- Windows G-Helper 16 字节 HEX：前 8 为温度(°C)，后 8 为百分比，`PWM = round(pct × 255 / 100)`
- 写入顺序：先写 8 对温度/PWM（温度递增），最后写 `pwm_enable=1`
- EC 有低温强制停转下限，策略约 30 秒延迟生效，满速 8700 RPM

## 5. 已知不可用 / 禁止路径

| 路径 | 结论 |
|---|---|
| MP1 `0xFA0` / PSMU `0xB7` (SetCoGfx) | 返回 `UNKNOWN_CMD` / `PREREQ`，不可用 |
| PSMU `0x1C` (VID Overdrive) | 熔丝锁定 |
| PSMU `0xCA` / `0x89` (GPU 频率限制) | `PREREQ`，不可用 |
| `nv_temp_target` sysfs | 只读/写入无效 |
| 直写 `throttle_thermal_policy` | 导致 `platform_profile=custom` |
| GPU 满载时改 CO | 3 次死机根因 |
