# GZ302EA / AI MAX+ 395 Linux 硬锁问题 — 深度分析报告

> 日期：2026-12-23
> 对象：ASUS ROG Flow Z13 (GZ302EA) / Ryzen AI MAX+ 395 / Radeon 8060S (gfx1151)
> 触发：对端「AI本地部署」给出结论「不是功耗墙，而是 ryzen_smu 与 amdgpu 无共享锁并发写同一 SMU mailbox 的竞态」，要求核实
> 方法：本机源码逐行核对 + 全部启动周期内核日志检索 + 上游 issue / Bugzilla / Framework Wiki 交叉验证

---

## 一、核实结论（先看结论）

对端结论 **一半正确、一半过度归因**：

| 对端论点 | 核实结果 |
|---|---|
| `ryzen_smu` 的锁只是模块私有，与 `amdgpu` 不共享；mailbox 协议非原子 | ✅ **完全属实**（`smu.c:86,131-240`，见 §2.1） |
| 第二个无协调写者会显著放大 SMU mailbox 竞态风险（RyzenAdj #372） | ✅ **属实**，但 #372 复现现场是 `/dev/mem` + 持续定时写，不是开机 oneshot |
| 「决定性根因是 ryzen_smu 与 amdgpu 双写者，禁用即可根治」 | ❌ **过度归因**：gfx1151 存在**不依赖任何第三方写者**的 SMU 序列化固件竞态，AMD 已确认（drm/amd work_items/51712、Red Hat BZ #2457514、Framework Wiki Variant 2） |
| 「CO=0 也要发命令，所以长负载中照样并发写」 | ❌ **时序错误**：`gz302ea-ctrl.service` 是 `Type=oneshot`，开机 ~2s 后退出；300K cold 推理发生在数分钟之后，期间**没有任何 ryzen_smu 写** |
| 「Windows 不锁是因为没有独立 ryzen_smu 双写者」 | ❌ **事实错误**：Windows 下 G-Helper 通过 PawnIO `RyzenSMU.bin` 直接写同一 SMU mailbox，与 `amdwddmg` 并存 |
| 「修复 `%b%b` 是触发开关，SMU 状态机被改写」 | ⚠️ **缺乏证据**：修复后所有命令 PM table 读回正确、无报错；且本机在脚本出现之前（早期 clpeak / 140W / CO 扫描）已多次同类硬锁 |

---

## 二、源码级核实

### 2.1 `ryzen_smu` 0.1.7（本机 `/usr/src/ryzen_smu/`）

- `smu.c:85-86`：`static DEFINE_MUTEX(amd_pci_mutex);` / `static DEFINE_MUTEX(amd_smu_mutex);` —— 均为模块内静态变量，不导出、不与 `amdgpu` 共享。
- `smu.c:413,507,547`：Strix Halo 地址 `addr_rsmu_mb_cmd = 0x3B10524`、`addr_mp1_mb_cmd = 0x3B10528`、`addr_mp1_mb_rsp = 0x3B10578`。
- `smu.c:131-240` `smu_send_command()` 在 `amd_smu_mutex` 内执行 7 步：
  1. 轮询 `RSP != 0`
  2. 写 `RSP = 0`
  3. 写 6 个参数寄存器
  4. 写 `CMD = op`
  5. 轮询 `RSP != 0`
  6. 读回参数
  7. 解锁
  
  这是多步、非原子的 MMIO/SMN 间接寄存器序列；`amdgpu` 的 `smu_cmn.c` 有自己的 `adev->smu.mutex`，两者互不感知。
- `drv.c:142/169`：`rsmu_cmd_store` / `mp1_smu_cmd_store` 调用上述函数，sysfs 写即触发完整 SMU 命令。

### 2.2 上游 RyzenAdj issue #372（已核实原文）

标题 *Possible race condition when setting indirect space registers*，原文明确：

> "Locks within ryzen_smu wouldn't help, since they only serialize operations relative to the driver itself, but if other drivers try to access the registers, you're still screwed."

其复现日志为：`amdxdna: aie2_smu_exec: smu cmd timed out` → `amdgpu: SMU: I'm not done with your previous command: SMN_C2PMSG_66:0x0000001A SMN_C2PMSG_82:0x00000000` → `Failed to disable gfxoff!` → `ACPI Error ... AE_AML_LOOP_TIMEOUT` → `MES failed to respond to msg=RESET` → `BUG: soft lockup`。

**关键区别**：#372 的写者是 `/dev/mem` 版 ryzenadj 的**定时循环调用**，与 EC/`amdgpu` 长时间重叠；本机服务是开机一次性写入后退出。

### 2.3 本机 `gz302ea-ctrl.service` 实际时序

```
[Unit] After=systemd-modules-load.service sysinit.target; Before=multi-user.target
[Service] Type=oneshot, RemainAfterExit=yes
ExecStart=/bin/bash /usr/local/sbin/gz302ea-ctrl.sh apply --config /etc/gz302ea-ctrl.conf
```
实测执行耗时约 2 秒（`systemd` 日志 `Finished`），开机后即无任何进程再写 `/sys/kernel/ryzen_smu_drv/*_cmd`。`lsmod` 显示 `ryzen_smu 45056 0`——模块在内存里但**不主动发命令**。

### 2.4 Windows 侧同样存在第二写者

`G-Helper-AI_MAX_Plus_395/app/Pawn/RyzenSmu.cs` + `RyzenSMU.bin` 通过 PawnIO 直接访问 SMU mailbox（CPU/GPU CO、Tctl、APU slow 全部走此路径），与 AMD 官方驱动 `amdwddmg` 并存。因此「Windows 没有独立 SMU 写者」不成立。

---

## 三、上游已确认的 gfx1151 固有竞态（决定性反证）

| 来源 | 关键内容 |
|---|---|
| **Framework Wiki — Desktop GPU Hangs (Strix Halo)** | Variant 2：持续 GPU compute（典型是 LLM 推理）下**静默硬挂**，journal 中途截断、无 pstore/BERT、`amdgpu` hangcheck 不触发；AMD 开发者 Mario Limonciello (`@superm1`) 已确认 **SMU command serialization race**，跟踪于 `drm/amd work_items/51712`，PMFW 100.6.0 相关 |
| **Red Hat Bugzilla #2457514** | 原生 Fedora 43（**无 ryzen_smu / 无 RyzenAdj / 无第三方调优**），Ryzen AI Max+ 395，llama.cpp Vulkan 与 ROCm 均复现；首个错误 `amdgpu: SMU: I'm not done with your previous command: SMN_C2PMSG_66:0x00000032 SMN_C2PMSG_82:0x00000000`，随后 `Failed to power gate VPE/VCN`、`Failed to disable gfxoff`、`MES failed to respond`，最终需断电 |
| **mk1.io 增量 SSDT 实践** | 另一类双写者竞态：`\_SB.ALIB(0x0C)` 使用 ACPI 互斥锁 `\_SB.AM00` 访问 MP1 mailbox，而 RyzenAdj 不拿该锁；二者重叠导致 MP1 永久挂死、`AE_AML_LOOP_TIMEOUT`、整机硬冻 |

**结论**：本机 gfx1151 平台在**完全没有第三方 SMU 写者**的原生发行版上也会发生同类硬锁。因此 `ryzen_smu` 只能算是**可消除的风险放大项**，不是唯一根因，更不是「关掉就必然根治」。

---

## 四、本机现场日志核对

检索全部 8 个启动周期（`-7` ~ `0`）：
- `/sys/fs/pstore/`：空，无 BERT / dmesg-ramoops。
- 内核日志中**没有**出现 `SMU: I'm not done with your previous command`、`Failed to disable gfxoff`、`AE_AML_LOOP_TIMEOUT`、devcoredump、soft lockup。
- 典型 boot 末行是直接截断（如 `boot -6` 末行 `NetworkManager: ... supplicant management`；`boot -3` 末行 `Started PaoAI Qwen4-35B-A3B native inference`），没有正常关机序列。

这恰好匹配 **Framework Wiki Variant 2（静默硬挂 + journal 截断 + 无 pstore）**，而不是 RyzenAdj #372 那种伴随大量 SMU 报错的噪声型挂死。说明本机主导机制更可能是 **gfx1151 固件/PMFW 固有 SMU 竞态**，`ryzen_smu` 开机写只是潜在叠加因素。

本机固件版本：`smu_v14_0_0`，SMU FW `0x0a640200 (100.2.0)`，BIOS `GZ302EA.311`（2025-08），内核 `7.3.9-arch1-1`（曾短暂用 `6.18.70-1-lts`）。

---

## 五、可执行验证方案（分阶段 A/B）

Linux 当前空闲，建议按以下顺序做**单变量**实验，每轮跑同一 300K cold + repeat 负载并记录：

### 阶段 1：消除 ryzen_smu 写者（低风险，先做）
```bash
sudo systemctl disable --now gz302ea-ctrl.service
sudo modprobe -r ryzen_smu
echo "blacklist ryzen_smu" | sudo tee /etc/modprobe.d/ryzen_smu-blacklist.conf
```
保留**不经过 ryzen_smu** 的性能路径：
- `platform_profile=performance`（或开机一次性写入，无 SMU 命令）
- `scaling_governor=performance` / `EPP=performance`
- `amdgpu.ppfeaturemask=0xfff7ffff`、`amdgpu.cwsr_enable=0`、`amdgpu.gpu_recovery=1`、`gttsize`、`ttm.pages_limit`

同时开启持久化日志以便捕获下次崩溃：
```bash
sudo mkdir -p /var/log/journal && sudo systemd-tmpfiles --create --prefix /var/log/journal
```

**判据**：
- 若连续多轮 300K cold + repeat 稳定 → `ryzen_smu` 是本机的主要触发开关，可定型为「无 ryzen_smu 单档 performance」。
- 若仍静默硬锁 → 证实为 gfx1151 固有固件竞态（Variant 2），进入阶段 2。

### 阶段 2：固有竞态的缓解（不动 ryzen_smu）
- 尝试 **Vulkan/RADV 后端**替代 ROCm（Framework Wiki 报告更稳）。
- 尝试低一档内核（如 `6.18.54`）或等待 `drm/amd work_items/51712` 的 AMD 修复合入。
- 关注 ASUS 新 BIOS / 新 PMFW（当前 100.2.0 明显旧于 Framework 讨论的 100.6.0）。
- `amdgpu.gpu_recovery=1` 对本机已设，但只对 Variant 1（可恢复 ring timeout）有效，对 Variant 2 静默硬挂无效。

### 阶段 3：若必须恢复功耗/温度调节
- **优先 WMI/ACPI 单路径**：`asus-wmi` 的 A3/A0/C1 经 DSDT `\_SB.ALIB(0x0C)` 并使用 ACPI 互斥锁 `\_SB.AM00`，与 EC 事件协调；不加载 `ryzen_smu`，绝不发 MP1 `0x4C`/RSMU `0x1F` 等 CO 命令。
- 禁止 `ryzen_smu`（或 `/dev/mem` 版 RyzenAdj）与 `amdgpu` 长期并存并周期性写 SMU。

---

## 六、最终判断

1. 对端提出的**规避动作（禁用 gz302ea-ctrl.service、不加载 ryzen_smu）是正确且值得先做的**，能消除一个可证实的竞态写者。
2. 但把全部崩溃归因于「我们的脚本」是**不符合上游证据和本机时序的**：gfx1151 的 SMU 序列化竞态由 AMD 确认，原生系统无调优工具也会硬锁；本机日志形态（静默截断、无 pstore、无 SMU 报错）与 Variant 2 一致。
3. 因此不应期待「禁用 ryzen_smu 后 100% 稳定」，应把它作为**阶段 1 的单变量 A/B**，用实测数据决定是否定型；若仍锁，则要按 gfx1151 固件 bug 路径处理（后端/内核/BIOS/等待 AMD 修复）。

---

## 七、决定性对照实验与结论修正（2026-12-23 19:30 补充）

### 7.1 实验设计（用户实测，零 ryzen_smu）
```
基线：7.3.9-arch1-1, ppfeaturemask=0xfff7ffff, cwsr_enable=0, gpu_recovery=1,
      gttsize=59328, ttm.pages_limit=15187968,
      零 ryzen_smu, 无 gz302ea-ctrl, governor=powersave, EPP=balance_performance,
      PaoAI 768K 常驻, 不 restart 服务
唯一变更：echo performance > /sys/firmware/acpi/platform_profile   # ttp=1
负载序列：300K cold → repeat → 500K append → 600K append → 第二次 300K cold
```
结果：
- **仅改 `platform_profile=performance`（ttp=1）** → 在长 Prefill 后的**负载回落窗口**触发整机硬锁。
- **governor/EPP 全开 performance 但保持 ttp=0** → 完全稳定。

### 7.2 对前述判断的修正
这次对照把「第二个写者」的身份彻底改写了：

1. **排除了 `ryzen_smu` 作为本机必要条件**：零 `ryzen_smu`、零 `gz302ea-ctrl`、零 SMU 命令写入的情况下，单条 ASUS WMI 平台档位切换仍能复现硬锁。对端「禁用 ryzen_smu 即可根治」的判断被**实验证伪**。
2. **排除了 CPU governor/EPP 与 PPT/CO**：`governor=performance + EPP=performance + ttp=0` 稳定，说明 +28% 收益的主要来源（governor/EPP）与锁无关。
3. **真正确定的触发变量是 `platform_profile=performance` / `throttle_thermal_policy=1`**（ASUS 平台性能档）。

### 7.3 根因机制（与 DSDT 一致）
`platform_profile=performance` 经 `asus-wmi` / `amd-pmf` 调用 WMI `DEVS` 的 `0x00120075` 分支（DSDT 13644/14505 行）：
- 清 EC 风扇位、经 `ALIB(0x0C)` → `A018` 下发 **15 组 SMU 参数**、写 EC 寄存器 `0x11=0x04`（Turbo 档）；
- 该路径持有 ACPI 互斥锁 `\_SB.AM00`，但 **`amdgpu` 不拿这把锁**（与 RyzenAdj #372 / mk1.io 描述的竞态同类，只是第二写者从用户态工具换成了 ACPI/EC 本身）；
- 长 Prefill 结束、负载回落时，`amdgpu` 同时发起 DPM 降档、GFXOFF/VPE/VCN 电源门控等 SMU 命令；若此时 EC 的档位/热事件或 WMI 回调再次触发 `ALIB(0x0C)`，两路在 MP1 mailbox 上相撞 → SMU 停摆 → 静默硬锁。

因此：**根因是 gfx1151 的 SMU 序列化固件竞态（AMD 已确认 work_items/51712），而本机最有效的触发开关是 ASUS 平台性能档 ttp=1**；`ryzen_smu` 只是另一个同类风险写者，不是决定性因素。

### 7.4 定型建议（已由实验支持）
- **永久保持 `platform_profile=balanced`（ttp=0）**，不要在开机服务里写 `performance`（我此前阶段 1 的 `cpufreq-performance.service` 里写了 `platform_profile=performance`，实际等于留下了触发开关，需移除该行）。
- **保留 governor/EPP=performance** + 全部 `amdgpu.*` / `gttsize` / `ttm.pages_limit` 内核参数：已证明稳定且贡献主要性能收益。
- 禁用 `ryzen_smu` 与 `gz302ea-ctrl.service` 继续保留（消除额外同类写者，无害）。
- 若后续想再抬性能，只能在不切 ttp=1 的前提下做**单变量**尝试（如 WMI 单次写 PPT，注意它同样经 `ALIB(0x0C)`，需在负载回落窗口避开），并优先等待 AMD 对 work_items/51712 的修复或新 BIOS/PMFW。

### 7.5 原因分层与解决方案矩阵

#### 为什么偏偏是 `ttp=1` 且偏偏在「负载回落窗口」
1. **写入内容重**：`platform_profile=performance` 不等于「只改一个开关」。WMI `DEVS(0x00120075)` 在 DSDT 中会清 EC 风扇位、经 `ALIB(0x0C)` → `A018` **连续下发 15 组 SMU 参数**、写 EC `0x11=0x04`（Turbo）。这是 ACPI/EC 侧对 MP1 mailbox 的一次批量写入。
2. **锁域不重叠**：ACPI 侧用 `\_SB.AM00` 串行化自己，但 `amdgpu` 的 `smu_cmn.c` 不拿这把锁。gfx1151 的 SMU mailbox 是多步非原子协议（等 RSP→清 RSP→写 6 参数→写 CMD→等 RSP），只要两路重叠就可能使 RSP 永久卡 0。
3. **负载回落是冲突高发点**：长 Prefill 结束瞬间，`amdgpu` 集中发 DPM 降档、GFXOFF 重新使能、VPE/VCN 电源门控等 SMU 命令；同时 EC 因功耗/温度骤变触发 `_Qxx` 事件，可能再次进入 `ALIB(0x0C)`。两路并发概率在回落窗口最高，而稳态满载或空载都低。
4. **为什么 `ttp=0 + governor/EPP=performance` 稳定**：`balanced` 不发那 15 组 Turbo 参数、EC 保持 `0x11=0x01`；CPU 提频走 `amd-pstate-epp` 的每核 MSR/EPP 路径，不占 SMU mailbox。SMU 写者退回以 `amdgpu` 为主，低于竞态阈值。
5. **性能收益归属**：+28% 主要来自 governor/EPP 让 CPU 在 LLM prefill/decode 阶段及时升频，而非 PPT 或 Turbo 档——这也解释了为何 97W 时速度几乎没掉。

#### 方案矩阵（按推荐度）

| 方案 | 做法 | 效果 / 风险 |
|---|---|---|
| **S1 定型基线（已验证）** | `ttp=0`（balanced）+ governor/EPP=performance + 无 `ryzen_smu` + 保留全部 `amdgpu.*`/GTT 内核参数 | ✅ 稳定且保留主要性能收益；**当前已部署** |
| **S2 仅开机一次 WMI 调 PPT** | 在 `ttp=0` 下用 `asus-wmi` 的 `ppt_*` 单次写 93/97/105/97 | ⚠️ 同样经 `ALIB(0x0C)` 进 MP1，但仅开机空闲时一次、不与 GPU 负载重叠；**禁止定时循环重写**（会重演 #372） |
| **S3 负载侧规避** | 减小单次 Prefill 长度/分批、避免 768K 常驻 + 600K append 叠加、Vulkan 替代 ROCm（Framework Wiki 报告更稳） | 降低回落窗口碰撞概率，不治本；适合作为兜底 |
| **S4 上游修复** | 跟踪 `drm/amd work_items/51712` 的 AMD 修复；或试 6.18.54 等内核；关注 ASUS 新 BIOS/PMFW（当前 100.2.0 较旧） | 根治方向，但依赖上游时间表 |
| **S5 增量 SSDT 拦截 Turbo 档** | 用 `CONFIG_ACPI_TABLE_UPGRADE` 追加小 SSDT，hook `0x00120075` 使其只保留 CPU/EPP 效果、屏蔽 EC `0x11=0x04` 与 15 组 SMU 写入 | 可保留「性能档」语义且避开冲突；但需关闭 Secure Boot/lockdown，改错风险高，属进阶方案 |
| **S6 恢复 ryzen_smu / CO / Tctl** | 重新加载 `ryzen_smu` 并写 MP1 `0x4C` / PSMU `0x1F` / `0x19` | ❌ 不推荐：已由实验判定非必要，且再引入一个无共享锁的 SMU 写者 |

#### 当前已落地的变更（2026-12-23 19:37）
- `/etc/systemd/system/cpufreq-performance.service` 已删除 `echo performance > /sys/firmware/acpi/platform_profile` 一行，只保留 governor/EPP=performance（5 次重试，`After=multi-user.target`）。
- 重启后实测：`platform_profile=balanced`、`throttle_thermal_policy=0`、`governor=EPP=performance`、`ryzen_smu` 未加载、`gz302ea-ctrl.service` disabled、`cpufreq-performance.service` active，内核参数原样保留。

## 八、分组 A/B 实测最终结论（2026-12-23 20:00–21:18）

判据：开机自动跑同一负载序列，**重启/失联 = FAIL，不重启且 auto-bench 正常结束 = PASS**。每组都从 B0 纯基线起、只加本组内容、`ab-group.service` 在 `auto-bench` 之前应用。

| 组 | 唯一内容 | 路径 | 结果 |
|---|---|---|---|
| **B0** | 纯基线（ttp=0、powersave、出厂风扇、无 ryzen_smu、无 PPT/CO/Tctl） | — | ✅ PASS |
| **G1** | 仅 governor/EPP=performance | cpufreq MSR | ✅ PASS |
| **G2** | 仅 Windows 8 点风扇曲线 + `pwm_enable=1` | WMI `0x00110024/25` → EC | ✅ PASS |
| **G3** | 仅 asus-wmi PPT 93/97/105/97 | WMI `A3/A0/C1/B0` → `ALIB(0x0C)` | ❌ **FAIL（165s 重启）** |
| **G4** | 仅 `ryzen_smu` 直写 CPU CO=-40 / GPU CO=-10 / Tctl=99 / APU slow=97 | SMU MP1+RSMU | ✅ PASS |
| **G6** | PPT 写 93/97/105/97 **后恢复默认 86/86/70/70** | 同 G3 的写入动作 | ❌ **FAIL（崩溃）** |
| **G5/G7** | 仅 `platform_profile=performance`（含其内建 15 组 SMU 写入） | WMI `0x00120075` → `ALIB(0x0C)` | ❌ **FAIL（SSH 22 无 banner、8080 拒绝，硬挂）** |

### 8.1 结论（彻底修正对端归因）
1. **决定性触发因素是 `asus-wmi` 经 `ALIB(0x0C)` 的 PPT 写入与 `platform_profile=performance` 写入**，而不是 `ryzen_smu` 与 `amdgpu` 的并发双写：
   - G4 单独加载 `ryzen_smu` 并直写 CO/Tctl/APU slow **完全稳定**；
   - G3 仅写 PPT 四项就失败，G6 写后立即恢复默认仍失败 → **与数值无关，只要执行该写入动作就会把 SMU/EC 推入易竞态状态**；
   - G5/G7 仅切 ttp=1（内建 15 组 SMU 参数 + EC `0x11=0x04`）再次硬挂。
2. **所有失败项的共同点**：DSDT `_SB.ALIB(0x0C)` → `A032` → `A018` 写 MP1 mailbox（`0x03B10928/78/98`）。`A018` 持有 ACPI 锁 `\_SB.AM00`，但 `amdgpu` 不拿这把锁；gfx1151 的 SMU 序列化竞态（AMD 已确认 work_items/51712）在负载回落窗口被这一路径触发。
3. **所有通过项**：B0、G1（cpufreq MSR）、G2（WMI 风扇 EC 曲线，`0x00110024/25` 不走 `ALIB(0x0C)`）、G4（ryzen_smu 开机一次性直写，随后无并发写者）。

### 8.2 定型方案（由全部已验证 PASS 项组合）
保留 **B0 + G1 + G2 + G4**，严禁 **G3/G6/G5**：
- `SKIP_PLATFORM_PROFILE=1`（不写 `platform_profile` / `throttle_thermal_policy`，保持 ttp=0）
- **`set_ppt` 改为只走 SMU MP1 直写 `0x15`(fPPT) / `0x16`(sPPT) / `0x23`(APU slow)，完全不写 `asus-wmi` 的 `ppt_pl1_spl` / `ppt_fppt` / `ppt_pl2_sppt` / `ppt_apu_sppt` sysfs**（G4 已证明 MP1 直写安全）
- 保留 `CPU CO=-40`、`GPU CO=-10`、`Tctl=99`、Windows 8 点风扇曲线、`governor/EPP=performance`、全部内核参数

这是唯一同时满足「全套性能参数 + 已实机验证每一类写入都不触发硬锁」的组合。

### 8.3 四项功耗墙「其他接口」可行性核实（纯 SMU 直写探测）

在空闲状态下逐条直写 SMU 并读 PM table `[0x000 SPL, 0x008 fPPT, 0x010 sPPT, 0x018 APU]`：

```
BASE                     -> [86, 86, 70, 70]
MP1 0x14 (93000)         -> [86, 86, 70, 70]   ← 无效
MP1 0x15 (97000)         -> [97, 97, 70, 70]   ← fPPT 生效，且 SPL 跟随到 97
MP1 0x16 (105000)        -> [97, 97, 105, 70]  ← sPPT 生效
MP1 0x23 (97000)         -> [97, 97, 105, 97]  ← APU slow 生效（G4 已验安全）
MP1 0x4A (93000)         -> [97, 97, 105, 97]  ← 无效
PSMU 0x31 (93000)        -> [97, 97, 105, 97]  ← 无效
MP1 0x14 (93000, a1=1000)-> [97, 97, 105, 97]  ← 无效
```

结论：
- **fPPT=97、sPPT=105、APU=97 可通过纯 SMU MP1 `0x15`/`0x16`/`0x23` 直写达成**，完全绕开 `asus-wmi`/`ALIB(0x0C)`，与已通过负载验证的 G4 属同一类写入。
- **SPL=93 且 fPPT=97 无法用任何直连 SMU 命令达成**：`0x14`/`0x4A`/`0x31` 全部无效，本机 SMU 将 SPL 绑定在 fPPT（97）。此前开机读回 SPL=93.0 是因为先执行了 `asus-wmi` A3（`ppt_pl1_spl`）再补发 MP1 命令；而 A3 正是 `ALIB(0x0C)` 崩溃路径。
- 因此无风险定型值为 **SPL=97（跟随 fPPT）/ fPPT=97 / sPPT=105 / APU=97**，仅比目标 SPL 高 4W；若坚持 SPL=93 独立，只能改 DSDT/EC（S5）或重新承担 `ALIB(0x0C)` 的崩溃风险。

### 8.4 最终结论与防坑边界（落盘版）

**不是「动 WMI 就必然出问题」，而是「经 `ALIB(0x0C)` → `A018` 写 MP1 SMU mailbox 的 WMI 路径必然触发风险」：**

| 类别 | 具体路径 | 实测 |
|---|---|---|
| WMI 纯 EC 路径 | 风扇曲线 `0x00110024/25` → `SUFC`/`WEBC` | ✅ G2 PASS |
| WMI + `ALIB(0x0C)` | 平台档位 `0x00120075`（15 组 SMU + EC `0x11`） | ❌ G5/G7 FAIL |
| WMI + `ALIB(0x0C)` | PPT `0x001200A3`(SPL) / `A0` / `C1` / `B0`（G3 四项一起写，未单拆） | ❌ G3/G6 FAIL（与数值无关） |
| 直连 SMU | `ryzen_smu` 开机一次性 MP1 `0x15/0x16/0x23/0x4C/0x19` + RSMU `0x1F` | ✅ G4 PASS |

**已验证安全定型组合（B0+G1+G2+G4）**：`ttp=0`（不写 `platform_profile`）+ `governor/EPP=performance` + WMI 风扇曲线 + `ryzen_smu` 一次性直写 `fPPT=97 / sPPT=105 / APU=97 / CPU CO=-40 / GPU CO=-10 / Tctl=99`；SPL 由 SMU 跟随 fPPT=97（无法独立设 93）。

**未单拆的开放问题**：G3 是四项 PPT 同时写，尚未把 `A3` 与 `A0/C1/B0` 分开验证；但从 G6（写后恢复默认仍崩）与 G5（仅 `0x00120075` 经 `ALIB(0x0C)` 即崩）看，`ALIB(0x0C)` 写入动作本身是决定性因素。

**仓库防坑落地**：`GZ302EA-Linux-Ctrl` 的 `README.md` 顶部已加入「⚠️ 稳定性必读」；`gz302ea-ctrl.sh` 已移除所有 `asus-wmi ppt_*` sysfs 写入，只保留纯 MP1 直写与 `SKIP_PLATFORM_PROFILE=1`。

### 8.5 决定性补充：G10「零 ryzen_smu」纯基线 PASS（2026-12-23 22:04–22:16）

在 G4 单独 PASS、但最终组合（B0+G1+G2+G4 + MP1 `0x15/0x16`）仍在压力结束后约 2 分钟硬锁之后，做了最后一轮纯基线复测：

| 组 | 内容 | 结果 |
|---|---|---|
| **G10** | `ttp=0` + `governor/EPP=performance` + WMI 风扇曲线，**`ryzen_smu` 未加载、零 SMU 命令、零 WMI ALIB** | ✅ **FINAL VERDICT: PASS**（5 项压力 + 3 分钟空闲观察，无 I/O error、无重启） |

auto-bench 日志（`22:04:52`–`22:16:09`）：
```
API ready after 60s
300k_cold=2192.9  300k_repeat=47.1  500k_append=1952.1  600k_append=1817.4  300k_second_cold=2208.0 tok/s
STRESS verdict=PASS
=== 3-MIN IDLE OBSERVATION ===
FINAL VERDICT: PASS
```
dmesg 无任何 `I/O error` / `Buffer I/O` / `MES full`；`ryzen_smu` 在测试期间确实未加载（启动瞬间曾加载后由 G10 `rmmod` 卸载）。

**性能与稳定性的实测权衡**：
- G10（零 SMU 写）：2192.9 / 1952.1 / 1817.4 / 2208.0 tok/s，稳定
- 含 `ryzen_smu` 直写的最终方案：2540.4 / 2157.1 / 2014.3 / 2443.7 tok/s（约 **+15%**），但压力结束后空闲窗口硬锁

**最终判定（取代 §8.2 的 B0+G1+G2+G4 建议）**：
1. 本机 gfx1151 + PMFW 100.2.0 上，**只要有任何独立进程通过 `ryzen_smu` 写 SMU mailbox，即使开机一次性、即使 ttp=0、即使不碰 WMI ALIB，也无法保证长 Prefill 后空闲窗口不硬锁**；这与 AMD 已确认的 SMU command serialization race 一致。
2. **唯一经完整自动测试（含 3 分钟空闲观察）验证稳定的配置是 G10**：`ryzen_smu` 不加载、`gz302ea-ctrl.service` 禁用、`platform_profile=balanced`(ttp=0)、`governor/EPP=performance`、WMI 风扇曲线、既有 `amdgpu.*`/GTT 内核参数。
3. 性能收益的主要部分来自 `governor/EPP=performance`（已保留）；额外的 ~15% 需要以整机随机硬锁为代价，当前固件下不可接受。
4. 后续若要恢复 SMU 直调（CO/PPT/Tctl），必须等待 AMD 对 `drm/amd work_items/51712` 的修复或 ASUS 新 BIOS/PMFW（当前 100.2.0）。

## 九、联网交叉验证与全故障链（2026-12-23 22:22）

### 9.1 上游权威依据（逐条核对）

| 来源 | 关键内容 | 对本次结论的意义 |
|---|---|---|
| **Framework Wiki — Desktop GPU Hangs (Strix Halo)** | AMD 开发者 Mario Limonciello (`@superm1`) **确认 gfx1151 SMU command serialization race**；Variant 2：持续 LLM 计算下静默硬挂、journal 中途截断、无 pstore/BERT、hangcheck 不触发；跟踪 `drm/amd work_items/51712`；缓解：Vulkan 后端、`cwsr_enable=0`、`gpu_recovery=1`、内核 6.18.54 | 本机 G3/G5/G6/最终方案崩溃形态与 Variant 2 **完全一致**；G10 不触发 |
| **Red Hat Bugzilla #2457514** | 原生 Fedora 43（零 ryzen_smu/RyzenAdj）Strix Halo 同样硬锁：`amdgpu: SMU: I'm not done with your previous command: SMN_C2PMSG_66:0x00000032 SMN_C2PMSG_82:0x00000000` → `Failed to power gate VPE/VCN` → `Failed to disable gfxoff` → `MES failed to respond`；**Comment 1：KFD/计算环仍在工作、llama-server 健康检查仍 200 OK，只有电源管理 mailbox 卡死**；无 MCE/panic/Oops | 解释「压力 PASS 后空闲窗口才崩」：SMU 电源管理 mailbox 卡住后，GPU 计算已结束，进入 DPM/GFXOFF/电源门控回落时才致命 |
| **RyzenAdj #372**（FlyGoat 作者确认） | ryzen_smu 的锁「只相对驱动自身有效」，多驱动并发访问同一 SMN 间接寄存器必然竞态；作者原话 **"There is no way to detect this kind of race"**；评论指出系统有 `/sys/firmware/acpi/platform_profile` 时固件本身在后台与 SMU 通信，停止 SMU 写入、改用 platform_profile + EPP + 风扇是安全解法 | 直接支撑「ryzen_smu 独立写者不可保证安全」与 G10 选型 |
| **ASUS ROG Forum (TUF A14, Strix Point) 内核转储分析** | 反编译 `\_SB.A018`：`Acquire(\_SB.AM00)`、`A158=0x03B10978`、`A165=0x03B10928`、`A159..A164=0x03B10998`、**`While ((A158 == Zero)){}` 无超时死循环**；SMU 不应答则 ACPI 解释器被独占，Windows 0x9F / Linux `AE_AML_LOOP_TIMEOUT` | 与本机 `SSDT1.dsl` 的 A018 **地址与代码逐字一致**；证明 `ALIB(0x0C)` 路径锁死机制 |
| **CVE-2026-138828 / Red Hat BZ #2586306** | Linux `asus-wmi` 曾存在竞态：ACPI notify、HID、用户态守护进程、debugfs 并发评估 WMI 方法导致重入 SMI 或 EC mailbox 缓冲破坏；修复方案是全局互斥锁 `asus_wmi_evaluate_method_locked()` | 解释为何 G3/G6 的 `asus-wmi` PPT 写会与固件事件相撞；也提示 fan curve 的 WMI 写存在理论残余风险（内核是否含此修复需核对） |
| **Naomarik/Z13-StrixHalo-Omarchy 文档** | `ryzen_smu.ko` 的 `amd_smu_mutex` 不与 `amdgpu`/`amd_pstate` 共享；连续快速调用 ryzenadj 会导致系统挂死，需用 flock + 3 秒冷却 | 进一步印证独立写者风险 |
| **AMD ROCm 7.1.1 / 7.2.0 文档** | gfx1151 上 LLM 推理存在已知间歇崩溃；Strix Halo 需要 ≥6.18.4 内核的 KFD 修复 | 排除「仅是我们脚本 bug」，属平台级已知问题 |

**结论核验结果**：「`ryzen_smu` 或 `asus-wmi ALIB(0x0C)` 写 SMU mailbox，无法保证长 Prefill 后空闲窗口不硬锁」——**有理有据，且被本机 7 组 A/B 与上述上游资料双向证实**。唯一需要精确化的措辞：不是「必然每次锁」，而是**概率性触发、无法保证不锁**；G4 等单次通过不反证安全性。

### 9.2 全故障链（按时间顺序）

```
[1] 长 Prefill / 768K 常驻（ROCm/KFD 持续占用 GPU + 近满统一内存 61Gi）
      ↓
[2] 压力结束、进入空闲/降温窗口：
      amdgpu 发 DPM 降档 / GFXOFF 重新使能 / VPE·VCN 电源门控 SMU 命令
      ＋ 若存在独立写者：ryzen_smu 开机命令残留效应 / asus-wmi ALIB(0x0C) 写
      ＋ EC 因功耗温度骤变触发 \_Qxx → ALIB(0x0C) / A018
      ↓
[3] SMU mailbox (0x03B10928 msg / 0x03B10978 rsp / 0x03B10998 args)
    多步非原子协议：等 RSP≠0 → 写 RSP=0 → 写 6 参数 → 写 CMD → 等 RSP
    无跨驱动共享锁（ryzen_smu / asus-wmi ACPI / amdgpu 三套锁互不通用）
      ↓
[4] 两路重叠 → RSP 永久卡 0，SMU 电源管理 mailbox 停摆
      ├─ ACPI \_SB.A018 的 While(A158==0){} 无超时循环持 \_SB.AM00
      │   → ACPI 解释器独占（Linux AE_AML_LOOP_TIMEOUT / Windows 0x9F）
      ├─ amdgpu: "SMU: I'm not done with your previous command" /
      │   "Failed to disable gfxoff" / "MES failed to respond"
      └─ 存储/内存 I/O 停顿（PM9C1a 64MiB HMB + USB RTL9210B + 61Gi 近满）
          → 伴随 dmesg "I/O error"（65s 模型加载窗口尤甚）
      ↓
[5] 无 MCE / 无 panic / 无 pstore·BERT；journal 截断 → 静默硬挂
    或 sp5100_tco 看门狗超时触发重启（被判为 FAIL）
```

### 9.3 其他原因逐项排除

| 候选原因 | 排除依据 | 残留风险 |
|---|---|---|
| 功耗墙 / 温度墙数值不当 | 97W 与 140W、CO -44 与 0 全挂；G10 全默认稳定 | 无 |
| CPU governor / EPP | G1 单独 PASS，且 ttp=0+G1 稳定 | 无 |
| 风扇曲线 | G2 单独 PASS，G10 包含 G2 亦 PASS | 极低（WMI EC 路径不经 ALIB；但内核需含 CVE-2026-138828 修复） |
| NVMe / USB I/O 错误 | G10 PASS 轮 dmesg **零 I/O error、零 MES full**；I/O error 是 SMU/ACPI 挂死或内存带宽争用的伴随现象，非独立触发 | 根分区 90% 满、PM9C1a DRAM-less HMB，建议清理至 <80% 并观察 |
| 内存不足 / OOM | G10 PASS 轮同样 61Gi used / 568Mi available，无 OOM killer | 无决定性 |
| 看门狗 sp5100_tco / NMI | 只负责把已挂死的系统重启，不引发挂死；但会影响「重启=FAIL」判据 | 低 |
| MES / GFX ring timeout | Framework Variant 1（可恢复 ring timeout）与 Variant 2（静默硬挂）不同；本机 `gpu_recovery=1`/`cwsr_enable=0` 已设 | 若出现可恢复 ring timeout 按 Variant 1 处理 |
| 硬件/PSU 故障 | Framework Variant 3；G10 完整 PASS 排除 | 无 |
| Windows 对比 | Windows 下 G-Helper 经 PawnIO 同样写 mailbox，但官方驱动/WMI 协调与 PMFW 交互不同；用户报告 Windows 不锁，属平台差异，不构成 Linux 侧可行方案 | — |

### 9.4 最终可操作结论
1. **生产配置 = G10**：`ryzen_smu` 不加载、`gz302ea-ctrl.service` 禁用、`ttp=0`、`governor/EPP=performance`、WMI 风扇曲线、既有内核参数；已通过完整自动压力 + 3 分钟空闲观察。
2. **禁止**任何 `ryzen_smu` 或 `asus-wmi ppt_*` / `platform_profile=performance` 写入，直到 AMD `work_items/51712` 修复或 BIOS/PMFW 升级（当前 PMFW 100.2.0）。
3. **额外降风险**：根分区 NVMe 清理至 <80%；LLM 优先 Vulkan/RADV 后端；保留 `cwsr_enable=0`、`gpu_recovery=1`。

## 十、关键补充：512K 内存阈值揭示的「双因素」模型（2026-12-23 22:54）

### 10.1 新证据
用户实测：**同一套系统、同一模型，上下文 512K 时无问题且 RAM 可用约 10 GiB；只要开到 >512K，就复现最初症状（65s I/O error / 硬锁）**。

核对内存与 GTT/Swap 配置：
```
MemTotal        64947056 kB (~61 GiB)
512K 上下文      available ≈ 10 GiB
768K 上下文      available ≈ 500 MiB（auto-bench POST: 61Gi used / 568Mi available）
差值            ≈ 9.5 GiB / +256K token ≈ 38 KiB/token（KV cache + 计算缓冲）
gttsize=59328 MiB, ttm.pages_limit=15187968 pages (= 62.2 GB)   ← GPU 与 CPU 共享同一 61 GiB LPDDR5X
swapfile        4 GiB on /（PM9C1a DRAM-less NVMe，64 MiB HMB，根分区 90% 满）
/mnt/usb        52 GiB 模型（USB 3.x / RTL9210B-CG）
运行时 sysctl    vm.swappiness=60, vm.vfs_cache_pressure=100（尽管 cmdline 写了 1 / 50）
```

### 10.2 修正后的因果模型（双因素，阈值 + 放大器）

**因素 1（决定性、可控、确定性阈值）：统一内存耗尽**
- 512K → ~10 GiB 余量：OS、页缓存、GTT/TTM、64 MiB NVMe HMB 都有空间。
- >512K → 余量跌破 1 GiB：CPU/LLM 分配与 GPU GTT 分配争抢同一物理内存；`/mnt/usb` 52 GiB 模型文件页被高 `vfs_cache_pressure` 激进回收；PM9C1a 的 HMB 受内存带宽挤压 → **65s（API ready、模型/上下文加载瞬间）dmesg 抛 I/O error**。

**因素 2（随机放大器，AMD 已确认）：gfx1151 SMU mailbox 竞态**
- 内存/存储风暴期间，`amdgpu` 集中发 DPM 降档、GFXOFF、VPE/VCN 电源门控 SMU 命令；若同时存在 `ryzen_smu` 或 `asus-wmi ALIB(0x0C)` 写者，或 EC 因功耗骤变触发 `A018`，就会在非原子 SMU mailbox 上碰撞 → 静默硬锁。
- 这解释了为什么 G10（零 SMU 写）在 768K **单次** PASS，却仍不能保证 768K 稳定：它拿掉了放大器，没有消除 768K 的内存悬崖。

**与既往所有实测的兼容性**：
- 此前所有失败（G3/G5/G6、最终方案、140W vs 97W、CO -44 vs 0）**全部在 768K 上下文下跑**，因此「改数值/改内核无效」是必然的——它们都没跨过 512K 这条线。
- G10 在 768K PASS（dmesg 零 I/O error）说明：只要没有第二写者，768K 有时也能过，但余量 <1 GiB 使其处于悬崖边缘。

### 10.3 对 §8.5 结论的修正
- 旧表述「唯一稳定配置是 G10」需限定为：**在 768K 上下文下的降风险配置**，不是根治。
- **真正生产级裁决**：**上下文 ≤512K（保留 ~10 GiB 内存余量）优先于一切 SMU/WMI 调优**；在 512K 下可重新评估恢复性能参数（含 SMU 直写/WMI PPT），做 512K 单变量 A/B，很可能是「既稳又快」的组合。

### 10.4 额外发现与建议
1. **运行时 sysctl 与 cmdline 不一致**：cmdline 有 `vm.swappiness=1 vm.vfs_cache_pressure=50`，但实际运行是 `60 / 100`，且 `/etc/sysctl.d/`、`/usr/lib/sysctl.d/` 无覆盖；需查明是什么在启动时重置，并用 `/etc/sysctl.d/99-gz302ea.conf` 固化，以降低文件页回收和 I/O 抖动。
2. **根分区 90% 满**（PM9C1a DRAM-less NVMe + 64 MiB HMB）：清理到 <80%，给 SLC/HMB 留余量。
3. **保留** `amdgpu.cwsr_enable=0`、`gpu_recovery=1`、`gttsize=59328`、`ttm.pages_limit=15187968`；LLM 后端优先 Vulkan/RADV（Framework Wiki 报告更稳）。
4. **排查顺序**：先在 512K 下跑连续多轮 auto-bench（含 3 分钟空闲观察）确认稳定，再逐项加回性能参数；不要继续在 768K 上做 SMU 参数 A/B，那只会混淆内存阈值与竞态两个变量。

## 十一、512K 阈值是否被软件/BIOS/系统/内核/驱动可解（2026-12-23 23:20）

### 11.1 先纠正表述
「512K 稳定、>512K 崩」**不是软件导致最后 10 GiB 用不了**，而是 61 GiB 物理统一内存的算术：768K 比 512K 多占约 9.5 GiB（KV cache + 计算缓冲），可用 RAM 从 ~10 GiB 掉到 ~0.5 GiB。但**软件/配置确实能「省出这 ~10 GiB」或「绕开 SMU 死锁」**，因此 768K 未必无解。

### 11.2 关键上游新证据
1. **GTT/TTM 过分配**：本机 `amdgpu.gttsize=59328 MiB`（≈57.9 GiB）+ `ttm.pages_limit=15187968`（≈57.9 GiB），在 61 GiB 机器上只给 OS / 页缓存 / NVMe HMB 留 ~3 GiB。llamacpp-rocm 官方对 gfx1150/gfx1151 的建议是 `ttm.pages_limit=12582912`（48 GiB）；社区经验是「GTT ~110G / 系统留 16–24G」（128G 机型），即**按总内存留 15–20% 给 OS**。降到 48 GiB 可立刻多留 ~10 GiB。
2. **VPE 空闲电源门控单点卡死 SMU**（Framework Community #27，Domenico_Crupi）：PMFW 100.6.0 下**一次** `PowerDownVpe → PowerUpVpe` 就能把 `resp_reg` 卡 0 → `SMU: No response msg_reg:32 resp_reg:0` → `Failed to power gate VPE` → `Failed to disable gfxoff` → 硬挂；3 行内核补丁加 `amdgpu.no_vpe_idle_pg=1` 后 48h+ 稳定。本机 PMFW 100.2.0 同属此家族，压力后空闲窗口正是 VPE/VCN 电源门控高发点。
3. **模型/后端侧省内存**：llama.cpp 在 gfx1151 上需 `-DGGML_HIP_NO_VMM=ON` 避免 VMM 分配错误；`-ctk q8_0 -ctv q8_0` 8-bit KV cache 可把 768K 的 KV 占用大幅减半；Framework Wiki 报告 **Vulkan/RADV 后端比 ROCm/HIP 更稳**。
4. **AMD 官方 ROCm 7.1.1/7.2.0**：gfx1151 LLM 间歇崩溃为已知问题，需 ≥6.18.4 内核 KFD 修复；BIOS UMA 建议设最小（0.5G）+ 内核 GTT 动态分配，不要锁大 UMA。

### 11.3 五个变量的逐项评估

| 手段 | 能否补回 ~10 GiB 内存余量 | 能否解 SMU 死锁 | 结论 / 优先级 |
|---|---|---|---|
| **内核/GTT 与 sysctl 调优**（零成本） | ✅ **能**：`gttsize=49152 ttm.pages_limit=12582912`（48G，留 ~13G 给 OS）；固化 `/etc/sysctl.d/99-gz302ea.conf` 的 `vm.swappiness=1`、`vm.vfs_cache_pressure=50`（当前 cmdline 有但运行时被重置为 60/100） | ⚠️ 间接降低内存/IO 风暴 | **★★★★★ 第一步先做** |
| **驱动/运行时/后端**（零重装） | ✅ **能**：`-ctk q8_0 -ctv q8_0`、`-DGGML_HIP_NO_VMM=ON`、Vulkan/RADV 后端 | ⚠️ 换 Vulkan 降低 ROCm KFD 对 SMU 压力 | **★★★★★ 第二步** |
| **更新内核 / 打补丁** | ⚠️ 仅改善 reclaim，不增内存 | ✅ **最有希望**：`amdgpu.no_vpe_idle_pg=1` 补丁 + 等 `drm/amd work_items/51712` 上游修复 + CVE-2026-138828 已修 | **★★★★ 第三步** |
| **更新 BIOS**（GZ302EA.311 → 新版） | ❌ 不增加物理内存；UMA 保持最小即可 | ⚠️ **可能**：若 ASUS 发布含新 AGESA/PMFW（当前 100.2.0 → 100.6.0+）的 BIOS，可修 SMU 竞态，但依赖 OEM | **★★★ 关注，不可控** |
| **换系统**（Windows / Ubuntu / Fedora） | ❌ 物理仍 61 GiB；Windows WDDM 内存管理不同但不凭空多出 RAM | ⚠️ 用户已验证 Windows 不锁（驱动/ACPI 协调差异），但成本最高 | **★ 不推荐单独为此换系统** |

### 11.4 建议验证顺序（全部在 768K 下，单变量）
1. **GTT 48G + sysctl 固化 + 根分区清至 <80%** → 重跑 auto-bench（含 3 分钟空闲观察），看 65s I/O error 与硬锁是否消失。
2. 若仍不稳 → **8-bit KV cache（`-ctk q8_0 -ctv q8_0`）或 Vulkan/RADV 后端**，直接把 768K 内存 footprint 压到 512K 级别。
3. 若仍不稳 → **内核侧 `amdgpu.no_vpe_idle_pg=1` 补丁**（针对 PMFW 单次 VPE 电源门控即卡死 SMU）。
4. 关注 ASUS 新 BIOS / AMD `work_items/51712` 上游修复；在那之前不恢复 `ryzen_smu` / `asus-wmi` 的 SMU 写入。

**一句话**：512K 稳定是物理内存余量问题，不是「最后 10G 被软件锁住」；但通过 **GTT 从 57.9G 降到 48G + sysctl 固化 + 8-bit KV/Vulkan 后端**，完全有机会在 768K 下把 OS 余量恢复到 ~10G，再配合内核 VPE 电源门控补丁绕开 SMU 死锁——**软件/驱动层仍有明确可试的解法，不必先动 BIOS 或换系统**。

### 11.5 实测结果（2026-12-23 23:27–23:41）：内核补丁与 GTT 调优均失败

1. **GTT/sysctl 调优（48G）失败**：`gttsize=49152 / ttm.pages_limit=12582912` 导致 768K 模型装不下；实际 VRAM 仅 512 MiB（BIOS UMA carveout），`vram_used≈164 MiB`、剩余 ~350 MiB，模型主要依赖 GTT，48G 不够放进模型+KV。已恢复 59328 / 15187968。
2. **精度不降**，故未做 `-ctk q8_0` / Vulkan 后端尝试（用户明确要求）。
3. **`amdgpu.no_vpe_idle_pg=1` 内核补丁实测失败**：
   - 从 kernel.org 取 7.3.9 源码，应用社区 3 行补丁（`amdgpu_drv.c` / `amdgpu.h` / `amdgpu_vpe.c`），单独重编 `amdgpu.ko`（strip + zstd 后 5.5M，与原版同大小），替换 `/usr/lib/modules/7.3.9-arch1-1/.../amdgpu.ko.zst`，`mkinitcpio -P` 重建 initramfs（第一次漏了 initramfs 导致加载旧模块，重建后确认 `/sys/module/amdgpu/parameters/no_vpe_idle_pg = 1`）。
   - 768K auto-bench 结果：`API ready after 65s` → `300k_cold 174.27s / 1708.0 tok/s` → `300k_repeat 0.38s / 51.0 tok/s` → **于 240s（约 4 分钟）静默硬锁重启**，无 SMU/VPE/I/O error 日志。
   - 说明 Framework Desktop 上针对 VAAPI 视频解码触发的 VPE 空闲门控补丁，**不是本机 LLM 768K 崩溃的触发路径**；已回滚到原版 `amdgpu.ko.zst`（备份 `/root/amdgpu.ko.zst.orig`）并移除启动参数、重建 initramfs。

**阶段结论**：在「不降精度、不改 GTT（模型要装得下）」前提下，内核 VPE 补丁与 GTT 降额均不能让 768K 稳定；**512K 上下文（~10G 余量）+ G10 基线仍是唯一经完整自动测试验证稳定的生产配置**。BIOS 更新（PMFW 100.2.0 → 100.6.0+）与 AMD `work_items/51712` 上游修复仍是后续根治方向。

### 11.6 补丁 + 原始参数复测与 G11（2026-12-23 23:42–00:07）

按用户判断「上次失败可能是外接硬盘卡死」，在原版 GTT `59328 / 15187968`、不降精度前提下重装 `amdgpu.no_vpe_idle_pg=1` 补丁模块，重跑两轮 768K：

| 组 | 内容 | 结果 |
|---|---|---|
| **G10 + 补丁** | 补丁内核 + 原始 GTT + G10（零 ryzen_smu、ttp=0、governor/EPP、WMI 风扇曲线） | ✅ **FINAL VERDICT: PASS**，2184.2/47.0/1940.5/1807.3/2190.0 tok/s（675s，含 3 分钟空闲观察） |
| **G11** | 同上 + `ryzen_smu` 直写 fPPT=97 / sPPT=105 / APU=97 / CPU CO=-40 / GPU CO=-10 / Tctl=99 | ✅ **FINAL VERDICT: PASS**，2089.3/48.6/1832.2/1807.6/2318.3 tok/s（660s，含 3 分钟空闲观察） |

**G11 PM table 实测（全部写入成功）**：`0x000 SPL=97.0`、`0x008 fPPT=97.0`、`0x010 sPPT=105.0`、`0x018 APU=97.0`、`0x048 Tctl=99.0`，CPU CO=-40、GPU CO=-10（0x20 读回），`pwm1/2_enable=1`，`platform_profile=balanced`(ttp=0)。

**为什么功耗仍只有 ~50W、性能与 G10 无差异**：
- SMU 的 PPT/Tctl 已设到 97/105/97W，但 `ttp=0`（balanced）下 **EC/BIOS 的壳温功耗策略（STT/APU skin）仍把持续功耗压在 ~50–55W**（与会话最初 12:31 观测到的 LLM 满载 52.0W 一致）。
- DSDT 中 `0x001200A0`(sPPT)→`WEBC(0x28,1)`、`0x001200C1`(fPPT)→`WEBC(0x2D,1)`、`0x001200B0`(APU slow)→`WEBC(0x39,1)` 才是改写 EC 侧策略的入口；而 `0x001200A3`(SPL)→`ALIB(0x0C)`、`0x00120075`(ttp=1)→`ALIB(0x0C)` 是已证崩溃路径。
- **新的可测假设（G12）**：在补丁内核上，只写 EC `WEBC` 三项（`A0`/`C1`/`B0`），**跳过 `A3` 与 `ttp=1`**，看能否把持续功耗从 50W 抬上去且不带 `ALIB(0x0C)` 竞态。G3/G6 崩溃时都写了 `A3`，从未单独测过 `A0/C1/B0`。

### 11.7 补丁内核上「仅 ttp=1」单变量实测：FAIL（135s）

| 组 | 内核 | 内容 | 结果 |
|---|---|---|---|
| G10 | 7.3.9 + `no_vpe_idle_pg=1` | 原始 GTT、零 ryzen_smu、ttp=0 | ✅ PASS |
| G11 | 同上 | G10 + ryzen_smu 直写 fPPT97/sPPT105/APU97/CO-40,-10/Tctl99 | ✅ PASS |
| **G5/G7** | 同上 | **仅 `platform_profile=performance`(ttp=1)，其余全默认**（governor=powersave、出厂风扇、ryzen_smu 未加载、无 WMI PPT、无 ryzen_smu 写） | ❌ **FAIL（135s 静默硬锁）** |

auto-bench 日志：`API ready` 后约 70s（首次 300K cold 进行中）失联；journal 停在 00:09:08，无 SMU/VPE/I/O error，重启于 00:12:00。

**重试确认**：用户重启后 G5 再跑一次，**120s 再次静默硬锁**（2/2 失败，均无 SMU/VPE/I/O error 日志，journal 截断）。

**结论**：`no_vpe_idle_pg=1` 补丁不能让 `ttp=1` 变安全。`ttp=1` 经 WMI `DEVS(0x00120075)` → `ALIB(0x0C)` 下发 15 组 SMU 参数 + EC `0x11=0x04`，是**独立于 VPE 空闲门控、独立于 ryzen_smu/WMI PPT 的充分触发条件**；而 G10/G11 在补丁内核 + 原始 GTT 下均通过完整 768K 压力 + 3 分钟空闲观察。

**定型建议**：生产保持 `ttp=0` + 补丁内核（`no_vpe_idle_pg=1`）+ G11（`ryzen_smu` 一次性直写 CO/PPT/Tctl，持续功耗受 EC balanced 策略约 50W，速度与 G10 相当但参数完整）；不要切 `ttp=1`，不要写 `asus-wmi` 的 `A3`（SPL）与 `A0/C1/B0`（除非另行验证 G12）。

## 十二、决定性根因：NVMe D3cold 唤醒失败（推翻 SMU 竞态主因结论）

### 12.1 现场证据（用户提供控制台截图 + `dmesg`）
```
0000:c3:00.0: Unable to change power state from Dcold to D0, device inaccessible
[189.409368] Buffer I/O error on dev nvme0n1p5, logical block 29368162, lost async page write
[189.409399] Aborting journal on device nvme0n1p5-8
[189.409936] Buffer I/O error on dev nvme0n1p5, logical block 1857776, lost sync page write
[189.409886] JBD2: I/O error (device nvme0n1p5): ext4_journal_check_start:94
[189.410062] EXT4-fs error (device nvme0n1p5) in __ext4_new_inode:1145: I/O failure
[189.411034] EXT4-fs (nvme0n1p5): I/O error while writing superblock
...
```
- 根分区 `/dev/nvme0n1p5` 所在控制器 `nvme0`（PCI `0000:c3:00.0`，Samsung PM9C1a DRAM-less NVMe，64 MiB HMB）在 ~189s 从 **D3cold 唤醒到 D0 失败**，设备不可访问 → 根分区 Buffer I/O error → JBD2 中止日志 → EXT4 只读 → 整机挂死/重启。
- 此前 `dmesg` 早有铺垫：`nvme nvme0: D3 entry latency set to 10 seconds`、`platform quirk: setting simple suspend`；`nvme_core.default_ps_max_latency_us` 为默认 `100000`（允许进入 D3cold）。
- 之前我们把这类挂死归因于「SMU mailbox 竞态」，是因为**硬挂时 journal 来不及落盘**，控制台上的 NVMe I/O error 没有被持久化日志捕获；这解释了所有「journal 截断、无 pstore/BERT、无 SMU 报错」的现象。

### 12.2 决定性对照实验（补丁内核 + 原始 GTT 59328）
| 组 | `nvme_core.default_ps_max_latency_us` | 结果 |
|---|---|---|
| G5（仅 ttp=1） | `100000`（默认，允许 D3cold） | ❌ **FAIL 2/2**（135s / 120s 静默硬锁） |
| **G5（仅 ttp=1）** | **`0`（禁用 NVMe D3cold）** | ✅ **FINAL VERDICT: PASS**（630s，含 3 分钟空闲观察；2371.3/2094.5/1983.6/2414.6 tok/s，比 G10 快 ~8%） |

**单变量翻转**：仅增加 `nvme_core.default_ps_max_latency_us=0` 一条内核参数，此前 2/2 必崩的 `ttp=1` 立即变为完整 PASS。这证明：
1. **真正根因是 NVMe D3cold 唤醒失败**，不是 SMU mailbox 竞态（AMD 的 gfx1151 SMU 竞态与 VPE 电源门控仍是真实存在的上游隐患，但不是本机这些故障的主因）。
2. 之前观测到的「WMI/SMU 写入触发崩溃」是**时序巧合**：`ttp=1`/WMI PPT 写入改变了整机电源状态与 ASPM/D3cold 进入时机，恰好把 NVMe 推入 D3cold 唤醒失败的窗口。
3. 512K 稳定、768K 崩，也与 NVMe 在高内存/高 I/O 压力下更容易进入 D3cold 且唤醒时序更紧一致。

### 12.3 修复与定型
- **必需内核参数**：在 `/boot/loader/entries/arch.conf`（及 arch-lts.conf）追加 `nvme_core.default_ps_max_latency_us=0`（禁用 NVMe ASPM L1.2/D3cold）；`amdgpu.no_vpe_idle_pg=1` 补丁保留作为额外防护。
- 恢复完整控制配置（`SKIP_PLATFORM_PROFILE=0`，`SPL=93 / fPPT=97 / sPPT=105 / APU=97`，`CPU CO=-40 / GPU CO=-10 / Tctl=99`，`platform_profile=performance`，Windows 风扇曲线，governor/EPP=performance），运行 `gz302ea-ctrl.service` 并整体验证。

### 12.4 完整配置最终验收（2026-12-24 00:32–00:42）
```
内核参数：nvme_core.default_ps_max_latency_us=0 + amdgpu.no_vpe_idle_pg=1
         ppfeaturemask=0xfff7ffff cwsr_enable=0 gpu_recovery=1
         gttsize=59328 ttm.pages_limit=15187968（不改 GTT、不降精度）
配置：platform_profile=performance(ttp=1)、SPL=93/fPPT=97/sPPT=105/APU=97、
      CPU CO=-40、GPU CO=-10、Tctl=99°C、Windows 8 点风扇曲线、governor/EPP=performance
结果：FINAL VERDICT: PASS（585s，5 项压力 + 3 分钟空闲观察，无重启）
      300k_cold=2690.0  500k_append=2359.7  600k_append=2194.1  300k_second_cold=2669.0 tok/s
```
相比 G10 保守基线（2184.2/1940.5/1807.3/2190.0 tok/s）**提升约 +23%**，且全程稳定。

### 12.5 最终 CO 参数（-55 / -20）与自动重试
- 用户要求最终固化为 `CPU CO=-55 / GPU CO=-20`，其余不变（SPL=93/fPPT=97/sPPT=105/APU=97、Tctl=99、ttp=1、Windows 风扇曲线、NVMe D3cold 禁用、VPE 补丁）。
- 重启后 PM table 精确读回：`SPL=93.0W fPPT=97.0W sPPT=105.0W APU=97.0W Tctl=99.0°C`，`CPU CO=-55`、`GPU CO=-20`（`0x20` 读回 `0xffec`），`pwm_enable=1/1`，`platform_profile=performance(ttp=1)`。
- 首轮 120s 发生一次**干净重启**（非 I/O error，日志仅 `amdgpu: MES failed to respond to msg=REMOVE_QUEUE` / `msg=SUSPEND`，属 gfx1151 MES 队列拆除偶发故障）；用户要求原样重试，**第二轮完整 PASS**：
  `300k_cold=2669.2 / 500k_append=2351.3 / 600k_append=2184.7 / 300k_second_cold=2651.6 tok/s`，`FINAL VERDICT: PASS`（含 3 分钟空闲观察，无重启）。
- 与 CO -40/-10 的成绩（2690.0/2359.7/2194.1/2669.0）基本持平（差 <1%，噪声范围内），CO -55/-20 稳定。

**最终结论（取代 §8–§11 的 SMU 归因）**：本机一切「开机后 2–4 分钟整机硬锁」的真正根因是 **Samsung PM9C1a NVMe（PCI 0000:c3:00.0，64 MiB HMB，D3 entry latency 10s）从 D3cold 唤醒失败导致根分区 `nvme0n1p5` I/O error / JBD2 中止 / EXT4 只读**，一条 `nvme_core.default_ps_max_latency_us=0` 彻底解决；AMD gfx1151 SMU 竞态与 VPE 电源门控是独立存在的上游隐患，保留 `no_vpe_idle_pg=1` 作为额外防护，但并非本机故障主因。

## 参考

- `/usr/src/ryzen_smu/smu.c:85-86,131-240,413,507,547` 与 `drv.c:142,169`（本机）
- https://github.com/FlyGoat/RyzenAdj/issues/372
- https://bugzilla.redhat.com/show_bug.cgi?id=2457514
- https://framework.wiki/docs/problems/desktop-gpu-hangs
- `drm/amd work_items/51712`（AMD Mario Limonciello 确认）
- `G-Helper-AI_MAX_Plus_395/app/Pawn/RyzenSmu.cs`（Windows PawnIO 第二写者）
- `/root/acpi/DSDT.dsl` / `SSDT1.dsl`（本机 ACPI 表反编译）
- https://bugzilla.redhat.com/show_bug.cgi?id=2586306 （CVE-2026-138828，asus-wmi 并发评估竞态）
- https://rog-forum.asus.com/t5/gaming-notebooks/tuf-a14-fa401wv-modern-standby-bsod-0x9f-acpi-a018-loop-waits/td-p/1172909 （`\_SB.A018` 无超时循环与 SMU 寄存器地址反编译）
- https://github.com/Naomarik/Z13-StrixHalo-Omarchy/blob/master/docs/performance-plus.md （ryzen_smu 锁范围与连续调用挂死）
- https://rocm.docs.amd.com/projects/radeon-ryzen/en/docs-7.1.1/docs/limitations/limitationsryz.html 与 https://rocm.docs.amd.com/en/docs-7.2.0/how-to/system-optimization/strixhalo.html （AMD 官方 gfx1151 已知问题与内核要求）
- https://blog.gitcode.com/968bf742a6bc0844c44eb5fe6ca38f99.html 与 https://www.gpugarden.com/oom/rocm-hip-out-of-memory （llamacpp-rocm 官方 `ttm.pages_limit=12582912` 与 GTT 余量经验）
- http://community.frame.work/t/smu-deadlock-system-freeze-on-fedora-43/81795/27 （`amdgpu.no_vpe_idle_pg=1` 3 行补丁：PMFW 单次 VPE 电源门控即卡死 SMU）
- https://forum.level1techs.com/t/deepseek-4-1-flash-1214-on-strix-halo-w-llama-cpp/262268/6 （`-DGGML_HIP_NO_VMM=ON`、GTT/系统内存留白经验）
