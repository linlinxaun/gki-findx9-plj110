# OPPO Find X9（PLJ110）自定义 GKI 内核制作流程

设备信息：`uname -r` = `6.12.23-android16-5-g82efd98459a2-ab14457512-4k`
ColorOS 16.0.9.401(CN01) / Android 16 / 天玑 9500（MT6993）/ BL 已解锁

---

## 0. 先读懂这串版本号（决定一切）

| 片段 | 含义 | 对你的约束 |
|---|---|---|
| `6.12.23` | LTS 子版本 | 树必须是 6.12.23 前后同一 KMI |
| `android16-5` | KMI 版本 = android16-6.12 + **generation 5** | 只能用 gen 5 的代码/产物，上游已 bump 到 gen 6，直接用最新树会 ABI 不兼容 |
| `g82efd98459a2` | 内核树 commit | 必须精确 checkout 这个 commit |
| `ab14457512` | Google 构建号（BUILD_NUMBER） | 很可能就是 ci.android.com 的 build id 14457512 |
| `-4k` | 4K 页 | 编译目标用 `kernel_aarch64`（4K），不能用 16K 目标 |

结论：**这是 Google 原生 ACK GKI，不是 OPPO 自己打补丁的内核**，所以不需要 OPPO 开源内核包。
只要拿到同一 KMI（gen 5）同一 commit 编出的 Image，vendor_boot / vendor_dlkm 里的原厂模块就能正常加载。

三个必须同时满足的兼容条件：
1. KMI 符号集 + `__versions` CRC 一致 → 依赖源码 commit + `gki_defconfig` 不改关键项
2. kCFI 类型哈希一致 → 依赖 **clang r536225（19.0.1）**，即 AOSP 预编译工具链
3. `vermagic` 一致 → 依赖 localversion（commit + BUILD_NUMBER + `-4k`）

---

## 1. 路线选择

### 路线 A（强烈建议先做）：取 Google 官方同 build 产物
`ab14457512` 就是构建号，先试：
```
https://ci.android.com/builds/submitted/14457512/kernel_aarch64/latest/raw/Image
https://ci.android.com/builds/submitted/14457512/kernel_aarch64/latest/raw/boot.img
https://ci.android.com/builds/submitted/14457512/kernel_aarch64/latest/raw/Module.symvers
https://ci.android.com/builds/submitted/14457512/kernel_aarch64/latest/raw/kernel_aarch64_abi.stg
```
拿到 `Image` 后先做第 3 节的原样重打包验证、再替换内核。这一步 ABI 风险为 0，
同时可以验证你的解包 / 打包 / AVB / 刷入链路是否通。

### 路线 B：自己编译
只有需要加功能（KernelSU、调度器、BBG 等）时才走。必须严格 pin：

```bash
# Linux 环境：Ubuntu 22.04/24.04，或 WSL2(Ubuntu 24.04)，放在 ext4 盘内，不要放 /mnt/c
# 磁盘 ≥ 200GB 可用，内存建议 ≥ 32GB
sudo apt install -y git curl python3 repo  # repo 也可用官方脚本装

repo init -u https://android.googlesource.com/kernel/manifest -b common-android16-6.12
repo sync -c -j8 --no-tags

# 精确回到设备内核 commit
cd common
git log -1 82efd98459a2          # 确认能查到
git checkout 82efd98459a2
grep KMI_GENERATION build.config.constants   # 必须看到 =5
grep CLANG_VERSION  build.config.constants   # 必须看到 r536225
cd ..
```

`kernel/manifest` 也要回到同一时期的快照（否则预编译 clang 版本会被换成新的，kCFI 哈希就不一样了）：
```bash
cd .repo/manifests && git log --oneline -20    # 找与内核 commit 时间接近的 manifest 提交
git checkout <对应快照> && cd ../..
repo sync -c -j8 --no-tags --force-sync
```
> 校验工具链：`prebuilts/clang/host/linux-x86/clang-r536225/bin/clang --version` 必须存在且被 BUILD 使用。

编译（kleaf/Bazel）：
```bash
BUILD_NUMBER=14457512 tools/bazel build --config=release \
    --dist_dir=$PWD/out/dist //common:kernel_aarch64_dist
```
产物：`out/dist/Image`、`Image.lz4`、`System.map`、`vmlinux`、`kernel_aarch64_abi.stg`、`system_dlkm.img`

**绝对不要用 `--config=fast` / `--lto=none`**：会关掉 LTO 与 release 配置，kCFI 哈希与符号 CRC 都可能变，刷进去就是 CFI panic 或模块拒载。

编译完自检：
```bash
strings out/dist/Image | grep -m3 "6\.12\.23-android16-5-g82efd98459a2"
# 若出现 -ab14457512-4k 说明 localversion 完全一致
```

---

## 2. 必备的前置准备（不做别刷）

1. **备份**：boot、init_boot、vendor_boot、vbmeta、vbmeta_system、vbmeta_vendor、dtbo
   - 有 root：`dd if=/dev/block/by-name/boot of=/sdcard/boot_bak.img`
   - 无 root：从 ColorOS 官方固件包提取（.ozip → 解密 → payload.bin → payload_dumper），
     顺便拿到原厂 `boot.img` 作为打包模板。
2. `fastboot getvar current-slot` 记录当前 slot（A/B 设备）。
3. 确认分区：Android 16 的 GKI 设备，**ramdisk 在 init_boot.img，boot.img 只有 kernel**，
   所以改内核只动 boot.img，不碰 init_boot（Magisk 之类不受影响）。

---

## 3. 打包 boot.img（用原厂 boot.img 当模板）

```bash
magiskboot unpack boot.img
# 产出：kernel / ramdisk.cpio / dtb / header / extra ...
```
看 kernel 是否被压缩（`magiskboot unpack` 会打印 `Kernel is compressed with lz4/gzip`）：
```bash
# 若原 kernel 是 lz4：
lz4 -l -12 --favor-decSpeed out/dist/Image kernel
# 若原 kernel 是 gzip：
gzip -9 -n -c out/dist/Image > kernel
# 若原 kernel 未压缩：
cp out/dist/Image kernel
```

重打包（保留原 header 全部参数，包括 header_version / page_size / os_version / cmdline）：
```bash
magiskboot repack boot.img new-boot.img
```
**必须先做一次"原样重打包"消融测试**：不替换 kernel，直接 unpack → repack → 刷入，
能正常开机说明打包与 AVB 链路 OK，再替换内核。这一步能把问题定位范围缩小一半。

---

## 4. AVB / vbmeta 处理

刷了非官方签名的 boot，AVB 哈希对不上。常用两种：

1. 解锁状态下很多设备只提示黄字仍可启动 → 先直接刷 boot 试。
2. 被拒绝时，把 vbmeta 的校验关掉（**先备份原 vbmeta**）：
   ```bash
   # 提取官方 vbmeta.img 后
   fastboot --disable-verity --disable-verification flash vbmeta vbmeta.img
   # 若 fastboot 不支持该参数，用 avbtool 生成带 flags=2 的 vbmeta（需自备 key，解锁下 bootloader 不校签名）
   avbtool make_vbmeta_image --flags 2 --padding_size 4096 --output vbmeta-noverify.img
   fastboot flash vbmeta vbmeta-noverify.img
   ```
   注意可能还有 `vbmeta_system` / `vbmeta_vendor`，以及 OPPO 的 `devinfo` 校验位；
   自造 vbmeta 有破坏 chain 的风险，务必先确保能 `fastboot flash` 回原镜像。

---

## 5. 刷入

```bash
fastboot flash boot new-boot.img
fastboot reboot
```
（A/B：必要时 `fastboot flash boot_a` / `boot_b` 对齐当前 slot）

---

## 6. 开机后的验收清单

```bash
adb shell uname -r                     # 应变成你编的版本串
adb shell "cat /proc/version"          # 含 clang 版本，核对 r536225
adb shell su -c "dmesg | grep -iE 'disagrees about version|Unknown symbol|CFI failure|vermagic|module verification'"
adb shell su -c "lsmod | wc -l"        # 原厂模块数量应与刷前一致
```
再手动验证：触摸、WLAN、蓝牙、充电、相机、指纹、通话。任何一个模块挂掉，
dmesg 里会有 `disagrees about version of symbol`（CRC 错）或 `CFI failure`（clang 版本错）。

---

## 7. 失败排查对照表

| 现象 | 原因 | 处理 |
|---|---|---|
| 卡 logo / 直接回 fastboot | kernel 段格式不对（压缩方式、page size、header 参数） | 用 magiskboot repack 保留 header；核对 4K 页 |
| 起来但触摸/WiFi 全废，dmesg 报 `disagrees about version of symbol` | 符号 CRC 不一致（commit 不同 / config 改了） | 精确 checkout 同 commit，不改影响 KMI 的 config |
| `CFI failure at ... expected type 0x...` | clang 不是 r536225 / 关了 LTO | 用 AOSP r536225 + `--config=release` |
| `module verification failed` / 模块全不加载 | localversion（vermagic）不一致 | 设 `BUILD_NUMBER`，核对 utsrelease |
| 开机红字 / 无法验证 | vbmeta 未处理 | 见第 4 节 |
| `Image` 太大刷不进 | 加了 debug info / 分区容量 | 用 release 配置产出的 Image |

---

## 8. 回滚

```bash
fastboot flash boot boot_backup.img
fastboot flash vbmeta vbmeta_backup.img
```
解锁 + 有备份 = 基本救得回来；不要在没有 boot.img 备份前动手。

---

## 9. 想加功能（KernelSU / SUSFS / 调度器）时的注意

- KernelSU 优先用 **LKM 模式**（按 KMI 编译的 .ko，加载时校验 vermagic），
  比改内核风险低得多；`android16-6.12` gen 5 的 ko 可直接用。
- 打 SUSFS、BBG、ZRAM 等补丁前先确认补丁不碰导出符号/结构体布局；
  一旦动了 `task_struct`、`cgroup` 之类，CRC 大面积变化，原厂模块会全部拒载。
- 只改 config 加选项（如 `CONFIG_KSU`）时，务必确认不改变已导出符号的类型。
- 每个改动都先做第 6 节验收，不要一次叠多个补丁。

---

## 附：参考仓库 zhangxinde767/GKI 评估

来源：fork 自 `cctv18/oppo_oplus_realme_sm8650`（504 star / 1512 fork），
"欧加真 SM8650 / MT6989 / MT6897 通用 6.1 内核自动化编译脚本"。

### 能不能直接给 Find X9 用：不能

| 维度 | 该仓库 | Find X9（PLJ110） |
|---|---|---|
| SoC | SM8650（8Gen3）/ MT6989（9400e）/ MT6897（8350） | **MT6993（天玑 9500）**，不在支持列表 |
| 内核 | 6.1.57 / .75 / .115 / .118 / .128 / .134 / .141，`android14-6.1`（KMI gen 11） | **6.12.23 / android16-6.12，KMI gen 5** |
| 源码 | 官方 OKI 包 `android_kernel_common_oneplus_sm8650`（一加 12 分支） | 纯 Google ACK，只能按 commit `82efd98459a2` 取 |
| 工具链 | clang **r547379**（Clang 20，README 主打） | 必须 **r536225（19.0.1）**，否则 kCFI 哈希不同 |
| 构建 | `make ... Image` + AnyKernel3 打包 | Android 16 走 kleaf/Bazel，ramdisk 在 init_boot |
| GKI 模式 | README 标注"GKI 内核构建脚本：（待定）"，workflow 实际都是 OKI 模式 | 我们要的恰好是 GKI |

另外它大量 `echo CONFIG_xxx=y >> gki_defconfig`（KSU/SUSFS/ipset/BBR/ZRAM/O2 等），
在自己那套 6.1 OKI 设备上无所谓，但对 Find X9 是致命的：任何影响导出符号原型/结构体布局的
config 都会让 CRC 与 gen 5 原厂模块对不上。

### 值得借鉴的部分

1. 整体骨架：Actions 拉源码 → 打补丁 → 编译 → 打包 → 上传 artifact → release，结构可直接照搬。
2. `ccache-ECS` 跨构建缓存（首次编译后能压到几分钟）——6.12 的 kleaf 也支持 ccache/remote cache。
3. SUSFS/KernelSU 补丁串接的写法（`susfs4ksu/kernel_patches/50_add_susfs_in_gki-<android>-<kernel>.patch`）。
4. f2fs 移植思路：绿厂魔改 f2fs 导致刷 GKI 必须清 data，MTK 机型同样有这个问题；
   若你打算长期用自编 GKI，这块要单独处理。
5. AnyKernel3 打包 + HorizonKernelFlasher/管理器内刷入的交付方式（省去每次 fastboot）。

### 改造到 Find X9 要动的地方（工作量大，不建议直接改）

1. 换源码：`repo init -b common-android16-6.12` + checkout `82efd98459a2` + 同期 manifest 快照。
2. 换工具链：r536225，不要用 r547379。
3. 换构建：`tools/bazel build --config=release //common:kernel_aarch64_dist`（不要 `--config=fast`）。
4. 不动 `gki_defconfig` 中影响 KMI 的项；KSU 优先用 LKM 模式（按 gen 5 KMI 编 .ko）。
5. 打包：boot.img（仅 kernel）用原机 header 重打包；init_boot 不要碰。
6. 验收：uname 串一致 + `dmesg | grep -E "disagrees about version|CFI failure"` 干净 + 原厂模块数量不变。

---

## 用 GitHub Actions 编译（本仓库已带脚本）

- `.github/workflows/build-gki-findx9.yml`：手动触发，输入 commit / build number / 引擎 / 是否打包
- `scripts/build_gki.sh`：repo 拉 ACK → 钉 commit → 校验 KMI gen 5 + clang r536225 → kleaf 或 make 编译
- `scripts/pack_boot.sh`：用原厂 boot.img 当模板换 kernel，按原格式压缩并校验
- `boot/PLJ110/boot.img`：你自己放原厂 boot.img（或触发时填 `boot_img_url`）
- 详细操作步骤见 `README.md`