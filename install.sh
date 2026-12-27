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
echo "==> 完成"
/usr/local/sbin/gz302ea-ctrl.sh status
