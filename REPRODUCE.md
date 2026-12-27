# GZ302EA / AI MAX+ 395 Linux 调优复刻指南

> 目标：从 Arch Linux 基础安装复刻本会话最终验证通过的完整配置（768K 上下文，压力 + 3 分钟空闲观察 `FINAL VERDICT: PASS`，300K cold ≈ 2669 tok/s）。
> 完整证据链见 `docs/SMU竞态-深度分析报告.md`。

## 结论速览（避免踩坑）
本机「开机 2–4 分钟整机静默硬锁」的**真正根因是 NVMe D3cold 唤醒失败**：
```
0000:c3:00.0: Unable to change power state from Dcold to D0, device inaccessible
Buffer I/O error on dev nvme0n1p5 ... Aborting journal ... EXT4-fs error
```
Samsung PM9C1a（DRAM-less NVMe，64 MiB HMB，D3 entry latency 10s）在负载切换中进 D3cold 后回不到 D0，根分区 I/O error → JBD2 中止 → EXT4 只读 → 挂死。硬挂时 journal 来不及落盘，极易误判为 SMU/ACPI 竞态。

**必需**：`nvme_core.default_ps_max_latency_us=0`（禁用 NVMe ASPM L1.2/D3cold）。单变量验证：不含该参数时仅 `ttp=1` 2/2 崩溃（135s/120s）；含该参数后完整 PASS。

## 复刻步骤

### 1. 内核启动参数（`/boot/loader/entries/arch.conf`，`arch-lts.conf` 同理）
```
options root=PARTUUID=<你的根分区> rw \
  amdgpu.ppfeaturemask=0xfff7ffff \
  amdgpu.cwsr_enable=0 \
  amdgpu.gpu_recovery=1 \
  amdgpu.gttsize=59328 \
  ttm.pages_limit=15187968 \
  vm.swappiness=1 \
  vm.vfs_cache_pressure=50 \
  amdgpu.no_vpe_idle_pg=1 \
  nvme_core.default_ps_max_latency_us=0
```
- `nvme_core.default_ps_max_latency_us=0`：**必需**，修 NVMe D3cold 唤醒失败。
- `amdgpu.no_vpe_idle_pg=1`：额外防护（PMFW 100.2.0 的 VPE 空闲门控单点卡死 SMU）。
- GTT 59328 / ttm 15187968：不降额，保证 768K 模型装得下；不降精度。

### 2. 编译安装补丁内核模块（可复刻）
```bash
sudo bash scripts/build-amdgpu-patched.sh      # 自动下载源码、打 patches/no_vpe_idle_pg.patch、编译、安装、mkinitcpio -P
sudo reboot
cat /sys/module/amdgpu/parameters/no_vpe_idle_pg   # 应为 1
```
（若不想打补丁，`no_vpe_idle_pg=1` 参数会被忽略；但保留启动参数无害。）

### 3. ryzen_smu 内核模块
```bash
sudo pacman -S --noconfirm --needed linux-headers dkms git base-devel
# 源码 /usr/src/ryzen_smu（amkillam/ryzen_smu 0.1.7），为当前内核 make 后安装 ko 到
# /usr/lib/modules/$(uname -r)/extra/ryzen_smu.ko，depmod -a
echo ryzen_smu | sudo tee /etc/modules-load.d/ryzen_smu.conf
sudo modprobe ryzen_smu
cat /sys/kernel/ryzen_smu_drv/drv_version        # 0.1.7
```
内核升级后需为新内核重新编译 `ryzen_smu.ko`。

### 4. 部署本仓库控制器
```bash
git clone https://github.com/NineBomb/GZ302EA-Linux-Ctrl.git
cd GZ302EA-Linux-Ctrl
sudo sh install.sh
```
`/etc/gz302ea-ctrl.conf` 最终参数：
```
MODE=performance
SKIP_PLATFORM_PROFILE=0
GOVERNOR=performance  EPP=performance
CPU_CO=-30  GPU_CO=-15  TCTL=99
PERF_SPL_WATTS=93  PERF_FPPT_WATTS=97  PERF_SPPT_WATTS=105  PERF_APU_PPT_WATTS=97
PERF_FAN_CPU_T/P 与 PERF_FAN_GPU_T/P = Windows G-Helper 8 点曲线
```
`install.sh` 会停用旧服务、安装 `gz302ea-ctrl.service`（enabled + active）；有 gcc 时还会编译安装标准接口层 `gz302ea-sched`（daemon + `gz302ea-ctl` CLI，静态优先、失败回退动态），无 gcc 则跳过、装好后重跑即可。

### 5. 验收
```bash
sudo /usr/local/sbin/gz302ea-ctrl.sh status
cat /sys/module/nvme_core/parameters/default_ps_max_latency_us   # 0
cat /sys/module/amdgpu/parameters/no_vpe_idle_pg                 # 1
systemctl is-active gz302ea-sched                                # active（若装了 sched）
gz302ea-ctl status | head -8                                    # 遥测 JSON，读回值应与脚本 status 一致
```
期望：`platform_profile=performance(ttp=1)`、PM table `SPL≈93/fPPT=97/sPPT=105/APU=97`、`Tctl=99`、CPU CO=-30、GPU CO=-15（SMU `0x20` 读回 `arg=0xfff1`；历史验收曾用 CPU -55 / GPU -10、-20）、`pwm_enable=1/1`；`gz302ea-sched` active 且 `gz302ea-ctl status` 正常返回。

## 回滚
- `/root/amdgpu.ko.zst.orig`：原版 `amdgpu.ko.zst` 备份；拷回后 `mkinitcpio -P` + 移除启动参数 + 重启。
- `/root/gz302ea-ctrl-legacy-backup/`：旧服务与脚本备份。
- `sudo sh uninstall.sh`：卸载控制器并恢复默认。

## 附：关键文件
| 文件 | 用途 |
|---|---|
| `gz302ea-ctrl.sh` / `gz302ea-menu` | 零 Python 依赖主程序与 TUI 菜单 |
| `install.sh` / `uninstall.sh` | 部署与回滚 |
| `sched/gz302ea-sched.c` / `sched/gz302ea-ctl.c` | 标准接口层 daemon 与 CLI（C，install.sh 编译） |
| `docs/api.md` | 标准接口协议权威定义（安装至 /usr/local/share/doc/gz302ea-ctrl/） |
| `patches/no_vpe_idle_pg.patch` | 内核 VPE 电源门控补丁 |
| `scripts/build-amdgpu-patched.sh` | 补丁模块一键复刻脚本 |
| `docs/SMU竞态-深度分析报告.md` | 全部 A/B 实测、上游依据、全故障链与归因修正 |
| `ab-group.sh` / `ab-group.service` | 历史分组 A/B 测试框架（仅研究用） |
