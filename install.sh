#!/bin/sh
# 安装 GZ302EA-Linux-Ctrl，合并替换旧的 3 个开机服务
set -e
[ "$(id -u)" -eq 0 ] || { echo "需要 root 权限运行" >&2; exit 1; }

SRC=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

echo "==> 停用旧的分散服务"
for s in asus-performance-mode.service asus-fan-curve.service asus-uv.service; do
  if systemctl list-unit-files "$s" >/dev/null 2>&1; then
    systemctl disable --now "$s" 2>/dev/null || true
    echo "  disabled: $s"
  fi
done

echo "==> 安装主程序与配置"
install -m 755 "$SRC/gz302ea-ctrl.py" /usr/local/sbin/gz302ea-ctrl.py
[ -f /etc/gz302ea-ctrl.conf ] && cp -a /etc/gz302ea-ctrl.conf /etc/gz302ea-ctrl.conf.bak
install -m 644 "$SRC/config.conf" /etc/gz302ea-ctrl.conf
install -m 644 "$SRC/systemd/gz302ea-ctrl.service" /etc/systemd/system/gz302ea-ctrl.service

echo "==> 启用并启动服务"
systemctl daemon-reload
systemctl enable --now gz302ea-ctrl.service
echo "==> 完成"
/usr/local/sbin/gz302ea-ctrl.py status
