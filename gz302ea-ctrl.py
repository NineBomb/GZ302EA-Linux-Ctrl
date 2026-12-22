#!/usr/bin/env python3
"""
GZ302EA-Linux-Ctrl
==================
ASUS ROG Flow Z13 (GZ302EA) / Ryzen AI MAX+ 395 (Strix Halo) Linux 开机性能与风扇控制。

单档设计（performance）：
  - platform_profile = performance （同步 amd-pmf + asus-wmi 两个 provider）
  - CPU governor / EPP = performance
  - PPT (SPL / sPPT / fPPT) = 140 W，APU PPT (ppt_apu_sppt) = 140 W
  - CPU CO = -40，GPU CO = -10，Tctl = 99 °C  （ryzen_smu sysfs）
  - CPU/GPU 8 点风扇曲线（Windows G-Helper 参数换算），pwm_enable = 1

所有数值均来自本机实测；GPU CO 硬钳制在 -26..0（满频 2900MHz 极限 -26，-27 会失稳）。
ryzen_smu 的响应码对未知命令也可能返回 0x01，因此关键写入均做「写入 + 读回」校验。

用法：
  gz302ea-ctrl.py [apply|status|reset|fan|smu|profile] [--dry-run] [--config PATH]
"""

import argparse
import glob
import json
import os
import struct
import sys
import time

SMU_DIR = "/sys/kernel/ryzen_smu_drv"
ASUS_WMI = "/sys/devices/platform/asus-nb-wmi"
PLATFORM_PROFILE = "/sys/firmware/acpi/platform_profile"
CPUFREQ_POLICY = "/sys/devices/system/cpu/cpufreq/policy*"
FAN_BACKUP = "/etc/gz302ea-ctrl.fan.backup"
DEFAULT_CONFIG = "/etc/gz302ea-ctrl.conf"
LOG_FILE = "/var/log/gz302ea-ctrl.log"
STATE_FILE = "/var/lib/gz302ea-ctrl/state.json"

# SMU 命令（Strix Halo）
RSMU_SET_GPU_CO = 0x1F
RSMU_GET_GPU_CO = 0x20
MP1_SET_CPU_CO_ALL = 0x4C
MP1_SET_TCTL = 0x19
MP1_SET_APU_SLOW = 0x23

# PM table version 0x0064020C 已知偏移
PM_STAPM_LIMIT = 0x000
PM_STAPM_VALUE = 0x004
PM_FAST_LIMIT = 0x008
PM_SLOW_LIMIT = 0x010
PM_APU_SLOW_LIMIT = 0x018
PM_TCTL_LIMIT = 0x048
PM_VDDGFX = 0x54C
PM_GFXTEMP = 0x550
PM_GFXCLK = 0x558

DEFAULTS = {
    "profile": "performance",
    "governor": "performance",
    "epp": "performance",
    "ppt_watts": 140,
    "apu_ppt_watts": 140,
    "cpu_co": -40,
    "gpu_co": -10,
    "tctl": 99,
    "fan_cpu": {
        "temp": [39, 49, 58, 65, 73, 82, 90, 103],
        "pwm": [0, 0, 0, 23, 74, 178, 255, 255],
    },
    "fan_gpu": {
        "temp": [39, 49, 59, 66, 75, 83, 90, 100],
        "pwm": [0, 0, 0, 18, 82, 186, 255, 255],
    },
}

# 安全范围，防止误写导致黑屏/死机
LIMITS = {
    "gpu_co": (-26, 0),
    "cpu_co": (-60, 0),
    "tctl": (80, 100),
    "ppt_watts": (5, 150),
    "apu_ppt_watts": (5, 150),
}


class CtlError(Exception):
    pass


def log(msg):
    line = "[gz302ea-ctrl] %s" % msg
    print(line, flush=True)
    try:
        with open(LOG_FILE, "a", encoding="utf-8") as f:
            f.write(time.strftime("%Y-%m-%d %H:%M:%S ") + line + "\n")
    except OSError:
        pass


def write_text(path, value, dry=False):
    if dry:
        log("DRY-RUN write %s = %s" % (path, value))
        return
    try:
        with open(path, "w", encoding="ascii") as f:
            f.write(str(value))
    except PermissionError:
        raise CtlError("权限不足，无法写入 %s（需要 root）" % path)
    except OSError as e:
        raise CtlError("写入 %s 失败: %s" % (path, e))


def read_text(path, default=None):
    try:
        with open(path, "r", encoding="ascii") as f:
            return f.read().strip()
    except OSError:
        return default


def read_float(path):
    v = read_text(path)
    return float(v) if v is not None else None


def read_int(path):
    v = read_text(path)
    try:
        return int(float(v))
    except (TypeError, ValueError):
        return None


def load_config(path):
    cfg = json.loads(json.dumps(DEFAULTS))
    if not os.path.isfile(path):
        return cfg
    try:
        with open(path, "r", encoding="utf-8") as f:
            user = json.load(f)
    except (OSError, ValueError) as e:
        raise CtlError("配置文件 %s 解析失败: %s" % (path, e))
    for key in ("profile", "governor", "epp", "ppt_watts", "apu_ppt_watts", "cpu_co", "gpu_co", "tctl"):
        if key in user:
            cfg[key] = user[key]
    for key in ("fan_cpu", "fan_gpu"):
        if key in user and isinstance(user[key], dict):
            for sub in ("temp", "pwm"):
                if sub in user[key]:
                    cfg[key][sub] = user[key][sub]
    return cfg


def load_state():
    try:
        with open(STATE_FILE, "r", encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def save_state(**kv):
    try:
        os.makedirs(os.path.dirname(STATE_FILE), exist_ok=True)
        st = load_state()
        st.update(kv)
        with open(STATE_FILE, "w", encoding="utf-8") as f:
            json.dump(st, f)
    except OSError:
        pass


def clamp(name, value):
    lo, hi = LIMITS[name]
    value = int(value)
    if not lo <= value <= hi:
        raise CtlError("%s=%d 超出安全范围 [%d, %d]" % (name, value, lo, hi))
    return value


def wait_smu(timeout=10.0):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if os.path.isfile(SMU_DIR + "/smu_args") and os.path.isfile(SMU_DIR + "/rsmu_cmd"):
            return True
        time.sleep(0.2)
    return False


def smu(cmd, arg0=0, channel="rsmu", wait=0.3, dry=False):
    args = struct.pack("<IIIIII", arg0 & 0xFFFFFFFF, 0, 0, 0, 0, 0)
    if dry:
        log("DRY-RUN SMU %s cmd=0x%02X arg0=0x%08X" % (channel, cmd, arg0 & 0xFFFFFFFF))
        return 0x01
    try:
        with open(SMU_DIR + "/smu_args", "wb") as f:
            f.write(args)
        with open(SMU_DIR + "/" + channel + "_cmd", "wb") as f:
            f.write(struct.pack("<I", cmd))
        time.sleep(wait)
        with open(SMU_DIR + "/" + channel + "_cmd", "rb") as f:
            return struct.unpack("<I", f.read(4))[0]
    except PermissionError:
        raise CtlError("权限不足，无法访问 ryzen_smu（需要 root）")
    except OSError as e:
        raise CtlError("SMU 通信失败: %s" % e)


def pm_float(offset):
    try:
        with open(SMU_DIR + "/pm_table", "rb") as f:
            f.seek(offset)
            return struct.unpack("<f", f.read(4))[0]
    except OSError:
        return None


def gpu_margin_arg(margin):
    """ZenStates-Core Utils.MakePsmMarginArg: PSMU GPU CO 编码"""
    offset = 0x100000 if margin < 0 else 0
    return (offset + margin) & 0xFFFF


def get_gpu_co():
    smu(RSMU_GET_GPU_CO, 0, "rsmu")
    try:
        with open(SMU_DIR + "/smu_args", "rb") as f:
            raw = struct.unpack_from("<I", f.read(24), 0)[0]
    except OSError as e:
        raise CtlError("读取 GPU CO 失败: %s" % e)
    if raw > 0x7FFFFFFF:
        return raw - 0x100000000
    low = raw & 0xFFFF
    return low - 0x10000 if low >= 0x8000 else low


def set_gpu_co(margin, dry=False):
    margin = clamp("gpu_co", margin)
    rsp = smu(RSMU_SET_GPU_CO, gpu_margin_arg(margin), "rsmu", dry=dry)
    if dry:
        return True
    time.sleep(0.4)
    rb = get_gpu_co()
    if rb != margin:
        raise CtlError("GPU CO 写回校验失败: 目标 %d，读回 %d (rsp=0x%02X)" % (margin, rb, rsp))
    save_state(gpu_co=margin)
    log("GPU CO = %d (arg=0x%04X, 读回 OK)" % (margin, gpu_margin_arg(margin)))
    return True


def set_cpu_co(margin, dry=False):
    margin = clamp("cpu_co", margin)
    arg = (0x100000 - ((-margin) & 0xFFFFFFFF)) & 0xFFFFFFFF
    rsp = smu(MP1_SET_CPU_CO_ALL, arg, "mp1_smu", dry=dry)
    if not dry:
        save_state(cpu_co=margin)
        log("CPU CO = %d (MP1 0x4C arg=0x%08X, rsp=0x%02X, 无专用读回命令)" % (margin, arg, rsp))
    return True


def set_tctl(temp, dry=False):
    temp = clamp("tctl", temp)
    rsp = smu(MP1_SET_TCTL, temp, "mp1_smu", dry=dry)
    if dry:
        return True
    time.sleep(0.2)
    actual = pm_float(PM_TCTL_LIMIT)
    if actual is None or abs(actual - temp) > 1.5:
        raise CtlError("Tctl 校验失败: 目标 %d°C，PM table 0x48=%s (rsp=0x%02X)"
                       % (temp, actual, rsp))
    log("Tctl = %d°C (PM table 读回 %.1f°C)" % (temp, actual))
    return True


def set_ppt(watts, dry=False):
    watts = clamp("ppt_watts", watts)
    for name in ("ppt_pl1_spl", "ppt_pl2_sppt", "ppt_fppt"):
        write_text(ASUS_WMI + "/" + name, watts, dry=dry)
    if dry:
        return True
    # PM table 更新有延迟，轮询等待最多 6 秒
    limits = {}
    deadline = time.time() + 6.0
    while time.time() < deadline:
        limits = {
            "SPL": pm_float(PM_STAPM_LIMIT),
            "fPPT": pm_float(PM_FAST_LIMIT),
            "sPPT": pm_float(PM_SLOW_LIMIT),
        }
        if all(v is not None and abs(v - watts) <= 2.0 for v in limits.values()):
            break
        time.sleep(0.25)
    for k, v in limits.items():
        if v is None or abs(v - watts) > 2.0:
            raise CtlError("PPT %s 校验失败: 目标 %dW，PM table=%s" % (k, watts, v))
    log("PPT SPL/fPPT/sPPT = %dW (PM table 读回 %s)"
        % (watts, ", ".join("%s=%.1fW" % (k, v) for k, v in limits.items())))
    return True


def set_apu_ppt(watts, dry=False):
    """APU slow 功耗墙：SMU MP1 0x23 (mW)，与 G-Helper SetApuSlow 一致。

    asus-wmi 的 ppt_apu_sppt sysfs 硬上限 130W（超过返回 EINVAL），
    因此以 SMU 直写为准，PM table 0x018 校验；sysfs 仅在 <=130W 时同步缓存。
    """
    watts = clamp("apu_ppt_watts", watts)
    path = ASUS_WMI + "/ppt_apu_sppt"
    if watts <= 130 and os.path.isfile(path):
        try:
            write_text(path, watts, dry=dry)
        except CtlError:
            pass  # 缓存同步失败不影响 SMU 直写
    rsp = smu(MP1_SET_APU_SLOW, watts * 1000, "mp1_smu", dry=dry)
    if dry:
        return True
    deadline = time.time() + 6.0
    actual = None
    while time.time() < deadline:
        actual = pm_float(PM_APU_SLOW_LIMIT)
        if actual is not None and abs(actual - watts) <= 2.0:
            break
        time.sleep(0.25)
    if actual is None or abs(actual - watts) > 2.0:
        raise CtlError("APU PPT 校验失败: 目标 %dW，PM table 0x18=%s (rsp=0x%02X)"
                       % (watts, actual, rsp))
    log("APU PPT (MP1 0x23) = %dW (PM table 0x18 读回 %.1fW)" % (watts, actual))
    return True


def set_platform_profile(profile, dry=False):
    allowed = ("quiet", "balanced", "performance")
    if profile not in allowed:
        raise CtlError("不支持的 platform_profile: %s" % profile)
    write_text(PLATFORM_PROFILE, profile, dry=dry)
    if dry:
        return True
    rb = read_text(PLATFORM_PROFILE)
    if rb != profile:
        raise CtlError("platform_profile 校验失败: 目标 %s，读回 %s" % (profile, rb))
    log("platform_profile = %s (throttle_thermal_policy=%s)"
        % (profile, read_text(ASUS_WMI + "/throttle_thermal_policy")))
    return True


def set_cpufreq(governor, epp, dry=False):
    policies = sorted(glob.glob(CPUFREQ_POLICY))
    if not policies:
        log("未找到 cpufreq policy，跳过 governor/EPP")
        return
    for p in policies:
        write_text(p + "/scaling_governor", governor, dry=dry)
        epp_path = p + "/energy_performance_preference"
        if os.path.isfile(epp_path):
            write_text(epp_path, epp, dry=dry)
    if not dry:
        log("cpufreq governor/EPP = %s/%s (%d policies)" % (governor, epp, len(policies)))


def find_hwmon(name):
    for h in sorted(glob.glob("/sys/class/hwmon/hwmon*")):
        if read_text(h + "/name") == name:
            return h
    return None


def fan_nodes():
    curve = find_hwmon("asus_custom_fan_curve")
    reading = find_hwmon("asus")
    if not curve:
        raise CtlError("未找到 hwmon 设备 asus_custom_fan_curve（asus-wmi 未加载？）")
    return curve, reading


def backup_fan_curve(force=False):
    curve, _ = fan_nodes()
    if os.path.isfile(FAN_BACKUP) and not force:
        return False
    lines = []
    for n in (1, 2):
        for i in range(1, 9):
            for kind in ("temp", "pwm"):
                key = "pwm%d_auto_point%d_%s" % (n, i, kind)
                lines.append("%s=%s" % (key, read_text(curve + "/" + key, "")))
    try:
        with open(FAN_BACKUP, "w", encoding="ascii") as f:
            f.write("\n".join(lines) + "\n")
    except OSError as e:
        raise CtlError("备份风扇曲线失败: %s" % e)
    log("已备份出厂风扇曲线到 %s" % FAN_BACKUP)
    return True


def apply_fan_curve(cfg, dry=False):
    curve, _ = fan_nodes()
    backup_fan_curve()
    for n, key in ((1, "fan_cpu"), (2, "fan_gpu")):
        temps = cfg[key]["temp"]
        pwms = cfg[key]["pwm"]
        if len(temps) != 8 or len(pwms) != 8:
            raise CtlError("%s 曲线必须包含 8 个温度点与 8 个 PWM 点" % key)
        for i in range(8):
            write_text("%s/pwm%d_auto_point%d_temp" % (curve, n, i + 1), temps[i], dry=dry)
            write_text("%s/pwm%d_auto_point%d_pwm" % (curve, n, i + 1), pwms[i], dry=dry)
    # 关键: pwm_enable=1 才是启用自定义曲线，2/3 会禁用
    for n in (1, 2):
        write_text("%s/pwm%d_enable" % (curve, n), 1, dry=dry)
    if dry:
        return True
    for n, key in ((1, "fan_cpu"), (2, "fan_gpu")):
        for i in range(8):
            t = read_int("%s/pwm%d_auto_point%d_temp" % (curve, n, i + 1))
            p = read_int("%s/pwm%d_auto_point%d_pwm" % (curve, n, i + 1))
            if t != cfg[key]["temp"][i] or p != cfg[key]["pwm"][i]:
                raise CtlError("风扇曲线 %s pt%d 校验失败" % (key, i + 1))
        if read_int("%s/pwm%d_enable" % (curve, n)) != 1:
            raise CtlError("pwm%d_enable 未生效" % n)
    log("风扇曲线已应用（CPU/GPU 各 8 点，pwm1_enable=pwm2_enable=1）")
    return True


def restore_fan_curve(dry=False):
    curve, _ = fan_nodes()
    if not os.path.isfile(FAN_BACKUP):
        raise CtlError("无风扇曲线备份 %s" % FAN_BACKUP)
    with open(FAN_BACKUP, "r", encoding="ascii") as f:
        for line in f:
            if "=" not in line:
                continue
            k, v = line.strip().split("=", 1)
            if k.startswith("pwm") and "auto_point" in k and v:
                write_text(curve + "/" + k, v, dry=dry)
    for n in (1, 2):
        write_text("%s/pwm%d_enable" % (curve, n), 1, dry=dry)
    log("已从 %s 恢复风扇曲线" % FAN_BACKUP)


def fan_full(dry=False):
    curve, _ = fan_nodes()
    for n in (1, 2):
        for i in range(1, 9):
            write_text("%s/pwm%d_auto_point%d_temp" % (curve, n, i), 30, dry=dry)
            write_text("%s/pwm%d_auto_point%d_pwm" % (curve, n, i), 255, dry=dry)
        write_text("%s/pwm%d_enable" % (curve, n), 1, dry=dry)
    log("风扇已设为 30°C→100% 全速（临时调试用；EC 低温仍可能强制停转）")


def cmd_apply(cfg, dry=False):
    log("=== 应用 GZ302EA 单档（performance）配置%s ===" % (" [DRY-RUN]" if dry else ""))
    if not dry and not wait_smu():
        raise CtlError("ryzen_smu 节点未就绪（/sys/kernel/ryzen_smu_drv/smu_args）")
    set_platform_profile(cfg["profile"], dry=dry)
    set_cpufreq(cfg["governor"], cfg["epp"], dry=dry)
    set_ppt(cfg["ppt_watts"], dry=dry)
    set_apu_ppt(cfg["apu_ppt_watts"], dry=dry)
    set_cpu_co(cfg["cpu_co"], dry=dry)
    set_gpu_co(cfg["gpu_co"], dry=dry)   # 开机 early，GPU 空闲时改 CO
    set_tctl(cfg["tctl"], dry=dry)
    apply_fan_curve(cfg, dry=dry)
    log("=== 应用完成 ===")
    if not dry:
        cmd_status(cfg)


def cmd_status(cfg):
    curve, reading = fan_nodes()
    print("=== GZ302EA 状态 ===")
    print("  platform_profile : %s  (ttp=%s)"
          % (read_text(PLATFORM_PROFILE), read_text(ASUS_WMI + "/throttle_thermal_policy")))
    gov = glob.glob(CPUFREQ_POLICY)
    if gov:
        print("  governor / EPP   : %s / %s"
              % (read_text(gov[0] + "/scaling_governor"),
                 read_text(gov[0] + "/energy_performance_preference")))
    print("  PPT (asus-wmi)   : SPL=%s sPPT=%s fPPT=%s APU=%s  [开机未写入时为占位值 5，以 PM table 为准]"
          % tuple(read_text(ASUS_WMI + "/" + k) for k in
                  ("ppt_pl1_spl", "ppt_pl2_sppt", "ppt_fppt", "ppt_apu_sppt")))
    print("  PPT (PM table)   : limit SPL=%.1fW fPPT=%.1fW sPPT=%.1fW APU=%.1fW | 当前 %.1fW"
          % (pm_float(PM_STAPM_LIMIT) or 0, pm_float(PM_FAST_LIMIT) or 0,
             pm_float(PM_SLOW_LIMIT) or 0, pm_float(PM_APU_SLOW_LIMIT) or 0,
             pm_float(PM_STAPM_VALUE) or 0))
    print("  Tctl (PM table)  : %.1f°C" % (pm_float(PM_TCTL_LIMIT) or 0))
    if os.path.isfile(SMU_DIR + "/smu_args"):
        st = load_state()
        print("  CPU CO           : %d  (MP1 0x4C，无读回命令，取最近写入记录)"
              % st.get("cpu_co", cfg["cpu_co"]))
        gpu_rb = get_gpu_co()
        print("  GPU CO           : %d  (arg=0x%04X，SMU 0x20 读回)" % (gpu_rb, gpu_margin_arg(gpu_rb)))
        print("  GPU              : %.4fV  %.0fMHz  %.1f°C"
              % (pm_float(PM_VDDGFX) or 0, pm_float(PM_GFXCLK) or 0, pm_float(PM_GFXTEMP) or 0))
    else:
        print("  GPU CO           : ryzen_smu 未就绪")
    print("  pwm_enable       : pwm1=%s pwm2=%s (1=自定义曲线生效)"
          % (read_text(curve + "/pwm1_enable"), read_text(curve + "/pwm2_enable")))
    if reading:
        print("  风扇转速         : CPU=%s RPM  GPU=%s RPM"
              % (read_text(reading + "/fan1_input"), read_text(reading + "/fan2_input")))
    for n, label in ((1, "CPU"), (2, "GPU")):
        pts = []
        for i in range(1, 9):
            t = read_text("%s/pwm%d_auto_point%d_temp" % (curve, n, i))
            p = read_text("%s/pwm%d_auto_point%d_pwm" % (curve, n, i))
            pts.append("%s°C→%s" % (t, p))
        print("  风扇曲线 %-3s     : %s" % (label, " ".join(pts)))


def cmd_reset(dry=False):
    log("=== 重置为安全默认 ===")
    restore_fan_curve(dry=dry)
    set_gpu_co(0, dry=dry)
    set_cpu_co(0, dry=dry)
    set_tctl(95, dry=dry)
    set_platform_profile("balanced", dry=dry)
    log("完成（PPT 未改动；保留当前功耗墙）")


def main():
    ap = argparse.ArgumentParser(description="GZ302EA Linux 性能/功耗/风扇控制")
    ap.add_argument("command", nargs="?", default="apply",
                    choices=["apply", "status", "reset", "fan", "smu", "profile"])
    ap.add_argument("args", nargs="*")
    ap.add_argument("--config", default=DEFAULT_CONFIG)
    ap.add_argument("--dry-run", action="store_true")
    ns = ap.parse_args()

    try:
        cfg = load_config(ns.config)
        if ns.command == "apply":
            cmd_apply(cfg, ns.dry_run)
        elif ns.command == "status":
            cmd_status(cfg)
        elif ns.command == "reset":
            cmd_reset(ns.dry_run)
        elif ns.command == "profile":
            if ns.args and ns.args[0] in ("quiet", "balanced", "performance"):
                set_platform_profile(ns.args[0], ns.dry_run)
            else:
                print("当前档位: %s" % read_text(PLATFORM_PROFILE))
        elif ns.command == "fan":
            sub = ns.args[0] if ns.args else "show"
            if sub == "show":
                cmd_status(cfg)
            elif sub == "backup":
                backup_fan_curve(force=True)
            elif sub == "restore":
                restore_fan_curve(ns.dry_run)
            elif sub == "full":
                fan_full(ns.dry_run)
            else:
                raise CtlError("fan 子命令: show|backup|restore|full")
        elif ns.command == "smu":
            if len(ns.args) < 2:
                raise CtlError("用法: smu <gpu-co|cpu-co|tctl|ppt|apu-ppt> <数值>")
            item, val = ns.args[0], int(ns.args[1])
            if item == "gpu-co":
                set_gpu_co(val, ns.dry_run)
            elif item == "cpu-co":
                set_cpu_co(val, ns.dry_run)
            elif item == "tctl":
                set_tctl(val, ns.dry_run)
            elif item == "ppt":
                set_ppt(val, ns.dry_run)
            elif item == "apu-ppt":
                set_apu_ppt(val, ns.dry_run)
            else:
                raise CtlError("smu 项目: gpu-co|cpu-co|tctl|ppt|apu-ppt")
    except CtlError as e:
        log("ERROR: %s" % e)
        return 1
    except KeyboardInterrupt:
        return 130
    return 0


if __name__ == "__main__":
    sys.exit(main())
