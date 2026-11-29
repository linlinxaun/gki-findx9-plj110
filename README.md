# GKI Kernel Builder — OPPO Find X9

![Build](https://github.com/linlinxaun/gki-findx9-plj110/actions/workflows/build-gki-findx9.yml/badge.svg)
![Kernel](https://img.shields.io/badge/kernel-6.12.23--android16--5--g82efd98459a2-blue)
![KMI](https://img.shields.io/badge/KMI-android16--6.12_gen_5-8A2BE2)
![Toolchain](https://img.shields.io/badge/clang-r536225_(19.0.1)-orange)
![KSU](https://img.shields.io/badge/KernelSU-SukiSU_Ultra_+_SUSFS-green)
![Packaging](https://img.shields.io/badge/packaging-boot.img_+_AnyKernel3-success)

> 用 **GitHub Actions** 为 OPPO Find X9（PLJ110 / MT6993 / Android 16）自动编译 GKI 内核，
> 集成 **SukiSU + SUSFS**，产出 `boot.img` 与 **AnyKernel3** 刷机包，并内置与官方 GKI 的
> 符号 CRC 对比（评估 SUSFS 对 KMI 的影响）。

---

## 📌 目标内核

| 项 | 值 |
|---|---|
| 设备 | OPPO Find X9（PLJ110 / MT6993 天玑 9500 / ColorOS 16） |
| uname | `6.12.23-android16-5-g82efd98459a2-ab14457512-4k` |
| KMI | `android16-6.12`，generation **5**（上游已 bump 到 6，禁止用最新树） |
| 源码 | Google ACK `common-android16-6.12`，精确 pin commit `82efd98459a2` |
| 工具链 | AOSP clang **r536225**（19.0.1），保证 kCFI 类型哈希一致 |
| 页大小 | 4K（`kernel_aarch64`） |
| 构建引擎 | `make`（默认，快）/ `kleaf`（官方方式，字节级一致） |

**三个硬约束**——缺一不可，脚本会自动校验并在不满足时中止：

1. commit 必须与设备 uname 中 `g<sha>` 完全一致（符号 CRC）
2. clang 必须是 r536225（kCFI 类型哈希）
3. KMI generation 必须是 5（`vermagic` 与原厂模块匹配）

## ✨ 特性

- ✅ 精确复现设备内核：repo pin commit + 同期 clang，产物 uname 与设备一致
- ✅ **SukiSU-Ultra / ReSukiSU / KernelSU-Next / 原版 KSU** 四种变体可选
- ✅ **SUSFS** 补丁自动集成（`gki-android16-6.12` 分支，50/60 补丁链）
- ✅ **CRC 对比**：编译后与官方 GKI build 14457512 的 `Module.symvers` 逐符号比对，量化 SUSFS 对 KMI 的破坏程度
- ✅ 双产物：`boot-PLJ110.img`（fastboot 直刷）+ **AnyKernel3 zip**（TWRP / Kernel Flasher 刷，按 [KernelSU discussion #952](https://github.com/tiann/KernelSU/discussions/952) 的 GKI 2.0 模板）
- ✅ 安全护栏：刷错机型会拒绝（AK3 内置 `/proc/version` 检查）、KMI 不符直接中止构建

## 🚀 快速开始

1. **Fork / 使用本仓库** → Actions → `Build GKI (OPPO Find X9 / PLJ110)` → **Run workflow**
2. 参数保持默认（`make` + `sukisu-ultra` + SUSFS + 全部打包）→ 等待约 1~2 小时
3. 从 Run 页面 Artifacts 下载 `gki-plj110-make-ab14457512`
4. 先看 `crc-report.txt`（见下文），再决定刷入方式

### 构建参数

| 参数 | 默认 | 说明 |
|---|---|---|
| `build_engine` | `make` | `make` 快（~1h）；`kleaf` 官方（~2.5h，需 40GB 磁盘） |
| `kernel_commit` | `82efd98459a2` | 设备 OTA 后必须换成新 uname 里的 sha |
| `build_number` | `14457512` | uname 里 `-ab` 后缀 |
| `ksu_variant` | `sukisu-ultra` | `resukisu` / `ksu-next` / `ksu` / `none` |
| `enable_susfs` | `true` | SUSFS 补丁（需配合 KSU） |
| `official_symvers_url` | 官方 build 直链 | CRC 对比源，留空跳过 |
| `strict_crc` | `false` | `true` 时 CRC 有差异即中止 |
| `pack_boot` | `true` | 产出 `boot-PLJ110.img` |
| `pack_ak3` | `true` | 产出 AnyKernel3 zip |
| `boot_img_url` | Release 直链 | 原厂 boot.img 打包模板 |
| `avb_mode` | `erase` | 移除 AVB footer（`none` 保留） |
| `manifest_commit` | 空 | 可选，kernel/manifest 同期快照 |
| `allow_kmi_mismatch` | `false` | 危险开关，勿开 |

## 📦 产物清单

```
gki-plj110-<engine>-ab<build>/
├── AnyKernel3-PLJ110.zip   ← AK3 刷机包（TWRP / Kernel Flasher）
├── boot-PLJ110.img         ← fastboot 直刷镜像
├── Image                   ← 未压缩内核
├── System.map
├── Module.symvers
├── build-info.txt          ← expected / detected uname、ksu_variant、sha256
├── crc-report.txt          ← 与官方 GKI 的符号 CRC 差异报告 ⚠️ 刷前必看
└── ak3-info.txt
```

## 🔥 刷入

**方式一：AnyKernel3（推荐，已 root 或有 Recovery）**

```text
TWRP 直接刷 zip
或 HorizonKernelFlasher / Kernel Flasher / SukiSU 管理器 → 选择 zip → 刷入
```

**方式二：fastboot（无需 root）**

```bash
adb reboot bootloader
fastboot flash boot boot-PLJ110.img
fastboot reboot
```

AVB 拦截时补一刀：

```bash
fastboot --disable-verity --disable-verification flash vbmeta vbmeta.img
```

> ⚠️ 刷之前必须备份 `boot` / `vbmeta` / `init_boot` / `vendor_boot`，
> 保证能 `fastboot flash boot <原厂boot.img>` 回滚。

## ✅ 刷后验收

```bash
adb shell uname -r                                  # 应为 6.12.23-android16-5-g82efd98459a2-...
adb shell su -c "dmesg | grep -iE 'disagrees about version|Unknown symbol|CFI failure|vermagic'"
adb shell su -c "lsmod | wc -l"                     # 原厂模块数量应与刷前一致
```

SukiSU 管理器应显示 root + SUSFS 生效；再实测触摸 / WiFi / 蓝牙 / 充电 / 相机 / 指纹 / 通话。

## ⚠️ SUSFS 与 KMI：必读

SUSFS 会在内核里加结构体字段，**可能改变符号 CRC**。CRC 一旦大面积变化，
`vendor_dlkm` 里的原厂模块（触摸/WiFi/充电）会全部拒载 → bootloop。

构建自带的 `crc-report.txt` 就是为此而生：

| `changed_pct` | 结论 |
|---|---|
| < 5% | ✅ 安全，可以刷 |
| 5% ~ 20% | ⚠️ 有风险，先备份再试 |
| > 20% | ❌ 不要刷，等 SUSFS kABI 兼容修复，或改走 OKI 路线 |

## 🩺 常见失败排查

| 现象 | 原因 / 处理 |
|---|---|
| `disagrees about version of symbol` | CRC 不一致（commit 或 config 不对） |
| `CFI failure ... expected type 0x...` | clang 不是 r536225 |
| 模块全不加载但无报错 | vermagic 不一致，核对 `uname -r` |
| 环境预检：空间 < 25GB | runner 扩容失败，换 `ubuntu-latest-m` |
| `tools/bazel` 找不到 | manifest 快照太新，传 `manifest_commit` |
| 触摸/WiFi 全废 | SUSFS 改了结构体，看 `crc-report.txt` |

## 📁 仓库结构

```
.github/workflows/build-gki-findx9.yml   唯一 workflow（手动触发）
scripts/build_gki.sh                     拉源码 → 校验 → 打补丁 → 编译 → CRC 对比
scripts/pack_boot.sh                     原厂 boot.img 模板替换 kernel（magiskboot）
scripts/pack_ak3.sh                      产出 AnyKernel3 zip（#952 模板）
scripts/publish_to_github.ps1            建仓/推文件/触发 的 REST 工具
boot/PLJ110/                             放原厂 boot.img（或用 boot_img_url）
```

## 🙏 参考

- [KernelSU discussion #952](https://github.com/tiann/KernelSU/discussions/952) — AK3 打包教程
- [WildKernels/AnyKernel3 `gki-2.0`](https://github.com/WildKernels/AnyKernel3/tree/gki-2.0) — GKI 2.0 anykernel.sh 模板
- [susfs4ksu](https://gitlab.com/susfs4ksu/susfs4ksu) — SUSFS 补丁源
- [SukiSU-Ultra](https://github.com/SukiSU-Ultra/SukiSU-Ultra) — KernelSU 变体
- [cctv18/oppo_oplus_realme_sm8650](https://github.com/cctv18/oppo_oplus_realme_sm8650) — 构建骨架参考
- [Android GKI 文档](https://source.android.com/docs/core/architecture/kernel/gki-versioning) — KMI 版本规则

## 📜 免责声明

刷写内核属于高风险操作，可能导致无法开机或数据丢失。本仓库只产出镜像与刷机包，
不处理 vbmeta 签名链。刷入前务必备份，出问题自负。
