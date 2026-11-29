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
KSU_VARIANT="${KSU_VARIANT:-sukisu-ultra}"
ENABLE_SUSFS="${ENABLE_SUSFS:-true}"
OFFICIAL_SYMVERS_URL="${OFFICIAL_SYMVERS_URL:-}"
STRICT_CRC="${STRICT_CRC:-false}"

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
# repo 为项目创建的 remote 名取自 manifest（kernel manifest 用 aosp），不是 origin
KREMOTE="$(git remote | head -1 || true)"
[ -z "$KREMOTE" ] && KREMOTE="aosp"
KREMOTE_URL="$(git remote get-url "$KREMOTE" 2>/dev/null || echo "https://android.googlesource.com/kernel/common")"
log "kernel repo remote: $KREMOTE ($KREMOTE_URL)"

# ---------------------------------------------------------------------------
# 短 SHA -> 全 SHA：git 协议只接受 40 位完整 SHA，12 位缩写会报
# "couldn't find remote ref"；googlesource 也不支持 --shallow-since。
# 用 googlesource 的 JSON API 一次 HTTP 请求补全（毫秒级），再 --depth=1
# 定点 fetch 单个 commit（秒级）。make 模式的 uname 由 CONFIG_LOCALVERSION
# 硬写，不需要 git 历史，所以浅 fetch 完全够用。
# 注意 gitiles 路径格式：/+/<sha>（加号后必须有斜杠）。
# ---------------------------------------------------------------------------
resolve_full_sha() {
  local short="$1" raw full
  [ "${#short}" -eq 40 ] && { echo "$short"; return 0; }
  raw="$(curl -fsSL --retry 3 --connect-timeout 20 \
    "${KREMOTE_URL%/}/+/${short}?format=JSON" 2>/dev/null)" || return 1
  full="$(printf '%s' "$raw" | grep -oE '"commit": *"[0-9a-f]{40}"' \
    | grep -oE '[0-9a-f]{40}' | head -1 || true)"
  [ -n "$full" ] && echo "$full"
}

have_commit() { git cat-file -e "${KERNEL_COMMIT}^{commit}" 2>/dev/null; }

RESOLVED_SHA="$(resolve_full_sha "$KERNEL_COMMIT" || true)"
log "commit 解析: ${KERNEL_COMMIT} -> ${RESOLVED_SHA:-<失败>}"

if ! have_commit && [ -n "$RESOLVED_SHA" ]; then
  log "定点浅 fetch（仅拉 1 个 commit，秒级）"
  git fetch --depth=1 "$KREMOTE" "$RESOLVED_SHA" || warn "定点浅 fetch 失败"
fi

if ! have_commit && [ -n "$RESOLVED_SHA" ]; then
  log "兜底 1：绕过 remote 配置，直接按 URL 定点 fetch"
  git fetch --depth=1 "$KREMOTE_URL" "$RESOLVED_SHA" || warn "URL 定点 fetch 失败"
fi

if ! have_commit; then
  log "兜底 2：fetch 分支 android16-6.12 最近 800 个提交（覆盖数月历史）"
  git fetch --depth=800 "$KREMOTE" android16-6.12 || warn "分支 800 深度 fetch 失败"
fi

if ! have_commit; then
  warn "定点 fetch 全部失败，最后手段 unshallow（全历史，可能 10+ 分钟）"
  git fetch --unshallow "$KREMOTE" || die "unshallow 失败"
fi

have_commit || die "commit $KERNEL_COMMIT 不在本地历史中，请人工检查分支/commit 是否正确"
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

# ---------------------------------------------------------------------------
# 4.2 clang 自动找回：kernel 钉旧 commit 而 manifest tip 已滚动到新 clang 时，
#     prebuilts 里不会有 build.config.constants 要求的版本。按内核 commit 日期
#     从 kernel/manifest 历史里找同期 manifest，取出它钉住的 prebuilts/clang
#     revision，再用 gitiles archive 只下载所需 clang 目录（不动 repo 状态）。
# ---------------------------------------------------------------------------
CLANG_BASE="$SRC/prebuilts/clang/host/linux-x86"
GS_BASE="$(printf '%s' "$KREMOTE_URL" | sed -E 's#^(https?://[^/]+)/.*#\1#')"
GS_CLANG_URL="$GS_BASE/platform/prebuilts/clang/host/linux-x86"
CLANG_REF=""

gs_json() { curl -fsSL --retry 2 --connect-timeout 20 "$1" 2>/dev/null || true; }

clang_in_tree() {  # $1 = revision 或分支；命中返回 0
  gs_json "${GS_CLANG_URL%/}/+/$1/?format=JSON" | grep -q "\"name\": *\"clang-$CLANG_VER\""
}

find_clang_ref() {
  local kdate c rev
  kdate="$(git -C "$SRC/common" log -1 --format=%cI "${RESOLVED_SHA:-$KERNEL_COMMIT}" 2>/dev/null || true)"
  if [ -n "$kdate" ] \
    && git -C "$SRC/.repo/manifests" fetch --quiet --depth=1000 origin "$MANIFEST_BRANCH" 2>/dev/null; then
    while read -r c; do
      [ -n "$c" ] || continue
      for f in $(git -C "$SRC/.repo/manifests" ls-tree -r --name-only "$c" 2>/dev/null | grep '\.xml$'); do
        rev="$(git -C "$SRC/.repo/manifests" show "$c:$f" 2>/dev/null | python3 -c '
import sys, xml.etree.ElementTree as ET
try:
    root = ET.fromstring(sys.stdin.read())
except Exception:
    raise SystemExit(0)
for p in root.iter("project"):
    if p.get("path") == "prebuilts/clang/host/linux-x86":
        r = p.get("revision", "")
        if r:
            print(r)
            break
' 2>/dev/null | head -1)"
        if [ -n "$rev" ] && clang_in_tree "$rev"; then
          echo "$rev"
          return 0
        fi
      done
    done < <(git -C "$SRC/.repo/manifests" log --format=%H --before="$kdate" -8 FETCH_HEAD 2>/dev/null)
  fi
  for b in main-kernel-build-2024 main-kernel-build-2025 main-kernel-build-2026; do
    if clang_in_tree "refs/heads/$b"; then
      echo "refs/heads/$b"
      return 0
    fi
  done
  return 1
}

if [ ! -d "$CLANG_BASE/$CLANG_VER/bin" ]; then
  warn "prebuilts 缺少 clang $CLANG_VER（manifest tip 已滚动），自动找回同期版本"
  CLANG_REF="$(find_clang_ref || true)"
  if [ -n "$CLANG_REF" ]; then
    log "clang 来源 revision: $CLANG_REF，gitiles archive 下载 clang-$CLANG_VER"
    mkdir -p "$CLANG_BASE"
    if curl -fL --retry 2 --connect-timeout 30 --max-time 1800 \
      "$GS_CLANG_URL/+archive/$CLANG_REF/clang-$CLANG_VER.tar.gz" -o "$SRC/clang.tgz" \
      && mkdir -p "$CLANG_BASE/$CLANG_VER" \
      && tar -xzf "$SRC/clang.tgz" -C "$CLANG_BASE/$CLANG_VER" \
      && [ -d "$CLANG_BASE/$CLANG_VER/bin" ]; then
      log "clang $CLANG_VER 已就位（archive 模式）"
      rm -f "$SRC/clang.tgz"
    else
      rm -f "$SRC/clang.tgz"
      warn "archive 下载失败，回退 git fetch 该 revision"
      PREMOTE="$(git -C "$CLANG_BASE" remote | head -1 || true)"
      [ -z "$PREMOTE" ] && PREMOTE="aosp"
      ( cd "$CLANG_BASE" \
        && git fetch --depth=1 "$PREMOTE" "$CLANG_REF" \
        && git checkout -f "$CLANG_REF" ) || die "无法恢复 clang $CLANG_VER"
    fi
  else
    die "找不到包含 clang $CLANG_VER 的 prebuilts revision（请手动传 MANIFEST_COMMIT=同期快照）"
  fi
fi

CLANG_DIR="$CLANG_BASE/$CLANG_VER"
[ -d "$CLANG_DIR/bin" ] || die "找不到预编译 clang: $CLANG_DIR（自动找回失败，请传 MANIFEST_COMMIT）"
export PATH="$CLANG_DIR/bin:$PATH"
log "clang: $(clang --version | head -1)"

# ---------------------------------------------------------------------------
# 4.5 KernelSU / SUSFS 集成（编译前打补丁）
# ---------------------------------------------------------------------------
setup_ksu_susfs() {
  if [ "$KSU_VARIANT" = "none" ] && [ "$ENABLE_SUSFS" != "true" ]; then
    log "未启用 KernelSU / SUSFS，跳过补丁"
    return
  fi

  if [ "$KSU_VARIANT" != "none" ]; then
    case "$KSU_VARIANT" in
      sukisu-ultra) KSU_HOST="SukiSU-Ultra/SukiSU-Ultra"; KSU_BRANCH="kernel-next" ;;
      resukisu)     KSU_HOST="ReSukiSU/ReSukiSU";         KSU_BRANCH="main" ;;
      ksu-next)     KSU_HOST="rifsxd/KernelSU-Next";      KSU_BRANCH="next" ;;
      ksu)          KSU_HOST="tiann/KernelSU";            KSU_BRANCH="main" ;;
      *) die "未知 KSU_VARIANT=$KSU_VARIANT" ;;
    esac
    log "集成 KernelSU: $KSU_HOST @ $KSU_BRANCH"
    curl -fLSs "https://raw.githubusercontent.com/$KSU_HOST/$KSU_BRANCH/kernel/setup.sh" \
      | bash -s "$KSU_BRANCH" || die "KernelSU setup.sh 执行失败"
    [ -d "$SRC/common/KernelSU" ] || die "KernelSU 目录未生成，检查 setup.sh"
  fi

  if [ "$ENABLE_SUSFS" = "true" ]; then
    log "拉取 susfs4ksu 补丁（分支 gki-android16-6.12）"
    rm -rf "$SRC/susfs4ksu"
    git clone --depth=1 https://gitlab.com/susfs4ksu/susfs4ksu -b gki-android16-6.12 "$SRC/susfs4ksu" \
      || die "susfs4ksu 克隆失败"
    cp -f "$SRC/susfs4ksu/kernel_patches/fs/"*      "$SRC/common/fs/"      || true
    cp -f "$SRC/susfs4ksu/kernel_patches/include/"* "$SRC/common/include/" || true
    gki_patch="$SRC/susfs4ksu/kernel_patches/50_add_susfs_in_gki-android16-6.12.patch"
    [ -f "$gki_patch" ] || die "缺少 susfs GKI 补丁: $gki_patch"
    ( cd "$SRC/common" && patch -p1 --forward < "$gki_patch" ) \
      || die "susfs GKI 补丁应用失败，请看上方 hunk 输出"
    if [ "$KSU_VARIANT" != "none" ] && [ -d "$SRC/common/KernelSU" ]; then
      ksu_patch="$(find "$SRC/susfs4ksu/kernel_patches" -maxdepth 1 -name '60_add_susfs_in_ksu-*.patch' | sort | tail -1)"
      if [ -n "$ksu_patch" ]; then
        log "应用 KSU 侧 susfs 补丁: $(basename "$ksu_patch")"
        ( cd "$SRC/common/KernelSU" && patch -p1 --forward < "$ksu_patch" ) \
          || warn "KSU 侧 susfs 补丁有 hunk 失败，检查日志"
      else
        warn "未找到 60_add_susfs_in_ksu-*.patch，CONFIG_KSU_SUSFS_* 将无效"
      fi
    fi
    log "追加 SUSFS/KSU 配置到 gki_defconfig"
    cat >> "$SRC/common/arch/arm64/configs/gki_defconfig" <<'EOF'
CONFIG_KSU=y
CONFIG_KSU_SUSFS=y
CONFIG_KSU_SUSFS_SUS_MOUNT=y
CONFIG_KSU_SUSFS_AUTO_ADD_SUS_KSU_DEFAULT_MOUNT=y
CONFIG_KSU_SUSFS_AUTO_ADD_SUS_BIND_MOUNT=y
CONFIG_KSU_SUSFS_SUS_PATH=y
CONFIG_KSU_SUSFS_SUS_KSTAT=y
CONFIG_KSU_SUSFS_TRY_UMOUNT=y
CONFIG_KSU_SUSFS_AUTO_ADD_TRY_UMOUNT_FOR_BIND_MOUNT=y
CONFIG_KSU_SUSFS_SPOOF_UNAME=y
CONFIG_KSU_SUSFS_ENABLE_LOG=y
CONFIG_KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS=y
CONFIG_KSU_SUSFS_SPOOF_CMDLINE_OR_BOOTCONFIG=y
CONFIG_KSU_SUSFS_OPEN_REDIRECT=y
CONFIG_KSU_SUSFS_SUS_MAP=y
CONFIG_TMPFS_XATTR=y
CONFIG_TMPFS_POSIX_ACL=y
EOF
  fi
}

# ---------------------------------------------------------------------------
# 4.6 与官方 GKI 的符号 CRC 对比（评估 SUSFS 破坏 KMI 的程度）
# ---------------------------------------------------------------------------
check_crc() {
  if [ -z "$OFFICIAL_SYMVERS_URL" ]; then
    log "未提供官方 Module.symvers URL，跳过 CRC 对比"
    return
  fi
  [ -f "$ART/Module.symvers" ] || { warn "本地无 Module.symvers，跳过 CRC 对比"; return; }
  log "下载官方 Module.symvers: $OFFICIAL_SYMVERS_URL"
  curl -fL --retry 3 --connect-timeout 20 -o "$SRC/official.symvers" "$OFFICIAL_SYMVERS_URL" \
    || { warn "官方 symvers 下载失败，跳过 CRC 对比"; return; }
  log "对比符号 CRC（官方 vs 本地）"
  python3 - "$SRC/official.symvers" "$ART/Module.symvers" "$SRC/crc-report.txt" <<'PYEOF' || true
import sys

def load(path):
    d = {}
    with open(path, 'r', encoding='utf-8', errors='ignore') as f:
        for line in f:
            p = line.split()
            if len(p) >= 2 and p[1] not in d:
                d[p[1]] = p[0]
    return d

official = load(sys.argv[1])
local = load(sys.argv[2])
common = set(official) & set(local)
diff = sorted(s for s in common if official[s] != local[s])
pct = (len(diff) * 100.0 / len(common)) if common else 0.0
with open(sys.argv[3], 'w') as f:
    f.write('common_symbols=%d\n' % len(common))
    f.write('changed_crc=%d\n' % len(diff))
    f.write('changed_pct=%.2f%%\n' % pct)
    f.write('\n'.join(diff[:300]))
    f.write('\n')
print('common=%d changed=%d (%.2f%%)' % (len(common), len(diff), pct))
if diff and pct > 5:
    print('::warning::符号 CRC 差异率 %.2f%%，原厂 vendor 模块大概率无法加载（有 bootloop 风险）' % pct)
PYEOF
  if [ -f "$SRC/crc-report.txt" ]; then
    cp -f "$SRC/crc-report.txt" "$ART/crc-report.txt"
    if [ "$STRICT_CRC" = "true" ]; then
      changed="$(grep -E '^changed_crc=' "$SRC/crc-report.txt" | cut -d= -f2 | tr -d ' ')"
      [ -n "$changed" ] && [ "$changed" != "0" ] && die "STRICT_CRC=true 且存在 $changed 个 CRC 差异，中止"
    fi
  fi
}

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

# 5.1 打 KSU/SUSFS 补丁（必须在编译前）
setup_ksu_susfs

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

# 6.1 CRC 对比（评估 SUSFS/KSU 对 KMI 的影响）
check_crc

cat > "$ART/build-info.txt" <<EOF
engine=${ENGINE}
kernel_commit=${HEAD_SHA}
build_number=${BUILD_NUMBER}
kmi_generation=${KMI_GEN}
clang=${CLANG_VER}
clang_source=${CLANG_REF:-manifest-tip}
ksu_variant=${KSU_VARIANT}
susfs=${ENABLE_SUSFS}
expected_uname=${EXPECTED}
detected_uname=${DETECTED}
image_sha256=${IMG_SHA}
image_size_bytes=${IMG_SIZE}
built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF

cat "$ART/build-info.txt"
ls -lh "$ART"
