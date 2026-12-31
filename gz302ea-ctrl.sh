#!/usr/bin/env bash
# GZ302EA-Linux-Ctrl —— 零 Python 依赖版（仅 bash + coreutils: od / sleep / tr）
# ASUS ROG Flow Z13 (GZ302EA) / Ryzen AI MAX+ 395 (Strix Halo) Linux 开机性能与风扇控制
#
# 用法: gz302ea-ctrl.sh [apply|status|reset|fan|smu|profile|cpufreq] [--dry-run] [--config PATH]
set -u

SMU_DIR=/sys/kernel/ryzen_smu_drv
ASUS_WMI=/sys/devices/platform/asus-nb-wmi
PLATFORM_PROFILE=/sys/firmware/acpi/platform_profile
CPUFREQ_GLOB=/sys/devices/system/cpu/cpufreq/policy*
FAN_BACKUP=/etc/gz302ea-ctrl.fan.backup
LOG_FILE=/var/log/gz302ea-ctrl.log
STATE_FILE=/var/lib/gz302ea-ctrl/state.conf
CONF=/etc/gz302ea-ctrl.conf
DRY=0

# SMU 命令（Strix Halo）
RSMU_SET_GPU_CO=0x1F
RSMU_GET_GPU_CO=0x20
MP1_SET_CPU_CO_ALL=0x4C
MP1_SET_TCTL=0x19
MP1_SET_APU_SLOW=0x23
MP1_SET_SPL=0x4A   # DSDT SSDT1 A032: MSID 0x2E -> A018(0x4A), arg = mW

# PM table version 0x0064020C 偏移（float32）
PM_STAPM_LIMIT=0x000
PM_STAPM_VALUE=0x004
PM_FAST_LIMIT=0x008
PM_SLOW_LIMIT=0x010
PM_APU_SLOW_LIMIT=0x018
PM_TCTL_LIMIT=0x048
PM_VDDGFX=0x54C
PM_GFXTEMP=0x550
PM_GFXCLK=0x558

# 默认值（可被配置文件覆盖）
MODE=performance
SKIP_PLATFORM_PROFILE=0   # 允许写 platform_profile=performance（NVMe D3cold 已禁用后安全）
PROFILE=performance
GOVERNOR=performance
EPP=performance
CPU_CO=-42
GPU_CO=-8
TCTL=98
SPL_WATTS=105
FPPT_WATTS=110
SPPT_WATTS=115
APU_PPT_WATTS=110
FAN_CPU_T="39 49 58 65 73 82 90 103"
FAN_CPU_P="0 0 0 23 74 178 255 255"
FAN_GPU_T="39 49 59 66 75 83 90 100"
FAN_GPU_P="0 0 0 18 82 186 255 255"

# 三档预设默认值（配置可覆盖）
PERF_SPL_WATTS=93; PERF_FPPT_WATTS=97; PERF_SPPT_WATTS=105; PERF_APU_PPT_WATTS=97
PERF_FAN_CPU_T="$FAN_CPU_T"; PERF_FAN_CPU_P="$FAN_CPU_P"
PERF_FAN_GPU_T="$FAN_GPU_T"; PERF_FAN_GPU_P="$FAN_GPU_P"
BAL_SPL_WATTS=80;  BAL_FPPT_WATTS=90;   BAL_SPPT_WATTS=95;   BAL_APU_PPT_WATTS=80
BAL_FAN_CPU_T="$FAN_CPU_T";  BAL_FAN_CPU_P="0 0 0 0 23 74 178 255"
BAL_FAN_GPU_T="$FAN_GPU_T";  BAL_FAN_GPU_P="0 0 0 0 18 82 186 255"
QUIET_SPL_WATTS=55; QUIET_FPPT_WATTS=60; QUIET_SPPT_WATTS=65; QUIET_APU_PPT_WATTS=45
QUIET_FAN_CPU_T="$FAN_CPU_T"; QUIET_FAN_CPU_P="0 0 0 0 0 23 74 178"
QUIET_FAN_GPU_T="$FAN_GPU_T"; QUIET_FAN_GPU_P="0 0 0 0 0 23 74 178"

# 根据 MODE 解析对应档位的功耗与风扇曲线（兼容旧版扁平配置）
resolve_mode() {
  local pfx v
  case "$MODE" in
    performance) pfx=PERF ;;
    balanced)    pfx=BAL ;;
    quiet)       pfx=QUIET ;;
    *) pfx=PERF ;;
  esac
  PROFILE=$MODE
  for v in SPL_WATTS FPPT_WATTS SPPT_WATTS APU_PPT_WATTS FAN_CPU_T FAN_CPU_P FAN_GPU_T FAN_GPU_P; do
    local key="${pfx}_${v}"
    if [[ -n "${!key:-}" ]]; then
      printf -v "$v" '%s' "${!key}"
    fi
  done
}

log() {
  local line
  line="$(printf '%(%Y-%m-%d %H:%M:%S)T [gz302ea-ctrl] %s' -1 "$*")"
  printf '%s\n' "$line"
  printf '%s\n' "$line" >> "$LOG_FILE" 2>/dev/null || true
}

die() { log "ERROR: $*"; exit 1; }

rd() { local v=''; IFS= read -r v < "$1" 2>/dev/null && printf '%s' "$v"; }
rd_int() { local v; v=$(rd "$1"); [[ "$v" =~ ^-?[0-9]+$ ]] && printf '%s' "$v"; }

wr() {
  if (( DRY )); then log "DRY-RUN write $1 = $2"; return 0; fi
  printf '%s' "$2" > "$1" 2>/dev/null || die "写入 $1 失败（需要 root？）"
}

jget() { sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\([^,}]*\).*/\1/p" | head -1 | tr -d ' "'; }
jarr() { sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\[\([^]]*\)\].*/\1/p" | head -1 | tr -d '"' | tr ',' ' '; }

# 只读兼容旧版 JSON 配置（无需 python/sed 以外依赖，也不改写原文件）
load_legacy_json() {
  local txt
  txt=$(cat "$1")
  local k
  for k in mode governor epp ppt_watts apu_ppt_watts cpu_co gpu_co tctl; do
    local v
    v=$(printf '%s\n' "$txt" | jget "$k")
    [[ -n "$v" ]] && printf -v "${k^^}" '%s' "$v"
  done
  local v
  v=$(printf '%s\n' "$txt" | sed -n '/"fan_cpu"/,/}/p' | jarr temp)
  [[ -n "$v" ]] && FAN_CPU_T=$v
  v=$(printf '%s\n' "$txt" | sed -n '/"fan_cpu"/,/}/p' | jarr pwm)
  [[ -n "$v" ]] && FAN_CPU_P=$v
  v=$(printf '%s\n' "$txt" | sed -n '/"fan_gpu"/,/}/p' | jarr temp)
  [[ -n "$v" ]] && FAN_GPU_T=$v
  v=$(printf '%s\n' "$txt" | sed -n '/"fan_gpu"/,/}/p' | jarr pwm)
  [[ -n "$v" ]] && FAN_GPU_P=$v
  PERF_SPL_WATTS=$PPT_WATTS; PERF_FPPT_WATTS=$PPT_WATTS; PERF_SPPT_WATTS=$PPT_WATTS
  PERF_APU_PPT_WATTS=$APU_PPT_WATTS
  PERF_FAN_CPU_T=$FAN_CPU_T; PERF_FAN_CPU_P=$FAN_CPU_P
  PERF_FAN_GPU_T=$FAN_GPU_T; PERF_FAN_GPU_P=$FAN_GPU_P
}

load_conf() {
  [[ -f "$CONF" ]] || { resolve_mode; return 0; }
  local first
  first=$(grep -m1 '^[[:space:]]*[^[:space:]#]' "$CONF" 2>/dev/null || true)
  if [[ "$first" == \{* ]]; then
    load_legacy_json "$CONF"
  else
    # shellcheck disable=SC1090
    source "$CONF" || die "配置文件 $CONF 加载失败"
  fi
  resolve_mode
}

# 将当前内存中的配置写回配置文件（供菜单「保存配置」使用）
save_conf() {
  local f=${1:-$CONF}
  {
    printf '# GZ302EA-Linux-Ctrl 配置文件（纯 shell 变量，菜单可键盘编辑）\n'
    printf 'MODE=%s\nSKIP_PLATFORM_PROFILE=%s\nGOVERNOR=%s\nEPP=%s\n' "$MODE" "$SKIP_PLATFORM_PROFILE" "$GOVERNOR" "$EPP"
    printf 'CPU_CO=%s\nGPU_CO=%s\nTCTL=%s\n' "$CPU_CO" "$GPU_CO" "$TCTL"
    printf 'PERF_SPL_WATTS=%s\nPERF_FPPT_WATTS=%s\nPERF_SPPT_WATTS=%s\nPERF_APU_PPT_WATTS=%s\n' "$PERF_SPL_WATTS" "$PERF_FPPT_WATTS" "$PERF_SPPT_WATTS" "$PERF_APU_PPT_WATTS"
    printf 'PERF_FAN_CPU_T="%s"\nPERF_FAN_CPU_P="%s"\n' "$PERF_FAN_CPU_T" "$PERF_FAN_CPU_P"
    printf 'PERF_FAN_GPU_T="%s"\nPERF_FAN_GPU_P="%s"\n' "$PERF_FAN_GPU_T" "$PERF_FAN_GPU_P"
    printf 'BAL_SPL_WATTS=%s\nBAL_FPPT_WATTS=%s\nBAL_SPPT_WATTS=%s\nBAL_APU_PPT_WATTS=%s\n' "$BAL_SPL_WATTS" "$BAL_FPPT_WATTS" "$BAL_SPPT_WATTS" "$BAL_APU_PPT_WATTS"
    printf 'BAL_FAN_CPU_T="%s"\nBAL_FAN_CPU_P="%s"\n' "$BAL_FAN_CPU_T" "$BAL_FAN_CPU_P"
    printf 'BAL_FAN_GPU_T="%s"\nBAL_FAN_GPU_P="%s"\n' "$BAL_FAN_GPU_T" "$BAL_FAN_GPU_P"
    printf 'QUIET_SPL_WATTS=%s\nQUIET_FPPT_WATTS=%s\nQUIET_SPPT_WATTS=%s\nQUIET_APU_PPT_WATTS=%s\n' "$QUIET_SPL_WATTS" "$QUIET_FPPT_WATTS" "$QUIET_SPPT_WATTS" "$QUIET_APU_PPT_WATTS"
    printf 'QUIET_FAN_CPU_T="%s"\nQUIET_FAN_CPU_P="%s"\n' "$QUIET_FAN_CPU_T" "$QUIET_FAN_CPU_P"
    printf 'QUIET_FAN_GPU_T="%s"\nQUIET_FAN_GPU_P="%s"\n' "$QUIET_FAN_GPU_T" "$QUIET_FAN_GPU_P"
  } > "$f" || die "保存配置失败: $f"
}

# 只更新状态文件，绝不 source 它（避免覆盖当前配置中的 GPU_CO/CPU_CO）
save_state() {
  local key=$1 val=$2 gpu cpu
  (( DRY )) && return 0
  mkdir -p "$(dirname "$STATE_FILE")" 2>/dev/null || return 0
  gpu=$(sed -n 's/^GPU_CO=//p' "$STATE_FILE" 2>/dev/null | head -1)
  cpu=$(sed -n 's/^CPU_CO=//p' "$STATE_FILE" 2>/dev/null | head -1)
  [[ "$key" == gpu ]] && gpu=$val
  [[ "$key" == cpu ]] && cpu=$val
  printf 'GPU_CO=%s\nCPU_CO=%s\n' "$gpu" "$cpu" > "$STATE_FILE" 2>/dev/null || true
}

load_state() {
  [[ -f "$STATE_FILE" ]] || return 0
  # shellcheck disable=SC1090
  source "$STATE_FILE" 2>/dev/null || true
}

clamp() {
  local name=$1 val=$2 lo hi
  case "$name" in
    gpu_co)        lo=-26; hi=0 ;;
    cpu_co)        lo=-60; hi=0 ;;
    tctl)          lo=80;  hi=100 ;;
    ppt_watts|spl_watts|fppt_watts|sppt_watts|apu_ppt_watts) lo=5; hi=150 ;;
    *) die "未知参数 $name" ;;
  esac
  [[ "$val" =~ ^-?[0-9]+$ ]] || die "$name 不是整数: $val"
  (( val >= lo && val <= hi )) || die "$name=$val 超出安全范围 [$lo, $hi]"
  printf '%s' "$val"
}

abs() { local v=$1; (( v < 0 )) && v=$((-v)); printf '%s' "$v"; }

# 向 SMU mailbox 写 24 字节参数 + 4 字节命令，等待后读回响应
smu() {
  local cmd=$1 arg0=$2 ch=${3:-rsmu}
  local h a0 a1 a2 a3 zeros='\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00'
  (( DRY )) && { log "DRY-RUN SMU $ch cmd=0x$(printf '%02x' "$cmd") arg0=0x$(printf '%08x' "$((arg0 & 0xFFFFFFFF))")"; printf '1'; return 0; }
  a0=$((arg0 & 255)); a1=$(((arg0 >> 8) & 255)); a2=$(((arg0 >> 16) & 255)); a3=$(((arg0 >> 24) & 255))
  h=$(printf '%02x%02x%02x%02x' "$a0" "$a1" "$a2" "$a3")
  printf '%b%b' "\x${h:0:2}\x${h:2:2}\x${h:4:2}\x${h:6:2}" "$zeros" > "$SMU_DIR/smu_args" 2>/dev/null \
    || die "权限不足，无法写 $SMU_DIR/smu_args（需要 root）"
  h=$(printf '%02x' "$cmd")
  printf '%b\x00\x00\x00' "\x$h" > "$SMU_DIR/${ch}_cmd" 2>/dev/null \
    || die "无法写 $SMU_DIR/${ch}_cmd（注意 MP1 节点名为 mp1_smu_cmd）"
  sleep 0.3
  od -An -tu4 -N 4 "$SMU_DIR/${ch}_cmd" 2>/dev/null | tr -d ' '
}

# 读取 PM table 中 float32 ×1000 的整数值（毫瓦 / 毫摄氏度）
pm_milli() {
  local off=$1 bits exp mant m shift
  [[ -r "$SMU_DIR/pm_table" ]] || { printf '0'; return 0; }
  bits=$(od -An -tu4 -j "$off" -N 4 "$SMU_DIR/pm_table" 2>/dev/null | tr -d ' ')
  [[ "$bits" =~ ^[0-9]+$ ]] || { printf '0'; return 0; }
  exp=$(((bits >> 23) & 0xFF))
  mant=$((bits & 0x7FFFFF))
  if (( exp == 0 )); then printf '0'; return 0; fi
  m=$(((1 << 23) | mant))
  shift=$((150 - exp))
  if (( shift >= 0 )); then printf '%s' "$(( (m * 1000) >> shift ))"
  else printf '%s' "$(( (m * 1000) << (-shift) ))"; fi
}

fmt_milli() { local v=$1; printf '%d.%d' "$((v / 1000))" "$(((v % 1000) / 100))"; }

get_gpu_co() {
  local raw low
  smu "$RSMU_GET_GPU_CO" 0 rsmu >/dev/null
  raw=$(od -An -tu4 -N 4 "$SMU_DIR/smu_args" 2>/dev/null | tr -d ' ')
  [[ "$raw" =~ ^[0-9]+$ ]] || die "读取 GPU CO 失败"
  if (( raw > 0x7FFFFFFF )); then printf '%s' "$((raw - 0x100000000))"
  else
    low=$((raw & 0xFFFF))
    if (( low >= 0x8000 )); then printf '%s' "$((low - 0x10000))"; else printf '%s' "$low"; fi
  fi
}

set_gpu_co() {
  local m=$1 arg rsp rb i
  m=$(clamp gpu_co "$m")
  arg=$(( ((m < 0 ? 0x100000 : 0) + m) & 0xFFFF ))
  (( DRY )) && return 0
  for (( i = 0; i < 3; i++ )); do
    rsp=$(smu "$RSMU_SET_GPU_CO" "$arg" rsmu)
    sleep 0.4
    rb=$(get_gpu_co)
    (( rb == m )) && break
    sleep 0.3
  done
  (( rb == m )) || die "GPU CO 写回校验失败: 目标 $m，读回 $rb (rsp=$rsp, 3 次重试)"
  save_state gpu "$m"
  log "GPU CO = $m (arg=0x$(printf '%04x' "$arg"), 读回 OK)"
}

set_cpu_co() {
  local m=$1 arg rsp
  m=$(clamp cpu_co "$m")
  arg=$(( (0x100000 - ((-m) & 0xFFFFFFFF)) & 0xFFFFFFFF ))
  rsp=$(smu "$MP1_SET_CPU_CO_ALL" "$arg" mp1_smu)
  (( DRY )) && return 0
  save_state cpu "$m"
  log "CPU CO = $m (MP1 0x4C arg=0x$(printf '%08x' "$arg"), rsp=$rsp, 无专用读回命令)"
}

set_tctl() {
  local t=$1 rsp actual i
  t=$(clamp tctl "$t")
  if (( DRY )); then smu "$MP1_SET_TCTL" "$t" mp1_smu >/dev/null; return 0; fi
  # 开机早期固件仍在异步推默认限值，早写入可能被受理(rsp=1)后又被默认表覆盖
  # （2026-12-28 取证：boot@05:57 写入 rsp=1 但 PM 表仍读默认 95.0，19s 后重写才生效；
  # 另两次开机同偏移直接成功——抖动竞态，内核侧无可见事件）。
  # 改为「写→读回」沉降循环：每 1s 写+读一次，最多 10 轮。TCTL 是温度限值，重复写安全。
  for (( i = 0; i < 10; i++ )); do
    rsp=$(smu "$MP1_SET_TCTL" "$t" mp1_smu)
    sleep 1
    actual=$(pm_milli "$PM_TCTL_LIMIT")
    if (( $(abs "$((actual - t * 1000))") <= 1500 )); then
      log "Tctl = ${t}°C (PM table 读回 $(fmt_milli "$actual")°C，沉降探测第 $((i + 1)) 轮生效)"
      return 0
    fi
  done
  die "Tctl 校验失败: 目标 ${t}°C，PM table=$(fmt_milli "$actual")°C (rsp=$rsp，写-读沉降探测 10 轮未生效)"
}

# set_ppt [SPL fPPT sPPT] —— 不传参时使用当前配置变量
set_ppt() {
  local s_w f_w p_w i ws f p
  if (( $# >= 3 )); then
    s_w=$(clamp spl_watts "$1"); f_w=$(clamp fppt_watts "$2"); p_w=$(clamp sppt_watts "$3")
    SPL_WATTS=$s_w; FPPT_WATTS=$f_w; SPPT_WATTS=$p_w
  elif (( $# == 1 )); then
    s_w=$(clamp ppt_watts "$1"); f_w=$s_w; p_w=$s_w
    SPL_WATTS=$s_w; FPPT_WATTS=$f_w; SPPT_WATTS=$p_w
  else
    s_w=$(clamp spl_watts "$SPL_WATTS"); f_w=$(clamp fppt_watts "$FPPT_WATTS"); p_w=$(clamp sppt_watts "$SPPT_WATTS")
  fi
  # 按 G-Helper SetPower() 顺序写 asus-wmi A3(SPL) -> A0(sPPT) -> C1(fPPT)，
  # 再补发 MP1 0x15(fPPT) / 0x16(sPPT) 确保 SMU 立即生效。
  # 前提：内核必须带 nvme_core.default_ps_max_latency_us=0（禁用 NVMe D3cold），
  # 否则根分区 NVMe 唤醒失败会表现为「SMU/整机硬锁」，详见分析报告 §12。
  wr "$ASUS_WMI/ppt_pl1_spl" "$s_w"
  wr "$ASUS_WMI/ppt_pl2_sppt" "$p_w"
  wr "$ASUS_WMI/ppt_fppt" "$f_w"
  (( DRY )) && return 0
  sleep 0.3
  smu 0x15 "$((f_w * 1000))" mp1_smu >/dev/null
  smu 0x16 "$((p_w * 1000))" mp1_smu >/dev/null
  # SPL 校验以 asus-wmi 读回为准：PM table 的 STAPM_LIMIT(0x000) 随皮肤温度
  # 动态漂移、不跟随写入值（2026-12-28 实测：写 80 仍读 94.7），不能作 SPL 判据。
  # fPPT/sPPT 仍用 PM table FAST/SLOW 校验（实测跟随写入，±2W）。
  for (( i = 0; i < 24; i++ )); do
    ws=$(rd "$ASUS_WMI/ppt_pl1_spl")
    f=$(pm_milli "$PM_FAST_LIMIT"); p=$(pm_milli "$PM_SLOW_LIMIT")
    if [[ "$ws" == "$s_w" ]] && \
       (( $(abs "$((f - f_w * 1000))") <= 2000 && $(abs "$((p - p_w * 1000))") <= 2000 )); then
      log "PPT SPL=${s_w}W fPPT=${f_w}W sPPT=${p_w}W (SPL WMI 读回 + f/s PM table 校验通过)"
      return 0
    fi
    sleep 0.25
  done
  die "PPT 校验失败: 目标 ${s_w}/${f_w}/${p_w}W，WMI SPL=${ws:-?}，PM table f=$(fmt_milli "$f")/s=$(fmt_milli "$p")W"
}

set_apu_ppt() {
  local w=$1 rsp actual i
  w=$(clamp apu_ppt_watts "$w")
  # asus-wmi B0 (EC 0x39) + SMU MP1 0x23 同步写入
  if (( w <= 130 )) && [[ -f "$ASUS_WMI/ppt_apu_sppt" ]]; then
    printf '%s' "$w" > "$ASUS_WMI/ppt_apu_sppt" 2>/dev/null || true
  fi
  rsp=$(smu "$MP1_SET_APU_SLOW" "$((w * 1000))" mp1_smu)
  (( DRY )) && return 0
  for (( i = 0; i < 24; i++ )); do
    actual=$(pm_milli "$PM_APU_SLOW_LIMIT")
    (( $(abs "$((actual - w * 1000))") <= 2000 )) && break
    sleep 0.25
  done
  (( $(abs "$((actual - w * 1000))") <= 2000 )) || die "APU PPT 校验失败: 目标 ${w}W，PM table 0x18=$(fmt_milli "$actual")W (rsp=$rsp)"
  log "APU PPT (MP1 0x23) = ${w}W (PM table 0x18 读回 $(fmt_milli "$actual")W)"
}

set_platform_profile() {
  local p=$1
  case "$p" in quiet|balanced|performance) ;; *) die "不支持的 platform_profile: $p" ;; esac
  wr "$PLATFORM_PROFILE" "$p"
  (( DRY )) && return 0
  [[ "$(rd "$PLATFORM_PROFILE")" == "$p" ]] || die "platform_profile 校验失败"
  log "platform_profile = $p (throttle_thermal_policy=$(rd "$ASUS_WMI/throttle_thermal_policy"))"
}

set_cpufreq() {
  local p n=0
  for p in $CPUFREQ_GLOB; do
    [[ -e "$p" ]] || continue
    wr "$p/scaling_governor" "$GOVERNOR"
    [[ -f "$p/energy_performance_preference" ]] && wr "$p/energy_performance_preference" "$EPP"
    n=$((n + 1))
  done
  (( DRY )) || log "cpufreq governor/EPP = $GOVERNOR/$EPP ($n policies)"
}

find_hwmon() {
  local h
  for h in /sys/class/hwmon/hwmon*; do
    [[ "$(rd "$h/name")" == "$1" ]] && { printf '%s' "$h"; return 0; }
  done
  return 1
}

fan_nodes() {
  CURVE=$(find_hwmon asus_custom_fan_curve) || die "未找到 hwmon asus_custom_fan_curve"
  FAN_READ=$(find_hwmon asus) || FAN_READ=''
}

fan_backup() {
  local n i key out=''
  fan_nodes
  if [[ -f "$FAN_BACKUP" && "${1:-}" != "force" ]]; then return 0; fi
  for n in 1 2; do
    for (( i = 1; i <= 8; i++ )); do
      for kind in temp pwm; do
        key="pwm${n}_auto_point${i}_${kind}"
        out+="$key=$(rd "$CURVE/$key")$'\n'"
      done
    done
  done
  printf '%s' "$out" > "$FAN_BACKUP" 2>/dev/null || die "备份风扇曲线失败"
  log "已备份出厂风扇曲线到 $FAN_BACKUP"
}

write_curve() {
  local n=$1 t_str=$2 p_str=$3
  local -a t p
  read -r -a t <<< "$t_str"
  read -r -a p <<< "$p_str"
  (( ${#t[@]} == 8 && ${#p[@]} == 8 )) || die "风扇曲线需要 8 个温度点和 8 个 PWM 点"
  local i
  for (( i = 0; i < 8; i++ )); do
    wr "$CURVE/pwm${n}_auto_point$((i + 1))_temp" "${t[i]}"
    wr "$CURVE/pwm${n}_auto_point$((i + 1))_pwm" "${p[i]}"
  done
}

apply_fan_curve() {
  fan_backup
  write_curve 1 "$FAN_CPU_T" "$FAN_CPU_P"
  write_curve 2 "$FAN_GPU_T" "$FAN_GPU_P"
  # pwm_enable=1 启用自定义曲线；2/3 会禁用
  wr "$CURVE/pwm1_enable" 1
  wr "$CURVE/pwm2_enable" 1
  (( DRY )) && return 0
  local -a t1 t2
  read -r -a t1 <<< "$FAN_CPU_T"; read -r -a t2 <<< "$FAN_GPU_T"
  for (( i = 1; i <= 8; i++ )); do
    [[ "$(rd "$CURVE/pwm1_auto_point${i}_temp")" == "${t1[i-1]}" ]] || die "风扇曲线 CPU pt$i 校验失败"
    [[ "$(rd "$CURVE/pwm2_auto_point${i}_temp")" == "${t2[i-1]}" ]] || die "风扇曲线 GPU pt$i 校验失败"
  done
  [[ "$(rd "$CURVE/pwm1_enable")" == 1 && "$(rd "$CURVE/pwm2_enable")" == 1 ]] || die "pwm_enable 未生效"
  log "风扇曲线已应用（CPU/GPU 各 8 点，pwm1_enable=pwm2_enable=1）"
}

restore_fan_curve() {
  local k v
  fan_nodes
  [[ -f "$FAN_BACKUP" ]] || die "无风扇曲线备份 $FAN_BACKUP"
  while IFS='=' read -r k v; do
    [[ "$k" == pwm*auto_point* && -n "$v" ]] && wr "$CURVE/$k" "$v"
  done < "$FAN_BACKUP"
  wr "$CURVE/pwm1_enable" 1
  wr "$CURVE/pwm2_enable" 1
  log "已从 $FAN_BACKUP 恢复风扇曲线"
}

fan_full() {
  fan_nodes
  local n i
  for n in 1 2; do
    for (( i = 1; i <= 8; i++ )); do
      wr "$CURVE/pwm${n}_auto_point${i}_temp" 30
      wr "$CURVE/pwm${n}_auto_point${i}_pwm" 255
    done
    wr "$CURVE/pwm${n}_enable" 1
  done
  log "风扇已设为 30°C→100% 全速（临时调试用）"
}

cmd_status() {
  fan_nodes
  echo "=== GZ302EA 状态 ==="
  echo "  platform_profile : $(rd "$PLATFORM_PROFILE")  (ttp=$(rd "$ASUS_WMI/throttle_thermal_policy"))"
  local p0
  for p0 in $CPUFREQ_GLOB; do [[ -e "$p0" ]] && break; done
  if [[ -n "${p0:-}" ]]; then
    echo "  governor / EPP   : $(rd "$p0/scaling_governor") / $(rd "$p0/energy_performance_preference")"
  fi
  echo "  PPT (asus-wmi)   : SPL=$(rd "$ASUS_WMI/ppt_pl1_spl") sPPT=$(rd "$ASUS_WMI/ppt_pl2_sppt") fPPT=$(rd "$ASUS_WMI/ppt_fppt") APU=$(rd "$ASUS_WMI/ppt_apu_sppt")  [开机占位值 5，以 PM table 为准]"
  echo "  PPT (PM table)   : limit SPL=$(fmt_milli "$(pm_milli "$PM_STAPM_LIMIT")")W fPPT=$(fmt_milli "$(pm_milli "$PM_FAST_LIMIT")")W sPPT=$(fmt_milli "$(pm_milli "$PM_SLOW_LIMIT")")W APU=$(fmt_milli "$(pm_milli "$PM_APU_SLOW_LIMIT")")W | 当前 $(fmt_milli "$(pm_milli "$PM_STAPM_VALUE")")W"
  echo "  Tctl (PM table)  : $(fmt_milli "$(pm_milli "$PM_TCTL_LIMIT")")°C"
  if [[ -f "$SMU_DIR/smu_args" ]]; then
    load_state
    echo "  CPU CO           : $CPU_CO  (MP1 0x4C，无读回命令，取最近写入记录)"
    local rb
    rb=$(get_gpu_co)
    echo "  GPU CO           : $rb  (arg=0x$(printf '%04x' "$(( ((rb < 0 ? 0x100000 : 0) + rb) & 0xFFFF ))"), SMU 0x20 读回)"
    echo "  GPU              : $(fmt_milli "$(pm_milli "$PM_VDDGFX")")V  $(fmt_milli "$(pm_milli "$PM_GFXCLK")")MHz  $(fmt_milli "$(pm_milli "$PM_GFXTEMP")")°C"
  else
    echo "  GPU CO           : ryzen_smu 未就绪"
  fi
  echo "  pwm_enable       : pwm1=$(rd "$CURVE/pwm1_enable") pwm2=$(rd "$CURVE/pwm2_enable") (1=自定义曲线生效)"
  if [[ -n "$FAN_READ" ]]; then
    echo "  风扇转速         : CPU=$(rd "$FAN_READ/fan1_input") RPM  GPU=$(rd "$FAN_READ/fan2_input") RPM"
  fi
  local n i pts k p
  for n in 1 2; do
    pts=''
    for (( i = 1; i <= 8; i++ )); do
      k=$(rd "$CURVE/pwm${n}_auto_point${i}_temp"); p=$(rd "$CURVE/pwm${n}_auto_point${i}_pwm")
      pts+="$k°C→$p "
    done
    [[ "$n" == 1 ]] && echo "  风扇曲线 CPU     : ${pts% }" || echo "  风扇曲线 GPU     : ${pts% }"
  done
}

cmd_apply() {
  local tag=''; (( DRY )) && tag=' [DRY-RUN]'
  log "=== 应用 GZ302EA 单档（performance）配置$tag ==="
  if (( ! DRY )); then
    local i ok=0
    for (( i = 0; i < 50; i++ )); do
      [[ -e "$SMU_DIR/smu_args" ]] && { ok=1; break; }
      sleep 0.2
    done
    (( ok )) || die "ryzen_smu 节点未就绪"
  fi
  # ===== 逐项幂等（2026-12-28 教训）：先只读快照各回读项，已等于目标则整组跳过 SMU 写。
  # 开机校验失败时 systemd 整单重试会重写 CPU/GPU CO，若恰逢 crucible 灌权重窗口即构成
  # 「带载改 CO」（boot@05:57 重试与加载重叠，22min 后 GPU wedge 硬冻）。
  # 判据：GPU CO 用 SMU 0x20 运行态读回，TCTL/PPT/APU 用 PM table / WMI 读回，
  # SPL 用 asus-wmi 读回；CPU CO 无读回命令，仅在「state 记录=目标且其余各项均无
  # 回默认迹象」时跳过——回默认是成组事件（GPU CO 0 + TCTL 95 + PPT 默认同现），
  # 任一项偏离即整组重写（含不可读的 CPU CO）。
  local gpu_now t_now spl_now f_now s_now apu_now st_cpu all_at_target=0
  if (( ! DRY )); then
    gpu_now=$(get_gpu_co)
    t_now=$(pm_milli "$PM_TCTL_LIMIT")
    spl_now=$(rd "$ASUS_WMI/ppt_pl1_spl")
    f_now=$(pm_milli "$PM_FAST_LIMIT"); s_now=$(pm_milli "$PM_SLOW_LIMIT")
    apu_now=$(pm_milli "$PM_APU_SLOW_LIMIT")
    st_cpu=$(sed -n 's/^CPU_CO=//p' "$STATE_FILE" 2>/dev/null | head -1)
    if [[ "$gpu_now" == "$GPU_CO" ]] &&
       [[ "${spl_now:-x}" == "$SPL_WATTS" ]] &&
       (( $(abs "$((t_now - TCTL * 1000))") <= 1500 )) &&
       (( $(abs "$((f_now - FPPT_WATTS * 1000))") <= 2000 )) &&
       (( $(abs "$((s_now - SPPT_WATTS * 1000))") <= 2000 )) &&
       (( $(abs "$((apu_now - APU_PPT_WATTS * 1000))") <= 2000 )) &&
       [[ "${st_cpu:-x}" == "$CPU_CO" ]]; then
      all_at_target=1
    fi
  fi
  if (( SKIP_PLATFORM_PROFILE )); then
    log "跳过 platform_profile / throttle_thermal_policy（保持当前档位不变）"
  elif (( ! DRY )) && [[ "$(rd "$PLATFORM_PROFILE")" == "$PROFILE" ]]; then
    log "platform_profile 已是 $PROFILE，跳过"
  else
    set_platform_profile "$PROFILE"
  fi
  set_cpufreq
  if (( all_at_target )); then
    log "SMU 各项快照=目标（Tctl=$(fmt_milli "$t_now")°C GPU CO=$gpu_now SPL=$spl_now f/s=$(fmt_milli "$f_now")/$(fmt_milli "$s_now")W APU=$(fmt_milli "$apu_now")W CPU_CO 记录=$st_cpu），跳过全部 SMU 写"
  else
    # TCTL 先行：set_tctl 自带写-读沉降循环，作为「固件默认推送窗口已过」的门闸，
    # 通过后再动 CO 与 PPT，避免在窗口内早写被固件默认覆盖、又被整单重试带进负载期。
    # 2026-12-30 适配（TCTL=95 固化=固件默认值）：目标墙与固件默认相同时读回恒真，
    # 门闸会在第 1 轮假通过（boot@05:57 吞写失败模式的复发通道）——先用哨兵 99°C
    # 跑沉降门闸（SMU 受理非默认读回 = 窗口已过），再落真实目标。
    if (( $(abs "$((TCTL - 95))") <= 1 )) && (( ! DRY )); then
      log "目标 TCTL=${TCTL}°C 与固件默认 95 重合（读回签名恒真）：先以哨兵 99°C 跑沉降门闸"
      set_tctl 99
    fi
    set_tctl "$TCTL"
    set_ppt
    set_apu_ppt "$APU_PPT_WATTS"
    set_gpu_co "$GPU_CO"
    set_cpu_co "$CPU_CO"
  fi
  apply_fan_curve
  log "=== 应用完成 ==="
  (( DRY )) || cmd_status
}

cmd_reset() {
  log "=== 重置为安全默认 ==="
  restore_fan_curve
  set_gpu_co 0
  set_cpu_co 0
  set_tctl 95
  set_platform_profile balanced
  log "完成（PPT 未改动）"
}

main() {
  local cmd=''
  while (( $# )); do
    case "$1" in
      --dry-run) DRY=1; shift ;;
      --config) CONF=${2:?--config 需要路径}; shift 2 ;;
      apply|status|reset|fan|smu|profile|cpufreq)
        if [[ -z "$cmd" ]]; then cmd=$1; shift; else break; fi ;;
      *) break ;;   # 子命令参数，保留给各分支处理
    esac
  done
  [[ -z "$cmd" ]] && cmd=apply
  load_conf
  case "$cmd" in
    apply)  cmd_apply ;;
    status) cmd_status ;;
    reset)  cmd_reset ;;
    profile)
      if [[ -n "${1:-}" ]]; then set_platform_profile "$1"; else echo "当前档位: $(rd "$PLATFORM_PROFILE")"; fi
      ;;
    cpufreq)
      [[ -n "${1:-}" ]] || die "用法: cpufreq <governor> [epp]"
      GOVERNOR="$1"
      [[ -n "${2:-}" ]] && EPP="$2"
      set_cpufreq ;;
    fan)
      case "${1:-show}" in
        show) cmd_status ;;
        backup) fan_backup force ;;
        restore) restore_fan_curve ;;
        full) fan_full ;;
        set-curve)
          (( $# >= 5 )) || die "fan set-curve 需要 4 个参数: <cpu_temps> <cpu_pwms> <gpu_temps> <gpu_pwms>"
          FAN_CPU_T="$2"; FAN_CPU_P="$3"; FAN_GPU_T="$4"; FAN_GPU_P="$5"
          apply_fan_curve ;;
        *) die "fan 子命令: show|backup|restore|full|set-curve" ;;
      esac
      ;;
    smu)
      [[ $# -ge 2 ]] || die "用法: smu <gpu-co|cpu-co|tctl|ppt|spl|fppt|sppt|apu-ppt> <数值>"
      case "$1" in
        gpu-co)  set_gpu_co "$2" ;;
        cpu-co)  set_cpu_co "$2" ;;
        tctl)    set_tctl "$2" ;;
        ppt)     set_ppt "${@:2}" ;;
        spl)     SPL_WATTS=$(clamp spl_watts "$2"); set_ppt ;;
        fppt)    FPPT_WATTS=$(clamp fppt_watts "$2"); set_ppt ;;
        sppt)    SPPT_WATTS=$(clamp sppt_watts "$2"); set_ppt ;;
        apu-ppt) set_apu_ppt "$2" ;;
        *) die "smu 项目: gpu-co|cpu-co|tctl|ppt|spl|fppt|sppt|apu-ppt" ;;
      esac
      ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
