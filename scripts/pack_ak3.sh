#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# 把编译好的 Image 打成 AnyKernel3 刷机包（zip）
#
# 参考：
#   * tiann/KernelSU discussion #952（GKI 内核 AK3 打包教程）
#   * WildKernels/AnyKernel3 gki-2.0 分支的 anykernel.sh（GKI 2.0 适配）
#
# 刷入方式：
#   * TWRP / OrangeFox 直接刷
#   * 已 root：HorizonKernelFlasher / Kernel Flasher / KSU 管理器内刷
#   * 无 root 无 recovery：用 artifact 里的 boot-PLJ110.img 走 fastboot
# ---------------------------------------------------------------------------
set -euo pipefail
export LC_ALL=C

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
IMAGE="${IMAGE:-$ROOT/out/artifact/Image}"
ART="$ROOT/out/artifact"
AK3_DIR="$ROOT/.tools/AnyKernel3"
OUT_ZIP="$ART/AnyKernel3-PLJ110.zip"

log()  { printf '\n[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
warn() { echo "::warning::$*"; }
die()  { echo "::error::$*" >&2; exit 1; }

[ -f "$IMAGE" ] || die "找不到编译产物: $IMAGE"

# ---------------------------------------------------------------------------
# 1. 拉取 AnyKernel3 模板
# ---------------------------------------------------------------------------
log "克隆 AnyKernel3"
rm -rf "$AK3_DIR"
git clone --depth=1 https://github.com/osm0sis/AnyKernel3 "$AK3_DIR" \
  || die "AnyKernel3 克隆失败"
rm -rf "$AK3_DIR/.git"

# 清掉模板自带的示例内核文件
rm -f "$AK3_DIR/zImage" "$AK3_DIR/Image" "$AK3_DIR/Image.gz" \
      "$AK3_DIR/Image.gz-dtb" "$AK3_DIR/Image-dtb" "$AK3_DIR/dtb" \
      "$AK3_DIR/rt2860.bin" 2>/dev/null || true

# ---------------------------------------------------------------------------
# 2. 写入 GKI 2.0 版 anykernel.sh
# ---------------------------------------------------------------------------
log "生成 anykernel.sh"
cat > "$AK3_DIR/anykernel.sh" <<'EOF'
### AnyKernel3 Ramdisk Mod Script
## osm0sis @ xda-developers
### GKI 2.0 template for OPPO Find X9 (PLJ110) / MT6993 / Android 16
### ref: tiann/KernelSU discussion #952, WildKernels/AnyKernel3 gki-2.0

### AnyKernel setup
# global properties
properties() { '
kernel.string=@KERNEL_STRING@
do.devicecheck=0
do.modules=0
do.systemless=0
do.cleanup=1
do.cleanuponabort=0
do.check_boot_version=0
device.name1=
device.name2=
device.name3=
device.name4=
device.name5=
supported.versions=
supported.patchlevels=
supported.vendorpatchlevels=
'; } # end properties

### AnyKernel install
## boot shell variables
block=boot
is_slot_device=auto
ramdisk_compression=auto
patch_vbmeta_flag=auto
no_magisk_check=1

# import functions/variables and setup patching - see for reference (DO NOT REMOVE)
. tools/ak3-core.sh

# GKI check: 只允许 android16-6.12 GKI 设备刷入
kernel_version=$(cat /proc/version | awk -F '-' '{print $1}' | awk '{print $3}')
case $kernel_version in
    6.12*) gki_ok=true ;;
    *)     gki_ok=false ;;
esac
ui_print " " "  -> running kernel: $(uname -r)"
ui_print " " "  -> GKI android16-6.12 check: $gki_ok"
$gki_ok || abort "  -> device kernel is not android16-6.12 GKI, abort."

# boot install
split_boot

if [ -f "$SPLITIMG/ramdisk.cpio" ]; then
    unpack_ramdisk
    write_boot
else
    flash_boot
fi

ui_print " " "Install complete. Reboot to apply."
## end boot install
EOF

# kernel.string 注入实际信息
KERNEL_STRING="GKI PLJ110 (MT6993) SukiSU+SUSFS"
if [ -f "$ART/build-info.txt" ]; then
  U=$(grep -E '^detected_uname=' "$ART/build-info.txt" | cut -d= -f2 || true)
  K=$(grep -E '^ksu_variant='   "$ART/build-info.txt" | cut -d= -f2 || true)
  [ -n "$U" ] && KERNEL_STRING="GKI PLJ110 $U ($K+SUSFS)"
fi
sed -i "s|@KERNEL_STRING@|$KERNEL_STRING|g" "$AK3_DIR/anykernel.sh"
log "kernel.string = $KERNEL_STRING"

# ---------------------------------------------------------------------------
# 3. 放入内核并打包
# ---------------------------------------------------------------------------
log "复制内核"
cp -f "$IMAGE" "$AK3_DIR/Image"

log "zip 打包"
cd "$AK3_DIR"
rm -f "$OUT_ZIP"
zip -r9 "$OUT_ZIP" . -x '*.git*' > /dev/null
cd "$ROOT"

if [ ! -f "$OUT_ZIP" ]; then die "AK3 zip 生成失败"; fi

# ---------------------------------------------------------------------------
# 4. 校验与信息
# ---------------------------------------------------------------------------
log "AK3 zip 内容："
unzip -l "$OUT_ZIP" | grep -E 'anykernel.sh|META-INF/com/google/android/(update-binary|updater-script)|Image$|ak3-core.sh' || true

ZIP_SHA="$(sha256sum "$OUT_ZIP" | awk '{print $1}')"
ZIP_SIZE="$(stat -c%s "$OUT_ZIP")"

cat > "$ART/ak3-info.txt" <<EOF
ak3_zip=AnyKernel3-PLJ110.zip
kernel_string=$KERNEL_STRING
zip_sha256=$ZIP_SHA
zip_size_bytes=$ZIP_SIZE
flash_targets=TWRP / HorizonKernelFlasher / Kernel Flasher / KSU manager
EOF

log "完成: $OUT_ZIP"
cat "$ART/ak3-info.txt"
ls -lh "$OUT_ZIP"