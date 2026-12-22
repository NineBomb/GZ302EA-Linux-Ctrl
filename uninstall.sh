#!/bin/sh
# 卸载 GZ302EA-Linux-Ctrl 并恢复出厂风扇曲线与降压默认值
set -e
[ "$(id -u)" -eq 0 ] || { echo "需要 root 权限运行" >&2; exit 1; }

echo "==> 停止并禁用服务"
systemctl disable --now gz302ea-ctrl.service 2>/dev/null || true

echo "==> 恢复安全默认（风扇曲线 / CO=0 / Tctl=95 / balanced）"
/usr/local/sbin/gz302ea-ctrl.py reset || true

echo "==> 移除安装文件"
rm -f /usr/local/sbin/gz302ea-ctrl.py /etc/systemd/system/gz302ea-ctrl.service
systemctl daemon-reload
echo "==> 完成。旧服务仍存在但已 disable，如需恢复："
echo "    systemctl enable --now asus-performance-mode.service asus-fan-curve.service asus-uv.service"
