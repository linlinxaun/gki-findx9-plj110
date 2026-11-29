#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# 为 OPPO Find X9 (PLJ110 / MT6993 / Android 16) 构建 GKI 内核
#
# 设备 uname: 6.12.23-android16-5-g82efd98459a2-ab14457512-4k
#
# 设计要点：
#   * 源码只取 Google ACK（不需要 OPPO 开源包）
#   * 精确 checkout 设备 uname 中的 commit，否则符号 CRC 对不上
#   * 强校验 KMI_GENERATION=5 与 CLANG_VERSION=r536225，防止悄悄编出废品
#   * kleaf 用 --config=release；make 模式手工补 LOCALVERSION，产物 uname 与设备一致
# ---------------------------------------------------------------------------
set -euo pipefail
export LC_ALL=C

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
SRC="$ROOT/src"
DIST="$ROOT/out/dist"
ART="$ROOT/out/artifact"

ENGINE="${ENGINE:-make}"
KERNEL_COMMIT="${KERNEL_COMMIT:?KERNEL_COMMIT 未设置}"
BUILD_NUMBER="${BUILD_NUMBER:-14457512}"
KERNEL_SUFFIX="${KERNEL_SUFFIX:-}"
MANIFEST_BRANCH="${MANIFEST_BRANCH:-common-android16-6.12}"
MANIFEST_COMMIT="${MANIFEST_COMMIT:-}"
EXPECT_KMI_GEN="${EXPECT_KMI_GEN:-5}"
EXPECT_CLANG="${EXPECT_CLANG:-r536225}"
ALLOW_KMI_MISMATCH="${ALLOW_KMI_MISMATCH:-false}"

log()  { printf '\n[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
warn() { echo "::warning::$*"; }
die()  { echo "::error::$*" >&2; exit 1; }

log "引擎=$ENGINE commit=$KERNEL_COMMIT build=$BUILD_NUMBER suffix='$KERNEL_SUFFIX'"
log "工作目录: $ROOT"

# ---------------------------------------------------------------------------
# 1. repo 工具
# ---------------------------------------------------------------------------
mkdir -p "$HOME/bin"
if ! command -v repo >/dev/null 2>&1; then
  log "下载 repo"
  curl -fsSL https://storage.googleapis.com/git-repo-downloads/repo -o "$HOME/bin/repo"
  chmod +x "$HOME/bin/repo"
fi
export PATH="$HOME/bin:$PATH"

git config --global user.name  "gki-builder"   >/dev/null
git config --global user.email "gki-builder@localhost" >/dev/null
git config --global color.ui false
git config --global http.postBuffer 524288000 || true

# ---------------------------------------------------------------------------
# 2. 取 ACK 源码（kernel/manifest）
# ---------------------------------------------------------------------------
mkdir -p "$SRC"
cd "$SRC"

if [ ! -d .repo ]; then
  log "repo init ($MANIFEST_BRANCH)"
  repo init -u https://android.googlesource.com/kernel/manifest \
    -b "$MANIFEST_BRANCH" --depth=1 --no-clone-bundle
fi

if [ -n "$MANIFEST_COMMIT" ]; then
  log "把 manifest 钉到快照 $MANIFEST_COMMIT"
  (
    cd .repo/manifests
    git fetch --depth=1 origin "$MANIFEST_COMMIT" 2>/dev/null || git fetch origin
    git checkout -f "$MANIFEST_COMMIT"
  )
fi

log "repo sync（首次约 10~20 分钟）"
repo sync -c -j"$(nproc)" --no-tags --no-clone-bundle --force-sync

# ---------------------------------------------------------------------------
# 3. 钉住内核 commit（必须与设备 uname 的 g<sha> 一致）
# ---------------------------------------------------------------------------
cd "$SRC/common"
if ! git cat-file -e "${KERNEL_COMMIT}^{commit}" 2>/dev/null; then
  log "fetch $KERNEL_COMMIT"
  git fetch --depth=1 origin "$KERNEL_COMMIT" 2>/dev/null || {
    git fetch --unshallow origin 2>/dev/null || git fetch origin
    git fetch origin "$KERNEL_COMMIT"
  }
fi
git checkout -f "$KERNEL_COMMIT"
HEAD_SHA="$(git rev-parse HEAD)"
log "HEAD: $HEAD_SHA"
git --no-pager log -1 --format='%h %ci %s'

# ---------------------------------------------------------------------------
# 4. 强校验 KMI / 工具链
# ---------------------------------------------------------------------------
KMI_GEN="$(sed -n 's/^KMI_GENERATION=//p' build.config.constants | head -1)"
CLANG_VER="$(sed -n 's/^CLANG_VERSION=//p' build.config.constants | head -1)"
KMI_BRANCH="$(sed -n 's/^BRANCH=//p' build.config.constants | head -1)"
log "树信息: BRANCH=$KMI_BRANCH KMI_GENERATION=$KMI_GEN CLANG_VERSION=$CLANG_VER"

MISMATCH=""
[ "$KMI_GEN"   = "$EXPECT_KMI_GEN" ] || MISMATCH="${MISMATCH}KMI_GENERATION=$KMI_GEN(需 $EXPECT_KMI_GEN) "
[ "$CLANG_VER" = "$EXPECT_CLANG"   ] || MISMATCH="${MISMATCH}CLANG_VERSION=$CLANG_VER(需 $EXPECT_CLANG) "
if [ -n "$MISMATCH" ]; then
  if [ "$ALLOW_KMI_MISMATCH" = "true" ]; then
    warn "KMI/工具链不匹配但被允许继续: $MISMATCH"
  else
    die "KMI/工具链不匹配: $MISMATCH。换 KERNEL_COMMIT，或把 allow_kmi_mismatch 打开（不推荐）"
  fi
fi

CLANG_DIR="$SRC/prebuilts/clang/host/linux-x86/$CLANG_VER"
[ -d "$CLANG_DIR/bin" ] || die "找不到预编译 clang: $CLANG_DIR（manifest 快照可能过新，请传 MANIFEST_COMMIT）"
export PATH="$CLANG_DIR/bin:$PATH"
log "clang: $(clang --version | head -1)"

# ---------------------------------------------------------------------------
# 5. 编译
# ---------------------------------------------------------------------------
mkdir -p "$DIST" "$ART"

build_kleaf() {
  cd "$SRC"
  # bazel 缓存放到扩容后的卷，避免打满根分区
  export HOME="$SRC/.home"
  mkdir -p "$HOME"
  touch "$SRC/.bazelrc"
  if ! grep -q 'output_user_root' "$SRC/.bazelrc"; then
    echo "startup --output_user_root=$SRC/.bazelroot" >> "$SRC/.bazelrc"
  fi
  log "bazel 自检"
  tools/bazel --version 2>&1 | head -2 || warn "tools/bazel --version 失败，继续尝试构建"

  log "kleaf build //common:kernel_aarch64_dist（--config=release）"
  BUILD_NUMBER="$BUILD_NUMBER" tools/bazel build \
    --config=release \
    --dist_dir="$DIST" \
    //common:kernel_aarch64_dist
}

build_make() {
  cd "$SRC/common"
  local out="$SRC/out/make"
  rm -rf "$out"
  mkdir -p "$out"
  export PATH="$CLANG_DIR/bin:$SRC/prebuilts/build-tools/linux-x86/bin:$PATH"

  local jobs mk
  jobs="$(nproc)"
  mk=(make -C "$SRC/common" O="$out" ARCH=arm64 LLVM=1 -j"$jobs")

  log "gki_defconfig"
  "${mk[@]}" gki_defconfig

  local sha lv android_part
  sha="$(git rev-parse --short=12 HEAD)"
  android_part="${KMI_BRANCH%-*}"     # android16-6.12 -> android16
  lv="-${android_part}-${KMI_GEN}-g${sha}-ab${BUILD_NUMBER}-4k${KERNEL_SUFFIX}"
  log "LOCALVERSION=$lv"
  scripts/config --file "$out/.config" --set-str LOCALVERSION "$lv"
  scripts/config --file "$out/.config" --disable LOCALVERSION_AUTO
  "${mk[@]}" olddefconfig

  grep -E '^CONFIG_(ARM64_4K_PAGES|LOCALVERSION=|CFI_CLANG|LTO_CLANG_THIN)=' "$out/.config" || true
  grep -q '^CONFIG_ARM64_4K_PAGES=y' "$out/.config" || warn "不是 4K 页配置，产物 uname 可能与设备不符"

  log "make Image -j$jobs（约 30~60 分钟）"
  "${mk[@]}" Image

  cp "$out/arch/arm64/boot/Image" "$DIST/Image"
  [ -f "$out/System.map" ]   && cp "$out/System.map"   "$DIST/System.map"   || true
  [ -f "$out/Module.symvers" ] && cp "$out/Module.symvers" "$DIST/Module.symvers" || true
}

case "$ENGINE" in
  kleaf) build_kleaf ;;
  make)  build_make ;;
  *) die "未知 ENGINE=$ENGINE（只支持 kleaf / make）" ;;
esac

[ -f "$DIST/Image" ] || die "没有产出 $DIST/Image，请检查上面日志"

# ---------------------------------------------------------------------------
# 6. 产物收集与自检
# ---------------------------------------------------------------------------
log "收集产物"
cp -f "$DIST/Image" "$ART/Image"
for f in System.map Module.symvers kernel_aarch64_abi.stg vmlinux Image.lz4; do
  [ -f "$DIST/$f" ] && cp -f "$DIST/$f" "$ART/$f" || true
done
if [ ! -f "$ART/Module.symvers" ]; then
  found="$(find "$SRC/common" "$SRC/out" -maxdepth 4 -name Module.symvers -print -quit 2>/dev/null || true)"
  [ -n "$found" ] && cp -f "$found" "$ART/Module.symvers" || true
fi

DETECTED="$(strings -a "$ART/Image" | grep -oE '6\.12\.[0-9]+-android16-[0-9]+-g[0-9a-f]+-ab[0-9]+-4k' | head -1 || true)"
EXPECTED="6.12.23-android16-${EXPECT_KMI_GEN}-g${KERNEL_COMMIT}-ab${BUILD_NUMBER}-4k${KERNEL_SUFFIX}"

log "期望 uname: $EXPECTED"
log "实际 uname: ${DETECTED:-<未提取到>}"
if [ -z "$DETECTED" ]; then
  warn "没能从 Image 里提取版本串，请人工核对 include/generated/utsrelease.h"
elif [ "$DETECTED" != "$EXPECTED" ]; then
  warn "uname 与期望不一致：$DETECTED != $EXPECTED（不影响启动，但 vendor 模块 vermagic 可能不匹配）"
fi

IMG_SHA="$(sha256sum "$ART/Image" | awk '{print $1}')"
IMG_SIZE="$(stat -c%s "$ART/Image")"

cat > "$ART/build-info.txt" <<EOF
engine=${ENGINE}
kernel_commit=${HEAD_SHA}
build_number=${BUILD_NUMBER}
kmi_generation=${KMI_GEN}
clang=${CLANG_VER}
expected_uname=${EXPECTED}
detected_uname=${DETECTED}
image_sha256=${IMG_SHA}
image_size_bytes=${IMG_SIZE}
built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF

cat "$ART/build-info.txt"
ls -lh "$ART"