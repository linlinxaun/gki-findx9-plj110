# GKI for OPPO Find X9 (PLJ110)

用 GitHub Actions 给 **OPPO Find X9 / PLJ110（MT6993，Android 16）** 编译并打包 GKI 内核。

目标内核版本（必须与之一致）：

```
6.12.23-android16-5-g82efd98459a2-ab14457512-4k
```

对应的硬约束：

| 项 | 值 | 为什么 |
|---|---|---|
| KMI 分支 | `android16-6.12`，generation **5** | 上游已 bump 到 6，用新树编出来模块全不加载 |
| 内核 commit | `82efd98459a2` | 符号 CRC 必须与设备原厂 `vendor_dlkm` 一致 |
| clang | **r536225**（19.0.1） | kCFI 类型哈希必须一致，否则模块一调用就 panic |
| 页大小 | 4K（`kernel_aarch64`） | 设备 uname 结尾 `-4k` |
| 打包 | 只替换 `boot.img` 的 kernel 段 | Android 16 的 ramdisk 在 `init_boot.img`，不要碰 |

## 目录

```
.github/workflows/build-gki-findx9.yml   # 唯一的 workflow
scripts/build_gki.sh                     # 拉源码 + 校验 + 编译
scripts/pack_boot.sh                     # 用原厂 boot.img 当模板替换 kernel
boot/PLJ110/                             # 放原厂 boot.img（你自己提供）
```

## 一、把仓库放到 GitHub

1. GitHub 新建仓库（建议 **public**：Actions 分钟数不限；private 每月 2000 分钟，kleaf 跑两次就用掉大半）。
2. 把这几个文件传上去（网页拖拽 / `git push` 都行）。注意 `.github/workflows/` 的层级别丢。
3. Actions 默认开启；若没开，仓库 → Settings → Actions → General → Allow all actions。

## 二、准备原厂 boot.img

打包时必须用**你这台机器当前系统版本**的 `boot.img` 当模板，否则 header 参数、dtb 对不上。

从官方固件提取（推荐）：

```bash
# ColorOS 固件包 (.ozip) → 解密/解包得到 payload.bin
python payload_dumper.py payload.bin --out extracted
# 取 extracted/boot.img
```

然后把 `boot.img` 放到 `boot/PLJ110/boot.img` 一起上传。

- GitHub 单文件上限 100MB；`boot.img` 一般 64~96MB，通常没问题。
- 超过 100MB 就传到仓库的 Release，把下载直链填进 workflow 的 `boot_img_url`。
- 也可以不放进仓库，直接在触发时填 `boot_img_url`。

## 三、跑 workflow

Actions → `Build GKI (OPPO Find X9 / PLJ110)` → `Run workflow`。

参数说明：

| 参数 | 默认 | 说明 |
|---|---|---|
| `build_engine` | `make` | **第一次建议 make**：40~70 分钟、不吃 bazel 那份磁盘。kleaf 是官方路径，2~3 小时且要 ~40GB |
| `kernel_commit` | `82efd98459a2` | 不要改，除非设备升级后 uname 变了 |
| `build_number` | `14457512` | 同上，来自 uname 的 `-ab` 后缀 |
| `kernel_suffix` | 空 | 仅 make 模式生效，如 `-test` |
| `manifest_commit` | 空 | 可选。编译报 bazel/clang 找不到时，填一个与内核 commit 同期的 `kernel/manifest` 快照 |
| `boot_img_url` | 空 | 留空则用 `boot/PLJ110/boot.img` |
| `avb_mode` | `none` | `none` 保留原 footer；`erase` 去掉 footer，bootloader 更宽容但要自己配 vbmeta |
| `pack_boot` | `true` | 第一次建议先设 `false`，只验能不能编出 Image |
| `allow_kmi_mismatch` | `false` | 调试用，别开 |

推荐节奏：

1. **第一轮**：`make` + `pack_boot=false`。只验证源码拉取、commit、clang 校验、编译能否走通，看 artifact 里的 `build-info.txt`。
2. **第二轮**：`make` + `pack_boot=true` + `avb_mode=erase`。产出 `boot-PLJ110.img`。
3. 想追求与官方字节级一致再上 `kleaf`。

## 四、下载产物

跑完在 run 页面底部 Artifacts 下载 `gki-plj110-<engine>-ab<build>`，里面有：

```
Image                # 未压缩内核
boot-PLJ110.img      # 可刷入（pack_boot=true 时）
System.map
Module.symvers
kernel_aarch64_abi.stg   # kleaf 模式才有
build-info.txt       # 含期望/实际 uname、sha256
boot-info.txt        # 含 boot 模板 hash、压缩格式、新镜像 sha256
```

先看 `build-info.txt` 的 `detected_uname`，应当是：

```
6.12.23-android16-5-g82efd98459a2-ab14457512-4k
```

不是这个串就先别刷。

## 五、刷入

```bash
adb reboot bootloader
fastboot getvar current-slot        # 记下 a 还是 b
fastboot flash boot boot-PLJ110.img
fastboot reboot
```

AVB 如果拦：

```bash
# 从官方固件里取 vbmeta.img 一起刷，并关掉校验
fastboot --disable-verity --disable-verification flash vbmeta vbmeta.img
```

**刷之前必须备份**：`boot` / `vbmeta` / `init_boot` / `vendor_boot` 原镜像，
至少保证能 `fastboot flash boot <原boot.img>` 回去。

## 六、刷完验收

```bash
adb shell uname -r
adb shell su -c "dmesg | grep -iE 'disagrees about version|Unknown symbol|CFI failure|vermagic'"
adb shell su -c "lsmod | wc -l"
```

再实测触摸、WiFi、蓝牙、充电、相机、指纹、通话。

- `disagrees about version of symbol` → 符号 CRC 不对（commit 或 config 不对）
- `CFI failure ... expected type 0x...` → clang 版本不对
- 模块全不加载但没报错 → 多半是 vermagic 不一致（`uname -r` 与你编的串不同）

## 七、Actions 常见失败

| 现象 | 原因 / 处理 |
|---|---|
| 环境预检失败：可用空间 < 25GB | runner 扩容失败，换 `ubuntu-latest-m` 大 runner |
| `repo sync` 卡住/失败 | 重跑；国内网络可考虑给 job 加代理，但不要改源码 |
| `fetch <commit>` 失败 | manifest 快照太新，触发时手动传 `MANIFEST_COMMIT`（约 2025 年 10 月前的 `kernel/manifest` 快照） |
| `tools/bazel` 报 bazel 找不到 | 同上，manifest 快照要匹配 |
| 编译被 OOM kill | 用 `make` 引擎；kleaf 换 16GB 以上内存的 runner |
| 打包报 `Kernel is compressed with ...` 异常 | 原厂 boot.img 不是标准 Android boot image，换正确模板 |
| 刷完卡 logo | 打包参数不对 / 页大小不对，用 `pack_boot.sh` 的校验段看 `HEADER_VER`、`KERNEL_FMT` |

## 八、边界说明

- 本仓库只负责**产出 Image 和 boot.img**，不处理 `vbmeta` 签名链，也不改 `init_boot` / `vendor_boot` / `vendor_dlkm`。
- 不改 `gki_defconfig` 中任何影响导出符号/结构体布局的选项，所以**不加 KernelSU/SUSFS**。
  要 root 建议走 KernelSU 的 **LKM 模式**（按 KMI gen 5 编 `.ko`），不要改内核 config。
- 内核 commit 与设备不一致（比如系统 OTA 了）时，`build_gki.sh` 的 KMI/clang 校验会直接中止，这是故意的。