#!/usr/bin/env bash
# GZ302EA-Linux-Ctrl — 交互式 TUI（布局仿 G-Helper，操作方式仿 make menuconfig）
# 零 Python 依赖：仅 bash + coreutils（stty / od / sleep / tr）
#
#   ↑↓ / j k   选择条目
#   ←→ / h l   调整数值
#   Enter      应用当前条目
#   F1~F5/Tab  切换页面（模式 / CPU / GPU / 功耗 / 风扇）
#   A          应用全部配置     S 保存配置到文件     F 风扇全速     R 恢复出厂曲线
#   Q / Esc    退出

set -u
SELF_DIR=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck disable=SC1090
source "$SELF_DIR/gz302ea-ctrl.sh"

# 菜单启动参数只解析 --config
while (( $# )); do
  case "$1" in
    --config) CONF=${2:?--config 需要路径}; shift 2 ;;
    *) shift ;;
  esac
done
load_conf
load_state
if [[ -f "$SMU_DIR/smu_args" ]]; then
  GPU_CO=$(get_gpu_co) 2>/dev/null || true
fi

PAGES=("模式" "CPU" "GPU" "功耗" "风扇")
PAGE=0
SEL=0
KEY=''
RUNNING=1
STATUS_MSG='就绪'
W=78

# ── 终端控制 ────────────────────────────────────────────────────────────────
TERM_SAVE=$(stty -g 2>/dev/null || true)
cleanup() {
  [[ -n "$TERM_SAVE" ]] && stty "$TERM_SAVE" 2>/dev/null || true
  printf '\033[?25h\033[0m\033[2J\033[H'
}
trap cleanup EXIT INT TERM
stty -echo -icanon min 1 time 0 2>/dev/null || true
printf '\033[?25l'

# 近似显示宽度（ASCII=1，非 ASCII/CJK=2）
disp_width() {
  local s=$1 w=0 c i
  for ((i = 0; i < ${#s}; i++)); do
    c=${s:i:1}
    [[ "$c" > $'\x7f' ]] && w=$((w + 2)) || w=$((w + 1))
  done
  printf '%s' "$w"
}

pad_to() {
  local s=$1 n=$2 w c i out=''
  w=$(disp_width "$s")
  if (( w > n )); then
    for ((i = 0; i < ${#s}; i++)); do
      c=${s:i:1}
      [[ "$c" > $'\x7f' ]] && w=2 || w=1
      (( $(disp_width "$out") + w > n )) && break
      out+="$c"
    done
    s=$out
    w=$(disp_width "$s")
  fi
  printf '%s%*s' "$s" "$(( n > w ? n - w : 0 ))" ''
}

hline() { printf '+%s+\n' "$(printf '%*s' "$((W - 2))" '' | tr ' ' '-')"; }
rowline() { printf '| %s |\n' "$(pad_to "$1" "$((W - 4))")"; }

read_key() {
  local k='' c='' seq='' i
  IFS= read -r -s -n 1 k || { RUNNING=0; return 1; }
  KEY=$k
  if [[ "$k" == $'\e' ]]; then
    seq=''
    for ((i = 0; i < 6; i++)); do
      IFS= read -r -s -n 1 -t 0.03 c || break
      seq+="$c"
      [[ "$c" == '~' || "$seq" == O[P-S] ]] && break
    done
    case "$seq" in
      '[A') KEY=UP ;;
      '[B') KEY=DOWN ;;
      '[C') KEY=RIGHT ;;
      '[D') KEY=LEFT ;;
      'OP') KEY=F1 ;;
      'OQ') KEY=F2 ;;
      'OR') KEY=F3 ;;
      'OS') KEY=F4 ;;
      '[15~') KEY=F5 ;;
      '[20~') KEY=F9 ;;
      '[21~') KEY=F10 ;;
      '[5~') KEY=PGUP ;;
      '[6~') KEY=PGDN ;;
      '[H') KEY=HOME ;;
      '[F') KEY=END ;;
      *) KEY=ESC ;;
    esac
  fi
}

# ── 页面行渲染 ──────────────────────────────────────────────────────────────
item() {
  local idx=$1 label=$2 widget=$3 hint=${4:-}
  local text
  text="$(printf '  %-2s %s %s' "$((idx + 1))" "$(pad_to "$label" 34)" "$widget")"
  [[ -n "$hint" ]] && text+="   $hint"
  if (( idx == SEL )); then
    printf '| \033[7;36m%s\033[0m |\n' "$(pad_to "$text" "$((W - 4))")"
  else
    rowline "$text"
  fi
}

short_label() {
  case "$1" in
    quiet)       printf '静音' ;;
    balanced)    printf '均衡' ;;
    performance) printf '性能' ;;
    powersave)   printf '省电' ;;
    *)           printf '%s' "$1" ;;
  esac
}

radio_widget() {
  local cur=$1; shift
  local out='' v lbl
  for v in "$@"; do
    lbl=$(short_label "$v")
    if [[ "$v" == "$cur" ]]; then out+="(*)$lbl "; else out+="( )$lbl "; fi
  done
  printf '%s' "${out% }"
}

range_widget() { printf '< %4s >' "$1"; }

page_row_count() {
  case "$PAGE" in
    0) printf '4' ;;
    1) printf '4' ;;
    2) printf '2' ;;
    3) printf '5' ;;
    4) printf '19' ;;
  esac
}

live_status() {
  local s=''
  s="档:$(rd "$PLATFORM_PROFILE" 2>/dev/null || echo '?')"
  s+=" PPT:$(fmt_milli "$(pm_milli "$PM_STAPM_LIMIT")")W"
  s+=" APU:$(fmt_milli "$(pm_milli "$PM_APU_SLOW_LIMIT")")W"
  s+=" 墙:$(fmt_milli "$(pm_milli "$PM_TCTL_LIMIT")")°C"
  s+=" G:$GPU_CO C:$CPU_CO"
  printf '%s' "$s"
}

ui_render() {
  printf '\033[2J\033[H'
  hline
  rowline "  G-Helper TUI · GZ302EA / AI MAX+ 395   $(live_status)"
  hline
  local tabs='' i
  for ((i = 0; i < ${#PAGES[@]}; i++)); do
    if (( i == PAGE )); then tabs+=$' \033[7;36m '"F$((i + 1)) ${PAGES[i]}"$' \033[0m '
    else tabs+="  F$((i + 1)) ${PAGES[i]}  "; fi
  done
  printf '| %s |\n' "$(pad_to "$tabs" "$((W - 4))")"
  hline
  rowline ""

  case "$PAGE" in
    0)  # 模式 / 配置切换
      rowline "  ── 配置档位（切换后按 Enter 应用整套参数）──"
      item 0 "运行模式" "$(radio_widget "$MODE" quiet balanced performance)" "←→ 选择"
      item 1 "应用当前档位（含功耗与风扇曲线）" "[ Enter ]" ""
      item 2 "应用全部配置" "[ Enter / A ]" ""
      item 3 "保存当前配置到 $CONF" "[ Enter / S ]" ""
      rowline ""
      rowline "  静音: SPL ${QUIET_SPL_WATTS} / fPPT ${QUIET_FPPT_WATTS} / sPPT ${QUIET_SPPT_WATTS} / APU ${QUIET_APU_PPT_WATTS}W"
      rowline "  均衡: SPL ${BAL_SPL_WATTS} / fPPT ${BAL_FPPT_WATTS} / sPPT ${BAL_SPPT_WATTS} / APU ${BAL_APU_PPT_WATTS}W"
      rowline "  性能: SPL ${PERF_SPL_WATTS} / fPPT ${PERF_FPPT_WATTS} / sPPT ${PERF_SPPT_WATTS} / APU ${PERF_APU_PPT_WATTS}W"
      ;;
    1)  # CPU
      rowline "  ── CPU / Curve Optimizer ──"
      item 0 "CPU Curve Optimizer" "$(range_widget "$CPU_CO")" "-60 ~ 0 (步长1)"
      item 1 "CPU 温度墙 Tctl (°C)" "$(range_widget "$TCTL")" "80 ~ 100 (步长1)"
      item 2 "CPU 调度器" "$(radio_widget "$GOVERNOR" performance powersave)" ""
      item 3 "应用 CPU 设置" "[ Enter ]" ""
      rowline ""
      rowline "  实测: -44 时 CoreMark +10.7% / 0 CRC 错误"
      rowline "  提示: 降压请避免 GPU 满载时修改"
      ;;
    2)  # GPU
      rowline "  ── GPU / Radeon 8060S ──"
      item 0 "GPU Curve Optimizer" "$(range_widget "$GPU_CO")" "-26 ~ 0 (步长1)"
      item 1 "应用 GPU 设置" "[ Enter ]" ""
      rowline ""
      rowline "  当前电压 : $(fmt_milli "$(pm_milli "$PM_VDDGFX")") V"
      rowline "  当前频率 : $(fmt_milli "$(pm_milli "$PM_GFXCLK")") MHz"
      rowline "  当前温度 : $(fmt_milli "$(pm_milli "$PM_GFXTEMP")") °C"
      rowline "  安全上限 : -26（-27 满频失稳，脚本硬钳制）"
      ;;
    3)  # 功耗
      rowline "  ── 功耗墙（PPT / APU slow）──"
      item 0 "SPL 持续功耗 (W)" "$(range_widget "$SPL_WATTS")" "5 ~ 150 (步长5)"
      item 1 "fPPT 快boost (W)" "$(range_widget "$FPPT_WATTS")" "5 ~ 150 (步长5)"
      item 2 "sPPT 慢boost (W)" "$(range_widget "$SPPT_WATTS")" "5 ~ 150 (步长5)"
      item 3 "APU slow (W)" "$(range_widget "$APU_PPT_WATTS")" "5 ~ 150 (步长5)"
      item 4 "应用功耗墙" "[ Enter ]" ""
      rowline ""
      rowline "  PM table 实际: SPL=$(fmt_milli "$(pm_milli "$PM_STAPM_LIMIT")")W"
      rowline "                 fPPT=$(fmt_milli "$(pm_milli "$PM_FAST_LIMIT")")W sPPT=$(fmt_milli "$(pm_milli "$PM_SLOW_LIMIT")")W"
      rowline "                 APU=$(fmt_milli "$(pm_milli "$PM_APU_SLOW_LIMIT")")W"
      rowline "  当前 SoC 功耗 : $(fmt_milli "$(pm_milli "$PM_STAPM_VALUE")")W"
      ;;
    4)  # 风扇
      rowline "  ── 风扇曲线（←→ 调 PWM 步长5；Enter 应用曲线）──"
      local -a ct cp gt gp
      read -r -a ct <<< "$FAN_CPU_T"; read -r -a cp <<< "$FAN_CPU_P"
      read -r -a gt <<< "$FAN_GPU_T"; read -r -a gp <<< "$FAN_GPU_P"
      local i
      for ((i = 0; i < 8; i++)); do
        item "$i" "CPU 点 $((i + 1))  ${ct[i]}°C" "$(range_widget "${cp[i]}")" ""
      done
      for ((i = 0; i < 8; i++)); do
        item "$((i + 8))" "GPU 点 $((i + 1))  ${gt[i]}°C" "$(range_widget "${gp[i]}")" ""
      done
      item 16 "应用自定义风扇曲线" "[ Enter ]" ""
      item 17 "风扇全速（临时 30°C→100%）" "[ Enter / F ]" ""
      item 18 "恢复出厂风扇曲线" "[ Enter / R ]" ""
      ;;
  esac

  rowline ""
  rowline "  $STATUS_MSG"
  hline
  printf '| %s |\n' "$(pad_to ' ↑↓选 ←→调 Enter应用 F1-F5切页 A全部 S保存 F全速 R恢复 Q退出' "$((W - 4))")"
  hline
}

# ── 数值调整 ────────────────────────────────────────────────────────────────
adjust() {
  local d=$1 name='' val='' lo hi step
  if (( PAGE == 4 && SEL < 16 )); then
    local arr
    if (( SEL < 8 )); then arr=FAN_CPU_P; else arr=FAN_GPU_P; fi
    local -a p
    read -r -a p <<< "${!arr}"
    val=$(( ${p[SEL % 8]} + d * 5 ))
    (( val < 0 )) && val=0; (( val > 255 )) && val=255
    p[SEL % 8]=$val
    printf -v "$arr" '%s' "${p[*]}"
    STATUS_MSG="已调整 ${arr} 第 $((SEL % 8 + 1)) 点 → $val (按 Enter 应用曲线)"
    return
  fi
  case "$PAGE:$SEL" in
    0:0)  # 模式切换
      local modes=(quiet balanced performance) i
      for ((i = 0; i < 3; i++)); do
        if [[ "${modes[i]}" == "$MODE" ]]; then MODE="${modes[((i + d + 3) % 3)]}"; break; fi
      done
      resolve_mode
      STATUS_MSG="模式已选 $MODE（按 Enter 应用整套参数）"
      return ;;
    1:0) name=CPU_CO;    lo=-60; hi=0;   step=1 ;;
    1:1) name=TCTL;      lo=80;  hi=100; step=1 ;;
    1:2) # governor 切换
      if (( d > 0 )); then GOVERNOR=powersave; else GOVERNOR=performance; fi
      STATUS_MSG="调度器已选 $GOVERNOR（按 Enter 应用）"
      return ;;
    2:0) name=GPU_CO;    lo=-26; hi=0;   step=1 ;;
    3:0) name=SPL_WATTS; lo=5; hi=150; step=5 ;;
    3:1) name=FPPT_WATTS; lo=5; hi=150; step=5 ;;
    3:2) name=SPPT_WATTS; lo=5; hi=150; step=5 ;;
    3:3) name=APU_PPT_WATTS; lo=5; hi=150; step=5 ;;
    *) STATUS_MSG='此条目不可用 ←→ 调整'; return ;;
  esac
  val=$(( ${!name} + d * step ))
  (( val < lo )) && val=$lo
  (( val > hi )) && val=$hi
  printf -v "$name" '%s' "$val"
  STATUS_MSG="已调整 $name = $val（按 Enter 应用，S 保存开机生效）"
}

# ── 应用与保存 ──────────────────────────────────────────────────────────────
sync_active_to_preset() {
  local pfx
  case "$MODE" in
    performance) pfx=PERF ;; balanced) pfx=BAL ;; quiet) pfx=QUIET ;; *) pfx=PERF ;;
  esac
  printf -v "${pfx}_SPL_WATTS" '%s' "$SPL_WATTS"
  printf -v "${pfx}_FPPT_WATTS" '%s' "$FPPT_WATTS"
  printf -v "${pfx}_SPPT_WATTS" '%s' "$SPPT_WATTS"
  printf -v "${pfx}_APU_PPT_WATTS" '%s' "$APU_PPT_WATTS"
  printf -v "${pfx}_FAN_CPU_P" '%s' "$FAN_CPU_P"
  printf -v "${pfx}_FAN_GPU_P" '%s' "$FAN_GPU_P"
}

# 在子 shell 中执行动作，失败时只更新底部提示而不退出菜单
run_action() {
  local out
  if out=$("$@" 2>&1); then
    STATUS_MSG="${out##*$'\n'}"
    [[ -n "$STATUS_MSG" ]] || STATUS_MSG="操作完成"
  else
    STATUS_MSG="失败: ${out##*$'\n'}"
  fi
}

ui_save() {
  sync_active_to_preset
  run_action save_conf "$CONF"
  [[ "$STATUS_MSG" == 失败:* ]] || STATUS_MSG="已保存配置到 $CONF（下次开机自动生效）"
}

ui_apply_all() {
  sync_active_to_preset
  PROFILE=$MODE
  STATUS_MSG="正在应用全部配置…"
  ui_render
  run_action cmd_apply
  sync_active_to_preset
  GPU_CO=$(get_gpu_co 2>/dev/null || printf '%s' "$GPU_CO")
  [[ "$STATUS_MSG" == 失败:* ]] || STATUS_MSG="已应用全部配置（S 可保存为开机默认）"
}

apply_cpu_group() { set_cpu_co "$1"; set_tctl "$2"; set_cpufreq; }
apply_ppt_group() { set_ppt; set_apu_ppt "$1"; }
apply_fan_curve_group() { fan_backup; apply_fan_curve; }

ui_apply_item() {
  case "$PAGE:$SEL" in
    0:0|0:1|0:2) ui_apply_all ;;
    0:3) ui_save ;;
    1:0) run_action set_cpu_co "$CPU_CO" ;;
    1:1) run_action set_tctl "$TCTL" ;;
    1:2) run_action set_cpufreq ;;
    1:3) run_action apply_cpu_group "$CPU_CO" "$TCTL" ;;
    2:0|2:1) run_action set_gpu_co "$GPU_CO" ;;
    3:0|3:1|3:2) run_action set_ppt ;;
    3:3) run_action set_apu_ppt "$APU_PPT_WATTS" ;;
    3:4) run_action apply_ppt_group "$APU_PPT_WATTS" ;;
    4:16) run_action apply_fan_curve_group ;;
    4:17) run_action fan_full ;;
    4:18) run_action restore_fan_curve ;;
    *) STATUS_MSG="$(live_status)" ;;
  esac
}

switch_page() {
  PAGE=$1
  SEL=0
  STATUS_MSG="切换到 [${PAGES[PAGE]}]"
}

# ── 主循环 ──────────────────────────────────────────────────────────────────
while (( RUNNING )); do
  ui_render
  read_key || break
  case "$KEY" in
    UP|k)      SEL=$(( (SEL - 1 + $(page_row_count)) % $(page_row_count) )) ;;
    DOWN|j)    SEL=$(( (SEL + 1) % $(page_row_count) )) ;;
    LEFT|h)    adjust -1 ;;
    RIGHT|l)   adjust 1 ;;
    HOME)      SEL=0 ;;
    END)       SEL=$(( $(page_row_count) - 1 )) ;;
    F1)        switch_page 0 ;;
    F2)        switch_page 1 ;;
    F3)        switch_page 2 ;;
    F4)        switch_page 3 ;;
    F5)        switch_page 4 ;;
    $'\t')     switch_page $(( (PAGE + 1) % 5 )) ;;
    $'\r'|$'\n') ui_apply_item ;;
    A|a)       ui_apply_all ;;
    S|s)       ui_save ;;
    F|f)       run_action fan_full ;;
    R|r)       run_action restore_fan_curve ;;
    Q|q|ESC)   RUNNING=0 ;;
    *)         STATUS_MSG="按键: $KEY" ;;
  esac
done
