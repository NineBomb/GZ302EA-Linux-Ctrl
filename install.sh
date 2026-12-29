#!/bin/sh
# 安装 GZ302EA-Linux-Ctrl，合并替换旧的 3 个开机服务
set -e
[ "$(id -u)" -eq 0 ] || { echo "需要 root 权限运行" >&2; exit 1; }

SRC=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

BACKUP=/root/gz302ea-ctrl-legacy-backup
echo "==> 停用并清理旧的分散服务与脚本（先备份到 $BACKUP）"
mkdir -p "$BACKUP"
for s in asus-performance-mode.service asus-fan-curve.service asus-uv.service cpufreq-performance.service; do
  if systemctl list-unit-files "$s" >/dev/null 2>&1; then
    systemctl disable --now "$s" 2>/dev/null || true
    if [ -f "/etc/systemd/system/$s" ]; then
      cp -a "/etc/systemd/system/$s" "$BACKUP/"
      rm -f "/etc/systemd/system/$s"
    fi
    echo "  removed: $s"
  fi
done
for f in /usr/local/sbin/asus-fan-curve.sh /usr/local/sbin/asus-uv.py /usr/local/sbin/gh_uv.py /etc/asus-fan-curve.backup; do
  if [ -f "$f" ]; then
    cp -a "$f" "$BACKUP/"
    rm -f "$f"
    echo "  removed: $f"
  fi
done
rm -rf /usr/local/sbin/__pycache__ /var/lib/gz302ea-ctrl/state.json

echo "==> 安装主程序与配置"
install -m 755 "$SRC/gz302ea-ctrl.sh" /usr/local/sbin/gz302ea-ctrl.sh
install -m 755 "$SRC/gz302ea-menu.sh" /usr/local/sbin/gz302ea-menu
rm -f /usr/local/sbin/gz302ea-ctrl.py /usr/local/sbin/gz302ea-menu.py   # 移除旧 Python 版
[ -f /etc/gz302ea-ctrl.conf ] && cp -a /etc/gz302ea-ctrl.conf /etc/gz302ea-ctrl.conf.bak
install -m 644 "$SRC/config.conf" /etc/gz302ea-ctrl.conf
install -m 644 "$SRC/systemd/gz302ea-ctrl.service" /etc/systemd/system/gz302ea-ctrl.service
# 开机早期 SMU/EC 可能尚未接受 PPT 写入，失败后自动重试（15s 间隔，最多 6 次）
mkdir -p /etc/systemd/system/gz302ea-ctrl.service.d
install -m 644 "$SRC/systemd/retry.conf" /etc/systemd/system/gz302ea-ctrl.service.d/retry.conf

echo "==> 启用并启动服务"
systemctl daemon-reload
systemctl enable gz302ea-ctrl.service
systemctl restart gz302ea-ctrl.service

echo "==> 编译安装 gz302ea-sched（标准接口层；无 gcc 时跳过）"
if command -v gcc >/dev/null 2>&1; then
  SCHED_TMP=$(mktemp -d)
  SCHED_OK=1
  for bin in gz302ea-sched gz302ea-ctl; do
    if gcc -O2 -std=c11 -Wall -Wextra -static -o "$SCHED_TMP/$bin" "$SRC/sched/$bin.c" 2>/dev/null; then
      :
    elif gcc -O2 -std=c11 -Wall -Wextra -o "$SCHED_TMP/$bin" "$SRC/sched/$bin.c"; then
      echo "  注意: $bin 静态链接不可用，已回退动态链接"
    else
      SCHED_OK=0
      echo "  编译失败: $bin" >&2
    fi
  done
  if [ "$SCHED_OK" = 1 ]; then
    install -m 755 "$SCHED_TMP/gz302ea-sched" /usr/local/sbin/gz302ea-sched
    install -m 755 "$SCHED_TMP/gz302ea-ctl" /usr/local/bin/gz302ea-ctl
    [ -f /etc/gz302ea-sched.conf ] && cp -a /etc/gz302ea-sched.conf /etc/gz302ea-sched.conf.bak
    install -m 644 "$SRC/sched/gz302ea-sched.conf" /etc/gz302ea-sched.conf
    install -m 644 "$SRC/systemd/gz302ea-sched.service" /etc/systemd/system/gz302ea-sched.service
    mkdir -p /usr/local/share/doc/gz302ea-ctrl
    install -m 644 "$SRC/docs/api.md" /usr/local/share/doc/gz302ea-ctrl/api.md
    systemctl daemon-reload
    systemctl enable gz302ea-sched.service
    systemctl restart gz302ea-sched.service
    echo "  installed: /usr/local/sbin/gz302ea-sched /usr/local/bin/gz302ea-ctl"
  else
    echo "  sched 编译失败，主服务不受影响" >&2
  fi
  rm -rf "$SCHED_TMP"
else
  echo "  未找到 gcc，跳过 gz302ea-sched（安装 gcc 后重跑 install.sh 即可）"
fi

echo "==> 安装 vm.* 管辖件（准绳 = repo vm/，看门狗随 gz302ea-sched 心跳监护）"
[ -f /etc/sysctl.d/98-perf-tuning.conf ] && cp -a /etc/sysctl.d/98-perf-tuning.conf /etc/sysctl.d/98-perf-tuning.conf.bak
install -m 644 "$SRC/vm/98-perf-tuning.conf" /etc/sysctl.d/98-perf-tuning.conf
install -m 644 "$SRC/vm/vm-boot-snapshot.service" /etc/systemd/system/vm-boot-snapshot.service
systemctl daemon-reload
systemctl enable vm-boot-snapshot.service
sysctl --system >/dev/null 2>&1 || true

echo "==> 完成"
/usr/local/sbin/gz302ea-ctrl.sh status
