#!/usr/bin/env bash
# GZ302EA SMU 竞态分组 A/B 测试脚本（零 Python 依赖）
# 用法: ab-group.sh [B0|G1|G2|G3|G4|G5]
#   B0  纯基线：ttp=0、governor=powersave、出厂风扇、无 ryzen_smu、无 PPT/CO/Tctl
#   G1  仅 cpufreq：governor/EPP=performance（MSR/EPP 路径）
#   G2  仅 WMI 风扇曲线：8 点 + pwm_enable=1
#   G3  仅 asus-wmi PPT：SPL=93 fPPT=97 sPPT=105 APU=97
#   G4  仅 ryzen_smu 直写：CPU CO=-40 GPU CO=-10 Tctl=99 APU slow=97
#   G5  仅 platform_profile=performance（ttp=1，已知阳性对照）
set -u
GRP_FILE=/etc/ab-group.txt
LOG=/var/log/ab-group.log
SMU=/sys/kernel/ryzen_smu_drv
WMI=/sys/devices/platform/asus-nb-wmi
CURVE=''
for h in /sys/class/hwmon/hwmon*; do
  [[ "$(cat "$h/name" 2>/dev/null)" == "asus_custom_fan_curve" ]] && CURVE=$h && break
done

log() { printf '%(%Y-%m-%d %H:%M:%S)T boot=%s [ab-group:%s] %s\n' -1 "$(cat /proc/sys/kernel/random/boot_id 2>/dev/null | cut -c1-8)" "${GRP:-?}" "$*" | tee -a "$LOG" 2>/dev/null || true; }

smu_cmd() {
  local cmd=$1 arg0=$2 ch=$3 h zeros='\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00'
  h=$(printf '%02x%02x%02x%02x' $((arg0 & 255)) $(((arg0 >> 8) & 255)) $(((arg0 >> 16) & 255)) $(((arg0 >> 24) & 255)))
  printf '%b%b' "\x${h:0:2}\x${h:2:2}\x${h:4:2}\x${h:6:2}" "$zeros" > "$SMU/smu_args"
  h=$(printf '%02x' "$cmd")
  printf '%b\x00\x00\x00' "\x$h" > "$SMU/${ch}_cmd"
  sleep 0.35
}

set_governor() {
  local target=$1 epp=balance_performance
  [[ "$target" == performance ]] && epp=performance
  for i in 1 2 3 4 5; do
    for p in /sys/devices/system/cpu/cpufreq/policy*; do
      echo "$target" > "$p/scaling_governor" 2>/dev/null || true
      echo "$epp" > "$p/energy_performance_preference" 2>/dev/null || true
    done
    sleep 0.4
  done
}

set_fan_curve() {
  [[ -n "$CURVE" ]] || { log "ERROR: 未找到 asus_custom_fan_curve"; return 1; }
  local ct="39 49 58 65 73 82 90 103" cp="0 0 0 23 74 178 255 255"
  local gt="39 49 59 66 75 83 90 100" gp="0 0 0 18 82 186 255 255"
  local -a t p
  read -r -a t <<< "$ct"; read -r -a p <<< "$cp"
  for ((i = 0; i < 8; i++)); do
    echo "${t[i]}" > "$CURVE/pwm1_auto_point$((i+1))_temp"
    echo "${p[i]}" > "$CURVE/pwm1_auto_point$((i+1))_pwm"
  done
  read -r -a t <<< "$gt"; read -r -a p <<< "$gp"
  for ((i = 0; i < 8; i++)); do
    echo "${t[i]}" > "$CURVE/pwm2_auto_point$((i+1))_temp"
    echo "${p[i]}" > "$CURVE/pwm2_auto_point$((i+1))_pwm"
  done
  echo 1 > "$CURVE/pwm1_enable"; echo 1 > "$CURVE/pwm2_enable"
  log "风扇曲线已应用 pwm_enable=1"
}

B0_reset() {
  # 只重置非 platform_profile 项；ttp 开机默认即 balanced/0，全程不写
  systemctl disable --now gz302ea-ctrl.service >/dev/null 2>&1 || true
  rmmod ryzen_smu >/dev/null 2>&1 || true
  echo "blacklist ryzen_smu" > /etc/modprobe.d/ryzen_smu-blacklist.conf
  set_governor powersave
  if [[ -n "$CURVE" ]]; then
    echo 3 > "$CURVE/pwm1_enable" 2>/dev/null || true   # 3 = 恢复出厂曲线
    echo 3 > "$CURVE/pwm2_enable" 2>/dev/null || true
  fi
  log "B0 基线已复位"
}

apply_group() {
  case "$GRP" in
    B0) B0_reset ;;
    G1) B0_reset; set_governor performance; log "G1: governor/EPP=performance" ;;
    G2) B0_reset; set_fan_curve ;;
    G3) B0_reset
        echo 93  > "$WMI/ppt_pl1_spl"
        echo 97  > "$WMI/ppt_fppt"
        echo 105 > "$WMI/ppt_pl2_sppt"
        echo 97  > "$WMI/ppt_apu_sppt"
        log "G3: asus-wmi PPT 93/97/105/97" ;;
    G4) B0_reset
        rm -f /etc/modprobe.d/ryzen_smu-blacklist.conf
        modprobe ryzen_smu
        sleep 0.5
        smu_cmd 0x4C $(( (0x100000 - 40) & 0xFFFFFFFF )) mp1_smu    # CPU CO=-40
        smu_cmd 0x1F $(( (0x100000 - 10) & 0xFFFF )) rsmu           # GPU CO=-10
        smu_cmd 0x19 99 mp1_smu                                     # Tctl=99
        smu_cmd 0x23 97000 mp1_smu                                  # APU slow=97
        log "G4: ryzen_smu 直写 CO -40/-10 Tctl 99 APU 97" ;;
    G5) B0_reset
        echo performance > /sys/firmware/acpi/platform_profile
        log "G5/G7: 仅 platform_profile=performance (ttp=1)，其余全默认" ;;
    G10) B0_reset
         set_governor performance
         set_fan_curve
         log "G10: B0+G1+G2 纯基线复测（零 ryzen_smu、零 SMU 命令、ttp=0）" ;;
    G11) B0_reset
         set_governor performance
         set_fan_curve
         rm -f /etc/modprobe.d/ryzen_smu-blacklist.conf
         echo ryzen_smu > /etc/modules-load.d/ryzen_smu.conf
         modprobe ryzen_smu
         sleep 0.6
         smu_cmd 0x15 97000 mp1_smu                                  # fPPT=97 (SPL 跟随)
         smu_cmd 0x16 105000 mp1_smu                                 # sPPT=105
         smu_cmd 0x23 97000 mp1_smu                                  # APU slow=97
         smu_cmd 0x4C $(( (0x100000 - 40) & 0xFFFFFFFF )) mp1_smu    # CPU CO=-40
         smu_cmd 0x1F $(( (0x100000 - 10) & 0xFFFF )) rsmu           # GPU CO=-10
         smu_cmd 0x19 99 mp1_smu                                     # Tctl=99
         log "G11: G10 + ryzen_smu 直写 fPPT97/sPPT105/APU97/CO-40,-10/Tctl99" ;;
    G6) B0_reset
        echo 93  > "$WMI/ppt_pl1_spl"
        echo 97  > "$WMI/ppt_fppt"
        echo 105 > "$WMI/ppt_pl2_sppt"
        echo 97  > "$WMI/ppt_apu_sppt"
        sleep 0.5
        echo 86 > "$WMI/ppt_pl1_spl"
        echo 86 > "$WMI/ppt_fppt"
        echo 70 > "$WMI/ppt_pl2_sppt"
        echo 70 > "$WMI/ppt_apu_sppt"
        log "G6: PPT 写 93/97/105/97 后恢复默认 86/86/70/70（区分数值 vs 写入动作）" ;;
    *) log "未知分组: $GRP"; exit 1 ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  GRP=${1:-$(cat "$GRP_FILE" 2>/dev/null || echo B0)}
  [[ $# -ge 1 ]] && echo "$GRP" > "$GRP_FILE"
  apply_group
fi
