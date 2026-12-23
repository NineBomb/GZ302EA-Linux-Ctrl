#!/usr/bin/env bash
# 复刻：为当前 Arch 内核编译安装带 no_vpe_idle_pg 补丁的 amdgpu.ko
# 用法：sudo bash scripts/build-amdgpu-patched.sh [内核版本号，默认 uname -r]
set -euo pipefail
KVER=${1:-$(uname -r)}
BASE=${KVER%-arch1-1}          # 例如 7.3.9
WORK=${WORK:-/tmp/gz302ea-kbuild}
REPO_DIR=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)

echo "==> 内核 $KVER，工作目录 $WORK"
mkdir -p "$WORK"
cd "$WORK"

if [ ! -d "linux-$BASE" ]; then
  curl -L -C - --retry 10 -o "linux-$BASE.tar.xz" \
    "https://cdn.kernel.org/pub/linux/kernel/v${BASE%%.*}.x/linux-$BASE.tar.xz"
  tar xf "linux-$BASE.tar.xz"
fi
cd "linux-$BASE"

patch -N -p1 < "$REPO_DIR/patches/no_vpe_idle_pg.patch" || true
cp "/usr/lib/modules/$KVER/build/.config" .config

# define_trace.h 需要 kernel build 树中的 trace 头文件
sudo mkdir -p "/usr/lib/modules/$KVER/build/drivers/gpu/drm/amd/amdgpu"
sudo ln -sf "$PWD/drivers/gpu/drm/amd/amdgpu/amdgpu_trace.h" \
  "/usr/lib/modules/$KVER/build/drivers/gpu/drm/amd/amdgpu/amdgpu_trace.h"

make -C "/usr/lib/modules/$KVER/build" M="$PWD/drivers/gpu/drm/amd/amdgpu" -j"$(nproc)"
cd drivers/gpu/drm/amd/amdgpu
strip -g amdgpu.ko
zstd -19 -f -o amdgpu.ko.zst amdgpu.ko

echo "==> 备份原模块并安装补丁模块"
sudo cp -a "/usr/lib/modules/$KVER/kernel/drivers/gpu/drm/amd/amdgpu/amdgpu.ko.zst" \
  /root/amdgpu.ko.zst.orig
sudo install -m 644 amdgpu.ko.zst \
  "/usr/lib/modules/$KVER/kernel/drivers/gpu/drm/amd/amdgpu/amdgpu.ko.zst"
sudo depmod -a

echo "==> 在启动项加入 no_vpe_idle_pg=1（如未存在）并重建 initramfs"
for f in /boot/loader/entries/arch.conf /boot/loader/entries/arch-lts.conf; do
  [ -f "$f" ] || continue
  grep -q no_vpe_idle_pg "$f" || sudo sed -i 's/\(\boptions\b.*\)/\1 amdgpu.no_vpe_idle_pg=1/' "$f"
done
sudo mkinitcpio -P
echo "==> 完成，重启后验证：cat /sys/module/amdgpu/parameters/no_vpe_idle_pg"
