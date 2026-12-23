# GZ302EA-Linux-Ctrl

ASUS ROG Flow Z13 (GZ302EA) / Ryzen AI MAX+ 395 (Strix Halo) / Radeon 8060S 的 Linux 开机性能、功耗与风扇控制。

**当前为单档（performance）版本**：开机一次性完成档位、CPU governor/EPP、PPT、CPU/GPU Curve Optimizer、Tctl 温度墙和风扇曲线设置，替代原先分散的 `asus-performance-mode.service`、`asus-fan-curve.service`、`asus-uv.service`。

## 当前默认参数

| 项目 | 值 | 依据 |
|---|---|---|
| `platform_profile` | `performance` | 同步 amd-pmf + asus-wmi 两个 provider；直写 `throttle_thermal_policy` 会导致聚合值 `custom` |
| governor / EPP | `performance` | 32 线程 CoreMark 实测 |
| PPT SPL / fPPT / sPPT | **97 W / 105 W / 110 W** | 三项独立设定，PM table `0x000`/`0x008`/`0x010` 校验 |
| APU PPT (APU slow) | **140 W** | SMU MP1 `0x23`（mW），PM table `0x018` 校验；asus-wmi `ppt_apu_sppt` sysfs 上限 130W，故以 SMU 直写为准 |
| CPU CO | **`-30`** | MP1 `0x4C`，按用户设定固化 |
| GPU CO | **`-10`** | PSMU `0x1F`，按用户设定固化（满频 2900MHz 安全边界 -26，脚本硬钳制 `-26..0`） |
| Tctl 温度墙 | `99 °C` | MP1 `0x19` |
| 风扇曲线 | Windows G-Helper 参数换算 | CPU 39/49/58/65/73/82/90/103°C → 0/0/0/9/29/70/100/100%；GPU 39/49/59/66/75/83/90/100°C → 0/0/0/7/32/73/100/100%；`pwm_enable=1` |

## 前置条件

- Arch Linux，内核带 `asus-wmi` / `asus_custom_fan_curve` / `ryzen_smu` 驱动
- `ryzen_smu` 模块开机自动加载（`/etc/modules-load.d/ryzen_smu.conf` 内容为 `ryzen_smu`）
- **零 Python 依赖**：仅 `bash` + Arch 基础 coreutils（`od` / `sleep` / `tr`），root 权限

## 安装

```bash
git clone https://github.com/NineBomb/GZ302EA-Linux-Ctrl.git
cd GZ302EA-Linux-Ctrl
sudo sh install.sh
```

`install.sh` 会停用并禁用原有 3 个服务，安装单一 `gz302ea-ctrl.service` 并立即生效。首次应用前自动备份出厂风扇曲线到 `/etc/gz302ea-ctrl.fan.backup`。

## 常用命令

```bash
sudo /usr/local/sbin/gz302ea-ctrl.sh status              # 只读总览
sudo /usr/local/sbin/gz302ea-ctrl.sh apply               # 按配置重新应用
sudo /usr/local/sbin/gz302ea-ctrl.sh apply --dry-run     # 只打印将执行的操作
sudo /usr/local/sbin/gz302ea-ctrl.sh smu gpu-co -22      # 单独调 GPU CO（限 -26..0）
sudo /usr/local/sbin/gz302ea-ctrl.sh smu ppt 97 105 110  # 单独设 SPL fPPT sPPT
sudo /usr/local/sbin/gz302ea-ctrl.sh smu spl 97          # 只调 SPL
sudo /usr/local/sbin/gz302ea-ctrl.sh smu apu-ppt 120     # 单独调 APU PPT
sudo /usr/local/sbin/gz302ea-ctrl.sh fan full            # 临时风扇全速（调试用）
sudo /usr/local/sbin/gz302ea-ctrl.sh fan restore         # 恢复出厂曲线
sudo /usr/local/sbin/gz302ea-ctrl.sh reset               # 恢复安全默认
sudo sh uninstall.sh                                     # 卸载并恢复
```

## 交互式菜单（推荐）

```bash
sudo gz302ea-menu
```

仿 G-Helper 布局 + make menuconfig 操作方式，全键盘控制，零 Python 依赖：

| 按键 | 功能 |
|---|---|
| `↑↓` / `j k` | 选择条目 |
| `←→` / `h l` | 调整数值（CO 步长 1、PPT 步长 5W、风扇 PWM 步长 5） |
| `Enter` | 应用当前条目 / 切换档位 / 应用曲线 |
| `F1~F5` 或 `Tab` | 切换页面：模式 / CPU / GPU / 功耗 / 风扇 |
| `A` | 应用全部配置（含档位、功耗、CO、温度墙、风扇曲线） |
| `S` | 保存当前配置到 `/etc/gz302ea-ctrl.conf`（开机生效） |
| `F` / `R` | 风扇全速 / 恢复出厂曲线 |
| `Q` 或 `Esc` | 退出 |

三档预设（静音 / 均衡 / 性能）在「模式」页切换，各自有独立的功耗墙与风扇曲线；CPU/GPU CO 与 Tctl 三档共用。菜单里调整后按 `S` 即永久固化，无需手改配置文件。

配置文件：`/etc/gz302ea-ctrl.conf`（纯 shell 变量，可直接编辑，无需 JSON 解析器）。
状态记录：`/var/lib/gz302ea-ctrl/state.conf`（记录最近写入的 CPU/GPU CO）。
日志：`/var/log/gz302ea-ctrl.log`。

## 重要注意

1. **GPU CO 硬钳制 `-26..0`**：满频 2900MHz 下 -27 会导致运算出错黑屏/死机；-44 为早期未满频误判，不可使用。
2. **禁止在 GPU 满载时修改 CO**：服务在开机早期 GPU 空闲时执行；运行时手动改 CO 请先停止 GPU 负载。
3. **PPT sysfs 读回不作为判据**：`asus-wmi` 的 `ppt_*` 开机未写入时读回内核占位值 `5`，写入后返回最后一次设定值且 PM table 更新有延迟；脚本通过 PM table `0x000/0x008/0x010` 轮询校验实际功率墙。
4. **温度读取**：CPU 真温度是 `k10temp/temp1_input`（Tctl），`amdgpu/temp1_input` 是 GPU 温度。
5. **风扇延迟生效**：曲线写入后 EC 约 30 秒才完全响应，低温时 EC 有强制停转下限。
6. `ryzen_smu` 对未知命令也可能返回 `0x01`，因此所有关键写入均做「写入 + 读回」校验，失败即报错退出。

详细命令与偏移见 `docs/smu-reference.md`。
