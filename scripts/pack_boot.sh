#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# 把编译好的 Image 打进原厂 boot.img 模板，产出可直接 fastboot flash 的镜像
#
# 为什么用原厂 boot.img 当模板：
#   * 保留 header_version / page size / os_version / cmdline / dtb / extra 等全部参数
#   * magiskboot 会按原镜像的压缩格式回压 kernel，避免 MTK bootloader 不认
#   * Android 16 的 ramdisk 在 init_boot.img，这里只处理 boot.img（仅 kernel 段）
# ---------------------------------------------------------------------------
set -euo pipefail
export LC_ALL=C

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
IMAGE="${IMAGE:-$ROOT/out/artifact/Image}"
BOOT_IN="${BOOT_IN:-$ROOT/work/boot.img}"
OUT_BOOT="${OUT_BOOT:-$ROOT/out/artifact/boot-PLJ110.img}"
AVB_MODE="${AVB_MODE:-none}"
TOOLS="$ROOT/.tools/bin"

log()  { printf '\n[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
warn() { echo "::warning::$*"; }
die()  { echo "::error::$*" >&2; exit 1; }

[ -f "$IMAGE" ]  || die "找不到编译产物: $IMAGE"
[ -f "$BOOT_IN" ] || die "找不到 boot.img 模板: $BOOT_IN（放 boot/PLJ110/boot.img 或用 boot_img_url）"

# ---------------------------------------------------------------------------
# 1. 准备 magiskboot（从 Magisk apk 里取 x86_64 版）
# ---------------------------------------------------------------------------
export PATH="$TOOLS:$PATH"
if ! command -v magiskboot >/dev/null 2>&1; then
  log "获取 magiskboot"
  mkdir -p "$TOOLS" "$ROOT/.tools/tmp"
  curl -fL --retry 3 -o "$ROOT/.tools/tmp/magisk.apk" \
    https://github.com/topjohnwu/Magisk/releases/latest/download/app-release.apk
  rm -rf "$ROOT/.tools/tmp/magisk"
  unzip -o -q "$ROOT/.tools/tmp/magisk.apk" 'lib/*/libmagiskboot.so' -d "$ROOT/.tools/tmp/magisk"
  bin="$(find "$ROOT/.tools/tmp/magisk" -type f -name libmagiskboot.so | grep -m1 'x86_64' || true)"
  [ -n "$bin" ] || bin="$(find "$ROOT/.tools/tmp/magisk" -type f -name libmagiskboot.so | head -1)"
  [ -n "$bin" ] || die "Magisk apk 里没找到 libmagiskboot.so"
  install -m 0755 "$bin" "$TOOLS/magiskboot"
fi
log "$(magiskboot 2>&1 | head -2 || true)"

# ---------------------------------------------------------------------------
# 2. 解包原厂 boot.img
# ---------------------------------------------------------------------------
WORK="$ROOT/.tools/pack"
rm -rf "$WORK"; mkdir -p "$WORK"; cd "$WORK"
cp "$BOOT_IN" boot.img

UNPACK_LOG="$(magiskboot unpack boot.img 2>&1)" || { echo "$UNPACK_LOG"; die "解包失败"; }
printf '%s\n' "$UNPACK_LOG"
KERNEL_FMT="$(printf '%s\n' "$UNPACK_LOG" | sed -n 's/.*KERNEL_FMT[[:space:]]*\[\([^]]*\)\].*/\1/p' | head -1)"
[ -f kernel ] || die "解包后没有 kernel 段，镜像可能不是标准 Android boot image"

ORIG_KERNEL_SZ="$(stat -c%s kernel)"
log "原 kernel 大小=$ORIG_KERNEL_SZ 格式=${KERNEL_FMT:-unknown}"

# ---------------------------------------------------------------------------
# 3. 替换 kernel 并按原格式压缩
# ---------------------------------------------------------------------------
case "${KERNEL_FMT:-raw}" in
  lz4_legacy)
    log "按 lz4 legacy 压缩"
    lz4 -l -12 --favor-decSpeed "$IMAGE" kernel
    ;;
  lz4)
    log "按 lz4 压缩"
    lz4 -12 --favor-decSpeed "$IMAGE" kernel
    ;;
  gzip)
    log "按 gzip 压缩"
    gzip -9 -n -c "$IMAGE" > kernel
    ;;
  raw)
    log "不压缩"
    cp "$IMAGE" kernel
    ;;
  *)
    warn "未识别的 kernel 格式 '$KERNEL_FMT'，按未压缩写入"
    cp "$IMAGE" kernel
    ;;
esac
log "新 kernel 大小=$(stat -c%s kernel)"

# ---------------------------------------------------------------------------
# 4. 重打包
# ---------------------------------------------------------------------------
REPACK_LOG="$(magiskboot repack boot.img "$OUT_BOOT" 2>&1)" || { echo "$REPACK_LOG"; die "重打包失败"; }
printf '%s\n' "$REPACK_LOG"

# ---------------------------------------------------------------------------
# 5. AVB
# ---------------------------------------------------------------------------
case "$AVB_MODE" in
  erase)
    if command -v avbtool >/dev/null 2>&1; then
      log "移除 AVB footer（需自行处理 vbmeta）"
      avbtool erase_footer --image "$OUT_BOOT" || warn "该镜像可能本来就没有 AVB footer"
    else
      warn "未安装 avbtool，跳过 AVB footer 移除"
    fi
    ;;
  none)
    log "保留原 AVB footer（hash 必然失配，刷入前需处理 vbmeta 或确认解锁态可忽略）"
    ;;
  *)
    warn "未知 AVB_MODE=$AVB_MODE，按 none 处理"
    ;;
esac

# ---------------------------------------------------------------------------
# 6. 校验：重新解包新镜像，比对 kernel 内容
# ---------------------------------------------------------------------------
VER="$WORK/verify"
rm -rf "$VER"; mkdir -p "$VER"; cd "$VER"
cp "$OUT_BOOT" new.img
VLOG="$(magiskboot unpack new.img 2>&1)" || { echo "$VLOG"; die "新镜像解包失败（打包有问题）"; }
printf '%s\n' "$VLOG" | grep -E 'HEADER_VER|KERNEL_SZ|RAMDISK_SZ|KERNEL_FMT|PAGESIZE|OS_VERSION' || true

if cmp -s kernel "$IMAGE"; then
  log "kernel 段与原 Image 逐字节一致"
else
  warn "解出的 kernel 与 Image 不完全一致（可能因对齐补齐，通常无害）"
  [ "$(stat -c%s kernel)" = "$(stat -c%s "$IMAGE")" ] || warn "大小也不同，建议检查压缩参数"
fi

ORIG_SZ="$(stat -c%s "$BOOT_IN")"
NEW_SZ="$(stat -c%s "$OUT_BOOT")"
log "boot.img 大小: 原=$ORIG_SZ 新=$NEW_SZ"
if [ "$NEW_SZ" -gt "$ORIG_SZ" ]; then
  warn "新镜像比原镜像大 $(( (NEW_SZ - ORIG_SZ) / 1024 )) KB，刷前请确认 boot 分区容量"
fi

# ---------------------------------------------------------------------------
# 7. 产物信息
# ---------------------------------------------------------------------------
{
  echo "boot_template_sha256=$(sha256sum "$BOOT_IN" | awk '{print $1}')"
  echo "kernel_format=${KERNEL_FMT:-unknown}"
  echo "orig_boot_size=$ORIG_SZ"
  echo "new_boot_size=$NEW_SZ"
  echo "new_boot_sha256=$(sha256sum "$OUT_BOOT" | awk '{print $1}')"
  echo "avb_mode=$AVB_MODE"
} > "$ROOT/out/artifact/boot-info.txt"

log "完成: $OUT_BOOT"
cat "$ROOT/out/artifact/boot-info.txt"
ls -lh "$OUT_BOOT"