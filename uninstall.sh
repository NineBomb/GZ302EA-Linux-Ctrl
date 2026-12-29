#!/bin/sh
# 卸载 GZ302EA-Linux-Ctrl 并恢复出厂风扇曲线与降压默认值
set -e
[ "$(id -u)" -eq 0 ] || { echo "需要 root 权限运行" >&2; exit 1; }

echo "==> 停止并禁用服务"
systemctl disable --now gz302ea-ctrl.service 2>/dev/null || true
systemctl disable --now gz302ea-sched.service 2>/dev/null || true
systemctl disable --now vm-boot-snapshot.service 2>/dev/null || true
rm -f /etc/systemd/system/vm-boot-snapshot.service

echo "==> 恢复安全默认（风扇曲线 / CO=0 / Tctl=95 / balanced）"
/usr/local/sbin/gz302ea-ctrl.sh reset || true

echo "==> 移除安装文件"
rm -f /usr/local/sbin/gz302ea-ctrl.sh /usr/local/sbin/gz302ea-menu /usr/local/sbin/gz302ea-ctrl.py /etc/systemd/system/gz302ea-ctrl.service
rm -rf /etc/systemd/system/gz302ea-ctrl.service.d
rm -f /usr/local/sbin/gz302ea-sched /usr/local/bin/gz302ea-ctl /etc/systemd/system/gz302ea-sched.service
rm -rf /run/gz302ea-sched /usr/local/share/doc/gz302ea-ctrl
systemctl daemon-reload
echo "==> 完成。旧服务与脚本已备份在 /root/gz302ea-ctrl-legacy-backup，如需恢复请从该目录拷回并 enable。"
echo "    /etc/gz302ea-sched.conf 与 /etc/gz302ea-ctrl.conf 保留未动。"
