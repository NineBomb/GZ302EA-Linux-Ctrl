# gz302ea-sched 标准接口协议（V1）

> 常驻后端 `gz302ea-sched`（C 单二进制）把 `gz302ea-ctrl.sh` 的全部能力转成标准
> JSON-lines 协议暴露给上层（CLI / agent / 脚本 / 未来 Web）。
> 本文是协议权威定义；安装于 `/usr/local/share/doc/gz302ea-ctrl/api.md`。

## 1. 传输

- **Unix socket**：`/run/gz302ea-sched/sock`（`SCHED_SOCKET` 可改；默认权限 0666）
- **JSON lines**：一行一个请求，一行一个响应；请求以 `\n` 终结
- 每连接一个请求；daemon 串行处理（写操作天然串行化，避免 SMU 并发竞态）
- 长操作（apply 等）可持续数秒（脚本内 SMU 等待/校验），客户端阻塞等待即可

## 2. 设计原则（实现约束）

1. **瘦后端**：daemon 不实现硬件逻辑——所有**写入**复用
   `/usr/local/sbin/gz302ea-ctrl.sh <子命令>`（保留写后校验闭环与 `die` 语义）；
   **遥测/读回**直接读 sysfs（PM table float32 解码、SMU mailbox、hwmon）。
2. **红线守卫**（daemon 层强制，上层不必记规则）：
   - GPU CO ∈ [-26, 0]（-27 满频算错死机）；CPU CO ∈ [-60, 0]；Tctl ∈ [80, 100]；PPT ∈ [5, 150]W
   - `gpu_busy_percent` > `SCHED_BUSY_THRESHOLD`（默认 30）时拒绝：
     `set gpu-co` / `set cpu-co` / `set platform-profile` / `profile` / `apply` / `reset`
     （红线：3 次死机均发生在带载改写 PSMU 电压曲线瞬间）
   - busy 读不到时 fail-open（放行），文档化行为
3. **配置独立**：`/etc/gz302ea-sched.conf`。不与 `/etc/gz302ea-ctrl.conf` 混用——
   菜单 `save_conf()` 按固定键列表整文件重写，未知键会被吃掉。
4. **单写者**：暂不加锁。人工脚本/TUI 与 daemon 并发写为 last-writer-wins；
   两条路径都带写后校验，最终收敛于最后一次写入。
5. **TUI 冻结**：`gz302ea-menu.sh` 不接 daemon；其 source + 函数调用契约保持有效
   （`gz302ea-ctrl.sh` 双身份不变）。`gz302ea-ctl` 是唯一新前端。
6. **日志**：daemon 走 journald（`journalctl -t gz302ea-sched` 或 `-u gz302ea-sched`）；
   脚本写入日志仍在 `/var/log/gz302ea-ctrl.log`。
7. **状态**：CPU CO 最近写入记录仍在 `/var/lib/gz302ea-ctrl/state.conf`（脚本维护）；
   可选后台遥测采样追加 `/var/lib/gz302ea-ctrl/telemetry.jsonl`。

## 3. 请求 schema

平面 JSON（无嵌套）。所有写命令支持 `"dry": true`（透传脚本 `--dry-run`，只演练）。

| cmd | 附加字段 | 说明 |
|---|---|---|
| `status` / `telemetry` | — | 只读遥测（两者等价，见 §5） |
| `profile` | `tier`: performance\|balanced\|quiet | 整套切档：platform_profile + PPT 四件套 + 风扇曲线（档位值取自 `SCHED_CONF` 的 PERF_/BAL_/QUIET_ 键）。带载拒绝 |
| `set` | `what`: 见下表 | 单项设置 |
| `fan` | `action`: full\|restore | 全速 / 恢复出厂曲线 |
| `apply` | — | 按 `SCHED_CONF` 整套应用（脚本 monolithic apply）。带载拒绝 |
| `reset` | — | 恢复安全默认（脚本 reset）。带载拒绝 |
| `help` | — | 命令列表 |

`set` 的 `what` 取值：

| what | 值字段 | 范围 | 读回 |
|---|---|---|---|
| `gpu-co` | `value`: int | [-26, 0] | SMU 0x20 实时读回 |
| `cpu-co` | `value`: int | [-60, 0] | 无 SMU 读回（state.conf 记录） |
| `tctl` | `value`: int | [80, 100] | PM table 0x048 |
| `ppt` | `spl`/`fppt`/`sppt`: int | 各 [5, 150] | PM table 0x000/0x008/0x010 |
| `apu-ppt` | `value`: int | [5, 150] | PM table 0x018 |
| `platform-profile` | `value`: quiet\|balanced\|performance | — | sysfs 读回 |
| `governor` | `value`: 字符串；`epp`: 可选字符串 | 内核校验 | sysfs 读回 |
| `fan-curve` | `cpu-t`/`cpu-p`/`gpu-t`/`gpu-p`: 各 8 个空格分隔整数（pwm ∈ [0,255]） | — | 写后脚本逐点校验 |

## 4. 响应 schema

```json
{"ok": true,  "cmd": "...", "data": { ... }}
{"ok": false, "cmd": "...", "error_type": "...", "error": "人读信息"}
```

`error_type`：

| 值 | 含义 |
|---|---|
| `bad_request` | 缺字段/取值非法（daemon 拒绝，未触硬件） |
| `out_of_range` | 数值超红线范围（daemon 拒绝） |
| `under_load` | GPU 带载守卫拒绝（等待空闲或调 `SCHED_BUSY_THRESHOLD`） |
| `not_ready` | 依赖未就绪（ryzen_smu sysfs 缺失 / 配置缺档位值） |
| `exec_failed` | 脚本执行失败（`error` 为脚本 ERROR 行原文） |
| `internal` | daemon 内部错误（popen 失败等） |

写命令成功时 `data` 含对应读回值（见 §3 表）；dry-run 时 `data` 附 `"dry_run": true`。
`profile` / `fan-curve` / `fan` / `apply` / `reset` 成功时 `data` 为完整遥测对象（§5）。

## 5. 遥测对象（status / telemetry 的 data）

```json
{
  "ts": "2026-12-28T05:12:33+0800",
  "platform_profile": "performance",
  "ttp": 1,
  "governor": "performance",
  "epp": "performance",
  "cpu_co_written": -30,
  "gpu_co": -15,
  "expected_gpu_co": -15,
  "revert_suspect": false,
  "tctl_limit_c": 99.0,
  "ppt_w": { "spl": 93, "fppt": 97.0, "sppt": 105.0, "apu": 97.0, "stapm": 94.7, "current": 12.4 },
  "gpu": { "vddgfx_v": 0.912, "gfxclk_mhz": 400.0, "gfxtemp_c": 45.1, "busy_percent": 0 },
  "cpu_temp_c": 51.8,
  "fan_rpm": { "cpu": 0, "gpu": 0 },
  "pwm_enable": [1, 1],
  "fan_curve": {
    "cpu_t": [39, 49, 58, 65, 73, 82, 90, 103],
    "cpu_p": [0, 0, 0, 23, 74, 178, 255, 255],
    "gpu_t": [39, 49, 59, 66, 75, 83, 90, 100],
    "gpu_p": [0, 0, 0, 18, 82, 186, 255, 255]
  },
  "smu_ready": true
}
```

- `ppt_w.spl` 以 asus-wmi 读回为准（整数瓦，反映写入值）；`stapm` 为 PM table 0x000
  （随皮肤温度动态漂移，仅参考，不作 SPL 判据——见脚本 `set_ppt` 校验注释）
- 其余功率/电压/频率/温度为 PM table float32 解码（毫单位 → 一位小数）；读不到为 `null`
- `cpu_co_written`：脚本 state.conf 的最近写入记录（CPU CO 无读回命令）
- `gpu_co`：SMU 0x20 实时读回；ryzen_smu 未就绪为 `null`
- `expected_gpu_co` / `revert_suspect`：state.conf 期望值与运行态读回；两者背离时
  `revert_suspect=true`——SMU 限值被回默认（开机固件默认推送竞态 / amdgpu fault
  reinit 的伴生信号，2026-12-28 取证）。daemon 每 60s 心跳检查，翻转时写 journald
  WARNING。**这是告警信号：应先查 `dmesg` amdgpu fault/reset，勿在负载期盲写 CO。**
- `cpu_temp_c`：k10temp `temp1_input`（Tctl 真温度）；`gpu.gpu` 温度来自 PM table

## 6. CLI（gz302ea-ctl）

```bash
gz302ea-ctl status                        # 只读遥测（美化 JSON）
gz302ea-ctl telemetry
gz302ea-ctl profile balanced             # 整套切档
gz302ea-ctl set gpu-co -20               # 单项（响应含 SMU 读回）
gz302ea-ctl set cpu-co -30
gz302ea-ctl set tctl 99
gz302ea-ctl set ppt 93 97 105
gz302ea-ctl set apu-ppt 97
gz302ea-ctl set platform-profile quiet
gz302ea-ctl set governor powersave balance_performance
gz302ea-ctl set fan-curve "39 49 58 65 73 82 90 103" "0 0 0 23 74 178 255 255" \
                             "39 49 59 66 75 83 90 100" "0 0 0 18 82 186 255 255"
gz302ea-ctl fan full
gz302ea-ctl fan restore
gz302ea-ctl apply                        # 整套应用
gz302ea-ctl reset
gz302ea-ctl --dry-run apply              # 演练
gz302ea-ctl raw '{"cmd":"status"}'       # 原样 JSON
gz302ea-ctl --socket /run/gz302ea-sched/sock status
```

退出码：`0` = ok:true；`1` = ok:false；`2` = 连接/用法错误。
脚本/agent 集成建议直接解析 JSON（`gz302ea-ctl raw` 或自行连 socket）。

## 7. daemon 配置（/etc/gz302ea-sched.conf）

| 键 | 默认 | 说明 |
|---|---|---|
| `SCHED_SOCKET` | `/run/gz302ea-sched/sock` | Unix socket 路径 |
| `SCHED_SOCKET_MODE` | `0666` | socket 权限（八进制） |
| `SCHED_CTRL_SCRIPT` | `/usr/local/sbin/gz302ea-ctrl.sh` | 硬件原语脚本 |
| `SCHED_CONF` | `/etc/gz302ea-ctrl.conf` | 档位配置（PERF/BAL/QUIET 来源） |
| `SCHED_BUSY_THRESHOLD` | `30` | 带载守卫阈值（gpu_busy_percent > 阈值拒绝）；0=关 |
| `SCHED_TELEMETRY_INTERVAL_S` | `0` | 后台采样间隔秒；0=关 |
| `SCHED_TELEMETRY_MAX_BYTES` | `4194304` | 采样文件上限（超限清空保留最新） |
| `SCHED_STATE_DIR` | `/var/lib/gz302ea-ctrl` | 状态目录 |

改配置后 `systemctl restart gz302ea-sched`。

## 8. systemd

- `gz302ea-sched.service`：Type=simple，`After=gz302ea-ctrl.service`（开机 oneshot 先应用，
  daemon 后启动接管运行时），`Restart=on-failure`，`RuntimeDirectory=gz302ea-sched`
- 开机链 `gz302ea-ctrl.service` + `retry.conf` **原样保留**，daemon 不依赖其成功
  （仅排序）；daemon 崩溃不影响开机配置
- `install.sh` 有 gcc 时自动编译安装（静态优先，失败回退动态）；无 gcc 跳过，
  装好后重跑 `install.sh` 即可

## 9. 后续（不在 V1）

调度/定时器/触发器（负载联动切档、cron 式任务）、工作负载钩子（crucible 联动）、
Web 面板、flock 单写者锁。协议已为扩展预留：新增 cmd 字段即可，响应 schema 不变。